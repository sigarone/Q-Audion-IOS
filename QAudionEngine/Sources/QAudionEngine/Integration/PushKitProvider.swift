import Foundation
import CryptoKit
#if canImport(PushKit) && os(iOS)
import PushKit
import UIKit
#endif

public final class PushKitProvider {

    /// Decoded form of the §5.7 VoIP payload. Public so unit tests can use it.
    public struct ParsedPayload: Equatable, Sendable {
        public let callId: UUID
        public let callerId: String
        public let callerName: String
        public let hasVideo: Bool
    }

    /// W-GRPRING — decoded form of the GROUP-call VoIP payload
    /// (`type == "incoming_group_call"`, server commit 9619df4:
    /// `internal/push/apns.go` SendVoIPGroupCallInvite / SendAlertGroupCallInvite).
    /// Wire: {call_id, creator_id, creator_name, call_type, group_id, group_name}.
    /// Public so unit tests can use it.
    ///
    /// `Sendable` is explicit: a PUBLIC struct does NOT get implicit Sendable
    /// conformance across a module boundary, and the app layer hands this value
    /// straight into `MainActor.run { … }` (a @Sendable closure) from the
    /// PushKit delegate — without the conformance that is a non-sendable-capture
    /// diagnostic (warning under Swift 5, error under Swift 6). All stored
    /// members are `String`, so the conformance is sound.
    public struct ParsedGroupPayload: Equatable, Sendable {
        public let callId: String        // NOT a UUID type: the room id is an
                                         // opaque server string (a UUID today).
        public let creatorId: String
        public let creatorName: String
        public let callType: String      // "audio" | "video"
        public let groupId: String       // "" for an ad-hoc (picker) group call
        public let groupName: String
        public var hasVideo: Bool { callType == "video" }
    }

    /// Decoded form of an opaque incoming-call wake
    /// push: `{"type":"opaque_wakeup","kind":"call","shash":"<hex>","ts":"<unix
    /// seconds>"}`. Deliberately carries NO caller identity, NO `call_id` —
    /// that is the whole point (the plaintext `ParsedPayload` above is what
    /// Flags: `call_id`/`caller_id`/`caller_name`/`call_type` visible
    /// in cleartext push metadata to Apple/the server even though the call's
    /// content is E2EE). `senderHash`/`timestamp` are logged/telemetry only —
    /// never used to establish identity or to correlate with a specific call;
    /// the real call details are learned exclusively over the already-
    /// authenticated signaling WebSocket after this wakes the app. Public so
    /// unit tests can use it.
    ///
    /// Wire shape mirrors the server's existing `opaque_wakeup` pattern for
    /// messages (`type`, `kind`, `shash`, `ts` — same field names, with `kind`
    /// set to `"call"` here). That pattern is FCM/WNS-only today (the server's
    /// APNs path has no `opaque_wakeup` sender at all — iOS currently has no
    /// push-driven message wake path whatsoever, messages rely entirely on the
    /// persistent WS) — there is no existing iOS opaque-wakeup precedent to
    /// literally copy, so the field names are carried over from the FCM/WNS
    /// shape instead, as the closest real cross-platform contract to
    /// stay consistent with.
    public struct OpaqueCallWakeupPayload: Equatable, Sendable {
        /// `kind` field, always "call" for anything this type parses
        /// (guaranteed by `parseOpaqueCallWakeup`'s own gate).
        public let kind: String
        /// `shash` — a non-identifying hash, opaque to this client. Never
        /// decoded/reversed; carried through only for diagnostics.
        public let senderHash: String
        /// `ts` — unix seconds the server sent the wakeup. Diagnostics only
        /// (staleness of the PUSH, not of the eventual call — that is
        /// `call_incoming`'s own `server_ts_ms`/W-OFFERTS gate).
        public let timestamp: Int64
    }

    /// W-CANCELPUSH (2026-09-03) — decoded form of the `type ==
    /// "call_cancelled"` VoIP payload (server: `internal/push/apns.go`
    /// `SendVoIPCallCancel`/`SendAlertCallCancel`). Wire: `{call_id}` only —
    /// deliberately no caller identity, this is a stop-ringing signal for a
    /// call the RECEIVING side already knows about (it already showed the
    /// ring from the original `incoming_call` push), not new information.
    /// Public so unit tests can use it.
    public struct ParsedCancelPayload: Equatable, Sendable {
        public let callId: UUID
    }

    public enum DecodeError: Error {
        case wrongType(String)
        case missingField(String)
        case badUUID(String)
    }

    /// Stateless payload parser. Pure function, testable on any platform.
    public static func parsePayload(_ dict: [String: Any]) throws -> ParsedPayload {
        guard let type = dict["type"] as? String, type == "incoming_call" else {
            throw DecodeError.wrongType(dict["type"] as? String ?? "<absent>")
        }
        guard let callIdStr = dict["call_id"] as? String else {
            throw DecodeError.missingField("call_id")
        }
        guard let callId = UUID(uuidString: callIdStr) else {
            throw DecodeError.badUUID(callIdStr)
        }
        guard let callerId = dict["caller_id"] as? String else {
            throw DecodeError.missingField("caller_id")
        }
        guard let callerName = dict["caller_name"] as? String else {
            throw DecodeError.missingField("caller_name")
        }
        let callTypeStr = (dict["call_type"] as? String) ?? "audio"
        let hasVideo = (callTypeStr == "video")
        return ParsedPayload(
            callId: callId,
            callerId: callerId,
            callerName: callerName,
            hasVideo: hasVideo
        )
    }

