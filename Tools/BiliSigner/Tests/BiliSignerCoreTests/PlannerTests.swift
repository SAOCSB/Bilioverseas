import XCTest
@testable import BiliSignerCore

final class PlannerTests: XCTestCase {
    private let now = Fixtures.now
    private let old = String(repeating: "a", count: 40)
    private let new = String(repeating: "b", count: 40)

    /// The app is on the phone with `hoursLeft` to go, signed with the profile at hand; nothing new on the branch; the
    /// user is at the unlocked Mac.
    private func snapshot(hoursLeft: Double = 120, _ change: (inout Snapshot) -> Void = { _ in }) -> Snapshot {
        var config = SignerConfig()
        config.bundleID = Fixtures.bundleID
        var state = SignerState()
        state.phone.wanted = true
        state.phone.commit = old
        state.phone.expiry = now.addingTimeInterval(hoursLeft * 3600)
        state.phone.udid = Fixtures.udid
        state.phone.bundleID = Fixtures.bundleID
        state.account.remembered = XcodeAccounts.encode(XcodeAccounts.lists(for: ["ACCOUNT"]))
        var made = Snapshot(now: now, config: config, state: state, session: FakeSession.unlocked, accounts: ["ACCOUNT"],
                            xcodeRunning: false, team: Fixtures.team, udid: Fixtures.udid,
                            profile: hoursLeft > 0 ? Fixtures.profile(expiresIn: hoursLeft, now: now) : nil,
                            head: old, phone: .unknown, builds: [old])
        change(&made)
        return made
    }

    private func fresh() -> ProvisioningProfile { Fixtures.profile(expiresIn: 168, now: now) }

    func testABuildThatCannotBeHadDoesNotKeepTheRenewalWaiting() {
        // A newer commit is on the branch, its build just failed for a reason other than the code, and the copy on
        // the phone is running out: that copy is renewed, which needs no build.
        let held = snapshot(hoursLeft: 50) {
            $0.head = self.new
            $0.profile = self.fresh()
            $0.state.holds["build:" + self.new] = self.now.addingTimeInterval(3600)
            $0.phone = .reachable(installed: true, running: false)
        }
        XCTAssertEqual(Planner.next(held, intent: .auto), .step(.install(old)))
        // In the very pass in which the build failed, too.
        var record = PassRecord()
        record.buildFailed = [new]
        let failed = snapshot(hoursLeft: 50) {
            $0.head = self.new
            $0.profile = self.fresh()
            $0.phone = .reachable(installed: true, running: false)
        }
        XCTAssertEqual(Planner.next(failed, intent: .auto, record: record), .step(.install(old)))
        // With days left the update simply waits for its build.
        let early = snapshot(hoursLeft: 120) {
            $0.head = self.new
            $0.state.holds["build:" + self.new] = self.now.addingTimeInterval(3600)
        }
        guard case .done(need: .update, waits: let waits) = Planner.next(early, intent: .auto),
              case .held(step: "build", until: _)? = waits.first else { return XCTFail("expected the update to wait for its build") }
    }

    func testNothingIsDueWithDaysLeftAndNoNewCommit() {
        XCTAssertEqual(Planner.next(snapshot(), intent: .auto), .done(need: .nothing, waits: []))
    }

    func testNothingHappensByItselfUntilTheUserAskedForTheApp() {
        let s = snapshot(hoursLeft: 2) { $0.state.phone.wanted = false; $0.head = self.new }
        XCTAssertEqual(Planner.next(s, intent: .auto), .done(need: .nothing, waits: []))
        // Not even a complaint about a missing team.
        XCTAssertEqual(Planner.next(snapshot { $0.state.phone.wanted = false; $0.team = nil }, intent: .auto), .done(need: .nothing, waits: []))
    }

