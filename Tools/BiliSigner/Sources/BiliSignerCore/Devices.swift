import Foundation

/// An iPhone or iPad this Mac is paired with, as `devicectl list devices` describes it.
public struct Device: Equatable, Identifiable {
    /// The hardware UDID: what profiles list and what the tool's config stores.
    public var udid: String
    public var name: String
    /// 「iPhone 16 Pro Max」.
    public var model: String
    public var osVersion: String
    /// `connected` once a session is up; `disconnected` for a paired device nothing talks to at the moment (it may
    /// still answer); `unavailable` when it is out of reach.
    public var tunnelState: String
    /// `wired`, `localNetwork`, or empty when it has not been seen.
    public var transport: String
    public var developerMode: String

    public var id: String { udid }

    public init(udid: String, name: String, model: String = "", osVersion: String = "", tunnelState: String = "",
                transport: String = "", developerMode: String = "") {
        self.udid = udid
        self.name = name
        self.model = model
        self.osVersion = osVersion
        self.tunnelState = tunnelState
        self.transport = transport
        self.developerMode = developerMode
    }
}

/// An app on the phone, from `devicectl device info apps`.
public struct DeviceApp: Equatable {
    public var bundleID: String
    public var name: String
    public var version: String
    /// Where it is installed (`file:///private/var/containers/Bundle/Application/<id>/<Name>.app/`).
    public var url: String

    public init(bundleID: String, name: String = "", version: String = "", url: String = "") {
        self.bundleID = bundleID
        self.name = name
        self.version = version
        self.url = url
    }
}

public struct DeviceFailure: Error, Equatable {
    /// The tool's own words for what went wrong (English, for the log and for `Failure.classify`).
    public var message: String
    public var timedOut: Bool

    public init(_ message: String, timedOut: Bool = false) {
        self.message = message
        self.timedOut = timedOut
    }
}

public protocol DeviceControlling: AnyObject {
    /// Paired physical iPhones and iPads (no simulators).
    func devices() -> Result<[Device], DeviceFailure>
    /// The apps installed by the user on the device; succeeding means the device can be reached.
    func apps(on udid: String) -> Result<[DeviceApp], DeviceFailure>
    /// The executables running on the device, as file URLs.
    func runningExecutables(on udid: String) -> Result<[String], DeviceFailure>
    func install(app: URL, on udid: String, cancel: CancelToken?) -> CommandResult
}

/// `xcrun devicectl`, read through its JSON output.
public final class DeviceControl: DeviceControlling {
    private let runner: CommandRunning
    private let scratch: URL

    /// `scratch`: where the JSON files go for a moment.
    public init(runner: CommandRunning, scratch: URL) {
        self.runner = runner
        self.scratch = scratch
    }

    public func devices() -> Result<[Device], DeviceFailure> {
        json(["list", "devices"], timeout: 30).map(Self.parseDevices)
    }

    public func apps(on udid: String) -> Result<[DeviceApp], DeviceFailure> {
        json(["device", "info", "apps", "--device", udid], timeout: 60).map(Self.parseApps)
    }

    public func runningExecutables(on udid: String) -> Result<[String], DeviceFailure> {
        json(["device", "info", "processes", "--device", udid], timeout: 60).map(Self.parseProcesses)
    }

    public func install(app: URL, on udid: String, cancel: CancelToken?) -> CommandResult {
        runner.run(Command("/usr/bin/xcrun", ["devicectl", "device", "install", "app", "--device", udid,
                                              "--timeout", "300", app.path], timeout: 400).endingWithThisProcess(), cancel: cancel)
    }