    /// W-GRPRING — stateless parser for the GROUP-call VoIP payload. Pure
    /// function, testable on any platform. Mirrors `parsePayload` field for
    /// field; only `call_id` + `creator_id` are mandatory (the rest degrade
    /// to sane defaults so a payload from an older server still rings).
    public static func parseGroupPayload(_ dict: [String: Any]) throws -> ParsedGroupPayload {
        guard let type = dict["type"] as? String, type == "incoming_group_call" else {
            throw DecodeError.wrongType(dict["type"] as? String ?? "<absent>")
        }
        guard let callId = dict["call_id"] as? String, !callId.isEmpty else {
            throw DecodeError.missingField("call_id")
        }
        guard let creatorId = dict["creator_id"] as? String, !creatorId.isEmpty else {
            throw DecodeError.missingField("creator_id")
        }
        return ParsedGroupPayload(
            callId: callId,
            creatorId: creatorId,
            creatorName: (dict["creator_name"] as? String) ?? "",
            callType: (dict["call_type"] as? String) ?? "audio",
            groupId: (dict["group_id"] as? String) ?? "",
            groupName: (dict["group_name"] as? String) ?? ""
        )
    }

    /// Stateless parser for the opaque call-wakeup VoIP payload.
    /// Pure function, testable on any platform, same discipline as
    /// `parsePayload`/`parseGroupPayload` above. `kind` MUST be exactly
    /// `"call"` — a bare `opaque_wakeup` with a different (or missing)
    /// `kind` is some OTHER wakeup type this parser does not own and must
    /// reject, not silently accept as a call.
    public static func parseOpaqueCallWakeup(_ dict: [String: Any]) throws -> OpaqueCallWakeupPayload {
        guard let type = dict["type"] as? String, type == "opaque_wakeup" else {
            throw DecodeError.wrongType(dict["type"] as? String ?? "<absent>")
        }
        guard let kind = dict["kind"] as? String, kind == "call" else {
            throw DecodeError.wrongType(dict["kind"] as? String ?? "<absent-kind>")
        }
        let shash = (dict["shash"] as? String) ?? ""
        let ts: Int64
        if let n = dict["ts"] as? NSNumber {
            ts = n.int64Value
        } else if let s = dict["ts"] as? String, let parsed = Int64(s) {
            ts = parsed
        } else {
            ts = 0
        }
        return OpaqueCallWakeupPayload(kind: kind, senderHash: shash, timestamp: ts)
    }

    /// W-CANCELPUSH — stateless parser for the call-cancel VoIP payload.
    /// Pure function, testable on any platform, same discipline as the
    /// other parsers above.
    public static func parseCancelPayload(_ dict: [String: Any]) throws -> ParsedCancelPayload {
        guard let type = dict["type"] as? String, type == "call_cancelled" else {
            throw DecodeError.wrongType(dict["type"] as? String ?? "<absent>")
        }
        guard let callIdStr = dict["call_id"] as? String else {
            throw DecodeError.missingField("call_id")
        }
        guard let callId = UUID(uuidString: callIdStr) else {
            throw DecodeError.badUUID(callIdStr)
        }
        return ParsedCancelPayload(callId: callId)
    }

    // MARK: - W-VOIPSYNC (2026-10-08): what the PushKit callback reports, decided before it returns

    /// What a VoIP push turned out to be, in the order the delegate has always tried
    /// the parsers (1:1, group, opaque wake, cancel). Anything else is `.unparsed`,
    /// which is reported as a placeholder and ended at once.
    public enum PushEvent: Sendable {
        case incoming(ParsedPayload)
        case group(ParsedGroupPayload)
        case opaque(OpaqueCallWakeupPayload)
        case cancel(ParsedCancelPayload)
        case unparsed

        /// `kind=` of the `voip` diagnostic lines: 0 unparsed, 1 incoming, 2 group,
        /// 3 opaque wake, 4 cancel.
        public var kindCode: Int {
            switch self {
            case .unparsed: return 0
            case .incoming: return 1
            case .group: return 2
            case .opaque: return 3
            case .cancel: return 4
            }
        }

        /// The first 8 characters of the call id the push carries (`call8=` field);
        /// nil when it carries none (opaque wake, unparsed).
        public var id8: String? {
            switch self {
            case .incoming(let p): return VoipPushDiagnostics.id8(p.callId.uuidString)
            case .group(let p): return VoipPushDiagnostics.id8(p.callId)
            case .cancel(let p): return VoipPushDiagnostics.id8(p.callId.uuidString)
            case .opaque, .unparsed: return nil
            }
        }

        public var isUnparsed: Bool {
            if case .unparsed = self { return true }
            return false
        }
    }

    /// What the delegate tells CallKit before it returns. `endReason` non-nil means
    /// "report, then end at once" (cancel push, group call that cannot ring,
    /// placeholder).
    public struct ReportSpec: Sendable {
        public let uuid: UUID
        public let callerName: String
        public let hasVideo: Bool
        public let endReason: CallEndReason?

        public init(uuid: UUID, callerName: String, hasVideo: Bool, endReason: CallEndReason?) {
            self.uuid = uuid
            self.callerName = callerName
            self.hasVideo = hasVideo
            self.endReason = endReason
        }
    }

    /// CallKit's answer to one report: `code` is 0 on success, the NSError code
    /// otherwise; `duplicate` = another report of the same uuid was already in
    /// flight or up (the ledger's `beginReport` claim was not ours).
    public struct ReportOutcome: Equatable, Sendable {
        public let ok: Bool
        public let code: Int
        public let duplicate: Bool

