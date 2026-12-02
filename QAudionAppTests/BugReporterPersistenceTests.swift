import XCTest
import UIKit
import QAudionEngine
@testable import QAudionApp

/// The bug report queue on disk. A report that waits for the server is written to disk when it is queued, so it survives the app
/// being killed, and is tried again at the next launch or foreground; a report that cannot start for a reason that may pass (no
/// token, no server URL) is held with the reason in the log instead of being dropped without a word.
///
/// No network: `attemptOverride` stands in for the upload, and `attemptUpload` is called directly for the "held" reasons.
///
/// Wired into CI: on the include list of `QAudionApp/project-apptests.yml` and in the `-only-testing` list of
/// `.github/workflows/ios-ci.yml`.
@MainActor
final class BugReporterPersistenceTests: XCTestCase {

    private var directory: URL!
    private var savedConsent: Any?

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("bugq-" + UUID().uuidString, isDirectory: true)
        savedConsent = UserDefaults.standard.object(forKey: TelemetryService.consentKey)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        if let saved = savedConsent {
            UserDefaults.standard.set(saved, forKey: TelemetryService.consentKey)
        } else {
            UserDefaults.standard.removeObject(forKey: TelemetryService.consentKey)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeReport(trigger: String = "manual", logs: Int = 0, screenshot: Bool = false) -> BugReporter.PendingReport {
        var entries: [LiveLogRawEntry] = []
        for i in 0..<logs {
            entries.append(LiveLogRawEntry(seq: Int64(i), timestamp: Date(timeIntervalSince1970: 1_790_000_000 + Double(i)),
                                           level: "I", tag: "call", message: "line " + String(i)))
        }
        var image: UIImage?
        if screenshot {
            let size = CGSize(width: 40, height: 60)
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            image = UIGraphicsImageRenderer(size: size, format: format).image { c in
                UIColor.blue.setFill()
                c.fill(CGRect(origin: .zero, size: size))
            }
        }
        return BugReporter.PendingReport(screenshot: image, logEntries: entries, trigger: trigger, capturedAt: Date())
    }

    private func item(id: UUID = UUID(), trigger: String = "manual", queuedAt: Date = Date(), logs: [LiveLogRawEntry] = [],
                      screenshot: UIImage? = nil, note: String = "note", account: String = "acct-A") -> BugReportDiskQueue.Item {
        return BugReportDiskQueue.Item(
            id: id.uuidString, trigger: trigger, account: account, capturedAt: Date(), queuedAt: queuedAt, source: 3, sendDelayMs: 1200,
            logWindowMinutes: 2, screenshotCount: screenshot == nil ? 0 : 1, attachLogs: true, extraFields: ["k": "v"],
            note: note, callId: "call-A", diagSnapshot: "{\"a\":1}", screenshot: screenshot, logs: logs)
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private func logMessages(since: Date) -> [String] {
        return RuntimeLogSink.shared.snapshotEntries.filter { $0.timestamp >= since }.map { $0.message }
    }

    private var store: BugReportDiskQueue { BugReportDiskQueue(directory: directory) }

    // MARK: - The queue on disk

    func test_aReportWrittenIsReadBackWithEverythingItCarried() throws {
        let logs = makeReport(logs: 3).logEntries
        let shot = makeReport(screenshot: true).screenshot
        let id = UUID()
        let outcome = store.save(item(id: id, logs: logs, screenshot: shot, note: "it froze"))
        guard case .saved(let count, _) = outcome else { return XCTFail("not saved") }
        XCTAssertEqual(count, 1)
        let loaded = store.loadAll(now: Date(), diagnosticsEnabled: true)
        XCTAssertEqual(loaded.loaded.count, 1)
        let stored = try XCTUnwrap(loaded.loaded.first?.stored)
        XCTAssertEqual(stored.id, id.uuidString)
        XCTAssertEqual(stored.note, "it froze")
        XCTAssertEqual(stored.account, "acct-A")
        XCTAssertEqual(stored.callId, "call-A")
        XCTAssertEqual(stored.diagSnapshot, "{\"a\":1}")
        XCTAssertEqual(stored.extraFields, ["k": "v"])
        XCTAssertEqual(stored.source, 3)
        XCTAssertEqual(stored.logs.count, 3)
        XCTAssertEqual(BugReportDiskQueue.logEntries(of: stored).map { $0.message }, ["line 0", "line 1", "line 2"])
        XCTAssertNotNil(stored.screenshot.flatMap { UIImage(data: $0) })
        XCTAssertEqual(loaded.loaded.first?.state, BugReportDiskQueue.AttemptState(total: 0, lastAt: 0))
    }

    func test_aFileThatIsNotAReportIsNeverUsedAsAPath() {
        var bad = item()
        bad.id = "../escape"
        XCTAssertEqual(store.save(bad), .failed)
        store.remove(id: "../escape")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().appendingPathComponent("escape.report").path))
    }

