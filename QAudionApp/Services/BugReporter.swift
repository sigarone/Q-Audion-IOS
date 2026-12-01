import Foundation
import UIKit
import QAudionEngine

/// W559 — Cross-platform bug report service.
///
/// **Triggers:**
///   - Manual: the "Segnala un problema" row in Settings, or the report button on the
///     1:1 and group call screens → overlay sheet. No hidden gesture opens it.
///   - Auto: 2+ errors with the same tag in monitored categories within 60s → silent upload
///     (only while the diagnostics opt-in is on), with nothing shown to the user.
///
/// **Capture:** one screenshot taken at the moment the report button is tapped, and the
/// log tail at trigger time, extended at send time (the sheet can stay up for a while):
/// the uploaded image is that single screenshot, the log covers from `logWindowMinutes`
/// before the trigger up to the send.
///
/// **API constraint (CLAUDE.md rule #16):** never takes `AppState` as a parameter type.
/// All AppState values are accessed via closures injected from `AppState.initialize()`.
@MainActor
public final class BugReporter: ObservableObject {

    public static let shared = BugReporter()

    // MARK: - Closure types (no AppState in signature)

    public typealias TokenProvider = @MainActor () -> String?
    public typealias ServerUrlProvider = () -> String
    /// W561 — the callId of whatever call (1:1 or group) is active right now,
    /// or nil. Populates the server's `call_id` form field (already accepted
    /// by `reports.SubmitInput` — previously never populated by ANY client,
    /// so a report never self-identified which call it was about) — lets a
    /// report be correlated against `qa-logs.ps1`/`tune-report.py` without
    /// the user having to separately state which call they mean.
    public typealias ActiveCallIdProvider = @MainActor () -> String?
    /// W561 — a compact JSON snapshot (call state, roster, WS connection
    /// state) built entirely inside AppState (primitives across the
    /// boundary — a String, per CLAUDE.md rule #16) and folded into the
    /// report's encrypted body so the report is self-contained: readable
    /// evidence of what the app's OWN state was at trigger time, not just a
    /// screenshot + free-text log tail. See `AppState.buildDiagSnapshotJSON`.
    public typealias DiagSnapshotProvider = @MainActor () -> String

    // MARK: - Published state (SwiftUI overlay observes these)

    @Published public private(set) var isShowingOverlay: Bool = false
    @Published public private(set) var pendingReport: PendingReport?

    // MARK: - Pending report model

    public struct PendingReport {
        /// The one screenshot of the report, taken at trigger time and never replaced.
        public var screenshot: UIImage?
        /// Trigger-time log tail, as a raw (unredacted) copy of the ring; at send time it is
        /// replaced by the longer window. W-REPORTFREEZE: kept as entries, not as text, so the
        /// expensive redaction runs off the main actor (`BugReportAssembler`).
        var logEntries: [LiveLogRawEntry]
        public let trigger: String
        public let capturedAt: Date
        /// Extra plaintext multipart fields (abuse reports: the reported
        /// user/group id so triage can act without decrypting the body).
        /// Defaulted so the existing 4-argument call sites keep compiling.
        public var extraFields: [String: String] = [:]
        /// How a manual report was opened (`TriggerSource.rawValue`; 0 = not manual).
        public var source: Int = 0
        /// Filled at send time, for the report's own "report" block.
        public var sendDelayMs: Int = 0
        public var logWindowMinutes: Double = 0
        public var screenshotCount: Int = 0
        /// The user's choice on the log attachment (the checkbox of the sheet, on by default). When off
        /// no log line is sent and the snapshot drops its quoted log lines.
        public var attachLogs: Bool = true
        /// The log lines this report carries (none when the user declined them).
        var attachedLogEntries: [LiveLogRawEntry] { attachLogs ? logEntries : [] }
    }

    /// How a manual report was opened. Logged (`trig src=<n>`) and used to pick the host of the sheet.
    /// Raw values 1 and 2 belonged to the retired hidden gestures and are not reused.
    public enum TriggerSource: Int {
        /// The visible "Segnala un problema" row in Settings.
        case settings = 3
        /// The report button on the 1:1 call screens.
        case inCall = 4
        /// The report button on the group call screen. Its sheet is hosted by that screen, because the
        /// group call is shown in a full-screen cover that a sheet of the root view cannot appear over.
        case inGroupCall = 5
    }

    /// Minutes of log before the trigger that a report carries; group calls ask for more
    /// (`setLogWindowProvider`).
    public typealias LogWindowProvider = @MainActor () -> Double
    public static let defaultLogWindowMinutes: Double = 2

    // MARK: - Private state

    private var getToken: TokenProvider?
    private var getServerUrl: ServerUrlProvider?
    private var getActiveCallId: ActiveCallIdProvider?
    private var getDiagSnapshot: DiagSnapshotProvider?

    /// W561 — admin X25519 pubkey cache (fetched once, reused for the
    /// process lifetime). Mirrors Android's `cachedAdminPubKey`. No
    /// `@Volatile`/lock needed — this whole class is `@MainActor`.
    private var cachedAdminPubKeyHex: String?

    private var getLogWindowMinutes: LogWindowProvider?

