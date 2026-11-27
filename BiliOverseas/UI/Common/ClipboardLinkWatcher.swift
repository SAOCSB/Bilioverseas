import SwiftUI
import UIKit

/// 「识别剪贴板里的链接」: when the app becomes active with a Bilibili link on the clipboard, asks whether to open it.
/// - The clipboard's text is read only once the system says it holds a link (`detectedPatterns`, which shows nothing).
///   The read itself can bring up iOS's own paste question, as it does in the official app; 「从其他 App 粘贴 → 允许」
///   in the system settings of this app turns that off.
/// - A link is asked about once: not again after an answer, while it stays on the clipboard, or at the next launch.
///   Until it is answered it stays to be asked about: an alert that went down with the player under it comes back.
/// - Only after the app was really left (or at launch): the share sheet, Control Center or iOS's paste question
///   coming and going over the app are no reason to look. So what was copied inside the app (复制链接, a selection,
///   the share sheet's 拷贝) is not offered back, and neither is what another app copied next to this one in
///   Split View on iPad.
@MainActor
final class ClipboardLinkWatcher {
    static let shared = ClipboardLinkWatcher()

    /// A link found on the clipboard that the user has not answered about yet.
    private struct Pending {
        let target: BiliLinkTarget
        let text: String
        let key: String
        /// The clipboard's `changeCount` it was found at.
        let count: Int
    }

    /// The clipboard's `changeCount` as last settled here, or as it stood when the app was last left. Kept across
    /// launches, so a link copied inside the app is not offered back the next time the app is opened either. The
    /// count starts over when the phone restarts: one kept from before a restart is not trusted (`init`).
    private var seenChangeCount: Int {
        didSet {
            if seenChangeCount != oldValue { UserDefaults.standard.set(seenChangeCount, forKey: Self.seenKey) }
        }
    }
    /// The app has been in the background since the last look (true at launch).
    private var wasAway = true
    private var started = false
    private var isChecking = false
    private var pending: Pending?
    /// The question, while it is on screen.
    private weak var alert: UIAlertController?
    /// Puts the question up, now or once what is in its way has gone (`askWhenPossible`).
    private var asking: Task<Void, Never>?
    private var askingRound = 0
    private var activeSince = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private static let askedKey = "clipboardLink.lastAsked"
    private static let seenKey = "clipboardLink.seenChangeCount"
    private static let bootKey = "clipboardLink.bootSession"

    private init() {
        let defaults = UserDefaults.standard
        // A count kept from before the phone restarted says nothing about the clipboard now.
        let session = Self.bootSession()
        let known = defaults.string(forKey: Self.bootKey)
        let restarted = session != nil && known != nil && session != known
        seenChangeCount = restarted ? -1 : (defaults.object(forKey: Self.seenKey) as? Int ?? -1)
        if let session, session != known { defaults.set(session, forKey: Self.bootKey) }
        if restarted { defaults.removeObject(forKey: Self.seenKey) }
        observe(UIPasteboard.changedNotification) { $0.clipboardChanged() }
        // The app's own notifications, not the root view's `scenePhase`: SwiftUI does not tell a view about that
        // while a fullscreen player covers it, and the question belongs over the player too.
        observe(UIApplication.didEnterBackgroundNotification) { $0.wentToBackground() }
        observe(UIApplication.didBecomeActiveNotification) { $0.becameActive() }
    }

