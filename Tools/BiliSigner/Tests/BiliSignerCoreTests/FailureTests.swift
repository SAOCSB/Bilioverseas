import XCTest
@testable import BiliSignerCore

final class FailureTests: XCTestCase {
    private func failed(_ output: String, timedOut: Bool = false, cancelled: Bool = false) -> CommandResult {
        CommandResult(status: timedOut || cancelled ? 143 : 65, output: output, timedOut: timedOut, cancelled: cancelled)
    }

    func testAccountProblemsAreSeenWhateverElseIsPrinted() {
        // What xcodebuild printed on this Mac when the account had gone.
        let noAccounts = """
        note: Building targets in dependency order
        /Users/x/repo/App.xcodeproj: error: No Accounts: Add a new account in Accounts settings. (in target 'App' from project 'App')
        /Users/x/repo/App.xcodeproj: error: No profiles for 'io.github.example.app' were found: Xcode couldn't find any iOS App Development provisioning profiles matching 'io.github.example.app'. (in target 'App' from project 'App')
        ** BUILD FAILED **
        """
        XCTAssertEqual(FailureReader.provisioning(failed(noAccounts)).kind, .accountMissing)
        XCTAssertEqual(FailureReader.provisioning(failed("DVTDeveloperAccountManager: Failed to load credentials for 1234: Invalid credentials in keychain")).kind, .accountMissing)
        XCTAssertEqual(FailureReader.provisioning(failed("error: Your session has expired. Please log in.")).kind, .accountSession)
        XCTAssertEqual(FailureReader.provisioning(failed("error: Unable to log in with account 'someone@example.com'.")).kind, .accountSession)
        // Even when the build says it succeeded.
        XCTAssertEqual(FailureReader.accountProblem(in: "warning: No Accounts\n** BUILD SUCCEEDED **"), .accountMissing)
        XCTAssertNil(FailureReader.accountProblem(in: "** BUILD SUCCEEDED **"))
        // The address in the line never reaches the log.
        XCTAssertFalse(FailureReader.provisioning(failed("error: Unable to log in with account 'someone@example.com'.")).detail.contains("@"))
    }

    func testOtherProvisioningFailures() {
        XCTAssertEqual(FailureReader.provisioning(failed("error: Communication with Apple failed: Your team has reached the maximum number of registered iPhone devices.")).kind, .limit)
        XCTAssertEqual(FailureReader.provisioning(failed("error: Personal development teams, including \"X\", do not support the App ID limit ... You may create up to 10 App IDs every 7 days")).kind, .limit)
        XCTAssertEqual(FailureReader.provisioning(failed("xcodebuild: error: You have not agreed to the Xcode license agreements.")).kind, .xcodeSetup)
        XCTAssertEqual(FailureReader.provisioning(failed("error: iOS 27.2 is not installed. To download and install the platform, open Xcode")).kind, .xcodeSetup)
        XCTAssertEqual(FailureReader.provisioning(failed("xcodebuild: error: Unable to find a destination matching the provided destination specifier")).kind, .phoneUnreachable)
        XCTAssertEqual(FailureReader.provisioning(failed("error: The Internet connection appears to be offline. (NSURLErrorDomain -1009)")).kind, .network)
        // Apple's side of signing (the profile, the certificate) is not the keychain's …
        XCTAssertEqual(FailureReader.provisioning(failed("error: No signing certificate \"iOS Development\" found")).kind, .provisioning)
        XCTAssertEqual(FailureReader.provisioning(failed("error: No profiles for 'io.github.example.app' were found")).kind, .provisioning)
        XCTAssertNil(FailureKind.provisioning.advice, "nothing the user can do: it is tried again")
        // … which is where a key that cannot be used shows.
        XCTAssertEqual(FailureReader.provisioning(failed("error: Command CodeSign failed with a nonzero exit code\nerrSecInternalComponent")).kind, .signing)
        XCTAssertEqual(FailureReader.provisioning(failed("something odd")).kind, .unknown)
        XCTAssertEqual(FailureReader.provisioning(failed("", timedOut: true)).kind, .timeout)
        XCTAssertEqual(FailureReader.provisioning(failed("", cancelled: true)).kind, .cancelled)
    }

    func testBuildFailures() {
        let swiftError = """
        CompileSwift normal arm64 (in target 'App' from project 'App')
        /Users/x/repo/App/Thing.swift:12:9: error: cannot find 'foo' in scope
        ** BUILD FAILED **
        """
        let failure = FailureReader.build(failed(swiftError))
        XCTAssertEqual(failure.kind, .compile)
        XCTAssertTrue(failure.detail.contains("cannot find 'foo'"))
        XCTAssertEqual(FailureReader.build(failed("xcodebuild: error: You have not agreed to the Xcode license agreements.")).kind, .xcodeSetup)
        XCTAssertEqual(FailureReader.build(failed("ld: symbol(s) not found")).kind, .compile)
        XCTAssertEqual(FailureReader.build(failed("", timedOut: true)).kind, .timeout)
    }

    func testPhoneFailures() {
        // devicectl on this Mac, the phone asleep and out of reach.
        let unreachable = """
        ERROR: The device is not able to fulfill the requested usage assertion requirements. (com.apple.dt.CoreDeviceError error 4016 (0xFB0))
               CurrentlyAssertableStates = (
               )
        """
        XCTAssertEqual(FailureReader.device(unreachable).kind, .phoneUnreachable)
        XCTAssertEqual(FailureReader.device("ERROR: The operation couldn’t be completed. Unable to launch because the device was not, or could not be, unlocked.").kind, .phoneLocked)
        XCTAssertEqual(FailureReader.device("ERROR: Developer Mode is disabled on this device").kind, .developerMode)
        XCTAssertEqual(FailureReader.device("ERROR: Failed to install the app on the device. A valid provisioning profile for this executable was not found. (0xe8008015)").kind, .rejected)
        XCTAssertEqual(FailureReader.device("ERROR: The maximum number of installed apps using a free developer profile has been reached.").kind, .limit)
        XCTAssertEqual(FailureReader.device("", timedOut: true).kind, .phoneUnreachable)
        XCTAssertEqual(FailureReader.device("ERROR: something new").kind, .unknown)
    }

    func testEveryKindTheUserMustActOnHasAdvice() {
        for kind in [FailureKind.accountMissing, .accountSession, .macLocked, .limit, .xcodeSetup, .phoneUnreachable,
                     .phoneLocked, .developerMode, .signing, .compile] {
            XCTAssertNotNil(kind.advice, "\(kind)")
        }
        XCTAssertNil(FailureKind.network.advice)
    }
}