    func testRenewalAsksForAProfileWhenTheUserIsThere() {
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 95), intent: .auto), .step(.profile(registering: false)))
        // Not yet due at 97 hours.
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 97), intent: .auto), .done(need: .nothing, waits: []))
        // Switched off: left alone, even expired.
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 5) { $0.config.autoRenew = false }, intent: .auto), .done(need: .nothing, waits: []))
    }

    func testRenewalWaitsWhileTheMacIsLockedOrNobodyIsThere() {
        let locked = snapshot(hoursLeft: 50) { $0.session = FakeSession.locked }
        XCTAssertEqual(Planner.next(locked, intent: .auto), .done(need: .renew, waits: [.macLocked]))
        let away = snapshot(hoursLeft: 50) { $0.session = SessionState(locked: false, idleSeconds: 2000, protectedDataAvailable: true) }
        XCTAssertEqual(Planner.next(away, intent: .auto), .done(need: .renew, waits: [.macLocked]))
        // The same idle Mac, asked by a person: goes ahead. A locked one never does.
        XCTAssertEqual(Planner.next(away, intent: .renew), .step(.profile(registering: false)))
        XCTAssertEqual(Planner.next(locked, intent: .renew), .done(need: .renew, waits: [.macLocked]))
    }

    func testWhileWaitingForTheUnlockTheBuildIsMadeAhead() {
        let locked = snapshot(hoursLeft: 50) { $0.session = FakeSession.locked; $0.builds = [] }
        XCTAssertEqual(Planner.next(locked, intent: .auto), .step(.build(old)))
    }

    func testAFreshProfileIsInstalledWhenThePhoneAllows() {
        let ready = snapshot(hoursLeft: 50) { $0.profile = self.fresh() }
        XCTAssertEqual(Planner.next(ready, intent: .auto), .step(.askPhone))
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.profile = self.fresh(); $0.phone = .reachable(installed: true, running: false) },
                                    intent: .auto), .step(.install(old)))
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.profile = self.fresh(); $0.phone = .unreachable }, intent: .auto),
                       .done(need: .renew, waits: [.phoneUnreachable]))
    }

    func testAnOpenAppIsNotClosedUnlessTimeIsRunningOut() {
        let inUse = snapshot(hoursLeft: 50) { $0.profile = self.fresh(); $0.phone = .reachable(installed: true, running: true) }
        XCTAssertEqual(Planner.next(inUse, intent: .auto), .done(need: .renew, waits: [.appInUse]))
        let urgent = snapshot(hoursLeft: 10) { $0.profile = self.fresh(); $0.phone = .reachable(installed: true, running: true) }
        XCTAssertEqual(Planner.next(urgent, intent: .auto), .step(.install(old)))
        // Asked for by the user: now.
        XCTAssertEqual(Planner.next(inUse, intent: .update), .step(.install(old)))
    }

    func testANewCommitIsBuiltAndInstalledWithTheProfileAtHand() {
        let update = snapshot { $0.head = self.new }
        XCTAssertEqual(Planner.next(update, intent: .auto), .step(.build(new)))
        let built = snapshot { $0.head = self.new; $0.builds = [self.old, self.new] }
        XCTAssertEqual(Planner.next(built, intent: .auto), .step(.askPhone))
        XCTAssertEqual(Planner.next(snapshot { $0.head = self.new; $0.builds = [self.old, self.new]; $0.phone = .reachable(installed: true, running: false) },
                                    intent: .auto), .step(.install(new)))
        // Switched off: only on request.
        let off = snapshot { $0.head = self.new; $0.config.autoUpdate = false }
        XCTAssertEqual(Planner.next(off, intent: .auto), .done(need: .nothing, waits: []))
        XCTAssertEqual(Planner.next(off, intent: .update), .step(.build(new)))
    }

    func testAnUpdateDoesNotWaitForARenewalThatNeedsTheUnlock() {
        // 50 hours left (renewal due), the Mac locked, a new commit: it goes in with the profile there is.
        var s = snapshot(hoursLeft: 50) { $0.head = self.new; $0.session = FakeSession.locked; $0.builds = [self.old, self.new]
                                          $0.phone = .reachable(installed: true, running: false) }
        XCTAssertEqual(Planner.next(s, intent: .auto), .step(.install(new)))
        // Installed: what remains is the renewal, waiting for the unlock.
        s.state.phone.commit = new
        XCTAssertEqual(Planner.next(s, intent: .auto), .done(need: .renew, waits: [.macLocked]))
    }

    func testACommitThatDoesNotCompileIsLeftAloneAndTheOldOneStillRenewed() {
        let bad = snapshot { $0.head = self.new; $0.state.badCommit = self.new }
        XCTAssertEqual(Planner.next(bad, intent: .auto), .done(need: .nothing, waits: [.badCommit(new)]))
        let badAndDue = snapshot(hoursLeft: 50) { $0.head = self.new; $0.state.badCommit = self.new }
        XCTAssertEqual(Planner.next(badAndDue, intent: .auto), .step(.profile(registering: false)))
        // Asked again by the user it is tried again; having failed in this pass, it stops there.
        XCTAssertEqual(Planner.next(bad, intent: .update), .step(.build(new)))
        var record = PassRecord()
        record.buildFailed = [new]
        XCTAssertEqual(Planner.next(bad, intent: .update, record: record), .done(need: .update, waits: [.badCommit(new)]))
    }

    func testAnEmptyAccountListIsRestoredFirstUnlessXcodeIsRunning() {
        let lost = snapshot(hoursLeft: 50) { $0.accounts = [] }
        XCTAssertEqual(Planner.next(lost, intent: .auto), .step(.restoreAccount))
        let xcodeOpen = snapshot(hoursLeft: 50) { $0.accounts = []; $0.xcodeRunning = true }
        XCTAssertEqual(Planner.next(xcodeOpen, intent: .auto), .done(need: .renew, waits: [.accountMissing(restorable: true)]))
        // Restored in this pass (the list may read empty for a moment): on to the profile.
        var record = PassRecord()
        record.restoreTried = true
        XCTAssertEqual(Planner.next(lost, intent: .auto, record: record), .step(.profile(registering: false)))
        // A restore that did not hold is not repeated: the profile step decides, and after it failed, the user is asked.
        let failed = snapshot(hoursLeft: 50) { $0.accounts = []; $0.state.account.restoreFailed = true }
        XCTAssertEqual(Planner.next(failed, intent: .auto), .step(.profile(registering: false)))
        let asked = snapshot(hoursLeft: 50) { $0.accounts = []; $0.state.account.restoreFailed = true; $0.state.account.trouble = .accountMissing }
        XCTAssertEqual(Planner.next(asked, intent: .auto), .done(need: .renew, waits: [.accountMissing(restorable: false)]))
        // Locked: nothing is restored either.
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.accounts = []; $0.session = FakeSession.locked }, intent: .auto),
                       .done(need: .renew, waits: [.macLocked]))
    }

    func testAfterAnAccountFailureNothingIsRetriedUnattended() {
        let trouble = snapshot(hoursLeft: 50) { $0.state.account.trouble = .accountSession }
        XCTAssertEqual(Planner.next(trouble, intent: .auto), .done(need: .renew, waits: [.accountTrouble(.accountSession)]))
        XCTAssertEqual(Planner.next(trouble, intent: .renew), .step(.profile(registering: false)))
    }

    func testAHeldStepWaitsUnlessAsked() {
        let until = now.addingTimeInterval(3600)
        let held = snapshot(hoursLeft: 50) { $0.state.holds["profile"] = until }
        XCTAssertEqual(Planner.next(held, intent: .auto), .done(need: .renew, waits: [.held(step: "profile", until: until)]))
        XCTAssertEqual(Planner.next(held, intent: .renew), .step(.profile(registering: false)))
        // A hold that has passed no longer counts.
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.state.holds["profile"] = self.now.addingTimeInterval(-1) }, intent: .auto),
                       .step(.profile(registering: false)))
        let installHeld = snapshot(hoursLeft: 50) { $0.profile = self.fresh(); $0.state.holds["install"] = until }
        XCTAssertEqual(Planner.next(installHeld, intent: .auto), .done(need: .renew, waits: [.held(step: "install", until: until)]))
    }

    func testAProfileStepIsNotRepeatedInOnePass() {
        var record = PassRecord()
        record.profileTried = true
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50), intent: .auto, record: record), .done(need: .renew, waits: []))
    }

    func testAPhoneMissingFromTheProfileIsRegisteredWhenItIsConnected() {
        var record = PassRecord()
        record.profileTried = true
        record.needsRegistration = true
        // The profile that came back does not list the phone, so none is usable.
        let s = snapshot(hoursLeft: 50) { $0.profile = nil }
        XCTAssertEqual(Planner.next(s, intent: .auto, record: record), .step(.askPhone))
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.profile = nil; $0.phone = .unreachable }, intent: .auto, record: record),
                       .done(need: .renew, waits: [.phoneUnreachable]))
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.profile = nil; $0.phone = .reachable(installed: true, running: false) },
                                    intent: .auto, record: record), .step(.profile(registering: true)))
        record.registrationTried = true
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 50) { $0.profile = nil; $0.phone = .reachable(installed: true, running: false) },
                                    intent: .auto, record: record), .done(need: .renew, waits: []))
    }

    func testAnAppDeletedOnThePhoneIsNotPutBackByItself() {
        let gone = snapshot(hoursLeft: 50) { $0.profile = self.fresh(); $0.phone = .reachable(installed: false, running: false) }
        XCTAssertEqual(Planner.next(gone, intent: .auto), .step(.forget))
        // The user asking for it is another matter.
        XCTAssertEqual(Planner.next(gone, intent: .install), .step(.install(old)))
    }

    func testFirstInstallOnRequest() {
        // Nothing on the phone, no profile yet, the user clicks 「安装到手机」.
        func first(_ change: @escaping (inout Snapshot) -> Void = { _ in }) -> Snapshot {
            snapshot { $0.state.phone = SignerState.Phone(); $0.profile = nil; $0.head = self.new; $0.builds = []; change(&$0) }
        }
        XCTAssertEqual(Planner.next(first(), intent: .install), .step(.profile(registering: false)))
        XCTAssertEqual(Planner.next(first { $0.profile = self.fresh() }, intent: .install), .step(.build(new)))
        XCTAssertEqual(Planner.next(first { $0.profile = self.fresh(); $0.builds = [self.new] }, intent: .install), .step(.askPhone))
        XCTAssertEqual(Planner.next(first { $0.profile = self.fresh(); $0.builds = [self.new]; $0.phone = .reachable(installed: false, running: false) },
                                    intent: .install), .step(.install(new)))
        // Locked: says so, and makes the build meanwhile.
        XCTAssertEqual(Planner.next(first { $0.session = FakeSession.locked }, intent: .install), .step(.build(new)))
        XCTAssertEqual(Planner.next(first { $0.session = FakeSession.locked; $0.builds = [self.new] }, intent: .install),
                       .done(need: .install, waits: [.macLocked]))
    }

    func testAnInstallThatCouldNotFinishIsCarriedOnUnattended() {
        // Wanted, nothing on the phone yet (the click came while the phone was away).
        let pending = snapshot { $0.state.phone = SignerState.Phone(); $0.state.phone.wanted = true
                                 $0.profile = self.fresh(); $0.builds = [self.old]; $0.phone = .reachable(installed: false, running: false) }
        XCTAssertEqual(Planner.next(pending, intent: .auto), .step(.install(old)))
    }

    func testRenewNowDoesNothingWhenTheSignatureIsADayOld() {
        let young = snapshot(hoursLeft: 160)
        XCTAssertEqual(Planner.next(young, intent: .renew), .done(need: .nothing, waits: []))
        // Three days in, it asks Apple again.
        XCTAssertEqual(Planner.next(snapshot(hoursLeft: 100), intent: .renew), .step(.profile(registering: false)))
    }

    func testAFailedInstallIsNotRepeatedInOnePass() {
        var record = PassRecord()
        record.installTried = true
        let s = snapshot(hoursLeft: 50) { $0.profile = self.fresh(); $0.phone = .reachable(installed: true, running: false) }
        XCTAssertEqual(Planner.next(s, intent: .auto, record: record), .done(need: .renew, waits: []))
    }

    func testWithoutATeamOrAPhoneItSaysWhatIsMissing() {
        XCTAssertEqual(Planner.next(snapshot { $0.team = nil }, intent: .install), .done(need: .install, waits: [.noTeam]))
        XCTAssertEqual(Planner.next(snapshot { $0.udid = nil }, intent: .renew), .done(need: .renew, waits: [.noPhone]))
    }

    func testARecordForAnotherPhoneOrBundleIDDoesNotCount() {
        // The phone was replaced: what was installed on the old one says nothing about this one.
        let other = snapshot(hoursLeft: 120) { $0.udid = "00008150-NEWPHONE"; $0.profile = self.fresh(); $0.phone = .reachable(installed: false, running: false) }
        XCTAssertEqual(Planner.next(other, intent: .auto), .step(.install(old)))
    }

    func testExpiredAndBlockedStaysDue() {
        let expired = snapshot(hoursLeft: -30) { $0.session = FakeSession.locked }
        XCTAssertEqual(Planner.next(expired, intent: .auto), .done(need: .renew, waits: [.macLocked]))
    }
}
