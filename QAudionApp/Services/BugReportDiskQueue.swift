import Foundation
import UIKit
import QAudionEngine

/// The bug reports that wait for the server, kept on disk so that one survives the app being killed or crashing before the
/// upload ended, and is tried again at the next launch or when the app comes back to the foreground.
///
/// One folder in Application Support, two small files per report:
///   `<id>.report`  the report itself (a binary property list: text, log lines, the screenshot). Written once, atomically.
///   `<id>.state`   how many attempts were made and when the last one was. Rewritten after each attempt; tiny.
/// The report is created with the "unless open" class (it can be written while the phone is locked, and once closed it cannot be
/// read until the phone is unlocked); the state file keeps the after-first-unlock class. The folder is left out of backups.
/// A report that cannot be read because the phone is locked is left alone and tried again later; only one that was read and
/// does not decode is deleted. The queue is bounded: at most `maxEntries` reports and `maxTotalBytes` on disk, the OLDEST goes
/// first; one report is cut down (screenshot first, then the oldest log lines) to `maxEntryBytes`. A report older than
/// `maxAgeSeconds`, or one that failed `maxTotalAttempts` times, is deleted when the queue is read.
///
/// This only stores what `BugReporter` hands it. The upload keeps its own encryption: the plain text kept here is what the app
/// held in memory for the same report (log lines already pass the key scrubber when they enter the ring), and it never leaves the
/// phone except through the encrypted upload.
struct BugReportDiskQueue: Sendable {

    static let maxEntries = 3
    static let maxEntryBytes = 12 * 1024 * 1024
    static let maxTotalBytes = 24 * 1024 * 1024
    static let maxAgeSeconds: TimeInterval = 3 * 24 * 3600
    static let maxTotalAttempts = 24

    /// One log line of a report.
    struct StoredLog: Codable, Sendable {
        var seq: Int64
        var time: Double
        var level: String
        var tag: String
        var message: String
    }

    /// The report as written to disk.
    struct Stored: Codable, Sendable {
        var version: Int = 1
        var id: String
        var trigger: String
        /// The account that was signed in when the report was queued ("" when none): a report is only ever sent for it.
        var account: String
        var capturedAt: Double
        var queuedAt: Double
        var source: Int
        var sendDelayMs: Int
        var logWindowMinutes: Double
        var screenshotCount: Int
        var attachLogs: Bool
        var extraFields: [String: String]
        var note: String
        var callId: String
        var diagSnapshot: String
        var screenshot: Data?
        var logs: [StoredLog]
    }

    struct AttemptState: Codable, Sendable, Equatable {
        var total: Int
        var lastAt: Double
    }

    struct Loaded: Sendable {
        var stored: Stored
        var state: AttemptState
    }

    /// What `BugReporter` hands over to be written (taken on the main actor, converted and written off it).
    struct Item: @unchecked Sendable {
        var id: String
        var trigger: String
        var account: String
        var capturedAt: Date
        var queuedAt: Date
        var source: Int
        var sendDelayMs: Int
        var logWindowMinutes: Double
        var screenshotCount: Int
        var attachLogs: Bool
        var extraFields: [String: String]
        var note: String
        var callId: String
        var diagSnapshot: String
        var screenshot: UIImage?
        var logs: [LiveLogRawEntry]
    }

    enum SaveOutcome: Sendable, Equatable {
        /// Written. `count` reports are on disk now, `kb` is the size of this one.
        case saved(count: Int, kb: Int)
        case failed
    }

    struct LoadResult: Sendable {
        var loaded: [Loaded]
        /// Why each report that was deleted while reading was deleted (`age`, `attempts`, `consent`, `disk`), with its trigger.
        var dropped: [(why: String, trigger: String)]
        /// Reports left on disk because they could not be read now (data protection).
        var locked: Int = 0
    }

    let directory: URL
    /// How the bytes of a report file are read (a test replaces it to make the read fail).
    let readData: @Sendable (URL) throws -> Data

    init(directory: URL, readData: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.directory = directory
        self.readData = readData
    }

    /// Write options of a `.report` file: created even while the phone is locked, unreadable while it is locked once closed.
    static var reportWriteOptions: Data.WritingOptions {
        [.atomic, .completeFileProtectionUnlessOpen]
    }

    /// How reading one report file ended.
    enum StoredRead {
        case ok(Stored)
        /// The file could not be opened now (data protection while the phone is locked, a permission error): it stays for a later pass.
        case locked
        /// The file is not there any more.
        case gone
        /// The file was read and is not a report of this id.
        case corrupt
    }

