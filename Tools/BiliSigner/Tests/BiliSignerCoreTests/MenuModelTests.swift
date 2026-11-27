import XCTest
@testable import BiliSignerCore

final class MenuModelTests: XCTestCase {
    private let now = Fixtures.now      // 2027-01-15 08:00 UTC
    private let utc = TimeZone(identifier: "UTC")!
    private let old = String(repeating: "a", count: 40)
    private let new = String(repeating: "b", count: 40)

    private func report(hoursLeft: Double? = 123, _ change: (inout Snapshot) -> Void = { _ in }) -> StatusReport {
        var config = SignerConfig()
        config.bundleID = Fixtures.bundleID
        var state = SignerState()
        if let hoursLeft {
            state.phone.wanted = true
            state.phone.commit = old
            state.phone.expiry = now.addingTimeInterval(hoursLeft * 3600)
            state.phone.udid = Fixtures.udid
            state.phone.bundleID = Fixtures.bundleID
        }
        state.account.remembered = XcodeAccounts.encode(XcodeAccounts.lists(for: ["ACCOUNT"]))
        var snapshot = Snapshot(now: now, config: config, state: state, session: FakeSession.unlocked, accounts: ["ACCOUNT"],
                                xcodeRunning: false, team: Fixtures.team, udid: Fixtures.udid,
                                profile: hoursLeft.map { Fixtures.profile(expiresIn: $0, now: now) }, head: old,
                                phone: .reachable(installed: hoursLeft != nil, running: false), builds: [old, new])
        change(&snapshot)
        let decision = Planner.next(snapshot, intent: snapshot.state.phone.wanted ? .auto : .install)
        return StatusReport(snapshot: snapshot, decision: decision, teamName: "Someone (Personal Team)")
    }

    private func entries(_ report: StatusReport, working: Stage? = nil) -> [MenuEntry] {
        MenuModel.entries(report, working: working, loginItem: true, devices: [Device(udid: Fixtures.udid, name: "我的 iPhone", model: "iPhone 16 Pro Max")], timeZone: utc)
    }

    private func titles(_ entries: [MenuEntry]) -> [String] { entries.map(\.title) }

    private func actions(_ entries: [MenuEntry]) -> [MenuAction] {
        entries.compactMap { if case .action(let action) = $0.kind { return action } else { return nil } }
    }

    func testAnInstalledAppShowsItsTimeLeftVersionAndTheTwoActions() {
        let list = entries(report())
        XCTAssertEqual(list[0].title, "签名还剩 5 天 3 小时（1月20日 11:00 到期）")
        XCTAssertEqual(list[1].title, "手机上的版本：aaaaaaa · 已是最新")
        XCTAssertEqual(list[2].title, "Xcode 账号：已登录（Someone (Personal Team)）")
        XCTAssertTrue(actions(list).contains(.run(.renew)))
        XCTAssertTrue(actions(list).contains(.run(.update)))
        XCTAssertFalse(actions(list).contains(.run(.install)))
        XCTAssertFalse(list.contains { $0.kind == .warning })
        XCTAssertEqual(MenuModel.icon(report(), working: nil), .normal)
    }

    func testBeforeTheFirstInstallThereIsOneActionForIt() {
        let list = entries(report(hoursLeft: nil))
        XCTAssertEqual(list[0].title, "还没有安装到 iPhone")
        XCTAssertEqual(list[1].title, "最新版本：aaaaaaa")
        XCTAssertTrue(actions(list).contains(.run(.install)))
        XCTAssertFalse(actions(list).contains(.run(.renew)))
        XCTAssertEqual(MenuModel.icon(report(hoursLeft: nil), working: nil), .normal)
    }

    func testANewCommitAndABrokenOneAreToldApart() {
        XCTAssertEqual(entries(report { $0.head = self.new })[1].title, "手机上的版本：aaaaaaa · 有新版本 bbbbbbb")
        let broken = report { $0.head = self.new; $0.state.badCommit = self.new }
        XCTAssertEqual(entries(broken)[1].title, "手机上的版本：aaaaaaa · 新版本 bbbbbbb 编译不过")
        XCTAssertTrue(entries(broken).contains { $0.kind == .warning && $0.title.contains("编译不过") })
    }

