import XCTest
@testable import BiliSignerCore

final class ShellTests: XCTestCase {
    private let runner = ProcessRunner()

    func testReturnsOutputAndStatus() {
        let result = runner.run(Command("/bin/sh", ["-c", "echo out; echo err 1>&2; exit 3"], timeout: 10))
        XCTAssertEqual(result.status, 3)
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.output.contains("out"))
        XCTAssertTrue(result.output.contains("err"))
        XCTAssertTrue(runner.run(Command("/usr/bin/true", timeout: 10)).succeeded)
    }

    func testAnExecutableThatDoesNotExistIsAFailureNotACrash() {
        let result = runner.run(Command("/nonexistent/tool", timeout: 5))
        XCTAssertEqual(result.status, -1)
        XCTAssertFalse(result.succeeded)
    }

    func testEnvironmentAndWorkingDirectoryReachTheChild() {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let result = runner.run(Command("/bin/sh", ["-c", "pwd; echo $BILI_TEST"], cwd: folder,
                                        environment: ["BILI_TEST": "值 with space"], timeout: 10))
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.output.contains(folder.path))
        XCTAssertTrue(result.output.contains("值 with space"))
    }

    func testATimeoutKillsTheWholeTree() throws {
        // The shell starts a grandchild that would outlive it; both must be gone after the timeout.
        let marker = "bilisigner-test-\(UUID().uuidString)"
        let started = Date()
        let result = runner.run(Command("/bin/sh", ["-c", "sleep 600 & exec -a \(marker) sleep 600"], timeout: 1))
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15)
        Thread.sleep(forTimeInterval: 0.3)
        let left = runner.run(Command("/usr/bin/pgrep", ["-f", marker], timeout: 10))
        XCTAssertNotEqual(left.status, 0, "a process of the timed-out command is still running: \(left.output)")
    }

    func testCancelStopsTheCommandAndSaysSo() {
        let token = CancelToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { token.cancel(reason: "test") }
        let started = Date()
        let result = runner.run(Command("/bin/sleep", ["600"], timeout: 60), cancel: token)
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(token.reason, "test")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        // Already cancelled: nothing is started.
        XCTAssertTrue(runner.run(Command("/usr/bin/true", timeout: 5), cancel: token).cancelled)
    }

    func testOutputGoesToTheLogFileToo() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bilisigner-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: file) }
        _ = runner.run(Command("/bin/echo", ["first"], timeout: 10, logFile: file))
        _ = runner.run(Command("/bin/echo", ["second"], timeout: 10, logFile: file))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\nsecond\n")
    }

    func testALongOutputKeepsItsEnd() {
        let result = runner.run(Command("/bin/sh", ["-c", "yes 0123456789abcdef | head -c 9000000; echo THE-END"], timeout: 60))
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.output.hasSuffix("THE-END\n"))
        XCTAssertLessThan(result.output.utf8.count, 6 * 1024 * 1024)
        XCTAssertTrue(result.output.hasPrefix("[earlier output left out]"))
    }

    func testAChildKeepingThePipeOpenDoesNotHangTheCaller() {
        // The shell exits at once; a child that left the group holds the pipe.
        let started = Date()
        let result = runner.run(Command("/usr/bin/perl", ["-e", "if (fork() == 0) { setpgrp(0, 0); sleep 8; exit 0 } print \"done\\n\";"], timeout: 30))
        XCTAssertTrue(result.succeeded)
        XCTAssertTrue(result.output.contains("done"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 7)
    }

    func testTheLogHidesEmailAddresses() {
        XCTAssertEqual(SignerLog.redact("Apple Development: someone.name+tag@example.co.uk (ABCDE12345)"),
                       "Apple Development: <name> (ABCDE12345)")
        XCTAssertEqual(SignerLog.redact("no address here"), "no address here")
    }
}

/// What keeps a command from outliving the tool or its welcome.
final class ShellGuardTests: XCTestCase {
    func testACommandTiedToAProcessEndsWhenThatProcessIsGone() {
        // A process ID that cannot be running stands in for the tool having died.
        let started = Date()
        let result = ProcessRunner().run(Command("/bin/sleep", ["30"], timeout: 20).endingWithThisProcess(999_999))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertFalse(result.succeeded)
        XCTAssertFalse(result.timedOut, "killed by its watcher, not by the clock")
    }

    func testACommandTiedToThisProcessRunsAsUsualAndLeavesNoWatcherBehind() {
        let started = Date()
        let result = ProcessRunner().run(Command("/bin/echo", ["hello"], timeout: 20).endingWithThisProcess())
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "hello\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        // A name looked up on PATH, and a failing status, pass through too.
        XCTAssertEqual(ProcessRunner().run(Command("false", timeout: 20).endingWithThisProcess()).status, 1)
    }

    func testAHardStopDoesNotWaitForTheCommandToTidyUp() {
        // The shell and its sleep both ignore the polite signal.
        var command = Command("/bin/sh", ["-c", "trap '' TERM; sleep 30"], timeout: 0.3)
        command.hardStop = true
        let started = Date()
        let result = ProcessRunner().run(command)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "killed at the timeout, not five seconds later")
    }

    func testChildrenDoNotInheritIgnoredSignals() {
        // An app that ignores SIGTERM itself (to handle it another way) must still be able to stop its commands.
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        let started = Date()
        let result = ProcessRunner().run(Command("/bin/sleep", ["30"], timeout: 0.3))
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testTheLogFileGetsNoAddressesOrCertificateNames() throws {
        let log = Fixtures.temporaryFolder(self).appendingPathComponent("out.log")
        let line = #"Signing Identity:     "Apple Development: someone@example.com (ABCDE12345)""#
        let result = ProcessRunner().run(Command("/bin/echo", [line], timeout: 20, logFile: log))
        XCTAssertTrue(result.output.contains("someone@example.com"), "the caller still gets what was printed")
        let written = try String(contentsOf: log, encoding: .utf8)
        XCTAssertFalse(written.contains("someone"))
        XCTAssertTrue(written.contains("Apple Development: <name> (ABCDE12345)"), written)
        XCTAssertEqual(SignerLog.redact("Apple Development: Zhang San (ABCDE12345)"), "Apple Development: <name> (ABCDE12345)")
        XCTAssertEqual(SignerLog.redact("error: No Accounts"), "error: No Accounts")
    }
}
