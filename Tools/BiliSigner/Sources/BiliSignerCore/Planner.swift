import Foundation

/// What the user (or the timer) asked a pass to do.
public enum Intent: String, Equatable {
    /// The timer, an unlock, a wake: renew and update as configured, never disturbing the user.
    case auto
    /// 「立即续签」: a fresh signature for what is on the phone.
    case renew
    /// 「检查并安装更新」: the newest commit, now, even if the app is open on the phone.
    case update
    /// 「安装到手机」: put the app on the phone and keep it there from now on.
    case install
}

/// The phone, as far as a pass has found out.
public enum PhoneStatus: Equatable {
    /// Not asked yet in this pass (asking takes seconds, or a minute when it is out of reach).
    case unknown
    case unreachable
    case reachable(installed: Bool, running: Bool)
}

/// Everything a decision depends on, gathered at one moment.
public struct Snapshot: Equatable {
    public var now: Date
    public var config: SignerConfig
    public var state: SignerState
    public var session: SessionState
    /// The accounts in Xcode's list right now.
    public var accounts: [String]
    public var xcodeRunning: Bool
    /// The team to sign for; nil when neither the config, a profile nor Xcode names one.
    public var team: String?
    /// The phone's UDID; nil when none is chosen and there is not exactly one paired.
    public var udid: String?
    /// The profile that could sign right now: valid, for this app, listing the phone, its certificate's key at hand.
    public var profile: ProvisioningProfile?
    /// The newest commit of the branch, as far as known.
    public var head: String?
    public var phone: PhoneStatus
    /// Commits with a kept unsigned build.
    public var builds: Set<String>

    public init(now: Date, config: SignerConfig, state: SignerState, session: SessionState, accounts: [String],
                xcodeRunning: Bool, team: String?, udid: String?, profile: ProvisioningProfile?, head: String?,
                phone: PhoneStatus, builds: Set<String>) {
        self.now = now
        self.config = config
        self.state = state
        self.session = session
        self.accounts = accounts
        self.xcodeRunning = xcodeRunning
        self.team = team
        self.udid = udid
        self.profile = profile
        self.head = head
        self.phone = phone
        self.builds = builds
    }

    public var bundleID: String? { team.map(config.resolvedBundleID(team:)) }
    /// The copy this tool put on this phone, if it did.
    public var installed: SignerState.Phone? { state.installed(udid: udid, bundleID: bundleID) }
    /// Hours until the copy on the phone stops opening; nil when there is none.
    public var hoursLeft: Double? { installed?.expiry.map { $0.timeIntervalSince(now) / 3600 } }
}

/// What a pass has already done or failed at, so that the same step is not proposed twice in one pass.
public struct PassRecord: Equatable {
    public var profileTried = false
    /// The profile that came back does not list the phone: the phone has to be registered with the team.
    public var needsRegistration = false
    public var registrationTried = false
    public var restoreTried = false
    public var buildFailed: Set<String> = []
    public var installTried = false
    /// Xcode dropped the account during the profile step and the step was allowed one more go.
    public var accountRetried = false

    public init() {}
}

public enum Step: Equatable {
    /// Find out whether the phone answers, and whether the app is on it and running.
    case askPhone
    /// Write the remembered account list back into Xcode's preferences.
    case restoreAccount
    /// Get a fresh profile from Apple (`registering`: and register the phone with the team).
    case profile(registering: Bool)
    case build(String)
    /// Sign the kept build of the commit with the profile at hand and install it.
    case install(String)
    /// The app is no longer on the phone: the user deleted it, so stop keeping it.
    case forget
}

/// Something in the way of what is due. The status line and the notifications are made from these.
public enum Wait: Equatable {
    /// A new profile needs the Mac unlocked (and, unattended, somebody at it).
    case macLocked
    /// Xcode's account list is empty. `restorable`: the tool can put it back once Xcode is quit.
    case accountMissing(restorable: Bool)
    /// The last try failed on the account and nothing has changed since.
    case accountTrouble(FailureKind)
    case phoneUnreachable
    /// The app is open on the phone; installing would close it.
    case appInUse
    /// Tried not long ago; again after the time.
    case held(step: String, until: Date)
    case noTeam
    case noPhone
    case noBuild(String)
    /// The newest commit does not compile; the phone keeps the older one.
    case badCommit(String)
}