    func testWhileAPassWorksItsStageLeadsAndOnlyCancelIsOffered() {
        let list = entries(report(), working: .building)
        XCTAssertEqual(list[0].title, "正在编译（要几分钟）…")
        XCTAssertEqual(actions(list).filter { [.run(.renew), .run(.update), .run(.install)].contains($0) }, [])
        XCTAssertTrue(actions(list).contains(.cancel))
        XCTAssertEqual(list.first { $0.kind == .action(.export) }?.enabled, false)
        XCTAssertEqual(MenuModel.icon(report(), working: .building), .working)
    }

    func testAnEmptiedAccountListOffersToQuitXcode() {
        let emptied = report(hoursLeft: 50) { $0.accounts = []; $0.xcodeRunning = true }
        let list = entries(emptied)
        XCTAssertTrue(titles(list).contains("Xcode 账号：列表被清空，续签时自动恢复"))
        XCTAssertTrue(list.contains { $0.kind == .warning && $0.title.contains("退出 Xcode") })
        XCTAssertTrue(actions(list).contains(.quitXcode))
        XCTAssertEqual(MenuModel.icon(emptied, working: nil), .attention)
        // Nothing to restore from: the user has to sign in.
        let gone = report(hoursLeft: 50) { $0.accounts = []; $0.state.account.remembered = nil; $0.state.account.trouble = .accountMissing }
        XCTAssertTrue(titles(entries(gone)).contains("Xcode 账号：未登录"))
        XCTAssertTrue(actions(entries(gone)).contains(.openXcode))
    }

    func testAnExpiredSignatureSaysSoAndAsksForAttention() {
        let expired = report(hoursLeft: -5) { $0.session = FakeSession.locked }
        XCTAssertEqual(entries(expired)[0].title, "签名已过期（1月15日 03:00），App 打不开了")
        XCTAssertEqual(MenuModel.icon(expired, working: nil), .attention)
    }

    func testTogglesAndTheDeviceChoiceShowTheConfig() {
        let list = entries(report { $0.config.autoUpdate = false; $0.config.deviceUDID = Fixtures.udid })
        XCTAssertTrue(list.contains(MenuEntry("自动续签", .toggle(.toggleAutoRenew, on: true))))
        XCTAssertTrue(list.contains(MenuEntry("自动更新", .toggle(.toggleAutoUpdate, on: false))))
        XCTAssertTrue(list.contains(MenuEntry("登录时启动", .toggle(.toggleLogin, on: true))))
        guard case .submenu(let choices)? = list.first(where: { $0.title == "选择设备" })?.kind else { return XCTFail("no device menu") }
        XCTAssertEqual(choices, [MenuEntry("自动（只配对了一台时）", .toggle(.chooseDevice(nil), on: false)),
                                 MenuEntry("我的 iPhone（iPhone 16 Pro Max）", .toggle(.chooseDevice(Fixtures.udid), on: true))])
    }

    func testTheLastRunIsShownWithItsTimeAndCutToFit() {
        let long = String(repeating: "很长的一句话", count: 20)
        let list = entries(report { $0.state.last = SignerState.LastRun(at: self.now.addingTimeInterval(-3600), text: long, failed: true) })
        guard let line = list.first(where: { $0.title.hasPrefix("上次：") }) else { return XCTFail("no last-run line") }
        XCTAssertTrue(line.title.hasSuffix("…（今天 07:00）"))
        XCTAssertLessThan(line.title.count, 70)
    }

    func testDurationsAndDatesReadNaturally() {
        XCTAssertEqual(Texts.duration(hours: 0.4), "不到 1 小时")
        XCTAssertEqual(Texts.duration(hours: 7.9), "7 小时")
        XCTAssertEqual(Texts.duration(hours: 48), "2 天")
        XCTAssertEqual(Texts.duration(hours: 167.5), "6 天 23 小时")
        XCTAssertEqual(Texts.recent(now.addingTimeInterval(-26 * 3600), now: now, timeZone: utc), "昨天 06:00")
        XCTAssertEqual(Texts.recent(now.addingTimeInterval(-80 * 3600), now: now, timeZone: utc), "1月12日 00:00")
        XCTAssertEqual(Wait.held(step: "profile", until: now.addingTimeInterval(3600)).text(now: now, timeZone: utc), "申请签名刚试过，今天 09:00 后自动再试")
    }
}
