import Foundation
import AppKit

/// A development team an Xcode account belongs to.
public struct XcodeTeam: Equatable, Codable {
    public var id: String
    public var name: String
    /// A free 「Personal Team」: profiles last 7 days.
    public var isFree: Bool

    public init(id: String, name: String = "", isFree: Bool = true) {
        self.id = id
        self.name = name
        self.isFree = isFree
    }
}

/// Xcode's preferences, as far as its developer accounts go. Reading them does not touch the keychain.
public protocol XcodeAccountAccessing: AnyObject {
    /// `DVTDeveloperAccountManagerAppleIDLists`: for each of Apple's environments, the accounts Xcode shows in
    /// Settings → Accounts. nil when the key is not there.
    func accountLists() -> [String: Any]?
    func setAccountLists(_ lists: [String: Any]) -> Bool
    /// `IDEProvisioningTeamByIdentifier`: the teams Xcode has seen, by account identifier. It outlives an account
    /// that Xcode dropped.
    func teamsByAccount() -> [String: [XcodeTeam]]
    func isXcodeRunning() -> Bool
    /// A normal quit (Xcode saves, and may ask about unsaved work); false when it is not running.
    func askXcodeToQuit() -> Bool
}

public enum XcodeAccounts {
    public static let domain = "com.apple.dt.Xcode"
    public static let listsKey = "DVTDeveloperAccountManagerAppleIDLists"
    public static let productionKey = "IDE.Identifiers.Prod"
    public static let teamsKey = "IDEProvisioningTeamByIdentifier"

    /// The identifiers of the accounts signed in (the production list).
    public static func identifiers(in lists: [String: Any]?) -> [String] {
        (lists?[productionKey] as? [[String: Any]] ?? []).compactMap { $0["identifier"] as? String }.filter { !$0.isEmpty }
    }

    /// The lists as Xcode writes them for these accounts.
    public static func lists(for identifiers: [String]) -> [String: Any] {
        [productionKey: identifiers.map { ["identifier": $0] }]
    }

    /// `lists` with the production accounts put back from `remembered`, keeping whatever else is in either.
    public static func restored(current: [String: Any]?, remembered: [String: Any]) -> [String: Any] {
        var result = remembered
        for (key, value) in current ?? [:] where key != productionKey { result[key] = value }
        return result
    }

    public static func encode(_ lists: [String: Any]) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: lists, format: .binary, options: 0)
    }

    public static func decode(_ data: Data?) -> [String: Any]? {
        guard let data else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

public final class SystemXcodeAccount: XcodeAccountAccessing {
    private let domain = XcodeAccounts.domain as CFString

    public init() {}

    public func accountLists() -> [String: Any]? {
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(XcodeAccounts.listsKey as CFString, domain) as? [String: Any]
    }

    public func setAccountLists(_ lists: [String: Any]) -> Bool {
        CFPreferencesSetAppValue(XcodeAccounts.listsKey as CFString, lists as CFDictionary, domain)
        return CFPreferencesAppSynchronize(domain)
    }

    public func teamsByAccount() -> [String: [XcodeTeam]] {
        CFPreferencesAppSynchronize(domain)
        let raw = CFPreferencesCopyAppValue(XcodeAccounts.teamsKey as CFString, domain) as? [String: Any] ?? [:]
        return raw.compactMapValues { value in
            (value as? [[String: Any]])?.compactMap { team in
                guard let id = team["teamID"] as? String, !id.isEmpty else { return nil }
                return XcodeTeam(id: id, name: team["teamName"] as? String ?? "",
                                 isFree: (team["isFreeProvisioningTeam"] as? Bool) ?? ((team["teamType"] as? String) == "Personal Team"))
            }
        }
    }

    public func isXcodeRunning() -> Bool {
        // Asked of the process itself as well: the list of running applications can lag behind in a program
        // that runs no run loop (the command line waiting for Xcode to quit).
        NSRunningApplication.runningApplications(withBundleIdentifier: XcodeAccounts.domain).contains { app in
            !app.isTerminated && (kill(app.processIdentifier, 0) == 0 || errno == EPERM)
        }
    }

    public func askXcodeToQuit() -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: XcodeAccounts.domain)
        return !running.isEmpty && running.allSatisfy { $0.terminate() }
    }
}
