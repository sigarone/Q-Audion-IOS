import Foundation
import os
import Darwin
import QAudionEngine

/// W415 — in-memory ring buffer + helper API for app-side runtime
/// logging. Two goals:
///   1. Capture diagnostic context that the user can export from
///      Settings → Diagnostica when no Mac is connected to the iPhone
///      (the standard Console.app workflow assumes USB pairing).
///   2. Provide a single bottleneck (`RTLog.info/warn/error`) that
///      writes to BOTH the standard `os_log` system (for Console.app
///      when available) AND a process-local ring buffer that
///      DiagnosticsExportScreen can dump + upload to the server for
///      out-of-band analysis.
///
/// **Sizing:** 5000 lines × ~256 bytes ≈ 1.25 MB resident. Old
/// entries are evicted FIFO. The user's "Carica al server" action
/// snapshots the buffer into a UTF-8 .log file and POSTs via the
/// existing `/api/v1/files/upload`, returning a fileId the user can
/// share verbally so the maintainer pulls it via REST admin token.
@MainActor
public final class RuntimeLogSink: ObservableObject {

    public static let shared = RuntimeLogSink()

    public struct Entry: Identifiable {
        public let id = UUID()
        /// W417 — monotonic sequence number assigned at insert time.
        public let seq: Int64
        public let timestamp: Date
        public let level: Level
        public let tag: String
        public let message: String
    }

    public enum Level: String, Codable {
        case debug, info, warn, error

        var symbol: String {
            switch self {
            case .debug: return "🔵"
            case .info:  return "ℹ️"
            case .warn:  return "⚠️"
            case .error: return "❌"
            }
        }
    }

    /// 2026-10-02: 5000 -> 12000. A group call logs ~1700 lines a minute (report
    /// 93005f73: 3489 lines in its 2-minute tail), so 5000 could not hold the 4-minute
    /// window a group-call bug report now carries (`AppState.bugReportLogWindowMinutes`).
    /// The ring itself lives outside the main actor (`runtimeLogRing`, lock-protected): the log
    /// shipper reads it and `RTLog` appends to it from any thread, so neither depends on the
    /// main thread. W417 — each entry gets a
    /// monotonic sequence number at insert time, independent of the FIFO eviction.
    private let ring = runtimeLogRing

    /// Bumped every time `record` adds a new line so SwiftUI views
    /// observing this sink re-render. Cheap monotonic counter.
    @Published public private(set) var entryCount: Int = 0

    private init() {}

    /// `at` is when the line was produced. A line written off the main thread no longer comes through here:
    /// `RTLog` writes it to the ring on its own thread (`recordFromAnyThread`).
    public func record(level: Level, tag: String, _ message: String, at: Date = Date()) {
        record(level: level, tag: tag, message, origin: .app, at: at)
    }

    /// Where a recorded line comes from. It decides one thing: whether the line is mirrored to the sink's own
    /// `Logger` (`mirrorsToOSLog`).
    enum Origin {
        /// `RTLog.*` and every other line the app writes through the sink: mirrored to OSLog.
        case app
        /// A line the stdout/stderr tee read from the process's OWN stdout or stderr. Never mirrored: the tee's
        /// input is already what the process printed, and a mirror line goes back to stderr whenever the process runs
        /// with `OS_ACTIVITY_DT_MODE` set (every `xcodebuild test` run, a run from Xcode), straight into the tee
        /// that read it. That loop is what flooded the CI job log (3.3 GB, the host app starved): see
        /// `StdoutTeeLines`.
        case stdoutTee
    }

    /// The one rule of the OSLog mirror: the tee's own lines are never written back to the stream the tee reads.
    static func mirrorsToOSLog(_ origin: Origin) -> Bool {
        switch origin {
        case .app: return true
        case .stdoutTee: return false
        }
    }

    func record(level: Level, tag: String, _ message: String, origin: Origin, at: Date = Date()) {
        // W-KEYSCRUB (2026-09-21) -- THE choke point for key material. Every line that enters the
        // app's log (RTLog from app code AND the stdout/stderr tee, i.e. whatever the native
        // library prints) passes here, so the ring, the on-screen viewer, the text export, the
        // bug-report tail, the live-log shipper, the OSLog mirror and `BugReporter.onError` only
        // ever see `safeMessage`. `LogRedactor` applies the same function again at every egress
        // (defence in depth). Cost on this (main) thread: one linear pass over the bytes of the
        // line, no allocation for a clean line (see `KeyMaterialScrubber`).
        let safeMessage: String = Self.appendToRing(
            level: level, tag: tag, message, at: at, mirrorToOSLog: Self.mirrorsToOSLog(origin))
        // Bump observable count on main (we're already @MainActor).
        entryCount &+= 1
        // W559 — feed errors into the auto-detection window.
        if level == .error {
            BugReporter.shared.onError(tag: tag, message: safeMessage)
        }
    }

