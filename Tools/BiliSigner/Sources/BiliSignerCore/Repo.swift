import Foundation

/// The clone of the app's repository the tool builds from. It follows the remote branch as it is (also after a
/// force-push): nothing is ever committed here.
public final class Repo {
    private let runner: CommandRunning
    private let folder: URL
    private let config: SignerConfig
    private let log: SignerLog
    private let git = "/usr/bin/git"

    public init(runner: CommandRunning, folder: URL, config: SignerConfig, log: SignerLog) {
        self.runner = runner
        self.folder = folder
        self.config = config
        self.log = log
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) }

    /// Clones on first use, then fetches the branch. Returns the newest commit on the remote branch.
    public func fetch(cancel: CancelToken? = nil) -> Result<String, StepFailure> {
        if !exists {
            try? FileManager.default.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            let clone = runner.run(Command(git, ["clone", "--quiet", "--branch", config.branch, config.repoURL, folder.path],
                                           timeout: 600), cancel: cancel)
            guard clone.succeeded else { return .failure(failure(clone, doing: "git clone")) }
        } else {
            // The remote may have been renamed or moved since the clone was made.
            _ = runner.run(Command(git, ["-C", folder.path, "remote", "set-url", "origin", config.repoURL], timeout: 30))
            let fetch = runner.run(Command(git, ["-C", folder.path, "-c", "http.lowSpeedLimit=1000", "-c", "http.lowSpeedTime=30",
                                                 "-c", "gc.auto=0", "fetch", "--quiet", "--force", "origin",
                                                 "+refs/heads/\(config.branch):refs/remotes/origin/\(config.branch)"],
                                           timeout: 180), cancel: cancel)
            guard fetch.succeeded else { return .failure(failure(fetch, doing: "git fetch")) }
        }
        return remoteHead()
    }

    /// The newest commit of the branch as last fetched (no network).
    public func remoteHead() -> Result<String, StepFailure> {
        let head = runner.run(Command(git, ["-C", folder.path, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(config.branch)^{commit}"],
                                      timeout: 30))
        let sha = head.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard head.succeeded, Self.isCommit(sha) else { return .failure(failure(head, doing: "git rev-parse")) }
        return .success(sha)
    }

    /// Puts that commit's files in the working folder, as they are in the repository (local changes and files
    /// left by an earlier build of another commit go, the generated Xcode project stays out of the way).
    public func checkOut(_ commit: String) -> Result<Void, StepFailure> {
        let checkout = runner.run(Command(git, ["-C", folder.path, "-c", "advice.detachedHead=false", "checkout", "--quiet",
                                                "--force", "--detach", commit], timeout: 120))
        guard checkout.succeeded else { return .failure(failure(checkout, doing: "git checkout")) }
        _ = runner.run(Command(git, ["-C", folder.path, "clean", "--quiet", "-fd"], timeout: 60))
        return .success(())
    }

    /// The first line of a commit's message, for the menu.
    public func subject(of commit: String) -> String? {
        let show = runner.run(Command(git, ["-C", folder.path, "log", "-1", "--format=%s", commit], timeout: 30))
        let text = show.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return show.succeeded && !text.isEmpty ? text : nil
    }

    public static func isCommit(_ text: String) -> Bool {
        text.count == 40 && text.allSatisfy { $0.isHexDigit }
    }

    private func failure(_ result: CommandResult, doing what: String) -> StepFailure {
        if result.cancelled { return StepFailure(.cancelled, "\(what) was stopped") }
        if result.timedOut { return StepFailure(.network, "\(what) timed out") }
        let detail = result.output.split(separator: "\n").last.map(String.init) ?? "status \(result.status)"
        return StepFailure(.network, "\(what) failed: \(detail)")
    }
}
