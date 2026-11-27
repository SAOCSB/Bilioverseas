import XCTest
@testable import BiliSignerCore

final class ProfileTests: XCTestCase {
    func testReadsWhatSigningNeeds() throws {
        let profile = Fixtures.profile(expiresIn: 100, uuid: "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(profile.uuid, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(profile.teamID, Fixtures.team)
        XCTAssertEqual(profile.appID, Fixtures.team + "." + Fixtures.bundleID)
        XCTAssertEqual(profile.devices, [Fixtures.udid])
        XCTAssertEqual(profile.certificateSHA1s, [Fixtures.certificateSHA1])
        XCTAssertEqual(profile.hoursLeft(at: Fixtures.now), 100, accuracy: 0.01)
        XCTAssertEqual(profile.certificateSHA1s.first?.count, 40)
        XCTAssertEqual(profile.certificateSHA1s.first, profile.certificateSHA1s.first?.uppercased())
    }

    func testReadsAProfileInItsSignedEnvelope() throws {
        // A real profile is this list inside a CMS signature: made here with a throwaway certificate.
        let folder = Fixtures.temporaryFolder(self)
        let runner = ProcessRunner()
        let plist = folder.appendingPathComponent("profile.plist")
        try Fixtures.profilePlist(expiresIn: 50).write(to: plist)
        let key = runner.run(Command("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                                                         "-subj", "/CN=Test", "-keyout", "key.pem", "-out", "cert.pem"],
                                     cwd: folder, timeout: 60))
        let signed = runner.run(Command("/usr/bin/openssl", ["smime", "-sign", "-binary", "-in", "profile.plist", "-signer", "cert.pem",
                                                            "-inkey", "key.pem", "-outform", "DER", "-nodetach",
                                                            "-out", "test.mobileprovision"], cwd: folder, timeout: 60))
        try XCTSkipUnless(key.succeeded && signed.succeeded, "openssl could not make the envelope here")
        let data = try Data(contentsOf: folder.appendingPathComponent("test.mobileprovision"))
        XCTAssertNotEqual(data.prefix(5), Data("<?xml".utf8))
        let profile = try ProvisioningProfile(data: data)
        XCTAssertEqual(profile.appID, Fixtures.team + "." + Fixtures.bundleID)
        XCTAssertEqual(profile.hoursLeft(at: Fixtures.now), 50, accuracy: 0.01)
        XCTAssertEqual(profile.data, data)
    }

    func testRefusesWhatIsNoProfile() {
        XCTAssertThrowsError(try ProvisioningProfile(data: Data("not a profile".utf8)))
        XCTAssertThrowsError(try ProvisioningProfile(data: Data()))
        let noExpiry = try! PropertyListSerialization.data(fromPropertyList: ["Entitlements": ["application-identifier": "A.b"]],
                                                           format: .xml, options: 0)
        XCTAssertThrowsError(try ProvisioningProfile(data: noExpiry)) { XCTAssertEqual($0 as? ProvisioningProfile.ParseError, .missing("ExpirationDate")) }
    }

    func testMatchesItsAppExactlyOrThroughAWildcard() {
        let exact = Fixtures.profile()
        XCTAssertTrue(exact.matches(team: Fixtures.team, bundleID: Fixtures.bundleID))
        XCTAssertFalse(exact.matches(team: Fixtures.team, bundleID: Fixtures.bundleID + ".other"))
        XCTAssertFalse(exact.matches(team: "ZZZZZ99999", bundleID: Fixtures.bundleID))
        let wildcard = Fixtures.profile(appID: Fixtures.team + ".*")
        XCTAssertTrue(wildcard.matches(team: Fixtures.team, bundleID: "anything.at.all"))
        let partial = Fixtures.profile(appID: Fixtures.team + ".io.github.*")
        XCTAssertTrue(partial.matches(team: Fixtures.team, bundleID: "io.github.example.app"))
        XCTAssertFalse(partial.matches(team: Fixtures.team, bundleID: "com.example.app"))
    }

    func testDeviceListIsComparedWithoutCase() {
        let profile = Fixtures.profile(devices: ["00008140-000a1b2c3d4e001c"])
        XCTAssertTrue(profile.lists(device: Fixtures.udid))
        XCTAssertFalse(profile.lists(device: "00008140-FFFFFFFFFFFFFFFF"))
        XCTAssertTrue(Fixtures.profile(devices: nil).lists(device: "anything"))
    }

    func testBestProfileIsTheLongestLastingUsableOne() throws {
        let folder = Fixtures.temporaryFolder(self)
        let own = folder.appendingPathComponent("own"), cache = folder.appendingPathComponent("cache")
        let store = ProfileStore(folder: own, xcodeFolders: [cache])
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let identities: Set<String> = [Fixtures.certificateSHA1]
        func cached(_ name: String, _ data: Data) throws { try data.write(to: cache.appendingPathComponent(name + ".mobileprovision")) }
        try cached("short", Fixtures.profilePlist(expiresIn: 20))
        try cached("long", Fixtures.profilePlist(expiresIn: 150, uuid: "LONG"))
        try cached("expired", Fixtures.profilePlist(expiresIn: -1))
        try cached("other-phone", Fixtures.profilePlist(expiresIn: 160, devices: ["00008140-OTHER"]))
        try cached("other-cert", Fixtures.profilePlist(expiresIn: 165, certificates: [Data("another".utf8)]))
        try cached("other-app", Fixtures.profilePlist(appID: Fixtures.team + ".com.other", expiresIn: 167))
        try Data("junk".utf8).write(to: cache.appendingPathComponent("junk.mobileprovision"))
        try Fixtures.profilePlist(expiresIn: 166).write(to: cache.appendingPathComponent("not-a-profile.txt"))

        let best = store.best(team: Fixtures.team, bundleID: Fixtures.bundleID, device: Fixtures.udid, identities: identities, now: Fixtures.now)
        XCTAssertEqual(best?.uuid, "LONG")
        // Without the key of any of its certificates a profile cannot be signed with.
        XCTAssertNil(store.best(team: Fixtures.team, bundleID: Fixtures.bundleID, device: Fixtures.udid, identities: [], now: Fixtures.now))
        // Later on, the long one has run out too.
        XCTAssertNil(store.best(team: Fixtures.team, bundleID: Fixtures.bundleID, device: Fixtures.udid, identities: identities,
                                now: Fixtures.now.addingTimeInterval(200 * 3600)))
        // The tool's own copy counts as well, and wins when it lasts longer.
        try store.keep(Fixtures.profile(expiresIn: 160, uuid: "OWN"))
        XCTAssertEqual(store.best(team: Fixtures.team, bundleID: Fixtures.bundleID, device: Fixtures.udid, identities: identities,
                                  now: Fixtures.now)?.uuid, "OWN")
    }

    func testKeepingANewProfileDropsTheOlderCopies() throws {
        let folder = Fixtures.temporaryFolder(self)
        let store = ProfileStore(folder: folder, xcodeFolders: [])
        try store.keep(Fixtures.profile(expiresIn: 30, uuid: "OLD"))
        try store.keep(Fixtures.profile(appID: Fixtures.team + ".com.other", expiresIn: 10, uuid: "OTHER-APP"))
        let kept = try store.keep(Fixtures.profile(expiresIn: 168, uuid: "NEW"))
        XCTAssertEqual(kept.url?.lastPathComponent, "NEW.mobileprovision")
        XCTAssertEqual(Set(store.all().map(\.uuid)), ["NEW", "OTHER-APP"])
    }

    func testProfilesSetAsideComeBackWhenNoNewOneArrived() throws {
        let folder = Fixtures.temporaryFolder(self)
        let cache = folder.appendingPathComponent("cache")
        let store = ProfileStore(folder: folder.appendingPathComponent("own"), xcodeFolders: [cache])
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Fixtures.profilePlist(expiresIn: 60, uuid: "MINE").write(to: cache.appendingPathComponent("mine.mobileprovision"))
        try Fixtures.profilePlist(appID: Fixtures.team + ".com.other", uuid: "OTHER").write(to: cache.appendingPathComponent("other.mobileprovision"))
        try Fixtures.profilePlist(appID: Fixtures.team + ".*", uuid: "WILD").write(to: cache.appendingPathComponent("wild.mobileprovision"))

        store.setAside(team: Fixtures.team, bundleID: Fixtures.bundleID)
        // Only this app's own profile leaves; another app's and the wildcard stay.
        XCTAssertEqual(Set(store.profiles(in: cache).map(\.uuid)), ["OTHER", "WILD"])
        // Nothing new came (the step failed, or the run was killed and this is the next start): it goes back.
        store.putBack(now: Fixtures.now)
        XCTAssertEqual(Set(store.profiles(in: cache).map(\.uuid)), ["MINE", "OTHER", "WILD"])
        XCTAssertTrue(store.profiles(in: store.asideFolder).isEmpty)

        // A new one came: the old one is not put back.
        store.setAside(team: Fixtures.team, bundleID: Fixtures.bundleID)
        try Fixtures.profilePlist(expiresIn: 168, uuid: "FRESH").write(to: cache.appendingPathComponent("fresh.mobileprovision"))
        store.putBack(now: Fixtures.now)
        XCTAssertEqual(Set(store.profiles(in: cache).map(\.uuid)), ["FRESH", "OTHER", "WILD"])
        XCTAssertTrue(store.profiles(in: store.asideFolder).isEmpty)
    }
}