        public init(ok: Bool, code: Int, duplicate: Bool) {
            self.ok = ok
            self.code = code
            self.duplicate = duplicate
        }
    }

    /// Name shown by every placeholder report.
    public static let placeholderCallerName = "Q-Audion"

    /// Classify a VoIP payload. Same precedence the delegate always used.
    public static func classify(_ dict: [String: Any]) -> PushEvent {
        if let p = try? parsePayload(dict) { return .incoming(p) }
        if let g = try? parseGroupPayload(dict) { return .group(g) }
        if let o = try? parseOpaqueCallWakeup(dict) { return .opaque(o) }
        if let c = try? parseCancelPayload(dict) { return .cancel(c) }
        return .unparsed
    }

    /// The report used when there is nothing better: a payload that does not
    /// decode, no owner, or an owner with no handler for this kind. A fresh uuid,
    /// reported and ended at once: the PushKit mandate is one report per push.
    public static func placeholderSpec(uuid: UUID = UUID()) -> ReportSpec {
        ReportSpec(uuid: uuid, callerName: placeholderCallerName, hasVideo: false,
                   endReason: .failed("malformed-voip-push"))
    }

    /// The spec the delegate reports: the app's own for a decoded push, the
    /// placeholder otherwise. Never nil: every VoIP push is reported.
    public static func resolveSpec(event: PushEvent, prepared: ReportSpec?) -> ReportSpec {
        if event.isUnparsed { return placeholderSpec() }
        return prepared ?? placeholderSpec()
    }

    /// What the delegate reports for a 1:1 push that arrives before the owner exists: a ringing call under the
    /// uuid the app derives from the call id, with the generic name (the app resolves the name from the local
    /// address book, which does not exist yet), so the app's own report for the same push (`prepare`) settles it
    /// without a second ring. The video flag follows the app's own rule: the call is reported with video whatever
    /// its type, except while a car is connected, where the real type is reported.
    public static func earlyIncomingSpec(_ payload: ParsedPayload, carConnected: Bool = false) -> ReportSpec {
        ReportSpec(
            uuid: payload.callId, callerName: placeholderCallerName,
            hasVideo: carConnected ? payload.hasVideo : true, endReason: nil)
    }

    /// BLOCK — the reason a blocked caller's push is ended with. CallKit maps `.failed` to
    /// `CXCallEndedReason.failed`, which (unlike `.unanswered`) leaves no missed-call entry in the system
    /// recents.
    public static let blockedCallerEndReason: String = "blocked-caller"

    /// BLOCK — what the delegate reports for a 1:1 push whose caller the user blocked.
    ///
    /// iOS kills the app (and, repeated, stops delivering VoIP pushes) when a VoIP push is not reported to
    /// CallKit before the callback returns, so a push that must not ring cannot simply be ignored. The
    /// server does not send such a push; if one arrives anyway (the block was made after it was queued), it is
    /// reported and ended at once, like every other push that cannot ring (`placeholderSpec`):
    ///  - a fresh uuid, never the call's: nothing about the call is registered, so a later signalling
    ///    message for it finds no ring to join;
    ///  - the generic name, never the caller's, and no video: the system screen must not show who it was;
    ///  - an end reason, so the provider ends it as soon as CallKit has accepted the report.
    /// The caller is told nothing: no decline, no "busy", the call just is not answered, as when the phone
    /// is off.
    public static func blockedCallerSpec(uuid: UUID = UUID()) -> ReportSpec {
        ReportSpec(uuid: uuid, callerName: placeholderCallerName, hasVideo: false,
                   endReason: .failed(blockedCallerEndReason))
    }

    /// The reason a group push that cannot ring is ended with.
    public static let groupNotPresentableEndReason: String = "group-call-not-presentable"

    /// The report for a group push that has nothing to ring (the call was already handled here, or the
    /// device is busy). It carries a fresh uuid, never the one derived from the call id: that one may
    /// belong to the call that is live right now, and ending it would end that call's CallKit entry and
    /// consume its audio end balance. Reported and ended at once, under the generic name.
    public static func groupNotPresentableSpec(uuid: UUID = UUID()) -> ReportSpec {
        ReportSpec(uuid: uuid, callerName: placeholderCallerName, hasVideo: false,
                   endReason: .failed(groupNotPresentableEndReason))
    }

    /// BLOCK — true for a spec built by `blockedCallerSpec` (the app skips what only a ringing call needs,
    /// such as waking the signalling socket for the offer that follows).
    public static func isBlockedCallerSpec(_ spec: ReportSpec) -> Bool {
        if case .failed(let reason)? = spec.endReason { return reason == blockedCallerEndReason }
        return false
    }

    // MARK: - PushKit-only behaviors (iOS-only)

    #if canImport(PushKit) && os(iOS)
    public typealias TokenHandler = (Data) async -> Void
    /// W-VOIPSYNC — runs ON MAIN, inside the PushKit callback and before the
    /// report: decides what CallKit is told (uuid, name, video, end at once).
    /// Must be synchronous and cheap; it is the old `MainActor.run { prepare… }`
    /// step of each handler. nil = no handler for this kind: a placeholder is
    /// reported and ended.
    public typealias PrepareHandler = @MainActor (PushEvent) -> ReportSpec?
    /// W-VOIPSYNC — runs on main once CallKit has answered the report (and after
    /// the end of a report-and-end spec), right before PushKit's completion. Only
    /// for pushes `PrepareHandler` answered. Everything that does not decide the
    /// report lives here (WS revive, ghost bookkeeping, group UI); anything async
    /// it needs is started from here as a Task, never awaited before the report.
    public typealias AfterReportHandler = @MainActor (PushEvent, ReportSpec, ReportOutcome) -> Void