    func test_theQueueOnDiskKeepsAtMostThreeReportsAndTheNewestSurvives() throws {
        var ids: [UUID] = []
        for i in 0..<5 {
            let id = UUID()
            ids.append(id)
            _ = store.save(item(id: id, queuedAt: Date(timeIntervalSinceNow: Double(i)), note: "r" + String(i)))
            Thread.sleep(forTimeInterval: 0.02)
        }
        let present = Set(store.entryIds())
        XCTAssertEqual(present.count, BugReportDiskQueue.maxEntries)
        XCTAssertTrue(present.contains(ids[4].uuidString), "the report that was just written is never the one dropped")
        XCTAssertFalse(present.contains(ids[0].uuidString))
    }

    func test_aReportOverTheSizeCapIsCutDownNotRefused() throws {
        let big = String(repeating: "x", count: 400_000)
        var logs: [LiveLogRawEntry] = []
        for i in 0..<40 {
            logs.append(LiveLogRawEntry(seq: Int64(i), timestamp: Date(), level: "I", tag: "call", message: big + String(i)))
        }
        let data = try XCTUnwrap(BugReportDiskQueue.encode(item(logs: logs)))
        XCTAssertLessThanOrEqual(data.count, BugReportDiskQueue.maxEntryBytes)
        let decoded = try PropertyListDecoder().decode(BugReportDiskQueue.Stored.self, from: data)
        XCTAssertFalse(decoded.logs.isEmpty)
        XCTAssertEqual(decoded.logs.last?.message.hasSuffix("39"), true, "the newest lines are the ones that stay")
        XCTAssertEqual(decoded.note, "note")
    }

    func test_attemptsAreRecordedAndSurviveARead() throws {
        let id = UUID()
        _ = store.save(item(id: id))
        XCTAssertTrue(store.saveAttempt(id: id.uuidString, state: .init(total: 3, lastAt: 1_790_000_100)))
        XCTAssertEqual(store.loadAll(now: Date(), diagnosticsEnabled: true).loaded.first?.state, .init(total: 3, lastAt: 1_790_000_100))
        XCTAssertFalse(store.saveAttempt(id: UUID().uuidString, state: .init(total: 1, lastAt: 1)), "no report, no state")
    }

    func test_oldReportsAndReportsThatFailedTooOftenAndAutoReportsOfAnOptedOutUserAreDeletedWhenRead() {
        // The queue keeps three reports and drops the one written first when a fourth arrives, so the cases are read in two
        // passes of at most three files each.
        let old = UUID(), tired = UUID(), auto = UUID(), fine = UUID()
        _ = store.save(item(id: old, queuedAt: Date(timeIntervalSinceNow: -(BugReportDiskQueue.maxAgeSeconds + 60))))
        _ = store.save(item(id: tired))
        _ = store.saveAttempt(id: tired.uuidString, state: .init(total: BugReportDiskQueue.maxTotalAttempts, lastAt: 1))
        _ = store.save(item(id: fine))
        let first = store.loadAll(now: Date(), diagnosticsEnabled: true)
        XCTAssertEqual(first.loaded.map { $0.stored.id }, [fine.uuidString])
        XCTAssertEqual(Set(first.dropped.map { $0.why }), ["age", "attempts"])
        XCTAssertEqual(store.entryIds(), [fine.uuidString])
        _ = store.save(item(id: auto, trigger: "auto"))
        let second = store.loadAll(now: Date(), diagnosticsEnabled: false)
        XCTAssertEqual(second.loaded.map { $0.stored.id }, [fine.uuidString])
        XCTAssertEqual(second.dropped.map { $0.why }, ["consent"])
        XCTAssertEqual(store.entryIds(), [fine.uuidString])
    }

