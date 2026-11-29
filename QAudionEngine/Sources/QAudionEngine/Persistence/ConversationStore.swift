import Foundation
import GRDB

/// Local persistence for conversation list + message history.
///
/// **Storage.** SQLite (GRDB) with `secure_delete` + `auto_vacuum`, the file
/// carrying the iOS Data Protection class
/// `completeUntilFirstUserAuthentication`. Migrates from legacy plaintext
/// UserDefaults on first run.
///
/// This comment used to claim "SQLCipher-encrypted SQLite". It was never
/// true — `QAudionDatabase` says so in its own header ("GRDB-SQLCipher is
/// not available as an SPM product ... deferred to a future sprint") — and a
/// false claim of encryption in the one place a reader looks for it is worse
/// than no claim at all. What IS true since 2026-08-02: message bodies and
/// the conversation preview are sealed field-by-field with a device-held
/// AES-256-GCM key before they reach a row (`LocalStoreCipher`), so the
/// content is encrypted at rest even though the surrounding database file
/// is not. Non-content metadata (timestamps, status, ids) stays in the
/// clear so the list can still be ordered and filtered without unsealing
/// anything.
public final class ConversationStore {

    private let db: QAudionDatabase
    private let defaults: UserDefaults
    private let decoder: JSONDecoder

    public init(db: QAudionDatabase = .shared, defaults: UserDefaults = .standard) {
        self.db = db
        self.defaults = defaults
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = d

        // One-time migration from UserDefaults
        migrateIfNeeded()
        // W-MSGATREST (2026-08-02) — one-time seal of rows written before
        // message bodies were encrypted at rest.
        sealExistingRowsIfNeeded()
    }

    private static let atRestMigrationKey = "qaudion.store.atrest.v1.done"

    /// Rewrites every existing message and conversation row so the mapper
    /// seals its content column. Reading a legacy row returns the plaintext
    /// verbatim (no marker) and saving it back runs it through
    /// `LocalStoreCipher`, so a plain fetch-all/save-all is the whole
    /// migration — no bespoke SQL, no second code path that could disagree
    /// with the mapper about the format.
    ///
    /// The done-flag is set ONLY after the write actually succeeds. If the
    /// Keychain key is unreachable (first launch after a reboot, before the
    /// device has been unlocked once) `seal` throws, the transaction rolls
    /// back untouched, and the next launch tries again — rather than marking
    /// the migration done over a history that is still in the clear.
    private func sealExistingRowsIfNeeded() {
        guard !defaults.bool(forKey: Self.atRestMigrationKey) else { return }
        do {
            try db.writer.write { db in
                for msg in try Message.fetchAll(db) {
                    try msg.save(db)
                }
                for conv in try Conversation.fetchAll(db) {
                    try conv.save(db)
                }
            }
            defaults.set(true, forKey: Self.atRestMigrationKey)
        } catch {
            print("[ConversationStore] at-rest seal migration deferred: \(error)")
        }
    }

    private static let conversationsKey = "qaudion.conv.list"
    private static func messagesKey(for cid: UUID) -> String {
        return "qaudion.conv.msgs.\(cid.uuidString.lowercased())"
    }

    // MARK: - Conversations

    public func loadConversations() -> [Conversation] {
        do {
            let convs = try db.reader.read { db in
                try Conversation.order(Column("lastActivity").desc).fetchAll(db)
            }
            // Reverse the nil→"" coercion applied at write time so callers see
            // nil (not Optional("")) for conversations with no preview yet.
            return convs.map { conv in
                guard conv.lastMessagePreview == "" else { return conv }
                return Conversation(id: conv.id, peerUserId: conv.peerUserId,
                                    peerDisplayName: conv.peerDisplayName,
                                    lastMessagePreview: nil,
                                    lastActivity: conv.lastActivity,
                                    unreadCount: conv.unreadCount, pinned: conv.pinned,
                                    kind: conv.kind, muted: conv.muted,
                                    ephemeralTimerSeconds: conv.ephemeralTimerSeconds,
                                    screenshotGrantedByPeer: conv.screenshotGrantedByPeer)
            }
        } catch {
            print("[ConversationStore] loadConversations failed: \(error)")
            return []
        }
    }

    public func upsertConversation(_ conv: Conversation) {
        // The `conversations.lastMessagePreview` column is NOT NULL (migration v1),
        // but the model allows nil (a brand-new conversation with no messages yet).
        // GRDB writes nil as NULL → "NOT NULL constraint failed" → the whole insert
        // is dropped, so creating a chat from a contact / call-history / fresh
        // conversation silently fails. Coerce nil → "" at the single storage
        // chokepoint so no caller (present or future) can trip the constraint.
        let safe: Conversation
        if conv.lastMessagePreview == nil {
            safe = Conversation(
                id: conv.id, peerUserId: conv.peerUserId,
                peerDisplayName: conv.peerDisplayName,
                lastMessagePreview: "",
                lastActivity: conv.lastActivity,
                unreadCount: conv.unreadCount, pinned: conv.pinned,
                kind: conv.kind, muted: conv.muted,
                ephemeralTimerSeconds: conv.ephemeralTimerSeconds,
                screenshotGrantedByPeer: conv.screenshotGrantedByPeer
            )
        } else {
            safe = conv
        }
        do {
            try db.writer.write { db in
                try safe.save(db)
            }
        } catch {
            // saved=0 is the greppable marker. The engine module has no
            // access to RTLog (it lives in the app target), but the app tees
            // stdout into the ring buffer under the allow-listed "stdout"
            // tag, so this does reach a log pull. It matters because a
            // sealed-store write can legitimately fail — before the first
            // unlock after a reboot the key is unreachable — and a lost
            // conversation row must not be silent.
            print("[ConversationStore] upsertConversation saved=0 error: \(error)")
        }
    }

    public func deleteConversation(id: UUID) {
        do {
            _ = try db.writer.write { db in
                try Conversation.filter(key: id).deleteAll(db)
                // messages are deleted via cascade
            }
        } catch {
            print("[ConversationStore] deleteConversation failed: \(error)")
        }
    }

    public func recordNewMessage(conversationId id: UUID,
                                 lastMessagePreview: String,
                                 lastActivity: Date,
                                 incrementUnread: Bool,
                                 selfDestructing: Bool = false) {
        let lockEnabled = ChatProtectionPolicy.lockPreferenceEnabled(defaults)
        do {
            try db.writer.write { db in
                if var conv = try Conversation.fetchOne(db, key: id) {
                    let truncated = ChatProtectionPolicy.storedPreview(
                        lastMessagePreview.count > 120
                            ? String(lastMessagePreview.prefix(120)) + "…"
                            : lastMessagePreview,
                        protected: ChatProtectionPolicy.isProtected(
                            conv, lockEnabled: lockEnabled, selfDestructingMessage: selfDestructing))

                    conv = Conversation(
                        id: conv.id,
                        peerUserId: conv.peerUserId,
                        peerDisplayName: conv.peerDisplayName,
                        lastMessagePreview: truncated,
                        lastActivity: lastActivity,
                        unreadCount: incrementUnread ? conv.unreadCount + 1 : conv.unreadCount,
                        pinned: conv.pinned,
                        kind: conv.kind,
                        muted: conv.muted,
                        ephemeralTimerSeconds: conv.ephemeralTimerSeconds
                    )
                    try conv.save(db)
                }
            }
        } catch {
            print("[ConversationStore] recordNewMessage failed: \(error)")
        }
    }