    /// W-VOIPSYNC — the CallKit reporter, held STRONGLY: the report never depends
    /// on a weak reference being alive.
    private let reporter: VoipCallReporter
    private let onTokenUpdate: TokenHandler
    fileprivate let prepare: PrepareHandler
    fileprivate let afterReport: AfterReportHandler

    /// W-VOIPSYNC — ONE registry and ONE delegate per process, created by the
    /// first `init` and never replaced: a second `init` only re-attaches the
    /// owner, the reporter and the log sink. Main thread only (init runs from
    /// `AppState.initialize()`, the delegate on the registry's `.main` queue).
    private static var sharedRegistry: PKPushRegistry?
    private static var sharedDelegate: Delegate?
    /// How many times `init` ran in this process: 1 in a healthy process
    /// (`voip init count=N site=1`, `voip rx … init=N`).
    public private(set) static var initCount = 0

    /// Set from both the callback and the late timer, on main only.
    private final class LateFlag: @unchecked Sendable {
        var answered = false
    }

    private final class Delegate: NSObject, PKPushRegistryDelegate {
        weak var owner: PushKitProvider?
        /// STRONG (W-VOIPSYNC): a nil owner still gets its push reported.
        var reporter: VoipCallReporter
        var log: ((String) -> Void)?
        /// Set while no owner is attached (the registry is created before the app state exists): the token
        /// and the pushes that arrived meanwhile, handed to the owner by `ownerAttached()`. Main thread only.
        var pendingToken: Data?
        var earlyPushes: [EarlyPush] = []
        /// The rings reported with no owner and the cancel pushes that ended one of them (`EarlyRingLedger`).
        /// Main thread only.
        var earlyRings = EarlyRingLedger()
        /// Whether a car is connected right now (decides the video flag of an early ring), and what builds the
        /// app state when a push arrives with no owner. Both are given by the app at launch.
        var carConnected: (() -> Bool)?
        var bootApp: (() -> Void)?
        private var bootRequested = false

        init(reporter: VoipCallReporter) {
            self.reporter = reporter
        }

        /// A push that was reported before the owner existed: the report CallKit was given, and its outcome.
        struct EarlyPush {
            let event: PushEvent
            let spec: ReportSpec
            let outcome: ReportOutcome
        }

        /// The owner is attached: hand it the token that arrived without one, and settle the pushes that were
        /// reported without it. Main thread.
        func ownerAttached() {
            if let token = pendingToken, owner != nil {
                pendingToken = nil
                Task { await self.owner?.onTokenUpdate(token) }
            }
            let queued: [EarlyPush] = earlyPushes
            earlyPushes = []
            for early in queued { settle(early) }
        }

        /// The app's own decision for a push the delegate had to report before the owner existed. The report
        /// already made is provisional: it is kept when the app agrees, ended when the app decides the push
        /// must not ring, replaced when the app reports another uuid.
        func settle(_ early: EarlyPush) {
            guard let owner = self.owner else { earlyPushes.append(early); return }
            let reporter: VoipCallReporter = self.reporter
            let log: ((String) -> Void)? = self.log
            let kind: Int = early.event.kindCode
            if earlyRings.wasCancelled(early.spec.uuid) {
                settleCancelled(early, owner: owner)
                return
            }
            earlyRings.settled(early.spec.uuid)
            let prepared: ReportSpec? = MainActor.assumeIsolated { owner.prepare(early.event) }
            guard let prepared else {
                log?(VoipPushDiagnostics.earlyLine(kind: kind, verdict: VoipPushDiagnostics.earlyKept))
                return
            }
            if let reason = prepared.endReason {
                reporter.reportCallEndedNow(uuid: early.spec.uuid, reason: reason)
                log?(VoipPushDiagnostics.earlyLine(kind: kind, verdict: VoipPushDiagnostics.earlyEnded))
                return
            }
            if prepared.uuid == early.spec.uuid {
                if prepared.callerName != early.spec.callerName || prepared.hasVideo != early.spec.hasVideo {
                    reporter.updateReportedCall(
                        uuid: prepared.uuid, callerName: prepared.callerName, hasVideo: prepared.hasVideo)
                }
                MainActor.assumeIsolated { owner.afterReport(early.event, prepared, early.outcome) }
                log?(VoipPushDiagnostics.earlyLine(kind: kind, verdict: VoipPushDiagnostics.earlyKept))
                return
            }
            reporter.reportCallEndedNow(uuid: early.spec.uuid, reason: .failed("early-push-superseded"))
            reporter.reportIncomingCallNow(
                uuid: prepared.uuid, callerName: prepared.callerName, hasVideo: prepared.hasVideo
            ) { outcome in
                PushKitProvider.onMain {
                    MainActor.assumeIsolated { owner.afterReport(early.event, prepared, outcome) }
                }
            }
            log?(VoipPushDiagnostics.earlyLine(kind: kind, verdict: VoipPushDiagnostics.earlyReplaced))
        }

