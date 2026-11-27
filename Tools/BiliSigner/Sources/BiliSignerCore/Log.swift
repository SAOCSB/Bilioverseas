import Foundation

/// The tool's log: one line per event, local time, in `logs/signer.log`. Kept short (the oldest half goes once it
/// passes `limit`). E-mail addresses never reach it: a certificate's name can hold the Apple ID.
public final class SignerLog: @unchecked Sendable {
    public static let limit = 512 * 1024
    private let file: URL?
    private let echo: Bool
    private let queue = DispatchQueue(label: "bilisigner.log")
    private let formatter: DateFormatter

    /// `echo`: also to standard error (the command-line tool).
    public init(file: URL?, echo: Bool = false) {
        self.file = file
        self.echo = echo
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }

    public func write(_ message: String) {
        let line = formatter.string(from: Date()) + " " + Self.redact(message) + "\n"
        queue.sync {
            if echo { FileHandle.standardError.write(Data(line.utf8)) }
            guard let file else { return }
            let manager = FileManager.default
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: file.path) { manager.createFile(atPath: file.path, contents: nil) }
            guard let handle = try? FileHandle(forWritingTo: file) else { return }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.write(contentsOf: Data(line.utf8))
            if size > UInt64(Self.limit) { trim(file) }
        }
    }

    /// The last `count` lines, oldest first.
    public func tail(_ count: Int) -> [String] {
        queue.sync {
            guard let file, let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
            return Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(count).map(String.init))
        }
    }

    private func trim(_ file: URL) {
        guard let data = try? Data(contentsOf: file) else { return }
        var kept = data.suffix(Self.limit / 2)
        // From the start of a line.
        if let newline = kept.firstIndex(of: 0x0A) { kept = kept.suffix(from: kept.index(after: newline)) }
        try? Data(kept).write(to: file, options: .atomic)
    }

    private static let email = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)

    /// `Apple Development: <the account's name or address> (TEAMID)`, as codesign and xcodebuild print it.
    private static let certificate = try! NSRegularExpression(pattern: #"((?:Apple|iPhone|Mac) (?:Development|Distribution|Developer)): [^"\n(]*"#)

    /// The text with every e-mail address and every signing certificate's name taken out.
    public static func redact(_ text: String) -> String {
        let addresses = email.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "<email>")
        return certificate.stringByReplacingMatches(in: addresses, range: NSRange(addresses.startIndex..., in: addresses),
                                                    withTemplate: "$1: <name> ")
    }
}