    public func markConversationRead(id: UUID) {
        do {
            try db.writer.write { db in
                if var conv = try Conversation.fetchOne(db, key: id), conv.unreadCount > 0 {
                    conv = Conversation(
                        id: conv.id,
                        peerUserId: conv.peerUserId,
                        peerDisplayName: conv.peerDisplayName,
                        lastMessagePreview: conv.lastMessagePreview,
                        lastActivity: conv.lastActivity,
                        unreadCount: 0,
                        pinned: conv.pinned,
                        kind: conv.kind,
                        muted: conv.muted,
                        ephemeralTimerSeconds: conv.ephemeralTimerSeconds
                    )
                    try conv.save(db)
                }
            }
        } catch {
            print("[ConversationStore] markConversationRead failed: \(error)")
        }
    }

    /// Sets the unread count of a conversation (never below zero): for a read mark that covers only part of it.
    public func setUnreadCount(_ count: Int, forConversation id: UUID) {
        let target = max(0, count)
        do {
            try db.writer.write { db in
                if var conv = try Conversation.fetchOne(db, key: id), conv.unreadCount != target {
                    conv = Conversation(
                        id: conv.id,
                        peerUserId: conv.peerUserId,
                        peerDisplayName: conv.peerDisplayName,
                        lastMessagePreview: conv.lastMessagePreview,
                        lastActivity: conv.lastActivity,
                        unreadCount: target,
                        pinned: conv.pinned,
                        kind: conv.kind,
                        muted: conv.muted,
                        ephemeralTimerSeconds: conv.ephemeralTimerSeconds
                    )
                    try conv.save(db)
                }
            }
        } catch {
            print("[ConversationStore] setUnreadCount failed: \(error)")
        }
    }

    // MARK: - Messages

    public func loadMessages(conversationId: UUID) -> [Message] {
        do {
            return try db.reader.read { db in
                try Message
                    .filter(Column("conversationId") == conversationId)
                    .order(Column("sentAt").asc)
                    .fetchAll(db)
            }
        } catch {
            print("[ConversationStore] loadMessages failed: \(error)")
            return []
        }
    }

    public func appendMessage(_ msg: Message) {
        do {
            try db.writer.write { db in
                try msg.save(db)
            }
        } catch {
            print("[ConversationStore] appendMessage saved=0 error: \(error)")
        }
    }

    /// W-MSGOUTBOX (2026-09-01) — the drainer's work list: every OUTGOING
    /// TEXT row still at `.sending`, oldest first. Text only — attachment
    /// rows (`mediaMimeType`/`mediaLocalPath` set) ride the TUS pipeline and
    /// have their own resume path (`TusResumeState`); tombstoned rows are
    /// never re-sent. `.failed` rows are deliberately NOT here: they stay
    /// on manual retry exactly as before.
    /// A row held for Bluetooth only (`Message.bluetoothHold`) is never in this list: the network outbox must not send it
    /// unless the user's answer cleared the hold.
    public func loadPendingOutboundTextMessages() -> [Message] {
        do {
            return try db.reader.read { db in
                let rows = try Message
                    .filter(Column("status") == Message.Status.sending.rawValue)
                    .filter(Column("direction") == Message.Direction.outgoing.rawValue)
                    .filter(Column("mediaMimeType") == nil)
                    .filter(Column("deletedAt") == nil)
                    .filter(sql: "bluetoothHold IS NOT 1")
                    .order(Column("sentAt").asc)
                    .fetchAll(db)
                // A row with a local copy of a file (`mediaLocalPath`) is an attachment of the old kind and stays out, EXCEPT a
                // row that carries a v2 file descriptor: that one is TEXT for the outbox even though the sender's own bubble
                // shows the local copy, because the descriptor is what is re-sent. (`plaintext` is sealed at rest, so this is
                // judged on the opened value, here, and not in SQL.)
                return rows.filter { $0.mediaLocalPath == nil || FileV2Message.hasFileMessagePrefix($0.plaintext) }
            }
        } catch {
            print("[ConversationStore] loadPendingOutboundTextMessages failed: \(error)")
            return []
        }
    }

    /// W-MSGDEDUP (2026-09-01) — is an INBOUND row with this server id
    /// already persisted? The 1:1 mirror of
    /// `GroupMessageStore.contains(groupHex:serverMessageId:)`; checked
    /// before decrypt so a server re-delivery never reaches the ratchet as
    /// a replay. Restricted to `.incoming` so an outbound row that later
    /// bound the same id via the self-echo can never match a peer's frame.
    public func hasInboundMessage(serverMessageId: String) -> Bool {
        do {
            return try db.reader.read { db in
                try Message
                    .filter(Column("direction") == Message.Direction.incoming.rawValue)
                    .filter(Column("serverMessageId") == serverMessageId)
                    .fetchCount(db) > 0
            }
        } catch {
            print("[ConversationStore] hasInboundMessage(serverMessageId:) failed: \(error)")
            return false
        }
    }

    /// W-MSGDEDUP (2026-09-01) — is an INBOUND row from this sender with
    /// this `client_msg_id` already persisted? Covers the case the server
    /// stored a client resend twice (two server ids, one idempotency key).
    /// Sender-scoped so two peers' UUIDs can never collide into a drop.
    ///
    /// 2026-09-19 service-message root fix — an undecryptable-frame
    /// PLACEHOLDER row never counts: it carries the failed frame's
    /// `client_msg_id`, and the resend that repairs it arrives under that same
    /// id. Treating the placeholder as "already stored" would drop the very
    /// frame that is meant to replace it.
    public func hasInboundMessage(clientMsgId: String, senderUserId: String) -> Bool {
        do {
            return try db.reader.read { db in
                try Message
                    .filter(Column("direction") == Message.Direction.incoming.rawValue)
                    .filter(Column("clientMsgId") == clientMsgId)
                    .filter(Column("senderUserId") == senderUserId)
                    .filter(sql: "isPlaceholder IS NOT 1")
                    .fetchCount(db) > 0
            }
        } catch {
            print("[ConversationStore] hasInboundMessage(clientMsgId:) failed: \(error)")
            return false
        }
    }

    // MARK: - Inbound user-message gate (2026-09-19 service-message root fix)

    /// What kind of inbound USER row is being recorded. Service traffic has no
    /// kind: it has no way to become a row at all.
    public enum InboundUserMessageKind: Equatable, Sendable {
        case text
        case attachment
        /// The single "[messaggio cifrato non leggibile]" row of a CHAT-class
        /// frame that stayed undecryptable after its retry.
        case placeholder
    }

    public enum InboundRecordResult: Equatable, Sendable {
        case inserted
        /// A resend of the same `client_msg_id` overwrote the placeholder row
        /// in place: same row, no second row, unread untouched.
        case replacedPlaceholder
        /// A placeholder for this `(sender, client_msg_id)` already exists.
        case duplicatePlaceholder
        /// The text was structurally a service payload — nothing was written.
        case refusedServiceShaped
        case failed
    }