    /// True for a read error that says the file does not exist.
    static func isMissingError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) { return true }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError { return isMissingError(underlying) }
        return false
    }

    /// Application Support / `bugreports`.
    static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("bugreports", isDirectory: true)
    }

    /// Seconds a report that already failed `totalAttempts` times waits before the next launch or foreground retries it:
    /// none for a report never tried, 60 s doubling to 1 h.
    static func backoffSeconds(totalAttempts: Int) -> TimeInterval {
        guard totalAttempts > 0 else { return 0 }
        let doublings = min(totalAttempts - 1, 6)
        return min(60.0 * Double(1 << doublings), 3600)
    }

    // MARK: - Paths

    private func reportURL(_ id: String) -> URL {
        return directory.appendingPathComponent(id + ".report", isDirectory: false)
    }

    private func stateURL(_ id: String) -> URL {
        return directory.appendingPathComponent(id + ".state", isDirectory: false)
    }

    /// Only a UUID is ever used as a file name.
    private static func isSafeId(_ id: String) -> Bool {
        return UUID(uuidString: id) != nil
    }

    private func prepareDirectory() -> Bool {
        guard FileProtection.prepareDirectory(directory) else { return false }
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return true
    }

    // MARK: - Write

    /// Writes the report, then makes the folder fit its bounds (the oldest reports go first, never this one).
    func save(_ item: Item) -> SaveOutcome {
        guard Self.isSafeId(item.id), prepareDirectory() else { return .failed }
        guard let data = Self.encode(item) else { return .failed }
        do {
            try data.write(to: reportURL(item.id), options: Self.reportWriteOptions)
            try Self.encodeState(AttemptState(total: 0, lastAt: 0))
                .write(to: stateURL(item.id), options: FileProtection.atomicWriteOptions)
        } catch {
            try? FileManager.default.removeItem(at: reportURL(item.id))
            return .failed
        }
        enforceBounds(keeping: item.id)
        return .saved(count: entryIds().count, kb: (data.count + 1023) / 1024)
    }

    /// Records one more attempt of a report.
    @discardableResult
    func saveAttempt(id: String, state: AttemptState) -> Bool {
        guard Self.isSafeId(id), FileManager.default.fileExists(atPath: reportURL(id).path) else { return false }
        do {
            try Self.encodeState(state).write(to: stateURL(id), options: FileProtection.atomicWriteOptions)
            return true
        } catch {
            return false
        }
    }

    /// Deletes every file of the queue (the account left: logout, remote wipe, account deletion).
    func removeEverything() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    func remove(id: String) {
        guard Self.isSafeId(id) else { return }
        try? FileManager.default.removeItem(at: reportURL(id))
        try? FileManager.default.removeItem(at: stateURL(id))
    }

    /// Whether the report file of this id is on disk.
    func hasReport(id: String) -> Bool {
        return Self.isSafeId(id) && FileManager.default.fileExists(atPath: reportURL(id).path)
    }

    /// Deletes the reports of a trigger (the diagnostics opt-in was switched off: automatic reports must not stay). Reads and
    /// decodes every report: call it off the main actor. A report that cannot be read now (the phone is locked) is left.
    func removeAll(trigger: String) {
        for id in entryIds() {
            if case .ok(let stored) = readStored(id), stored.trigger == trigger { remove(id: id) }
        }
    }

    // MARK: - Read

    /// Every report on disk, oldest first. A file that was read and does not decode, a report that is too old or failed too often,
    /// and an automatic report while the opt-in is off are deleted and counted in `dropped`. A file that cannot be read now
    /// because of data protection (the phone is locked) is kept and counted in `locked`.
    func loadAll(now: Date, diagnosticsEnabled: Bool) -> LoadResult {
        var result = LoadResult(loaded: [], dropped: [])
        for id in entryIds() {
            let stored: Stored
            switch readStored(id) {
            case .ok(let value):
                stored = value
            case .locked:
                // Not readable now: the age limit still applies, from the file's date (a report is written once).
                let attrs = try? FileManager.default.attributesOfItem(atPath: reportURL(id).path)
                if let modified = attrs?[.modificationDate] as? Date,
                   now.timeIntervalSince(modified) > Self.maxAgeSeconds {
                    remove(id: id)
                    result.dropped.append((why: "age", trigger: "manual"))
                } else {
                    result.locked += 1
                }
                continue
            case .gone:
                continue
            case .corrupt:
                remove(id: id)
                result.dropped.append((why: "disk", trigger: "manual"))
                continue
            }
            let state = readState(id)
            if now.timeIntervalSince1970 - stored.queuedAt > Self.maxAgeSeconds {
                remove(id: id)
                result.dropped.append((why: "age", trigger: stored.trigger))
            } else if state.total >= Self.maxTotalAttempts {
                remove(id: id)
                result.dropped.append((why: "attempts", trigger: stored.trigger))
            } else if stored.trigger == "auto" && !diagnosticsEnabled {
                remove(id: id)
                result.dropped.append((why: "consent", trigger: stored.trigger))
            } else {
                result.loaded.append(Loaded(stored: stored, state: state))
            }
        }
        result.loaded.sort { $0.stored.queuedAt < $1.stored.queuedAt }
        return result
    }

    /// Ids of the reports on disk (a `.report` file each).
    func entryIds() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var ids: [String] = []
        for name in names where name.hasSuffix(".report") {
            let id = String(name.dropLast(".report".count))
            if Self.isSafeId(id) { ids.append(id) }
        }
        return ids
    }

    private func readStored(_ id: String) -> StoredRead {
        let data: Data
        do {
            data = try readData(reportURL(id))
        } catch {
            // Not opened at all: the phone is locked (data protection, a permission error) or the disk failed. The file is not
            // judged and stays for a later pass; only a file that was read and does not decode is deleted.
            return Self.isMissingError(error) ? .gone : .locked
        }
        guard let stored = try? PropertyListDecoder().decode(Stored.self, from: data), stored.id == id else { return .corrupt }
        return .ok(stored)
    }

    private func readState(_ id: String) -> AttemptState {
        guard let data = try? Data(contentsOf: stateURL(id)),
              let state = try? PropertyListDecoder().decode(AttemptState.self, from: data) else {
            return AttemptState(total: 0, lastAt: 0)
        }
        return state
    }

    // MARK: - Bounds

    private func fileBytes(_ url: URL) -> Int {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
        return size ?? 0
    }

    private func enforceBounds(keeping keep: String) {
        var entries: [(id: String, modified: Date, bytes: Int)] = []
        for id in entryIds() {
            let attrs = try? FileManager.default.attributesOfItem(atPath: reportURL(id).path)
            let modified = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
            entries.append((id: id, modified: modified, bytes: fileBytes(reportURL(id)) + fileBytes(stateURL(id))))
        }
        entries.sort { $0.modified < $1.modified }
        var total = entries.reduce(0) { $0 + $1.bytes }
        var count = entries.count
        for e in entries where count > Self.maxEntries || total > Self.maxTotalBytes {
            if e.id == keep { continue }
            remove(id: e.id)
            count -= 1
            total -= e.bytes
        }
    }

    // MARK: - Encoding

    private static func encodeState(_ state: AttemptState) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(state)
    }

    /// The bytes of one report, cut down to `maxEntryBytes`: the screenshot goes first (a PNG of a full screen is the large part),
    /// then the oldest log lines, half at a time.
    static func encode(_ item: Item) -> Data? {
        var stored = Stored(
            id: item.id, trigger: item.trigger, account: item.account, capturedAt: item.capturedAt.timeIntervalSince1970,
            queuedAt: item.queuedAt.timeIntervalSince1970, source: item.source, sendDelayMs: item.sendDelayMs,
            logWindowMinutes: item.logWindowMinutes, screenshotCount: item.screenshotCount, attachLogs: item.attachLogs,
            extraFields: item.extraFields, note: item.note, callId: item.callId, diagSnapshot: item.diagSnapshot,
            screenshot: item.screenshot?.pngData(),
            logs: item.logs.map {
                StoredLog(seq: $0.seq, time: $0.timestamp.timeIntervalSince1970, level: $0.level, tag: $0.tag, message: $0.message)
            })
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard var data = try? encoder.encode(stored) else { return nil }
        if data.count > maxEntryBytes, let image = item.screenshot {
            // Smaller image bytes first: the same screenshot as a JPEG.
            stored.screenshot = image.jpegData(compressionQuality: 0.7)
            guard let again = try? encoder.encode(stored) else { return nil }
            data = again
        }
        if data.count > maxEntryBytes {
            stored.screenshot = nil
            guard let again = try? encoder.encode(stored) else { return nil }
            data = again
        }
        var guardRounds = 0
        while data.count > maxEntryBytes && !stored.logs.isEmpty && guardRounds < 16 {
            stored.logs = Array(stored.logs.suffix(stored.logs.count / 2))
            guard let again = try? encoder.encode(stored) else { return nil }
            data = again
            guardRounds += 1
        }
        return data.count > maxEntryBytes ? nil : data
    }

    /// The in-memory form of a report read back (the screenshot decoded here, on the caller's actor).
    static func logEntries(of stored: Stored) -> [LiveLogRawEntry] {
        return stored.logs.map {
            LiveLogRawEntry(seq: $0.seq, timestamp: Date(timeIntervalSince1970: $0.time),
                            level: $0.level, tag: $0.tag, message: $0.message)
        }
    }
}
