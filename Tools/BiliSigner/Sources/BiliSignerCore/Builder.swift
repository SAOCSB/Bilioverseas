import Foundation

/// Makes the unsigned build of a commit and keeps it (`builds/<commit>/<Product>.app`). Signing happens later, on a
/// copy, as often as the profile is renewed; nothing here needs the Apple ID.
public final class Builder {
    private let runner: CommandRunning
    private let paths: SignerPaths
    private let config: SignerConfig
    private let repo: Repo
    private let log: SignerLog
    private var manager: FileManager { .default }

    public init(runner: CommandRunning, paths: SignerPaths, config: SignerConfig, repo: Repo, log: SignerLog) {
        self.runner = runner
        self.paths = paths
        self.config = config
        self.repo = repo
        self.log = log
    }

    public var buildLog: URL { paths.logs.appendingPathComponent("last-build.log") }
    private var appName: String { config.productName + ".app" }

    /// The kept build of a commit, when it is whole.
    public func cachedApp(for commit: String) -> URL? {
        let app = paths.build(of: commit).appendingPathComponent(appName)
        return manager.fileExists(atPath: app.appendingPathComponent("Info.plist").path) ? app : nil
    }

    public func cachedCommits() -> Set<String> {
        let folders = (try? manager.contentsOfDirectory(atPath: paths.builds.path)) ?? []
        return Set(folders.filter { Repo.isCommit($0) && cachedApp(for: $0) != nil })
    }

    /// XcodeGen: the tool's own copy, else one installed with Homebrew.
    func xcodegen() -> String? {
        [paths.xcodegen.path, "/opt/homebrew/bin/xcodegen", "/usr/local/bin/xcodegen"]
            .first { manager.isExecutableFile(atPath: $0) }
    }

    /// The kept build of `commit`, made now if there is none.
    public func build(_ commit: String, cancel: CancelToken? = nil) -> Result<URL, StepFailure> {
        if let app = cachedApp(for: commit) { return .success(app) }
        guard let xcodegen = xcodegen() else {
            return .failure(StepFailure(.tooling, "XcodeGen was not found (expected at \(paths.xcodegen.path) or installed with Homebrew)"))
        }
        let ready = runner.run(Command("/usr/bin/xcodebuild", ["-checkFirstLaunchStatus"], timeout: 60))
        if !ready.succeeded && !ready.timedOut {
            return .failure(StepFailure(.xcodeSetup, "xcodebuild -checkFirstLaunchStatus: " + FailureReader.firstError(in: ready.output)))
        }
        if case .failure(let failure) = repo.checkOut(commit) { return .failure(failure) }

        try? manager.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        try? manager.removeItem(at: buildLog)
        let generate = runner.run(Command(xcodegen, ["generate", "--spec", paths.repo.appendingPathComponent("project.yml").path],
                                          cwd: paths.repo, timeout: 120, logFile: buildLog), cancel: cancel)
        guard generate.succeeded else {
            return .failure(generate.cancelled ? StepFailure(.cancelled, "stopped")
                            : StepFailure(.compile, "xcodegen: " + FailureReader.firstError(in: generate.output)))
        }
        let products = paths.derivedData.appendingPathComponent("Build/Products/Release-iphoneos", isDirectory: true)
        let built = products.appendingPathComponent(appName)
        // A product left by an earlier build must not pass for this one.
        try? manager.removeItem(at: built)
        let project = paths.repo.appendingPathComponent(config.scheme + ".xcodeproj").path
        // Not left running if the tool ends meanwhile: a restarted tool would start a second build in the same folder.
        let build = runner.run(Command("/usr/bin/xcodebuild",
                                       ["-project", project, "-scheme", config.scheme, "-configuration", "Release",
                                        "-sdk", "iphoneos", "-destination", "generic/platform=iOS",
                                        "-derivedDataPath", paths.derivedData.path,
                                        "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=", "build"],
                                       timeout: 900, logFile: buildLog).endingWithThisProcess(), cancel: cancel)
        guard build.succeeded, manager.fileExists(atPath: built.appendingPathComponent("Info.plist").path) else {
            return .failure(FailureReader.build(build))
        }
        // In place only when whole: copied next to it, then renamed.
        let folder = paths.build(of: commit)
        let staging = paths.builds.appendingPathComponent(commit + ".partial", isDirectory: true)
        do {
            try? manager.removeItem(at: staging)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            try manager.copyItem(at: built, to: staging.appendingPathComponent(appName))
            try? manager.removeItem(at: folder)
            try manager.moveItem(at: staging, to: folder)
        } catch {
            try? manager.removeItem(at: staging)
            return .failure(StepFailure(.unknown, "could not keep the build: \(error.localizedDescription)"))
        }
        log.write("built \(commit.prefix(7))")
        return .success(folder.appendingPathComponent(appName))
    }

    /// Removes kept builds other than `keeping` and the two newest.
    public func prune(keeping: Set<String>) {
        let folders = (try? manager.contentsOfDirectory(at: paths.builds, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = folders.map { url -> (URL, Date) in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        var spared = 0
        for (url, _) in dated {
            let name = url.lastPathComponent
            if name.hasSuffix(".partial") {
                try? manager.removeItem(at: url)
            } else if keeping.contains(name) {
                continue
            } else if spared < 2 {
                spared += 1
            } else {
                try? manager.removeItem(at: url)
            }
        }
    }
}