    /// Debug tripwire: when `true` a refusal below also asserts. The app turns
    /// it on for DEBUG builds only; the engine's own tests run in debug and
    /// exercise the refusal on purpose, so the default is off.
    public static var assertOnServiceRefusal: Bool = false

    /// THE write boundary for an inbound USER message. Everything that can
    /// become a visible row, a preview or an unread count on the 1:1 inbound
    /// path goes through here, and this refuses (writes nothing, returns
    /// `.refusedServiceShaped`) any text that is structurally a service
    /// payload. There is deliberately no render-time filter anywhere: a leak
    /// must fail loudly at this boundary, not be hidden downstream.
    ///
    /// One transaction: the row, the conversation preview/activity and the
    /// unread bump land together or not at all. A `.placeholder` is recorded
    /// like any other row (+unread), and a later `.text` resend of the same
    /// `(sender, client_msg_id)` REPLACES it in place instead of adding a row.
    @discardableResult
    public func recordInboundUserMessage(
        _ message: Message,
        preview: String,
        incrementUnread: Bool,
        kind: InboundUserMessageKind
    ) -> InboundRecordResult {
        var message = message
        var preview = preview
        if kind != .placeholder {
            // File transfer v2 (WIRE_SPEC 12.7.1): a recognised file message is NEVER shown as the text it is. A control
            // message (`qa_file_src`, `qa_file_cancel`) has no row at all; a valid descriptor keeps its body (the download
            // needs it) and gets a preview of its own; a rejected one becomes its neutral placeholder. Every path that
            // records an inbound user message (live, buffered retry, pending sync, mesh) goes through here.
            guard let applied = FileV2ChatBody.applyInboundBoundary(message, preview: preview) else {
                print("[ConversationStore] recordInboundUserMessage refused=1 reason=file_control")
                return .refusedServiceShaped
            }
            message = applied.message
            preview = applied.preview
        }
        if kind != .placeholder {
            // Anything that is not plain text is refused, an attachment announce included:
            // callers pass the friendly text ("Nota vocale"), never the announce JSON.
            let bodyIsService = ServicePayloadDetector.classify(message.plaintext) != .notService
            // A valid reply (WIRE_SPEC 13.3, 13.6 step 4): the service-shape test runs on the whole body, which covers the reserved members of
            // its first level; its preview is `b`, which "never goes through recognition again", so a `b` such as {"qa_ctl":1} is plain text.
            let previewIsReply: Bool
            if case .reply = MessageReplyCodec.recognize(message.plaintext) { previewIsReply = true } else { previewIsReply = false }
            let previewIsService = !previewIsReply && ServicePayloadDetector.classify(preview) != .notService
            if bodyIsService || previewIsService {
                print("[ConversationStore] recordInboundUserMessage refused=1 reason=service_shaped")
                if Self.assertOnServiceRefusal {
                    assertionFailure("service-shaped plaintext reached the inbound user-message boundary")
                }
                return .refusedServiceShaped
            }
        }
        let plainPreview = preview.count > 120 ? String(preview.prefix(120)) + "…" : preview
        let selfDestructing = ChatProtectionPolicy.isSelfDestructing(message)
        let lockEnabled = ChatProtectionPolicy.lockPreferenceEnabled(defaults)
        do {
            return try db.writer.write { (db: Database) -> InboundRecordResult in
                // A protected conversation never stores message text as its list preview.
                // The undecryptable placeholder is a fixed label, not content: it stays, because
                // the replacement logic below recognises it by its text.
                var truncatedPreview = plainPreview
                if kind != .placeholder,
                   let target = try Conversation.fetchOne(db, key: message.conversationId) {
                    truncatedPreview = ChatProtectionPolicy.storedPreview(
                        plainPreview,
                        protected: ChatProtectionPolicy.isProtected(
                            target, lockEnabled: lockEnabled, selfDestructingMessage: selfDestructing))
                }
                // Any incoming row already stored under this (sender, client_msg_id): a
                // placeholder, a real row, or a tombstone. Looked up WITHOUT the placeholder
                // filter so a deleted or edited row can never be mistaken for "nothing here".
                var existingRow: Message? = nil
                if let cmid = message.clientMsgId, !cmid.isEmpty, let sender = message.senderUserId {
                    existingRow = try Message
                        .filter(Column("direction") == Message.Direction.incoming.rawValue)
                        .filter(Column("clientMsgId") == cmid)
                        .filter(Column("senderUserId") == sender)
                        .fetchOne(db)
                }
                if kind == .placeholder, existingRow != nil {
                    return .duplicatePlaceholder
                }
                // Only a live placeholder is replaceable: a tombstone (deleted) or an edited
                // row keeps its state when the same client_msg_id shows up again.
                var placeholder: Message? = nil
                if let row = existingRow, row.isPlaceholder == true, row.deletedAt == nil {
                    placeholder = row
                }
                if kind == .text, let placeholderRow = placeholder {
                    let replaced = Message(
                        id: placeholderRow.id, conversationId: placeholderRow.conversationId,
                        direction: .incoming, plaintext: message.plaintext,
                        sentAt: placeholderRow.sentAt, deliveredAt: message.deliveredAt,
                        readAt: placeholderRow.readAt, status: message.status,
                        senderUserId: message.senderUserId,
                        serverMessageId: message.serverMessageId,
                        clientMsgId: message.clientMsgId,
                        expiresAt: message.expiresAt,
                        isViewOnce: message.isViewOnce,
                        exportBlocked: message.exportBlocked,
                        viaMesh: message.viaMesh,
                        wireAttachmentId: message.wireAttachmentId
                    )
                    try replaced.save(db)
                    if let conv = try Conversation.fetchOne(db, key: placeholderRow.conversationId),
                       conv.lastMessagePreview == InboundMessagePolicy.undecryptablePlaceholderText {
                        try Self.conversation(conv, withPreview: truncatedPreview, unread: conv.unreadCount,
                                              activity: conv.lastActivity).save(db)
                    }
                    return .replacedPlaceholder
                }
                if kind == .attachment, let placeholderRow = placeholder {
                    // The app binds the downloaded file to the NEW row's id (setMediaInfo), so the
                    // placeholder cannot simply be overwritten in place: drop it and insert the
                    // real row in the same transaction. Unread was already counted for the frame.
                    try Message.filter(key: placeholderRow.id).deleteAll(db)
                    try message.save(db)
                    if let conv = try Conversation.fetchOne(db, key: message.conversationId),
                       conv.lastMessagePreview == InboundMessagePolicy.undecryptablePlaceholderText {
                        try Self.conversation(conv, withPreview: truncatedPreview, unread: conv.unreadCount,
                                              activity: conv.lastActivity).save(db)
                    }
                    return .replacedPlaceholder
                }
                try message.save(db)
                if let conv = try Conversation.fetchOne(db, key: message.conversationId) {
                    let unread = incrementUnread ? conv.unreadCount + 1 : conv.unreadCount
                    try Self.conversation(conv, withPreview: truncatedPreview, unread: unread,
                                          activity: Date()).save(db)
                }
                return .inserted
            }
        } catch {
            print("[ConversationStore] recordInboundUserMessage failed: \(error)")
            return .failed
        }
    }