    func test_aFileThatCannotBeReadIsDeleted() throws {
        let id = UUID()
        _ = store.save(item(id: id))
        try Data("not a property list".utf8).write(to: directory.appendingPathComponent(id.uuidString + ".report"))
        let result = store.loadAll(now: Date(), diagnosticsEnabled: true)
        XCTAssertTrue(result.loaded.isEmpty)
        XCTAssertEqual(result.dropped.map { $0.why }, ["disk"])
        XCTAssertTrue(store.entryIds().isEmpty)
    }

    func test_aReportThatCannotBeReadNowIsKeptAndACorruptOneIsDropped() throws {
        let locked = UUID(), corrupt = UUID()
        _ = store.save(item(id: locked))
        _ = store.save(item(id: corrupt))
        try Data("not a property list".utf8).write(to: directory.appendingPathComponent(corrupt.uuidString + ".report"))
        let lockedName = locked.uuidString + ".report"
        let errors: [NSError] = [
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
        ]
        for error in errors {
            let queue = BugReportDiskQueue(directory: directory, readData: { url in
                if url.lastPathComponent == lockedName { throw error }
                return try Data(contentsOf: url)
            })
            let result = queue.loadAll(now: Date(), diagnosticsEnabled: true)
            XCTAssertTrue(result.loaded.isEmpty)
            XCTAssertEqual(result.locked, 1, "the unreadable report is counted, not judged")
            XCTAssertTrue(store.entryIds().contains(locked.uuidString), "and kept for a later pass")
            // The corrupt one went the first time round.
            XCTAssertFalse(store.entryIds().contains(corrupt.uuidString))
        }
        // Readable again (the phone is unlocked): it is a report like any other.
        let again = store.loadAll(now: Date(), diagnosticsEnabled: true)
        XCTAssertEqual(again.loaded.map { $0.stored.id }, [locked.uuidString])
        XCTAssertEqual(again.locked, 0)
    }

    func test_aReportThatCannotBeReadIsStillDeletedByAge() throws {
        let old = UUID(), recent = UUID()
        _ = store.save(item(id: old))
        _ = store.save(item(id: recent))
        let oldDate = Date().addingTimeInterval(-(BugReportDiskQueue.maxAgeSeconds + 3600))
        try FileManager.default.setAttributes([.modificationDate: oldDate],
                                              ofItemAtPath: directory.appendingPathComponent(old.uuidString + ".report").path)
        let queue = BugReportDiskQueue(directory: directory, readData: { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        })
        let result = queue.loadAll(now: Date(), diagnosticsEnabled: true)
        XCTAssertEqual(result.dropped.map { $0.why }, ["age"], "the old unreadable report goes by its file date")
        XCTAssertEqual(result.locked, 1, "the recent one is kept for a later pass")
        XCTAssertEqual(store.entryIds(), [recent.uuidString])
    }

    func test_aReportThatCannotBeReadNowIsNotDeletedByTheTriggerSweep() throws {
        let id = UUID()
        _ = store.save(item(id: id, trigger: "auto"))
        let queue = BugReportDiskQueue(directory: directory, readData: { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        })
        queue.removeAll(trigger: "auto")
        XCTAssertEqual(store.entryIds(), [id.uuidString])
        store.removeAll(trigger: "auto")
        XCTAssertTrue(store.entryIds().isEmpty)
    }

