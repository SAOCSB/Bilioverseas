import Foundation
import BiliSignerCore

/// The command line: `bilisign <command>`. It works on the same data folder as the menu-bar app; the engine's lock
/// keeps the two from working at the same time.
struct CLI {
    /// What the process ends with.
    enum Status {
        static let done: Int32 = 0
        /// Failed, or could not be completed now.
        static let failed: Int32 = 1
        static let usage: Int32 = 2
        /// Another pass (the menu-bar app's, or another command's) is running.
        static let busy: Int32 = 3
    }

    let paths: SignerPaths
    let services: EngineServices
    let engine: Engine

    /// On the real Mac. The log file gets the details; what the user reads is printed here.
    init() {
        self.init(engine: Engine(EngineServices.system(paths: .standard(), echo: false)))
    }

    /// Around any engine (a trial run hands in one whose every outside effect is a fake).
    init(engine: Engine) {
        self.engine = engine
        services = engine.services
        paths = engine.services.paths
    }

    static let usage = """
    Bilioverseas 续签：让用免费 Apple ID 自签的 Bilioverseas 一直能打开，并保持最新。

    用法：bilisign <命令>

      status              现在的情况（不联网，不连手机）
      install             安装到 iPhone，之后自动续签和更新（要 Mac 解锁）
      renew               立即续签（要 Mac 解锁）
      update              检查并安装更新
      run                 自动任务跑一遍：到时候就续签，有新版本就更新
      build               只编译最新版本（不用 Apple ID，不连手机）
      export [文件夹]     导出未签名的安装包（IPA），给 AltStore 等自己签名
      doctor              逐项检查环境
      account             Xcode 账号的情况（只看不改）
      config              显示设置
      config set <键> <值>
                          改设置。键：bundleID、teamID、deviceUDID（值写 auto 或留空 = 自动），
                          autoRenew、autoUpdate（true / false），branch，repoURL
      agent install | remove | status
                          登录时启动菜单栏 App：设置、取消、查看
      help                显示这段说明

    install、renew、update 可以加 --quit-xcode：要退出 Xcode 才能恢复账号时，不再询问，直接退出。
    不带命令运行（或 --agent）是菜单栏 App。
    退出码：0 完成；1 失败或没有完成；2 用法不对；3 另一个续签任务正在进行。
    """

    private static let busyText = "另一个续签任务正在进行"