    /// W-RETRYAFTER (2026-10-03) -- reports waiting for the server. A report the user took the
    /// trouble to write used to be thrown away on the first failed upload (a 429 from the
    /// per-IP limiter, a 5xx, a dropped connection: one attempt, one log line, gone). Now it
    /// stays here, in memory, until the server takes it. Bounded: a report holds a screenshot
    /// and a log window, so only `maxQueuedReports` wait at once; when a new one arrives
    /// beyond that the OLDEST is dropped, with a log line.
    ///
    /// `callId` and `diagSnapshot` are fixed when the report is QUEUED and travel with it: a
    /// report kept for a retry 30-300+ s later must still say which call it was about and what
    /// the app's state was at trigger time, not the call (and state) the user is in by then.
    /// The token and the server URL are different: they are read again on every attempt, so a
    /// retry never uses a token that was refreshed or revoked in the meantime.
    ///
    /// Each entry is also kept on disk (`BugReportDiskQueue`) from the moment it is queued until the server takes it or it is given
    /// up, so a report survives the app being killed. `attempts` counts the attempts of this run, `totalAttempts` all of them;
    /// `notBefore` is set only on an entry read back from disk (the back-off since its last attempt).
    struct QueuedReport {
        var id = UUID()
        let report: PendingReport
        let note: String
        let callId: String
        let diagSnapshot: String
        /// The account signed in when the report was queued ("" when none). Read once, here, like the call id.
        var account: String = ""
        var attempts: Int = 0
        var totalAttempts: Int = 0
        var queuedAt: Date = Date()
        var notBefore: Date?
    }
    private var queuedReports: [QueuedReport] = []
    /// The signed-in account now ("" when none). A test replaces it.
    var accountProvider: () -> String = { TokenVault.loadUserId() ?? "" }
    /// The queue on disk; nil for the reporter of a unit test that does not ask for one.
    private var store: BugReportDiskQueue?
    /// The uploader's "do not send before" window (the server's `Retry-After`, else a
    /// schedule), shared by every report.
    private var uploadPause = UploadPause()
    private var isDrainingUploads: Bool = false
    /// The wake-up that starts a drain when the earliest back-off of an entry read back from disk has passed. The drain itself
    /// never waits for a back-off (a report sent meanwhile must go out at once); a drain that starts cancels this.
    private var wakeTask: Task<Void, Never>?
    /// Counts the times the account queue was wiped: a read of the disk that began before a wipe is never adopted.
    private var wipeGeneration: Int = 0
    static let maxQueuedReports: Int = 3
    /// Attempts per report before it is given up (explicitly logged): with the pause schedule
    /// (30 s doubling to 300 s, or the server's own hint) that is well over ten minutes.
    static let maxUploadAttempts: Int = 6

    /// Auto-detection error event buffer per tag.
    private var errorEvents: [String: [(Date, String)]] = [:]
    private let monitoredTags: Set<String> = ["call", "crypto", "audio", "network", "security"]
    private var autoCooldownUntil: Date = .distantPast

    private init() {
        store = BugReportDiskQueue(directory: BugReportDiskQueue.defaultDirectory())
    }

    /// A reporter of its own for unit tests, so they never touch `shared`. Production code
    /// uses `shared` only.
    init(forTesting: Void) {}

    /// Same, with a queue on disk in `queueDirectory`.
    init(forTesting: Void, queueDirectory: URL) {
        store = BugReportDiskQueue(directory: queueDirectory)
    }

    /// Test seam: stands in for `attemptUpload` (no network). nil in production.
    var attemptOverride: (@MainActor (QueuedReport) async -> UploadAttemptOutcome)?

    // MARK: - Configuration

    public func configure(
        getToken: @escaping TokenProvider,
        getServerUrl: @escaping ServerUrlProvider,
        getActiveCallId: @escaping ActiveCallIdProvider,
        getDiagSnapshot: @escaping DiagSnapshotProvider
    ) {
        self.getToken = getToken
        self.getServerUrl = getServerUrl
        self.getActiveCallId = getActiveCallId
        self.getDiagSnapshot = getDiagSnapshot
        ReportNetworkProbe.shared.start()
        // Reports that an earlier run left on disk are tried again now that a token and a server URL can be read.
        resumePendingUploads()
    }

    /// Group calls carry a longer log window (see `AppState.bugReportLogWindowMinutes`).
    public func setLogWindowProvider(_ provider: @escaping LogWindowProvider) {
        getLogWindowMinutes = provider
    }

    // MARK: - Auto-detection

    public func onError(tag: String, message: String) {
        guard monitoredTags.contains(tag) else { return }
        let now = Date()
        var events = errorEvents[tag] ?? []
        events.append((now, message))
        // Prune events older than 60s
        let cutoff = now.addingTimeInterval(-60.0)
        events = events.filter { $0.0 > cutoff }
        errorEvents[tag] = events
        guard events.count >= 2 else { return }
        guard now > autoCooldownUntil else { return }
        autoCooldownUntil = now.addingTimeInterval(30.0)
        errorEvents[tag] = []
        triggerAuto(tag: tag)
    }

    // MARK: - Trigger paths

    /// Opens the report sheet. Called by the Settings row and by the in-call report buttons.
    public func requestReport(source: TriggerSource) {
        RTLog.info("bugreport", "trig src=\(source.rawValue)")
        triggerManual(source: source)
    }

    private func triggerManual(source: TriggerSource) {
        // A second tap while the sheet is up must not replace the report the user
        // is looking at (its screenshot and log tail are the ones being described).
        guard !isShowingOverlay else { return }
        // W-DIAGOVERRIDE (2026-08-13, user's explicit call): diagnostic
        // capture must work in EVERY situation, even while
        // ScreenshotLockService's secure UITextField sentinel is installed
        // on the key window. That sentinel is the standard iOS "FLAG_SECURE
        // equivalent" trick (see ScreenshotLockService's own kdoc) — it
        // doesn't just block the OS screenshot gesture, it blanks ANY
        // in-process render of that window, including this class's own
        // `captureScreen()` → `window.drawHierarchy(in:afterScreenUpdates:)`. That's why the
        // debug capture stopped producing a usable screenshot
        // on screens reached from a screenshot-locked chat (e.g. the mesh
        // sheet): the lock silently blanked the diagnostic image too.
        // Bypass it for the duration of this ONE capture, then restore
        // immediately — this does not weaken the protection outside the
        // capture instant. Debug-only escape hatch; will be revisited
        // before production per the user's own note that this won't stay
        // permanent.
        // 2026-09-12: the bypass is
        // dev/TestFlight-only. A store build captures without unlocking —
        // a blank image on a screenshot-locked screen is the correct
        // behaviour for a product marketed on screenshot protection.
        let screenshot = captureScreenForReport()
        let logEntries = ReportLogSupport.infoAndAbove(RuntimeLogSink.shared.recentRawEntries(minutes: currentLogWindowMinutes()))
        var report = PendingReport(
            screenshot: screenshot,
            logEntries: logEntries,
            trigger: "manual",
            capturedAt: Date()
        )
        report.source = source.rawValue
        pendingReport = report
        isShowingOverlay = true
    }

