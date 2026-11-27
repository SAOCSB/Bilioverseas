import Foundation

/// Words, dates and durations as the user reads them (Chinese).
public enum Texts {
    public static func short(_ commit: String) -> String { String(commit.prefix(7)) }

    /// 「5 天 3 小时」, 「7 小时」, 「不到 1 小时」.
    public static func duration(hours: Double) -> String {
        if hours < 1 { return "不到 1 小时" }
        let whole = Int(hours.rounded(.down))
        if whole < 24 { return "\(whole) 小时" }
        let days = whole / 24
        let rest = whole % 24
        return rest == 0 ? "\(days) 天" : "\(days) 天 \(rest) 小时"
    }

    private static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }

    /// 「12月1日 18:00」.
    public static func dateTime(_ date: Date, timeZone: TimeZone = .current) -> String {
        formatter("M月d日 HH:mm", timeZone).string(from: date)
    }

    /// 「18:00」.
    public static func time(_ date: Date, timeZone: TimeZone = .current) -> String {
        formatter("HH:mm", timeZone).string(from: date)
    }

    /// 「今天 14:20」, 「昨天 09:05」, else the date and time.
    public static func recent(_ date: Date, now: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 99
        switch days {
        case 0: return "今天 " + time(date, timeZone: timeZone)
        case 1: return "昨天 " + time(date, timeZone: timeZone)
        default: return dateTime(date, timeZone: timeZone)
        }
    }

    public static func stage(_ stage: Stage) -> String {
        switch stage {
        case .checking: return "正在检查…"
        case .fetching: return "正在检查更新…"
        case .askingPhone: return "正在连接 iPhone…"
        case .restoringAccount: return "正在恢复 Xcode 账号…"
        case .gettingProfile: return "正在向 Apple 申请签名…"
        case .building: return "正在编译（要几分钟）…"
        case .signing: return "正在签名…"
        case .installing: return "正在安装到 iPhone…"
        case .exporting: return "正在导出安装包…"
        }
    }

    /// What went wrong, and what to do about it when there is something to do.
    public static func failure(_ failure: StepFailure) -> String {
        if let advice = failure.kind.advice { return advice }
        switch failure.kind {
        case .timeout: return "这一步超时了，稍后会自动再试。"
        case .network: return "网络不通（连不上 Apple 或 GitHub），稍后会自动再试。"
        case .provisioning: return "Apple 没有给出可用的签名文件，稍后会自动再试。详情见日志：" + failure.detail
        case .cancelled: return "已取消"
        default: return "没有成功，详情见日志：" + failure.detail
        }
    }
}

public extension Wait {
    /// One short line for the menu and for notifications.
    func text(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        switch self {
        case .macLocked:
            return "等你解锁并使用 Mac 时自动申请新签名"
        case .accountMissing(restorable: true):
            return "Xcode 的账号列表被清空了：退出 Xcode 后可自动恢复，不用重新登录"
        case .accountMissing(restorable: false):
            return "需要在 Xcode 里登录 Apple ID（Xcode → Settings → Accounts）"
        case .accountTrouble:
            return "需要在 Xcode 里重新登录 Apple ID，登录后点「立即续签」"
        case .phoneUnreachable:
            return "等 iPhone 连上（和 Mac 同一个 Wi-Fi，或插数据线）"
        case .appInUse:
            return "App 正在手机上使用，关掉后自动安装"
        case .held(let step, let until):
            let name: String
            switch step {
            case "profile": name = "申请签名"
            case "install": name = "安装"
            case "build": name = "编译"
            default: name = "这一步"
            }
            return "\(name)刚试过，\(Texts.recent(until, now: now, timeZone: timeZone)) 后自动再试"
        case .noTeam:
            return "找不到要用的开发团队：先在 Xcode 里登录 Apple ID（有多个团队时在 config.json 里写 teamID）"
        case .noPhone:
            return "没有选定设备：在「选择设备」里选一台"
        case .noBuild(let commit):
            return commit.isEmpty ? "还没拿到代码（检查网络）" : "\(Texts.short(commit)) 还没编译出来"
        case .badCommit(let commit):
            return "新版本 \(Texts.short(commit)) 编译不过，手机上保留旧版本"
        }
    }

    /// What the user can do about it from a notification.
    var action: Notice.Action {
        switch self {
        case .accountMissing(restorable: true): return .quitXcode
        case .accountMissing(restorable: false), .accountTrouble, .noTeam: return .openXcode
        default: return .none
        }
    }
}

/// What the menu and `status` show: read without touching the phone, the network or Xcode's account.
public struct StatusReport: Equatable {
    public var snapshot: Snapshot
    /// What a pass would do or wait for now: an unattended one once the app is kept on the phone, else the first
    /// 「安装到 iPhone」.
    public var decision: Decision
    /// The team's name as Xcode shows it (「… (Personal Team)」).
    public var teamName: String?

    /// The paired devices have been listed in this process. Until then, nobody can say that no phone is chosen:
    /// with exactly one paired, that one is used.
    public var devicesListed = true

    public init(snapshot: Snapshot, decision: Decision, teamName: String? = nil) {
        self.snapshot = snapshot
        self.decision = decision
        self.teamName = teamName
    }

    public var installed: SignerState.Phone? { snapshot.installed }
    public var hoursLeft: Double? { snapshot.hoursLeft }

    /// What is in the way of what is due, if anything.
    public var waits: [Wait] {
        guard case .done(let need, let waits) = decision, need != .nothing || waits.contains(where: { if case .badCommit = $0 { return true } else { return false } }) else { return [] }
        // Before anything was ever fetched there is no code to complain about; nor a missing choice of phone
        // before the paired ones were counted.
        return waits.filter { $0 != .noBuild("") && !($0 == .noPhone && !devicesListed) }
    }

    /// Xcode's list is empty and the tool can put the account back once Xcode is quit.
    public var accountRestorable: Bool {
        snapshot.accounts.isEmpty && snapshot.state.account.remembered != nil && !snapshot.state.account.restoreFailed
    }
}