        func pushRegistry(_ registry: PKPushRegistry,
                          didUpdate pushCredentials: PKPushCredentials,
                          for type: PKPushType) {
            guard type == .voIP else { return }
            // Runs on the registry's `.main` queue. Length only: no part of the token is logged.
            let tokenLength: Int = pushCredentials.token.count
            let tokenHash: String = VoipPushDiagnostics.tokenHash8(pushCredentials.token)
            let line: String = MainActor.assumeIsolated {
                VoipPushDiagnostics.tokenReceivedLine(
                    length: tokenLength, appState: UIApplication.shared.applicationState.rawValue, hash8: tokenHash)
            }
            log?(line)
            if self.owner != nil {
                Task { await self.owner?.onTokenUpdate(pushCredentials.token) }
            } else {
                pendingToken = pushCredentials.token
            }
        }

        func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
            guard type == .voIP else { return }
            let line: String = MainActor.assumeIsolated {
                VoipPushDiagnostics.tokenLostLine(appState: UIApplication.shared.applicationState.rawValue)
            }
            log?(line)
        }

        /// A ring that was reported with no owner and ended by a cancel push before the owner had taken it
        /// over. The app is given the two pushes in their order, as it would have had them with an owner from the
        /// start: it registers the call, then takes the cancel for that same call, which releases everything the
        /// registration set (the call it holds, the ring) and records the call as the cancel of a held call
        /// does. Nothing rings and nothing new is reported to the system.
        private func settleCancelled(_ early: EarlyPush, owner: PushKitProvider) {
            let uuid: UUID = early.spec.uuid
            earlyRings.settled(uuid)
            let prepared: ReportSpec? = MainActor.assumeIsolated { owner.prepare(early.event) }
            if let prepared, prepared.endReason == nil, prepared.uuid == uuid {
                // The cancel names the call the owner now holds: the spec is the one of a cancel for a held call.
                let cancelEvent: PushEvent = .cancel(ParsedCancelPayload(callId: uuid))
                let cancelSpec = ReportSpec(
                    uuid: uuid, callerName: PushKitProvider.placeholderCallerName, hasVideo: false,
                    endReason: .remoteEnded)
                MainActor.assumeIsolated { owner.afterReport(cancelEvent, cancelSpec, early.outcome) }
            }
            reporter.reportCallEndedNow(uuid: uuid, reason: .remoteEnded)
            log?(VoipPushDiagnostics.earlyLine(kind: early.event.kindCode, verdict: VoipPushDiagnostics.earlyEnded))
        }