    /// Copy of `conv` with a new preview / unread / activity, every other
    /// field (including the screenshot grant) carried forward.
    private static func conversation(
        _ conv: Conversation, withPreview preview: String, unread: Int, activity: Date
    ) -> Conversation {
        Conversation(
            id: conv.id,
            peerUserId: conv.peerUserId,
            peerDisplayName: conv.peerDisplayName,
            lastMessagePreview: preview,
            lastActivity: activity,
            unreadCount: unread,
            pinned: conv.pinned,
            kind: conv.kind,
            muted: conv.muted,
            ephemeralTimerSeconds: conv.ephemeralTimerSeconds,
            screenshotGrantedByPeer: conv.screenshotGrantedByPeer
        )
    }

    public func removeMessage(id: UUID, conversationId: UUID) {
        do {
            _ = try db.writer.write { db in
                try Message.filter(key: id).deleteAll(db)
            }
        } catch {
            print("[ConversationStore] removeMessage failed: \(error)")
        }
    }

    /// W93: delete every Message row for this conversation while leaving
    /// the Conversation row itself untouched, so the chat stays in the
    /// list with an empty history rather than disappearing entirely
    /// (`deleteConversation` is for that latter case). Deliberately no
    /// attachment-blob cleanup here — same scope as the Android
    /// equivalent, `ChatRepository.clearConversationMessages`.
    public func deleteMessages(conversationId: UUID) {
        do {
            _ = try db.writer.write { db in
                try Message.filter(Column("conversationId") == conversationId).deleteAll(db)
            }
        } catch {
            print("[ConversationStore] deleteMessages failed: \(error)")
        }
    }

    /// `viaMesh: true` marks the row as having travelled over the BLE mesh
    /// rather than the public network. Only the mesh send path passes it; every
    /// other caller leaves it nil and the stored value is carried forward.
    public func updateMessageStatus(id: UUID, conversationId: UUID, newStatus: Message.Status,
                                    deliveredAt: Date? = nil, readAt: Date? = nil,
                                    viaMesh: Bool? = nil) {
        do {
            try db.writer.write { db in
                try Self.applyStatusUpdate(
                    db, id: id, newStatus: newStatus,
                    deliveredAt: deliveredAt, readAt: readAt, viaMesh: viaMesh)
            }
        } catch {
            print("[ConversationStore] updateMessageStatus failed: \(error)")
        }
    }

    /// The ids of the rows held for Bluetooth only. Used to sweep the held file copies that no longer have a row.
    public func heldBluetoothRowIds() -> Set<UUID> {
        do {
            return try db.reader.read { db in
                Set(try Message
                    .filter(sql: "bluetoothHold IS 1")
                    .filter(Column("deletedAt") == nil)
                    .fetchAll(db)
                    .map { $0.id })
            }
        } catch {
            print("[ConversationStore] heldBluetoothRowIds failed: \(error)")
            return []
        }
    }

    /// The rows whose kept file must stay: the rows held for Bluetooth only, and the rows of a file that failed to send and can be
    /// retried (still pending, not deleted). The sweep of kept files removes every other directory.
    public func retainedHeldFileRowIds() -> Set<UUID> {
        do {
            return try db.reader.read { db in
                let rows = try Message
                    .filter(Column("deletedAt") == nil)
                    .filter(sql: "bluetoothHold IS 1 OR status = ?", arguments: [Message.Status.failed.rawValue])
                    .fetchAll(db)
                return Set(rows.filter { $0.bluetoothHold == true || FileV2ChatBody.isPending(mime: $0.mediaMimeType) }.map { $0.id })
            }
        } catch {
            print("[ConversationStore] retainedHeldFileRowIds failed: \(error)")
            return []
        }
    }

    /// Sets or clears the Bluetooth-only hold of one row. Only the user's "send over the internet" answer clears it.
    public func setBluetoothHold(id: UUID, hold: Bool) {
        do {
            try db.writer.write { db in
                if let msg = try Message.fetchOne(db, key: id) {
                    try msg.withBluetoothHold(hold ? true : nil).save(db)
                }
            }
        } catch {
            print("[ConversationStore] setBluetoothHold failed: \(error)")
        }
    }

    /// One row of ``updateMessageStatuses(_:)``: the same fields
    /// `updateMessageStatus(id:conversationId:newStatus:deliveredAt:readAt:viaMesh:)`
    /// takes (`conversationId` is not needed — the row is keyed by `id`).
    public struct MessageStatusUpdate {
        public let id: UUID
        public let newStatus: Message.Status
        public let deliveredAt: Date?
        public let readAt: Date?

        public init(id: UUID, newStatus: Message.Status,
                    deliveredAt: Date? = nil, readAt: Date? = nil) {
            self.id = id
            self.newStatus = newStatus
            self.deliveredAt = deliveredAt
            self.readAt = readAt
        }
    }

    /// Batch form of ``updateMessageStatus(id:conversationId:newStatus:deliveredAt:readAt:viaMesh:)``:
    /// every update is applied, in order, inside ONE write transaction
    /// instead of one transaction per message. Per-row semantics are
    /// identical (absent id = skipped; nil `deliveredAt`/`readAt` keep the
    /// stored value). A failure rolls the whole batch back and is logged,
    /// like the single-row form.
    public func updateMessageStatuses(_ updates: [MessageStatusUpdate]) {
        guard !updates.isEmpty else { return }
        do {
            try db.writer.write { db in
                for u in updates {
                    try Self.applyStatusUpdate(
                        db, id: u.id, newStatus: u.newStatus,
                        deliveredAt: u.deliveredAt, readAt: u.readAt, viaMesh: nil)
                }
            }
        } catch {
            print("[ConversationStore] updateMessageStatuses failed: \(error)")
        }
    }

    /// Shared body of the single-row and batch status updates, run inside
    /// the caller's write transaction.
    private static func applyStatusUpdate(_ db: Database, id: UUID, newStatus: Message.Status,
                                          deliveredAt: Date?, readAt: Date?, viaMesh: Bool?) throws {
        if var msg = try Message.fetchOne(db, key: id) {
            msg = Message(
                id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                plaintext: msg.plaintext, sentAt: msg.sentAt,
                deliveredAt: deliveredAt ?? msg.deliveredAt,
                readAt: readAt ?? msg.readAt,
                status: newStatus,
                senderUserId: msg.senderUserId,
                serverMessageId: msg.serverMessageId,
                mediaLocalPath: msg.mediaLocalPath,
                mediaDurationMs: msg.mediaDurationMs,
                mediaMimeType: msg.mediaMimeType,
                clientMsgId: msg.clientMsgId,
                edited: msg.edited,
                deletedAt: msg.deletedAt,
                reactions: msg.reactions,
                expiresAt: msg.expiresAt,
                isViewOnce: msg.isViewOnce,
                viewOnceOpened: msg.viewOnceOpened,
                exportBlocked: msg.exportBlocked,
                viaMesh: viaMesh ?? msg.viaMesh,
                wireAttachmentId: msg.wireAttachmentId,
                isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
            )
            try msg.save(db)
        }
    }

