import XCTest
@testable import BiliSignerCore

final class ProvisionerTests: XCTestCase {
    private var folder: URL!
    private var paths: SignerPaths!
    private var cache: URL!
    private var store: ProfileStore!
    private var runner: FakeRunner!
    private var session: FakeSession!
    private var wake: FakeWake!

    override func setUp() {
        folder = Fixtures.temporaryFolder(self)
        paths = SignerPaths(root: folder.appendingPathComponent("root"))
        cache = folder.appendingPathComponent("xcode-cache")
        try! FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        store = ProfileStore(folder: paths.profiles, xcodeFolders: [cache])
        runner = FakeRunner()
        session = FakeSession()
        wake = FakeWake()
        runner.when("xcodegen", "generate", result: CommandResult(status: 0))
    }

    private func provisioner() -> Provisioner {
        let made = Provisioner(runner: runner, paths: paths, session: session, wake: wake, profiles: store,
                               log: SignerLog(file: nil), xcodegen: { "/fake/xcodegen" })
        made.watchInterval = 0.02
        return made
    }

    /// xcodebuild succeeds and leaves the stand-in app with `profile` inside.
    private func xcodebuildLeaves(_ profile: Data, output: String = "** BUILD SUCCEEDED **", status: Int32 = 0) {
        runner.when(["xcodebuild", "-allowProvisioningUpdates"]) { [paths] command in
            let derived = command.arguments[command.arguments.firstIndex(of: "-derivedDataPath")! + 1]
            let app = URL(fileURLWithPath: derived).appendingPathComponent("Build/Products/Debug-iphoneos/ProfileStub.app")
            try! FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try! profile.write(to: app.appendingPathComponent("embedded.mobileprovision"))
            _ = paths
            return CommandResult(status: status, output: output)
        }
    }

