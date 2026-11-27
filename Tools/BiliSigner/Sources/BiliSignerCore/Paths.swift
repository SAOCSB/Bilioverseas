import Foundation

/// Where the tool keeps its things. Everything it writes is under `root`, except the app it installs in
/// `~/Applications` and its launchd job.
public struct SignerPaths: Equatable {
    public let root: URL

    public init(root: URL) { self.root = root }

    /// `BILISIGNER_HOME` when set (tests, trying things out), else `~/Library/Application Support/BiliSigner`.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> SignerPaths {
        if let custom = environment["BILISIGNER_HOME"], !custom.isEmpty {
            return SignerPaths(root: URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return SignerPaths(root: support.appendingPathComponent("BiliSigner", isDirectory: true))
    }

    public var config: URL { root.appendingPathComponent("config.json") }
    public var state: URL { root.appendingPathComponent("state.json") }
    /// Held (`flock`) by whichever of the app and the command-line tool is working.
    public var lock: URL { root.appendingPathComponent("lock") }
    /// The clone of the app's repository.
    public var repo: URL { root.appendingPathComponent("repo", isDirectory: true) }
    public var derivedData: URL { root.appendingPathComponent("DerivedData", isDirectory: true) }
    /// `builds/<commit>/<Product>.app`: unsigned builds, kept to be signed again at each renewal.
    public var builds: URL { root.appendingPathComponent("builds", isDirectory: true) }
    /// The tool's own copy of the provisioning profile in use.
    public var profiles: URL { root.appendingPathComponent("profiles", isDirectory: true) }
    /// The stand-in project, the app being signed, the IPA being zipped.
    public var work: URL { root.appendingPathComponent("work", isDirectory: true) }
    public var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var logFile: URL { logs.appendingPathComponent("signer.log") }
    /// A build of XcodeGen placed here is used before one found on `PATH`.
    public var xcodegen: URL { root.appendingPathComponent("xcodegen/xcodegen") }

    public func build(of commit: String) -> URL { builds.appendingPathComponent(commit, isDirectory: true) }

    /// Xcode's cache of provisioning profiles (the first is the one current Xcode uses).
    public static var xcodeProfileFolders: [URL] {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        return [home.appendingPathComponent("Library/Developer/Xcode/UserData/Provisioning Profiles", isDirectory: true),
                home.appendingPathComponent("Library/MobileDevice/Provisioning Profiles", isDirectory: true)]
    }

    public func createFolders() throws {
        for folder in [root, builds, profiles, work, logs] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }
}