    /// The part of recording a line that needs no main thread: key-material scrub, breadcrumb,
    /// the ring, the OSLog mirror. Returns the scrubbed message.
    nonisolated private static func appendToRing(
        level: Level, tag: String, _ message: String, at: Date, mirrorToOSLog: Bool
    ) -> String {
        // W-KEYSCRUB (2026-09-21) -- THE choke point for key material (see `record`).
        let safeMessage: String = LogRedactor.scrubKeyMaterial(message)
        // W-CRASHCRUMBS — every RTLog.* call AND every tee'd print(...) line passes through here,
        // so this is the ONE place that feeds the crash breadcrumb ring, already-scrubbed. See
        // `CrashBreadcrumbs`'s own header for why this is safe to read from a POSIX signal handler.
        CrashBreadcrumbs.add(level.rawValue, tag, safeMessage)
        runtimeLogRing.append { seq in
            Entry(seq: seq, timestamp: at, level: level, tag: tag, message: safeMessage)
        }
        // Mirror to OSLog for Console.app + retain the formatted
        // form so a future os_log_store snapshot picks it up too.
        // `.private` so Apple sysdiagnose / device
        // log captures redact tag+message as <private>, while a
        // developer attached via Console.app (or the in-app dump)
        // still sees the full text. Prevents inadvertent leak of
        // app-authored diagnostics through OS-level log collection.
        // A line the tee read from stdout/stderr is NOT mirrored (`Origin.stdoutTee`): see `mirrorsToOSLog`.
        if mirrorToOSLog {
            switch level {
            case .debug: runtimeOSLogger.debug("[\(tag, privacy: .private)] \(safeMessage, privacy: .private)")
            case .info:  runtimeOSLogger.info("[\(tag, privacy: .private)] \(safeMessage, privacy: .private)")
            case .warn:  runtimeOSLogger.warning("[\(tag, privacy: .private)] \(safeMessage, privacy: .private)")
            case .error: runtimeOSLogger.error("[\(tag, privacy: .private)] \(safeMessage, privacy: .private)")
            }
        }
        return safeMessage
    }

    /// `RTLog` from a thread that is not the main thread: the line reaches the ring and the OSLog
    /// mirror at once, on the calling thread. Only the observable counter (and the error hook of
    /// the bug reporter) hop to the main actor afterwards, so the log does not wait for it.
    nonisolated static func recordFromAnyThread(
        level: Level, tag: String, _ message: String, at: Date, mirrorToOSLog: Bool = true
    ) {
        let safeMessage: String = appendToRing(level: level, tag: tag, message, at: at, mirrorToOSLog: mirrorToOSLog)
        Task { @MainActor in
            RuntimeLogSink.shared.noteRecordedElsewhere(level: level, tag: tag, safeMessage)
        }
    }