public enum Need: String, Equatable {
    case nothing, renew, update, install
}

public enum Decision: Equatable {
    case step(Step)
    /// Nothing (more) to do now. `need`: what is still due; `waits`: what it is waiting for.
    case done(need: Need, waits: [Wait])
}

public enum Planner {
    /// A stored profile this much fresher than the one on the phone is worth installing.
    static let worthInstalling: TimeInterval = 24 * 3600
    /// 「立即续签」 asks Apple again unless the profile at hand is younger than a day.
    static let youngProfileHours: Double = 144

    public static func next(_ s: Snapshot, intent: Intent, record: PassRecord = PassRecord()) -> Decision {
        let manual = intent != .auto
        // Nothing is put on a phone by itself: only once the user asked for it (「安装到手机」).
        if !manual && !s.state.phone.wanted { return .done(need: .nothing, waits: []) }
        guard s.team != nil else { return .done(need: need(intent, s), waits: [.noTeam]) }
        guard s.udid != nil else { return .done(need: need(intent, s), waits: [.noPhone]) }
        let installed = s.installed

        // The user deleted the app on the phone: no longer kept there (an explicit request puts it back).
        if !manual, installed != nil, case .reachable(installed: false, _) = s.phone { return .step(.forget) }

        // What should be on the phone, and why.
        let hoursLeft = s.hoursLeft
        let renewalDue = hoursLeft.map { $0 < s.config.renewWhenHoursLeft } ?? true
        let target: String
        let due: Need
        switch intent {
        case .install:
            guard let commit = s.head ?? installed?.commit else { return .done(need: .install, waits: [.noBuild("")]) }
            (target, due) = (commit, .install)
        case .update:
            guard let commit = s.head ?? installed?.commit else { return .done(need: .update, waits: [.noBuild("")]) }
            (target, due) = (commit, commit == installed?.commit ? .renew : .update)
        case .renew:
            guard let commit = installed?.commit ?? s.head else { return .done(need: .renew, waits: [.noBuild("")]) }
            (target, due) = (commit, .renew)
        case .auto:
            let newer = s.head.flatMap { $0 != installed?.commit && $0 != s.state.badCommit ? $0 : nil }
            // A newer commit whose build cannot be had right now (it just failed for a reason other than the code)
            // must not keep the copy on the phone from being renewed: that needs no build at all.
            let stuck = newer.map { commit in
                !s.builds.contains(commit) && (record.buildFailed.contains(commit) || s.state.held("build:" + commit, at: s.now) != nil)
            } ?? false
            let renewInstead = stuck && s.config.autoRenew && renewalDue && installed?.commit != nil
            if s.config.autoUpdate, let newer, !renewInstead {
                (target, due) = (newer, installed == nil ? .install : .update)
            } else if installed == nil, let commit = s.head, commit != s.state.badCommit {
                // Wanted on the phone but not there yet (an install that could not finish).
                (target, due) = (commit, .install)
            } else if s.config.autoRenew, renewalDue, let commit = installed?.commit {
                (target, due) = (commit, .renew)
            } else {
                let waits: [Wait] = s.head.flatMap { $0 == s.state.badCommit && $0 != installed?.commit ? [.badCommit($0)] : nil } ?? []
                return .done(need: .nothing, waits: waits)
            }
        }

        // The profile to sign with. `fresh`: it would give the phone noticeably more time than it has.
        let profile = s.profile
        let usable = profile.map { $0.hoursLeft(at: s.now) > 1 } ?? false
        let fresh: Bool = {
            guard let profile, usable else { return false }
            if intent == .renew { return profile.hoursLeft(at: s.now) > youngProfileHours }
            guard let expiry = installed?.expiry else { return profile.hoursLeft(at: s.now) > 24 }
            return profile.expiry.timeIntervalSince(expiry) > worthInstalling
        }()
        let wantsFresh = intent == .renew || renewalDue
        var waits: [Wait] = []
        // A new profile is called for and cannot be had right now.
        var profileMissing = false

        if wantsFresh ? !fresh : !usable {
            switch profileStep(s, manual: manual, record: record) {
            case .step(let step): return .step(step)
            case .done(_, let blocked):
                waits += blocked
                profileMissing = true
            }
        }

        // Is there anything to install with what is at hand? (An update goes in with the profile there is; the
        // renewal follows when a new one can be had.)
        let gain = profile.map { p in installed?.expiry.map { p.expiry.timeIntervalSince($0) > 3600 } ?? true } ?? false
        let worth = usable && (target != installed?.commit || gain || (intent == .install && installed == nil))
        // The build can be made ahead of the profile: it needs neither the account nor the phone.
        if !s.builds.contains(target) {
            if record.buildFailed.contains(target) {
                return .done(need: due, waits: waits + [target == s.state.badCommit ? .badCommit(target) : .noBuild(target)])
            }
            if worth || profileMissing {
                // A build that just failed for a reason other than the code (Xcode, the disk) is not tried every pass.
                if !manual, let until = s.state.held("build:" + target, at: s.now) {
                    return .done(need: due, waits: waits + [.held(step: "build", until: until)])
                }
                return .step(.build(target))
            }
        }
        guard worth else { return .done(need: profileMissing ? due : .nothing, waits: waits) }
        if record.installTried { return .done(need: due, waits: waits) }
        if !manual, let until = s.state.held("install", at: s.now) {
            return .done(need: due, waits: waits + [.held(step: "install", until: until)])
        }
        switch s.phone {
        case .unknown:
            return .step(.askPhone)
        case .unreachable:
            return .done(need: due, waits: waits + [.phoneUnreachable])
        case .reachable(_, let running):
            let urgent = hoursLeft.map { $0 < s.config.urgentHoursLeft } ?? false
            if !manual && running && !urgent { return .done(need: due, waits: waits + [.appInUse]) }
            return .step(.install(target))
        }
    }

