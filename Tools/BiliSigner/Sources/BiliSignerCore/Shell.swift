import Foundation

/// What a finished command left behind.
public struct CommandResult: Equatable {
    /// The exit status; 128 + the signal number when a signal ended it; -1 when it could not be started.
    public var status: Int32
    /// Standard output and standard error together, as they came (the last few megabytes of a long one).
    public var output: String
    public var timedOut: Bool
    /// Stopped through its `CancelToken`.
    public var cancelled: Bool

    public init(status: Int32, output: String = "", timedOut: Bool = false, cancelled: Bool = false) {
        self.status = status
        self.output = output
        self.timedOut = timedOut
        self.cancelled = cancelled
    }

    public var succeeded: Bool { status == 0 && !timedOut && !cancelled }
}

/// Stops a running command, and everything it started, from another thread.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: () -> Void] = [:]
    private var nextID = 0
    private var cancelled = false
    private var why: String?

    public init() {}

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Why it was cancelled, when the canceller said (「screen locked」, 「stopped by the user」).
    public var reason: String? {
        lock.lock(); defer { lock.unlock() }
        return why
    }

    public func cancel(reason: String? = nil) {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        why = reason
        let run = Array(handlers.values)
        lock.unlock()
        run.forEach { $0() }
    }

    /// `handler` runs once, on the cancelling thread (at once when already cancelled). The closure returned removes it.
    @discardableResult
    public func onCancel(_ handler: @escaping () -> Void) -> () -> Void {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return {}
        }
        nextID += 1
        let id = nextID
        handlers[id] = handler
        lock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.handlers[id] = nil
            self.lock.unlock()
        }
    }
}

public struct Command: Equatable {
    /// An absolute path, or a name looked up on `PATH`.
    public var executable: String
    public var arguments: [String]
    public var cwd: URL?
    /// Added to (and overriding) the inherited environment.
    public var environment: [String: String]
    public var timeout: TimeInterval
    /// The output is also appended here as it comes (e-mail addresses and certificate names taken out).
    public var logFile: URL?
    /// Stopping it (its timeout, a cancel) kills it at once instead of asking it to end first: for the one command
    /// that must not go on for another moment under a screen that has locked.
    public var hardStop = false

    public init(_ executable: String, _ arguments: [String] = [], cwd: URL? = nil, environment: [String: String] = [:],
                timeout: TimeInterval = 60, logFile: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.cwd = cwd
        self.environment = environment
        self.timeout = timeout
        self.logFile = logFile
    }

    /// For logs: the command as one would type it.
    public var display: String {
        ([executable] + arguments).map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ")
    }

    /// The same command, made to end (with everything it started) within a second or so of this process ending,
    /// however that comes about: a crash, 「退出」, launchd stopping the app, Ctrl-C. A child in a process group of
    /// its own would otherwise run on with nobody watching the screen's lock or the clock. A small shell loop in the
    /// command's own group watches for this process and kills the group when it is gone; `exec` keeps the command
    /// itself as the process that was started, so its exit status, its timeout and its cancel work as before.
    public func endingWithThisProcess(_ pid: pid_t = getpid()) -> Command {
        var wrapped = self
        wrapped.executable = "/bin/sh"
        wrapped.arguments = ["-c", #"( while kill -0 "$0" 2>/dev/null; do sleep 1; done; kill -9 0 ) >/dev/null 2>&1 & exec "$@""#,
                             String(pid), executable] + arguments
        return wrapped
    }
}

public protocol CommandRunning: AnyObject {
    /// Runs the command to its end (or its timeout, or `cancel`) and returns what it printed. Blocks the caller.
    func run(_ command: Command, cancel: CancelToken?) -> CommandResult
}

public extension CommandRunning {
    func run(_ command: Command) -> CommandResult { run(command, cancel: nil) }
}

/// Runs commands as child processes, each in a process group of its own, so that a timeout or a cancel takes down
/// the whole tree (xcodebuild's build service, compilers, codesign) and nothing is left running behind.
public final class ProcessRunner: CommandRunning {
    /// Kept of a long output: the end, where the errors are.
    public static let outputLimit = 4 * 1024 * 1024
    private static let basePath = "/usr/bin:/bin:/usr/sbin:/sbin"

    public init() {}

