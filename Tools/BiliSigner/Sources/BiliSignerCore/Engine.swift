import Foundation

/// What a pass is busy with, for the menu's first line.
public enum Stage: String, Equatable {
    case checking, fetching, askingPhone, restoringAccount, gettingProfile, building, signing, installing, exporting
}

/// Something to tell the user outside the menu.
public struct Notice: Equatable {
    public enum Action: String, Equatable {
        case none
        /// Open Xcode, to sign in under Settings → Accounts.
        case openXcode
        /// Ask Xcode to quit, so that its account list can be put back.
        case quitXcode
    }

    /// What it is about; the same kind is not shown again too soon.
    public var kind: String
    public var title: String
    public var body: String
    public var action: Action

    public init(kind: String, title: String, body: String, action: Action = .none) {
        self.kind = kind
        self.title = title
        self.body = body
        self.action = action
    }
}

public struct PassResult: Equatable {
    /// Another pass (the menu-bar app's or the command line's) was at work: nothing was done.
    public var busy = false
    /// Not a moment to work in (the Mac is only half awake): nothing was done.
    public var skipped = false
    /// What is still due after the pass, and what it is waiting for.
    public var need: Need = .nothing
    public var waits: [Wait] = []
    /// The steps that worked, in order: `restore`, `profile`, `build`, `install`, `forget`.
    public var did: [String] = []
    public var failure: StepFailure?
    /// One line for the user: what happened. Empty when there is nothing to say.
    public var text = ""
    public var failed = false
    /// Stopped through its `CancelToken` before it had ended.
    public var cancelled = false
    public var notices: [Notice] = []

    public init() {}
}

/// Everything outside the tool that a pass talks to; the tests put fakes here.
public struct EngineServices {
    public var runner: CommandRunning
    public var paths: SignerPaths
    public var session: SessionProbing
    public var wake: WakeHolding
    public var accounts: XcodeAccountAccessing
    public var devices: DeviceControlling
    public var log: SignerLog
    public var now: () -> Date

    public init(runner: CommandRunning, paths: SignerPaths, session: SessionProbing, wake: WakeHolding,
                accounts: XcodeAccountAccessing, devices: DeviceControlling, log: SignerLog, now: @escaping () -> Date = { Date() }) {
        self.runner = runner
        self.paths = paths
        self.session = session
        self.wake = wake
        self.accounts = accounts
        self.devices = devices
        self.log = log
        self.now = now
    }

    /// The real Mac. `echo`: the log also goes to standard error (the command line).
    public static func system(paths: SignerPaths = .standard(), session: SystemSession = SystemSession(), echo: Bool = false) -> EngineServices {
        let runner = ProcessRunner()
        return EngineServices(runner: runner, paths: paths, session: session, wake: SystemWake(), accounts: SystemXcodeAccount(),
                              devices: DeviceControl(runner: runner, scratch: paths.work.appendingPathComponent("devicectl", isDirectory: true)),
                              log: SignerLog(file: paths.logFile, echo: echo))
    }
}

/// Held by whichever process is working: the menu-bar app and the command line share one data folder.
final class FileLock {
    private var descriptor: Int32

    init?(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            descriptor = -1
            return nil
        }
    }

    func unlock() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    deinit { unlock() }
}

/// Runs passes: looks at where things stand, asks the planner what is due, does one step, looks again. It is the
/// only place that changes `state.json`, and the profile step it runs is the only thing that touches Xcode's account.
public final class Engine {
    public let services: EngineServices
    /// Called from the working thread as a pass moves on; nil when it has ended.
    public var onStage: ((Stage?) -> Void)?

    private let profiles: ProfileStore
    private var lastSummary: String?
    private let devicesLock = NSLock()
    private var listedDevices: [Device]?
    /// The paired devices as last listed in this process (nil: not listed yet). `status` is asked from other threads.
    private var knownDevices: [Device]? {
        get {
            devicesLock.lock(); defer { devicesLock.unlock() }
            return listedDevices
        }
        set {
            devicesLock.lock()
            listedDevices = newValue
            devicesLock.unlock()
        }
    }
    private var paths: SignerPaths { services.paths }
    private var log: SignerLog { services.log }
    private var configFile: JSONFile<SignerConfig> { JSONFile(paths.config) }
    private var stateFile: JSONFile<SignerState> { JSONFile(paths.state) }

    static let fetchEvery: TimeInterval = 30 * 60
    static let profileHold: TimeInterval = 6 * 3600
    static let installHold: TimeInterval = 30 * 60
    static let shortHold: TimeInterval = 3600

    public init(_ services: EngineServices, xcodeProfileFolders: [URL] = SignerPaths.xcodeProfileFolders) {
        self.services = services
        self.profiles = ProfileStore(folder: services.paths.profiles, xcodeFolders: xcodeProfileFolders)
    }

    // MARK: Files

    public func config() -> SignerConfig { configFile.load(default: SignerConfig()) }
    public func state() -> SignerState { stateFile.load(default: SignerState()) }

    @discardableResult
    public func updateConfig(_ change: (inout SignerConfig) -> Void) -> SignerConfig {
        configFile.keepUnreadableAside()
        var config = self.config()
        change(&config)
        do {
            try configFile.save(config)
        } catch {
            log.write("could not save config.json: \(error.localizedDescription)")
        }
        return config
    }

    // MARK: One pass

