import AppKit
// The library's values (reports, results, stages) cross from the working threads to the main thread as copies; it
// does not mark them `Sendable`.
@preconcurrency import BiliSignerCore

/// The menu-bar app: a status item whose menu is drawn from `MenuModel`, the triggers of the unattended passes, and
/// the clicks. What to do and when is the engine's business; this class only asks it and shows what it says.
///
/// Everything here runs on the main thread, except the closures handed to `work` and `reading`.
@MainActor
final class SignerApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let paths: SignerPaths
    private let services: EngineServices
    private let engine: Engine
    /// Whether protected data can be read, as AppKit last said. The session probe reads it from the engine's threads.
    private let protectedData: LockedFlag

    /// Passes, exports and waiting for Xcode to quit: one at a time, in the order asked for.
    private let work = DispatchQueue(label: "bilisigner.work")
    /// Reading the status and listing the devices: neither waits for a pass, and the menu waits for neither.
    private let reading = DispatchQueue(label: "bilisigner.status")

    private var statusItem: NSStatusItem?
    /// The status item's menu, and the picture it shows. (Readable from outside so that the app can be tried
    /// without a screen: the menu's items are looked at as objects.)
    let menu = NSMenu()
    private(set) var shownIcon: StatusIcon?
    private var menuIsOpen = false
    private var notifier: Notifier?
    private var timer: Timer?
    private var signals: [DispatchSourceSignal] = []

    /// The status as last read; nil until the first reading is in.
    private var report: StatusReport?
    private var devices: [Device] = []
    /// When the devices were last asked for (`systemUptime`).
    private var devicesAskedAt: TimeInterval?
    private var refreshing = false
    /// A refresh asked for while one was under way (the value: with the devices).
    private var refreshWanted: Bool?

    /// One for each job on the work queue that has not ended: the one running and those waiting behind it.
    private var tokens: [CancelToken] = []
    /// What the running pass last said it was doing.
    private var stage: Stage?
    /// An unattended pass is due as soon as the work queue is free (a setting changed while a pass was running).
    private var passWanted = false
    /// The question about quitting Xcode is on the screen.
    private var asking = false
    private var terminating = false

    private static let passEvery: TimeInterval = 20 * 60
    private static let xcodeStillRunning = "Xcode 还没有退出（可能在问要不要保存），退出后再点一次。"

    /// The app on the real Mac.
    convenience init(paths: SignerPaths) {
        let flag = LockedFlag(false)
        let session = SystemSession()
        // Called on the engine's threads: it reads the flag and never touches AppKit.
        session.protectedData = { @Sendable in flag.get() }
        self.init(engine: Engine(EngineServices.system(paths: paths, session: session)), protectedData: flag)
    }

    /// Around any engine (a trial run hands in one whose every outside effect is a fake). `protectedData`: the flag
    /// the engine's session probe reads; the app keeps it up to date.
    init(engine: Engine, protectedData: LockedFlag) {
        self.engine = engine
        self.services = engine.services
        self.paths = engine.services.paths
        self.protectedData = protectedData
        super.init()
    }

    private var busy: Bool { !tokens.isEmpty }
    /// What the menu and the icon show as going on: the pass's stage, or 「正在检查…」 while a job waits its turn or
    /// does something the engine has no stage for.
    private var working: Stage? { busy ? (stage ?? .checking) : nil }

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? paths.createFolders()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "not in an app bundle"
        services.log.write("the menu-bar app started (pid \(ProcessInfo.processInfo.processIdentifier), build \(build))")
        watchProtectedData()
        makeStatusItem()

        let notifier = Notifier(runner: services.runner, log: services.log,
                                marker: paths.root.appendingPathComponent("notifications.trying")) { [weak self] action in
            self?.noticeClicked(action)
        }
        notifier.start()
        self.notifier = notifier

        // The engine reports from the working thread.
        engine.onStage = { @Sendable stage in
            DispatchQueue.main.async { self.stageChanged(stage) }
        }
        watchSessionAndClock()
        watchSignals()
        refresh(devices: true)
        passSoon(10)
    }

    /// The flag behind the session probe: what AppKit says now, and what it says from now on.
    private func watchProtectedData() {
        let available = NSApplication.shared.isProtectedDataAvailable
        protectedData.set(available)
        services.log.write("protected data is \(available ? "available" : "unavailable") at launch")
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(protectedDataWillBecomeUnavailable(_:)),
                           name: .NSApplicationProtectedDataWillBecomeUnavailable, object: nil)
        center.addObserver(self, selector: #selector(protectedDataDidBecomeAvailable(_:)),
                           name: .NSApplicationProtectedDataDidBecomeAvailable, object: nil)
    }

    @objc private func protectedDataWillBecomeUnavailable(_ notification: Notification) {
        noteProtectedData(false, "AppKit: it is about to become unavailable")
    }

    @objc private func protectedDataDidBecomeAvailable(_ notification: Notification) {
        noteProtectedData(true, "AppKit: it became available")
    }

    /// Sets the flag, and writes a line to the log when it changed: with the engine's own lines these tell afterwards
    /// what the Mac was doing when something went wrong with the account.
    private func noteProtectedData(_ available: Bool, _ why: String) {
        guard protectedData.get() != available else { return }
        protectedData.set(available)
        services.log.write("protected data is now \(available ? "available" : "unavailable") (\(why))")
    }

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.toolTip = Program.displayName
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item
        redraw()
    }

    /// The moments an unattended pass is due besides the launch: an unlock, a wake, and every twenty minutes.
    private func watchSessionAndClock() {
        // Delivered at once: by default an app that is not in front gets these only when it comes to the front,
        // which a menu-bar app hardly ever does.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenUnlocked(_:)),
                                                            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil,
                                                            suspensionBehavior: .deliverImmediately)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake(_:)),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
        let timer = Timer.scheduledTimer(timeInterval: Self.passEvery, target: self, selector: #selector(timerFired(_:)),
                                         userInfo: nil, repeats: true)
        timer.tolerance = 60
        self.timer = timer
    }

    @objc private func screenUnlocked(_ notification: Notification) {
        passSoon(10, lookingAgain: true)
    }

    @objc private func didWake(_ notification: Notification) {
        passSoon(30, lookingAgain: true)
    }

    @objc private func timerFired(_ timer: Timer) {
        unattendedPass()
    }

    /// An unattended pass in a moment, once things have settled (the session after an unlock, the network after a
    /// wake). `lookingAgain`: AppKit is first asked again about protected data, in case one of its two notifications
    /// did not come.
    private func passSoon(_ seconds: TimeInterval, lookingAgain: Bool = false) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if lookingAgain { self.noteProtectedData(NSApplication.shared.isProtectedDataAvailable, "asked again after an unlock or a wake") }
            self.unattendedPass()
        }
    }

    /// `launchctl bootout` and Ctrl-C end the app the way 「退出」 does: the running pass is stopped first, with the
    /// commands it started.
    private func watchSignals() {
        for number in [SIGTERM, SIGINT] {
            // Caught by a handler that does nothing, rather than ignored: an ignored signal stays ignored in the
            // commands the app starts, a caught one does not.
            signal(number) { _ in }
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
            }
            source.resume()
            signals.append(source)
        }
    }

    // MARK: Quitting

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminating = true
        timer?.invalidate()
        guard busy else { return .terminateNow }
        // The pass stops its command (with everything that command started), saves what it knows and ends. The app
        // waits for that right here, and not for long. (Answering "later" would not do: AppKit then waits in a run
        // loop of its own, and when the request to quit came from a block on the main queue, as a signal's does,
        // no other block on that queue runs meanwhile, the one saying that the pass has ended included.)
        tokens.forEach { $0.cancel(reason: "the app is quitting") }
        let idle = DispatchSemaphore(value: 0)
        work.async { idle.signal() }
        if idle.wait(timeout: .now() + 8) == .timedOut {
            services.log.write("quitting although the pass that was running has not ended")
        }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        services.log.write("the menu-bar app quit")
    }

    // MARK: Work

    /// Hands `body` to the work queue and, when it has ended, its result to `done` on the main thread. Jobs run one
    /// at a time in the order they were handed over; the app shows itself as working from now until `done` has run.
    private func start<Value>(_ body: @escaping @Sendable (CancelToken) -> Value, then done: @escaping @MainActor (Value) -> Void) {
        let token = CancelToken()
        tokens.append(token)
        redraw()
        work.async {
            let value = body(token)
            DispatchQueue.main.async {
                self.tokens.removeAll { $0 === token }
                self.stage = nil
                done(value)
                self.jobEnded()
            }
        }
    }

    private func jobEnded() {
        redraw()
        guard !terminating else { return }
        refresh(devices: false)
        if passWanted, !busy {
            passWanted = false
            unattendedPass()
        }
    }

    private func stageChanged(_ stage: Stage?) {
        // The end of a pass is known from its job ending; in between, the last stage stays up.
        guard busy, let stage, stage != self.stage else { return }
        self.stage = stage
        redraw()
    }

    /// A pass nobody asked for. Not while a job is running or waiting: that one looks at the same things.
    private func unattendedPass() {
        guard !terminating, !busy else { return }
        start({ [engine] token in engine.run(.auto, cancel: token) }, then: { result in
            // Nothing to say when another process was at work, or when the Mac was only half awake.
            self.show(result.notices)
        })
    }

    /// A pass a person asked for, from the menu.
    private func attendedPass(_ intent: Intent) {
        guard !terminating, !asking else { return }
        // The account can be put back, but not under a running Xcode (it would write its empty list over it).
        let quitFirst = report?.accountRestorable == true && services.accounts.isXcodeRunning()
        if quitFirst {
            asking = true
            let agreed = askToQuitXcode()
            asking = false
            guard agreed, !terminating else { return }
        }
        start({ [engine] token -> Attempt in
            if quitFirst {
                let gone = engine.quitXcode(waiting: 30, cancel: token)
                if token.isCancelled { return .cancelled }
                if !gone {
                    // What was asked for stands: the pass records it and waits, and the passes that follow carry
                    // it on once Xcode has been quit.
                    _ = engine.run(intent, cancel: token)
                    return .xcodeStillRunning
                }
            }
            return .pass(engine.run(intent, cancel: token))
        }, then: { attempt in
            switch attempt {
            case .pass(let result):
                if result.busy { self.tell(Program.displayName, result.text) }
                self.show(result.notices)
            case .xcodeStillRunning:
                self.tell("续签没有开始", Self.xcodeStillRunning)
            case .cancelled:
                break
            }
        })
    }

    /// How a job that may first have to wait for Xcode to quit came out.
    private enum Attempt {
        case pass(PassResult)
        case xcodeStillRunning
        /// 「取消」 came while waiting for Xcode.
        case cancelled
    }

    private func askToQuitXcode() -> Bool {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "需要先退出 Xcode"
        alert.informativeText = "Xcode 的账号列表被清空了。退出 Xcode 后，续签工具可以把账号放回去，通常不用重新登录。"
        alert.addButton(withTitle: "退出 Xcode 并继续")
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        // In front of other apps' windows even if this app was not let to the front.
        alert.window.level = .floating
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func exportIPA() {
        guard !terminating else { return }
        start({ [engine] token -> Result<URL, StepFailure>? in
            // The command-line tool may be in the middle of a pass.
            if engine.isBusy() { return nil }
            return engine.exportIPA(cancel: token)
        }, then: { result in
            switch result {
            case .none:
                self.tell("导出没有开始", "另一个续签任务正在进行，等它结束后再点一次。", kind: "export")
            case .success(let file)?:
                NSWorkspace.shared.activateFileViewerSelecting([file])
            case .failure(let failure)?:
                if failure.kind != .cancelled { self.tell("导出没有成功", Texts.failure(failure), kind: "export") }
            }
        })
    }

    private func quitXcode() {
        guard !terminating else { return }
        start({ [engine] token -> Attempt in
            let gone = engine.quitXcode(cancel: token)
            if token.isCancelled { return .cancelled }
            return gone ? .pass(engine.run(.auto, cancel: token)) : .xcodeStillRunning
        }, then: { attempt in
            switch attempt {
            case .pass(let result):
                self.show(result.notices)
            case .xcodeStillRunning:
                self.tell("账号还没有恢复", Self.xcodeStillRunning)
            case .cancelled:
                break
            }
        })
    }

    private func show(_ notices: [Notice]) {
        notices.forEach { notifier?.post($0) }
    }

    /// Something to tell the user that is not a pass's own notice.
    private func tell(_ title: String, _ body: String, kind: String = "manual") {
        notifier?.post(Notice(kind: kind, title: title, body: body))
    }

    /// A click on a notification, or on its button.
    private func noticeClicked(_ action: Notice.Action) {
        switch action {
        case .none: break
        case .openXcode: perform(.openXcode)
        case .quitXcode: perform(.quitXcode)
        }
    }

    // MARK: Status

    /// Reads the status again off the main thread (`devices`: and the paired devices, unless they were asked for
    /// within the last minute), then draws what came back.
    private func refresh(devices wanted: Bool) {
        if refreshing {
            refreshWanted = (refreshWanted ?? false) || wanted
            return
        }
        refreshing = true
        let now = ProcessInfo.processInfo.systemUptime
        let listDevices = wanted && (devicesAskedAt.map { now - $0 >= 60 } ?? true)
        if listDevices { devicesAskedAt = now }
        reading.async { [engine] in
            let report = engine.status()
            DispatchQueue.main.async {
                self.report = report
                self.redraw()
            }
            if listDevices {
                let devices = engine.pairedDevices()
                DispatchQueue.main.async {
                    self.devices = devices
                    self.redraw()
                }
            }
            DispatchQueue.main.async { self.refreshEnded() }
        }
    }

    private func refreshEnded() {
        refreshing = false
        if let wanted = refreshWanted {
            refreshWanted = nil
            refresh(devices: wanted)
        }
    }

    // MARK: Drawing

    /// The icon, and the menu's lines if the menu is open (a closed menu is drawn when it opens).
    private func redraw() {
        let icon = report.map { MenuModel.icon($0, working: working) } ?? (busy ? .working : .normal)
        if icon != shownIcon, let button = statusItem?.button {
            shownIcon = icon
            if let image = MenuRenderer.image(for: icon) {
                button.image = image
                button.title = ""
            } else {
                // The symbol is not there: a word instead of no icon at all.
                button.image = nil
                button.title = "续签"
            }
        }
        if menuIsOpen { drawMenu() }
    }

    private func drawMenu() {
        let entries: [MenuEntry]
        if let report {
            entries = MenuModel.entries(report, working: working, loginItem: LaunchAgent().isInstalled, devices: devices)
        } else {
            entries = [MenuEntry("正在读取状态…", .info, enabled: false), MenuEntry("", .separator),
                       MenuEntry("退出", .action(.quit))]
        }
        MenuRenderer.show(entries, in: menu, target: self, action: #selector(menuItemClicked(_:)))
    }

    /// Before the menu shows: from what is known, at once.
    func menuNeedsUpdate(_ menu: NSMenu) {
        drawMenu()
    }

    /// The menu is up: read the status again behind it, and draw the lines that changed when it is in.
    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        refresh(devices: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    // MARK: Clicks

    @objc private func menuItemClicked(_ sender: NSMenuItem) {
        guard let entry = (sender.representedObject as? EntryBox)?.entry else { return }
        switch entry.kind {
        case .action(let action), .toggle(let action, _):
            perform(action)
        default:
            break
        }
    }

    private func perform(_ action: MenuAction) {
        switch action {
        case .run(let intent):
            attendedPass(intent)
        case .export:
            exportIPA()
        case .cancel:
            tokens.forEach { $0.cancel(reason: "stopped by the user") }
        case .toggleAutoRenew:
            changeConfig { $0.autoRenew.toggle() }
        case .toggleAutoUpdate:
            changeConfig { $0.autoUpdate.toggle() }
        case .chooseDevice(let udid):
            changeConfig { $0.deviceUDID = udid }
        case .toggleLogin:
            toggleLogin()
        case .openXcode:
            openXcode()
        case .quitXcode:
            quitXcode()
        case .showLog:
            showLog()
        case .openFolder:
            openFolder()
        case .quit:
            NSApplication.shared.terminate(nil)
        }
    }

    /// Saves the change, shows it, and lets a pass act on it.
    private func changeConfig(_ change: (inout SignerConfig) -> Void) {
        let config = engine.updateConfig(change)
        report?.snapshot.config = config
        redraw()
        refresh(devices: false)
        if busy {
            passWanted = true
        } else {
            unattendedPass()
        }
    }

    /// Writes or removes the login job's file only: it counts from the next login. Loading or unloading the job from
    /// here is out of the question: unloading it would end this very app.
    private func toggleLogin() {
        let agent = LaunchAgent()
        do {
            if agent.isInstalled {
                try agent.remove()
            } else {
                try? paths.createFolders()
                try agent.write(executable: Program.executable, log: paths.logs.appendingPathComponent("agent.log"))
            }
        } catch {
            services.log.write("could not change the login job: \(error.localizedDescription)")
            tell("「登录时启动」没有改成", error.localizedDescription)
        }
        redraw()
    }

    private func openXcode() {
        guard let xcode = NSWorkspace.shared.urlForApplication(withBundleIdentifier: XcodeAccounts.domain) else {
            tell("打不开 Xcode", "这台 Mac 上没有找到 Xcode。")
            return
        }
        NSWorkspace.shared.openApplication(at: xcode, configuration: NSWorkspace.OpenConfiguration()) { [log = services.log] _, error in
            if let error { log.write("could not open Xcode: \(error.localizedDescription)") }
        }
    }

    private func showLog() {
        if FileManager.default.fileExists(atPath: paths.logFile.path) {
            NSWorkspace.shared.open(paths.logFile)
        } else {
            // Nothing has been logged yet.
            openFolder()
        }
    }

    private func openFolder() {
        try? paths.createFolders()
        NSWorkspace.shared.open(paths.root)
    }
}
