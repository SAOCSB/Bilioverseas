import Foundation
import UserNotifications
import BiliSignerCore

/// Shows the engine's notices as notifications: through the notification centre when the program runs from an app
/// bundle and the user allows it, else through `osascript` (no button then; the text says what to do).
///
/// Every method may be called from any thread; the notification centre calls back on threads of its own.
final class Notifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private let runner: CommandRunning
    private let log: SignerLog
    /// Runs on the main thread when the user clicks a notification, or its button.
    private let onAction: @MainActor (Notice.Action) -> Void
    /// nil when there is none to be had: see `notificationCenter(marker:log:)`.
    private let center: UNUserNotificationCenter?
    private let scripts = DispatchQueue(label: "bilisigner.notify")

    /// `marker`: a file in the data folder that is there only while the notification centre is being asked for.
    init(runner: CommandRunning, log: SignerLog, marker: URL, onAction: @escaping @MainActor (Notice.Action) -> Void) {
        self.runner = runner
        self.log = log
        self.onAction = onAction
        center = Self.notificationCenter(marker: marker, log: log)
        super.init()
    }

    /// The notification centre of an app bundle. A bare executable has none, and asking for it raises an exception
    /// that cannot be caught and ends the program; should the same ever happen in the bundle, launchd would start
    /// the app again only for it to end the same way. So the attempt leaves a file behind for as long as it lasts:
    /// one found at launch, less than a day old, means the last attempt ended the program, and it is not made again
    /// that day.
    private static func notificationCenter(marker: URL, log: SignerLog) -> UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else {
            log.write("not running from an app bundle: notifications go through osascript")
            return nil
        }
        let manager = FileManager.default
        if let left = (try? manager.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(left) < 24 * 3600 {
            log.write("the last launch ended while asking for the notification centre: notifications go through osascript for now")
            return nil
        }
        try? Data().write(to: marker)
        let center = UNUserNotificationCenter.current()
        try? manager.removeItem(at: marker)
        return center
    }

    /// Once, at launch: the buttons notifications may carry, and the question whether the app may show any (the
    /// system asks the user the first time only).
    func start() {
        guard let center else { return }
        center.delegate = self
        let open = UNNotificationAction(identifier: Notice.Action.openXcode.rawValue, title: "打开 Xcode", options: [])
        let quit = UNNotificationAction(identifier: Notice.Action.quitXcode.rawValue, title: "退出 Xcode", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Notice.Action.openXcode.rawValue, actions: [open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: Notice.Action.quitXcode.rawValue, actions: [quit], intentIdentifiers: [], options: []),
        ])
        center.requestAuthorization(options: [.alert]) { [log] granted, error in
            if let error {
                log.write("notifications: asking for permission failed (\(error.localizedDescription)): using osascript")
            } else if !granted {
                log.write("notifications are not allowed for the app: using osascript")
            }
        }
    }

    /// A later notice of the same kind takes the place of the earlier one.
    func post(_ notice: Notice) {
        guard let center else {
            postWithScript(notice)
            return
        }
        center.getNotificationSettings { [self] settings in
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                postWithScript(notice)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.userInfo = [Self.actionKey: notice.action.rawValue]
            if notice.action != .none { content.categoryIdentifier = notice.action.rawValue }
            center.add(UNNotificationRequest(identifier: notice.kind, content: content, trigger: nil)) { [self] error in
                guard let error else { return }
                log.write("notifications: could not show one (\(error.localizedDescription)): using osascript")
                postWithScript(notice)
            }
        }
    }

    private static let actionKey = "action"

    // MARK: The notification centre's questions

    /// Also while the app counts as being in front (its menu is open, an alert is up).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    /// The button, or a click on the notification itself: both do what the notice offers.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier,
              let name = response.notification.request.content.userInfo[Self.actionKey] as? String,
              let action = Notice.Action(rawValue: name), action != .none else { return }
        let perform = onAction
        DispatchQueue.main.async { perform(action) }
    }

    // MARK: Without the notification centre

    private func postWithScript(_ notice: Notice) {
        let script = Self.script(title: notice.title, body: notice.body)
        scripts.async { [runner, log] in
            let shown = runner.run(Command("/usr/bin/osascript", ["-e", script], timeout: 20))
            if !shown.succeeded {
                log.write("could not show a notification with osascript: " + FailureReader.firstError(in: shown.output))
            }
        }
    }

    static func script(title: String, body: String) -> String {
        "display notification \"\(quoted(body))\" with title \"\(quoted(title))\""
    }

    /// The text as it goes between the double quotes of an AppleScript string, on one line.
    static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .components(separatedBy: .newlines).joined(separator: " ")
    }
}