    /// What one pass works with and finds out.
    private final class Pass {
        let intent: Intent
        let config: SignerConfig
        var state: SignerState
        var record = PassRecord()
        var phone: PhoneStatus = .unknown
        var team: String?
        var udid: String?
        var identities: Set<String> = []
        var did: [String] = []
        var failure: StepFailure?
        var cancelled = false
        /// The install this pass made; `previous`: what was on the phone before.
        var installed: (commit: String, expiry: Date, previous: String?)?
        var need: Need = .nothing
        var waits: [Wait] = []
        var last: Snapshot?
        /// Whether a problem had been reported to the user before this pass put things right.
        var hadTrouble = false
        let repo: Repo
        let builder: Builder
        let signer: AppSigner
        let provisioner: Provisioner

        init(intent: Intent, config: SignerConfig, state: SignerState, services: EngineServices, profiles: ProfileStore) {
            self.intent = intent
            self.config = config
            self.state = state
            repo = Repo(runner: services.runner, folder: services.paths.repo, config: config, log: services.log)
            let builder = Builder(runner: services.runner, paths: services.paths, config: config, repo: repo, log: services.log)
            self.builder = builder
            signer = AppSigner(runner: services.runner, paths: services.paths, log: services.log)
            provisioner = Provisioner(runner: services.runner, paths: services.paths, session: services.session, wake: services.wake,
                                      profiles: profiles, log: services.log, xcodegen: { builder.xcodegen() })
        }

        var manual: Bool { intent != .auto }
    }

    /// Does what `intent` asks as far as it can be done right now. Blocks until it has ended.
    public func run(_ intent: Intent, cancel: CancelToken? = nil) -> PassResult {
        var result = PassResult()
        if intent == .auto && !fullyAwake() {
            result.skipped = true
            return result
        }
        try? paths.createFolders()
        guard let lock = FileLock(paths.lock) else {
            result.busy = true
            result.text = "另一个续签任务正在进行"
            return result
        }
        defer { lock.unlock() }
        // The Mac goes to sleep after a minute of nobody using it: not in the middle of a build. (The display may.)
        let release = services.wake.hold(display: false, reason: "Bilioverseas 续签正在工作")
        defer { release() }
        onStage?(.checking)
        defer { onStage?(nil) }

        // Profiles a killed run had moved out of Xcode's cache go back first.
        profiles.putBack(now: services.now())
        // The state is written at the end of every pass: a file that cannot be read is not simply written over.
        stateFile.keepUnreadableAside()
        let pass = Pass(intent: intent, config: config(), state: state(), services: services, profiles: profiles)
        keepAccount(pass)
        if pass.manual || pass.state.phone.wanted {
            refreshHead(pass, cancel: cancel)
            resolve(pass)
            steps(pass, cancel: cancel)
            // Asked for once, the app is kept on the phone from then on: an install that could not be finished now
            // (the phone away, Xcode still open …) is carried on by the passes that follow, as its message says.
            if intent == .install && !pass.cancelled && Self.carriesOn(pass.failure) { pass.state.phone.wanted = true }
        }
        result = finish(pass)
        do {
            try stateFile.save(pass.state)
        } catch {
            log.write("could not save state.json: \(error.localizedDescription)")
        }
        return result
    }

    /// Whether a first install that this stopped is carried on by the passes that follow: yes for what passes by
    /// itself or with what the user was just told to do (the phone away, Xcode to quit, a sign-in); no for what
    /// would only fail again and again until the user has changed something (the free account's limits, Xcode's
    /// setup, a build that does not compile): then they ask again when they have.
    static func carriesOn(_ failure: StepFailure?) -> Bool {
        guard let kind = failure?.kind else { return true }
        switch kind {
        case .phoneUnreachable, .phoneLocked, .macLocked, .timeout, .network, .busy, .rejected, .unregistered,
             .accountMissing, .accountSession:
            return true
        case .limit, .tooling, .xcodeSetup, .developerMode, .signing, .provisioning, .compile, .cancelled, .unknown:
            return false
        }
    }

    /// A Mac woken only for a moment (no display, about to sleep again) is no place to start work.
    private func fullyAwake() -> Bool {
        let state = services.runner.run(Command("/usr/bin/pmset", ["-g", "systemstate"], timeout: 10))
        guard state.succeeded, let line = state.output.split(separator: "\n").first(where: { $0.contains("Capabilities") }) else { return true }
        return line.contains("Graphics")
    }

    // MARK: Xcode's account