    func testNothingIsStartedWhileTheScreenIsLocked() {
        session.current = FakeSession.locked
        let result = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true)
        guard case .failure(let failure) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.kind, .macLocked)
        XCTAssertTrue(runner.commands.isEmpty, "not even the stand-in project is generated")
        XCTAssertTrue(wake.held.isEmpty)
    }

    func testProtectedDataUnavailableCountsAsLockedEvenIfTheFlagSaysUnlocked() {
        session.current = SessionState(locked: false, displayAsleep: false, idleSeconds: 1, protectedDataAvailable: false)
        guard case .failure(let failure) = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .macLocked)
        XCTAssertTrue(runner.ran("xcodebuild").isEmpty)
    }

    func testAnUnattendedRunNeedsSomebodyAtTheMac() {
        xcodebuildLeaves(Fixtures.profilePlist())
        session.current = SessionState(locked: false, displayAsleep: false, idleSeconds: 900, protectedDataAvailable: true)
        guard case .failure(let failure) = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: false) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .macLocked)
        XCTAssertTrue(runner.ran("xcodebuild").isEmpty)
        // Asked for by a person, the same idle time is fine; a sleeping display is not.
        XCTAssertNoThrow(try provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true).get())
        session.current.displayAsleep = true
        XCTAssertThrowsError(try provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true).get())
    }

    func testFetchesKeepsAndReturnsTheNewProfile() throws {
        try Fixtures.profilePlist(expiresIn: 40, uuid: "OLD").write(to: cache.appendingPathComponent("old.mobileprovision"))
        var cachedDuringBuild: [String] = []
        runner.when(["xcodebuild", "-allowProvisioningUpdates"]) { [self] command in
            cachedDuringBuild = store.profiles(in: cache).map(\.uuid)
            let derived = command.arguments[command.arguments.firstIndex(of: "-derivedDataPath")! + 1]
            let app = URL(fileURLWithPath: derived).appendingPathComponent("Build/Products/Debug-iphoneos/ProfileStub.app")
            try! FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
            try! Fixtures.profilePlist(expiresIn: 168, uuid: "NEW").write(to: app.appendingPathComponent("embedded.mobileprovision"))
            return CommandResult(status: 0, output: "** BUILD SUCCEEDED **")
        }
        let profile = try provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: false).get()
        XCTAssertEqual(profile.uuid, "NEW")
        XCTAssertEqual(store.profiles(in: paths.profiles).map(\.uuid), ["NEW"])
        // While Xcode worked, the cached profile was out of its sight (or it would have been reused).
        XCTAssertEqual(cachedDuringBuild, [])
        let build = try XCTUnwrap(runner.ran("xcodebuild", "-allowProvisioningUpdates").first)
        XCTAssertTrue(build.arguments.contains("DEVELOPMENT_TEAM=" + Fixtures.team))
        XCTAssertTrue(build.arguments.contains("PRODUCT_BUNDLE_IDENTIFIER=" + Fixtures.bundleID))
        XCTAssertTrue(build.arguments.contains("generic/platform=iOS"))
        XCTAssertFalse(build.arguments.contains("-allowProvisioningDeviceRegistration"))
        XCTAssertEqual(build.timeout, Provisioner.timeout)
        // The display was kept awake for the step, and let go.
        XCTAssertEqual(wake.held.map(\.display), [true])
        XCTAssertEqual(wake.released, 1)
        // The stand-in project was written for this app and team.
        let spec = try String(contentsOf: paths.work.appendingPathComponent("stub/project.yml"), encoding: .utf8)
        XCTAssertTrue(spec.contains("PRODUCT_BUNDLE_IDENTIFIER: " + Fixtures.bundleID))
    }

    func testRegisteringThePhoneBuildsForIt() throws {
        xcodebuildLeaves(Fixtures.profilePlist())
        _ = try provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, registering: Fixtures.udid, attended: true).get()
        let build = try XCTUnwrap(runner.ran("xcodebuild", "-allowProvisioningUpdates").first)
        XCTAssertTrue(build.arguments.contains("id=" + Fixtures.udid))
        XCTAssertTrue(build.arguments.contains("-allowProvisioningDeviceRegistration"))
    }

    func testAnAccountErrorIsReportedAndTheCachedProfileComesBack() throws {
        try Fixtures.profilePlist(expiresIn: 40, uuid: "OLD").write(to: cache.appendingPathComponent("old.mobileprovision"))
        runner.when("xcodebuild", "-allowProvisioningUpdates",
                    result: CommandResult(status: 65, output: "App.xcodeproj: error: No Accounts: Add a new account in Accounts settings."))
        guard case .failure(let failure) = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .accountMissing)
        XCTAssertEqual(store.profiles(in: cache).map(\.uuid), ["OLD"])
        XCTAssertEqual(wake.released, 1)
    }

    func testAnAccountErrorUnderASuccessfulBuildStillCounts() {
        xcodebuildLeaves(Fixtures.profilePlist(), output: "DVTDeveloperAccountManager: Failed to load credentials for X\n** BUILD SUCCEEDED **")
        guard case .failure(let failure) = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .accountMissing)
        XCTAssertTrue(store.profiles(in: paths.profiles).isEmpty)
    }

    func testAProfileForAnotherAppIsNotAccepted() {
        xcodebuildLeaves(Fixtures.profilePlist(appID: Fixtures.team + ".com.someone.else"))
        guard case .failure(let failure) = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .provisioning)
    }

    func testTheScreenLockingMidRunStopsXcodebuildAtOnce() {
        // xcodebuild "runs" until it is cancelled (or 10 s, which would fail the test).
        final class Hanging: CommandRunning {
            var sawCancel = false
            func run(_ command: Command, cancel: CancelToken?) -> CommandResult {
                guard command.display.contains("-allowProvisioningUpdates") else { return CommandResult(status: 0) }
                let deadline = Date().addingTimeInterval(10)
                while Date() < deadline {
                    if cancel?.isCancelled == true {
                        sawCancel = true
                        return CommandResult(status: 143, cancelled: true)
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return CommandResult(status: 0, output: "** BUILD SUCCEEDED **")
            }
        }
        let hanging = Hanging()
        // Unlocked for the checks before the start and the watcher's first looks, then locked.
        session.script = Array(repeating: FakeSession.unlocked, count: 5)
        session.current = FakeSession.locked
        let made = Provisioner(runner: hanging, paths: paths, session: session, wake: wake, profiles: store,
                               log: SignerLog(file: nil), xcodegen: { "/fake/xcodegen" })
        made.watchInterval = 0.02
        let started = Date()
        guard case .failure(let failure) = made.fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .macLocked)
        XCTAssertTrue(hanging.sawCancel)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertEqual(wake.released, 1)
    }

    func testTheUsersStopIsNotMistakenForALock() {
        let token = CancelToken()
        token.cancel(reason: "user")
        runner.when("xcodebuild", "-allowProvisioningUpdates", result: CommandResult(status: 0, output: "** BUILD SUCCEEDED **"))
        guard case .failure(let failure) = provisioner().fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true, cancel: token) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .cancelled)
    }

    func testWithoutXcodeGenItSaysSo() {
        let made = Provisioner(runner: runner, paths: paths, session: session, wake: wake, profiles: store,
                               log: SignerLog(file: nil), xcodegen: { nil })
        guard case .failure(let failure) = made.fetchProfile(team: Fixtures.team, bundleID: Fixtures.bundleID, attended: true) else {
            return XCTFail("expected a failure")
        }
        XCTAssertEqual(failure.kind, .tooling)
    }

    func testBlockedReasons() {
        XCTAssertNil(Provisioner.blocked(FakeSession.unlocked, attended: false))
        XCTAssertNotNil(Provisioner.blocked(FakeSession.locked, attended: true))
        XCTAssertNotNil(Provisioner.blocked(SessionState(locked: false, displayAsleep: true), attended: true))
        XCTAssertNotNil(Provisioner.blocked(SessionState(locked: false, idleSeconds: 301), attended: false))
        XCTAssertNil(Provisioner.blocked(SessionState(locked: false, idleSeconds: 301), attended: true))
        // The command-line tool cannot ask about protected data: the lock flag decides.
        XCTAssertNil(Provisioner.blocked(SessionState(locked: false, protectedDataAvailable: nil), attended: true))
    }
}
