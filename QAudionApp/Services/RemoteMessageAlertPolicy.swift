import Foundation
import UserNotifications

/// A server-pushed generic message alert (title and body come from the app's own strings through loc-keys) is shown
/// while the app has no live connection. Once the app is running again it posts its own banner with the real sender
/// and text, so the generic one must go first or the user sees the same message twice. The decision is a pure
/// function over the delivered notifications so it can be tested without a notification center.
enum RemoteMessageAlertPolicy {

    /// Thread identifier the server stamps on the generic message alert (the app's own local banners use the
    /// category as their thread, so the two never share a group).
    static let remoteThreadIdentifier = "messages"

    /// Category of every message alert, remote or local.
    static let messageCategory = "QAUDION_MESSAGE_DELIVERED"

    struct Delivered: Equatable {
        let identifier: String
        let category: String
        let thread: String
        /// Rewritten by the notification extension (it carries the `qaEnriched` marker): it replaced the generic text
        /// and thread but is still the server's alert, so it goes with the generic ones.
        var enriched: Bool = false
        /// What a local banner carries in its `userInfo`: the conversation (1:1), the peer, or the group (hex).
        var conversationId: String? = nil
        var peerUserId: String? = nil
        var groupId: String? = nil
        /// The id of the message the banner is for (the client message id; for a group, the id of the stored row).
        var messageId: String? = nil
    }

    /// True for the generic alert pushed by the server.
    static func isRemoteMessageAlert(category: String, thread: String) -> Bool {
        category == messageCategory && thread == remoteThreadIdentifier
    }

    /// True for an alert the server pushed (generic, or rewritten by the notification extension) that must not be
    /// shown while the app is in front: a message reaches the open app over its socket and the app shows its own
    /// banner, so the pushed one would only repeat it. The server sends the alert for a socket that did not report
    /// the foreground yet (a reconnect, the moment before the app comes forward).
    static func isHiddenInForeground(category: String, thread: String, enriched: Bool) -> Bool {
        isRemoteMessageAlert(category: category, thread: thread) || (enriched && category == messageCategory)
    }

    /// Identifiers of the delivered notifications to remove before the app posts a local message banner or once
    /// the user has seen the messages.
    static func identifiersToRemove(from delivered: [Delivered]) -> [String] {
        delivered
            .filter { isRemoteMessageAlert(category: $0.category, thread: $0.thread)
                || ($0.enriched && $0.category == messageCategory) }
            .map(\.identifier)
    }

    /// The identifier of the notification request of a local banner for a message; nil without a message id.
    static func requestIdentifier(messageId: String) -> String? {
        messageId.isEmpty ? nil : "msg-" + messageId
    }

    /// True for a banner the app posted itself for a message (a local one: it names its conversation or group).
    static func isLocalMessageBanner(_ d: Delivered) -> Bool {
        d.category == messageCategory && d.thread != remoteThreadIdentifier && !d.enriched
            && (d.conversationId != nil || d.groupId != nil)
    }

    /// Identifiers of the delivered local message banners of the given conversations: by conversation id, by peer (a 1:1 banner has
    /// no group; the banner of a group message also carries the sender as `peerUserId`) and by group.
    static func localBannerIdentifiers(
        from delivered: [Delivered], conversationIds: Set<String> = [], peerUserIds: Set<String> = [], groupIds: Set<String> = [],
        messageIds: Set<String> = []
    ) -> [String] {
        delivered.filter { d in
            guard isLocalMessageBanner(d) else { return false }
            if let m = d.messageId, messageIds.contains(m) { return true }
            if let g = d.groupId { return groupIds.contains(g) }
            if let c = d.conversationId, conversationIds.contains(c) { return true }
            if let p = d.peerUserId, peerUserIds.contains(p) { return true }
            return false
        }.map { $0.identifier }
    }

    /// Identifiers of the delivered local message banners whose conversation has nothing left to read (`hasNothingUnread`).
    static func identifiersOfReadConversations(
        from delivered: [Delivered], hasNothingUnread: (Delivered) -> Bool
    ) -> [String] {
        delivered.filter { isLocalMessageBanner($0) && hasNothingUnread($0) }.map { $0.identifier }
    }

