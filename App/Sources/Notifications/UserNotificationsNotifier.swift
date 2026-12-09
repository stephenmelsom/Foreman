import Foundation
import UserNotifications

/// Delivers notifications through `UNUserNotificationCenter` and reports clicks through `onOpen`.
///
/// It becomes the notification center's delegate as soon as it's made (at app launch), so a click on a notification
/// that relaunches the app still reaches `onOpen`. Notifications also show while Foreman is the active app.
@MainActor
final class UserNotificationsNotifier: NSObject, FeatureNotifier, UNUserNotificationCenterDelegate {
    var onOpen: ((Int64) -> Void)? {
        didSet { deliverPendingOpen() }
    }

    private let center: UNUserNotificationCenter
    /// A click that arrived before `onOpen` was set.
    private var pendingOpen: Int64?

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
        super.init()
        center.delegate = self
    }

    func requestAuthorization() {
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(_ notification: FeatureNotification) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.subtitle = notification.subtitle
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = "feature-\(notification.featureId)"
        content.userInfo = [FeatureNotification.featureIdKey: NSNumber(value: notification.featureId)]
        let request = UNNotificationRequest(
            identifier: "\(notification.kind.rawValue)-\(notification.featureId)-\(UUID().uuidString)",
            content: content, trigger: nil)
        center.add(request) { _ in }
    }

    private func open(_ featureId: Int64) {
        if let onOpen { onOpen(featureId) } else { pendingOpen = featureId }
    }

    private func deliverPendingOpen() {
        guard let id = pendingOpen, let onOpen else { return }
        pendingOpen = nil
        onOpen(id)
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let number = response.notification.request.content.userInfo[FeatureNotification.featureIdKey] as? NSNumber
        let isClick = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let featureId = number?.int64Value
        Task { @MainActor in
            if isClick, let featureId { self.open(featureId) }
            completionHandler()
        }
    }
}