    /// Main actor: the UI-side bookkeeping of a line already written to the ring.
    private func noteRecordedElsewhere(level: Level, tag: String, _ safeMessage: String) {
        entryCount &+= 1
        if level == .error {
            BugReporter.shared.onError(tag: tag, message: safeMessage)
        }
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Snapshot of the current buffer formatted for log export.
    /// One line per entry, ISO8601-ish timestamp, level, tag, body.
    /// Every message goes through `redactStructured` (FIX-11, 2026-09-12):
    /// the export is shared by the user with support and the bug-report
    /// tail is uploaded; the incremental shipper (`LiveLogWorker`) already
    /// scrubbed, and the three egress paths must not differ in what they
    /// strip.
    public func snapshot() -> String {
        let copy = ring.snapshot()
        var out = String()
        out.reserveCapacity(copy.count * 200)
        for e in copy {
            out.append(Self.isoFormatter.string(from: e.timestamp))
            out.append(" ")
            out.append(e.level.rawValue.uppercased())
            out.append(" [")
            out.append(e.tag)
            out.append("] ")
            out.append(RuntimeLogSink.redactStructured(e.message))
            out.append("\n")
        }
        return out
    }

    /// W559 — Returns the last `minutes` minutes of log entries as a
    /// plain-text string formatted as `[timestamp] [LEVEL] [tag] message`.
    /// Thread-safe; allocates a temporary copy of the ring buffer.
    ///
    /// W-REPORTFREEZE (2026-10-03): the redaction of every message is the expensive part (up
    /// to 12,000 entries of regex passes), so it lives in `BugReportLogFormatter`, which is
    /// not main-actor isolated. The bug report no longer calls this: it takes
    /// `recentRawEntries` on the main actor (a cheap copy) and formats off it.
    public func recentLogsAsString(minutes: Double = 2.0) -> String {
        return BugReportLogFormatter.format(recentRawEntries(minutes: minutes))
    }

    /// The last `minutes` minutes of the ring, oldest first, UNREDACTED: a copy under the lock
    /// and a filter, nothing else, so it is cheap to run on the main actor. The caller
    /// redacts (`BugReportLogFormatter.format`) wherever it is not blocking the UI.
    func recentRawEntries(minutes: Double) -> [LiveLogRawEntry] {
        let copy = ring.snapshot()
        let cutoff = Date().addingTimeInterval(-minutes * 60.0)
        var out: [LiveLogRawEntry] = []
        out.reserveCapacity(copy.count)
        for e in copy where e.timestamp >= cutoff {
            out.append(LiveLogRawEntry(seq: e.seq,
                                       timestamp: e.timestamp,
                                       level: e.level.rawValue,
                                       tag: e.tag,
                                       message: e.message))
        }
        return out
    }

    /// W-LIVELOGOFFMAIN (2026-09-21) -- raw, UNREDACTED read for `LiveLogStreamer`'s off-main
    /// worker (replaces `entriesSince`). This is the ONLY part of the shipper that has to touch
    /// the main actor, because the ring is main-actor state; it does the least possible there:
    /// under the lock it walks back from the newest entry to the first one the caller has not
    /// seen, so the cost is proportional to the NEW entries (typically a few dozen every 3 s),
    /// and copies at most `maxCount` of them. Redaction and JSON building, which used to run
    /// here for the WHOLE unshipped ring on every attempt, now happen on the worker.
    ///
    /// `skippedOlder` counts entries newer than `since` that were left out because more than
    /// `maxCount` were pending (the newest `maxCount` are returned, oldest-first): the worker
    /// records them as dropped instead of preparing lines it has no room for.
    ///
    /// Not main-actor isolated: the ring is lock-protected storage outside the actor, so the worker
    /// calls this on its own thread, with no hop to the main thread.
    nonisolated static func rawEntriesSince(seq since: Int64, maxCount: Int) -> LiveLogRawBatch {
        let batch = runtimeLogRing.entriesSince(seq: since, maxCount: maxCount) { e in
            LiveLogRawEntry(seq: e.seq,
                            timestamp: e.timestamp,
                            level: e.level.rawValue,
                            tag: e.tag,
                            message: e.message)
        }
        return LiveLogRawBatch(entries: batch.entries, skippedOlder: batch.skippedOlder)
    }

    /// Drop everything. Used by Settings → "Pulisci log".
    public func clear() {
        ring.removeAll()
        entryCount = 0
    }

    /// View-side accessor. SwiftUI list reads this; `entryCount`
    /// drives invalidation so we don't leak the lock.
    public var snapshotEntries: [Entry] {
        return ring.snapshot()
    }

    // MARK: - W416 stdout/stderr tee

    /// Holds the duplicated original stdout fd so we can keep
    /// forwarding to Console.app after we redirect to the pipe.
    private var origStdoutFd: Int32 = -1
    private var origStderrFd: Int32 = -1
    private var stdoutPipeSource: DispatchSourceRead?
    private var teeAttached: Bool = false

    // W-LIVELOGOFFMAIN (2026-09-21) -- the redactors (stdout-tee scrub and the
    // P2 fail-closed EGRESS scrub) now live, unchanged, in `LogRedactor`, which is not
    // main-actor isolated: the log shipper's worker runs them off the main thread. These
    // forwards keep every existing call site exactly as it was, on the one implementation.
    private static func redact(_ line: String) -> String {
        return LogRedactor.redact(line)
    }

    /// P2 EGRESS redactor, also reused by `TelemetryService.emit()` so the
    /// structured-event path gets the SAME fail-closed scrub as the text
    /// path before `sealBatch`. Exposed (public) for that second egress;
    /// the implementation and its UNCONDITIONAL nature are unchanged (see
    /// `LogRedactor.redactStructured`).
    public static func redactStructured(_ line: String) -> String {
        return LogRedactor.redactStructured(line)
    }

    /// W416 — capture every `print(...)` (stdlib, third-party, OS-level
    /// stderr noise) into the ring buffer too, so the user doesn't have
    /// to hand-convert ~100 existing print sites to RTLog. Idempotent.
    ///
    /// **How:** create an unnamed pipe, dup2 STDOUT_FILENO + STDERR_FILENO
    /// onto its write end, then in a background DispatchSourceRead
    /// loop read from the read end and:
    ///   1. write the bytes back to the SAVED original stdout/stderr fd
    ///      → Console.app + Xcode console still see everything as before;
    ///   2. parse the chunk as UTF-8 lines and `record(...)` each one
    ///      with tag "stdout" so the buffer + diagnostic dump capture
    ///      every line that any code path emits.
    ///
    /// **The sink never re-captures its own writes:** the sink's `Logger` mirror of a recorded line is echoed to
    /// stderr by a process that runs with `OS_ACTIVITY_DT_MODE` (every `xcodebuild test` run, a run from Xcode), and
    /// stderr is this pipe, so without a guard every recorded line would come back as a new `[runtime] [stdout] ...`
    /// line, one level deeper on every pass. Two independent defences: the tee records its lines with
    /// `Origin.stdoutTee` (never mirrored), and it drops the echo of the sink's own mirror instead of recording
    /// it, since recording it would mirror it to OSLog again and loop (`StdoutTeeLines.isOwnOSLogMirror`, on the
    /// raw line). Lines are assembled across reads (`StdoutTeeLines.Assembler`), so a line cut at the end of a
    /// read is judged as one line.
    ///
    /// **Cost:** ≈ 4KB transient buffer per read, one background
    /// dispatch source per process. No measurable overhead at typical
    /// log rates (< 100 lines/s).
    ///
    /// **Always-on:** `QAudionApp.onAppear` calls this once at launch.
    /// Combined with the FIFO ring buffer eviction (oldest 10% dropped
    /// when capacity exceeded), the system stays bounded — after 50
    /// telephone calls the buffer simply wraps over, never grows.
    public func attachStdoutTee() {
        guard !teeAttached else { return }
        var pipeFds = [Int32](repeating: 0, count: 2)
        guard pipe(&pipeFds) == 0 else {
            print("[RuntimeLogSink] pipe() failed errno=\(errno)")
            return
        }
        let readFd = pipeFds[0]
        let writeFd = pipeFds[1]

        // Save originals so the tee can forward to Console.app/Xcode.
        origStdoutFd = dup(STDOUT_FILENO)
        origStderrFd = dup(STDERR_FILENO)

        // Redirect both streams to the pipe write end.
        dup2(writeFd, STDOUT_FILENO)
        dup2(writeFd, STDERR_FILENO)
        close(writeFd)

        // Disable stdout buffering so prints surface promptly.
        setvbuf(stdout, nil, _IONBF, 0)
        setvbuf(stderr, nil, _IONBF, 0)

        let queue = DispatchQueue(label: "qaudion.runtime.stdout-tee", qos: .utility)
        let source = DispatchSource.makeReadSource(fileDescriptor: readFd, queue: queue)
        // Complete lines out of the 4096-byte chunks: only this handler (one serial queue) touches it.
        let assembler = StdoutTeeLines.Assembler()
        // Repeated native output (a line the audio engine prints dozens of times a second) is cut to one line per
        // window plus a summary: same single-queue rule as the assembler.
        // Its pending summaries are also flushed by a timer on this same queue when no later line arrives.
        // The window is wider while the device is under thermal pressure: the same lines, counted over a longer window.
        let limiter = StdoutTeeLines.RateLimiter(queue: queue, redact: { RuntimeLogSink.redact($0) }, onFlush: { lines in
            let flushedAt = Date()
            for out in lines {
                // Straight into the ring on this queue (never mirrored back to OSLog): no hop to the
                // main thread. The line is scrubbed here: the limiter works on the raw line (see below).
                RuntimeLogSink.recordFromAnyThread(
                    level: .info, tag: "stdout", RuntimeLogSink.redact(out), at: flushedAt, mirrorToOSLog: false)
            }
        })
        limiter.window = {
            ThermalPressureFlag.shared.isThinned
                ? StdoutTeeLines.RateLimiter.thinnedWindowSeconds : StdoutTeeLines.RateLimiter.windowSeconds
        }
        source.setEventHandler { [weak self] in
            guard let self = self else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            let n = read(readFd, &buf, buf.count)
            let readAt = Date()
            if n > 0 {
                // 1) Forward to the saved original stdout/stderr so
                //    Console.app + Xcode still see the line. W-KEYSCRUB: this raw
                //    byte forward is the ONE consumer that is deliberately not scrubbed
                //    (chunks are cut at arbitrary bytes, and it goes to the developer
                //    console of an attached debugger, never to a file, the ring or the
                //    network); the parsed lines below are scrubbed by `redact` and `record`.
                _ = write(self.origStdoutFd, buf, n)
                // 2) Parse + record into the ring buffer.
                let lines = assembler.lines(from: buf[0..<n])
                CallWorkMeter.shared.count(.outputLines, lines.count)
                for var line in lines {
                    // The media library's own stderr copies carry no severity and include its INFO lines: they
                    // are dropped here, by shape, before any other work. Its warnings and errors arrive again
                    // behind a mark (see `NativeLogLines`), which is removed; the line then goes on as usual.
                    if let original = NativeLogLines.forwarded(line) {
                        line = original
                    } else if NativeLogLines.isDirectCopy(line) {
                        continue
                    }
                    // The sink never re-captures its own writes: the console echo of its OSLog mirror
                    // (a process run with OS_ACTIVITY_DT_MODE echoes every Logger line to stderr, i.e. into this
                    // pipe) is dropped here, on the RAW line, before any redaction rewrites its prefix.
                    if StdoutTeeLines.isOwnOSLogMirror(line) { continue }
                    // Scrub obvious secrets out of
                    // captured stdout/stderr BEFORE they enter the
                    // ring buffer (which can be uploaded by the
                    // diagnostics dump). Redaction runs off-main.
                    // W-KEYSCRUB: `redact` starts with the key-material scrub,
                    // so the key bytes are already gone before the hop to the
                    // main actor; `record` scrubs once more (idempotent).
                    // The limiter comes FIRST, on the raw line (its key hides every number, so two lines that differ in a
                    // secret are still two different lines only by their words): a stream of 50 identical lines a second
                    // used to pay the whole scrub 50 times a second to be thrown away. Only what it lets through (a line
                    // that is not a repeat, or a summary) is scrubbed, and `record` scrubs once more.
                    for out in limiter.admit(line, now: ProcessInfo.processInfo.systemUptime) {
                        let safe: String = RuntimeLogSink.redact(out)
                        // A captured line is never mirrored back to OSLog (second defence), and does
                        // not wait for the main thread.
                        RuntimeLogSink.recordFromAnyThread(
                            level: .info, tag: "stdout", safe, at: readAt, mirrorToOSLog: false)
                    }
                }
            }
        }
        source.setCancelHandler {
            limiter.stop()
            close(readFd)
        }
        source.resume()
        stdoutPipeSource = source
        teeAttached = true
        // Confirm via OSLog so even if stdout gets weird the wiring
        // is visible in Console.app.
        runtimeOSLogger.info("[RuntimeLogSink] stdout/stderr tee attached")
    }

    /// Detach the stdout tee. Mostly for tests — production app
    /// keeps it attached for the process lifetime.
    public func detachStdoutTee() {
        guard teeAttached else { return }
        if origStdoutFd >= 0 { dup2(origStdoutFd, STDOUT_FILENO); close(origStdoutFd); origStdoutFd = -1 }
        if origStderrFd >= 0 { dup2(origStderrFd, STDERR_FILENO); close(origStderrFd); origStderrFd = -1 }
        stdoutPipeSource?.cancel()
        stdoutPipeSource = nil
        teeAttached = false
    }
}

/// The log ring, shared by the sink and by the log shipper's worker. A global rather than a member of
/// the main-actor `RuntimeLogSink` so it can be reached from any thread.
let runtimeLogRing = SequencedRing<RuntimeLogSink.Entry>(maxEntries: 12000, seqOf: { $0.seq })

/// OSLog mirror of the sink: Console.app on a connected Mac sees the same lines. Subsystem matches
/// the bundle id so a developer can filter on `process == QAudionApp`.
private let runtimeOSLogger = Logger(subsystem: "com.qaudion.app", category: "runtime")

/// Convenience global facade. Call `RTLog.info(...)` from any
/// production code path; on the main thread it records at once, from any other thread it writes to
/// the ring on the calling thread (the main actor only gets the UI bookkeeping).
public enum RTLog {
    public static func debug(_ tag: String, _ message: String) { dispatch(.debug, tag, message) }
    public static func info (_ tag: String, _ message: String) { dispatch(.info,  tag, message) }
    public static func warn (_ tag: String, _ message: String) { dispatch(.warn,  tag, message) }
    public static func error(_ tag: String, _ message: String) { dispatch(.error, tag, message) }