    /// The screenshot for a manual report (trigger time), with the
    /// dev/TestFlight-only screenshot-lock bypass described in `triggerManual`.
    private func captureScreenForReport() -> UIImage? {
        #if QAUDION_DEV_TOOLS
        let held = ScreenshotLockService.suspendAll()
        let screenshot = captureScreen()
        ScreenshotLockService.resume(held)
        return screenshot
        #else
        return captureScreen()
        #endif
    }

    /// Minutes of log before the trigger (at least the historical 2).
    private func currentLogWindowMinutes() -> Double {
        let requested = getLogWindowMinutes?() ?? Self.defaultLogWindowMinutes
        return max(Self.defaultLogWindowMinutes, min(requested, 10))
    }

    private func triggerAuto(tag: String) {
        // 2026-09-12: the automatic
        // report is diagnostic egress the user never asked for, so it is
        // gated on the same diagnostics opt-in (default OFF) the privacy
        // manifest and both privacy policies describe. The manual path
        // stays: it ends in an explicit "Invia report" tap.
        guard TelemetryService.isEnabled else {
            RTLog.info("bugreport", "auto report suppressed (diagnostics opt-in OFF): " + tag)
            return
        }
        let logEntries = ReportLogSupport.infoAndAbove(RuntimeLogSink.shared.recentRawEntries(minutes: 2.0))
        let report = PendingReport(
            screenshot: nil,
            logEntries: logEntries,
            trigger: "auto",
            capturedAt: Date()
        )
        // Upload silently without showing the overlay sheet.
        Task {
            await uploadReport(report: report, note: "auto-detected: " + tag)
        }
    }

    // MARK: - Abuse report (App Store 1.2 / Play UGC)

    /// User-initiated report of another user, message or group — the
    /// "Segnala" that must sit next to "Blocca". Reuses the E2EE report
    /// pipeline (`trigger=abuse`, server `reports.TriggerAbuse`): the
    /// category, note and reported ids travel in the encrypted body, the
    /// reported ids ALSO travel as plaintext form fields so triage can
    /// route without decrypting. No log tail, no screenshot, no consent
    /// gate — the user is explicitly asking for this to be sent.
    ///
    /// Never carries message content: the report is built here from the
    /// category, the ids, the name and the user's own note, and nothing else
    /// (the dialogs tell the user so). Keep it that way.
    func reportAbuse(reportedUserId: String?,
                     reportedGroupId: String?,
                     reportedName: String,
                     category: AbuseReportCategory,
                     note: String) {
        let categoryValue: String = category.wireValue
        var fields: [String: String] = ["report_category": categoryValue]
        if let u = reportedUserId, !u.isEmpty { fields["reported_user_id"] = u }
        if let g = reportedGroupId, !g.isEmpty { fields["reported_group_id"] = g }
        var report = PendingReport(screenshot: nil, logEntries: [], trigger: "abuse", capturedAt: Date())
        report.extraFields = fields
        var lines: [String] = ["ABUSE REPORT", "category=" + categoryValue]
        if let u = reportedUserId, !u.isEmpty { lines.append("reported_user_id=" + u) }
        if let g = reportedGroupId, !g.isEmpty { lines.append("reported_group_id=" + g) }
        lines.append("reported_name=" + reportedName)
        if !note.isEmpty { lines.append("note=" + note) }
        let body = lines.joined(separator: "\n")
        Task {
            await uploadReport(report: report, note: body)
        }
    }

    // MARK: - Send (called by overlay UI)

