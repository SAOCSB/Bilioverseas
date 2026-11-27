import Foundation
import BiliSignerCore

/// The commands that only look: `status`, `doctor`, `account`. None of them writes anything, starts a pass, or
/// touches Xcode's account; team IDs and device UDIDs are shown by their first characters, names not at all.
extension CLI {
    /// The lines the menu shows, without the phone and without the network.
    func status() -> Int32 {
        let agent = LaunchAgent()
        var report = engine.status()
        // Without the team's name: for a free account that is the owner's own name, and this gets pasted into chats.
        report.teamName = nil
        let entries = MenuModel.entries(report, working: nil, loginItem: agent.isInstalled, devices: [])
        for entry in entries {
            switch entry.kind {
            case .info, .warning:
                print(entry.title)
            default:
                break
            }
        }
        print("登录时启动：" + (agent.isInstalled ? "已设置" : "没有设置"))
        print("数据文件夹：" + paths.root.path)
        return Status.done
    }

    /// One line for each thing the tool needs: ✓, or ✗ with what to do about it.
    func doctor() -> Int32 {
        var problems = 0
        func ok(_ text: String) { print("✓ " + text) }
        func bad(_ text: String, _ hint: String) {
            problems += 1
            print("✗ \(text) → \(hint)")
        }
        let runner = services.runner
        let manager = FileManager.default

        let selected = runner.run(Command("/usr/bin/xcode-select", ["-p"], timeout: 20))
        let developer = selected.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if selected.succeeded, developer.hasSuffix(".app/Contents/Developer") {
            ok("Xcode：\(developer)")
        } else if selected.succeeded {
            bad("Xcode：现在选中的是 \(developer)，不是 Xcode", "sudo xcode-select -s /Applications/Xcode.app")
        } else {
            bad("Xcode：没有选中开发者目录", "安装 Xcode，再运行 sudo xcode-select -s /Applications/Xcode.app")
        }

        let ready = runner.run(Command("/usr/bin/xcodebuild", ["-checkFirstLaunchStatus"], timeout: 60))
        if ready.succeeded {
            ok("Xcode 组件：已经装好")
        } else {
            bad("Xcode 组件：" + (ready.timedOut ? "检查超时" : "还没装好"), "打开一次 Xcode 完成安装，或运行 sudo xcodebuild -runFirstLaunch")
        }

        let places = [paths.xcodegen.path, "/opt/homebrew/bin/xcodegen", "/usr/local/bin/xcodegen"]
        if let xcodegen = places.first(where: { manager.isExecutableFile(atPath: $0) }) {
            ok("XcodeGen：\(xcodegen)")
        } else {
            bad("XcodeGen：没有找到", "brew install xcodegen（或把 xcodegen 放到 \(paths.xcodegen.path)）")
        }

        let git = runner.run(Command("/usr/bin/git", ["--version"], timeout: 20))
        if git.succeeded {
            let version = git.output.trimmingCharacters(in: .whitespacesAndNewlines)
            ok("git：" + (version.hasPrefix("git version ") ? String(version.dropFirst("git version ".count)) : version))
        } else {
            bad("git：用不了", "xcode-select --install")
        }

        // Counted only: a certificate's name can hold the Apple ID.
        let identities = AppSigner(runner: runner, paths: paths, log: services.log).identities().count
        if identities > 0 {
            ok("签名证书：钥匙串里有 \(identities) 个可用的")
        } else {
            bad("签名证书：钥匙串里没有可用的", "第一次申请签名时 Xcode 会自己创建（要先在 Xcode 里登录 Apple ID）")
        }

        let report = engine.status()
        let snapshot = report.snapshot
        let account = snapshot.state.account
        let remembered = XcodeAccounts.identifiers(in: XcodeAccounts.decode(account.remembered)).count
        let teams = services.accounts.teamsByAccount()
        if !snapshot.accounts.isEmpty {
            ok("Xcode 账号：列表里有 \(snapshot.accounts.count) 个" + (remembered > 0 ? "，已经记住（丢了可以放回去）" : "，还没记住（下次运行时记下）"))
        } else if report.accountRestorable {
            bad("Xcode 账号：列表被清空了，记着 \(remembered) 个", "续签时会自动放回去；Xcode 开着的话要先退出它")
        } else if account.restoreFailed {
            bad("Xcode 账号：列表是空的，放回去也不管用", "在 Xcode → Settings → Accounts 里重新登录 Apple ID")
        } else if !teams.isEmpty {
            bad("Xcode 账号：列表是空的，Xcode 还留着 \(teams.count) 个账号的团队记录", "运行一次 bilisign run（或打开菜单栏 App）就会记下，续签时放回去")
        } else {
            bad("Xcode 账号：没有登录", "在 Xcode → Settings → Accounts 里登录 Apple ID")
        }

        let knownTeams = teams.values.flatMap { $0 }
        if let team = snapshot.team {
            let free = knownTeams.first { $0.id == team }?.isFree
            ok("开发团队：\(Program.short(team))" + (free == true ? "（免费账号，签名 7 天有效）" : ""))
        } else if Set(knownTeams.map(\.id)).count > 1 {
            bad("开发团队：Xcode 里有 \(Set(knownTeams.map(\.id)).count) 个，不知道用哪个", "bilisign config set teamID <团队 ID>")
        } else {
            bad("开发团队：还不知道", "先在 Xcode 里登录 Apple ID（或 bilisign config set teamID <团队 ID>）")
        }

        // The model, not the name: the name is usually the owner's.
        let devices = engine.pairedDevices()
        let chosen = snapshot.udid ?? (devices.count == 1 ? devices[0].udid : nil)
        let count = "已配对的设备：\(devices.count) 台"
        if devices.isEmpty {
            bad("已配对的设备：没有发现" + (chosen.map { "（选定的是 \(Program.short($0))）" } ?? ""),
                "用数据线连上 iPhone 并点「信任」，在手机上打开开发者模式")
        } else if let chosen {
            if let device = devices.first(where: { $0.udid.caseInsensitiveCompare(chosen) == .orderedSame }) {
                var line = "\(count)，使用 \(Program.short(device.udid))"
                if !device.model.isEmpty { line += "（\(device.model)）" }
                if device.tunnelState == "unavailable" { line += "，现在连不上" }
                if device.developerMode == "disabled" {
                    bad(line + "，开发者模式关着", "在 iPhone 上：设置 → 隐私与安全性 → 开发者模式")
                } else {
                    ok(line)
                }
            } else {
                bad("\(count)，但选定的 \(Program.short(chosen)) 不在里面", "在菜单的「选择设备」里重新选")
            }
        } else {
            bad("\(count)，还没选用哪台", "在菜单的「选择设备」里选（或 bilisign config set deviceUDID <UDID>）")
        }

        let session = services.session.state()
        var words = [session.locked ? "锁屏中" : "已解锁", session.displayAsleep ? "显示器关着" : "显示器亮着"]
        if session.idleSeconds.isFinite, session.idleSeconds >= 0, session.idleSeconds < 1e9 {
            words.append("最近一次操作在 \(Int(session.idleSeconds)) 秒前")
        } else {
            words.append("不知道多久没有操作了")
        }
        if Provisioner.blocked(session, attended: true) == nil {
            ok("Mac 会话：" + words.joined(separator: "，"))
        } else {
            bad("Mac 会话：" + words.joined(separator: "，"), "申请新签名要等 Mac 解锁、屏幕亮着；编译和用现有签名安装不受影响")
        }

        if let profile = snapshot.profile {
            let left = Texts.duration(hours: profile.hoursLeft(at: snapshot.now))
            ok("描述文件：手头有一份，\(Texts.dateTime(profile.expiry)) 到期（还剩 \(left)）")
        } else {
            bad("描述文件：手头没有能用的", "Mac 解锁时运行 bilisign install（或点菜单里的「安装到 iPhone」），会向 Apple 申请")
        }

        if LaunchAgent().isInstalled {
            ok("登录时启动：已设置")
        } else {
            bad("登录时启动：没有设置", "bilisign agent install，或在菜单里勾上「登录时启动」")
        }

        var isFolder: ObjCBool = false
        if !manager.fileExists(atPath: paths.root.path, isDirectory: &isFolder) {
            ok("数据文件夹：\(paths.root.path)（还没有，第一次运行时创建）")
        } else if isFolder.boolValue, manager.isWritableFile(atPath: paths.root.path) {
            ok("数据文件夹：\(paths.root.path)")
        } else {
            bad("数据文件夹：\(paths.root.path) 写不了", "检查这个文件夹的权限")
        }
        return problems == 0 ? Status.done : Status.failed
    }