    /// Remembers Xcode's account list while it has an account, notices when Xcode has dropped it, and lifts a
    /// "needs a sign-in" verdict when something happened that may have fixed it. Reads preferences only.
    private func keepAccount(_ pass: Pass) {
        let now = services.now()
        let lists = services.accounts.accountLists()
        let listed = XcodeAccounts.identifiers(in: lists)
        let xcodeRunning = services.accounts.isXcodeRunning()
        var account = pass.state.account

        if let lists, !listed.isEmpty {
            let before = XcodeAccounts.decode(account.remembered)
            if before.map({ NSDictionary(dictionary: $0).isEqual(to: lists) }) != true, let data = XcodeAccounts.encode(lists) {
                if account.restoredAt != nil && !account.restoreVerified && Set(XcodeAccounts.identifiers(in: before)) != Set(listed) {
                    // Other accounts than the ones put back: the user signed in. The restore that was never
                    // verified is history, and a later loss of this list may be put back again.
                    account.restoredAt = nil
                    account.restoreVerified = true
                }
                account.remembered = data
                account.rememberedAt = now
                log.write("remembered Xcode's account list (\(listed.count) account(s))")
            }
            if account.emptySince != nil {
                log.write("Xcode's account list has an account again")
                account.emptySince = nil
            }
            if account.restoreFailed {
                // Restoring had not helped, and now an account is there: the user signed in.
                account.restoreFailed = false
                account.restoreVerified = true
                account.restoredAt = nil
            }
        } else {
            if account.remembered == nil {
                // First start with the list already empty: Xcode still knows which accounts had teams.
                let known = services.accounts.teamsByAccount().keys.sorted()
                if !known.isEmpty, let data = XcodeAccounts.encode(XcodeAccounts.lists(for: known)) {
                    account.remembered = data
                    account.rememberedAt = now
                    log.write("Xcode's account list is empty; remembered \(known.count) account(s) from its team records")
                }
            }
            if account.emptySince == nil {
                account.emptySince = now
                let session = services.session.state()
                log.write("Xcode's account list is empty (screen locked: \(session.locked), Xcode running: \(xcodeRunning))")
            }
            if account.restoredAt != nil && !account.restoreVerified && !account.restoreFailed {
                account.restoreFailed = true
                log.write("the account list emptied again after it was put back: a sign-in in Xcode is needed")
            }
        }

        if account.trouble != nil {
            if xcodeRunning { account.xcodeSeenSinceTrouble = true }
            let listChanged = listed != account.listAtTrouble
            let xcodeCameAndWent = account.xcodeSeenSinceTrouble && !xcodeRunning
            let longAgo = account.troubleSince.map { now.timeIntervalSince($0) > 24 * 3600 } ?? true
            if listChanged || xcodeCameAndWent || longAgo {
                log.write("account trouble lifted (list changed: \(listChanged), Xcode came and went: \(xcodeCameAndWent), a day passed: \(longAgo))")
                Self.clearTrouble(&account)
            }
        }
        pass.state.account = account
    }

    private static func clearTrouble(_ account: inout SignerState.Account) {
        account.trouble = nil
        account.troubleSince = nil
        account.listAtTrouble = []
        account.xcodeSeenSinceTrouble = false
    }

    // MARK: The branch

    /// Finds out the newest commit: always when the user asked for an update or an install, else at most every half
    /// hour.
    private func refreshHead(_ pass: Pass, cancel: CancelToken?) {
        let now = services.now()
        if let since = pass.state.badCommitAt, now.timeIntervalSince(since) > 24 * 3600 {
            pass.state.badCommit = nil
            pass.state.badCommitAt = nil
        }
        let due: Bool
        switch pass.intent {
        case .update, .install:
            due = true
        case .renew:
            due = pass.state.head == nil && pass.state.phone.commit == nil
        case .auto:
            let recent = pass.state.fetchedAt.map { now.timeIntervalSince($0) < Self.fetchEvery } ?? false
            due = !recent && pass.state.held("fetch", at: now) == nil
        }
        guard due else { return }
        onStage?(.fetching)
        switch pass.repo.fetch(cancel: cancel) {
        case .success(let head):
            if head != pass.state.head {
                pass.state.headSubject = pass.repo.subject(of: head)
                log.write("the branch is at \(Texts.short(head))")
            }
            pass.state.head = head
            pass.state.fetchedAt = now
            pass.state.fetchFailingSince = nil
            pass.state.holds["fetch"] = nil
            if pass.state.badCommit != nil && pass.state.badCommit != head {
                pass.state.badCommit = nil
                pass.state.badCommitAt = nil
            }
        case .failure(let failure):
            log.write("fetch failed: \(failure.detail)")
            if failure.kind == .cancelled { return }
            if pass.state.fetchFailingSince == nil { pass.state.fetchFailingSince = now }
            pass.state.holds["fetch"] = now.addingTimeInterval(Self.fetchEvery)
            // What was fetched before still serves.
            if pass.state.head == nil, case .success(let head) = pass.repo.remoteHead() { pass.state.head = head }
            if pass.state.head == nil && pass.state.phone.commit == nil { pass.failure = failure }
        }
    }

    // MARK: Team and phone

    private func resolve(_ pass: Pass) {
        let listed = XcodeAccounts.identifiers(in: services.accounts.accountLists())
        pass.team = Self.team(config: pass.config, kept: profiles.profiles(in: profiles.folder),
                              teams: services.accounts.teamsByAccount(), accounts: listed)
        if let udid = pass.config.deviceUDID, !udid.isEmpty {
            pass.udid = udid
        } else if let udid = pass.state.phone.udid {
            pass.udid = udid
        } else if case .success(let list) = services.devices.devices() {
            knownDevices = list
            // Exactly one iPhone or iPad is paired with this Mac: that one.
            if list.count == 1 { pass.udid = list[0].udid }
        }
        // Another phone than the one the app was last put on: what that one refused says nothing about this one.
        if let known = pass.state.phone.udid, let udid = pass.udid, known.caseInsensitiveCompare(udid) != .orderedSame {
            pass.state.rejections = 0
            pass.state.rejectedProfile = nil
        }
        // The phone was found missing from the team's devices before: straight to registering it (once it is in
        // reach), without first asking for one more profile that will not list it either.
        if let known = pass.state.unregisteredDevice {
            if known == pass.udid { pass.record.needsRegistration = true } else { pass.state.unregisteredDevice = nil }
        }
    }