    /// Bug found live 2026-08-18 — see `Message.wireAttachmentId` doc.
    /// Tags an OUTBOUND file/voice-note row with the announce envelope's
    /// real `fileId`/`voiceNoteId` once minted, so an incoming
    /// `qa_att_receipt:1` has something to match against.
    public func setWireAttachmentId(id: UUID, wireAttachmentId: String) {
        do {
            try db.writer.write { db in
                if var msg = try Message.fetchOne(db, key: id) {
                    msg = Message(
                        id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                        plaintext: msg.plaintext, sentAt: msg.sentAt,
                        deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                        status: msg.status, senderUserId: msg.senderUserId,
                        serverMessageId: msg.serverMessageId,
                        mediaLocalPath: msg.mediaLocalPath,
                        mediaDurationMs: msg.mediaDurationMs,
                        mediaMimeType: msg.mediaMimeType,
                        clientMsgId: msg.clientMsgId,
                        edited: msg.edited,
                        deletedAt: msg.deletedAt,
                        reactions: msg.reactions,
                        expiresAt: msg.expiresAt,
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: msg.viewOnceOpened,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        wireAttachmentId: wireAttachmentId,
                        isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                    )
                    try msg.save(db)
                }
            }
        } catch {
            print("[ConversationStore] setWireAttachmentId failed: \(error)")
        }
    }

    /// Bug found live 2026-08-18 — see `Message.wireAttachmentId` doc.
    /// `qa_att_receipt:1` receipts key off this instead of
    /// `serverMessageId`, since the file/voice-note transport never has
    /// one.
    public func messageByWireAttachmentId(_ wireAttachmentId: String) -> Message? {
        do {
            return try db.reader.read { db in
                try Message.filter(Column("wireAttachmentId") == wireAttachmentId).fetchOne(db)
            }
        } catch {
            print("[ConversationStore] messageByWireAttachmentId failed: \(error)")
            return nil
        }
    }

    public func setMediaInfo(localId: UUID, conversationId: UUID,
                             plaintext: String?, mediaLocalPath: String,
                             mediaDurationMs: Int64?,
                             mediaMimeType: String?) {
        do {
            try db.writer.write { db in
                if var msg = try Message.fetchOne(db, key: localId) {
                    msg = Message(
                        id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                        plaintext: plaintext ?? msg.plaintext,
                        sentAt: msg.sentAt,
                        deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                        status: msg.status, senderUserId: msg.senderUserId,
                        serverMessageId: msg.serverMessageId,
                        mediaLocalPath: mediaLocalPath,
                        mediaDurationMs: mediaDurationMs ?? msg.mediaDurationMs,
                        mediaMimeType: mediaMimeType ?? msg.mediaMimeType,
                        clientMsgId: msg.clientMsgId,
                        edited: msg.edited,
                        deletedAt: msg.deletedAt,
                        reactions: msg.reactions,
                        expiresAt: msg.expiresAt,
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: msg.viewOnceOpened,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        wireAttachmentId: msg.wireAttachmentId,
                        isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                    )
                    try msg.save(db)
                }
            }
        } catch {
            print("[ConversationStore] setMediaInfo failed: \(error)")
        }
    }

    /// File transfer v2 (send side): the row of a file being sent first shows its name (`pendingMime`, so it stays out of the text
    /// outbox), and once the descriptor is built it becomes the message that carries it (the outbox re-seals the row's text, so the
    /// row must hold the descriptor before the send, and go back to its name if the send is refused). Replaces `plaintext` and sets
    /// `mediaMimeType` EXACTLY (`nil` clears it, unlike `setMediaInfo`); every other field is carried over.
    public func replaceContent(id: UUID, plaintext: String, mediaMimeType: String?) {
        do {
            try db.writer.write { db in
                if let msg = try Message.fetchOne(db, key: id) {
                    try Message(
                        id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                        plaintext: plaintext, sentAt: msg.sentAt,
                        deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                        status: msg.status, senderUserId: msg.senderUserId,
                        serverMessageId: msg.serverMessageId,
                        mediaLocalPath: msg.mediaLocalPath,
                        mediaDurationMs: msg.mediaDurationMs,
                        mediaMimeType: mediaMimeType,
                        clientMsgId: msg.clientMsgId,
                        edited: msg.edited,
                        deletedAt: msg.deletedAt,
                        reactions: msg.reactions,
                        expiresAt: msg.expiresAt,
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: msg.viewOnceOpened,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        wireAttachmentId: msg.wireAttachmentId,
                        isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                    ).save(db)
                }
            }
        } catch {
            print("[ConversationStore] replaceContent failed: \(error)")
        }
    }

    /// The expiry of one row. A live location share is exempt from the timer of its conversation while it runs, so its row is written
    /// without an expiry; when the share ends (any reason) the app sets `expiresAt = end + timer` here, and the row then follows the
    /// timer like any message (WIRE_SPEC 14.6.6, docs/LOCATION_SHARING.md 1.3). Every other field is carried over.
    public func setExpiresAt(messageId: UUID, expiresAt: Date?) {
        do {
            try db.writer.write { db in
                if let msg = try Message.fetchOne(db, key: messageId) {
                    try msg.replacing(plaintext: msg.plaintext, expiresAt: expiresAt, isViewOnce: msg.isViewOnce,
                                      viewOnceOpened: msg.viewOnceOpened).save(db)
                }
            }
        } catch {
            print("[ConversationStore] setExpiresAt saved=0 error: \(error)")
        }
    }

    public func setServerMessageId(localId: UUID, conversationId: UUID, serverMessageId: String) {
        do {
            try db.writer.write { db in
                if var msg = try Message.fetchOne(db, key: localId), msg.serverMessageId != serverMessageId {
                    msg = Message(
                        id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                        plaintext: msg.plaintext, sentAt: msg.sentAt,
                        deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                        status: msg.status, senderUserId: msg.senderUserId,
                        serverMessageId: serverMessageId,
                        mediaLocalPath: msg.mediaLocalPath,
                        mediaDurationMs: msg.mediaDurationMs,
                        mediaMimeType: msg.mediaMimeType,
                        clientMsgId: msg.clientMsgId,
                        edited: msg.edited,
                        deletedAt: msg.deletedAt,
                        reactions: msg.reactions,
                        expiresAt: msg.expiresAt,
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: msg.viewOnceOpened,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        wireAttachmentId: msg.wireAttachmentId,
                        isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                    )
                    try msg.save(db)
                }
            }
        } catch {
            print("[ConversationStore] setServerMessageId failed: \(error)")
        }
    }

    @discardableResult
    public func updateStatusByServerId(serverMessageId: String, newStatus: Message.Status,
                                       deliveredAt: Date? = nil, readAt: Date? = nil) -> Bool {
        do {
            return try db.writer.write { db in
                // `status`/`deliveredAt`/`readAt` are plain (unsealed) columns
                // — see `LocalStoreCipher` and `Message.encode(to:)`, only
                // `plaintext` goes through the at-rest cipher — so a direct
                // column-level UPDATE is safe here: it can't desync from the
                // per-row seal because it never touches a sealed column.
                // Replaces the previous fetch-all + per-row re-encode-and-save
                // loop with one statement. Omitting an assignment (rather than
                // writing `msg.deliveredAt`/`msg.readAt` back unchanged)
                // reproduces the original "leave the existing value alone
                // when the caller passed nil" behavior for every matched row.
                var assignments: [ColumnAssignment] = [Column("status").set(to: newStatus.rawValue)]
                if let deliveredAt {
                    assignments.append(Column("deliveredAt").set(to: deliveredAt))
                }
                if let readAt {
                    assignments.append(Column("readAt").set(to: readAt))
                }
                let updated = try Message
                    .filter(Column("serverMessageId") == serverMessageId)
                    .updateAll(db, assignments)
                return updated > 0
            }
        } catch {
            print("[ConversationStore] updateStatusByServerId failed: \(error)")
            return false
        }
    }

