import Foundation

/// The launchd job that starts the menu-bar app when the user logs in, and again if it crashes.
public struct LaunchAgent {
    public static let label = "io.github.bilioverseas.signer"
    /// The hourly job of the shell script this tool replaces.
    public static let retiredLabels = ["io.github.saocsb.bilioverseas-autosign"]

    /// `~/Library/LaunchAgents`.
    public let folder: URL

    public init(folder: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/LaunchAgents", isDirectory: true)) {
        self.folder = folder
    }

    public var file: URL { folder.appendingPathComponent(Self.label + ".plist") }
    public var isInstalled: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// Only in the session at the screen (the app shows a menu, and Xcode's account cannot be read anywhere else);
    /// restarted after a crash, not after 「退出」.
    public static func plist(executable: String, log: URL) -> [String: Any] {
        ["Label": label,
         "ProgramArguments": [executable, "--agent"],
         "RunAtLoad": true,
         "KeepAlive": ["SuccessfulExit": false],
         "LimitLoadToSessionType": "Aqua",
         "ProcessType": "Interactive",
         "StandardOutPath": log.path,
         "StandardErrorPath": log.path]
    }

    /// Writes the job's file: it takes effect at the next login (`load` starts it now).
    public func write(executable: String, log: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: Self.plist(executable: executable, log: log), format: .xml, options: 0)
        try data.write(to: file, options: .atomic)
    }

    /// Removes the job's file: no start at the next login. A copy that is running now goes on.
    public func remove() throws {
        if isInstalled { try FileManager.default.removeItem(at: file) }
    }

    /// The executable the job starts, as written in its file.
    public var executable: String? {
        guard let data = try? Data(contentsOf: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return (plist["ProgramArguments"] as? [String])?.first
    }

    private static var domain: String { "gui/\(getuid())" }

    /// Starts the job now (`launchctl bootstrap`). Not for the app itself to call on its own job.
    public func load(runner: CommandRunning) -> CommandResult {
        runner.run(Command("/bin/launchctl", ["bootstrap", Self.domain, file.path], timeout: 30))
    }

    /// Stops the job (`launchctl bootout`): launchd ends the app it started.
    public func unload(runner: CommandRunning, label: String = LaunchAgent.label) -> CommandResult {
        runner.run(Command("/bin/launchctl", ["bootout", Self.domain + "/" + label], timeout: 30))
    }

    public func isLoaded(runner: CommandRunning, label: String = LaunchAgent.label) -> Bool {
        runner.run(Command("/bin/launchctl", ["print", Self.domain + "/" + label], timeout: 30)).succeeded
    }
}