    func run(_ arguments: [String]) -> Int32 {
        guard let command = arguments.first else { return usageError(nil) }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "--help", "-h":
            print(Self.usage)
            return Status.done
        case "status":
            return rest.isEmpty ? status() : unexpected(rest[0])
        case "run":
            return pass(.auto, rest)
        case "install":
            return pass(.install, rest)
        case "renew":
            return pass(.renew, rest)
        case "update":
            return pass(.update, rest)
        case "build":
            return rest.isEmpty ? build() : unexpected(rest[0])
        case "export":
            return export(rest)
        case "doctor":
            return rest.isEmpty ? doctor() : unexpected(rest[0])
        case "account":
            return rest.isEmpty ? account() : unexpected(rest[0])
        case "config":
            return config(rest)
        case "agent":
            return agent(rest)
        default:
            return usageError("不认识的命令：\(command)")
        }
    }

    // MARK: Words

    static func complain(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /// A command that does not exist: the whole usage.
    private func usageError(_ message: String?) -> Int32 {
        if let message { Self.complain(message + "\n") }
        Self.complain(Self.usage)
        return Status.usage
    }

    /// A command that exists, used wrongly: what is wrong with it.
    private func misuse(_ message: String) -> Int32 {
        Self.complain(message)
        Self.complain("全部用法：bilisign help")
        return Status.usage
    }

    private func unexpected(_ argument: String) -> Int32 {
        misuse("多余的参数：\(argument)")
    }

    // MARK: Passes

    /// Runs something long: its stages go to standard error as they change, and Ctrl-C stops it in an orderly way
    /// (the command it is running ends together with everything that command started, and a pass still saves what
    /// it found out). Left alone, the commands would go on without this process: each is in a process group of its
    /// own, which the terminal's Ctrl-C does not reach.
    private func attending<Value>(_ token: CancelToken, _ body: () -> Value) -> Value {
        var shown: Stage?
        engine.onStage = { stage in
            guard let stage, stage != shown else { return }
            shown = stage
            Self.complain(Texts.stage(stage))
        }
        let sources = [SIGINT, SIGTERM].map { number -> DispatchSourceSignal in
            // Caught by a handler that does nothing, rather than ignored: an ignored signal stays ignored in the
            // commands started from here, a caught one does not.
            signal(number) { _ in }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                if !token.isCancelled { Self.complain("正在停止…") }
                token.cancel(reason: "stopped by the user")
            }
            source.resume()
            return source
        }
        defer {
            sources.forEach { $0.cancel() }
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
            engine.onStage = nil
        }
        return body()
    }

    private func pass(_ intent: Intent, _ options: [String]) -> Int32 {
        var quitXcode = false
        for option in options {
            guard option == "--quit-xcode", intent != .auto else { return unexpected(option) }
            quitXcode = true
        }
        if intent != .auto {
            // Before Xcode is asked to quit for nothing.
            if engine.isBusy() {
                print(Self.busyText)
                return Status.busy
            }
            if let status = makeWayForAccount(assumingYes: quitXcode) { return status }
        }

        let token = CancelToken()
        let result = attending(token) { engine.run(intent, cancel: token) }
        if result.busy {
            print(result.text)
            return Status.busy
        }
        if result.skipped {
            print("Mac 没有完全醒着（屏幕没亮），这次什么都没做。")
            return Status.failed
        }
        guard intent == .auto else {
            print(result.text)
            return result.failed || token.isCancelled ? Status.failed : Status.done
        }
        if result.text.isEmpty {
            // Nothing is kept on a phone until somebody asks for it once.
            print("还没有安装到 iPhone，自动任务什么都不做。先运行 bilisign install，或点菜单里的「安装到 iPhone」。")
        } else {
            print(result.text)
        }
        for notice in result.notices { print("\(notice.title)：\(notice.body)") }
        return result.failed || result.need != .nothing || token.isCancelled ? Status.failed : Status.done
    }

    /// Before a pass somebody asked for: Xcode's emptied account list can be put back only while Xcode is not
    /// running. nil: go on; else the status to end with.
    private func makeWayForAccount(assumingYes: Bool) -> Int32? {
        guard engine.status().accountRestorable, services.accounts.isXcodeRunning() else { return nil }
        print("Xcode 的账号列表被清空了：续签工具可以把账号放回去（通常不用重新登录），但要先退出 Xcode。")
        var yes = assumingYes
        if !yes, isatty(STDIN_FILENO) != 0 {
            print("退出 Xcode 并继续？[y/N] ", terminator: "")
            fflush(stdout)
            let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            yes = answer == "y" || answer == "yes"
        }
        guard yes else {
            print("没有继续。先退出 Xcode 再运行一次，或者加上 --quit-xcode。")
            return Status.failed
        }
        guard engine.quitXcode(waiting: 30) else {
            print("Xcode 还没有退出（可能在问要不要保存），退出后再运行一次。")
            return Status.failed
        }
        return nil
    }

    private func build() -> Int32 {
        if engine.isBusy() {
            print(Self.busyText)
            return Status.busy
        }
        let token = CancelToken()
        switch attending(token, { engine.buildHead(cancel: token) }) {
        case .success(let commit):
            print("最新版本 \(Texts.short(commit)) 已经编译好")
            return Status.done
        case .failure(let failure):
            print(Texts.failure(failure))
            return failure.kind == .busy ? Status.busy : Status.failed
        }
    }

    private func export(_ arguments: [String]) -> Int32 {
        guard arguments.count <= 1 else { return unexpected(arguments[1]) }
        if let option = arguments.first, option.hasPrefix("-") { return unexpected(option) }
        let folder = arguments.first.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        }
        if engine.isBusy() {
            print(Self.busyText)
            return Status.busy
        }
        let token = CancelToken()
        switch attending(token, { engine.exportIPA(to: folder, cancel: token) }) {
        case .success(let file):
            // The path alone, for scripts; the stages went to standard error.
            print(file.path)
            return Status.done
        case .failure(let failure):
            print(Texts.failure(failure))
            return failure.kind == .busy ? Status.busy : Status.failed
        }
    }

    // MARK: Settings

    private func config(_ arguments: [String]) -> Int32 {
        if arguments.isEmpty { return showConfig() }
        guard arguments[0] == "set", (2...3).contains(arguments.count) else {
            return misuse("用法：bilisign config，或 bilisign config set <键> <值>")
        }
        return setConfig(arguments[1], to: arguments.count == 3 ? arguments[2] : "")
    }

    /// The file is there but cannot be read as settings: the engine then goes by the defaults.
    private var configIsDamaged: Bool {
        guard let data = try? Data(contentsOf: paths.config) else { return false }
        return (try? JSONDecoder().decode(SignerConfig.self, from: data)) == nil
    }

    private func showConfig() -> Int32 {
        let exists = FileManager.default.fileExists(atPath: paths.config.path)
        print("设置文件：\(paths.config.path)" + (exists ? "" : "（还没有这个文件，用的都是默认值）"))
        if configIsDamaged { print("⚠︎ 这个文件读不出来（JSON 写错了？），现在用的都是默认值。") }
        let config = engine.config()
        func number(_ value: Double) -> String { String(format: "%g", value) }
        func optional(_ value: String?, short: Bool, automatic: String) -> String {
            guard let value, !value.isEmpty else { return "自动（\(automatic)）" }
            return short ? Program.short(value) + "（完整的值在文件里）" : value
        }
        print("repoURL = \(config.repoURL)")
        print("branch = \(config.branch)")
        print("scheme = \(config.scheme)")
        print("productName = \(config.productName)")
        print("bundleID = " + optional(config.bundleID, short: false, automatic: SignerConfig.defaultBundleID(team: "<团队 ID>")))
        print("teamID = " + optional(config.teamID, short: true, automatic: "签名用的那个团队，或 Xcode 里唯一的团队"))
        print("deviceUDID = " + optional(config.deviceUDID, short: true, automatic: "只配对了一台设备时用那台"))
        print("autoRenew = \(config.autoRenew)")
        print("autoUpdate = \(config.autoUpdate)")
        print("renewWhenHoursLeft = \(number(config.renewWhenHoursLeft))")
        print("urgentHoursLeft = \(number(config.urgentHoursLeft))")
        return Status.done
    }

    private func setConfig(_ key: String, to raw: String) -> Int32 {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let automatic = value.isEmpty || value.lowercased() == "auto"
        func matches(_ pattern: String) -> Bool { value.range(of: pattern, options: .regularExpression) != nil }
        func flag() -> Bool? {
            switch value.lowercased() {
            case "true", "yes", "on", "1": return true
            case "false", "no", "off", "0": return false
            default: return nil
            }
        }

        let change: (inout SignerConfig) -> Void
        var shown = value
        switch key {
        case "bundleID":
            guard automatic || matches(#"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#) else {
                return misuse("bundleID 要像 com.example.app 这样（字母、数字、连字符，用点隔开），或者写 auto。")
            }
            change = { $0.bundleID = automatic ? nil : value }
        case "teamID":
            guard automatic || matches(#"^[A-Za-z0-9]{10}$"#) else {
                return misuse("teamID 是 10 位字母和数字，或者写 auto。")
            }
            change = { $0.teamID = automatic ? nil : value.uppercased() }
            shown = Program.short(value.uppercased())
        case "deviceUDID":
            guard automatic || matches(#"^[0-9A-Fa-f-]{20,64}$"#) else {
                return misuse("deviceUDID 是设备的硬件 UDID（十六进制数字和连字符），或者写 auto。")
            }
            change = { $0.deviceUDID = automatic ? nil : value }
            shown = Program.short(value)
        case "autoRenew":
            guard let on = flag() else { return misuse("autoRenew 的值写 true 或 false。") }
            change = { $0.autoRenew = on }
            shown = String(on)
        case "autoUpdate":
            guard let on = flag() else { return misuse("autoUpdate 的值写 true 或 false。") }
            change = { $0.autoUpdate = on }
            shown = String(on)
        case "branch":
            guard matches(#"^\S+$"#) else { return misuse("branch 不能是空的，也不能有空格。") }
            change = { $0.branch = value }
        case "repoURL":
            guard matches(#"^\S+$"#) else { return misuse("repoURL 不能是空的，也不能有空格。") }
            change = { $0.repoURL = value }
        case "scheme", "productName", "renewWhenHoursLeft", "urgentHoursLeft":
            return misuse("\(key) 不能用 config set 改：直接编辑 \(paths.config.path)。")
        default:
            return misuse("不认识的设置：\(key)")
        }
        if ["bundleID", "teamID", "deviceUDID"].contains(key), automatic { shown = "自动" }

        // Saving over a file that cannot be read would throw away everything else in it.
        guard !configIsDamaged else {
            Self.complain("设置文件读不出来（JSON 写错了？）：\(paths.config.path)。先把它改好或删掉，再设置。")
            return Status.failed
        }
        let saved = engine.updateConfig(change)
        guard engine.config() == saved else {
            Self.complain("没有保存成功：写不了 \(paths.config.path)。")
            return Status.failed
        }
        print("已保存：\(key) = \(shown)")
        return Status.done
    }

    // MARK: The login job

    private func agent(_ arguments: [String]) -> Int32 {
        guard arguments.count == 1 else { return misuse("用法：bilisign agent install | remove | status") }
        let agent = LaunchAgent()
        switch arguments[0] {
        case "install":
            return installAgent(agent)
        case "remove":
            return removeAgent(agent)
        case "status":
            return showAgent(agent)
        default:
            return misuse("用法：bilisign agent install | remove | status")
        }
    }

    private func retiredJobFile(_ label: String, _ agent: LaunchAgent) -> URL {
        agent.folder.appendingPathComponent(label + ".plist")
    }

    private func installAgent(_ agent: LaunchAgent) -> Int32 {
        let runner = services.runner
        let manager = FileManager.default
        // The hourly job of the script this tool replaces must not go on running next to it.
        for label in LaunchAgent.retiredLabels {
            let file = retiredJobFile(label, agent)
            let hasFile = manager.fileExists(atPath: file.path)
            let loaded = agent.isLoaded(runner: runner, label: label)
            guard hasFile || loaded else { continue }
            if loaded { _ = agent.unload(runner: runner, label: label) }
            if hasFile { try? manager.removeItem(at: file) }
            print("已停用旧的自动续签任务（\(label)）。")
        }

        do {
            // launchd writes the job's output into the log folder, which has to be there.
            try paths.createFolders()
            try agent.write(executable: Program.executable, log: paths.logs.appendingPathComponent("agent.log"))
        } catch {
            Self.complain("写不了登录任务的文件（\(agent.file.path)）：\(error.localizedDescription)")
            return Status.failed
        }
        // A copy launchd already runs gives way to the one just written.
        if agent.isLoaded(runner: runner) {
            _ = agent.unload(runner: runner)
            var waits = 0
            while waits < 40, agent.isLoaded(runner: runner) {
                Thread.sleep(forTimeInterval: 0.25)
                waits += 1
            }
        }
        var loaded = agent.load(runner: runner)
        if !loaded.succeeded {
            // launchd may still be clearing the old job away.
            Thread.sleep(forTimeInterval: 2)
            loaded = agent.load(runner: runner)
        }
        guard loaded.succeeded else {
            print("登录时启动已经设置好（\(agent.file.path)），但现在没能启动：" + FailureReader.firstError(in: loaded.output))
            print("下次登录时会自动启动；也可以现在自己打开 App。")
            return Status.failed
        }
        print("已设置登录时启动，菜单栏 App 已经启动。")
        return Status.done
    }

    private func removeAgent(_ agent: LaunchAgent) -> Int32 {
        let wasLoaded = agent.isLoaded(runner: services.runner)
        if wasLoaded { _ = agent.unload(runner: services.runner) }
        do {
            try agent.remove()
        } catch {
            Self.complain("删不掉登录任务的文件（\(agent.file.path)）：\(error.localizedDescription)")
            return Status.failed
        }
        print(wasLoaded ? "已取消登录时启动，launchd 启动的菜单栏 App 已退出。" : "已取消登录时启动。")
        return Status.done
    }

    private func showAgent(_ agent: LaunchAgent) -> Int32 {
        let runner = services.runner
        let manager = FileManager.default
        if agent.isInstalled {
            print("登录时启动：已设置")
            print("任务文件：\(agent.file.path)")
            if let executable = agent.executable {
                let there = manager.isExecutableFile(atPath: executable)
                print("启动的程序：\(executable)" + (there ? "" : "（这个文件不在了：重新运行 install.sh）"))
            }
        } else {
            print("登录时启动：没有设置（bilisign agent install 可以设置）")
        }
        print("launchd：" + (agent.isLoaded(runner: runner) ? "任务已载入" : "没有载入这个任务"))
        for label in LaunchAgent.retiredLabels
        where manager.fileExists(atPath: retiredJobFile(label, agent).path) || agent.isLoaded(runner: runner, label: label) {
            print("旧的自动续签任务（\(label)）还在：bilisign agent install 会把它停掉并删除。")
        }
        return Status.done
    }
}