    private static func dispatch(_ level: RuntimeLogSink.Level, _ tag: String, _ message: String) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                RuntimeLogSink.shared.record(level: level, tag: tag, message)
            }
        } else {
            RuntimeLogSink.recordFromAnyThread(level: level, tag: tag, message, at: Date())
        }
    }
}

/// Pure helpers of the stdout/stderr tee (`RuntimeLogSink.attachStdoutTee`). They live outside the main-actor
/// `RuntimeLogSink` because the tee reads on its own background queue.
enum StdoutTeeLines {

    /// The `Logger` category of the sink's own OSLog mirror (`RuntimeLogSink.osLogger`).
    static let osLogCategory = "runtime"

    /// `2026-10-04 02:11:05.328185+0000 QAudionApp[6733:26267] [runtime] ...`: the shape in which a process that runs
    /// with `OS_ACTIVITY_DT_MODE` echoes a `Logger` line to stderr: date, time with fractional seconds and zone, the
    /// process name, `[pid:tid]`, `[category]`, then the message. The category is the sink's own, so the echo of any
    /// other subsystem's line is not matched. A subsystem before the category (`[subsystem:category]`) is accepted
    /// too, in case another OS version prints it. Not anchored: XCTest writes the token `XCTestOutputBarrier` (no line
    /// feed) after each of its outputs, so under `xcodebuild test` the next line the process writes, an echo included,
    /// arrives with that token glued in front of it; an echo that is not at the very start of its line is still the
    /// echo (see `isOwnOSLogMirror`, which looks at the head of the line only).
    private static let ownMirrorPrefix: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+[+-]\d{4} [^\s\[\]]+\[\d+:\d+\] \[(?:[A-Za-z0-9._-]+:)?"#
            + NSRegularExpression.escapedPattern(for: osLogCategory) + #"\](?: |$)"#)

    /// True for a line that is the console echo of the sink's OWN OSLog mirror. The tee must drop it: recording it
    /// would write it to OSLog again (a feedback loop) or, with the mirror off, duplicate every `RTLog` line in the
    /// ring. Judged on the RAW line, before `LogRedactor` rewrites the time and the `[pid:tid]` of its prefix. Only the
    /// head of the line (its first 160 UTF-16 units) is looked at.
    static func isOwnOSLogMirror(_ line: String) -> Bool {
        guard let regex = ownMirrorPrefix else { return false }
        let head = NSRange(location: 0, length: min(line.utf16.count, 160))
        return regex.firstMatch(in: line, options: [], range: head) != nil
    }

    /// Caps repeated lines. Lines are grouped by a key (the line with every run of digits replaced by `#`): the first
    /// line of a key in a window passes, the following ones in the same window are counted, and when the window is
    /// over a single summary line says how many were left out, the last number of the line and the largest one seen
    /// (e.g. a glitch counter and a gap in ms). A line that starts with `[` is a tagged line of the app, and a line
    /// that reads as a warning or an error (`LogSeverity`), and always passes. A key that was repeated in
    /// `sustainedAfter` windows in a row is a steady stream, not a burst (a playout glitch warning at the rate of the audio
    /// callback lasts the whole call): its next windows are `sustainedWindowSeconds` long, so a stream of 50 lines a second
    /// costs two lines every 15 seconds instead of two a second, with the same counts. Used by ONE serial queue only.
    final class RateLimiter: @unchecked Sendable {
        static let windowSeconds: TimeInterval = 1.0
        /// The window while the device is under thermal pressure.
        static let thinnedWindowSeconds: TimeInterval = 5.0
        /// The window of a key that kept repeating (the cadence of the `[Call]` line).
        static let sustainedWindowSeconds: TimeInterval = 15.0
        /// Windows in a row with repeats before a key is a steady stream.
        static let sustainedAfter = 2
        static let maxKeys = 64
        static let maxKeyLength = 200

        private struct Slot {
            var windowStart: TimeInterval
            var suppressed: Int = 0
            var lastNumber: Int?
            var maxNumber: Int?
            var sample: String
            /// The window of this slot is the long one.
            var sustained = false
            /// The scrub left the first line of the window as it was: only then are its numbers (`last=`, `max=`) of the
            /// summary taken from the raw lines. A line that the scrub changed (a secret, a position, an address) has numbers
            /// that must not be repeated, and the summary then carries none.
            var numbersSafe = true
            /// The first line of the window, as read: a later line identical to it was already judged by the scrub.
            var firstLine = ""
        }

        /// How many windows in a row a key repeated, and when the last of them ended.
        private struct Streak {
            var windows: Int
            var endedAt: TimeInterval
        }

        private var slots: [String: Slot] = [:]
        private var streaks: [String: Streak] = [:]
        private let queue: DispatchQueue?
        private let onFlush: (([String]) -> Void)?
        /// The scrub of the log, applied to the first line of each window to make the sample of the summary. The limiter sees the
        /// RAW line (it runs before the scrub, so that a repeated line costs no scrub); nothing of a raw line but its words with
        /// the digits hidden may reach a summary, and only after this.
        private let redact: (String) -> String
        private var timer: DispatchSourceTimer?
        /// The length of a window, asked at every use; set once before the first line, from the owning queue's setup.
        var window: @Sendable () -> TimeInterval = { RateLimiter.windowSeconds }

        /// Number of keys currently tracked (never above `maxKeys`).
        var trackedKeyCount: Int { slots.count }

        private func length(of slot: Slot) -> TimeInterval {
            slot.sustained ? max(window(), Self.sustainedWindowSeconds) : window()
        }

        /// With a `queue` (the one that calls `admit`) and `onFlush`, a window that ends with no later line still
        /// has its summary delivered: a timer on that queue fires when the oldest suppressing window ends.
        init(queue: DispatchQueue? = nil, redact: @escaping (String) -> String = { $0 },
             onFlush: (([String]) -> Void)? = nil) {
            self.queue = queue
            self.redact = redact
            self.onFlush = onFlush
        }

        /// Cancel the timer. Call from the owning queue when the tee is torn down.
        func stop() {
            timer?.cancel()
            timer = nil
        }

        /// The lines to record for `line` read at `now` (monotonic seconds): the summaries of the windows that ended
        /// (any key), then the line itself unless it is a repeat inside its window.
        func admit(_ line: String, now: TimeInterval) -> [String] {
            var out = flushExpired(now: now)
            if line.hasPrefix("[") || LogSeverity.looksSevere(line) {
                out.append(line)
                return out
            }
            let key = Self.normalizedKey(line)
            if var slot = slots[key], now - slot.windowStart < length(of: slot) {
                slot.suppressed += 1
                // Lines of one window share a key with the digits hidden, so a harmless first line says nothing about a later one
                // (`x 1.2,3.4`, then `x 45.464211,9.190025`): EVERY line is judged by the scrub, and once one of them changes under
                // it the window keeps no number at all.
                // A line with no number has nothing to leak, and a line identical to the first of the window was judged with it:
                // neither is scrubbed again (a steady stream of one line costs no scrub at all).
                if slot.numbersSafe, let n = Self.lastNumber(in: line) {
                    if line == slot.firstLine || redact(line) == line {
                        slot.lastNumber = n
                        slot.maxNumber = max(slot.maxNumber ?? n, n)
                    } else {
                        slot.numbersSafe = false
                        slot.lastNumber = nil
                        slot.maxNumber = nil
                    }
                }
                slots[key] = slot
                if slot.suppressed == 1 { armTimer(now: now) }
                return out
            }
            if slots[key] == nil && slots.count >= Self.maxKeys {
                // Too many distinct lines to track: let this one through untracked.
                out.append(line)
                return out
            }
            // The sample is the SCRUBBED first line of the window with its digits hidden, never the raw key.
            let scrubbed = redact(line)
            var fresh = Slot(windowStart: now, sample: String(Self.normalizedKey(scrubbed).prefix(Self.maxKeyLength)))
            fresh.numbersSafe = scrubbed == line
            fresh.firstLine = line
            if let streak = streaks[key], streak.windows >= Self.sustainedAfter, now - streak.endedAt < window() * 2 {
                fresh.sustained = true
            }
            slots[key] = fresh
            out.append(line)
            return out
        }

        /// Fire once when the oldest window with suppressed lines ends (the timer is re-armed after each flush).
        private func armTimer(now: TimeInterval) {
            guard let queue = queue, onFlush != nil, timer == nil else { return }
            let due = slots.values.filter { $0.suppressed > 0 }.map { $0.windowStart + length(of: $0) }.min() ?? now
            let delay = max(0.0, due - now) + 0.02
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + delay)
            t.setEventHandler { [weak self] in
                guard let self = self else { return }
                self.timer?.cancel()
                self.timer = nil
                let lines = self.flushExpired(now: ProcessInfo.processInfo.systemUptime)
                if !lines.isEmpty { self.onFlush?(lines) }
                if self.slots.values.contains(where: { $0.suppressed > 0 }) {
                    self.armTimer(now: ProcessInfo.processInfo.systemUptime)
                }
            }
            timer = t
            t.resume()
        }

        private func flushExpired(now: TimeInterval) -> [String] {
            var out: [String] = []
            // Summaries that end together go out in the order their windows started.
            let expired = slots.sorted { $0.value.windowStart < $1.value.windowStart }
                .filter { now - $0.value.windowStart >= length(of: $0.value) }
            for (key, slot) in expired {
                if slot.suppressed > 0 {
                    var summary = "[repeated x\(slot.suppressed)]"
                    if let last = slot.lastNumber, let peak = slot.maxNumber {
                        summary += " last=\(last) max=\(peak)"
                    }
                    out.append(summary + " " + slot.sample)
                    // Windows in a row: this one follows the previous one of the key with no quiet window between.
                    var before = 0
                    if let previous = streaks[key], slot.windowStart - previous.endedAt < window() * 2 { before = previous.windows }
                    streaks[key] = Streak(windows: before + 1, endedAt: slot.windowStart + length(of: slot))
                } else {
                    streaks[key] = nil
                }
                slots[key] = nil
            }
            if streaks.count > Self.maxKeys * 2 { streaks.removeAll() }
            return out
        }

        static func normalizedKey(_ line: String) -> String {
            var result = String.UnicodeScalarView()
            var inDigits = false
            for scalar in line.unicodeScalars {
                if scalar.value >= 0x30 && scalar.value <= 0x39 {
                    if !inDigits { result.append("#") }
                    inDigits = true
                } else {
                    inDigits = false
                    result.append(scalar)
                }
            }
            return String(result)
        }

        static func lastNumber(in line: String) -> Int? {
            var digits = ""
            var found = ""
            for ch in line.unicodeScalars {
                if ch.value >= 0x30 && ch.value <= 0x39 {
                    digits.unicodeScalars.append(ch)
                } else if !digits.isEmpty {
                    found = digits
                    digits = ""
                }
            }
            if !digits.isEmpty { found = digits }
            return found.isEmpty ? nil : Int(found.prefix(9))
        }
    }

    /// Turns the chunks read from the pipe into complete lines. A read ends wherever the pipe's buffer ends, so a
    /// line (or a multi-byte character) can be cut between two reads: the unfinished tail is kept until its newline
    /// arrives. A tail that grows past `maxPendingBytes` with no newline is flushed as a line, so unterminated
    /// output cannot grow without bound. Empty lines are dropped. Used by ONE serial queue only.
    final class Assembler: @unchecked Sendable {
        static let maxPendingBytes = 8192
        private var pending: [UInt8] = []

        init() {}

        func lines(from chunk: [UInt8]) -> [String] {
            lines(from: chunk[...])
        }

        func lines(from chunk: ArraySlice<UInt8>) -> [String] {
            pending.append(contentsOf: chunk)
            var out: [String] = []
            var start = 0
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                if newline > start {
                    out.append(String(decoding: pending[start..<newline], as: UTF8.self))
                }
                start = newline + 1
            }
            if start > 0 { pending.removeSubrange(0..<start) }
            if pending.count > Self.maxPendingBytes {
                out.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
            }
            return out
        }
    }
}