    /// The team to sign for: the configured one, else the team of the profile the tool keeps, else the only team
    /// Xcode knows (the signed-in accounts' first).
    static func team(config: SignerConfig, kept: [ProvisioningProfile], teams: [String: [XcodeTeam]], accounts: [String]) -> String? {
        if let team = config.teamID, !team.isEmpty { return team }
        let ours = Set(kept.filter { $0.matches(team: $0.teamID, bundleID: config.resolvedBundleID(team: $0.teamID)) }.map(\.teamID))
        if ours.count == 1 { return ours.first }
        let listed = Set(accounts.flatMap { teams[$0] ?? [] }.map(\.id))
        if listed.count == 1 { return listed.first }
        let all = Set(teams.values.flatMap { $0 }.map(\.id))
        return all.count == 1 ? all.first : nil
    }

    private func snapshot(_ pass: Pass) -> Snapshot {
        let now = services.now()
        pass.identities = Set(pass.signer.identities().map(\.sha1))
        var profile: ProvisioningProfile?
        if let team = pass.team {
            profile = profiles.best(team: team, bundleID: pass.config.resolvedBundleID(team: team), device: pass.udid,
                                    identities: pass.identities, now: now, excluding: pass.state.rejectedProfile)
        }
        return Snapshot(now: now, config: pass.config, state: pass.state, session: services.session.state(),
                        accounts: XcodeAccounts.identifiers(in: services.accounts.accountLists()),
                        xcodeRunning: services.accounts.isXcodeRunning(), team: pass.team, udid: pass.udid, profile: profile,
                        head: pass.state.head, phone: pass.phone, builds: pass.builder.cachedCommits())
    }

    // MARK: Steps

    private func steps(_ pass: Pass, cancel: CancelToken?) {
        // Every step leaves a mark the planner sees, so the same one is not proposed twice; the bound is a backstop.
        for _ in 0..<16 {
            if cancel?.isCancelled == true {
                pass.cancelled = true
                return
            }
            let snapshot = self.snapshot(pass)
            pass.last = snapshot
            if snapshot.profile != nil, pass.state.unregisteredDevice != nil {
                // A profile that lists the phone is at hand: it was registered some other way meanwhile.
                pass.state.unregisteredDevice = nil
                pass.record.needsRegistration = false
            }
            switch Planner.next(snapshot, intent: pass.intent, record: pass.record) {
            case .done(let need, let waits):
                pass.need = need
                pass.waits = waits
                return
            case .step(let step):
                perform(step, pass, snapshot, cancel: cancel)
                if pass.failure?.kind == .cancelled {
                    pass.cancelled = true
                    return
                }
            }
        }
        log.write("the pass did not settle after 16 steps; stopping")
    }

