import Foundation

/// `state.json`: what the tool knows from its own past runs. Everything here can be lost without harm: the next
/// pass finds it out again or asks.
public struct SignerState: Codable, Equatable {
    /// The copy this tool installed on the phone.
    public struct Phone: Codable, Equatable {
        /// The user wants the app kept on the phone: 「安装到手机」 was done, and the app has not been deleted there
        /// since. Without it nothing is installed by itself.
        public var wanted = false
        public var commit: String?
        /// When that copy stops opening: the expiry of the profile it was signed with.
        public var expiry: Date?
        public var installedAt: Date?
        /// The phone and bundle ID this is true for (a change of either starts over).
        public var udid: String?
        public var bundleID: String?

        public init() {}

        /// Every key may be missing (a file written by another version of the tool).
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            wanted = try values.decodeIfPresent(Bool.self, forKey: .wanted) ?? false
            commit = try values.decodeIfPresent(String.self, forKey: .commit)
            expiry = try values.decodeIfPresent(Date.self, forKey: .expiry)
            installedAt = try values.decodeIfPresent(Date.self, forKey: .installedAt)
            udid = try values.decodeIfPresent(String.self, forKey: .udid)
            bundleID = try values.decodeIfPresent(String.self, forKey: .bundleID)
        }
    }

    /// What is remembered about Xcode's developer account, to notice when Xcode drops it and to put it back.
    public struct Account: Codable, Equatable {
        /// `DVTDeveloperAccountManagerAppleIDLists` as last seen with an account in it (a property list).
        public var remembered: Data?
        public var rememberedAt: Date?
        /// Since when the list has been empty.
        public var emptySince: Date?
        /// When the tool last wrote the remembered list back.
        public var restoredAt: Date?
        /// A profile step has worked since that restore: the account it brought back is good.
        public var restoreVerified = true
        /// The list emptied again after a restore that was never verified: restoring does not help, a sign-in does.
        public var restoreFailed = false
        /// The last profile step failed on the account; no unattended try until something changes.
        public var trouble: FailureKind?
        public var troubleSince: Date?
        /// The accounts listed when the trouble began: a different list means the user did something about it.
        public var listAtTrouble: [String] = []
        /// Xcode has been seen running since the trouble began (the user may have signed in there).
        public var xcodeSeenSinceTrouble = false

        public init() {}

        /// Every key may be missing (a file written by another version of the tool).
        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            remembered = try values.decodeIfPresent(Data.self, forKey: .remembered)
            rememberedAt = try values.decodeIfPresent(Date.self, forKey: .rememberedAt)
            emptySince = try values.decodeIfPresent(Date.self, forKey: .emptySince)
            restoredAt = try values.decodeIfPresent(Date.self, forKey: .restoredAt)
            restoreVerified = try values.decodeIfPresent(Bool.self, forKey: .restoreVerified) ?? true
            restoreFailed = try values.decodeIfPresent(Bool.self, forKey: .restoreFailed) ?? false
            // A kind this version does not know is as good as none.
            trouble = (try? values.decodeIfPresent(FailureKind.self, forKey: .trouble)) ?? nil
            troubleSince = try values.decodeIfPresent(Date.self, forKey: .troubleSince)
            listAtTrouble = try values.decodeIfPresent([String].self, forKey: .listAtTrouble) ?? []
            xcodeSeenSinceTrouble = try values.decodeIfPresent(Bool.self, forKey: .xcodeSeenSinceTrouble) ?? false
        }
    }

    public struct LastRun: Codable, Equatable {
        public var at: Date
        /// One line in the user's language: what the last pass did or why it could not.
        public var text: String
        public var failed: Bool

        public init(at: Date, text: String, failed: Bool) {
            self.at = at
            self.text = text
            self.failed = failed
        }
    }

    public var phone = Phone()
    public var account = Account()
    /// The newest commit seen on the branch.
    public var head: String?
    public var headSubject: String?
    public var fetchedAt: Date?
    public var fetchFailingSince: Date?
    /// A commit that does not compile: not built again by itself until the branch moves on (or a day has passed,
    /// in case it was the Mac and not the commit).
    public var badCommit: String?
    public var badCommitAt: Date?
    /// The UUID of a profile the phone refused: not signed with again.
    public var rejectedProfile: String?
    /// Installs the phone refused in a row. One may be the profile's doing; more are not.
    public var rejections = 0
    /// The phone (its UDID) that the team's profile did not list: it has to be registered with the team, which
    /// needs it connected. Kept so that the profile is not asked for again and again in vain until then.
    public var unregisteredDevice: String?
    /// Steps not to be tried unattended before a time (`profile`, `install`, `fetch`, `build:<commit>`).
    public var holds: [String: Date] = [:]
    /// When each kind of notification was last shown.
    public var notified: [String: Date] = [:]
    public var last: LastRun?

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        phone = try values.decodeIfPresent(Phone.self, forKey: .phone) ?? Phone()
        account = try values.decodeIfPresent(Account.self, forKey: .account) ?? Account()
        head = try values.decodeIfPresent(String.self, forKey: .head)
        headSubject = try values.decodeIfPresent(String.self, forKey: .headSubject)
        fetchedAt = try values.decodeIfPresent(Date.self, forKey: .fetchedAt)
        fetchFailingSince = try values.decodeIfPresent(Date.self, forKey: .fetchFailingSince)
        badCommit = try values.decodeIfPresent(String.self, forKey: .badCommit)
        badCommitAt = try values.decodeIfPresent(Date.self, forKey: .badCommitAt)
        rejectedProfile = try values.decodeIfPresent(String.self, forKey: .rejectedProfile)
        rejections = try values.decodeIfPresent(Int.self, forKey: .rejections) ?? 0
        unregisteredDevice = try values.decodeIfPresent(String.self, forKey: .unregisteredDevice)
        holds = try values.decodeIfPresent([String: Date].self, forKey: .holds) ?? [:]
        notified = try values.decodeIfPresent([String: Date].self, forKey: .notified) ?? [:]
        last = try values.decodeIfPresent(LastRun.self, forKey: .last)
    }

    public func held(_ step: String, at now: Date) -> Date? {
        guard let until = holds[step], until > now else { return nil }
        return until
    }

    /// The copy on the phone as known for this phone and bundle ID (nil when the record is for another).
    public func installed(udid: String?, bundleID: String?) -> Phone? {
        guard phone.commit != nil, phone.udid == udid, phone.bundleID == bundleID else { return nil }
        return phone
    }
}