    /// What is known about Xcode's account list and about putting it back. Reads Xcode's preferences and the tool's
    /// own state file; changes neither.
    func account() -> Int32 {
        let listed = XcodeAccounts.identifiers(in: services.accounts.accountLists()).count
        let account = engine.state().account
        let now = Date()
        func when(_ date: Date?) -> String? { date.map { Texts.recent($0, now: now) } }

        print("Xcode 列出的账号：\(listed) 个")
        if listed > 0 {
            print("列表是空的：否")
        } else {
            print("列表是空的：是" + (when(account.emptySince).map { "，从 \($0) 起" } ?? "（从什么时候起还没记下）"))
        }

        let remembered = XcodeAccounts.identifiers(in: XcodeAccounts.decode(account.remembered)).count
        if remembered > 0 {
            print("记住的账号：\(remembered) 个" + (when(account.rememberedAt).map { "（\($0) 记下）" } ?? ""))
        } else {
            let known = services.accounts.teamsByAccount().count
            print("记住的账号：没有" + (known > 0 ? "（Xcode 还留着 \(known) 个账号的团队记录，下次运行时会记下）" : ""))
        }

        if let trouble = account.trouble {
            let what: String
            switch trouble {
            case .accountMissing: what = "Xcode 里没有能用的账号"
            case .accountSession: what = "Apple 要求重新输入密码"
            default: what = "申请签名时账号出了问题"
            }
            print("账号问题（trouble）：\(what)（\(trouble.rawValue)）" + (when(account.troubleSince).map { "，从 \($0) 起" } ?? ""))
        } else {
            print("账号问题（trouble）：没有")
        }
        print("恢复失败（restoreFailed）：" + (account.restoreFailed ? "是：放回去之后又被清空了，要在 Xcode 里重新登录" : "否"))
        if let restored = when(account.restoredAt) {
            print("上次恢复：\(restored)" + (account.restoreVerified ? "（之后申请签名成功过）" : "（之后还没有成功申请过签名）"))
        } else {
            print("上次恢复：没有恢复过")
        }
        print("Xcode 正在运行：" + (services.accounts.isXcodeRunning() ? "是" : "否"))
        return Status.done
    }
}
