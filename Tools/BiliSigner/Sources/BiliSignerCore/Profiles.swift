import Foundation
import Security
import CryptoKit

/// A provisioning profile (`.mobileprovision`): the signed property list that lets one team's development
/// certificates run one app ID on the listed devices until its expiry.
public struct ProvisioningProfile: Equatable {
    public var uuid: String
    public var name: String
    public var teamID: String
    /// `Entitlements.application-identifier`: `<team>.<bundle ID>`, or `<team>.*` for a wildcard profile.
    public var appID: String
    public var created: Date?
    public var expiry: Date
    /// The hardware UDIDs it covers; nil = any device (not what a development profile has).
    public var devices: [String]?
    /// SHA-1 of each certificate it was issued for, upper-case hex: `security find-identity` prints the same.
    public var certificateSHA1s: [String]
    /// The file's bytes, to embed in the app as they are.
    public var data: Data
    public var url: URL?

    public enum ParseError: Error, Equatable {
        case notAProfile
        case missing(String)
    }

    public init(data: Data, url: URL? = nil) throws {
        guard let content = Self.signedContent(of: data),
              let plist = try? PropertyListSerialization.propertyList(from: content, format: nil) as? [String: Any] else {
            throw ParseError.notAProfile
        }
        guard let expiry = plist["ExpirationDate"] as? Date else { throw ParseError.missing("ExpirationDate") }
        guard let entitlements = plist["Entitlements"] as? [String: Any],
              let appID = entitlements["application-identifier"] as? String else {
            throw ParseError.missing("Entitlements.application-identifier")
        }
        let teams = plist["TeamIdentifier"] as? [String] ?? []
        guard let team = teams.first ?? (entitlements["com.apple.developer.team-identifier"] as? String) else {
            throw ParseError.missing("TeamIdentifier")
        }
        self.uuid = plist["UUID"] as? String ?? ""
        self.name = plist["Name"] as? String ?? ""
        self.teamID = team
        self.appID = appID
        self.created = plist["CreationDate"] as? Date
        self.expiry = expiry
        self.devices = (plist["ProvisionsAllDevices"] as? Bool) == true ? nil : (plist["ProvisionedDevices"] as? [String] ?? [])
        self.certificateSHA1s = (plist["DeveloperCertificates"] as? [Data] ?? []).map(Self.sha1)
        self.data = data
        self.url = url
    }

    /// For this app, exactly or through a wildcard.
    public func matches(team: String, bundleID: String) -> Bool {
        guard teamID == team else { return false }
        let wanted = team + "." + bundleID
        if appID == wanted { return true }
        guard appID.hasSuffix("*") else { return false }
        return wanted.hasPrefix(appID.dropLast())
    }

    public func lists(device udid: String) -> Bool {
        guard let devices else { return true }
        return devices.contains { $0.caseInsensitiveCompare(udid) == .orderedSame }
    }

    /// One of the certificates it was issued for has its key in the keychain (`identities`: their SHA-1s).
    public func signingIdentity(among identities: Set<String>) -> String? {
        certificateSHA1s.first { identities.contains($0) }
    }

    public func hoursLeft(at now: Date) -> Double { expiry.timeIntervalSince(now) / 3600 }

    static func sha1(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02X", $0) }.joined()
    }

    /// The property list inside the CMS envelope. The signature is not checked: the phone does that, and a profile
    /// that fails there is reported by the install.
    static func signedContent(of data: Data) -> Data? {
        var created: CMSDecoder?
        if CMSDecoderCreate(&created) == errSecSuccess, let decoder = created {
            let fed = data.withUnsafeBytes { bytes -> OSStatus in
                guard let base = bytes.baseAddress else { return errSecParam }
                return CMSDecoderUpdateMessage(decoder, base, data.count)
            }
            var content: CFData?
            if fed == errSecSuccess, CMSDecoderFinalizeMessage(decoder) == errSecSuccess,
               CMSDecoderCopyContent(decoder, &content) == errSecSuccess, let content, CFDataGetLength(content) > 0 {
                return content as Data
            }
        }
        // An envelope the decoder will not take: the list sits in it as plain text.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        return data.subdata(in: start.lowerBound..<end.upperBound)
    }
}