    /// What is due when the pass cannot even start (no team, no phone).
    private static func need(_ intent: Intent, _ s: Snapshot) -> Need {
        switch intent {
        case .auto: return s.installed == nil ? .install : .renew
        case .renew: return .renew
        case .update: return .update
        case .install: return .install
        }
    }

    /// A new profile is called for: the step that gets it, or what is in the way.
    private static func profileStep(_ s: Snapshot, manual: Bool, record: PassRecord) -> Decision {
        // The profile that came back does not list the phone: once more, registering it, which needs it connected.
        if record.needsRegistration {
            if record.registrationTried { return .done(need: .renew, waits: []) }
            switch s.phone {
            case .unknown: return .step(.askPhone)
            case .unreachable: return .done(need: .renew, waits: [.phoneUnreachable])
            case .reachable: break
            }
        } else if record.profileTried {
            return .done(need: .renew, waits: [])
        }
        if !manual, let until = s.state.held("profile", at: s.now) {
            return .done(need: .renew, waits: [.held(step: "profile", until: until)])
        }
        if Provisioner.blocked(s.session, attended: manual) != nil {
            return .done(need: .renew, waits: [.macLocked])
        }
        let account = s.state.account
        if s.accounts.isEmpty, account.remembered != nil, !account.restoreFailed, !record.restoreTried {
            // Put the account back first; with Xcode running that has to wait (it would overwrite the list).
            if !s.xcodeRunning { return .step(.restoreAccount) }
            return .done(need: .renew, waits: [.accountMissing(restorable: true)])
        }
        if !manual, let trouble = account.trouble {
            return .done(need: .renew, waits: [s.accounts.isEmpty ? .accountMissing(restorable: false) : .accountTrouble(trouble)])
        }
        return .step(.profile(registering: record.needsRegistration))
    }
}