    /// W78-fix: bind the *real* server-assigned message id to the local
    /// outbound row, looked up by `clientMsgId` rather than by the local
    /// row UUID.
    ///
    /// Why this exists: the send path previously stamped `serverMessageId`
    /// with the value `sendMessage()` returns synchronously — but that
    /// value is just the caller's own `clientMsgId` echoed back locally
    /// (see `BCryptoMessageApiImpl.sendMessage`), NOT the server's actual
    /// DB-assigned `messages.id` (`internal/db/db.go` `StoreMessage` mints
    /// a fresh `uuid.NewString()` unrelated to `client_msg_id`). The real
    /// id only ever reaches the sender asynchronously, in the `msg_receive`
    /// echo the server sends back to the sender's own device
    /// (`internal/signaling/client.go` `handleMsgSend` → `c.send(MsgReceive,
    /// receiveData)`). `msg_delivered`/`msg_read` receipts are keyed
    /// strictly on that real id (`internal/signaling/messages.go`
    /// `MsgDeliveredData`/`MsgReadData`), so a row that never captured it
    /// can never be reconciled by a later receipt — this is the root cause
    /// of image (and text) sends staying stuck on a red `.failed` status
    /// forever even after the peer genuinely received them.
    ///
    /// Call this from the self-echo branch of the `msg_receive` handler
    /// once the real id is known. Two things happen atomically:
    ///   1. `serverMessageId` is corrected to the real id (so any *later*
    ///      `msg_delivered`/`msg_read` for this message can finally match
    ///      via `updateStatusByServerId`).
    ///   2. If the row is currently stuck at `.failed`, it is immediately
    ///      promoted to `.delivered` — the self-echo landing at all is
    ///      itself proof the server received and stored the message, so
    ///      there is no need to wait for a further receipt to clear the
    ///      stale red state. Rows already past `.failed` (`.sending`,
    ///      `.sent`, `.delivered`, `.read`) are left at their current
    ///      status — this only *repairs* a wrongly-failed row, it never
    ///      regresses a row that's already further along (e.g. `.read`).
    /// Returns `true` if a local row was found and updated.
    @discardableResult
    public func bindServerMessageId(clientMsgId: String, serverMessageId: String,
                                    deliveredAt: Date = Date()) -> Bool {
        do {
            return try db.writer.write { db in
                guard var msg = try Message.filter(Column("clientMsgId") == clientMsgId).fetchOne(db) else {
                    return false
                }
                let repairedStatus: Message.Status = (msg.status == .failed) ? .delivered : msg.status
                let repairedDeliveredAt: Date? = (msg.status == .failed) ? deliveredAt : msg.deliveredAt
                msg = Message(
                    id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                    plaintext: msg.plaintext, sentAt: msg.sentAt,
                    deliveredAt: repairedDeliveredAt,
                    readAt: msg.readAt,
                    status: repairedStatus,
                    senderUserId: msg.senderUserId,
                    serverMessageId: serverMessageId,
                    mediaLocalPath: msg.mediaLocalPath,
                    mediaDurationMs: msg.mediaDurationMs,
                    mediaMimeType: msg.mediaMimeType,
                    clientMsgId: msg.clientMsgId,
                    edited: msg.edited,
                    deletedAt: msg.deletedAt,
                    reactions: msg.reactions,
                    expiresAt: msg.expiresAt,
                    isViewOnce: msg.isViewOnce,
                    viewOnceOpened: msg.viewOnceOpened,
                    exportBlocked: msg.exportBlocked,
                    viaMesh: msg.viaMesh,
                    wireAttachmentId: msg.wireAttachmentId,
                    isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                )
                try msg.save(db)
                return true
            }
        } catch {
            print("[ConversationStore] bindServerMessageId failed: \(error)")
            return false
        }
    }

    public func findByClientMsgId(_ clientMsgId: String) -> (conversationId: UUID, message: Message)? {
        do {
            return try db.reader.read { db in
                if let msg = try Message.filter(Column("clientMsgId") == clientMsgId).fetchOne(db) {
                    return (msg.conversationId, msg)
                }
                return nil
            }
        } catch {
            print("[ConversationStore] findByClientMsgId failed: \(error)")
            return nil
        }
    }

    @discardableResult
    public func applyEditByClientMsgId(_ clientMsgId: String,
                                       newPlaintext: String) -> Bool {
        // File transfer v2 (WIRE_SPEC 12.7.1): a body that begins like a file message is never ordinary text, so an edit cannot
        // turn a row into one (a peer's `qa_ctl` edit would otherwise show a descriptor, key included, as text).
        guard FileV2ChatBody.classify(text: newPlaintext) == .text else {
            print("[ConversationStore] applyEditByClientMsgId refused=1 reason=file_message")
            return false
        }
        // Nor can an edit turn a row into a reply (WIRE_SPEC 13.5: no user text can become a reply, the quote it names would be spoofed).
        guard !MessageReplyCodec.hasReplyPrefix(newPlaintext) else {
            print("[ConversationStore] applyEditByClientMsgId refused=1 reason=reply_message")
            return false
        }
        // Nor into a location message (WIRE_SPEC 14.3.6): the coordinates of a pin, and a live start, never change after they were sent.
        guard !LocationCodec.hasLocationPrefix(newPlaintext) else {
            print("[ConversationStore] applyEditByClientMsgId refused=1 reason=location_message")
            return false
        }
        do {
            return try db.writer.write { db in
                if var msg = try Message.filter(Column("clientMsgId") == clientMsgId).fetchOne(db) {
                    // ... and the row of a pin or a live share is never rewritten by an edit.
                    if LocationCodec.hasLocationPrefix(msg.plaintext) { return false }
                    msg = Message(
                        id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                        plaintext: newPlaintext,
                        sentAt: msg.sentAt, deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                        status: msg.status, senderUserId: msg.senderUserId,
                        serverMessageId: msg.serverMessageId,
                        mediaLocalPath: msg.mediaLocalPath,
                        mediaDurationMs: msg.mediaDurationMs,
                        mediaMimeType: msg.mediaMimeType,
                        clientMsgId: msg.clientMsgId,
                        edited: true,
                        deletedAt: msg.deletedAt,
                        reactions: msg.reactions,
                        expiresAt: msg.expiresAt,
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: msg.viewOnceOpened,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        isPlaceholder: nil,
                bluetoothHold: msg.bluetoothHold
                    )
                    try msg.save(db)
                    return true
                }
                return false
            }
        } catch {
            print("[ConversationStore] applyEditByClientMsgId failed: \(error)")
            return false
        }
    }

