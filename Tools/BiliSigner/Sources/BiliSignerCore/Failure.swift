import Foundation

/// Why a step did not work, as far as the tool can tell from what the command printed. The kind decides what the
/// tool does next (wait, retry later, ask the user) and what it tells the user.
public enum FailureKind: String, Codable, Equatable {
    /// Xcode has no account for the team: "No Accounts", or the account's credentials could not be loaded.
    case accountMissing
    /// The account is there but Apple wants the password again.
    case accountSession
    /// Not done, or stopped half-way, because the Mac's screen was locked.
    case macLocked
    case timeout
    /// The app's own source does not compile.
    case compile
    /// The free account's limits: App IDs in 7 days, apps per device.
    case limit
    /// Xcode itself needs attention: licence, first launch, a missing platform.
    case xcodeSetup
    /// The phone does not answer.
    case phoneUnreachable
    /// The phone answers but must be unlocked first.
    case phoneLocked
    case developerMode
    /// The phone refused the app: the profile does not cover it, or the signature is not accepted.
    case rejected
    /// The phone is not registered with the team yet; Xcode does that when asked with the phone connected.
    case unregistered
    /// The signing certificate's key could not be used (missing, or the keychain is locked).
    case signing
    /// Apple, through Xcode, gave no profile that can be used (no profile at all, one for another app …).
    case provisioning
    /// Apple's servers, GitHub or the network.
    case network
    /// Something the tool needs is not installed (XcodeGen, Xcode).
    case tooling
    case cancelled
    /// Another pass (the menu-bar app's or the command line's) is at work.
    case busy
    case unknown
}

public struct StepFailure: Error, Equatable, Codable {
    public var kind: FailureKind
    /// For the log: the tool's line or the decisive line of the command's output. English, no addresses.
    public var detail: String

    public init(_ kind: FailureKind, _ detail: String) {
        self.kind = kind
        self.detail = SignerLog.redact(String(detail.prefix(400)))
    }
}