    public func run(_ command: Command, cancel: CancelToken?) -> CommandResult {
        if let cancel, cancel.isCancelled { return CommandResult(status: -1, cancelled: true) }
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return CommandResult(status: -1, output: "could not create a pipe") }
        let (readFD, writeFD) = (fds[0], fds[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        if let cwd = command.cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd.path) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // A group of its own; and nothing of ours but the three standard files goes to the child (not the lock file,
        // not another command's pipe).
        posix_spawnattr_setpgroup(&attributes, 0)
        // And signals as a fresh process has them: an app that ignores SIGTERM or SIGPIPE itself would otherwise
        // start children that ignore them too, and that could not be asked to stop.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in 1..<NSIG where signal != SIGKILL && signal != SIGSTOP { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigmask(&attributes, &unblocked)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                    | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        var environment = ProcessInfo.processInfo.environment
        let inherited = environment["PATH"].map { $0.isEmpty ? Self.basePath : $0 } ?? Self.basePath
        environment["PATH"] = inherited.contains("/usr/bin") ? inherited : inherited + ":" + Self.basePath
        environment["GIT_TERMINAL_PROMPT"] = "0"
        for (key, value) in command.environment { environment[key] = value }

        let argv: [UnsafeMutablePointer<CChar>?] = ([command.executable] + command.arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let spawned = command.executable.hasPrefix("/")
            ? posix_spawn(&pid, command.executable, &actions, &attributes, argv, envp)
            : posix_spawnp(&pid, command.executable, &actions, &attributes, argv, envp)
        close(writeFD)
        guard spawned == 0 else {
            close(readFD)
            return CommandResult(status: -1, output: "could not start \(command.executable): \(String(cString: strerror(spawned)))")
        }

        // The output, on a thread of its own, until every holder of the pipe has gone.
        let collector = OutputCollector(limit: Self.outputLimit, logFile: command.logFile)
        let drained = DispatchSemaphore(value: 0)
        let reader = Thread {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(readFD, &buffer, buffer.count)
                if count > 0 {
                    collector.append(buffer, count: count)
                } else if count == 0 || errno != EINTR {
                    break
                }
            }
            drained.signal()
        }
        reader.stackSize = 512 * 1024
        reader.start()

        let stop = StopFlag()
        let stopSignal = command.hardStop ? SIGKILL : SIGTERM
        let removeHandler = cancel?.onCancel {
            stop.set()
            kill(-pid, stopSignal)
        }
        defer { removeHandler?() }

        let deadline = Date().addingTimeInterval(command.timeout)
        var status: Int32 = 0
        var timedOut = false
        var killDeadline: Date?
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1 && errno != EINTR {
                status = -1
                break
            }
            let now = Date()
            if killDeadline == nil, now >= deadline || stop.isSet {
                timedOut = !stop.isSet
                kill(-pid, stopSignal)
                // Time to tidy up, then the hard way.
                killDeadline = now.addingTimeInterval(5)
            } else if let limit = killDeadline, now >= limit {
                kill(-pid, SIGKILL)
                killDeadline = .distantFuture
            }
            usleep(50_000)
        }
        // Whatever the command left running goes with it.
        kill(-pid, SIGKILL)
        if drained.wait(timeout: .now() + 3) == .timedOut {
            // Something outside the group still holds the pipe: stop listening to it.
            close(readFD)
            _ = drained.wait(timeout: .now() + 1)
        } else {
            close(readFD)
        }
        collector.finish()

        let exit: Int32
        if status == -1 {
            exit = -1
        } else if status & 0x7f == 0 {
            exit = (status >> 8) & 0xff
        } else {
            exit = 128 + (status & 0x7f)
        }
        return CommandResult(status: exit, output: collector.text(), timedOut: timedOut, cancelled: stop.isSet)
    }
}

private final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func set() {
        lock.lock(); value = true; lock.unlock()
    }
}

/// The end of a command's output, and its copy in a log file.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var dropped = false
    private let limit: Int
    private let handle: FileHandle?
    /// Output not yet in the log file: the start of a line whose end has not come.
    private var unwritten = Data()

    init(limit: Int, logFile: URL?) {
        self.limit = limit
        if let logFile {
            try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logFile.path) {
                FileManager.default.createFile(atPath: logFile.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: logFile)
            _ = try? handle?.seekToEnd()
        } else {
            handle = nil
        }
    }

    deinit {
        finish()
        try? handle?.close()
    }

    /// The log file gets whole lines, with addresses and certificate names taken out (xcodebuild prints the signing
    /// certificate's name, which for a free account is the Apple ID). Whole lines, so that none is cut in two.
    private func write(_ lines: Data) {
        guard let handle, !lines.isEmpty else { return }
        try? handle.write(contentsOf: Data(SignerLog.redact(String(decoding: lines, as: UTF8.self)).utf8))
    }

    /// The last line, if the output did not end with a newline.
    func finish() {
        lock.lock()
        write(unwritten)
        unwritten = Data()
        lock.unlock()
    }

    func append(_ bytes: [UInt8], count: Int) {
        let chunk = Data(bytes[0..<count])
        lock.lock()
        if handle != nil {
            unwritten.append(chunk)
            if let newline = unwritten.lastIndex(of: 0x0A) {
                write(unwritten.prefix(through: newline))
                unwritten = Data(unwritten.suffix(from: unwritten.index(after: newline)))
            } else if unwritten.count > 256 * 1024 {
                write(unwritten)
                unwritten = Data()
            }
        }
        data.append(chunk)
        if data.count > limit + limit / 4 {
            data = data.suffix(limit)
            dropped = true
        }
        lock.unlock()
    }

    func text() -> String {
        lock.lock(); defer { lock.unlock() }
        let text = String(decoding: data, as: UTF8.self)
        return dropped ? "[earlier output left out]\n" + text : text
    }
}