    /// Shared by both the local-delete flow (`ChatContainer.deleteMessage` /
    /// `deleteMessageLocally`) and the inbound "peer deleted their message"
    /// flow (`AppState` applying a received `qa_ctl:1` t="delete" envelope).
    /// Rewrites the row to a tombstone and — best-effort — removes the
    /// cached attachment blob (voice note / image) the message pointed at.
    ///
    /// Cleanup is signal-not-kill: a missing file, a permissions error, or
    /// any other filesystem failure is logged and swallowed. It NEVER
    /// blocks or fails the tombstone write itself, which is why the path
    /// is captured before the DB transaction and the removal happens only
    /// after the transaction has already committed successfully.
    @discardableResult
    public func applyDeleteByClientMsgId(_ clientMsgId: String,
                                         tombstone: String = "Messaggio eliminato",
                                         at deletedAt: Date = Date()) -> Bool {
        var cachedPathToRemove: String?
        var rowKeyToRemove: String?
        let applied: Bool
        do {
            applied = try db.writer.write { db in
                if var msg = try Message.filter(Column("clientMsgId") == clientMsgId).fetchOne(db) {
                    // Capture the pre-tombstone path now — msg.mediaLocalPath
                    // is about to be wiped from the row below.
                    cachedPathToRemove = msg.mediaLocalPath
                    rowKeyToRemove = msg.id.uuidString
                    // What the replies to this message must forget (below, in the same transaction).
                    let quotedServerId: String? = msg.serverMessageId
                    let quotedConversationId: UUID = msg.conversationId
                    msg = Message(
                        id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                        plaintext: tombstone,
                        sentAt: msg.sentAt, deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                        status: msg.status, senderUserId: msg.senderUserId,
                        serverMessageId: msg.serverMessageId,
                        mediaLocalPath: nil,
                        mediaDurationMs: nil,
                        mediaMimeType: nil,
                        clientMsgId: msg.clientMsgId,
                        edited: msg.edited,
                        deletedAt: deletedAt,
                        reactions: nil,
                        expiresAt: nil,  // tombstone has no expiry
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: msg.viewOnceOpened,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        isPlaceholder: nil,
                bluetoothHold: msg.bluetoothHold
                    )
                    try msg.save(db)
                    if let quotedId = quotedServerId, MessageReplyCodec.isServerMessageId(quotedId) {
                        try Self.clearQuotes(ofServerMessageId: quotedId, conversationId: quotedConversationId, in: db)
                    }
                    return true
                }
                return false
            }
        } catch {
            print("[ConversationStore] applyDeleteByClientMsgId failed: \(error)")
            return false
        }
        // Tombstone is committed — now best-effort reclaim the cached blob.
        // Never propagate failures here: the delete already succeeded.
        if applied, let path = cachedPathToRemove, !path.isEmpty {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: path) {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    print("[ConversationStore] applyDeleteByClientMsgId: cache cleanup failed for \(path): \(error)")
                }
            }
        }
        // File transfer v2: the thumbnail and the rest of the row's files go with it.
        if applied, let key = rowKeyToRemove { FileV2LocalFiles.removeRowDirectory(rowKey: key) }
        return applied
    }

    /// Message replies (WIRE_SPEC 13.6): once the quoted message is gone, nothing of it may come back through a reply, and a reply carries
    /// an excerpt of it (`q`) that is also in the backups. In the transaction of the tombstone, every reply of the same conversation whose
    /// `to` is that server message id is rewritten with an empty `q` (canonical form, `b` untouched). The rows are read decrypted, so the
    /// match is made here and not in SQL; the tombstones themselves are skipped.
    private static func clearQuotes(ofServerMessageId quotedId: String, conversationId: UUID, in db: Database) throws {
        let rows: [Message] = try Message
            .filter(Column("conversationId") == conversationId)
            .filter(Column("deletedAt") == nil)
            .fetchAll(db)
        for row in rows where MessageReplyCodec.hasReplyPrefix(row.plaintext) {
            guard case .reply(let reply) = MessageReplyCodec.recognize(row.plaintext), reply.to == quotedId,
                  let cleared = MessageReplyCodec.clearingQuote(ofBody: row.plaintext) else { continue }
            try row.replacingPlaintext(cleared).save(db)
        }
    }

    @discardableResult
    public func applyReactionToggleByClientMsgId(_ clientMsgId: String,
                                                 userId: String,
                                                 emoji: String) -> Bool? {
        do {
            return try db.writer.write { db in
                guard var msg = try Message.filter(Column("clientMsgId") == clientMsgId).fetchOne(db) else { return nil }
                var dict: [String: [String]] = msg.reactions ?? [:]
                var users = dict[emoji] ?? []
                let added: Bool
                if let pos = users.firstIndex(of: userId) {
                    users.remove(at: pos)
                    added = false
                } else {
                    users.append(userId)
                    added = true
                }
                if users.isEmpty {
                    dict.removeValue(forKey: emoji)
                } else {
                    dict[emoji] = users
                }

                msg = Message(
                    id: msg.id, conversationId: msg.conversationId, direction: msg.direction,
                    plaintext: msg.plaintext, sentAt: msg.sentAt,
                    deliveredAt: msg.deliveredAt, readAt: msg.readAt,
                    status: msg.status, senderUserId: msg.senderUserId,
                    serverMessageId: msg.serverMessageId,
                    mediaLocalPath: msg.mediaLocalPath,
                    mediaDurationMs: msg.mediaDurationMs,
                    mediaMimeType: msg.mediaMimeType,
                    clientMsgId: msg.clientMsgId,
                    edited: msg.edited,
                    deletedAt: msg.deletedAt,
                    reactions: dict.isEmpty ? nil : dict,
                    expiresAt: msg.expiresAt,
                    isViewOnce: msg.isViewOnce,
                    viewOnceOpened: msg.viewOnceOpened,
                    exportBlocked: msg.exportBlocked,
                    viaMesh: msg.viaMesh,
                    wireAttachmentId: msg.wireAttachmentId,
                    isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                )
                try msg.save(db)
                return added
            }
        } catch {
            print("[ConversationStore] applyReactionToggleByClientMsgId failed: \(error)")
            return nil
        }
    }

    // MARK: - Ephemeral timers

    /// Delete all messages whose `expiresAt` is non-nil and in the past.
    /// Called by EphemeralMessageJanitor every 60 s.
    ///
    /// W612: mirrors `applyDeleteByClientMsgId`'s capture-then-remove
    /// pattern — a bare `deleteAll` only drops the DB row, leaving any
    /// cached attachment blob the expired message pointed at (e.g. a
    /// decrypted TTL/view-once photo in `Library/Caches/images/`) on
    /// disk forever. That defeats the entire point of TTL/view-once:
    /// the plaintext must actually become unrecoverable, not just
    /// hidden from the UI. Cleanup is signal-not-kill: capture the
    /// paths before the transaction, delete the rows, then — only
    /// after the commit has succeeded — best-effort remove the files.
    /// A missing file or filesystem error is logged and swallowed; it
    /// never blocks or fails the DB delete itself.
    /// Returns the conversations that lost messages and the client message ids of the messages removed.
    @discardableResult
    public func deleteExpiredMessages() -> (conversationIds: Set<UUID>, clientMsgIds: Set<String>) {
        var affected: Set<UUID> = []
        var clientIds: Set<String> = []
        do {
            let now = Date()
            var cachedPathsToRemove: [String] = []
            var rowKeysToRemove: [String] = []
            _ = try db.writer.write { db in
                let expired = try Message
                    .filter(Column("expiresAt") != nil)
                    .filter(Column("expiresAt") <= now)
                    .fetchAll(db)
                cachedPathsToRemove = expired.compactMap { $0.mediaLocalPath }.filter { !$0.isEmpty }
                rowKeysToRemove = expired.map { $0.id.uuidString }
                affected = Set(expired.map { $0.conversationId })
                clientIds = Set(expired.compactMap { $0.clientMsgId }.filter { !$0.isEmpty })
                try Message
                    .filter(Column("expiresAt") != nil)
                    .filter(Column("expiresAt") <= now)
                    .deleteAll(db)
            }
            // Rows are committed — now best-effort reclaim the cached
            // blobs. Never propagate failures here: the DB delete
            // already succeeded.
            for path in cachedPathsToRemove {
                guard FileManager.default.fileExists(atPath: path) else { continue }
                do {
                    try FileManager.default.removeItem(at: URL(fileURLWithPath: path))
                } catch {
                    print("[ConversationStore] deleteExpiredMessages: cache cleanup failed for \(path): \(error)")
                }
            }
            // File transfer v2: the thumbnails and the rest of the expired rows' files go too.
            for key in rowKeysToRemove { FileV2LocalFiles.removeRowDirectory(rowKey: key) }
        } catch {
            print("[ConversationStore] deleteExpiredMessages failed: \(error)")
        }
        return (affected, clientIds)
    }

    /// Persist the per-conversation ephemeral timer.
    /// Pass `nil` or `0` to disable.
    public func setEphemeralTimer(conversationId: UUID, seconds: Int?) {
        do {
            try db.writer.write { db in
                if var conv = try Conversation.fetchOne(db, key: conversationId) {
                    conv = Conversation(
                        id: conv.id,
                        peerUserId: conv.peerUserId,
                        peerDisplayName: conv.peerDisplayName,
                        lastMessagePreview: conv.lastMessagePreview,
                        lastActivity: conv.lastActivity,
                        unreadCount: conv.unreadCount,
                        pinned: conv.pinned,
                        kind: conv.kind,
                        muted: conv.muted,
                        ephemeralTimerSeconds: seconds
                    )
                    try conv.save(db)
                }
            }
        } catch {
            print("[ConversationStore] setEphemeralTimer failed: \(error)")
        }
    }

    // MARK: - View-once

    /// Mark a view-once message as opened: sets viewOnceOpened=true and
    /// expiresAt=now+5s so EphemeralMessageJanitor wipes it quickly.
    ///
    /// Defense-in-depth: no-op for the sender's own outgoing rows. The
    /// UI tap-to-reveal flow that calls this (ChatDetailScreen.messageRow)
    /// is already gated to never invoke it for `.outgoing` messages, but
    /// this guard ensures a future or alternate caller can't accidentally
    /// arm the 5s deletion timer on the sender's own copy — view-once
    /// must only constrain the recipient's experience.
    public func markViewOnceOpened(messageId: UUID, conversationId: UUID) {
        do {
            let deadline = Date().addingTimeInterval(5)
            try db.writer.write { db in
                if var msg = try Message.fetchOne(db, key: messageId) {
                    guard msg.direction != .outgoing else { return }
                    msg = Message(
                        id: msg.id, conversationId: msg.conversationId,
                        direction: msg.direction, plaintext: msg.plaintext,
                        sentAt: msg.sentAt, deliveredAt: msg.deliveredAt,
                        readAt: msg.readAt, status: msg.status,
                        senderUserId: msg.senderUserId,
                        serverMessageId: msg.serverMessageId,
                        mediaLocalPath: msg.mediaLocalPath,
                        mediaDurationMs: msg.mediaDurationMs,
                        mediaMimeType: msg.mediaMimeType,
                        clientMsgId: msg.clientMsgId,
                        edited: msg.edited, deletedAt: msg.deletedAt,
                        reactions: msg.reactions,
                        expiresAt: deadline,
                        isViewOnce: msg.isViewOnce,
                        viewOnceOpened: true,
                        exportBlocked: msg.exportBlocked,
                        viaMesh: msg.viaMesh,
                        wireAttachmentId: msg.wireAttachmentId,
                        isPlaceholder: msg.isPlaceholder,
                bluetoothHold: msg.bluetoothHold
                    )
                    try msg.save(db)
                }
            }
        } catch {
            print("[ConversationStore] markViewOnceOpened failed: \(error)")
        }
    }

    // MARK: - Screenshot permission

    /// Persist the screenshot permission granted by the remote peer.
    public func setScreenshotGranted(conversationId: UUID, granted: Bool?) {
        do {
            try db.writer.write { db in
                if var conv = try Conversation.fetchOne(db, key: conversationId) {
                    conv = Conversation(
                        id: conv.id, peerUserId: conv.peerUserId,
                        peerDisplayName: conv.peerDisplayName,
                        lastMessagePreview: conv.lastMessagePreview,
                        lastActivity: conv.lastActivity,
                        unreadCount: conv.unreadCount, pinned: conv.pinned,
                        kind: conv.kind, muted: conv.muted,
                        ephemeralTimerSeconds: conv.ephemeralTimerSeconds,
                        screenshotGrantedByPeer: granted
                    )
                    try conv.save(db)
                }
            }
        } catch {
            print("[ConversationStore] setScreenshotGranted failed: \(error)")
        }
    }

    // MARK: - Reset

    public func wipeAll() {
        do {
            _ = try db.writer.write { db in
                try Conversation.deleteAll(db)
                // W-MSGOUTBOX (2026-09-01) — the outbox holds sealed wire
                // bytes for rows that no longer exist after this; a wipe
                // (logout / remote_wipe via LocalCryptoWipe) must not leave
                // them behind to be re-sent under the next identity.
                try ChatOutboxEntry.deleteAll(db)
            }
        } catch {
            print("[ConversationStore] wipeAll failed: \(error)")
        }
    }

    // MARK: - Migration

    private func migrateIfNeeded() {
        guard let convData = defaults.data(forKey: ConversationStore.conversationsKey),
              let conversations = try? decoder.decode([Conversation].self, from: convData) else {
            return
        }

        print("[ConversationStore] Migrating \(conversations.count) conversations to secure DB...")

        do {
            try db.writer.write { db in
                for conv in conversations {
                    try conv.save(db)

                    // Migrate messages
                    if let msgData = defaults.data(forKey: ConversationStore.messagesKey(for: conv.id)),
                       let messages = try? decoder.decode([Message].self, from: msgData) {
                        for msg in messages {
                            try msg.save(db)
                        }
                    }
                }
            }

            // Clear UserDefaults only after successful migration
            print("[ConversationStore] Migration successful. Purging legacy UserDefaults.")
            for conv in conversations {
                defaults.removeObject(forKey: ConversationStore.messagesKey(for: conv.id))
            }
            defaults.removeObject(forKey: ConversationStore.conversationsKey)

        } catch {
            print("[ConversationStore] Migration failed: \(error). DANGER: keeping legacy data.")
        }
    }
}
