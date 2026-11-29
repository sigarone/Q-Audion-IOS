import Foundation
import UserNotifications

/// What the notification center offers to the wipe: the banners on the screen and the ones still scheduled.
protocol NotificationWipeTarget {
    func removeEveryDelivered()
    func removeEveryPending()
}

extension UNUserNotificationCenter: NotificationWipeTarget {
    func removeEveryDelivered() { removeAllDeliveredNotifications() }
    func removeEveryPending() { removeAllPendingNotificationRequests() }
}

/// What the app shows or offers outside its own screens about the account that leaves (logout, account reset, remote wipe): the
/// delivered and the scheduled notifications, the interactions donated to the system, and the read-aloud cache of the opt-in Siri
/// messaging in the app group. Nothing of it may outlive the account until the next foreground pass.
enum NotificationWipe {
    static func wipeAll(
        center: NotificationWipeTarget = UNUserNotificationCenter.current(),
        deleteDonations: () -> Void = { NotifyDonations.deleteAll() },
        emptySiriCache: () -> Void = { SiriMessageBridgeStore.shared.replaceRecentMessages([]) }
    ) {
        center.removeEveryDelivered()
        center.removeEveryPending()
        deleteDonations()
        emptySiriCache()
    }
}
