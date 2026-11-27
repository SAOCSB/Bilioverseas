import Foundation
import XCTest
@testable import BiliSignerCore

/// Made-up data shaped like the real thing.
enum Fixtures {
    static let team = "ABCDE12345"
    static let bundleID = "io.github.example.app"
    static let udid = "00008140-000A1B2C3D4E001C"
    static let certificate = Data("a made-up certificate".utf8)
    static var certificateSHA1: String { ProvisioningProfile.sha1(certificate) }
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// The property list of a profile, as Xcode's are (the envelope left off: the parser also takes it bare).
    static func profilePlist(appID: String? = nil, team: String = Fixtures.team, expiresIn hours: Double = 168,
                             devices: [String]? = [Fixtures.udid], certificates: [Data] = [Fixtures.certificate],
                             uuid: String = UUID().uuidString, now: Date = Fixtures.now) -> Data {
        var plist: [String: Any] = [
            "UUID": uuid,
            "Name": "iOS Team Provisioning Profile: " + bundleID,
            "TeamIdentifier": [team],
            "CreationDate": now.addingTimeInterval(hours * 3600 - 168 * 3600),
            "ExpirationDate": now.addingTimeInterval(hours * 3600),
            "DeveloperCertificates": certificates,
            "Entitlements": [
                "application-identifier": appID ?? team + "." + bundleID,
                "com.apple.developer.team-identifier": team,
                "get-task-allow": true,
                "keychain-access-groups": [team + ".*"],
            ] as [String: Any],
        ]
        if let devices { plist["ProvisionedDevices"] = devices } else { plist["ProvisionsAllDevices"] = true }
        return try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    static func profile(appID: String? = nil, team: String = Fixtures.team, expiresIn hours: Double = 168,
                        devices: [String]? = [Fixtures.udid], certificates: [Data] = [Fixtures.certificate],
                        uuid: String = UUID().uuidString, now: Date = Fixtures.now) -> ProvisioningProfile {
        try! ProvisioningProfile(data: profilePlist(appID: appID, team: team, expiresIn: hours, devices: devices,
                                                    certificates: certificates, uuid: uuid, now: now))
    }

    static func temporaryFolder(_ test: XCTestCase) -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("bilisigner-tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}

/// Answers commands from a script instead of running them, and remembers what was asked.
final class FakeRunner: CommandRunning {
    struct Rule {
        let matches: (Command) -> Bool
        let answer: (Command) -> CommandResult
    }
    private(set) var commands: [Command] = []
    private var rules: [Rule] = []
    private let lock = NSLock()
    /// What an unexpected command gets.
    var fallback = CommandResult(status: 127, output: "FakeRunner: no rule for this command")

    /// Commands whose text contains every one of `words` get `result` (rules added later win).
    func when(_ words: String..., result: CommandResult) {
        when(words) { _ in result }
    }

    func when(_ words: [String], answer: @escaping (Command) -> CommandResult) {
        rules.insert(Rule(matches: { command in words.allSatisfy { command.display.contains($0) } }, answer: answer), at: 0)
    }

    func run(_ command: Command, cancel: CancelToken?) -> CommandResult {
        lock.lock()
        commands.append(command)
        let rule = rules.first { $0.matches(command) }
        lock.unlock()
        if let cancel, cancel.isCancelled { return CommandResult(status: -1, cancelled: true) }
        return rule?.answer(command) ?? fallback
    }

    func ran(_ words: String...) -> [Command] {
        lock.lock(); defer { lock.unlock() }
        return commands.filter { command in words.allSatisfy { command.display.contains($0) } }
    }
}

/// A session whose state the test sets; `script` gives the answers of the next calls, in order, before `current`.
final class FakeSession: SessionProbing {
    private let lock = NSLock()
    var current = SessionState(locked: false, displayAsleep: false, idleSeconds: 5, protectedDataAvailable: true)
    var script: [SessionState] = []
    private(set) var asked = 0

    func state() -> SessionState {
        lock.lock(); defer { lock.unlock() }
        asked += 1
        return script.isEmpty ? current : script.removeFirst()
    }

    static let unlocked = SessionState(locked: false, displayAsleep: false, idleSeconds: 5, protectedDataAvailable: true)
    static let locked = SessionState(locked: true, displayAsleep: true, idleSeconds: 900, protectedDataAvailable: false)
}

final class FakeWake: WakeHolding {
    private let lock = NSLock()
    private(set) var held: [(display: Bool, reason: String)] = []
    private(set) var released = 0

    func hold(display: Bool, reason: String) -> () -> Void {
        lock.lock(); defer { lock.unlock() }
        held.append((display, reason))
        return { [self] in
            lock.lock(); defer { lock.unlock() }
            released += 1
        }
    }
}

/// Xcode's preferences, in memory.
final class FakeAccounts: XcodeAccountAccessing {
    var lists: [String: Any]?
    var teams: [String: [XcodeTeam]] = [:]
    var running = false
    private(set) var writes: [[String: Any]] = []
    private(set) var quitAsked = 0

    func accountLists() -> [String: Any]? { lists }

    func setAccountLists(_ lists: [String: Any]) -> Bool {
        writes.append(lists)
        self.lists = lists
        return true
    }

    func teamsByAccount() -> [String: [XcodeTeam]] { teams }
    func isXcodeRunning() -> Bool { running }

    func askXcodeToQuit() -> Bool {
        quitAsked += 1
        let was = running
        running = false
        return was
    }
}

/// A phone that answers as the test says.
final class FakeDevices: DeviceControlling {
    var list: Result<[Device], DeviceFailure> = .success([Device(udid: Fixtures.udid, name: "iPhone", tunnelState: "disconnected", transport: "localNetwork")])
    var installedApps: Result<[DeviceApp], DeviceFailure> = .success([])
    var executables: Result<[String], DeviceFailure> = .success([])
    var installResult = CommandResult(status: 0)
    private(set) var appsAsked = 0
    private(set) var installs: [URL] = []
    /// The bundle ID found in each app handed over for installing.
    private(set) var installedBundleIDs: [String] = []

    func devices() -> Result<[Device], DeviceFailure> { list }

    func apps(on udid: String) -> Result<[DeviceApp], DeviceFailure> {
        appsAsked += 1
        return installedApps
    }

    func runningExecutables(on udid: String) -> Result<[String], DeviceFailure> { executables }

    func install(app: URL, on udid: String, cancel: CancelToken?) -> CommandResult {
        installs.append(app)
        let info = (try? Data(contentsOf: app.appendingPathComponent("Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
        installedBundleIDs.append(info?["CFBundleIdentifier"] as? String ?? "")
        return installResult
    }
}