    private func perform(_ step: Step, _ pass: Pass, _ snapshot: Snapshot, cancel: CancelToken?) {
        let now = services.now()
        switch step {
        case .askPhone:
            onStage?(.askingPhone)
            askPhone(pass, snapshot)

        case .restoreAccount:
            onStage?(.restoringAccount)
            pass.record.restoreTried = true
            restoreAccount(pass)

        case .profile(let registering):
            guard let team = pass.team, let bundleID = snapshot.bundleID else { return }
            onStage?(.gettingProfile)
            if registering { pass.record.registrationTried = true } else { pass.record.profileTried = true }
            log.write("asking Apple for a profile" + (registering ? " (registering the phone)" : ""))
            let result = pass.provisioner.fetchProfile(team: team, bundleID: bundleID, registering: registering ? pass.udid : nil,
                                                       attended: pass.manual, cancel: cancel)
            switch result {
            case .success(let profile):
                pass.did.append("profile")
                Self.clearTrouble(&pass.state.account)
                pass.state.account.restoreVerified = true
                pass.state.account.restoreFailed = false
                pass.state.holds["profile"] = nil
                log.write("new profile, good until \(Texts.dateTime(profile.expiry))")
                if let udid = pass.udid, !profile.lists(device: udid) {
                    if registering {
                        pass.failure = StepFailure(.unregistered, "the profile still does not list the phone")
                        pass.state.holds["profile"] = now.addingTimeInterval(Self.profileHold)
                    } else {
                        log.write("the profile does not list the phone: it has to be registered with the team")
                        pass.record.needsRegistration = true
                        pass.state.unregisteredDevice = udid
                    }
                } else {
                    pass.state.unregisteredDevice = nil
                    // What the planner will find next. If even the new profile cannot be signed with, asking Apple
                    // for another at every pass will not help: said once, and tried again in some hours.
                    let identities = Set(pass.signer.identities().map(\.sha1))
                    let usable = profiles.best(team: team, bundleID: bundleID, device: pass.udid, identities: identities, now: now,
                                               excluding: pass.state.rejectedProfile)
                    if usable == nil, profile.uuid == pass.state.rejectedProfile, profile.signingIdentity(among: identities) != nil {
                        // Apple has no other profile to give than the one the phone refused: then it was not the
                        // profile's doing. It is tried on the phone once more; a second refusal holds the install
                        // for hours (`install`), and Apple is not asked again and again.
                        log.write("Apple handed out the refused profile again: it will be tried on the phone once more")
                        pass.state.rejectedProfile = nil
                        pass.state.rejections = max(pass.state.rejections, 1)
                        pass.state.holds["install"] = now.addingTimeInterval(Self.installHold)
                    } else if usable == nil {
                        pass.failure = profile.signingIdentity(among: identities) == nil
                            ? StepFailure(.signing, "the keychain has no key for the certificate of the new profile")
                            : StepFailure(.rejected, "Apple handed out the profile the phone refused before")
                        log.write("the new profile cannot be used: \(pass.failure?.detail ?? "")")
                        pass.state.holds["profile"] = now.addingTimeInterval(Self.profileHold)
                    } else if !pass.manual, let expiry = snapshot.installed?.expiry,
                              profile.expiry.timeIntervalSince(expiry) <= Planner.worthInstalling {
                        // Apple gave no later profile than the phone already has: asking again right away will not either.
                        pass.state.holds["profile"] = now.addingTimeInterval(Self.profileHold)
                    }
                }
            case .failure(let failure):
                pass.failure = failure
                log.write("profile step failed (\(failure.kind.rawValue)): \(failure.detail)")
                switch failure.kind {
                case .accountMissing, .accountSession:
                    // Read after the step: Xcode may have dropped the account in it, and that list is the one to
                    // compare with when deciding that the user has done something about it.
                    let listed = XcodeAccounts.identifiers(in: services.accounts.accountLists())
                    let account = pass.state.account
                    let restorable = listed.isEmpty && account.remembered != nil && !account.restoreFailed
                        && (account.restoredAt == nil || account.restoreVerified)
                    if failure.kind == .accountMissing && restorable && !pass.record.restoreTried && !pass.record.accountRetried {
                        pass.record.accountRetried = true
                        // Xcode dropped the account in this very step, and it has not been put back since it last
                        // worked: the planner puts it back (once Xcode is not running) and asks once more.
                        log.write("Xcode has no account for the team now; it will be put back and asked once more")
                        if registering { pass.record.registrationTried = false } else { pass.record.profileTried = false }
                        pass.failure = nil
                    } else {
                        pass.state.account.trouble = failure.kind
                        pass.state.account.troubleSince = now
                        pass.state.account.listAtTrouble = listed
                        pass.state.account.xcodeSeenSinceTrouble = false
                        // Put back, and gone again: putting it back does not help. Recorded now rather than at the
                        // next pass, so that a sign-in in between is seen for what it is.
                        if listed.isEmpty && account.restoredAt != nil && !account.restoreVerified {
                            pass.state.account.restoreFailed = true
                        }
                    }
                case .macLocked, .cancelled:
                    break
                case .unregistered:
                    if registering {
                        pass.state.holds["profile"] = now.addingTimeInterval(Self.profileHold)
                    } else {
                        pass.failure = nil
                        pass.record.needsRegistration = true
                        pass.state.unregisteredDevice = pass.udid
                    }
                case .timeout, .network:
                    pass.state.holds["profile"] = now.addingTimeInterval(Self.shortHold)
                default:
                    pass.state.holds["profile"] = now.addingTimeInterval(Self.profileHold)
                }
            }

        case .build(let commit):
            onStage?(.building)
            log.write("building \(Texts.short(commit))")
            switch pass.builder.build(commit, cancel: cancel) {
            case .success:
                pass.did.append("build")
                pass.state.holds["build:" + commit] = nil
                if pass.state.badCommit == commit {
                    pass.state.badCommit = nil
                    pass.state.badCommitAt = nil
                }
                // A build that is not where it should be must not be asked for again and again.
                if pass.builder.cachedApp(for: commit) == nil { pass.record.buildFailed.insert(commit) }
            case .failure(let failure):
                pass.record.buildFailed.insert(commit)
                pass.failure = failure
                log.write("build of \(Texts.short(commit)) failed (\(failure.kind.rawValue)): \(failure.detail)")
                if failure.kind == .cancelled { break }
                if failure.kind == .compile && commit != snapshot.installed?.commit {
                    pass.state.badCommit = commit
                    pass.state.badCommitAt = now
                } else {
                    pass.state.holds["build:" + commit] = now.addingTimeInterval(failure.kind == .timeout ? Self.shortHold : Self.profileHold)
                }
            }

        case .install(let commit):
            pass.record.installTried = true
            install(commit, pass, snapshot, cancel: cancel)

        case .forget:
            log.write("the app is no longer on the phone: it is not kept there any more")
            pass.state.phone = SignerState.Phone()
            pass.state.rejections = 0
            pass.state.rejectedProfile = nil
            pass.did.append("forget")
        }
    }