        /// A push arrived with no owner: the app state is built now, once, in the next turn of the main queue
        /// (after this push has been handed to the system), unless something built it meanwhile.
        private func requestBoot() {
            guard !bootRequested, let boot = bootApp else { return }
            bootRequested = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.owner == nil else { return }
                boot()
            }
        }

        // iOS MANDATE (iOS 13+): every VoIP push MUST report a new incoming call to
        // CallKit before completion(); otherwise PushKit raises "Killing app because
        // it never posted an incoming call…" and, on repeated violations, stops
        // delivering VoIP pushes. W-VOIPSYNC (2026-10-08, incidents b0d7ba30 and
        // eb2a6367): the report used to sit behind a Task, the WEAK owner and a
        // main-actor hop; twice the app was killed 0.8 s after the push with not one
        // line from this path. Now the report is handed to CallKit here, before this
        // method returns, through the strongly held reporter; completion() is called
        // only from CallKit's own completion.
        func pushRegistry(_ registry: PKPushRegistry,
                          didReceiveIncomingPushWith payload: PKPushPayload,
                          for type: PKPushType,
                          completion: @escaping () -> Void) {
            guard type == .voIP else { completion(); return }
            let startNs: UInt64 = DispatchTime.now().uptimeNanoseconds
            let dict = (payload.dictionaryPayload as? [String: Any]) ?? [:]
            let event: PushEvent = PushKitProvider.classify(dict)
            let kind: Int = event.kindCode
            let owner: PushKitProvider? = self.owner
            let reporter: VoipCallReporter = self.reporter
            let log: ((String) -> Void)? = self.log
            // The registry's queue is `.main`, so this callback runs on the main
            // thread: the first line goes into the ring synchronously, and the
            // main-actor prepare step runs inline, with no hop.
            let prepared: ReportSpec? = MainActor.assumeIsolated { () -> ReportSpec? in
                let appState: Int = UIApplication.shared.applicationState.rawValue
                let rxLine: String = VoipPushDiagnostics.rxLine(
                    kind: kind, owner: owner != nil, initCount: PushKitProvider.initCount,
                    appState: appState, id8: event.id8)
                log?(rxLine)
                VoipPushDiagnostics.markPushInFlight(kind: kind)
                guard let owner, !event.isUnparsed else { return nil }
                return owner.prepare(event)
            }
            // No owner yet (the push arrived before the app state was built): a 1:1 call is reported as the
            // ringing call the payload describes and settled with the owner once it exists; everything else
            // is reported and ended as before.
            var early: Bool = false
            var spec: ReportSpec = PushKitProvider.resolveSpec(event: event, prepared: prepared)
            if prepared == nil, owner == nil, case .incoming(let incoming) = event {
                spec = PushKitProvider.earlyIncomingSpec(incoming, carConnected: self.carConnected?() ?? false)
                early = true
                earlyRings.ringReported(spec.uuid)
            }
            // A cancel push for a ring this delegate reported and the owner has not taken over yet: that ring
            // is ended here and marked, so that it is settled as a call that is over. With or without an owner:
            // an owner that was attached while the system was still answering the early report does not know
            // the call yet either. The push itself is reported (and ended) by its own spec below. With an owner that
            // spec already names the same call id, so the live early ring absorbs it as a duplicate and the cancel's
            // completion ends it: ending it here first would make that report ring a call that is over.
            if case .cancel(let cancel) = event, earlyRings.cancelArrived(cancel.callId) {
                if owner == nil {
                    reporter.reportCallEndedNow(uuid: cancel.callId, reason: .remoteEnded)
                }
                log?(VoipPushDiagnostics.earlyLine(kind: kind, verdict: VoipPushDiagnostics.earlyEnded))
            }
            let finalSpec: ReportSpec = spec
            let isEarly: Bool = early
            let late = LateFlag()
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .milliseconds(VoipPushDiagnostics.lateAfterMs)
            ) {
                guard !late.answered else { return }
                log?(VoipPushDiagnostics.lateLine(kind: kind, ms: VoipPushDiagnostics.lateAfterMs))
            }
            reporter.reportIncomingCallNow(
                uuid: finalSpec.uuid, callerName: finalSpec.callerName, hasVideo: finalSpec.hasVideo
            ) { outcome in
                PushKitProvider.onMain {
                    late.answered = true
                    let reportMs: Int = PushKitProvider.elapsedMs(since: startNs)
                    log?(VoipPushDiagnostics.reportLine(
                        kind: kind, outcome: outcome, ms: reportMs,
                        id8: VoipPushDiagnostics.id8(finalSpec.uuid.uuidString)))
                    if let reason = finalSpec.endReason {
                        reporter.reportCallEndedNow(uuid: finalSpec.uuid, reason: reason)
                    }
                    if prepared != nil, let owner {
                        MainActor.assumeIsolated {
                            owner.afterReport(event, finalSpec, outcome)
                        }
                    }
                    log?(VoipPushDiagnostics.doneLine(
                        kind: kind, ok: outcome.ok, ms: PushKitProvider.elapsedMs(since: startNs)))
                    // The report is with CallKit: nothing of this push is left to be interrupted.
                    VoipPushDiagnostics.clearPushInFlight()
                    completion()
                    if isEarly {
                        // A cancel push may have come while the system was answering: the ring is ended now
                        // that the system knows it.
                        if self.earlyRings.wasCancelled(finalSpec.uuid) {
                            reporter.reportCallEndedNow(uuid: finalSpec.uuid, reason: .remoteEnded)
                        }
                        // The owner may have been attached while CallKit was answering.
                        self.settle(EarlyPush(event: event, spec: finalSpec, outcome: outcome))
                    }
                }
            }
            // With no owner nothing of the app can act on this push (answer, decline, the socket): build the
            // app state, as a launch with no window does.
            if owner == nil { requestBoot() }
        }
    }

    /// Run `body` on main: inline when already there (CallKit usually answers on
    /// the provider's delegate queue, which is main here), otherwise async.
    fileprivate static func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.async { body() }
        }
    }

    fileprivate static func elapsedMs(since startNs: UInt64) -> Int {
        let now: UInt64 = DispatchTime.now().uptimeNanoseconds
        return now > startNs ? Int((now - startNs) / 1_000_000) : 0
    }

    /// The registry and its delegate, created at the very start of the launch (before any scene or the app
    /// state exist) with the strongly held reporter: a VoIP push that wakes the process is delivered to a
    /// delegate that reports it at once. `PushKitProvider.init` later attaches the owner to this same
    /// registry. Main thread, once per process; a second call changes nothing.
    ///
    /// `carConnected` tells whether a car is connected (it decides the video flag of a ring reported with no
    /// owner); `bootApp` builds the app state when a push arrives with no owner (a launch with no window).
    public static func installEarlyRegistry(reporter: VoipCallReporter, log: ((String) -> Void)?,
                                            carConnected: (() -> Bool)? = nil, bootApp: (() -> Void)? = nil) {
        #if canImport(PushKit) && os(iOS)
        guard sharedRegistry == nil else { return }
        let state: Int = MainActor.assumeIsolated { UIApplication.shared.applicationState.rawValue }
        log?(VoipPushDiagnostics.bootLine(appState: state))
        if let previous = VoipPushDiagnostics.takePreviousInFlight() {
            log?(VoipPushDiagnostics.previousLine(kind: previous.kind, ageSec: previous.ageSec))
        }
        let delegate = Delegate(reporter: reporter)
        delegate.log = log
        delegate.carConnected = carConnected
        delegate.bootApp = bootApp
        let registry = PKPushRegistry(queue: .main)
        sharedDelegate = delegate
        sharedRegistry = registry
        registry.delegate = delegate
        registry.desiredPushTypes = [.voIP]
        log?(VoipPushDiagnostics.initLine(count: 0, site: VoipPushDiagnostics.siteLaunch))
        #endif
    }

    public init(reporter: VoipCallReporter,
                log: ((String) -> Void)?,
                onTokenUpdate: @escaping TokenHandler,
                prepare: @escaping PrepareHandler,
                afterReport: @escaping AfterReportHandler) {
        self.reporter = reporter
        self.onTokenUpdate = onTokenUpdate
        self.prepare = prepare
        self.afterReport = afterReport
        PushKitProvider.initCount += 1
        if let registry = PushKitProvider.sharedRegistry, let delegate = PushKitProvider.sharedDelegate {
            delegate.owner = self
            delegate.reporter = reporter
            delegate.log = log
            registry.delegate = delegate
            delegate.ownerAttached()
        } else {
            let delegate = Delegate(reporter: reporter)
            delegate.owner = self
            delegate.log = log
            let registry = PKPushRegistry(queue: .main)
            PushKitProvider.sharedDelegate = delegate
            PushKitProvider.sharedRegistry = registry
            // Delegate first, push types second (Apple's order).
            registry.delegate = delegate
            registry.desiredPushTypes = [.voIP]
        }
        log?(VoipPushDiagnostics.initLine(count: PushKitProvider.initCount, site: VoipPushDiagnostics.siteRegistry))
        PushKitProvider.startTokenStateReports()
    }

    /// Seconds between two `voip tok present=` lines.
    fileprivate static let tokenStateIntervalSeconds: TimeInterval = 900
    private static var tokenStateTimer: Timer?

    /// One line shortly after the registration and then at a fixed interval: whether the device holds a
    /// VoIP token, and the app and system state that decide whether a push is delivered. Read together with
    /// `voip rx` it tells a push that never reached the delegate from a line that was never shipped.
    /// Main thread only; started once per process.
    private static func startTokenStateReports() {
        guard tokenStateTimer == nil else { return }
        let emit: () -> Void = {
            guard let registry = PushKitProvider.sharedRegistry else { return }
            let token: Data? = registry.pushToken(for: .voIP)
            let present: Bool = token != nil
            let tokenHash: String? = token.map { VoipPushDiagnostics.tokenHash8($0) }
            let line: String = MainActor.assumeIsolated {
                let app = UIApplication.shared
                return VoipPushDiagnostics.tokenStateLine(
                    present: present, appState: app.applicationState.rawValue,
                    refreshStatus: app.backgroundRefreshStatus.rawValue,
                    lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, hash8: tokenHash)
            }
            PushKitProvider.sharedDelegate?.log?(line)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { emit() }
        tokenStateTimer = Timer.scheduledTimer(withTimeInterval: tokenStateIntervalSeconds, repeats: true) { _ in
            emit()
        }
    }
    #endif
}

