import Foundation

/// `config.json`: what to build, for which phone, and what the tool may do by itself. Every key is optional in the
/// file; the menu writes the ones the user changes.
public struct SignerConfig: Codable, Equatable {
    public var repoURL = "https://github.com/SAOCSB/Bilioverseas.git"
    public var branch = "claude/ios-overseas-client"
    public var scheme = "BiliOverseas"
    /// `<productName>.app`.
    public var productName = "BiliOverseas"
    /// The app's bundle ID on the phone. nil = `<the project's own>.<team>`, which is free for any account.
    public var bundleID: String?
    /// nil = the team of the profile in use, else the only team Xcode knows.
    public var teamID: String?
    /// The phone's hardware UDID. nil = the only paired iPhone or iPad.
    public var deviceUDID: String?
    /// Sign again by itself before the profile runs out.
    public var autoRenew = true
    /// Install new commits of the branch by itself.
    public var autoUpdate = true
    /// A new profile is asked for once the installed one has less than this left. Free profiles last 168 hours.
    public var renewWhenHoursLeft: Double = 96
    /// Under this, installing no longer waits for the app to be closed on the phone, and the user is told what is
    /// in the way.
    public var urgentHoursLeft: Double = 24

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = SignerConfig()
        repoURL = try values.decodeIfPresent(String.self, forKey: .repoURL) ?? fallback.repoURL
        branch = try values.decodeIfPresent(String.self, forKey: .branch) ?? fallback.branch
        scheme = try values.decodeIfPresent(String.self, forKey: .scheme) ?? fallback.scheme
        productName = try values.decodeIfPresent(String.self, forKey: .productName) ?? fallback.productName
        bundleID = try values.decodeIfPresent(String.self, forKey: .bundleID)
        teamID = try values.decodeIfPresent(String.self, forKey: .teamID)
        deviceUDID = try values.decodeIfPresent(String.self, forKey: .deviceUDID)
        autoRenew = try values.decodeIfPresent(Bool.self, forKey: .autoRenew) ?? fallback.autoRenew
        autoUpdate = try values.decodeIfPresent(Bool.self, forKey: .autoUpdate) ?? fallback.autoUpdate
        renewWhenHoursLeft = try values.decodeIfPresent(Double.self, forKey: .renewWhenHoursLeft) ?? fallback.renewWhenHoursLeft
        urgentHoursLeft = try values.decodeIfPresent(Double.self, forKey: .urgentHoursLeft) ?? fallback.urgentHoursLeft
        // Out of range values would make it renew all the time, or never.
        renewWhenHoursLeft = min(max(renewWhenHoursLeft, 12), 150)
        urgentHoursLeft = min(max(urgentHoursLeft, 1), renewWhenHoursLeft)
    }

    /// The project's bundle ID with the team appended: unique to the account, as free provisioning needs.
    public static func defaultBundleID(team: String) -> String { "io.github.bilioverseas.app." + team }

    public func resolvedBundleID(team: String) -> String {
        if let bundleID, !bundleID.isEmpty { return bundleID }
        return Self.defaultBundleID(team: team)
    }
}

/// Reads and writes the JSON files under the data folder. A file that is missing or cannot be read gives the
/// defaults (and is left alone until something is saved).
public struct JSONFile<Value: Codable> {
    public let url: URL

    public init(_ url: URL) { self.url = url }

    public func load(default fallback: @autoclosure () -> Value) -> Value {
        guard let data = try? Data(contentsOf: url) else { return fallback() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Value.self, from: data)) ?? fallback()
    }

    /// A file that is there but cannot be read (a hand edit gone wrong, a file from another version) is copied to
    /// `<name>.bad`. Whoever is about to write over the file calls this first; reading alone never writes.
    public func keepUnreadableAside() {
        guard let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if (try? decoder.decode(Value.self, from: data)) == nil {
            try? data.write(to: url.appendingPathExtension("bad"), options: .atomic)
        }
    }

    public func save(_ value: Value) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
