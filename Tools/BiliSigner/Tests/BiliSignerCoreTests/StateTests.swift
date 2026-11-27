import XCTest
@testable import BiliSignerCore

final class StateTests: XCTestCase {
    private func load(_ json: String, in folder: URL) -> SignerState {
        let url = folder.appendingPathComponent("state.json")
        try! Data(json.utf8).write(to: url)
        return JSONFile<SignerState>(url).load(default: SignerState())
    }

    func testAStateFileWithKeysMissingKeepsWhatItHas() {
        let folder = Fixtures.temporaryFolder(self)
        // Written by a version that knew fewer keys.
        let state = load(#"{"phone": {"commit": "abc", "wanted": true}, "account": {"restoredAt": "2026-11-01T00:00:00Z"}, "head": "def"}"#, in: folder)
        XCTAssertTrue(state.phone.wanted)
        XCTAssertEqual(state.phone.commit, "abc")
        XCTAssertNotNil(state.account.restoredAt)
        XCTAssertTrue(state.account.restoreVerified, "the default, as for a new state")
        XCTAssertFalse(state.account.restoreFailed)
        XCTAssertEqual(state.head, "def")
        XCTAssertEqual(state.rejections, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("state.json.bad").path))
    }

    func testAnUnknownKindOfTroubleIsAsGoodAsNone() {
        let state = load(#"{"account": {"trouble": "somethingNewer"}, "phone": {"wanted": true}}"#, in: Fixtures.temporaryFolder(self))
        XCTAssertNil(state.account.trouble)
        XCTAssertTrue(state.phone.wanted)
    }

    func testAnUnreadableFileIsKeptAsideBeforeItIsWrittenOver() throws {
        let folder = Fixtures.temporaryFolder(self)
        let state = load("not json at all", in: folder)
        XCTAssertEqual(state, SignerState())
        let aside = folder.appendingPathComponent("state.json.bad")
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path), "reading alone writes nothing")
        JSONFile<SignerState>(folder.appendingPathComponent("state.json")).keepUnreadableAside()
        XCTAssertEqual(try String(contentsOf: aside, encoding: .utf8), "not json at all")
    }

    func testTheStateRoundTrips() throws {
        var state = SignerState()
        state.phone.wanted = true
        state.phone.commit = String(repeating: "a", count: 40)
        state.phone.expiry = Fixtures.now
        state.account.trouble = .accountSession
        state.account.listAtTrouble = ["A"]
        state.unregisteredDevice = Fixtures.udid
        state.rejections = 2
        state.holds["profile"] = Fixtures.now
        let url = Fixtures.temporaryFolder(self).appendingPathComponent("state.json")
        try JSONFile<SignerState>(url).save(state)
        XCTAssertEqual(JSONFile<SignerState>(url).load(default: SignerState()), state)
    }
}