    public func send(note: String, attachLogs: Bool = true, attachScreenshot: Bool = true) {
        guard var report = pendingReport else { return }
        report.attachLogs = attachLogs
        // The user's choice on the screenshot (the checkbox of the sheet, on by default): declined, the image taken at
        // trigger time is dropped here and never reaches the assembler, so nothing of it is sent.
        if !attachScreenshot { report.screenshot = nil }
        isShowingOverlay = false
        pendingReport = nil
        let capturedNote = note
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // The sheet can stay up for many seconds: refresh the log window at SEND
            // time so it also covers what happened after the trigger.
            let resampled = self.withLogsRefreshedAtSend(report)
            RTLog.info("bugreport", "report send age=\(resampled.sendDelayMs) min=\(Int(resampled.logWindowMinutes.rounded(.up))) count=\(resampled.screenshotCount)")
            await self.uploadReport(report: resampled, note: capturedNote)
        }
    }

    /// The trigger-time report with its log window extended up to now. The
    /// screenshot taken at trigger time is kept as is; no new capture is made.
    func withLogsRefreshedAtSend(_ report: PendingReport) -> PendingReport {
        var out = report
        let sinceTrigger = max(0, Date().timeIntervalSince(report.capturedAt))
        let windowMinutes = currentLogWindowMinutes() + sinceTrigger / 60
        let logEntries = ReportLogSupport.infoAndAbove(RuntimeLogSink.shared.recentRawEntries(minutes: windowMinutes))
        if !logEntries.isEmpty { out.logEntries = logEntries }
        out.screenshotCount = report.screenshot == nil ? 0 : 1
        out.sendDelayMs = Int((sinceTrigger * 1000).rounded())
        out.logWindowMinutes = windowMinutes
        return out
    }

    public func dismiss() {
        isShowingOverlay = false
        pendingReport = nil
    }

    // MARK: - Upload

    /// W561 — fetch the admin X25519 pubkey (lazy, cached for the process
    /// lifetime). Mirrors Android's `BugReporter.fetchAdminPubKey`. Returns
    /// nil on any failure — the caller aborts rather than falling back to
    /// plaintext (this is the fix for the exact gap that used to exist:
    /// this class previously had NO E2EE path at all, always plaintext, to
    /// the legacy `/api/v1/bugreport` endpoint).
    private func fetchAdminPubKey(serverUrl: String, token: String) async -> AdminPubKeyResult {
        if let cached = cachedAdminPubKeyHex { return .key(cached) }
        guard let url = URL(string: serverUrl + "/api/v1/report-pubkey") else { return .failed }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        // W-AUXPIN: keep the 60 s idle timeout this request always had under
        // URLSession.shared — the pinned session's configuration carries the
        // REST client's 15 s (IOS-E2), and a per-request value takes
        // precedence over it. Behaviour-preserving, not a tuning change.
        request.timeoutInterval = 60
        do {
            // W-AUXPIN: cert-pinned session (same delegate/pins as the REST
            // client) instead of URLSession.shared, so this bearer-token GET
            // is pinned.
            let (data, response) = try await PinnedURLSession.auxiliary(for: serverUrl).data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let http = response as? HTTPURLResponse
                RTLog.warn("bugreport", "report-pubkey fetch failed")
                // W-RETRYAFTER: a throttle, a 5xx or an auth hiccup is worth another try later;
                // only a status that condemns the request is final.
                if UploadRetryPolicy.verdict(status: http?.statusCode) == .keep {
                    return .retry(status: http?.statusCode,
                                  retryAfter: http?.value(forHTTPHeaderField: "Retry-After"))
                }
                return .failed
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let hex = obj["public_key"] as? String, !hex.isEmpty else {
                RTLog.warn("bugreport", "report-pubkey response unparseable")
                return .failed
            }
            cachedAdminPubKeyHex = hex
            return .key(hex)
        } catch {
            RTLog.warn("bugreport", "report-pubkey fetch exception: " + error.localizedDescription)
            return .retry(status: nil, retryAfter: nil)
        }
    }

    /// The cached admin public key (hex), fetched when absent; nil when it cannot be had now.
    /// Used by the diagnostics responder, which never falls back to plaintext.
    func adminPubKeyForPeerDiag(serverUrl: String, token: String) async -> String? {
        if case .key(let hex) = await fetchAdminPubKey(serverUrl: serverUrl, token: token) { return hex }
        return nil
    }

    /// W-RETRYAFTER -- how the admin-pubkey fetch ended.
    private enum AdminPubKeyResult {
        case key(String)
        /// Worth another try after the pause (`UploadRetryPolicy` says keep).
        case retry(status: Int?, retryAfter: String?)
        case failed
    }

    /// W-RETRYAFTER -- how one upload attempt ended.
    enum UploadAttemptOutcome {
        /// The server took the report.
        case done
        /// Nothing more to try (no token/URL, nothing to assemble, a rejected report).
        case abandon
        /// Keep the report and try again after the pause.
        case retry(status: Int?, retryAfter: String?)
    }

    /// W561 — E2EE upload to `/api/v1/report`, replacing the old plaintext
    /// POST to `/api/v1/bugreport`. Same per-field-ephemeral-key scheme as
    /// Android's `BugReporter.kt.uploadReport` (see `ReportCrypto`'s kdoc):
    /// body/logs/screenshot are each encrypted independently, so a
    /// compromised ephemeral key for one field never exposes another.
    ///
    /// The "body" plaintext folds in BOTH the user's free-text note AND a
    /// structured diagnostic JSON snapshot (call id/state/roster, WS
    /// connection state — see `DiagSnapshotProvider`'s kdoc) so a report is
    /// self-contained evidence of app state at trigger time, not just a
    /// screenshot the reader has to interpret cold.
    ///
    /// W-RETRYAFTER (2026-10-03): this is now the entry point of a small bounded queue, not a
    /// single shot. The report is queued, then the queue is drained one report at a time,
    /// never before the uploader's pause (the server's `Retry-After`) has passed; a failure
    /// that is not the report's fault (429/503/5xx/auth/network) keeps it for another try.
    func uploadReport(report: PendingReport, note: String) async {
        if queuedReports.count >= Self.maxQueuedReports {
            let oldest = queuedReports.removeFirst()
            store?.remove(id: oldest.id.uuidString)
            RTLog.warn("bugreport", "report dropped why=overflow trig=" + Self.triggerToken(oldest.report.trigger))
        }
        // The call the report is about and the app's state are read ONCE, here, at trigger/send
        // time (see `QueuedReport`); every retry sends exactly these.
        let entry = QueuedReport(
            report: report,
            note: note,
            callId: getActiveCallId?() ?? "",
            diagSnapshot: Self.addingReportBlock(to: getDiagSnapshot?() ?? "", report: report),
            account: accountProvider()
        )
        queuedReports.append(entry)
        await persist(entry)
        await drainQueue()
    }

    /// The queue is drained one report at a time; a report queued while it runs is picked up by it. Returns when the
    /// queue is empty, when only entries that wait for their back-off are left (a wake-up starts the drain again), or when the
    /// task is cancelled.
    func drainQueue() async {
        // One drain loop at a time.
        guard !isDrainingUploads else { return }
        isDrainingUploads = true
        // A drain that runs now supersedes a pending wake-up (one is scheduled again when this drain ends with entries waiting).
        wakeTask?.cancel()
        wakeTask = nil
        defer { isDrainingUploads = false }

        while !queuedReports.isEmpty {
            if Task.isCancelled { return }
            // An entry read back from disk waits for its back-off; the others are not held by it. The drain never sleeps for a
            // back-off: it ends and a wake-up starts it again, so a report queued meanwhile is sent at once.
            let nowDate = Date()
            guard let next = queuedReports.first(where: { ($0.notBefore ?? Date.distantPast) <= nowDate }) else {
                scheduleWakeUp(for: queuedReports.compactMap { $0.notBefore }.min(), now: nowDate)
                return
            }
            // The diagnostics opt-in is re-read on EVERY pass, not only when the report was
            // triggered: a kept report is retried minutes later, and an automatic one the user
            // has since opted out of must not leave the phone.
            if Self.isConsentWithdrawn(for: next.report, diagnosticsEnabled: TelemetryService.isEnabled) {
                removeQueuedReport(matching: next)
                RTLog.info("bugreport", "report dropped why=consent trig=" + Self.triggerToken(next.report.trigger))
                continue
            }
            let now = ProcessInfo.processInfo.systemUptime
            if uploadPause.isPaused(now: now) {
                let wait = uploadPause.remainingSeconds(now: now)
                try? await Task.sleep(nanoseconds: UInt64((wait + 0.05) * 1_000_000_000))
                continue
            }
            let outcome: UploadAttemptOutcome
            if let attemptOverride = attemptOverride {
                outcome = await attemptOverride(next)
            } else {
                outcome = await attemptUpload(queued: next)
            }
            // The queue may have dropped its oldest while that attempt was out: only touch the
            // entry if it is still the one that was tried.
            switch outcome {
            case .done:
                uploadPause.recordSuccess()
                removeQueuedReport(matching: next)
            case .abandon:
                removeQueuedReport(matching: next)
            case .retry(let status, let retryAfter):
                let attempts = next.attempts + 1
                let total = next.totalAttempts + 1
                let delay = uploadPause.recordFailure(status: status,
                                                      retryAfterHeader: retryAfter,
                                                      now: ProcessInfo.processInfo.systemUptime,
                                                      wallClock: Date(),
                                                      jitterUnit: Double.random(in: 0...1))
                let statusText = status.map { String($0) } ?? "net"
                let hint = UploadRetryPolicy.parseRetryAfter(retryAfter, now: Date())
                let hintText = UploadRetryPolicy.hintLogSeconds(hint)
                RTLog.warn("bugreport", "upload paused status=" + statusText + " retry_after=" + hintText
                           + " pause=" + String(Int(delay.rounded())) + " queued=" + String(queuedReports.count)
                           + " attempt=" + String(attempts))
                if let index = queuedReports.firstIndex(where: { $0.id == next.id }) {
                    queuedReports[index].attempts = attempts
                    queuedReports[index].totalAttempts = total
                }
                store?.saveAttempt(id: next.id.uuidString,
                                   state: BugReportDiskQueue.AttemptState(total: total, lastAt: Date().timeIntervalSince1970))
                if attempts >= Self.maxUploadAttempts {
                    // This run is out of attempts. On disk the report stays for the next launch or the next return to the
                    // foreground (with its back-off) until it is too old or has failed too often; without a queue on
                    // disk it ends here.
                    if store != nil && total < BugReportDiskQueue.maxTotalAttempts {
                        removeQueuedReport(matching: next, keepOnDisk: true)
                        RTLog.warn("bugreport", "report kept why=session total=" + String(total))
                    } else {
                        removeQueuedReport(matching: next)
                        RTLog.warn("bugreport", "report given up after " + String(attempts) + " attempts")
                        RTLog.warn("bugreport", "report dropped why=attempts trig=" + Self.triggerToken(next.report.trigger))
                    }
                }
            }
        }
    }

    // MARK: - Queue on disk

    /// The trigger as one of the three words the log grammar knows.
    static func triggerToken(_ trigger: String) -> String {
        return (trigger == "auto" || trigger == "abuse") ? trigger : "manual"
    }

    /// Writes one queued report to disk (off the main actor, at utility priority); says what happened in the log.
    private func persist(_ entry: QueuedReport) async {
        guard let store = store else { return }
        let item = BugReportDiskQueue.Item(
            id: entry.id.uuidString, trigger: entry.report.trigger, account: entry.account, capturedAt: entry.report.capturedAt,
            queuedAt: entry.queuedAt, source: entry.report.source, sendDelayMs: entry.report.sendDelayMs,
            logWindowMinutes: entry.report.logWindowMinutes, screenshotCount: entry.report.screenshotCount,
            attachLogs: entry.report.attachLogs, extraFields: entry.report.extraFields, note: entry.note,
            callId: entry.callId, diagSnapshot: entry.diagSnapshot, screenshot: entry.report.screenshot,
            logs: entry.report.logEntries)
        let outcome = await Task.detached(priority: .utility) { store.save(item) }.value
        // The queue was wiped while the file was being written: the file goes too.
        if !queuedReports.contains(where: { $0.id == entry.id }) {
            store.remove(id: entry.id.uuidString)
            return
        }
        switch outcome {
        case .saved(let count, let kb):
            RTLog.info("bugreport", "queue saved n=" + String(min(count, 99)) + " kb=" + String(min(kb, 999_999)))
        case .failed:
            RTLog.warn("bugreport", "queue disk fail=write")
        }
    }

    /// Starts a drain once `date` has passed (never sooner than half a second from now). Replaces a wake-up that is pending.
    private func scheduleWakeUp(for date: Date?, now: Date) {
        wakeTask?.cancel()
        wakeTask = nil
        guard let date = date else { return }
        let wait = max(date.timeIntervalSince(now), 0.5)
        wakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self = self else { return }
            self.wakeTask = nil
            await self.drainQueue()
        }
    }

    /// Reads the reports on disk that are not in memory and queues them (each with the back-off since its last attempt), then
    /// drains. Called when the reporter is configured (launch) and when the app returns to the foreground. Nothing is read
    /// from the main actor: the files are decoded off it. What was read is adopted only if no wipe happened meanwhile, the
    /// task was not cancelled and no later call took over; a report that was sent or deleted while the files were read is
    /// not taken back.
    func resumePendingUploads() {
        guard let store = store else {
            if !queuedReports.isEmpty { Task { @MainActor [weak self] in await self?.drainQueue() } }
            return
        }
        let diagnosticsEnabled = TelemetryService.isEnabled
        let generation = wipeGeneration
        let runId = UUID()
        latestResumeId = runId
        resumeTasks[runId] = Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                store.loadAll(now: Date(), diagnosticsEnabled: diagnosticsEnabled)
            }.value
            guard let self = self else { return }
            defer { self.resumeTasks[runId] = nil }
            if let hook = self.afterLoadForTesting { await hook() }
            guard !Task.isCancelled, self.wipeGeneration == generation, self.latestResumeId == runId else { return }
            self.adopt(result)
            if !self.queuedReports.isEmpty { await self.drainQueue() }
        }
    }

    /// The tasks started by `resumePendingUploads` (a later call does not replace an earlier one that is draining);
    /// `cancelPendingWork` cancels all of them, so no drain outlives a unit test or a wipe.
    private var resumeTasks: [UUID: Task<Void, Never>] = [:]
    /// The newest call of `resumePendingUploads`: an older one that is still reading the disk gives way to it.
    private var latestResumeId: UUID?
    /// Test seam: runs after the files were read and before the result is checked. nil in production.
    var afterLoadForTesting: (@MainActor () async -> Void)?

    /// Test seam: returns when the tasks of `resumePendingUploads` have ended.
    func waitForResumeForTesting() async {
        for task in Array(resumeTasks.values) { await task.value }
    }

    /// The account left (logout, remote wipe, account deletion): nothing that was queued is kept, in memory or on disk.
    func wipeAccountQueue() {
        wipeGeneration += 1
        cancelPendingWork()
        queuedReports.removeAll()
        store?.removeEverything()
    }

    func cancelPendingWork() {
        for task in resumeTasks.values { task.cancel() }
        resumeTasks.removeAll()
        latestResumeId = nil
        wakeTask?.cancel()
        wakeTask = nil
    }

    /// Queues what was read from disk (never one that is in memory already, never one whose file is gone since it was read,
    /// never more than `maxQueuedReports`).
    private func adopt(_ result: BugReportDiskQueue.LoadResult) {
        for d in result.dropped {
            RTLog.warn("bugreport", "report dropped why=" + d.why + " trig=" + Self.triggerToken(d.trigger))
        }
        if result.locked > 0 {
            RTLog.info("bugreport", "queue read deferred why=locked n=" + String(min(result.locked, 99)))
        }
        var added = 0
        for item in result.loaded {
            guard queuedReports.count < Self.maxQueuedReports else { break }
            guard let id = UUID(uuidString: item.stored.id), !queuedReports.contains(where: { $0.id == id }) else { continue }
            // Sent, dropped or wiped while the files were being read: the file is gone, so the stale copy is not used.
            guard store?.hasReport(id: item.stored.id) == true else { continue }
            var report = PendingReport(
                screenshot: item.stored.screenshot.flatMap { UIImage(data: $0) },
                logEntries: BugReportDiskQueue.logEntries(of: item.stored),
                trigger: item.stored.trigger,
                capturedAt: Date(timeIntervalSince1970: item.stored.capturedAt))
            report.extraFields = item.stored.extraFields
            report.source = item.stored.source
            report.sendDelayMs = item.stored.sendDelayMs
            report.logWindowMinutes = item.stored.logWindowMinutes
            report.screenshotCount = item.stored.screenshotCount
            report.attachLogs = item.stored.attachLogs
            var entry = QueuedReport(
                id: id, report: report, note: item.stored.note, callId: item.stored.callId,
                diagSnapshot: item.stored.diagSnapshot, account: item.stored.account)
            entry.totalAttempts = item.state.total
            entry.queuedAt = Date(timeIntervalSince1970: item.stored.queuedAt)
            if item.state.total > 0 {
                let last = Date(timeIntervalSince1970: item.state.lastAt)
                entry.notBefore = last.addingTimeInterval(BugReportDiskQueue.backoffSeconds(totalAttempts: item.state.total))
            }
            queuedReports.append(entry)
            added += 1
        }
        if added > 0 || !result.dropped.isEmpty {
            RTLog.info("bugreport", "queue restored n=" + String(min(added, 99)) + " dropped=" + String(min(result.dropped.count, 99)))
        }
    }

    /// Takes the entry out of the queue and, unless `keepOnDisk`, out of the queue on disk too.
    private func removeQueuedReport(matching entry: QueuedReport, keepOnDisk: Bool = false) {
        if let index = queuedReports.firstIndex(where: { $0.id == entry.id }) {
            queuedReports.remove(at: index)
        }
        if !keepOnDisk { store?.remove(id: entry.id.uuidString) }
    }

    /// An automatic report is diagnostic egress the user never asked for: it is allowed only
    /// while the diagnostics opt-in is ON (`triggerAuto`). Manual and abuse reports end in an
    /// explicit user action and are never gated. `diagnosticsEnabled` is a parameter so the
    /// rule can be tested without touching the user's real preference.
    static func isConsentWithdrawn(for report: PendingReport, diagnosticsEnabled: Bool) -> Bool {
        return report.trigger == "auto" && !diagnosticsEnabled
    }

    /// The diagnostics opt-in was switched OFF: forget every queued automatic report now, so
    /// none stays in memory through a long pause (the drain loop also re-checks before each
    /// attempt, and `attemptUpload` once more before the POST). Manual and abuse reports
    /// stay: the user asked for those.
    func dropQueuedAutoReports() {
        let before = queuedReports.count
        if let store = store {
            // The ones in memory are known: their files go at once (a cheap delete). Any other automatic report on disk is found
            // by reading the files, which decodes up to 24 MB, so that runs off the main actor.
            for entry in queuedReports where entry.report.trigger == "auto" { store.remove(id: entry.id.uuidString) }
            Task.detached(priority: .utility) { store.removeAll(trigger: "auto") }
        }
        queuedReports.removeAll { $0.report.trigger == "auto" }
        let dropped = before - queuedReports.count
        if dropped > 0 {
            RTLog.info("bugreport", "queued auto reports dropped: diagnostics opt-in OFF n=" + String(dropped))
        }
    }

    /// What the queue holds, for tests: trigger, the call id and snapshot fixed at queue
    /// time, and the attempts so far.
    var queuedReportsForTesting: [(trigger: String, callId: String, diagSnapshot: String, attempts: Int)] {
        return queuedReports.map { ($0.report.trigger, $0.callId, $0.diagSnapshot, $0.attempts) }
    }

    /// The attempt could not start for a reason that may pass: the report stays queued. Log: the reason and the attempt number.
    private func held(_ why: String, queued: QueuedReport) -> UploadAttemptOutcome {
        RTLog.warn("bugreport", "report held why=" + why + " attempt=" + String(min(queued.totalAttempts + 1, 999)))
        return .retry(status: nil, retryAfter: nil)
    }

    /// The report ends here. Log: the reason and the trigger.
    private func dropped(_ why: String, queued: QueuedReport) -> UploadAttemptOutcome {
        RTLog.warn("bugreport", "report dropped why=" + why + " trig=" + Self.triggerToken(queued.report.trigger))
        return .abandon
    }

    /// One attempt: pubkey, assemble, POST. Never throws; says what to do with the report.
    /// The call id and the diagnostic snapshot come from the queue entry (fixed when it was
    /// queued), never from the live providers; the token and the server URL are read now.
    func attemptUpload(queued: QueuedReport) async -> UploadAttemptOutcome {
        // A report is only sent for the account that was signed in when it was queued, never with another account's token; one
        // queued while nobody was signed in is not sent at all.
        let current = accountProvider()
        if queued.account.isEmpty || queued.account != current {
            return dropped("account", queued: queued)
        }
        let report = queued.report
        let note = queued.note
        // A missing token or server URL is not the report's fault and usually passes (the app is still starting, the keychain
        // is locked, the user is signed out for a moment): the report is held for a later attempt, with the reason in the log.
        guard let getServerUrl = getServerUrl,
              let getToken = getToken else { return held("no_config", queued: queued) }
        let serverUrl = getServerUrl()
        guard !serverUrl.isEmpty else { return held("no_url", queued: queued) }
        guard let token = getToken() else { return held("no_token", queued: queued) }
        guard !token.isEmpty else { return held("no_token", queued: queued) }

        let adminPubKey: String
        switch await fetchAdminPubKey(serverUrl: serverUrl, token: token) {
        case .key(let hex):
            adminPubKey = hex
        case .retry(let status, let retryAfter):
            RTLog.warn("bugreport", "admin pubkey unavailable — report kept for a later attempt")
            return .retry(status: status, retryAfter: retryAfter)
        case .failed:
            // Admin pubkey unavailable — abort rather than send plaintext.
            RTLog.warn("bugreport", "admin pubkey unavailable — report aborted (no plaintext fallback)")
            return dropped("key", queued: queued)
        }

        let appVersion = resolveAppVersion()
        let osVersion = UIDevice.current.systemVersion
        let deviceModel = UIDevice.current.model
        // FIX-11 (2026-09-12): this used to be `token.prefix(8)` — eight
        // characters of the LIVE bearer token as a plaintext form field.
        // Same convention as LogExportService now: first 8 of the user id.
        let userPrefix = String((TokenVault.loadUserId() ?? "").prefix(8))
        let timestamp = BugReporter.isoFormatter.string(from: report.capturedAt)
        let callId = queued.callId
        let diagSnapshot = queued.diagSnapshot

        let bodyPlaintext: String
        if note.isEmpty {
            bodyPlaintext = diagSnapshot
        } else if diagSnapshot.isEmpty {
            bodyPlaintext = note
        } else {
            bodyPlaintext = note + "\n\n---DIAG---\n" + diagSnapshot
        }

        let endpoint = serverUrl + "/api/v1/report"
        guard let url = URL(string: endpoint) else { return dropped("bad_url", queued: queued) }

        // W-REPORTFREEZE (2026-10-03): everything heavy -- the log text and its redaction, the
        // diagnostic summary, the PNG encode, the three encryptions, the multipart body -- runs
        // off the main actor, at utility priority so it does not compete with a call's media
        // threads. This method is `@MainActor`; the detached task is not. Run on the main
        // actor it froze the iPhone for ~32 s in the group call of 2026-10-03.
        let input = BugReportAssembler.Input(
            adminPubKeyHex: adminPubKey,
            trigger: report.trigger,
            appVersion: appVersion,
            osVersion: osVersion,
            deviceModel: deviceModel,
            userPrefix: userPrefix,
            timestamp: timestamp,
            callId: callId,
            note: note,
            bodyPlaintext: bodyPlaintext,
            logEntries: report.attachedLogEntries,
            extraFields: report.extraFields,
            screenshot: report.screenshot
        )
        let assembledReport = await Task.detached(priority: .utility) {
            BugReportAssembler.assemble(input)
        }.value
        guard let assembled = assembledReport else { return dropped("assemble", queued: queued) }

        // The pubkey fetch and the assembly above can take a while: read the opt-in once more,
        // right before the bytes leave the phone.
        if Self.isConsentWithdrawn(for: report, diagnosticsEnabled: TelemetryService.isEnabled) {
            RTLog.info("bugreport", "auto report not sent: diagnostics opt-in OFF")
            return dropped("consent", queued: queued)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + assembled.boundary, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = assembled.body
        // W-AUXPIN: same 60 s idle timeout as before (see fetchAdminPubKey) —
        // this is the multi-MB encrypted upload, the one request here that
        // must not inherit the pinned session's 15 s default.
        request.timeoutInterval = 60

        do {
            // W-AUXPIN (2026-09-01): pinned session, see fetchAdminPubKey.
            let (data, response) = try await PinnedURLSession.auxiliary(for: serverUrl).data(for: request)
            let http = response as? HTTPURLResponse
            if let http {
                RTLog.info("bugreport", "E2EE upload status=" + String(describing: http.statusCode))
            }
            switch UploadRetryPolicy.verdict(status: http?.statusCode) {
            case .success:
                // The id the server gave the report, with the call it is about, so the report can be found
                // from the call's logs. Only the first 8 characters of each id are written.
                if let reportId = ReportLogSupport.reportId(fromResponse: data) {
                    RTLog.info("bugreport", ReportLogSupport.sentLine(
                        reportId: reportId, callId: callId, logLines: report.attachedLogEntries.count))
                }
                return .done
            case .reject:
                // The server will never take this report (malformed / too large): final.
                RTLog.warn("bugreport", "report rejected by the server, not retried")
                return dropped("rejected", queued: queued)
            case .keep:
                return .retry(status: http?.statusCode,
                              retryAfter: http?.value(forHTTPHeaderField: "Retry-After"))
            }
        } catch {
            RTLog.warn("bugreport", "upload failed: " + error.localizedDescription)
            return .retry(status: nil, retryAfter: nil)
        }
    }

    /// Adds the report's own facts to the diagnostic JSON snapshot: how the sheet was
    /// opened, how long it stayed up, the log window, how many screenshots the image
    /// holds (a phantom trigger, or a report sent long after what it describes, is then
    /// visible without guessing) and what was done with the logs (`log_capture`,
    /// `log_lines`). Numbers and short tokens only. When the user declined the log
    /// attachment the snapshot's own quoted log lines go too. A snapshot that is not a
    /// JSON object is left as it is; abuse reports carry no block.
    static func addingReportBlock(to snapshot: String, report: PendingReport) -> String {
        guard report.trigger == "manual" || report.trigger == "auto",
              let data = snapshot.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return snapshot
        }
        let lines = report.attachedLogEntries.count
        var block: [String: Any] = [
            "log_capture": ReportLogCapture.resolve(
                attach: report.attachLogs, lineCount: lines, automatic: report.trigger == "auto").rawValue,
            "log_lines": lines,
        ]
        if report.trigger == "manual" {
            block["source"] = report.source
            block["send_delay_ms"] = report.sendDelayMs
            block["log_window_min"] = Int(report.logWindowMinutes.rounded(.up))
            block["screenshots"] = report.screenshotCount
        }
        object["report"] = block
        if !report.attachLogs, var call = object["call"] as? [String: Any] {
            call.removeValue(forKey: "group_diag")
            object["call"] = call
        }
        guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: out, encoding: .utf8) else {
            return snapshot
        }
        return json
    }

    // MARK: - Screen capture

    struct CaptureSceneInfo {
        var isForegroundActive: Bool
        var windowIsKey: [Bool]
    }

    /// Picks the window to capture: the key window of the foreground-active
    /// scene; otherwise (control centre, system alert) the key window of any
    /// scene; otherwise the first window. `usedFallback` is true for the
    /// latter two. Returns nil only when there is no window at all.
    static func selectCaptureWindow(_ scenes: [CaptureSceneInfo]) -> (scene: Int, window: Int, usedFallback: Bool)? {
        if let s = scenes.firstIndex(where: { $0.isForegroundActive && $0.windowIsKey.contains(true) }),
           let w = scenes[s].windowIsKey.firstIndex(of: true) {
            return (s, w, false)
        }
        if let s = scenes.firstIndex(where: { $0.windowIsKey.contains(true) }),
           let w = scenes[s].windowIsKey.firstIndex(of: true) {
            return (s, w, true)
        }
        if let s = scenes.firstIndex(where: { !$0.windowIsKey.isEmpty }) {
            return (s, 0, true)
        }
        return nil
    }

    private func captureScreen() -> UIImage? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let infos = scenes.map { CaptureSceneInfo(isForegroundActive: $0.activationState == .foregroundActive,
                                                  windowIsKey: $0.windows.map { $0.isKeyWindow }) }
        guard let pick = Self.selectCaptureWindow(infos) else { return nil }
        if pick.usedFallback {
            RTLog.info("bugreport", "capture fallback window used")
        }
        let window = scenes[pick.scene].windows[pick.window]
        // W-BLANKCAPTURE (2026-08-13): `window.layer.render(in:)` is the
        // legacy Core Animation offscreen path — it composites the layer
        // tree's raw bitmap, which does NOT reliably include SwiftUI's own
        // rendering backend. Confirmed live via two decrypted reports on
        // 1.0.981: the chat list and the profile/settings screen (both
        // SwiftUI-heavy — List/Form, system materials, environment colors)
        // came back nearly blank/white, structure barely visible, while an
        // earlier UIKit-heavier in-call screen had captured fine — the
        // classic symptom of this exact API gap (extensively documented:
        // layer.render(in:) skips SwiftUI content that isn't backed by a
        // traditional CALayer bitmap). `drawHierarchy(in:afterScreenUpdates:)`
        // drives a real render pass instead, the standard fix, and still
        // respects a ScreenshotLockService secure field the same way the
        // system screenshot gesture does (consistent with the temporary
        // unlock/relock this function's caller already does around it).
        let renderer = UIGraphicsImageRenderer(size: window.bounds.size)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    // MARK: - Helpers

    private static let isoFormatter: ISO8601DateFormatter = {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso
    }()

    private func resolveAppVersion() -> String {
        guard let info = Bundle.main.infoDictionary else { return "unknown" }
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        return version
    }
}