    /// What tells one start of the phone from the next: the system's ID for the time since it was last switched
    /// on (unlike the boot time, it does not move when the clock is set or the phone has slept). nil if it cannot be
    /// read; the kept count is trusted then.
    private static func bootSession() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let session = String(cString: buffer)
        return session.isEmpty ? nil : session
    }

    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (ClipboardLinkWatcher) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                handler(self)
            }
        })
    }

    /// Once the root view can open pages (`DeepLinkCenter.attach`): the look at launch.
    func start() {
        guard !started else { return }
        started = true
        if UIApplication.shared.applicationState == .active { becameActive() }
    }

    /// The clipboard changed with the app in front: the app's own copy.
    private func clipboardChanged() {
        // On the way back in, iOS catches up with what another app copied: that is for the look at becoming active.
        guard started, !wasAway, UIApplication.shared.applicationState == .active else { return }
        if Date().timeIntervalSince(activeSince) < 1 {
            // Too soon after coming back to be a copy made here: the same catching up, arriving a moment late.
            wasAway = true
            becameActive()
            return
        }
        // Whatever was waiting for an answer is no longer on the clipboard.
        dropPending()
        seenChangeCount = UIPasteboard.general.changeCount
    }

    private func wentToBackground() {
        wasAway = true
        stopAsking()
        // What is on the clipboard now was put there with the app in front. (A link still unanswered stays unseen,
        // so that it is asked about again, also by an app that was closed meanwhile.)
        if !isChecking && pending == nil { seenChangeCount = UIPasteboard.general.changeCount }
    }

    private func becameActive() {
        guard started else { return }
        let pasteboard = UIPasteboard.general
        if let waiting = pending {
            if pasteboard.changeCount == waiting.count, AppSettings.shared.general.asksToOpenClipboardLinks {
                // Still the link that was found: asked (again, if the alert went down with what it stood on).
                wasAway = false
                activeSince = Date()
                askWhenPossible()
                return
            }
            dropPending()
        }
        guard wasAway else { return }
        wasAway = false
        activeSince = Date()
        // Not during the CI self test: the question would sit over the pages it drives.
        guard AppSettings.shared.general.asksToOpenClipboardLinks, !SmokeTest.isEnabled, !isChecking else { return }
        let count = pasteboard.changeCount
        guard count != seenChangeCount else { return }
        guard pasteboard.hasStrings || pasteboard.hasURLs else {
            seenChangeCount = count
            return
        }
        isChecking = true
        Task {
            defer { isChecking = false }
            let found = (try? await pasteboard.detectedPatterns(for: [\.probableWebURL, \.links])) ?? []
            // Left again meanwhile: looked at when the app is back.
            guard UIApplication.shared.applicationState == .active else {
                wasAway = true
                return
            }
            guard !found.isEmpty, let text = pasteboard.string ?? pasteboard.url?.absoluteString,
                  let target = ClipboardLink.target(in: text) else {
                seenChangeCount = count
                return
            }
            let key = ClipboardLink.key(of: target)
            guard UserDefaults.standard.string(forKey: Self.askedKey) != key else {
                seenChangeCount = count
                return
            }
            // Counted as seen only once it is answered.
            pending = Pending(target: target, text: text, key: key, count: count)
            askWhenPossible()
        }
    }

    /// Puts the question up as soon as there is something to put it on: at once as a rule, else when the sheet or the
    /// other alert in its way has gone; and again if it went down unanswered with the player it stood on.
    private func askWhenPossible() {
        guard asking == nil else { return }
        askingRound += 1
        let round = askingRound
        asking = Task { [weak self] in
            var refusals = 0
            while let self, self.askingRound == round, let waiting = self.pending, refusals < 600 {
                guard AppSettings.shared.general.asksToOpenClipboardLinks else {
                    self.dropPending()
                    break
                }
                if UIApplication.shared.applicationState == .active, self.alert?.presentingViewController == nil,
                   !self.present(waiting) {
                    refusals += 1
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if let self, self.askingRound == round { self.asking = nil }
        }
    }

    private func stopAsking() {
        askingRound += 1
        asking?.cancel()
        asking = nil
    }

    /// The page itself, or a fullscreen player (which gives way to the page that is opened). Over a sheet or a cover
    /// (an image viewer, the comment box, the share sheet) the page opened would stay hidden beneath it, and one alert
    /// cannot stand on another: the question waits until that has gone.
    private static func canCarryQuestion(_ top: UIViewController) -> Bool {
        // (A sheet on its way out is still presented by what is under it: not yet.)
        guard !top.isBeingPresented, !top.isBeingDismissed, top.presentedViewController == nil else { return false }
        return top === PlayerFullscreenPresenter.keyWindow()?.rootViewController || top is PlayerFullscreenHostingController
    }

    /// false: nothing to put the question on right now.
    private func present(_ waiting: Pending) -> Bool {
        guard let top = PlayerFullscreenPresenter.topViewController(), Self.canCarryQuestion(top) else { return false }
        let alert = UIAlertController(title: "打开剪贴板中的链接？", message: ClipboardLink.message(for: waiting.target, text: waiting.text),
                                      preferredStyle: .alert)
        alert.view.tintColor = UIColor(Color.biliPink)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in self?.answered(waiting) })
        let open = UIAlertAction(title: "打开", style: .default) { [weak self] _ in
            self?.answered(waiting)
            Task { @MainActor in
                // A short link is looked up first: b23.tv redirects to the page it stands for.
                DeepLinkCenter.shared.open(await BiliLinkResolver.resolve(text: waiting.text) ?? waiting.target)
            }
        }
        alert.addAction(open)
        alert.preferredAction = open
        top.present(alert, animated: true)
        self.alert = alert
        return true
    }

    private func answered(_ waiting: Pending) {
        UserDefaults.standard.set(waiting.key, forKey: Self.askedKey)
        seenChangeCount = waiting.count
        if pending?.key == waiting.key { pending = nil }
        alert = nil
    }

    /// The link waiting for an answer is no longer what the clipboard holds, or the question was turned off.
    private func dropPending() {
        stopAsking()
        pending = nil
        alert?.dismiss(animated: true)
        alert = nil
    }
}