/// The profiles at hand: the tool's own copies and Xcode's cache.
public struct ProfileStore {
    /// The tool's copies (`profiles/`), which Xcode never touches.
    public let folder: URL
    public let xcodeFolders: [URL]
    private var manager: FileManager { .default }

    public init(folder: URL, xcodeFolders: [URL] = SignerPaths.xcodeProfileFolders) {
        self.folder = folder
        self.xcodeFolders = xcodeFolders
    }

    /// Where profiles moved out of Xcode's cache wait until the new one is in (`setAside`).
    var asideFolder: URL { folder.appendingPathComponent("aside", isDirectory: true) }

    public func all() -> [ProvisioningProfile] {
        ([folder] + xcodeFolders).flatMap(profiles(in:))
    }

    func profiles(in folder: URL) -> [ProvisioningProfile] {
        let files = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { ["mobileprovision", "provisionprofile"].contains($0.pathExtension.lowercased()) }
            .compactMap { url in (try? Data(contentsOf: url)).flatMap { try? ProvisioningProfile(data: $0, url: url) } }
    }

    /// The profile to sign with: for this app, not expired, listing the phone, issued for a certificate whose key is
    /// here; of those, the one that lasts longest. `rejected`: the UUID of one the phone refused.
    public func best(team: String, bundleID: String, device: String?, identities: Set<String>, now: Date,
                     excluding rejected: String? = nil) -> ProvisioningProfile? {
        all().filter { profile in
            profile.matches(team: team, bundleID: bundleID) && profile.expiry > now
                && (device.map(profile.lists(device:)) ?? true) && profile.signingIdentity(among: identities) != nil
                && (rejected == nil || profile.uuid != rejected)
        }.max { ($0.expiry, $0.appID.hasSuffix("*") ? 0 : 1) < ($1.expiry, $1.appID.hasSuffix("*") ? 0 : 1) }
    }

    /// Keeps a copy of a profile just received, and drops the tool's older copies for the same app.
    @discardableResult
    public func keep(_ profile: ProvisioningProfile) throws -> ProvisioningProfile {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = (profile.uuid.isEmpty ? UUID().uuidString : profile.uuid) + ".mobileprovision"
        let url = folder.appendingPathComponent(name)
        try profile.data.write(to: url, options: .atomic)
        // By file name: the folder's listing may spell the same path another way.
        for old in profiles(in: folder) where old.appID == profile.appID && old.teamID == profile.teamID
            && old.url?.lastPathComponent != name && old.expiry <= profile.expiry {
            if let oldURL = old.url { try? manager.removeItem(at: oldURL) }
        }
        var kept = profile
        kept.url = url
        return kept
    }

    /// Moves this app's profiles out of Xcode's cache, so that Xcode asks Apple for a new one instead of taking a
    /// cached one that still has days left. `putBack` undoes it when no new one came.
    public func setAside(team: String, bundleID: String) {
        try? manager.createDirectory(at: asideFolder, withIntermediateDirectories: true)
        for folder in xcodeFolders {
            for profile in profiles(in: folder) where profile.matches(team: team, bundleID: bundleID)
                && !profile.appID.hasSuffix("*") {
                guard let url = profile.url else { continue }
                let target = asideFolder.appendingPathComponent(url.lastPathComponent)
                try? manager.removeItem(at: target)
                try? manager.moveItem(at: url, to: target)
            }
        }
    }

    /// Profiles set aside go back to Xcode's cache unless a later one for the same app is there now; also what a run
    /// that was killed half-way left behind (called at every start).
    public func putBack(now: Date = Date()) {
        guard let home = xcodeFolders.first else { return }
        let cached = xcodeFolders.flatMap(profiles(in:))
        for profile in profiles(in: asideFolder) {
            guard let url = profile.url else { continue }
            let superseded = cached.contains { $0.appID == profile.appID && $0.teamID == profile.teamID && $0.expiry >= profile.expiry }
            let target = home.appendingPathComponent(url.lastPathComponent)
            if superseded || profile.expiry <= now || manager.fileExists(atPath: target.path) {
                try? manager.removeItem(at: url)
            } else {
                try? manager.createDirectory(at: home, withIntermediateDirectories: true)
                try? manager.moveItem(at: url, to: target)
            }
        }
    }
}