    /// Maps a delivered notification's content to the fields the policy looks at.
    static func delivered(identifier: String, content: UNNotificationContent) -> Delivered {
        let info = content.userInfo
        return Delivered(identifier: identifier, category: content.categoryIdentifier, thread: content.threadIdentifier,
                         enriched: info[NotificationContentBuilder.enrichedKey] as? String == "1",
                         conversationId: info["conversationId"] as? String, peerUserId: info["peerUserId"] as? String,
                         groupId: info["groupId"] as? String, messageId: info["messageId"] as? String)
    }

    /// A tap on a message alert that names neither a 1:1 conversation nor a group is the generic alert: the app
    /// opens on its chat list.
    static func isGenericTap(userInfo: [String: String]) -> Bool {
        userInfo["conversationId"] == nil && userInfo["groupId"] == nil
            && NotificationContentBuilder.conversationTarget(userInfo: userInfo) == nil
    }

    /// Moments at which the generic alert is no longer needed.
    enum Trigger: CaseIterable {
        /// The socket drain stored inbound messages (a banner may or may not follow; muted or open chats post none).
        case inboundStored
        /// The app became active, with or without a chat already open.
        case sceneActive
        /// A chat was opened.
        case chatOpened
        /// The generic alert itself was tapped.
        case alertTapped
    }
}

/// The part of the notification center the clearing needs, so tests can stand in for it.
protocol DeliveredAlertCenter {
    func deliveredAlerts() async -> [RemoteMessageAlertPolicy.Delivered]
    func removeDelivered(identifiers: [String])
    /// Removes requests that are scheduled and not delivered yet.
    func removePending(identifiers: [String])
}

extension DeliveredAlertCenter {
    func removePending(identifiers: [String]) {}
}

extension UNUserNotificationCenter: DeliveredAlertCenter {
    func deliveredAlerts() async -> [RemoteMessageAlertPolicy.Delivered] {
        await withCheckedContinuation { cont in
            getDeliveredNotifications { delivered in
                cont.resume(returning: delivered.map {
                    RemoteMessageAlertPolicy.delivered(identifier: $0.request.identifier, content: $0.request.content)
                })
            }
        }
    }

    func removeDelivered(identifiers: [String]) {
        removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func removePending(identifiers: [String]) {
        removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}

/// Removes the delivered generic message alerts from a notification center.
struct RemoteMessageAlertCleaner {
    let center: DeliveredAlertCenter

    @discardableResult
    func clear(for trigger: RemoteMessageAlertPolicy.Trigger) async -> [String] {
        let ids = RemoteMessageAlertPolicy.identifiersToRemove(from: await center.deliveredAlerts())
        if !ids.isEmpty { center.removeDelivered(identifiers: ids) }
        return ids
    }

    /// Removes the delivered local banners of these conversations (opened, read or deleted).
    @discardableResult
    func clearBanners(
        conversationIds: Set<String> = [], peerUserIds: Set<String> = [], groupIds: Set<String> = [], messageIds: Set<String> = []
    ) async -> [String] {
        let ids = RemoteMessageAlertPolicy.localBannerIdentifiers(
            from: await center.deliveredAlerts(), conversationIds: conversationIds, peerUserIds: peerUserIds, groupIds: groupIds,
            messageIds: messageIds)
        if !ids.isEmpty { center.removeDelivered(identifiers: ids) }
        // A banner that is not delivered yet (the message and its deletion came within a moment) is still a scheduled request.
        let pending = messageIds.compactMap { RemoteMessageAlertPolicy.requestIdentifier(messageId: $0) }
        if !pending.isEmpty { center.removePending(identifiers: pending) }
        return ids
    }

    /// Removes the delivered local banners of the conversations that have nothing unread. The question is asked on the main actor:
    /// the stores it reads belong to it.
    @discardableResult
    func clearBannersOfReadConversations(
        hasNothingUnread: @MainActor @escaping (RemoteMessageAlertPolicy.Delivered) -> Bool
    ) async -> [String] {
        let delivered = await center.deliveredAlerts()
        let ids = await MainActor.run {
            RemoteMessageAlertPolicy.identifiersOfReadConversations(from: delivered, hasNothingUnread: hasNothingUnread)
        }
        if !ids.isEmpty { center.removeDelivered(identifiers: ids) }
        return ids
    }
}
