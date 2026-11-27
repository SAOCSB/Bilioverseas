import Foundation

/// Gets a fresh provisioning profile from Apple through Xcode's own account: the only step of the tool that touches
/// the Apple ID, and the one that must never run while the Mac's screen is locked (Xcode then cannot read the
/// account's credentials, takes the account for broken and forgets it).
///
/// It builds a throwaway stand-in app (one source file) with the phone copy's bundle ID and team under
/// `xcodebuild -allowProvisioningUpdates`; Xcode's automatic signing asks Apple for the team profile of that bundle
/// ID, and the profile is read out of the stand-in. The real app is not compiled here.
public final class Provisioner {
    /// How long ago the user may last have touched the Mac for an unattended run to count them as present.
    public static let presenceWindow: Double = 300
    public static let timeout: TimeInterval = 180

    private let runner: CommandRunning
    private let paths: SignerPaths
    private let session: SessionProbing
    private let wake: WakeHolding
    private let profiles: ProfileStore
    private let log: SignerLog
    private let xcodegen: () -> String?
    /// How often the lock is looked at while xcodebuild runs.
    var watchInterval: TimeInterval = 0.25
    private var manager: FileManager { .default }

    public init(runner: CommandRunning, paths: SignerPaths, session: SessionProbing, wake: WakeHolding,
                profiles: ProfileStore, log: SignerLog, xcodegen: @escaping () -> String?) {
        self.runner = runner
        self.paths = paths
        self.session = session
        self.wake = wake
        self.profiles = profiles
        self.log = log
        self.xcodegen = xcodegen
    }

    public var provisionLog: URL { paths.logs.appendingPathComponent("last-profile.log") }
    private var stub: URL { paths.work.appendingPathComponent("stub", isDirectory: true) }

    /// Why the account may not be touched right now; nil when it may. `attended`: a person asked for this run, so
    /// their recent input is not required as proof that somebody is there.
    public static func blocked(_ state: SessionState, attended: Bool) -> String? {
        if !state.accountReadable { return "the screen is locked" }
        if state.displayAsleep { return "the display is asleep" }
        if !attended && state.idleSeconds > presenceWindow { return "nobody has used the Mac for a while" }
        return nil
    }

    /// A new profile for `<team>.<bundleID>`. `registering`: the phone's UDID, to have Xcode register that device with
    /// the team as well (it must be connected then); nil builds for any device.
    public func fetchProfile(team: String, bundleID: String, registering udid: String? = nil, attended: Bool,
                             cancel: CancelToken? = nil) -> Result<ProvisioningProfile, StepFailure> {
        if let reason = Self.blocked(session.state(), attended: attended) {
            return .failure(StepFailure(.macLocked, "not started: " + reason))
        }
        if case .failure(let failure) = prepareStub(team: team, bundleID: bundleID) { return .failure(failure) }

        try? manager.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        try? manager.removeItem(at: provisionLog)
        let derived = stub.appendingPathComponent("dd", isDirectory: true)
        let product = derived.appendingPathComponent("Build/Products/Debug-iphoneos/ProfileStub.app", isDirectory: true)
        try? manager.removeItem(at: product)
        var arguments = ["-project", stub.appendingPathComponent("ProfileStub.xcodeproj").path, "-scheme", "ProfileStub",
                         "-configuration", "Debug", "-derivedDataPath", derived.path, "-allowProvisioningUpdates"]
        if let udid {
            arguments += ["-destination", "id=" + udid, "-allowProvisioningDeviceRegistration"]
        } else {
            arguments += ["-destination", "generic/platform=iOS"]
        }
        arguments += ["DEVELOPMENT_TEAM=" + team, "PRODUCT_BUNDLE_IDENTIFIER=" + bundleID, "build"]

        // From here to the end of xcodebuild the screen must stay unlocked: the display is kept awake, and a lock
        // that comes anyway stops xcodebuild at once.
        let release = wake.hold(display: true, reason: "Bilioverseas 续签正在向 Apple 申请签名")
        defer { release() }
        let stop = CancelToken()
        let unlink = cancel?.onCancel { stop.cancel(reason: "stopped") }
        defer { unlink?() }
        let watcher = LockWatcher(session: session, interval: watchInterval) { stop.cancel(reason: "locked") }
        // Xcode reuses a cached profile that still has days left; moved aside, it asks for a new one.
        profiles.setAside(team: team, bundleID: bundleID)
        defer { profiles.putBack() }
        // The last look before the account is touched.
        if let reason = Self.blocked(session.state(), attended: true) {
            return .failure(StepFailure(.macLocked, "not started: " + reason))
        }
        watcher.start()
        // It must not outlive the tool (nobody would be watching the lock then), and a lock or the timeout stops it
        // at once, with no time to tidy up.
        var command = Command("/usr/bin/xcodebuild", arguments, timeout: Self.timeout, logFile: provisionLog).endingWithThisProcess()
        command.hardStop = true
        let result = runner.run(command, cancel: stop)
        watcher.stop()

        if stop.reason == "locked" {
            log.write("profile step stopped: the screen locked while it ran")
            return .failure(StepFailure(.macLocked, "stopped: the screen locked while it ran"))
        }
        // An account error counts even under a build that says it succeeded.
        if let account = FailureReader.accountProblem(in: result.output) {
            return .failure(StepFailure(account, FailureReader.firstError(in: result.output)))
        }
        guard result.succeeded else { return .failure(FailureReader.provisioning(result)) }
        guard let data = try? Data(contentsOf: product.appendingPathComponent("embedded.mobileprovision")),
              let profile = try? ProvisioningProfile(data: data) else {
            return .failure(StepFailure(.provisioning, "the build succeeded but left no provisioning profile"))
        }
        guard profile.matches(team: team, bundleID: bundleID) else {
            return .failure(StepFailure(.provisioning, "Xcode returned a profile for another app (\(profile.appID))"))
        }
        do {
            return .success(try profiles.keep(profile))
        } catch {
            return .failure(StepFailure(.unknown, "could not keep the profile: \(error.localizedDescription)"))
        }
    }