    /// Runs a devicectl query and returns its JSON `result`. A device that cannot be reached, a refused command or a
    /// timeout all come back as a failure carrying devicectl's own text.
    private func json(_ arguments: [String], timeout: TimeInterval) -> Result<[String: Any], DeviceFailure> {
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appendingPathComponent("devicectl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let seconds = String(Int(timeout))
        let result = runner.run(Command("/usr/bin/xcrun", ["devicectl"] + arguments + ["--json-output", file.path, "--timeout", seconds],
                                        timeout: timeout + 30).endingWithThisProcess())
        let parsed = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if result.succeeded, let parsed, let payload = parsed["result"] as? [String: Any] { return .success(payload) }
        let text = Self.errorText(parsed) ?? result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(DeviceFailure(text.isEmpty ? "devicectl failed (status \(result.status))" : text, timedOut: result.timedOut))
    }

    // MARK: Parsing (pure, tested against captured output)

    static func errorText(_ json: [String: Any]?) -> String? {
        guard let error = json?["error"] as? [String: Any] else { return nil }
        var parts: [String] = []
        var seen: [String: Any]? = error
        // The useful sentence is often in an underlying error.
        while let current = seen, parts.count < 4 {
            let info = current["userInfo"] as? [String: Any]
            for key in ["NSLocalizedDescription", "NSLocalizedFailureReason", "NSLocalizedRecoverySuggestion"] {
                if let text = (info?[key] as? [String: Any])?["string"] as? String ?? info?[key] as? String,
                   !parts.contains(text) {
                    parts.append(text)
                }
            }
            let underlying = info?["NSUnderlyingError"] as? [String: Any]
            seen = underlying?["error"] as? [String: Any] ?? underlying
        }
        if parts.isEmpty, let domain = error["domain"] as? String, let code = error["code"] {
            parts.append("\(domain) error \(code)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func parseDevices(_ result: [String: Any]) -> [Device] {
        (result["devices"] as? [[String: Any]] ?? []).compactMap { entry in
            let hardware = entry["hardwareProperties"] as? [String: Any] ?? [:]
            let properties = entry["deviceProperties"] as? [String: Any] ?? [:]
            let connection = entry["connectionProperties"] as? [String: Any] ?? [:]
            guard (hardware["reality"] as? String ?? "physical") == "physical",
                  ["iOS", "iPadOS"].contains(hardware["platform"] as? String ?? "iOS"),
                  let udid = hardware["udid"] as? String, !udid.isEmpty,
                  (connection["pairingState"] as? String ?? "paired") == "paired" else { return nil }
            return Device(udid: udid,
                          name: properties["name"] as? String ?? (hardware["marketingName"] as? String ?? "iPhone"),
                          model: hardware["marketingName"] as? String ?? (hardware["deviceType"] as? String ?? ""),
                          osVersion: properties["osVersionNumber"] as? String ?? "",
                          tunnelState: connection["tunnelState"] as? String ?? "",
                          transport: connection["transportType"] as? String ?? "",
                          developerMode: properties["developerModeStatus"] as? String ?? "")
        }
    }

    static func parseApps(_ result: [String: Any]) -> [DeviceApp] {
        (result["apps"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let bundleID = entry["bundleIdentifier"] as? String else { return nil }
            return DeviceApp(bundleID: bundleID, name: entry["name"] as? String ?? "",
                             version: entry["version"] as? String ?? "", url: entry["url"] as? String ?? "")
        }
    }

    static func parseProcesses(_ result: [String: Any]) -> [String] {
        (result["runningProcesses"] as? [[String: Any]] ?? []).compactMap { $0["executable"] as? String }
    }

    /// The app at `installURL` has a process: its executable lies inside the app's folder. (Another copy of the app,
    /// installed by another tool, has the same executable name in another folder.)
    public static func isRunning(appAt installURL: String, executables: [String]) -> Bool {
        let folder = normalized(installURL)
        guard folder.count > 1 else { return false }
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return executables.contains { normalized($0).hasPrefix(prefix) }
    }

    /// `/private/var/…` and `/var/…` name the same folder; file URLs come with and without the scheme.
    private static func normalized(_ url: String) -> String {
        var path = URL(string: url)?.path ?? url
        if url.hasPrefix("/") { path = url }
        if path.hasPrefix("/private/var/") { path = String(path.dropFirst("/private".count)) }
        return path
    }
}