/// W-VOIPSYNC (2026-10-08) — what the PushKit delegate needs from CallKit, called
/// synchronously from the PushKit callback. `CallKitProvider` implements it with
/// the same ledger as its async `reportIncomingCall`, so a later report of the
/// same uuid from the WS path stays a labelled duplicate.
public protocol VoipCallReporter: AnyObject {
    /// Hand the report to CallKit before returning; `completion` once CallKit has
    /// answered, on any queue.
    func reportIncomingCallNow(uuid: UUID, callerName: String, hasVideo: Bool,
                               completion: @escaping (PushKitProvider.ReportOutcome) -> Void)
    /// End a reported call at once (cancel push, placeholder), synchronously.
    func reportCallEndedNow(uuid: UUID, reason: CallEndReason)
    /// Change the name and video flag of a call that is already reported (a push reported before the app
    /// could resolve the caller).
    func updateReportedCall(uuid: UUID, callerName: String, hasVideo: Bool)
}

extension VoipCallReporter {
    public func updateReportedCall(uuid: UUID, callerName: String, hasVideo: Bool) {}
}

/// W-VOIPSYNC (2026-10-08) — the `voip` diagnostic lines (tag "call"). Every shape
/// is pinned by `VoipPushSyncReportTests` and checked against the phone-log
/// shipper's vocabulary gate by `scripts/test_ship_ios_voip_vocab.py` (keep the
/// two in sync with this file). Read together they settle the next PushKit kill in
/// one look: no `voip rx` before the kill = PushKit never called the delegate;
/// `owner=0` = the provider was gone; `init` above 1 = a second registration;
/// `rx` without `report` = killed while CallKit had the report.
public enum VoipPushDiagnostics {

    /// A report CallKit has not answered after this long gets a `voip late` line.
    public static let lateAfterMs: Int = 2000

    /// `site=` of `voip init`: 1 = PushKitProvider.init, 2 = AppState.initialize().
    public static let siteRegistry: Int = 1
    public static let siteAppInitialize: Int = 2
    /// `site=3` of `voip init`: the registry created at the start of the launch (count 0).
    public static let siteLaunch: Int = 3

    /// `verdict=` of `voip early`: what the app decided about a push that was reported before it existed.
    public static let earlyKept: Int = 0
    public static let earlyEnded: Int = 1
    public static let earlyReplaced: Int = 2

    /// First line of a launch: the application state it started in (2 = background, a push or a system relaunch).
    /// A push arrived with no owner and the app state is built for it (a launch with no window).
    public static let sitePushNoOwner: Int = 4
    public static func pushBootLine(appState: Int) -> String {
        "voip boot st=" + String(appState) + " site=" + String(sitePushNoOwner)
    }

    public static func bootLine(appState: Int) -> String {
        "voip boot st=" + String(appState) + " site=" + String(siteLaunch)
    }

    /// The previous process ended while it was handling a push: `kind` as in `voip rx`, `ageSec` the time between
    /// that push and this launch.
    public static func previousLine(kind: Int, ageSec: Int) -> String {
        "voip lost kind=" + String(kind) + " age=" + String(ageSec)
    }

    /// A push reported before the app state existed was settled with it (see `earlyKept`, `earlyEnded`, `earlyReplaced`).
    public static func earlyLine(kind: Int, verdict: Int) -> String {
        "voip pending kind=" + String(kind) + " verdict=" + String(verdict)
    }

    private static let inFlightKey: String = "qa.voip.inflight"

    /// Written at the start of every push, removed once its report is with CallKit. A process that ends in between
    /// leaves it, and the next launch reports it (`takePreviousInFlight`).
    public static func markPushInFlight(kind: Int) {
        let stamp: Int = Int(Date().timeIntervalSince1970)
        UserDefaults.standard.set(String(kind) + ":" + String(stamp), forKey: inFlightKey)
    }

    public static func clearPushInFlight() {
        UserDefaults.standard.removeObject(forKey: inFlightKey)
    }