    private func askPhone(_ pass: Pass, _ snapshot: Snapshot) {
        guard let udid = pass.udid else {
            pass.phone = .unreachable
            return
        }
        let urgent = snapshot.hoursLeft.map { $0 < pass.config.urgentHoursLeft } ?? false
        // The list of paired devices comes at once and says when a phone is out of reach; asking the phone itself
        // then takes a minute to fail. With time running out, or a person waiting, it is asked anyway.
        if !pass.manual && !urgent, case .success(let list) = services.devices.devices(),
           let device = list.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }), device.tunnelState == "unavailable" {
            pass.phone = .unreachable
            return
        }
        switch services.devices.apps(on: udid) {
        case .failure(let failure):
            pass.phone = .unreachable
            let read = FailureReader.device(failure.message, timedOut: failure.timedOut)
            log.write("the phone did not answer (\(read.kind.rawValue)): \(read.detail)")
            // Not merely out of reach: something the user has to do on the phone.
            if read.kind == .developerMode || read.kind == .phoneLocked { pass.failure = read }
        case .success(let apps):
            guard let app = apps.first(where: { $0.bundleID == snapshot.bundleID }) else {
                pass.phone = .reachable(installed: false, running: false)
                return
            }
            var running = true
            // Cannot tell whether it is open: as if it were, so that it is not closed under the user's fingers.
            if case .success(let executables) = services.devices.runningExecutables(on: udid) {
                running = DeviceControl.isRunning(appAt: app.url, executables: executables)
            }
            pass.phone = .reachable(installed: true, running: running)
        }
    }

    /// Writes the remembered account list back into Xcode's preferences. Only with the screen unlocked, Xcode not
    /// running and the list still empty; whether the account works is found out by the profile step that follows.
    private func restoreAccount(_ pass: Pass) {
        guard services.session.state().accountReadable, !services.accounts.isXcodeRunning(),
              let remembered = XcodeAccounts.decode(pass.state.account.remembered),
              !XcodeAccounts.identifiers(in: remembered).isEmpty else {
            log.write("the account list was not put back: the Mac is locked, Xcode is running, or nothing is remembered")
            return
        }
        let current = services.accounts.accountLists()
        guard XcodeAccounts.identifiers(in: current).isEmpty else { return }
        if services.accounts.setAccountLists(XcodeAccounts.restored(current: current, remembered: remembered)) {
            pass.state.account.restoredAt = services.now()
            pass.state.account.restoreVerified = false
            pass.did.append("restore")
            log.write("put Xcode's account list back (\(XcodeAccounts.identifiers(in: remembered).count) account(s))")
        } else {
            log.write("could not write Xcode's account list")
        }
    }

    private func install(_ commit: String, _ pass: Pass, _ snapshot: Snapshot, cancel: CancelToken?) {
        let now = services.now()
        guard let team = pass.team, let udid = pass.udid, let bundleID = snapshot.bundleID, let profile = snapshot.profile,
              let identity = profile.signingIdentity(among: pass.identities), let app = pass.builder.cachedApp(for: commit) else {
            pass.failure = StepFailure(.unknown, "nothing to install: the build, the profile or the signing key is missing")
            return
        }
        onStage?(.signing)
        let signed: URL
        switch pass.signer.sign(unsignedApp: app, bundleID: bundleID, team: team, profile: profile, identity: identity, cancel: cancel) {
        case .success(let url):
            signed = url
        case .failure(let failure):
            pass.failure = failure
            log.write("signing failed (\(failure.kind.rawValue)): \(failure.detail)")
            if failure.kind != .cancelled { pass.state.holds["install"] = now.addingTimeInterval(Self.installHold) }
            return
        }
        defer { try? FileManager.default.removeItem(at: signed.deletingLastPathComponent()) }
        onStage?(.installing)
        log.write("installing \(Texts.short(commit))")
        let result = services.devices.install(app: signed, on: udid, cancel: cancel)
        guard result.succeeded else {
            let failure = FailureReader.device(result.output, timedOut: result.timedOut, cancelled: result.cancelled)
            pass.failure = failure
            log.write("install failed (\(failure.kind.rawValue)): \(failure.detail)")
            switch failure.kind {
            case .cancelled:
                break
            case .rejected:
                pass.state.rejections += 1
                if pass.state.rejections == 1 {
                    // It may be this profile: not signed with again, and another is asked for.
                    pass.state.rejectedProfile = profile.uuid
                    pass.state.holds["install"] = now.addingTimeInterval(Self.installHold)
                } else {
                    // Another profile fared no better, so it is not the profile: Apple is not asked for more of
                    // them, and the phone is tried again only now and then.
                    pass.state.holds["install"] = now.addingTimeInterval(Self.profileHold)
                }
            default:
                pass.state.holds["install"] = now.addingTimeInterval(result.timedOut ? Self.shortHold : Self.installHold)
            }
            return
        }
        let previous = snapshot.installed?.commit
        var phone = SignerState.Phone()
        phone.wanted = true
        phone.commit = commit
        phone.expiry = profile.expiry
        phone.installedAt = now
        phone.udid = udid
        phone.bundleID = bundleID
        pass.state.phone = phone
        pass.state.holds["install"] = nil
        pass.state.rejections = 0
        pass.phone = .reachable(installed: true, running: false)
        pass.installed = (commit, profile.expiry, previous)
        pass.did.append("install")
        // What had been reported is over; a new problem is reported anew.
        pass.hadTrouble = pass.state.notified.keys.contains(where: Self.isProblem)
        pass.state.notified = pass.state.notified.filter { $0.key == "fetch" || $0.key.hasPrefix("bad-") }
        log.write("installed \(Texts.short(commit)), signed until \(Texts.dateTime(profile.expiry))")
    }

    /// The kinds of notice that report something in the way (as opposed to good news).
    private static func isProblem(_ kind: String) -> Bool {
        ["urgent", "expired", "account", "account-restorable", "setup"].contains(kind) || kind.hasPrefix("fail-")
    }

    // MARK: The end of a pass

    private func finish(_ pass: Pass) -> PassResult {
        let now = services.now()
        var result = PassResult()
        result.need = pass.need
        result.waits = pass.waits
        result.did = pass.did
        result.failure = pass.failure
        result.cancelled = pass.cancelled
        // Nothing is kept on the phone and nobody asked: nothing to say (what the last real pass said stays).
        let quiet = !pass.manual && !pass.state.phone.wanted && pass.did.isEmpty
        if !quiet {
            let (text, failed) = outcome(pass, now: now)
            result.text = text
            result.failed = failed
            result.notices = notices(pass, text: text, failed: failed, now: now)
            pass.state.last = SignerState.LastRun(at: now, text: text, failed: failed)
            var summary = "pass (\(pass.intent.rawValue)): did [\(pass.did.joined(separator: ", "))], due \(pass.need.rawValue)"
            if !pass.waits.isEmpty { summary += ", waiting for \(pass.waits.map { "\($0)" }.joined(separator: ", "))" }
            if let failure = pass.failure { summary += ", failed (\(failure.kind.rawValue))" }
            // The timer's passes that find nothing new say so once, not every twenty minutes.
            if pass.manual || !pass.did.isEmpty || summary != lastSummary { log.write(summary) }
            lastSummary = summary
        }
        pass.builder.prune(keeping: Set([pass.state.phone.commit, pass.state.head].compactMap { $0 }))
        pass.state.holds = pass.state.holds.filter { $0.value > now }
        return result
    }

    private func outcome(_ pass: Pass, now: Date) -> (text: String, failed: Bool) {
        if let done = pass.installed {
            let until = Texts.dateTime(done.expiry)
            if done.previous == nil {
                return ("已安装到 iPhone（\(Texts.short(done.commit))），签名到 \(until)。第一次安装后，要在 iPhone 的「设置 → 通用 → VPN 与设备管理」里信任开发者。", false)
            }
            if done.previous != done.commit { return ("已更新到 \(Texts.short(done.commit))，签名到 \(until)", false) }
            return ("已续签，签名到 \(until)", false)
        }
        if pass.cancelled { return ("已取消", false) }
        if pass.did.contains("forget") { return ("手机上的 App 已被删除，不再自动续签", false) }
        if let failure = pass.failure { return (Texts.failure(failure), true) }
        if pass.need != .nothing {
            guard let wait = pass.waits.first else { return ("这次没有完成，稍后会自动再试", pass.manual) }
            return (wait.text(now: now), pass.manual)
        }
        if let wait = pass.waits.first, case .badCommit = wait { return (wait.text(now: now), false) }
        let left = pass.last?.hoursLeft.flatMap { $0 > 0 ? "签名还剩 " + Texts.duration(hours: $0) : nil }
        if pass.intent == .update, let head = pass.state.head, head == pass.last?.installed?.commit {
            return ("已是最新版本（\(Texts.short(head))）" + (left.map { "，" + $0 } ?? ""), false)
        }
        if let left { return ("不需要续签，" + left, false) }
        return ("没有需要做的", false)
    }

    /// What to tell the user outside the menu. A person who asked gets the answer whatever it is; the timer's passes
    /// speak up only for an update, for something only the user can fix, and when time is running out.
    private func notices(_ pass: Pass, text: String, failed: Bool, now: Date) -> [Notice] {
        var out: [Notice] = []
        func post(_ kind: String, _ title: String, _ body: String, action: Notice.Action = .none, everyHours hours: Double = 0) {
            if hours > 0, let last = pass.state.notified[kind], now.timeIntervalSince(last) < hours * 3600 { return }
            pass.state.notified[kind] = now
            out.append(Notice(kind: kind, title: title, body: body, action: action))
        }
        let accountFailed = pass.failure.map { $0.kind == .accountMissing || $0.kind == .accountSession } ?? false

        if pass.manual {
            if pass.cancelled { return [] }
            var action = pass.waits.first?.action ?? .none
            if accountFailed { action = .openXcode }
            let title = pass.installed != nil ? "Bilioverseas 已装好" : (failed ? "续签没有完成" : "Bilioverseas 续签")
            out.append(Notice(kind: "manual", title: title, body: text, action: action))
            return out
        }

        if let done = pass.installed {
            if done.previous == nil {
                post("installed", "Bilioverseas 已装好", text)
            } else if done.previous != done.commit {
                post("updated", "Bilioverseas 已更新", text)
            } else if pass.hadTrouble {
                post("renewed", "Bilioverseas 已续签", text)
            }
            return out
        }
        if pass.did.contains("forget") {
            post("forgot", "不再自动续签", "手机上的 Bilioverseas 已被删除。想重新装上，点菜单里的「安装到 iPhone」。")
            return out
        }

        if accountFailed, let failure = pass.failure {
            post("account", "需要重新登录 Apple ID", Texts.failure(failure), action: .openXcode, everyHours: 24)
        } else if let failure = pass.failure, let advice = failure.kind.advice,
                  ![.macLocked, .compile, .cancelled].contains(failure.kind) {
            post("fail-" + failure.kind.rawValue, "续签没有完成", advice, everyHours: 6)
        }
        for wait in pass.waits {
            switch wait {
            case .badCommit(let commit):
                post("bad-" + commit, "新版本编译不过", wait.text(now: now), everyHours: 24 * 30)
            case .accountMissing(restorable: true):
                if pass.need != .nothing {
                    post("account-restorable", "续签需要先退出 Xcode", wait.text(now: now), action: .quitXcode, everyHours: 24)
                }
            case .accountMissing(restorable: false), .accountTrouble:
                if pass.need != .nothing {
                    post("account", "需要重新登录 Apple ID", wait.text(now: now), action: .openXcode, everyHours: 24)
                }
            case .noTeam, .noPhone:
                post("setup", "续签还没设置好", wait.text(now: now), action: wait.action, everyHours: 24)
            default:
                break
            }
        }

        // Time is running out and something is in the way: say what, even if it is only "unlock the Mac".
        if pass.need != .nothing, let hours = pass.last?.hoursLeft {
            let reason = pass.waits.first?.text(now: now) ?? pass.failure.map(Texts.failure) ?? text
            if hours <= 0 {
                post("expired", "签名已过期", "Bilioverseas 现在打不开了。" + reason, action: pass.waits.first?.action ?? .none, everyHours: 24)
            } else if hours < pass.config.urgentHoursLeft {
                post("urgent", "签名快到期了", "还剩 \(Texts.duration(hours: hours))。" + reason, action: pass.waits.first?.action ?? .none, everyHours: 6)
            }
        }
        if pass.config.autoUpdate, let since = pass.state.fetchFailingSince, now.timeIntervalSince(since) > 24 * 3600 {
            post("fetch", "检查不了更新", "已经一天连不上 GitHub，检查不了有没有新版本。", everyHours: 72)
        }
        return out
    }

    // MARK: Outside a pass

    /// Where things stand, for the menu and `status`. Reads files and preferences; nothing is asked of the phone,
    /// the network or Xcode's account, and nothing is written.
    public func status() -> StatusReport {
        let pass = Pass(intent: .auto, config: config(), state: state(), services: services, profiles: profiles)
        let teams = services.accounts.teamsByAccount()
        let listed = XcodeAccounts.identifiers(in: services.accounts.accountLists())
        pass.team = Self.team(config: pass.config, kept: profiles.profiles(in: profiles.folder), teams: teams, accounts: listed)
        let devices = knownDevices
        if let udid = pass.config.deviceUDID, !udid.isEmpty {
            pass.udid = udid
        } else if let udid = pass.state.phone.udid {
            pass.udid = udid
        } else if let devices, devices.count == 1 {
            pass.udid = devices[0].udid
        }
        if listed.isEmpty, pass.state.account.remembered == nil, !teams.isEmpty {
            // What the first pass will remember from Xcode's team records (`keepAccount`); not saved here.
            pass.state.account.remembered = XcodeAccounts.encode(XcodeAccounts.lists(for: teams.keys.sorted()))
        }
        let snapshot = self.snapshot(pass)
        // What would be in the way of what is due, were the build made and the phone in reach (those are found out
        // by a pass, not here). Until the app is kept on the phone, what matters is what stands between the user and
        // 「安装到 iPhone」.
        var probe = snapshot
        probe.builds.formUnion([snapshot.head, snapshot.installed?.commit].compactMap { $0 })
        probe.phone = .reachable(installed: snapshot.installed != nil, running: false)
        let decision = Planner.next(probe, intent: pass.state.phone.wanted ? .auto : .install)
        let name = pass.team.flatMap { team in teams.values.flatMap { $0 }.first { $0.id == team }?.name }
        var report = StatusReport(snapshot: snapshot, decision: decision, teamName: name.flatMap { $0.isEmpty ? nil : $0 })
        report.devicesListed = devices != nil
        return report
    }

    /// Another process (or another thread of this one) is in the middle of a pass.
    public func isBusy() -> Bool {
        guard let lock = FileLock(paths.lock) else { return true }
        lock.unlock()
        return false
    }

    /// The iPhones and iPads paired with this Mac (takes a second or two).
    public func pairedDevices() -> [Device] {
        guard case .success(let list) = services.devices.devices() else { return knownDevices ?? [] }
        knownDevices = list
        return list
    }

    /// Builds the newest commit if it is not built yet (no account, no phone) and returns the commit.
    public func buildHead(cancel: CancelToken? = nil) -> Result<String, StepFailure> {
        prepared(cancel: cancel) { commit, _ in .success(commit) }
    }

    /// The unsigned build of the newest commit packed as an IPA, for AltStore and the like to sign themselves.
    /// `folder`: where to put it; by default `exports/` in the data folder.
    public func exportIPA(to folder: URL? = nil, cancel: CancelToken? = nil) -> Result<URL, StepFailure> {
        prepared(cancel: cancel) { [self] commit, app in
            onStage?(.exporting)
            let signer = AppSigner(runner: services.runner, paths: paths, log: log)
            return signer.exportIPA(unsignedApp: app, to: folder ?? paths.root.appendingPathComponent("exports", isDirectory: true),
                                    name: "Bilioverseas-" + Texts.short(commit))
        }
    }

    /// Fetches the branch, makes sure its newest commit is built and hands the build to `then`; all of it under the
    /// same lock as a pass, and with the stage reported until it has ended.
    private func prepared<T>(cancel: CancelToken?, then: (String, URL) -> Result<T, StepFailure>) -> Result<T, StepFailure> {
        try? paths.createFolders()
        guard let lock = FileLock(paths.lock) else { return .failure(StepFailure(.busy, "another pass is running")) }
        defer { lock.unlock() }
        let release = services.wake.hold(display: false, reason: "Bilioverseas 续签正在编译")
        defer { release() }
        onStage?(.fetching)
        defer { onStage?(nil) }
        stateFile.keepUnreadableAside()
        let pass = Pass(intent: .update, config: config(), state: state(), services: services, profiles: profiles)
        refreshHead(pass, cancel: cancel)
        defer { try? stateFile.save(pass.state) }
        guard let commit = pass.state.head ?? pass.state.phone.commit else {
            return .failure(pass.failure ?? StepFailure(.network, "the branch could not be fetched"))
        }
        onStage?(.building)
        return pass.builder.build(commit, cancel: cancel).flatMap { then(commit, $0) }
    }

    /// Asks Xcode to quit (a normal quit) and waits until it has; false when it is still running after `seconds`
    /// (it may be asking about unsaved work) or the wait was cancelled.
    public func quitXcode(waiting seconds: TimeInterval = 20, cancel: CancelToken? = nil) -> Bool {
        guard services.accounts.isXcodeRunning() else { return true }
        _ = services.accounts.askXcodeToQuit()
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, cancel?.isCancelled != true {
            if !services.accounts.isXcodeRunning() { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return !services.accounts.isXcodeRunning()
    }
}
