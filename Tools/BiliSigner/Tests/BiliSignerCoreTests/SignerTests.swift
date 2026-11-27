import XCTest
@testable import BiliSignerCore

final class SignerTests: XCTestCase {
    func testReadsIdentitiesAndNothingElse() {
        let output = """
          1) 0123456789ABCDEF0123456789abcdef01234567 "Apple Development: someone@example.com (ABCDE12345)"
          2) FEDCBA9876543210FEDCBA9876543210FEDCBA98 "Apple Development: Other Name (ZZZZZ99999)" (CSSMERR_TP_CERT_EXPIRED)
             2 valid identities found
        """
        let identities = AppSigner.parseIdentities(output)
        XCTAssertEqual(identities.map(\.sha1), ["0123456789ABCDEF0123456789ABCDEF01234567", "FEDCBA9876543210FEDCBA9876543210FEDCBA98"])
        XCTAssertTrue(identities[0].name.contains("ABCDE12345"))
        XCTAssertEqual(AppSigner.parseIdentities("     0 valid identities found"), [])
    }

    func testEntitlementsAreTheFourOfAPlainDevelopmentApp() {
        let entitlements = AppSigner.entitlements(team: "ABCDE12345", bundleID: "io.github.example.app")
        XCTAssertEqual(entitlements["application-identifier"] as? String, "ABCDE12345.io.github.example.app")
        XCTAssertEqual(entitlements["com.apple.developer.team-identifier"] as? String, "ABCDE12345")
        XCTAssertEqual(entitlements["get-task-allow"] as? Bool, true)
        // The group Xcode writes (not the profile's wildcard): what the app saved under it stays readable.
        XCTAssertEqual(entitlements["keychain-access-groups"] as? [String], ["ABCDE12345.io.github.example.app"])
        XCTAssertEqual(entitlements.count, 4)
    }

