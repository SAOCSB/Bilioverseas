import XCTest
@testable import BiliSignerCore

final class LaunchAgentTests: XCTestCase {
    func testTheJobStartsTheAppAtLoginInTheSessionAtTheScreenAndOnlyRestartsAfterACrash() {
        let plist = LaunchAgent.plist(executable: "/Users/me/Applications/BiliSigner.app/Contents/MacOS/BiliSigner",
                                      log: URL(fileURLWithPath: "/tmp/agent.log"))
        XCTAssertEqual(plist["Label"] as? String, "io.github.bilioverseas.signer")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/Users/me/Applications/BiliSigner.app/Contents/MacOS/BiliSigner", "--agent"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
        XCTAssertEqual(plist["LimitLoadToSessionType"] as? String, "Aqua")
    }

    func testWritingAndRemovingTheFile() throws {
        let folder = Fixtures.temporaryFolder(self).appendingPathComponent("LaunchAgents")
        let agent = LaunchAgent(folder: folder)
        XCTAssertFalse(agent.isInstalled)
        XCTAssertNil(agent.executable)
        try agent.write(executable: "/path with spaces/BiliSigner", log: folder.appendingPathComponent("agent.log"))
        XCTAssertTrue(agent.isInstalled)
        XCTAssertEqual(agent.file.lastPathComponent, "io.github.bilioverseas.signer.plist")
        XCTAssertEqual(agent.executable, "/path with spaces/BiliSigner")
        try agent.remove()
        XCTAssertFalse(agent.isInstalled)
        try agent.remove()      // removing what is not there is not an error
    }

    func testLoadingAndUnloadingAskLaunchdForThisUsersSession() {
        let runner = FakeRunner()
        runner.fallback = CommandResult(status: 0)
        let agent = LaunchAgent(folder: URL(fileURLWithPath: "/tmp/agents"))
        _ = agent.load(runner: runner)
        _ = agent.unload(runner: runner, label: LaunchAgent.retiredLabels[0])
        XCTAssertEqual(runner.commands.map(\.arguments), [
            ["bootstrap", "gui/\(getuid())", "/tmp/agents/io.github.bilioverseas.signer.plist"],
            ["bootout", "gui/\(getuid())/io.github.saocsb.bilioverseas-autosign"],
        ])
    }
}