    /// The push the previous process was handling when it ended, if any; removes the mark.
    public static func takePreviousInFlight(now: Date = Date()) -> (kind: Int, ageSec: Int)? {
        guard let raw = UserDefaults.standard.string(forKey: inFlightKey) else { return nil }
        UserDefaults.standard.removeObject(forKey: inFlightKey)
        let parts: [Substring] = raw.split(separator: ":")
        guard parts.count == 2, let kind = Int(parts[0]), let stamp = Int(parts[1]) else { return nil }
        return (kind, max(0, Int(now.timeIntervalSince1970) - stamp))
    }

    /// First line of the PushKit callback. `appState` is
    /// `UIApplication.State.rawValue` (0 active, 1 inactive, 2 background).
    public static func rxLine(kind: Int, owner: Bool, initCount: Int, appState: Int, id8: String?) -> String {
        let ownerFlag: String = owner ? "1" : "0"
        var line: String = "voip rx kind=" + String(kind) + " owner=" + ownerFlag
        line += " init=" + String(initCount) + " state=" + String(appState)
        if let id8 { line += " call8=" + id8 }
        return line
    }

    public static func initLine(count: Int, site: Int) -> String {
        "voip init count=" + String(count) + " site=" + String(site)
    }

    /// `AppState.initialize()` ran again and kept the registration it already had.
    public static func initSkippedLine() -> String {
        "voip init skip=1 site=" + String(siteAppInitialize)
    }

    /// No CallKit reporter: PushKit was NOT registered (cannot happen on iOS).
    public static func initNoReporterLine() -> String {
        "voip init count=0 site=" + String(siteRegistry)
    }

    /// CallKit's answer to the report.
    public static func reportLine(kind: Int, outcome: PushKitProvider.ReportOutcome, ms: Int, id8: String?) -> String {
        let okFlag: String = outcome.ok ? "1" : "0"
        let dupFlag: String = outcome.duplicate ? "1" : "0"
        var line: String = "voip report kind=" + String(kind) + " ok=" + okFlag
        line += " code=" + String(outcome.code) + " dup=" + dupFlag + " ms=" + String(ms)
        if let id8 { line += " call8=" + id8 }
        return line
    }

    /// Right before PushKit's completion.
    public static func doneLine(kind: Int, ok: Bool, ms: Int) -> String {
        let okFlag: String = ok ? "1" : "0"
        return "voip done kind=" + String(kind) + " ok=" + okFlag + " ms=" + String(ms)
    }

    public static func lateLine(kind: Int, ms: Int) -> String {
        "voip late kind=" + String(kind) + " ms=" + String(ms)
    }

    /// A VoIP token arrived from PushKit; `length` is its byte count, never its content. `hash8` is the
    /// short digest of the token (see `tokenHash8`), shipped when known.
    public static func tokenReceivedLine(length: Int, appState: Int, hash8: String? = nil) -> String {
        var line: String = "voip tok new len=" + String(length) + " st=" + String(appState)
        if let hash8 { line += " h8=" + hashWord(hash8) }
        return line
    }

    /// PushKit invalidated the VoIP token: the device holds none.
    public static func tokenLostLine(appState: Int) -> String {
        "voip tok none st=" + String(appState)
    }

    /// The device's VoIP token state. `mode` is `UIBackgroundRefreshStatus.rawValue`
    /// (0 restricted, 1 denied, 2 available); `low` is Low Power Mode.
    public static func tokenStateLine(present: Bool, appState: Int, refreshStatus: Int, lowPower: Bool,
                                      hash8: String? = nil) -> String {
        var line: String = "voip tok present=" + (present ? "1" : "0") + " st=" + String(appState)
            + " mode=" + String(refreshStatus) + " low=" + (lowPower ? "1" : "0")
        if let hash8 { line += " h8=" + hashWord(hash8) }
        return line
    }

    /// Outcome of posting the VoIP token to the server: `http` is the status code (0 = no response).
    public static func tokenSentLine(http: Int, hash8: String) -> String {
        "voip tok sent http=" + String(http) + " h8=" + hashWord(hash8)
    }

    /// What a line prints for a digest: the digest, or "none" when there is none (a token that was not valid
    /// hex), so the key never stands with an empty value.
    static func hashWord(_ hash8: String) -> String {
        hash8.isEmpty ? "none" : hash8
    }

    /// First 4 bytes of the SHA-256 of the token, as 8 lower-case hex characters: a short digest by which two
    /// log lines about the same token can be matched without the token itself.
    public static func tokenHash8(_ token: Data) -> String {
        SHA256.hash(data: token).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// `tokenHash8` for a token in hex form; "" when it is not valid hex.
    public static func tokenHash8(hex: String) -> String {
        var bytes: [UInt8] = []
        var index: String.Index = hex.startIndex
        while index < hex.endIndex {
            guard let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
                  let byte = UInt8(hex[index..<next], radix: 16) else { return "" }
            bytes.append(byte)
            index = next
        }
        return tokenHash8(Data(bytes))
    }

    /// The first 8 characters of an id, lower-cased (the server journal's form),
    /// only when they are all hex (a uuid today); nil otherwise, so no free text
    /// reaches the line. Shipped as `call8=`: the shipper keeps that key's value
    /// even when all eight are digits, where `id=` would be masked as a phone
    /// number.
    public static func id8(_ id: String) -> String? {
        let head = String(id.prefix(8))
        guard head.count == 8, head.allSatisfy({ $0.isHexDigit }) else { return nil }
        return head.lowercased()
    }
}