    /// A stand-in for an unsigned build: a bundle with an Info.plist, an executable and a framework.
    private func makeApp(in folder: URL, plugIn: Bool = false) throws -> URL {
        let app = folder.appendingPathComponent("unsigned/Demo.app", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: app.appendingPathComponent("Frameworks/Lib.framework"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "io.github.project.default", "CFBundleExecutable": "Demo",
                                   "CFBundleName": "Demo", "CFBundleShortVersionString": "1.0.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        try Data("#!/bin/sh\n".utf8).write(to: app.appendingPathComponent("Demo"))
        try Data("lib".utf8).write(to: app.appendingPathComponent("Frameworks/Lib.framework/Lib"))
        if plugIn {
            try manager.createDirectory(at: app.appendingPathComponent("PlugIns/Share.appex"), withIntermediateDirectories: true)
        }
        return app
    }

    func testSigningPreparesACopyAndSignsInsideOut() throws {
        let folder = Fixtures.temporaryFolder(self)
        let paths = SignerPaths(root: folder.appendingPathComponent("root"))
        let unsigned = try makeApp(in: folder)
        let runner = FakeRunner()
        runner.when("codesign", result: CommandResult(status: 0))
        let signer = AppSigner(runner: runner, paths: paths, log: SignerLog(file: nil))
        let profile = Fixtures.profile()
        let signed = try signer.sign(unsignedApp: unsigned, bundleID: Fixtures.bundleID, team: Fixtures.team, profile: profile,
                                     identity: Fixtures.certificateSHA1).get()

        // A copy: the kept build is untouched, to be signed again next week.
        XCTAssertNotEqual(signed.path, unsigned.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unsigned.appendingPathComponent("embedded.mobileprovision").path))
        let original = try PropertyListSerialization.propertyList(from: Data(contentsOf: unsigned.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
        XCTAssertEqual(original?["CFBundleIdentifier"] as? String, "io.github.project.default")
        // The copy carries the phone's bundle ID and the profile; the rest of Info.plist is as it was.
        var format = PropertyListSerialization.PropertyListFormat.xml
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: signed.appendingPathComponent("Info.plist")), options: [], format: &format) as? [String: Any]
        XCTAssertEqual(info?["CFBundleIdentifier"] as? String, Fixtures.bundleID)
        XCTAssertEqual(info?["CFBundleShortVersionString"] as? String, "1.0.0")
        XCTAssertEqual(format, .binary)
        XCTAssertEqual(try Data(contentsOf: signed.appendingPathComponent("embedded.mobileprovision")), profile.data)

        let signing = runner.ran("codesign", "--sign")
        XCTAssertEqual(signing.count, 2)
        // The framework first, without entitlements; then the app with them.
        XCTAssertTrue(signing[0].arguments.last!.hasSuffix("Frameworks/Lib.framework"))
        XCTAssertFalse(signing[0].arguments.contains("--entitlements"))
        XCTAssertEqual(signing[1].arguments.last, signed.path)
        XCTAssertTrue(signing[1].arguments.contains("--entitlements"))
        for command in signing {
            XCTAssertTrue(command.arguments.contains(Fixtures.certificateSHA1))
            XCTAssertTrue(command.arguments.contains("--timestamp=none"))
        }
        let entitlementsPath = signing[1].arguments[signing[1].arguments.firstIndex(of: "--entitlements")! + 1]
        let entitlements = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: entitlementsPath)), format: nil) as? [String: Any]
        XCTAssertEqual(entitlements?["application-identifier"] as? String, Fixtures.team + "." + Fixtures.bundleID)
        XCTAssertEqual(runner.ran("codesign", "--verify").count, 1)
    }

    func testASigningErrorStopsThere() throws {
        let folder = Fixtures.temporaryFolder(self)
        let runner = FakeRunner()
        runner.when("codesign", result: CommandResult(status: 1, output: "Demo.app: errSecInternalComponent"))
        let signer = AppSigner(runner: runner, paths: SignerPaths(root: folder.appendingPathComponent("root")), log: SignerLog(file: nil))
        let result = signer.sign(unsignedApp: try makeApp(in: folder), bundleID: Fixtures.bundleID, team: Fixtures.team,
                                 profile: Fixtures.profile(), identity: Fixtures.certificateSHA1)
        guard case .failure(let failure) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.kind, .signing)
        XCTAssertTrue(failure.detail.contains("errSecInternalComponent"))
        XCTAssertEqual(runner.ran("codesign").count, 1)
    }

    func testAnAppWithExtensionsIsRefused() throws {
        let folder = Fixtures.temporaryFolder(self)
        let runner = FakeRunner()
        let signer = AppSigner(runner: runner, paths: SignerPaths(root: folder.appendingPathComponent("root")), log: SignerLog(file: nil))
        let result = signer.sign(unsignedApp: try makeApp(in: folder, plugIn: true), bundleID: Fixtures.bundleID, team: Fixtures.team,
                                 profile: Fixtures.profile(), identity: Fixtures.certificateSHA1)
        guard case .failure(let failure) = result else { return XCTFail("expected a failure") }
        XCTAssertEqual(failure.kind, .unknown, "not a keychain problem: the advice for those would mislead")
        XCTAssertTrue(runner.commands.isEmpty)
    }

    func testRealCodesignAcceptsWhatIsPrepared() throws {
        // The same steps with the real tool and an ad-hoc signature: the bundle must verify.
        let folder = Fixtures.temporaryFolder(self)
        let app = try makeApp(in: folder)
        // codesign wants a real executable for the main binary.
        try FileManager.default.removeItem(at: app.appendingPathComponent("Demo"))
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Demo").path)
        try FileManager.default.removeItem(at: app.appendingPathComponent("Frameworks"))
        let signer = AppSigner(runner: ProcessRunner(), paths: SignerPaths(root: folder.appendingPathComponent("root")), log: SignerLog(file: nil))
        let signed = try signer.sign(unsignedApp: app, bundleID: Fixtures.bundleID, team: Fixtures.team, profile: Fixtures.profile(),
                                     identity: "-").get()
        let shown = ProcessRunner().run(Command("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", signed.path], timeout: 30))
        XCTAssertTrue(shown.output.contains(Fixtures.team + "." + Fixtures.bundleID), shown.output)
        XCTAssertTrue(shown.output.contains("get-task-allow"))
    }

    func testExportsAnIPAWithThePayloadFolder() throws {
        let folder = Fixtures.temporaryFolder(self)
        let app = try makeApp(in: folder)
        let signer = AppSigner(runner: ProcessRunner(), paths: SignerPaths(root: folder.appendingPathComponent("root")), log: SignerLog(file: nil))
        let out = folder.appendingPathComponent("out")
        let ipa = try signer.exportIPA(unsignedApp: app, to: out, name: "Demo-abc1234").get()
        XCTAssertEqual(ipa.lastPathComponent, "Demo-abc1234.ipa")
        let listing = ProcessRunner().run(Command("/usr/bin/unzip", ["-l", ipa.path], timeout: 30))
        XCTAssertTrue(listing.output.contains("Payload/Demo.app/Info.plist"), listing.output)
        XCTAssertTrue(listing.output.contains("Payload/Demo.app/Frameworks/Lib.framework/Lib"))
        // Again over the same name: replaced, not refused.
        XCTAssertNoThrow(try signer.exportIPA(unsignedApp: app, to: out, name: "Demo-abc1234").get())
    }
}
