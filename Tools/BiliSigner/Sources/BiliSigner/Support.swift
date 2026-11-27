import Foundation
import BiliSignerCore

/// A Bool that any thread may read and set.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) { self.value = value }

    func get() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ new: Bool) {
        lock.lock()
        value = new
        lock.unlock()
    }
}

/// What makes the menu-bar app run once per data folder: an exclusive `flock` on a file there, taken at launch and
/// kept until the process ends (the descriptor is never closed).
enum InstanceLock {
    enum Outcome {
        case held
        /// Another copy of the app has it.
        case taken
        /// The file could not be opened: nothing to go by, so this copy carries on.
        case unavailable
    }

    static func acquire(_ url: URL) -> Outcome {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not passed on to the commands the app starts: they would keep the lock after the app has gone.
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { return .unavailable }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return .held }
        let taken = errno == EWOULDBLOCK
        close(descriptor)
        return taken ? .taken : .unavailable
    }
}

enum Program {
    /// The name the app goes by in front of the user.
    static let displayName = "Bilioverseas 续签"

    /// This program's own file, with symbolic links followed (`~/.local/bin/bilisign` leads into the app).
    static var executable: String {
        let path = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// A team ID or device UDID as it may be shown: its first four characters.
    static func short(_ identifier: String) -> String {
        identifier.count > 4 ? String(identifier.prefix(4)) + "…" : identifier
    }
}
