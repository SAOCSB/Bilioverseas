import Foundation

/// What a click in the menu asks for.
public enum MenuAction: Equatable {
    case run(Intent)
    /// Pack the unsigned build as an IPA and show it in Finder.
    case export
    /// Stop the pass that is running.
    case cancel
    case toggleAutoRenew
    case toggleAutoUpdate
    case toggleLogin
    /// nil: whichever single device is paired.
    case chooseDevice(String?)
    case openXcode
    case quitXcode
    case showLog
    case openFolder
    case quit
}

/// One line of the menu, as data: the app draws it, the tests read it.
public struct MenuEntry: Equatable {
    public enum Kind: Equatable {
        /// A line to read.
        case info
        /// A line saying that something needs the user.
        case warning
        case action(MenuAction)
        case toggle(MenuAction, on: Bool)
        case submenu([MenuEntry])
        case separator
    }

    public var title: String
    public var kind: Kind
    public var enabled: Bool

    public init(_ title: String, _ kind: Kind, enabled: Bool = true) {
        self.title = title
        self.kind = kind
        self.enabled = enabled
    }

    static let separator = MenuEntry("", .separator)
}

public enum StatusIcon: Equatable {
    case normal
    case working
    /// Something needs the user.
    case attention
}

public enum MenuModel {
    /// Longer lines make the menu as wide as the screen.
    static let lineLimit = 46

    public static func icon(_ report: StatusReport, working: Stage?) -> StatusIcon {
        if working != nil { return .working }
        let waits = report.waits
        let needsUser = waits.contains { wait in
            switch wait {
            case .accountMissing, .accountTrouble, .noTeam, .noPhone: return true
            default: return false
            }
        }
        guard report.installed != nil else { return .normal }
        if needsUser { return .attention }
        if let hours = report.hoursLeft, hours < report.snapshot.config.urgentHoursLeft { return .attention }
        return .normal
    }

    /// `working`: the stage of the pass that is running, if one is. `loginItem`: the app starts at login.
    /// `devices`: the paired devices as last listed.
    public static func entries(_ report: StatusReport, working: Stage?, loginItem: Bool, devices: [Device],
                               timeZone: TimeZone = .current) -> [MenuEntry] {
        let snapshot = report.snapshot
        let state = snapshot.state
        let config = snapshot.config
        let installed = report.installed
        var out: [MenuEntry] = []
        func info(_ text: String) { out.append(MenuEntry(text, .info, enabled: false)) }

        if let working { info(Texts.stage(working)) }

        // The signature.
        if let installed, let expiry = installed.expiry, let hours = report.hoursLeft {
            if hours > 0 {
                info("签名还剩 \(Texts.duration(hours: hours))（\(Texts.dateTime(expiry, timeZone: timeZone)) 到期）")
            } else {
                info("签名已过期（\(Texts.dateTime(expiry, timeZone: timeZone))），App 打不开了")
            }
        } else {
            info("还没有安装到 iPhone")
        }

        // The version.
        if let commit = installed?.commit {
            var line = "手机上的版本：\(Texts.short(commit))"
            if let head = snapshot.head {
                if head == commit {
                    line += " · 已是最新"
                } else if head == state.badCommit {
                    line += " · 新版本 \(Texts.short(head)) 编译不过"
                } else {
                    line += " · 有新版本 \(Texts.short(head))"
                }
            }
            info(line)
        } else if let head = snapshot.head {
            info("最新版本：\(Texts.short(head))")
        }

        // Xcode's account.
        if !snapshot.accounts.isEmpty {
            if state.account.trouble != nil {
                info("Xcode 账号：需要重新登录")
            } else {
                info("Xcode 账号：已登录" + (report.teamName.map { "（\($0)）" } ?? ""))
            }
        } else if report.accountRestorable {
            info("Xcode 账号：列表被清空，续签时自动恢复")
        } else {
            info("Xcode 账号：未登录")
        }

        if let last = state.last, !last.text.isEmpty {
            info("上次：\(clipped(last.text))（\(Texts.recent(last.at, now: snapshot.now, timeZone: timeZone))）")
        }

        // What is in the way, with the click that fixes it where there is one.
        for wait in report.waits.prefix(2) {
            out.append(MenuEntry("⚠︎ " + clipped(wait.text(now: snapshot.now, timeZone: timeZone)), .warning, enabled: false))
            switch wait.action {
            // Offered once the app is kept on the phone: before that, 「安装到 iPhone」 asks about Xcode itself.
            case .quitXcode where snapshot.xcodeRunning && state.phone.wanted:
                out.append(MenuEntry("退出 Xcode 以恢复账号", .action(.quitXcode), enabled: working == nil))
            case .openXcode:
                out.append(MenuEntry("打开 Xcode 去登录", .action(.openXcode)))
            default:
                break
            }
        }

        out.append(.separator)
        if working != nil {
            out.append(MenuEntry("取消", .action(.cancel)))
        } else if installed == nil {
            out.append(MenuEntry("安装到 iPhone", .action(.run(.install))))
        } else {
            out.append(MenuEntry("立即续签", .action(.run(.renew))))
            out.append(MenuEntry("检查并安装更新", .action(.run(.update))))
        }
        out.append(MenuEntry("导出安装包（AltStore 用）", .action(.export), enabled: working == nil))

        out.append(.separator)
        out.append(MenuEntry("自动续签", .toggle(.toggleAutoRenew, on: config.autoRenew)))
        out.append(MenuEntry("自动更新", .toggle(.toggleAutoUpdate, on: config.autoUpdate)))
        out.append(MenuEntry("登录时启动", .toggle(.toggleLogin, on: loginItem)))
        let chosen = config.deviceUDID.flatMap { $0.isEmpty ? nil : $0 }
        var choices = [MenuEntry("自动（只配对了一台时）", .toggle(.chooseDevice(nil), on: chosen == nil))]
        for device in devices {
            let title = device.model.isEmpty || device.model == device.name ? device.name : "\(device.name)（\(device.model)）"
            choices.append(MenuEntry(title, .toggle(.chooseDevice(device.udid), on: chosen?.caseInsensitiveCompare(device.udid) == .orderedSame)))
        }
        if devices.isEmpty { choices.append(MenuEntry("没有发现配对的设备", .info, enabled: false)) }
        out.append(MenuEntry("选择设备", .submenu(choices)))

        out.append(.separator)
        out.append(MenuEntry("查看日志", .action(.showLog)))
        out.append(MenuEntry("打开数据文件夹", .action(.openFolder)))
        out.append(MenuEntry("退出", .action(.quit)))
        return out
    }

    static func clipped(_ text: String) -> String {
        text.count > lineLimit ? String(text.prefix(lineLimit - 1)) + "…" : text
    }
}