    /// The stand-in project: written and generated without touching the account.
    private func prepareStub(team: String, bundleID: String) -> Result<Void, StepFailure> {
        guard let xcodegen = xcodegen() else {
            return .failure(StepFailure(.tooling, "XcodeGen was not found (expected at \(paths.xcodegen.path) or installed with Homebrew)"))
        }
        let spec = """
        name: ProfileStub
        options:
          deploymentTarget:
            iOS: "16.0"
        targets:
          ProfileStub:
            type: application
            platform: iOS
            sources: [Sources]
            settings:
              base:
                PRODUCT_NAME: ProfileStub
                PRODUCT_BUNDLE_IDENTIFIER: \(bundleID)
                DEVELOPMENT_TEAM: \(team)
                CODE_SIGN_STYLE: Automatic
                GENERATE_INFOPLIST_FILE: YES
                INFOPLIST_KEY_UILaunchScreen_Generation: YES
                SWIFT_VERSION: "5.0"
                MARKETING_VERSION: "1.0"
                CURRENT_PROJECT_VERSION: "1"
                TARGETED_DEVICE_FAMILY: "1,2"
        """
        let source = """
        import UIKit

        // Never installed or run: building this is how the tool asks Xcode for a provisioning profile.
        final class AppDelegate: UIResponder, UIApplicationDelegate {}
        UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
        """
        do {
            let sources = stub.appendingPathComponent("Sources", isDirectory: true)
            try manager.createDirectory(at: sources, withIntermediateDirectories: true)
            try Data(spec.utf8).write(to: stub.appendingPathComponent("project.yml"))
            try Data(source.utf8).write(to: sources.appendingPathComponent("main.swift"))
        } catch {
            return .failure(StepFailure(.unknown, "could not write the stand-in project: \(error.localizedDescription)"))
        }
        let generated = runner.run(Command(xcodegen, ["generate", "--spec", stub.appendingPathComponent("project.yml").path],
                                           cwd: stub, timeout: 120))
        guard generated.succeeded else {
            return .failure(StepFailure(.tooling, "xcodegen: " + FailureReader.firstError(in: generated.output)))
        }
        return .success(())
    }
}

/// Calls `onLock` (once) as soon as the session stops being unlocked.
final class LockWatcher: @unchecked Sendable {
    private let session: SessionProbing
    private let interval: TimeInterval
    private let onLock: () -> Void
    private let lock = NSLock()
    private var running = false
    private var finished = DispatchSemaphore(value: 0)

    init(session: SessionProbing, interval: TimeInterval, onLock: @escaping () -> Void) {
        self.session = session
        self.interval = interval
        self.onLock = onLock
    }

    func start() {
        lock.lock()
        running = true
        lock.unlock()
        let thread = Thread { [self] in
            while isRunning {
                if !session.state().accountReadable {
                    onLock()
                    break
                }
                Thread.sleep(forTimeInterval: interval)
            }
            finished.signal()
        }
        thread.stackSize = 256 * 1024
        thread.start()
    }

    private var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    /// Returns once the watcher has stopped looking.
    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning { finished.wait() }
    }
}
