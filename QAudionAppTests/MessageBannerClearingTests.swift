import XCTest
import UserNotifications
@testable import QAudionApp

/// The banners the app posts for a message go when the conversation is opened, read, deleted or has nothing unread, and the
/// notification state of an account goes with the account.
final class MessageBannerClearingTests: XCTestCase {

    private typealias D = RemoteMessageAlertPolicy.Delivered
    private let category = "QAUDION_MESSAGE_DELIVERED"

    private func local(_ id: String, conversation: String? = nil, peer: String? = nil, group: String? = nil,
                       message: String? = nil) -> D {
        D(identifier: id, category: category, thread: category, conversationId: conversation, peerUserId: peer, groupId: group,
          messageId: message)
    }

    /// A message that was deleted or expired takes its own banner and leaves the banners of the other messages of the conversation.
    func testOnlyTheBannerOfTheGoneMessageIsRemoved() async {
        let center = FakeCenter([
            local("first", conversation: "c1", peer: "alice", message: "m1"),
            local("second", conversation: "c1", peer: "alice", message: "m2"),
            local("group", peer: "alice", group: "g", message: "m3"),
            local("noid", conversation: "c1", peer: "alice"),
        ])
        let removed = await RemoteMessageAlertCleaner(center: center).clearBanners(messageIds: ["m1", "m3"])
        XCTAssertEqual(Set(removed), ["first", "group"])
        XCTAssertEqual(center.removed.sorted(), ["first", "group"])
    }

    /// A banner that is only scheduled (nothing delivered yet) goes with its message too.
    func testTheScheduledBannerOfAGoneMessageIsRemoved() async {
        let center = FakeCenter([])
        _ = await RemoteMessageAlertCleaner(center: center).clearBanners(messageIds: ["m1", "m2"])
        XCTAssertEqual(center.removedPending.sorted(), ["msg-m1", "msg-m2"])
        XCTAssertEqual(RemoteMessageAlertPolicy.requestIdentifier(messageId: "m1"), "msg-m1")
        XCTAssertNil(RemoteMessageAlertPolicy.requestIdentifier(messageId: ""))
    }

    func testTheMessageIdTravelsInTheBannerContent() {
        let info = AppState.messageBannerInfo(["conversationId": "c1"], messageId: "m1")
        XCTAssertEqual(info["messageId"], "m1")
        XCTAssertNil(AppState.messageBannerInfo(["conversationId": "c1"], messageId: nil)["messageId"])
        XCTAssertNil(AppState.messageBannerInfo(["conversationId": "c1"], messageId: "")["messageId"])
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.threadIdentifier = category
        content.userInfo = info
        XCTAssertEqual(RemoteMessageAlertPolicy.delivered(identifier: "x", content: content).messageId, "m1")
    }

    func testABannerIsMatchedByItsConversationItsPeerOrItsGroup() {
        let delivered = [
            local("one", conversation: "c1", peer: "alice"),
            local("two", conversation: "c2", peer: "bob"),
            local("group", peer: "alice", group: "ab12"),
        ]
        XCTAssertEqual(RemoteMessageAlertPolicy.localBannerIdentifiers(from: delivered, conversationIds: ["c1"]), ["one"])
        XCTAssertEqual(RemoteMessageAlertPolicy.localBannerIdentifiers(from: delivered, peerUserIds: ["bob"]), ["two"])
        XCTAssertEqual(RemoteMessageAlertPolicy.localBannerIdentifiers(from: delivered, groupIds: ["ab12"]), ["group"])
    }

    func testTheChatOfAPeerDoesNotRemoveTheBannersOfAGroupThatPeerWroteIn() {
        let delivered = [local("group", peer: "alice", group: "ab12")]
        XCTAssertEqual(RemoteMessageAlertPolicy.localBannerIdentifiers(from: delivered, peerUserIds: ["alice"]), [])
    }

    func testPushedAlertsAndOtherCategoriesAreNotLocalBanners() {
        let delivered = [
            D(identifier: "pushed", category: category, thread: "messages", conversationId: "c1"),
            D(identifier: "enriched", category: category, thread: "x", enriched: true, conversationId: "c1"),
            D(identifier: "call", category: "INCOMING_CALL", thread: "calls", conversationId: "c1"),
            local("bare"),
        ]
        XCTAssertEqual(RemoteMessageAlertPolicy.localBannerIdentifiers(from: delivered, conversationIds: ["c1"], peerUserIds: [""]), [])
    }