public enum FailureReader {
    /// The line of a command's output that says what went wrong.
    public static func firstError(in output: String) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let marked = lines.first { line in
            let lower = line.lowercased()
            return lower.contains("error:") || lower.contains("errsec") || lower.hasPrefix("error ")
        }
        return (marked ?? lines.last ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// Only lines that report a problem count: a successful build also prints "Provisioning Profile:".
    private static func complaints(in output: String) -> String {
        output.split(separator: "\n").map { $0.lowercased() }.filter { line in
            line.contains("error") || line.contains("errsec") || line.contains("xcode license") || line.contains("is not installed")
                || line.contains("failed") || line.contains("unable to") || line.contains("could not") || line.contains("denied")
        }.joined(separator: "\n")
    }

    private static func has(_ text: String, _ needles: String...) -> Bool {
        needles.contains { text.contains($0) }
    }

    /// The account problems come first: whatever else the output says, these mean Xcode's account needs looking at.
    public static func accountProblem(in output: String) -> FailureKind? {
        let lower = output.lowercased()
        if has(lower, "no accounts", "failed to load credentials", "no account for team", "invalid credentials in keychain") {
            return .accountMissing
        }
        if has(lower, "session has expired", "please log in", "unable to log in", "your session has expired",
               "authentication failed", "account requires authentication") {
            return .accountSession
        }
        return nil
    }

    /// A build that asked Apple for a profile (`-allowProvisioningUpdates`).
    public static func provisioning(_ result: CommandResult) -> StepFailure {
        let line = firstError(in: result.output)
        if let account = accountProblem(in: result.output) { return StepFailure(account, line) }
        if result.cancelled { return StepFailure(.cancelled, "stopped") }
        if result.timedOut { return StepFailure(.timeout, "the profile step timed out") }
        let errors = complaints(in: result.output)
        if has(errors, "app id limit", "you may create up to", "maximum number of app ids", "maximum number of apps",
               "reached the maximum number of registered") {
            return StepFailure(.limit, line)
        }
        if let setup = xcodeSetup(errors, line) { return setup }
        if has(errors, "no devices registered", "has no devices from which to generate", "device isn't registered",
               "device is not registered", "doesn't include the currently selected device") {
            return StepFailure(.unregistered, line)
        }
        if has(errors, "unable to find a destination", "unable to find a device", "waiting for all destinations", "developer mode") {
            return StepFailure(.phoneUnreachable, line)
        }
        if has(errors, "could not connect", "network connection", "internet connection", "timed out", "service unavailable",
               "communication with apple failed", "unable to connect", "error 503", "nsurlerrordomain") {
            return StepFailure(.network, line)
        }
        // The key in the keychain (locked, or waiting for a permission nobody gives) …
        if has(errors, "errsec", "codesign", "code sign", "user interaction is not allowed", "unable to build chain") {
            return StepFailure(.signing, line)
        }
        // … or Apple's side of signing: the profile, the certificate, the team.
        if has(errors, "no profiles for", "provisioning profile", "signing certificate", "personal development team", "entitlement") {
            return StepFailure(.provisioning, line)
        }
        return StepFailure(.unknown, line)
    }

    /// The unsigned build of the app itself.
    public static func build(_ result: CommandResult) -> StepFailure {
        if result.cancelled { return StepFailure(.cancelled, "stopped") }
        if result.timedOut { return StepFailure(.timeout, "the build timed out") }
        let line = firstError(in: result.output)
        if result.output.range(of: #"\.swift:\d+:\d+: error:"#, options: .regularExpression) != nil {
            return StepFailure(.compile, line)
        }
        if let setup = xcodeSetup(complaints(in: result.output), line) { return setup }
        return StepFailure(.compile, line)
    }

    private static func xcodeSetup(_ errors: String, _ line: String) -> StepFailure? {
        if has(errors, "is not installed", "download and install the platform", "xcode license", "runfirstlaunch",
               "first launch", "requires xcode", "xcode-select", "no developer directory") {
            return StepFailure(.xcodeSetup, line)
        }
        return nil
    }

    /// `codesign`.
    public static func signing(_ result: CommandResult) -> StepFailure {
        if result.cancelled { return StepFailure(.cancelled, "stopped") }
        if result.timedOut {
            // A key that wants permission shows a dialog nobody answers.
            return StepFailure(.signing, "codesign did not finish: the keychain may be asking for permission to use the key")
        }
        return StepFailure(.signing, firstError(in: result.output))
    }

    /// `devicectl device install app`, and the queries before it.
    public static func device(_ output: String, timedOut: Bool = false, cancelled: Bool = false) -> StepFailure {
        if cancelled { return StepFailure(.cancelled, "stopped") }
        let lower = output.lowercased()
        let line = firstError(in: output)
        if has(lower, "developer mode") { return StepFailure(.developerMode, line) }
        if has(lower, "maximum number of installed apps", "maximum number of apps", "0xe8008021") {
            return StepFailure(.limit, line)
        }
        if has(lower, "valid provisioning profile", "provisioning profile", "0xe8008015", "0xe8008016", "0xe8008017",
               "applicationverificationfailed", "integrity could not be verified", "code signature", "not been explicitly trusted",
               "entitlements that are not supported", "0xe800801c", "mismatchedapplicationidentifierentitlement") {
            return StepFailure(.rejected, line)
        }
        if has(lower, "device is locked", "passcode protected", "unlock the device", "device was not, or could not be, unlocked",
               "locked with a passcode", "devicelocked") {
            return StepFailure(.phoneLocked, line)
        }
        if timedOut { return StepFailure(.phoneUnreachable, "the phone did not answer in time") }
        if has(lower, "usage assertion", "not able to fulfill", "unable to connect", "connection", "tunnel", "not connected",
               "no devices found", "device not found", "unable to locate", "could not be found", "timed out", "not paired",
               "coredeviceerror", "network") {
            return StepFailure(.phoneUnreachable, line)
        }
        return StepFailure(.unknown, line)
    }
}

public extension FailureKind {
    /// What to tell the user to do, in their words. nil: nothing for them to do (it will be tried again).
    var advice: String? {
        switch self {
        case .accountMissing, .accountSession:
            return "需要在 Xcode 里重新登录 Apple ID：打开 Xcode → Settings → Accounts，点左下角 + 登录。"
        case .macLocked:
            return "续签要在 Mac 解锁时进行：解锁一下 Mac，它会自己完成。"
        case .timeout:
            return nil
        case .compile:
            return "新版本编译不过，手机上先保留旧版本。"
        case .limit:
            return "免费账号到上限了（7 天内最多 10 个 App ID，一台设备最多 3 个自签 App）：删掉一个别的自签 App，或过几天再试。"
        case .xcodeSetup:
            return "Xcode 需要先打开一次（同意协议、安装组件）。"
        case .phoneUnreachable:
            return "连不上 iPhone：让它和 Mac 连同一个 Wi-Fi（或插上数据线），并解锁一下。"
        case .phoneLocked:
            return "iPhone 锁着：解锁一下手机。"
        case .developerMode:
            return "iPhone 的开发者模式关了：设置 → 隐私与安全性 → 开发者模式，打开后重启手机。"
        case .rejected:
            return "iPhone 不接受这次签名，稍后会重新申请签名再试。"
        case .unregistered:
            return "这台 iPhone 还没登记到你的开发团队：让手机和 Mac 连上（同一个 Wi-Fi 或数据线）后再试，会自动登记。"
        case .signing:
            return "签名用的证书用不了：解锁 Mac 后再试；如果弹出钥匙串授权框，输入 Mac 登录密码并点「始终允许」。"
        case .network, .provisioning:
            return nil
        case .tooling:
            return "缺少编译工具，详情见日志。"
        case .busy:
            return "另一个续签任务正在进行，等它结束后再试。"
        case .cancelled, .unknown:
            return nil
        }
    }
}
