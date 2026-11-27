import XCTest
@testable import BiliSignerCore

final class DeviceTests: XCTestCase {
    /// `devicectl list devices --json-output`, cut down to what is read, with made-up identifiers.
    private let listJSON = """
    {"info": {"outcome": "success", "jsonVersion": 5}, "result": {"devices": [
      {"identifier": "CB9A776C-0000-0000-0000-000000000000", "visibilityClass": "simulators",
       "hardwareProperties": {"reality": "simulated", "platform": "iOS", "deviceType": "iPad", "marketingName": "iPad Pro 11-inch (M5)", "udid": "CB9A776C-0000-0000-0000-000000000000"},
       "deviceProperties": {"name": "iPad Pro 11-inch (M5)", "osVersionNumber": "27.0"},
       "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected", "transportType": "sameMachine"}},
      {"identifier": "237EFA70-0000-0000-0000-000000000000", "visibilityClass": "default",
       "hardwareProperties": {"reality": "physical", "platform": "iOS", "deviceType": "iPhone", "marketingName": "iPhone 16 Pro Max", "udid": "00008140-000A1B2C3D4E001C"},
       "deviceProperties": {"name": "某人的 iPhone", "osVersionNumber": "27.2", "developerModeStatus": "enabled"},
       "connectionProperties": {"pairingState": "paired", "tunnelState": "disconnected", "transportType": "localNetwork"}},
      {"identifier": "99999999-0000-0000-0000-000000000000",
       "hardwareProperties": {"reality": "physical", "platform": "iOS", "deviceType": "iPhone", "marketingName": "iPhone 15", "udid": "00008120-000000000000002E"},
       "deviceProperties": {"name": "朋友的 iPhone", "osVersionNumber": "26.1"},
       "connectionProperties": {"pairingState": "unpaired", "tunnelState": "unavailable"}},
      {"identifier": "88888888-0000-0000-0000-000000000000",
       "hardwareProperties": {"reality": "physical", "platform": "watchOS", "deviceType": "appleWatch", "marketingName": "Apple Watch", "udid": "00008310-000000000000003E"},
       "deviceProperties": {"name": "Watch"}, "connectionProperties": {"pairingState": "paired", "tunnelState": "unavailable"}}
    ]}}
    """

    private func object(_ json: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    }

    func testListsPairedPhonesOnly() {
        let devices = DeviceControl.parseDevices(object(listJSON)["result"] as! [String: Any])
        XCTAssertEqual(devices, [Device(udid: "00008140-000A1B2C3D4E001C", name: "某人的 iPhone", model: "iPhone 16 Pro Max",
                                        osVersion: "27.2", tunnelState: "disconnected", transport: "localNetwork",
                                        developerMode: "enabled")])
    }

    func testReadsAppsAndWhetherOneIsRunning() {
        let apps = DeviceControl.parseApps(object("""
        {"apps": [
          {"bundleIdentifier": "com.TEAM000001.com.rileytestut.AltStore", "name": "AltStore", "version": "2.3.3", "bundleVersion": "75",
           "url": "file:///private/var/containers/Bundle/Application/AAAAAAAA-0000-0000-0000-000000000001/AltStore.app/"},
          {"bundleIdentifier": "io.github.example.app", "name": "Bilioverseas", "version": "1.0.0", "bundleVersion": "1",
           "url": "file:///private/var/containers/Bundle/Application/BBBBBBBB-0000-0000-0000-000000000002/BiliOverseas.app/"}
        ]}
        """))
        XCTAssertEqual(apps.map(\.bundleID), ["com.TEAM000001.com.rileytestut.AltStore", "io.github.example.app"])
        let mine = apps[1]
        let executables = DeviceControl.parseProcesses(object("""
        {"runningProcesses": [
          {"executable": "file:///sbin/launchd", "processIdentifier": 1},
          {"executable": "file:///private/var/containers/Bundle/Application/CCCCCCCC-0000-0000-0000-000000000003/App.app/BiliOverseas", "processIdentifier": 400}
        ]}
        """))
        // Another copy of the app (same executable name, another folder) is running: not ours.
        XCTAssertFalse(DeviceControl.isRunning(appAt: mine.url, executables: executables))
        XCTAssertTrue(DeviceControl.isRunning(appAt: mine.url, executables: executables + [
            "file:///private/var/containers/Bundle/Application/BBBBBBBB-0000-0000-0000-000000000002/BiliOverseas.app/BiliOverseas"]))
        // The two spellings of the same folder.
        XCTAssertTrue(DeviceControl.isRunning(appAt: "/var/containers/Bundle/Application/X/BiliOverseas.app",
                                             executables: ["file:///private/var/containers/Bundle/Application/X/BiliOverseas.app/BiliOverseas"]))
        XCTAssertFalse(DeviceControl.isRunning(appAt: "", executables: executables))
    }

    func testAQueryThatFailsCarriesDevicectlsReason() {
        let folder = Fixtures.temporaryFolder(self)
        let runner = FakeRunner()
        runner.when(["devicectl", "info", "apps"]) { command in
            // devicectl writes the JSON file even when it fails.
            let file = command.arguments[command.arguments.firstIndex(of: "--json-output")! + 1]
            try! Data("""
            {"info": {"outcome": "failed"}, "error": {"code": 4016, "domain": "com.apple.dt.CoreDeviceError",
              "userInfo": {"NSLocalizedDescription": {"string": "The device is not able to fulfill the requested usage assertion requirements."}}}}
            """.utf8).write(to: URL(fileURLWithPath: file))
            return CommandResult(status: 1, output: "ERROR: …")
        }
        let control = DeviceControl(runner: runner, scratch: folder)
        guard case .failure(let failure) = control.apps(on: Fixtures.udid) else { return XCTFail("expected a failure") }
        XCTAssertTrue(failure.message.contains("usage assertion"))
        XCTAssertFalse(failure.timedOut)
        // The scratch file does not stay.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testAQueryThatSucceedsReturnsTheResult() {
        let folder = Fixtures.temporaryFolder(self)
        let runner = FakeRunner()
        runner.when(["devicectl", "list", "devices"]) { command in
            let file = command.arguments[command.arguments.firstIndex(of: "--json-output")! + 1]
            try! Data(self.listJSON.utf8).write(to: URL(fileURLWithPath: file))
            return CommandResult(status: 0)
        }
        let control = DeviceControl(runner: runner, scratch: folder)
        XCTAssertEqual(try control.devices().get().map(\.udid), ["00008140-000A1B2C3D4E001C"])
        // No JSON at all (devicectl missing, killed): a failure with whatever was printed.
        runner.when("devicectl", "list", "devices", result: CommandResult(status: 72, output: "xcrun: error: unable to find utility"))
        guard case .failure(let failure) = control.devices() else { return XCTFail("expected a failure") }
        XCTAssertTrue(failure.message.contains("unable to find utility"))
    }
}
