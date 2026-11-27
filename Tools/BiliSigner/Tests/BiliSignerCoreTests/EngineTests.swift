import XCTest
@testable import BiliSignerCore

/// Whole passes against a made-up Mac: scripted commands, an in-memory copy of Xcode's preferences, a phone that
/// answers as the test says. What matters most: when the account is touched, and when it is not.
final class EngineTests: XCTestCase {
    private var folder: URL!
    private var paths: SignerPaths!
    private var cache: URL!
    private var runner: FakeRunner!
    private var session: FakeSession!
    private var wake: FakeWake!
    private var accounts: FakeAccounts!
    private var devices: FakeDevices!
    private var now = Fixtures.now
    private let old = String(repeating: "a", count: 40)
    private let new = String(repeating: "b", count: 40)
    private let git = "/usr/bin/git"
    private var manager: FileManager { .default }

    override func setUp() {
        folder = Fixtures.temporaryFolder(self)
        paths = SignerPaths(root: folder.appendingPathComponent("root"))
        cache = folder.appendingPathComponent("xcode-cache")
        try! manager.createDirectory(at: cache, withIntermediateDirectories: true)
        runner = FakeRunner()
        session = FakeSession()
        wake = FakeWake()
        accounts = FakeAccounts()
        devices = FakeDevices()
        now = Fixtures.now

        // The tool's own XcodeGen is there, and so is the clone.
        try! manager.createDirectory(at: paths.xcodegen.deletingLastPathComponent(), withIntermediateDirectories: true)
        manager.createFile(atPath: paths.xcodegen.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        try! manager.createDirectory(at: paths.repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        runner.when("xcodegen", "generate", result: CommandResult(status: 0))
        runner.when("security", "find-identity", result: CommandResult(status: 0, output: """
              1) \(Fixtures.certificateSHA1) "Apple Development: someone (ABCDE12345)"
                 1 valid identities found
            """))
        runner.when("/usr/bin/codesign", result: CommandResult(status: 0))
        runner.when(git, "remote", result: CommandResult(status: 0))
        runner.when(git, "fetch", result: CommandResult(status: 0))
        runner.when(git, "log", result: CommandResult(status: 0, output: "a change\n"))
        branch(at: old)

        accounts.lists = XcodeAccounts.lists(for: ["ACCOUNT"])
        accounts.teams = ["ACCOUNT": [XcodeTeam(id: Fixtures.team, name: "Someone (Personal Team)")]]
        var config = SignerConfig()
        config.bundleID = Fixtures.bundleID
        config.deviceUDID = Fixtures.udid
        try! JSONFile<SignerConfig>(paths.config).save(config)
    }

    // MARK: The made-up Mac

    private func engine() -> Engine {
        let services = EngineServices(runner: runner, paths: paths, session: session, wake: wake, accounts: accounts,
                                      devices: devices, log: SignerLog(file: nil), now: { [unowned self] in self.now })
        return Engine(services, xcodeProfileFolders: [cache])
    }

    private var state: SignerState { JSONFile<SignerState>(paths.state).load(default: SignerState()) }

    private func save(_ state: SignerState) { try! JSONFile<SignerState>(paths.state).save(state) }

    private func branch(at head: String) {
        runner.when(git, "rev-parse", result: CommandResult(status: 0, output: head + "\n"))
    }

    /// The app (commit `old`) is on the phone with `hoursLeft` to go. `fetched`: the branch was looked at just now.
    private func onThePhone(hoursLeft: Double, fetched: Bool = true) {
        var state = SignerState()
        state.phone.wanted = true
        state.phone.commit = old
        state.phone.expiry = now.addingTimeInterval(hoursLeft * 3600)
        state.phone.installedAt = now.addingTimeInterval((hoursLeft - 168) * 3600)
        state.phone.udid = Fixtures.udid
        state.phone.bundleID = Fixtures.bundleID
        state.head = old
        state.fetchedAt = fetched ? now : nil
        save(state)
    }

    @discardableResult
    private func keepProfile(expiresIn hours: Double) -> ProvisioningProfile {
        try! ProfileStore(folder: paths.profiles, xcodeFolders: [cache]).keep(Fixtures.profile(expiresIn: hours, now: now))
    }

    private func keepBuild(_ commit: String) {
        let app = paths.build(of: commit).appendingPathComponent("BiliOverseas.app")
        try! manager.createDirectory(at: app, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "io.github.bilioverseas.app", "CFBundleExecutable": "BiliOverseas"]
        try! PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: app.appendingPathComponent("Info.plist"))
    }

    private func appOnPhone(running: Bool = false) {
        let url = "file:///private/var/containers/Bundle/Application/1234/BiliOverseas.app/"
        devices.installedApps = .success([DeviceApp(bundleID: Fixtures.bundleID, name: "Bilioverseas", url: url)])
        devices.executables = .success(running ? [url + "BiliOverseas"] : ["file:///usr/libexec/something"])
    }

    private typealias Answer = (profile: Data?, output: String)

    /// What `xcodebuild -allowProvisioningUpdates` does each time it is asked; the last answer repeats.
    private func provisioning(_ answers: [() -> Answer]) {
        var remaining = answers
        runner.when(["xcodebuild", "-allowProvisioningUpdates"]) { command in
            let answer = remaining.count > 1 ? remaining.removeFirst() : remaining[0]
            let (profile, output) = answer()
            guard let profile else { return CommandResult(status: 65, output: output) }
            let derived = command.arguments[command.arguments.firstIndex(of: "-derivedDataPath")! + 1]
            let app = URL(fileURLWithPath: derived).appendingPathComponent("Build/Products/Debug-iphoneos/ProfileStub.app")
            try! FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try! profile.write(to: app.appendingPathComponent("embedded.mobileprovision"))
            return CommandResult(status: 0, output: output)
        }
    }

    /// Apple hands out a profile good for a week.
    private func fresh() -> Answer {
        (Fixtures.profilePlist(expiresIn: 168, now: now), "** BUILD SUCCEEDED **")
    }

    /// Xcode finds no usable account, and drops it from its list.
    private func noAccounts() -> Answer {
        accounts.lists = [:]
        return (nil, "error: No Accounts: Add a new account in Accounts settings.\n** BUILD FAILED **")
    }

    private var provisioningRuns: Int { runner.ran("xcodebuild", "-allowProvisioningUpdates").count }

    // MARK: Installing and renewing

    func testTheFirstInstallPutsTheAccountBackGetsAProfileSignsAndInstalls() {
        accounts.lists = nil        // Xcode has dropped the account; its team records remain
        keepBuild(old)
        provisioning([fresh])
        let result = engine().run(.install)

        XCTAssertEqual(result.did, ["restore", "profile", "install"])
        XCTAssertFalse(result.failed)
        XCTAssertEqual(accounts.writes.count, 1)
        XCTAssertEqual(XcodeAccounts.identifiers(in: accounts.writes.first), ["ACCOUNT"])
        XCTAssertEqual(provisioningRuns, 1)
        XCTAssertEqual(devices.installedBundleIDs, [Fixtures.bundleID], "installed under the phone copy's bundle ID")
        let state = self.state
        XCTAssertTrue(state.phone.wanted)
        XCTAssertEqual(state.phone.commit, old)
        XCTAssertEqual(state.phone.expiry, now.addingTimeInterval(168 * 3600))
        XCTAssertTrue(state.account.restoreVerified)
        XCTAssertNil(state.account.trouble)
        XCTAssertEqual(result.notices.map(\.kind), ["manual"])
        XCTAssertTrue(result.text.contains("已安装到 iPhone"))
        XCTAssertTrue(result.text.contains("信任"), "the first install needs the developer trusted on the phone")
        // The Mac is kept awake for the pass; its display only for the profile step.
        XCTAssertEqual(wake.held.map { $0.display }, [false, true])
        XCTAssertEqual(wake.released, 2)
    }

    func testAnUnattendedRenewalWaitsForTheMacToBeUnlocked() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        session.current = FakeSession.locked
        provisioning([fresh])

        var result = engine().run(.auto)
        XCTAssertEqual(result.need, .renew)
        XCTAssertEqual(result.waits, [.macLocked])
        XCTAssertEqual(provisioningRuns, 0, "the account is never touched while the screen is locked")
        XCTAssertTrue(accounts.writes.isEmpty)
        XCTAssertTrue(result.notices.isEmpty, "two days left: it will be done at the next unlock")
        XCTAssertFalse(result.failed)

        // With hours left the user is told what is needed, though not every twenty minutes.
        now = now.addingTimeInterval(40 * 3600)
        result = engine().run(.auto)
        XCTAssertEqual(result.notices.map(\.kind), ["urgent"])
        now = now.addingTimeInterval(20 * 60)
        XCTAssertTrue(engine().run(.auto).notices.isEmpty)
        XCTAssertEqual(provisioningRuns, 0)

        // Unlocked, with the user there: it renews, and says that the trouble is over.
        session.current = FakeSession.unlocked
        appOnPhone()
        result = engine().run(.auto)
        XCTAssertEqual(result.did, ["profile", "install"])
        XCTAssertEqual(state.phone.expiry, now.addingTimeInterval(168 * 3600))
        XCTAssertEqual(result.notices.map(\.kind), ["renewed"])
        XCTAssertTrue(result.text.contains("已续签"))
    }