    func testTheBannersOfConversationsWithNothingUnreadAreSelected() {
        let delivered = [local("read", conversation: "c1"), local("unread", conversation: "c2"), local("group", group: "g")]
        let ids = RemoteMessageAlertPolicy.identifiersOfReadConversations(from: delivered) { $0.conversationId == "c1" }
        XCTAssertEqual(ids, ["read"])
    }

    func testTheContentOfADeliveredBannerGivesItsKeys() {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.threadIdentifier = category
        content.userInfo = ["conversationId": "c1", "peerUserId": "alice"]
        let delivered = RemoteMessageAlertPolicy.delivered(identifier: "x", content: content)
        XCTAssertEqual(delivered.conversationId, "c1")
        XCTAssertEqual(delivered.peerUserId, "alice")
        XCTAssertNil(delivered.groupId)
    }

    private final class FakeCenter: DeliveredAlertCenter {
        var alerts: [RemoteMessageAlertPolicy.Delivered]
        var removed: [String] = []
        var removedPending: [String] = []
        init(_ alerts: [RemoteMessageAlertPolicy.Delivered]) { self.alerts = alerts }
        func deliveredAlerts() async -> [RemoteMessageAlertPolicy.Delivered] { alerts }
        func removeDelivered(identifiers: [String]) { removed += identifiers }
        func removePending(identifiers: [String]) { removedPending += identifiers }
    }

    func testTheCleanerRemovesOnlyTheBannersOfTheConversation() async {
        let center = FakeCenter([local("a", conversation: "c1"), local("b", conversation: "c2")])
        let removed = await RemoteMessageAlertCleaner(center: center).clearBanners(conversationIds: ["c2"])
        XCTAssertEqual(removed, ["b"])
        XCTAssertEqual(center.removed, ["b"])
    }

    func testTheCleanerRemovesTheBannersOfReadConversationsAndNothingElse() async {
        let center = FakeCenter([local("a", conversation: "c1"), local("b", conversation: "c2")])
        let removed = await RemoteMessageAlertCleaner(center: center).clearBannersOfReadConversations { $0.conversationId == "c1" }
        XCTAssertEqual(removed, ["a"])
    }

    func testTheQuestionAboutReadConversationsIsAskedOnTheMainThread() async {
        let center = FakeCenter([local("a", conversation: "c1")])
        final class Box: @unchecked Sendable { var onMain = false }
        let box = Box()
        _ = await RemoteMessageAlertCleaner(center: center).clearBannersOfReadConversations { _ in
            box.onMain = Thread.isMainThread
            return true
        }
        XCTAssertTrue(box.onMain)
    }

    // MARK: the wipe

    private final class FakeTarget: NotificationWipeTarget {
        var delivered = 0
        var pending = 0
        func removeEveryDelivered() { delivered += 1 }
        func removeEveryPending() { pending += 1 }
    }

    func testTheWipeEmptiesTheCenterTheDonationsAndTheSiriCache() {
        let target = FakeTarget()
        var donations = 0
        var siri = 0
        NotificationWipe.wipeAll(center: target, deleteDonations: { donations += 1 }, emptySiriCache: { siri += 1 })
        XCTAssertEqual(target.delivered, 1)
        XCTAssertEqual(target.pending, 1)
        XCTAssertEqual(donations, 1)
        XCTAssertEqual(siri, 1)
    }

    // MARK: the preview default

    func testAMessageBannerShowsNoPreviewUnlessTheUserChoseIt() {
        let key = PrivacyGate.keyMessagePreview
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: key)
        defer { if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) } }
        defaults.removeObject(forKey: key)
        XCTAssertFalse(PrivacyGate.messagePreviewInNotifications)
        PrivacyGate.setMessagePreviewInNotifications(true)
        XCTAssertTrue(PrivacyGate.messagePreviewInNotifications, "a stored choice is kept")
        PrivacyGate.setMessagePreviewInNotifications(false)
        XCTAssertFalse(PrivacyGate.messagePreviewInNotifications)
    }
}