    func test_aReportFileIsCreatedWithTheUnlessOpenProtectionClass() {
        XCTAssertTrue(BugReportDiskQueue.reportWriteOptions.contains(.completeFileProtectionUnlessOpen))
        XCTAssertTrue(BugReportDiskQueue.reportWriteOptions.contains(.atomic))
    }

    func test_theBackOffGrowsFromNothingToAnHour() {
        XCTAssertEqual(BugReportDiskQueue.backoffSeconds(totalAttempts: 0), 0)
        XCTAssertEqual(BugReportDiskQueue.backoffSeconds(totalAttempts: 1), 60)
        XCTAssertEqual(BugReportDiskQueue.backoffSeconds(totalAttempts: 2), 120)
        XCTAssertEqual(BugReportDiskQueue.backoffSeconds(totalAttempts: 3), 240)
        XCTAssertEqual(BugReportDiskQueue.backoffSeconds(totalAttempts: 7), 3600)
        XCTAssertEqual(BugReportDiskQueue.backoffSeconds(totalAttempts: 500), 3600)
    }

    // MARK: - The reporter and the queue on disk

    func test_aQueuedReportIsOnDiskAndASecondLaunchSendsIt() async throws {
        // First launch: the report is queued, the attempt starts and never ends (the app is killed).
        let first = BugReporter(forTesting: (), queueDirectory: directory)
        let started = expectation(description: "attempt started")
        first.attemptOverride = { _ in
            started.fulfill()
            // Never returns: the app is killed here.
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            return .abandon
        }
        Task { @MainActor in
            await first.uploadReport(report: self.makeReport(logs: 2, screenshot: true), note: "kept note")
        }
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(store.entryIds().count, 1, "the report is on disk before its first attempt")

        // Second launch: nothing in memory, one report on disk.
        let second = BugReporter(forTesting: (), queueDirectory: directory)
        var seen: [(note: String, callId: String, logs: Int, hasShot: Bool, trigger: String)] = []
        second.attemptOverride = { queued in
            seen.append((queued.note, queued.callId, queued.report.logEntries.count, queued.report.screenshot != nil,
                         queued.report.trigger))
            return .done
        }
        second.resumePendingUploads()
        let drained = await waitUntil { self.store.entryIds().isEmpty && second.queuedReportsForTesting.isEmpty }
        second.cancelPendingWork()
        XCTAssertTrue(drained, "the report was sent and removed from disk")
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.note, "kept note")
        XCTAssertEqual(seen.first?.logs, 2)
        XCTAssertEqual(seen.first?.hasShot, true)
        XCTAssertEqual(seen.first?.trigger, "manual")
    }

    func test_aReportThatTheServerTookOrRefusedLeavesNothingOnDisk() async {
        for outcome in [BugReporter.UploadAttemptOutcome.done, .abandon] {
            let reporter = BugReporter(forTesting: (), queueDirectory: directory)
            reporter.attemptOverride = { _ in outcome }
            await reporter.uploadReport(report: makeReport(), note: "n")
            XCTAssertTrue(store.entryIds().isEmpty)
            XCTAssertTrue(reporter.queuedReportsForTesting.isEmpty)
        }
    }

    func test_aSessionThatRunsOutOfAttemptsLeavesTheReportOnDiskForTheNextLaunch() async throws {
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        var attempts = 0
        reporter.attemptOverride = { _ in
            attempts += 1
            return .retry(status: 429, retryAfter: "1")
        }
        await reporter.uploadReport(report: makeReport(), note: "n")
        XCTAssertEqual(attempts, BugReporter.maxUploadAttempts)
        XCTAssertTrue(reporter.queuedReportsForTesting.isEmpty, "out of the queue of this run")
        let loaded = store.loadAll(now: Date(), diagnosticsEnabled: true)
        XCTAssertEqual(loaded.loaded.count, 1, "but still on disk")
        XCTAssertEqual(loaded.loaded.first?.state.total, BugReporter.maxUploadAttempts)
    }

    func test_aReportOnDiskWaitsForItsBackOffAfterARestart() async throws {
        let id = UUID()
        _ = store.save(item(id: id))
        _ = store.saveAttempt(id: id.uuidString, state: .init(total: 2, lastAt: Date().timeIntervalSince1970))
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        var attempts = 0
        reporter.attemptOverride = { _ in
            attempts += 1
            return .done
        }
        reporter.resumePendingUploads()
        let queued = await waitUntil { reporter.queuedReportsForTesting.count == 1 }
        try? await Task.sleep(nanoseconds: 700_000_000)
        reporter.cancelPendingWork()
        XCTAssertTrue(queued, "the report is read back")
        XCTAssertEqual(attempts, 0, "and not tried again before its back-off (two minutes after the second attempt)")
        XCTAssertEqual(reporter.queuedReportsForTesting.first?.attempts, 0)
    }

    func test_switchingTheOptInOffRemovesAutomaticReportsFromDiskToo() async {
        UserDefaults.standard.set(true, forKey: TelemetryService.consentKey)
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        let firstAttempt = expectation(description: "first attempt done")
        reporter.attemptOverride = { _ in
            firstAttempt.fulfill()
            return .retry(status: 429, retryAfter: "60")
        }
        let task = Task { @MainActor in
            await reporter.uploadReport(report: self.makeReport(trigger: "manual"), note: "m")
        }
        await fulfillment(of: [firstAttempt], timeout: 10)
        await reporter.uploadReport(report: makeReport(trigger: "auto"), note: "a")
        XCTAssertEqual(store.entryIds().count, 2)
        UserDefaults.standard.set(false, forKey: TelemetryService.consentKey)
        reporter.dropQueuedAutoReports()
        XCTAssertEqual(store.entryIds().count, 1)
        XCTAssertEqual(store.loadAll(now: Date(), diagnosticsEnabled: true).loaded.first?.stored.trigger, "manual")
        task.cancel()
        await task.value
    }

    func test_theQueueInMemoryAndOnDiskDropTheOldestTogether() async {
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        let firstAttempt = expectation(description: "first attempt done")
        reporter.attemptOverride = { _ in
            firstAttempt.fulfill()
            return .retry(status: 429, retryAfter: "60")
        }
        let task = Task { @MainActor in
            await reporter.uploadReport(report: self.makeReport(), note: "n0")
        }
        await fulfillment(of: [firstAttempt], timeout: 10)
        for i in 1...3 { await reporter.uploadReport(report: makeReport(), note: "n" + String(i)) }
        XCTAssertEqual(reporter.queuedReportsForTesting.count, BugReporter.maxQueuedReports)
        XCTAssertEqual(store.entryIds().count, BugReporter.maxQueuedReports)
        task.cancel()
        await task.value
    }

    // MARK: - Nothing waits for a back-off while holding the drain

    func test_aReportSentWhileAnotherWaitsForItsBackOffGoesOutAtOnce() async {
        let waiting = UUID()
        _ = store.save(item(id: waiting, note: "waiting"))
        _ = store.saveAttempt(id: waiting.uuidString, state: .init(total: 3, lastAt: Date().timeIntervalSince1970))
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        var sent: [String] = []
        reporter.attemptOverride = { queued in
            sent.append(queued.note)
            return .done
        }
        reporter.resumePendingUploads()
        let queued = await waitUntil { reporter.queuedReportsForTesting.count == 1 }
        XCTAssertTrue(queued, "the report that waits is read back")
        await reporter.uploadReport(report: makeReport(), note: "fresh")
        reporter.cancelPendingWork()
        XCTAssertEqual(sent, ["fresh"], "the new report did not wait for the back-off of the other")
        XCTAssertEqual(reporter.queuedReportsForTesting.count, 1, "and the other still waits")
    }

    // MARK: - What was read from disk is checked before it is taken

    func test_aWipeWhileTheFilesAreBeingReadDoesNotBringTheReportsBack() async {
        _ = store.save(item(note: "of the account that left"))
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        var attempts = 0
        reporter.attemptOverride = { _ in
            attempts += 1
            return .done
        }
        reporter.afterLoadForTesting = { [unowned reporter] in reporter.wipeAccountQueue() }
        reporter.resumePendingUploads()
        await reporter.waitForResumeForTesting()
        XCTAssertTrue(reporter.queuedReportsForTesting.isEmpty, "nothing of the stale read is in memory")
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isEmpty)
    }

    func test_aReportFinishedWhileTheFilesAreBeingReadIsNotSentAgain() async {
        let finished = UUID(), other = UUID()
        _ = store.save(item(id: finished, queuedAt: Date(timeIntervalSinceNow: -20), note: "finished"))
        _ = store.save(item(id: other, note: "other"))
        let dir: URL = directory
        let reporter = BugReporter(forTesting: (), queueDirectory: dir)
        var sent: [String] = []
        reporter.attemptOverride = { queued in
            sent.append(queued.note)
            return .done
        }
        // The server took the first report (and it was deleted) after the files were read.
        reporter.afterLoadForTesting = {
            BugReportDiskQueue(directory: dir).remove(id: finished.uuidString)
        }
        reporter.resumePendingUploads()
        await reporter.waitForResumeForTesting()
        XCTAssertEqual(sent, ["other"])
    }

    func test_aSecondResumeTakesOverFromOneThatIsStillReading() async {
        _ = store.save(item(note: "once"))
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        var sent: [String] = []
        reporter.attemptOverride = { queued in
            sent.append(queued.note)
            return .done
        }
        reporter.resumePendingUploads()
        reporter.resumePendingUploads()
        await reporter.waitForResumeForTesting()
        XCTAssertEqual(sent, ["once"], "sent once, not once per call")
    }

    // MARK: - Reports that cannot start are held, with the reason

    func test_aMissingTokenOrServerUrlHoldsTheReportAndSaysWhy() async {
        let since = Date()
        let queued = BugReporter.QueuedReport(report: makeReport(), note: "n", callId: "", diagSnapshot: "", account: "acct-A")

        let unconfigured = BugReporter(forTesting: ())
        unconfigured.accountProvider = { "acct-A" }
        var outcome = await unconfigured.attemptUpload(queued: queued)
        guard case .retry(let status0, _) = outcome else { return XCTFail("held, not dropped") }
        XCTAssertNil(status0)

        let noUrl = BugReporter(forTesting: ())
        noUrl.accountProvider = { "acct-A" }
        noUrl.configure(getToken: { "token" }, getServerUrl: { "" }, getActiveCallId: { nil }, getDiagSnapshot: { "{}" })
        outcome = await noUrl.attemptUpload(queued: queued)
        guard case .retry = outcome else { return XCTFail("held, not dropped") }

        let noToken = BugReporter(forTesting: ())
        noToken.accountProvider = { "acct-A" }
        noToken.configure(getToken: { nil }, getServerUrl: { "https://example.invalid" }, getActiveCallId: { nil },
                          getDiagSnapshot: { "{}" })
        outcome = await noToken.attemptUpload(queued: queued)
        guard case .retry = outcome else { return XCTFail("held, not dropped") }

        let emptyToken = BugReporter(forTesting: ())
        emptyToken.accountProvider = { "acct-A" }
        emptyToken.configure(getToken: { "" }, getServerUrl: { "https://example.invalid" }, getActiveCallId: { nil },
                             getDiagSnapshot: { "{}" })
        outcome = await emptyToken.attemptUpload(queued: queued)
        guard case .retry = outcome else { return XCTFail("held, not dropped") }

        let found = await waitUntil {
            let lines = self.logMessages(since: since)
            return lines.contains("report held why=no_config attempt=1")
                && lines.contains("report held why=no_url attempt=1")
                && lines.filter { $0 == "report held why=no_token attempt=1" }.count >= 2
        }
        XCTAssertTrue(found, "every reason is in the log: \(logMessages(since: since))")
    }

    // MARK: - A report is only sent for the account that queued it

    func test_aReportOfAnotherAccountOrOfNobodyIsDroppedAndNeverSent() async {
        let since = Date()
        let reporter = BugReporter(forTesting: ())
        // A token and a server are there: nothing but the account check can stop the report.
        reporter.configure(getToken: { "token-of-B" }, getServerUrl: { "https://example.invalid" }, getActiveCallId: { nil },
                           getDiagSnapshot: { "{}" })
        reporter.accountProvider = { "acct-B" }
        for stored in ["acct-A", ""] {
            let queued = BugReporter.QueuedReport(report: makeReport(), note: "n", callId: "", diagSnapshot: "", account: stored)
            let outcome = await reporter.attemptUpload(queued: queued)
            guard case .abandon = outcome else { return XCTFail("a report of '\(stored)' must be dropped, got \(outcome)") }
        }
        // Signed out now: even a report that carries an account is not sent.
        reporter.accountProvider = { "" }
        let signedOut = BugReporter.QueuedReport(report: makeReport(), note: "n", callId: "", diagSnapshot: "", account: "acct-A")
        guard case .abandon = await reporter.attemptUpload(queued: signedOut) else { return XCTFail("signed out: dropped") }
        let found = await waitUntil {
            self.logMessages(since: since).filter { $0 == "report dropped why=account trig=manual" }.count >= 3
        }
        XCTAssertTrue(found, "every drop says why: \(logMessages(since: since))")
    }

    func test_theAccountIsStoredWithTheReportAndComesBackWithIt() async throws {
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        reporter.accountProvider = { "acct-A" }
        let started = expectation(description: "attempt started")
        reporter.attemptOverride = { queued in
            XCTAssertEqual(queued.account, "acct-A")
            started.fulfill()
            await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
            return .abandon
        }
        Task { @MainActor in await reporter.uploadReport(report: self.makeReport(), note: "n") }
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(store.loadAll(now: Date(), diagnosticsEnabled: true).loaded.first?.stored.account, "acct-A")
        // Read back by a later launch: the entry still carries it.
        let second = BugReporter(forTesting: (), queueDirectory: directory)
        var seen: [String] = []
        second.attemptOverride = { queued in
            seen.append(queued.account)
            return .done
        }
        second.resumePendingUploads()
        _ = await waitUntil { !seen.isEmpty }
        second.cancelPendingWork()
        XCTAssertEqual(seen, ["acct-A"])
    }

    // MARK: - The account leaves

    func test_wipingTheAccountEmptiesTheQueueInMemoryAndOnDisk() async {
        let reporter = BugReporter(forTesting: (), queueDirectory: directory)
        let firstAttempt = expectation(description: "first attempt done")
        reporter.attemptOverride = { _ in
            firstAttempt.fulfill()
            return .retry(status: 429, retryAfter: "60")
        }
        let task = Task { @MainActor in
            await reporter.uploadReport(report: self.makeReport(), note: "m")
        }
        await fulfillment(of: [firstAttempt], timeout: 10)
        await reporter.uploadReport(report: makeReport(trigger: "abuse"), note: "x")
        XCTAssertEqual(reporter.queuedReportsForTesting.count, 2)
        XCTAssertEqual(store.entryIds().count, 2)
        reporter.wipeAccountQueue()
        XCTAssertTrue(reporter.queuedReportsForTesting.isEmpty)
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isEmpty,
                      "no file of the queue is left, the state files included")
        task.cancel()
        await task.value
    }

    func test_theDiskQueueRemovesEveryFileItHolds() {
        for _ in 0..<2 { _ = store.save(item()) }
        XCTAssertFalse(store.entryIds().isEmpty)
        store.removeEverything()
        XCTAssertTrue(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).isEmpty)
    }

    func test_theTriggerIsAlwaysOneOfTheThreeWordsOfTheLogGrammar() {
        XCTAssertEqual(BugReporter.triggerToken("manual"), "manual")
        XCTAssertEqual(BugReporter.triggerToken("auto"), "auto")
        XCTAssertEqual(BugReporter.triggerToken("abuse"), "abuse")
        XCTAssertEqual(BugReporter.triggerToken("anything else"), "manual")
    }
}