    func testUnattendedItAlsoWaitsUntilSomebodyIsAtTheMac() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        session.current = SessionState(locked: false, displayAsleep: false, idleSeconds: 900, protectedDataAvailable: true)
        provisioning([fresh])
        XCTAssertEqual(engine().run(.auto).waits, [.macLocked])
        XCTAssertEqual(provisioningRuns, 0)
    }

    func testAQuietRenewalSaysNothing() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([fresh])
        let result = engine().run(.auto)
        XCTAssertEqual(result.did, ["profile", "install"])
        XCTAssertTrue(result.notices.isEmpty)
        // And the next one neither.
        now = now.addingTimeInterval(100 * 3600)
        XCTAssertTrue(engine().run(.auto).notices.isEmpty)
        XCTAssertEqual(provisioningRuns, 2)
    }

    func testAnUpdateGoesInWhileTheMacIsLockedWithTheProfileAtHand() {
        onThePhone(hoursLeft: 120, fetched: false)
        keepProfile(expiresIn: 120)
        keepBuild(new)
        branch(at: new)
        session.current = FakeSession.locked
        appOnPhone()
        provisioning([fresh])

        let result = engine().run(.auto)
        XCTAssertEqual(result.did, ["install"])
        XCTAssertEqual(provisioningRuns, 0)
        XCTAssertEqual(state.phone.commit, new)
        XCTAssertEqual(state.phone.expiry, Fixtures.now.addingTimeInterval(120 * 3600), "signed with the profile there was")
        XCTAssertEqual(result.notices.map(\.kind), ["updated"])
    }

    func testAnUpdateWaitsWhileTheAppIsOpenOnThePhoneUnlessAPersonAsked() {
        onThePhone(hoursLeft: 120, fetched: false)
        keepProfile(expiresIn: 120)
        keepBuild(new)
        branch(at: new)
        appOnPhone(running: true)

        var result = engine().run(.auto)
        XCTAssertEqual(result.waits, [.appInUse])
        XCTAssertTrue(devices.installs.isEmpty)
        result = engine().run(.update)
        XCTAssertEqual(result.did, ["install"])
        XCTAssertEqual(state.phone.commit, new)
    }

    // MARK: The account

    func testTheAccountListIsRememberedEvenWhenNothingIsKeptOnThePhone() {
        let result = engine().run(.auto)
        XCTAssertTrue(result.text.isEmpty)
        XCTAssertEqual(XcodeAccounts.identifiers(in: XcodeAccounts.decode(state.account.remembered)), ["ACCOUNT"])
        XCTAssertTrue(runner.ran(git).isEmpty, "nothing is fetched or built for a phone nobody asked to keep up")
        XCTAssertEqual(devices.appsAsked, 0)
    }

    func testAnAccountDroppedDuringTheStepIsPutBackAndAskedOnceMore() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([noAccounts, fresh])

        let result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 2)
        XCTAssertEqual(accounts.writes.count, 1)
        XCTAssertEqual(result.did, ["restore", "profile", "install"])
        XCTAssertNil(state.account.trouble)
        XCTAssertTrue(state.account.restoreVerified)
        XCTAssertFalse(result.failed)
    }

    func testWhenPuttingTheAccountBackDoesNotHelpTheUserIsAskedToSignInOnce() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([noAccounts])

        var result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 2, "once, and once more after putting the account back")
        XCTAssertEqual(accounts.writes.count, 1)
        XCTAssertEqual(state.account.trouble, .accountMissing)
        XCTAssertEqual(result.notices.map(\.kind), ["account"])
        XCTAssertEqual(result.notices.first?.action, .openXcode)
        XCTAssertTrue(result.failed)

        // Later passes leave the account alone and do not nag.
        now = now.addingTimeInterval(20 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 2)
        XCTAssertEqual(accounts.writes.count, 1)
        XCTAssertTrue(state.account.restoreFailed)
        XCTAssertEqual(result.waits, [.accountMissing(restorable: false)])
        XCTAssertTrue(result.notices.isEmpty)

        // The user signs in in Xcode: the next pass renews.
        accounts.lists = XcodeAccounts.lists(for: ["NEW"])
        provisioning([fresh])
        now = now.addingTimeInterval(20 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(result.did, ["profile", "install"])
        XCTAssertFalse(state.account.restoreFailed)
        XCTAssertNil(state.account.trouble)
        XCTAssertEqual(XcodeAccounts.identifiers(in: XcodeAccounts.decode(state.account.remembered)), ["NEW"])
    }

    func testAnExpiredSessionIsNotRetriedUntilTheUserHasBeenInXcode() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([{ (nil, "error: Your session has expired. Please log in.\n** BUILD FAILED **") }])

        _ = engine().run(.auto)
        XCTAssertEqual(state.account.trouble, .accountSession)
        XCTAssertTrue(accounts.writes.isEmpty, "the account is still listed: nothing to put back")
        now = now.addingTimeInterval(20 * 60)
        XCTAssertEqual(engine().run(.auto).waits, [.accountTrouble(.accountSession)])
        XCTAssertEqual(provisioningRuns, 1)

        // Xcode is opened (to sign in) and quit again: worth another try.
        accounts.running = true
        now = now.addingTimeInterval(20 * 60)
        _ = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1)
        accounts.running = false
        provisioning([fresh])
        now = now.addingTimeInterval(20 * 60)
        XCTAssertEqual(engine().run(.auto).did, ["profile", "install"])
    }

    func testWithXcodeRunningTheAccountIsNotPutBack() {
        accounts.lists = nil
        accounts.running = true
        keepBuild(old)
        provisioning([fresh])

        let result = engine().run(.install)
        XCTAssertTrue(accounts.writes.isEmpty)
        XCTAssertEqual(provisioningRuns, 0)
        XCTAssertEqual(result.waits, [.accountMissing(restorable: true)])
        XCTAssertEqual(result.notices.first?.action, .quitXcode)
        XCTAssertTrue(result.failed, "a person asked and it could not be done")
        XCTAssertTrue(state.phone.wanted, "asked for: carried on once Xcode has been quit")
    }

    func testAFailedProfileStepIsNotRepeatedEveryPass() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([{ (nil, "error: The network connection was lost.\n** BUILD FAILED **") }])

        _ = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1)
        XCTAssertNil(state.account.trouble)
        now = now.addingTimeInterval(20 * 60)
        let result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1)
        guard case .held(step: "profile", until: _)? = result.waits.first else { return XCTFail("expected a hold, got \(result.waits)") }

        // A person asking is not held back.
        provisioning([fresh])
        XCTAssertEqual(engine().run(.renew).did, ["profile", "install"])
    }

    func testASignInRightAfterAFailedRestoreLeavesTheNextLossRestorable() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([noAccounts])
        _ = engine().run(.auto)     // dropped, put back, dropped again
        XCTAssertTrue(state.account.restoreFailed, "known at once, not only at the next pass")
        XCTAssertEqual(accounts.writes.count, 1)

        // The user signs in before the next pass, then walks away and the Mac locks.
        accounts.lists = XcodeAccounts.lists(for: ["NEW"])
        session.current = FakeSession.locked
        now = now.addingTimeInterval(20 * 60)
        _ = engine().run(.auto)
        XCTAssertFalse(state.account.restoreFailed)
        XCTAssertNil(state.account.trouble)
        XCTAssertEqual(provisioningRuns, 2)

        // Xcode drops the new account behind the lock screen. Back at the Mac it is put back, and works.
        accounts.lists = [:]
        session.current = FakeSession.unlocked
        provisioning([fresh])
        now = now.addingTimeInterval(20 * 60)
        let result = engine().run(.auto)
        XCTAssertEqual(accounts.writes.count, 2)
        XCTAssertEqual(XcodeAccounts.identifiers(in: accounts.writes.last), ["NEW"])
        XCTAssertEqual(result.did, ["restore", "profile", "install"])
    }

    func testAProfileThatCannotBeSignedWithIsNotAskedForAtEveryPass() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        appOnPhone()
        provisioning([fresh])
        // The keychain has no key for the certificate.
        runner.when("security", "find-identity", result: CommandResult(status: 0, output: "     0 valid identities found\n"))

        var result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1)
        XCTAssertEqual(result.failure?.kind, .signing)
        XCTAssertTrue(devices.installs.isEmpty)
        now = now.addingTimeInterval(20 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1, "not again twenty minutes later")
        guard case .held(step: "profile", until: _)? = result.waits.first else { return XCTFail("expected a hold, got \(result.waits)") }
    }

    // MARK: The phone

    func testAFirstInstallThatCannotFinishIsCarriedOnByItself() {
        keepBuild(old)
        provisioning([fresh])
        devices.installedApps = .failure(DeviceFailure("The device is not able to fulfill the requested usage assertion requirements."))

        var result = engine().run(.install)
        XCTAssertEqual(result.waits, [.phoneUnreachable])
        XCTAssertTrue(result.failed)
        XCTAssertTrue(state.phone.wanted, "asked for once, the app is kept up from then on")
        XCTAssertEqual(provisioningRuns, 1, "the profile was fetched while the user was there")

        // The phone comes home: the next unattended pass finishes the job and says so.
        devices.installedApps = .success([])
        now = now.addingTimeInterval(20 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(result.did, ["install"])
        XCTAssertEqual(result.notices.map(\.kind), ["installed"])
        XCTAssertEqual(state.phone.commit, old)
        XCTAssertEqual(provisioningRuns, 1)
    }

    func testAPhoneTheTeamDoesNotKnowIsRegisteredOnceItIsInReach() {
        onThePhone(hoursLeft: 50)
        keepBuild(old)
        // The team's profile does not list this phone, and the phone is away.
        let unlisted: () -> Answer = { (Fixtures.profilePlist(expiresIn: 168, devices: ["00008140-000000000000001C"], now: self.now), "** BUILD SUCCEEDED **") }
        provisioning([unlisted])
        devices.installedApps = .failure(DeviceFailure("The device is not able to fulfill the requested usage assertion requirements."))

        var result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1)
        XCTAssertEqual(result.waits, [.phoneUnreachable])
        now = now.addingTimeInterval(20 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(provisioningRuns, 1, "no further profile is asked for until the phone can be registered")
        XCTAssertEqual(result.waits, [.phoneUnreachable])

        // The phone is back: one run that registers it, and the install.
        appOnPhone()
        provisioning([fresh])
        now = now.addingTimeInterval(20 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(runner.ran("xcodebuild", "-allowProvisioningDeviceRegistration").count, 1)
        XCTAssertEqual(result.did, ["profile", "install"])
        XCTAssertNil(state.unregisteredDevice)
    }

    func testRefusalsThatAreNotTheProfilesDoingDoNotKeepAskingAppleForMore() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 168)
        keepBuild(old)
        appOnPhone()
        devices.installResult = CommandResult(status: 1, output: "ERROR: The app has entitlements that are not supported on this device.")
        provisioning([fresh])

        _ = engine().run(.auto)     // refused: another profile is asked for
        XCTAssertEqual(provisioningRuns, 1)
        now = now.addingTimeInterval(31 * 60)
        _ = engine().run(.auto)     // refused with that one too
        XCTAssertEqual(devices.installs.count, 2)
        XCTAssertEqual(provisioningRuns, 1, "a second refusal shows it is not the profile")
        for _ in 0..<6 {
            now = now.addingTimeInterval(20 * 60)
            _ = engine().run(.auto)
        }
        XCTAssertEqual(provisioningRuns, 1)
        XCTAssertEqual(devices.installs.count, 2, "the phone is tried again only after hours")
        now = now.addingTimeInterval(6 * 3600)
        _ = engine().run(.auto)
        XCTAssertEqual(devices.installs.count, 3)
        XCTAssertEqual(provisioningRuns, 1)
    }

    func testAProfileHandedOutAgainAfterARefusalIsTriedOnceMoreAndAppleIsNotAskedForever() {
        onThePhone(hoursLeft: 50)
        keepBuild(old)
        appOnPhone()
        // Apple has one profile for this app and hands the same one out every time.
        let same = Fixtures.profilePlist(expiresIn: 168, uuid: "11111111-2222-3333-4444-555555555555", now: now)
        provisioning([{ (same, "** BUILD SUCCEEDED **") }])
        devices.installResult = CommandResult(status: 1, output: "ERROR: A valid provisioning profile for this executable was not found.")

        _ = engine().run(.auto)     // fetched, refused by the phone
        XCTAssertEqual(provisioningRuns, 1)
        XCTAssertEqual(state.rejectedProfile, "11111111-2222-3333-4444-555555555555")
        now = now.addingTimeInterval(20 * 60)
        _ = engine().run(.auto)     // asked again: the same one comes back
        XCTAssertEqual(provisioningRuns, 2)
        XCTAssertNil(state.rejectedProfile, "the only profile there is: then it was not the profile")
        XCTAssertNil(state.held("profile", at: now))
        now = now.addingTimeInterval(31 * 60)
        _ = engine().run(.auto)     // tried on the phone once more, refused again
        XCTAssertEqual(devices.installs.count, 2)
        for _ in 0..<5 {
            now = now.addingTimeInterval(20 * 60)
            _ = engine().run(.auto)
        }
        XCTAssertEqual(provisioningRuns, 2, "Apple is not asked again and again")
        XCTAssertEqual(devices.installs.count, 2, "and the phone only after hours")
    }

    func testAFirstInstallStoppedByTheFreeAccountsLimitIsNotCarriedOnByItself() {
        keepBuild(old)
        provisioning([{ (nil, "error: Communication with Apple failed: Your team has reached the maximum number of registered iPhone devices.\n** BUILD FAILED **") }])

        let result = engine().run(.install)
        XCTAssertEqual(result.failure?.kind, .limit)
        XCTAssertFalse(state.phone.wanted, "the user has to change something first, and asks again then")
        now = now.addingTimeInterval(7 * 3600)
        XCTAssertTrue(engine().run(.auto).text.isEmpty)
        XCTAssertEqual(provisioningRuns, 1)
    }

    func testAnAppDeletedOnThePhoneIsNoLongerKeptThere() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 168)
        keepBuild(old)
        devices.installedApps = .success([DeviceApp(bundleID: "com.example.other")])

        let result = engine().run(.auto)
        XCTAssertEqual(result.did, ["forget"])
        XCTAssertTrue(devices.installs.isEmpty)
        XCTAssertFalse(state.phone.wanted)
        XCTAssertNil(state.phone.commit)
        XCTAssertEqual(result.notices.map(\.kind), ["forgot"])
        // Nothing by itself from then on.
        now = now.addingTimeInterval(20 * 60)
        XCTAssertTrue(engine().run(.auto).text.isEmpty)
        XCTAssertTrue(devices.installs.isEmpty)
    }

    func testAPhoneOutOfReachCostsNoWaitingWhenNothingIsUrgent() {
        onThePhone(hoursLeft: 120, fetched: false)
        keepProfile(expiresIn: 120)
        keepBuild(new)
        branch(at: new)
        devices.list = .success([Device(udid: Fixtures.udid, name: "iPhone", tunnelState: "unavailable")])

        XCTAssertEqual(engine().run(.auto).waits, [.phoneUnreachable])
        XCTAssertEqual(devices.appsAsked, 0)
        // A person asking gets a real try.
        devices.installedApps = .failure(DeviceFailure("The device is not able to fulfill the requested usage assertion requirements."))
        XCTAssertEqual(engine().run(.update).waits, [.phoneUnreachable])
        XCTAssertEqual(devices.appsAsked, 1)
    }

    func testAProfileThePhoneRefusesIsNotSignedWithAgain() {
        onThePhone(hoursLeft: 50)
        let profile = keepProfile(expiresIn: 168)
        keepBuild(old)
        appOnPhone()
        devices.installResult = CommandResult(status: 1, output: "ERROR: Failed to install the app. A valid provisioning profile for this executable was not found.")
        provisioning([fresh])

        let result = engine().run(.auto)
        XCTAssertEqual(result.failure?.kind, .rejected, result.failure?.detail ?? "no failure")
        XCTAssertEqual(state.rejectedProfile, profile.uuid)
        XCTAssertEqual(state.phone.commit, old)
        XCTAssertNotNil(state.held("install", at: now))
        XCTAssertEqual(provisioningRuns, 1, "another profile is asked for right away")
        XCTAssertEqual(devices.installs.count, 1, "but the phone is not tried twice in one pass")
        let next = engine().status().snapshot.profile
        XCTAssertNotNil(next)
        XCTAssertNotEqual(next?.uuid, profile.uuid)

        // It goes in when the phone is tried again.
        devices.installResult = CommandResult(status: 0)
        now = now.addingTimeInterval(31 * 60)
        XCTAssertEqual(engine().run(.auto).did, ["install"])
        XCTAssertEqual(state.phone.expiry, next?.expiry)
    }

    // MARK: Builds

    func testACommitThatDoesNotCompileIsRememberedAndThePhoneKeepsWhatItHas() {
        onThePhone(hoursLeft: 120, fetched: false)
        keepProfile(expiresIn: 120)
        keepBuild(old)
        branch(at: new)
        runner.when("xcodebuild", "-checkFirstLaunchStatus", result: CommandResult(status: 0))
        runner.when(git, "checkout", result: CommandResult(status: 0))
        runner.when(git, "clean", result: CommandResult(status: 0))
        runner.when("xcodebuild", "CODE_SIGNING_ALLOWED=NO", result: CommandResult(status: 65, output: "/x/A.swift:3:5: error: cannot find 'x' in scope\n** BUILD FAILED **"))

        var result = engine().run(.auto)
        XCTAssertEqual(state.badCommit, new)
        XCTAssertEqual(state.phone.commit, old)
        XCTAssertEqual(result.notices.map(\.kind), ["bad-" + new])
        XCTAssertTrue(devices.installs.isEmpty)
        let builds = runner.ran("xcodebuild", "CODE_SIGNING_ALLOWED=NO").count
        XCTAssertEqual(builds, 1)

        now = now.addingTimeInterval(40 * 60)
        result = engine().run(.auto)
        XCTAssertEqual(runner.ran("xcodebuild", "CODE_SIGNING_ALLOWED=NO").count, builds, "not built again until the branch moves on")
        XCTAssertTrue(result.notices.isEmpty)
        XCTAssertEqual(result.waits, [.badCommit(new)])
    }

    func testExportingPacksTheKeptBuild() {
        keepBuild(old)
        runner.when(["/usr/bin/zip"]) { command in
            let packed = command.cwd!.appendingPathComponent("packed.ipa")
            FileManager.default.createFile(atPath: packed.path, contents: Data("ipa".utf8))
            return CommandResult(status: 0)
        }
        guard case .success(let file) = engine().exportIPA(to: folder.appendingPathComponent("out")) else { return XCTFail("no IPA") }
        XCTAssertEqual(file.lastPathComponent, "Bilioverseas-aaaaaaa.ipa")
        XCTAssertTrue(manager.fileExists(atPath: file.path))
        XCTAssertEqual(provisioningRuns, 0)
        XCTAssertEqual(state.head, old)
    }

    // MARK: Around a pass

    func testOnlyOnePassWorksAtATime() {
        try! paths.createFolders()
        let held = FileLock(paths.lock)
        XCTAssertNotNil(held)
        XCTAssertTrue(engine().isBusy())
        let result = engine().run(.renew)
        XCTAssertTrue(result.busy)
        XCTAssertTrue(runner.commands.isEmpty)
        held?.unlock()
        XCTAssertFalse(engine().isBusy())
        XCTAssertFalse(engine().run(.renew).busy)
    }

    func testAMacThatIsOnlyHalfAwakeIsLeftAlone() {
        onThePhone(hoursLeft: 50)
        keepProfile(expiresIn: 50)
        keepBuild(old)
        runner.when("pmset", "systemstate", result: CommandResult(status: 0, output: "Current System Capabilities are: CPU Network Disk \nCurrent Power State: 2\n"))

        let result = engine().run(.auto)
        XCTAssertTrue(result.skipped)
        XCTAssertEqual(runner.commands.count, 1)
        XCTAssertTrue(wake.held.isEmpty)
        // Fully awake, it works.
        runner.when("pmset", "systemstate", result: CommandResult(status: 0, output: "Current System Capabilities are: CPU Graphics Audio Network \nCurrent Power State: 4\n"))
        XCTAssertFalse(engine().run(.auto).skipped)
    }

    func testStatusOnlyReads() {
        accounts.lists = nil
        accounts.running = true
        var saved = SignerState()
        saved.account.remembered = XcodeAccounts.encode(XcodeAccounts.lists(for: ["ACCOUNT"]))
        saved.head = old
        save(saved)
        let before = try? Data(contentsOf: paths.state)

        let report = engine().status()
        XCTAssertTrue(report.accountRestorable)
        XCTAssertEqual(report.waits, [.accountMissing(restorable: true)], "what stands between the user and the first install")
        XCTAssertEqual(report.teamName, "Someone (Personal Team)")
        XCTAssertEqual(report.snapshot.team, Fixtures.team)
        XCTAssertNil(report.installed)
        XCTAssertTrue(report.snapshot.builds.isEmpty, "the report itself says what is really built")
        XCTAssertTrue(accounts.writes.isEmpty)
        XCTAssertEqual(try? Data(contentsOf: paths.state), before)
        XCTAssertTrue(runner.commands.allSatisfy { $0.display.contains("find-identity") })
        XCTAssertEqual(devices.appsAsked, 0)
    }

    func testStatusDoesNotComplainAboutThePhoneBeforeThePairedOnesAreCounted() {
        try! JSONFile<SignerConfig>(paths.config).save(SignerConfig())      // no phone chosen
        let made = engine()
        var report = made.status()
        XCTAssertFalse(report.devicesListed)
        XCTAssertFalse(report.waits.contains(.noPhone))
        // Listed, with exactly one paired: that one is used.
        XCTAssertEqual(made.pairedDevices().count, 1)
        report = made.status()
        XCTAssertEqual(report.snapshot.udid, Fixtures.udid)
        // Two paired and none chosen: now it is for the user to say.
        devices.list = .success([Device(udid: Fixtures.udid, name: "iPhone"), Device(udid: "00008140-000000000000002C", name: "iPad")])
        _ = made.pairedDevices()
        XCTAssertTrue(made.status().waits.contains(.noPhone))
    }

    func testAnUnreadableStateFileIsKeptAsideByThePassThatWritesOverIt() throws {
        try paths.createFolders()
        try Data("{ broken".utf8).write(to: paths.state)
        _ = engine().status()
        XCTAssertFalse(manager.fileExists(atPath: paths.state.appendingPathExtension("bad").path))
        _ = engine().run(.auto)
        XCTAssertEqual(try String(contentsOf: paths.state.appendingPathExtension("bad"), encoding: .utf8), "{ broken")
    }

    func testTheTeamIsTheConfiguredOneElseTheOnlyOneKnown() {
        let two = ["A": [XcodeTeam(id: "TEAM000001")], "B": [XcodeTeam(id: "TEAM000002")]]
        var config = SignerConfig()
        XCTAssertNil(Engine.team(config: config, kept: [], teams: two, accounts: []))
        XCTAssertEqual(Engine.team(config: config, kept: [], teams: two, accounts: ["B"]), "TEAM000002", "the signed-in account's")
        XCTAssertEqual(Engine.team(config: config, kept: [], teams: ["A": [XcodeTeam(id: "TEAM000001")]], accounts: []), "TEAM000001")
        config.teamID = "TEAM000009"
        XCTAssertEqual(Engine.team(config: config, kept: [], teams: two, accounts: ["B"]), "TEAM000009")
        // The profile the tool keeps names the team when Xcode's records are of no help.
        config = SignerConfig()
        config.bundleID = Fixtures.bundleID
        XCTAssertEqual(Engine.team(config: config, kept: [Fixtures.profile()], teams: two, accounts: []), Fixtures.team)
    }
}
