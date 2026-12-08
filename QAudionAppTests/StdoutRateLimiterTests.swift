import XCTest
@testable import QAudionApp

/// The stdout/stderr tee caps repeated native lines: one line per key and window, plus one summary per window.
final class StdoutRateLimiterTests: XCTestCase {

    private let glitch = "(audio_device_ios.mm:517): Possible playout audio glitch detected."

    func test_digitsDoNotMakeTwoLinesDifferentKeys() {
        XCTAssertEqual(StdoutTeeLines.RateLimiter.normalizedKey("Number of detected playout glitches: 17"),
                       StdoutTeeLines.RateLimiter.normalizedKey("Number of detected playout glitches: 4821"))
        XCTAssertNotEqual(StdoutTeeLines.RateLimiter.normalizedKey("glitches: 1"),
                          StdoutTeeLines.RateLimiter.normalizedKey("underruns: 1"))
    }

    func test_theLastNumberOfALine() {
        XCTAssertEqual(StdoutTeeLines.RateLimiter.lastNumber(in: "Time since last OnGetPlayoutData was 23 ms."), 23)
        XCTAssertEqual(StdoutTeeLines.RateLimiter.lastNumber(in: "glitches: 4821"), 4821)
        XCTAssertNil(StdoutTeeLines.RateLimiter.lastNumber(in: "no digits here"))
    }

    func test_aBurstOfTheSameLinePassesOnceAndIsSummarisedWhenTheWindowEnds() {
        let limiter = StdoutTeeLines.RateLimiter()
        var out: [String] = []
        for i in 0..<58 {
            out += limiter.admit("Time since last OnGetPlayoutData was \(20 + i % 7) ms.", now: 100 + Double(i) * 0.016)
        }
        XCTAssertEqual(out.count, 1, "only the first line of the window passes")
        let next = limiter.admit("Time since last OnGetPlayoutData was 9 ms.", now: 101.5)
        XCTAssertEqual(next.count, 2, "the summary of the closed window, then the first line of the new one")
        XCTAssertTrue(next[0].hasPrefix("[repeated x57]"), next[0])
        XCTAssertTrue(next[0].contains("max=26"), next[0])
        XCTAssertTrue(next[0].contains("Time since last OnGetPlayoutData was #"), next[0])
        XCTAssertEqual(next[1], "Time since last OnGetPlayoutData was 9 ms.")
    }

    func test_theSummaryOfAQuietKeyIsFlushedByAnyLaterLine() {
        let limiter = StdoutTeeLines.RateLimiter()
        _ = limiter.admit(glitch, now: 10)
        _ = limiter.admit(glitch, now: 10.2)
        let out = limiter.admit("something else entirely", now: 12)
        XCTAssertEqual(out.count, 2)
        XCTAssertTrue(out[0].hasPrefix("[repeated x1]"), out[0])
        XCTAssertEqual(out[1], "something else entirely")
    }

    func test_aWiderWindowKeepsCountingTheSameLineForLonger() {
        let limiter = StdoutTeeLines.RateLimiter()
        limiter.window = { StdoutTeeLines.RateLimiter.thinnedWindowSeconds }
        XCTAssertEqual(limiter.admit(glitch, now: 10), [glitch])
        for step in 1...4 {
            XCTAssertTrue(limiter.admit(glitch, now: 10 + Double(step)).isEmpty, "inside the 5 s window")
        }
        let out = limiter.admit(glitch, now: 15.5)
        XCTAssertEqual(out.count, 2)
        XCTAssertTrue(out[0].hasPrefix("[repeated x4]"), out[0])
        XCTAssertEqual(out[1], glitch)
    }

    func test_distinctLinesAreNeverCut() {
        let limiter = StdoutTeeLines.RateLimiter()
        let lines = ["alpha one", "beta two", "gamma three", "delta four"]
        let out = lines.flatMap { limiter.admit($0, now: 5) }
        XCTAssertEqual(out, lines)
    }

    func test_aTaggedAppLineAlwaysPasses() {
        let limiter = StdoutTeeLines.RateLimiter()
        let line = "[call] audiosrtp hb tx=10 rx=9"
        let out = (0..<20).flatMap { limiter.admit(line, now: 7 + Double($0) * 0.01) }
        XCTAssertEqual(out.count, 20)
    }

    func test_errorLinesDifferingOnlyInDigitsAreNeverCollapsed() {
        let limiter = StdoutTeeLines.RateLimiter()
        XCTAssertEqual(limiter.admit("ERROR something failed, code 5", now: 3), ["ERROR something failed, code 5"])
        XCTAssertEqual(limiter.admit("ERROR something failed, code 7", now: 3.1), ["ERROR something failed, code 7"])
    }

    func test_theNumberOfTrackedKeysIsBounded() {
        let limiter = StdoutTeeLines.RateLimiter()
        let maxKeys = StdoutTeeLines.RateLimiter.maxKeys
        func word(_ i: Int) -> String {
            // Distinct non-digit text so every line is its own key.
            String(UnicodeScalar(UInt8(65 + i % 26))) + String(repeating: "z", count: i / 26 + 1)
        }
        var passed = 0
        for i in 0..<(maxKeys + 40) {
            passed += limiter.admit(word(i), now: 1).count
        }
        XCTAssertEqual(passed, maxKeys + 40, "an untracked line is let through, never dropped")
        XCTAssertLessThanOrEqual(limiter.trackedKeyCount, maxKeys)
        // The table is full: a repeated line of a key that is NOT tracked passes every time ...
        let untracked = word(maxKeys + 10)
        XCTAssertEqual((0..<5).flatMap { limiter.admit(untracked, now: 1.1 + Double($0) * 0.01) }.count, 5)
        // ... while a repeated line of a tracked key is suppressed.
        let tracked = word(0)
        XCTAssertEqual((0..<5).flatMap { limiter.admit(tracked, now: 1.2 + Double($0) * 0.01) }.count, 0)
        XCTAssertLessThanOrEqual(limiter.trackedKeyCount, maxKeys)
    }

    func test_summariesEndingTogetherAreOrderedByTheirWindowStart() {
        let limiter = StdoutTeeLines.RateLimiter()
        _ = limiter.admit("zeta line", now: 10)
        _ = limiter.admit("alpha line", now: 10.3)
        _ = limiter.admit("zeta line", now: 10.4)
        _ = limiter.admit("alpha line", now: 10.5)
        let out = limiter.admit("something else", now: 12)
        XCTAssertEqual(out.count, 3)
        XCTAssertTrue(out[0].contains("zeta line"), out[0])
        XCTAssertTrue(out[1].contains("alpha line"), out[1])
    }

    func test_aPendingSummaryIsFlushedByTheTimerWhenNoLaterLineArrives() {
        let queue = DispatchQueue(label: "test.stdout-limiter")
        let flushed = expectation(description: "summary flushed")
        let lock = NSLock()
        var received: [String] = []
        let limiter = StdoutTeeLines.RateLimiter(queue: queue, onFlush: { lines in
            lock.lock(); received += lines; lock.unlock()
            flushed.fulfill()
        })
        queue.sync {
            let now = ProcessInfo.processInfo.systemUptime
            _ = limiter.admit(glitch, now: now)
            _ = limiter.admit(glitch, now: now + 0.01)
        }
        wait(for: [flushed], timeout: 5)
        queue.sync { limiter.stop() }
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(received.count, 1)
        XCTAssertTrue(received.first?.hasPrefix("[repeated x1]") ?? false, received.first ?? "")
    }

    /// A playout glitch warning at the rate of the audio callback (about 50 a second for a whole call, a summary
    /// line every second) becomes a steady stream after two windows, and then costs two lines per 15 seconds with every count kept.
    func test_aSteadyStreamIsCountedInLongWindowsWithEveryLineAccountedFor() {
        let limiter = StdoutTeeLines.RateLimiter()
        var out: [String] = []
        var sent = 0
        var t = 100.0
        // 60 seconds at 50 lines a second.
        while t < 160.0 {
            out += limiter.admit(glitch, now: t)
            sent += 1
            t += 0.02
        }
        out += limiter.admit("[Call] closing the books", now: 175.0)
        var counted = 0
        var summaries = 0
        for line in out where line.hasPrefix("[repeated x") {
            summaries += 1
            let digits = line.dropFirst("[repeated x".count).prefix { $0.isNumber }
            counted += Int(digits) ?? 0
        }
        let passed = out.filter { $0 == glitch }.count
        XCTAssertEqual(passed + counted, sent, "every line is either passed or counted")
        XCTAssertLessThan(out.count, 20, "about 2 lines per long window, not 2 per second (\(out.count))")
        XCTAssertGreaterThanOrEqual(summaries, 3)
    }

    func test_aBurstThatStopsNeverBecomesASteadyStream() {
        let limiter = StdoutTeeLines.RateLimiter()
        _ = limiter.admit(glitch, now: 10)
        _ = limiter.admit(glitch, now: 10.2)
        _ = limiter.admit(glitch, now: 11.1) // second window: one repeat
        _ = limiter.admit(glitch, now: 11.2)
        // quiet for a long while, then the line comes back: a normal one-second window again
        _ = limiter.admit(glitch, now: 60)
        XCTAssertTrue(limiter.admit(glitch, now: 60.5).isEmpty)
        let out = limiter.admit(glitch, now: 61.2)
        XCTAssertEqual(out.count, 2, "the summary of a one-second window, then the first line of the next")
        XCTAssertTrue(out[0].hasPrefix("[repeated x1]"), out[0])
    }

    // MARK: the summary never repeats what the scrub would have removed

    /// One window of `count` copies of `line` (a different number in each when `vary` is set), then the summary of the window.
    private func summaryOfARepeatedLine(_ line: String, vary: Bool = false) -> [String] {
        let limiter = StdoutTeeLines.RateLimiter(redact: { LogRedactor.redact($0) })
        var out: [String] = []
        for i in 0..<6 {
            out += limiter.admit(vary ? line.replacingOccurrences(of: "#", with: String(i)) : line, now: 100 + Double(i) * 0.01)
        }
        out += limiter.admit("[Call] end of window", now: 102)
        return out.filter { $0.hasPrefix("[repeated") }
    }

    func test_aRepeatedSecretIsNotLeakedByTheSummary() {
        let secret = "Zm9vYmFyYmF6cXV4dmVyeXNlY3JldGtleW1hdGVyaWFsMTIzNDU2"
        let line = "peer sent token=\(secret) again"
        XCTAssertNotEqual(LogRedactor.redact(line), line, "the case needs a line that the scrub changes")
        let summaries = summaryOfARepeatedLine(line)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertFalse(summaries[0].contains(String(secret.prefix(12))), summaries[0])
        XCTAssertFalse(summaries[0].contains("Zm9v"), summaries[0])
        XCTAssertTrue(summaries[0].hasPrefix("[repeated x5]"), summaries[0])
    }

    func test_aRepeatedPositionLeavesNoNumberInTheSummary() {
        let line = "fix 45.464211,9.190025 sent"
        XCTAssertNotEqual(LogRedactor.redact(line), line)
        let summaries = summaryOfARepeatedLine(line)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertFalse(summaries[0].contains("190025"), summaries[0])
        XCTAssertFalse(summaries[0].contains("464211"), summaries[0])
        XCTAssertFalse(summaries[0].contains("last="), "no number is kept for a line the scrub changed: " + summaries[0])
    }

    func test_aRepeatedAddressLeavesNoNumberInTheSummary() {
        let line = "peer 192.168.10.77 connected"
        XCTAssertNotEqual(LogRedactor.redact(line), line)
        let summaries = summaryOfARepeatedLine(line)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertFalse(summaries[0].contains("77"), summaries[0])
        XCTAssertFalse(summaries[0].contains("192"), summaries[0])
        XCTAssertFalse(summaries[0].contains("last="), summaries[0])
    }

    func test_aLineTheScrubLeavesAloneKeepsItsNumbers() {
        let summaries = summaryOfARepeatedLine("Time since last OnGetPlayoutData was # ms.", vary: true)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertTrue(summaries[0].contains("last=5"), summaries[0])
        XCTAssertTrue(summaries[0].contains("max=5"), summaries[0])
    }

    /// The first line of a window is harmless and a later one of the same key is a position or an address: the window keeps no number.
    func test_aMixedWindowKeepsNoNumberOnceALineChangesUnderTheScrub() {
        // (an address has a key of its own, and a window that starts with one keeps no number: test_aRepeatedAddress...)
        for (first, later) in [("x 1.2,3.4", "x 45.464211,9.190025")] {
            XCTAssertEqual(LogRedactor.redact(first), first, "the first line is left alone by the scrub")
            XCTAssertNotEqual(LogRedactor.redact(later), later, "the later line is changed by the scrub")
            XCTAssertEqual(StdoutTeeLines.RateLimiter.normalizedKey(first), StdoutTeeLines.RateLimiter.normalizedKey(later))
            let limiter = StdoutTeeLines.RateLimiter(redact: { LogRedactor.redact($0) })
            var out = limiter.admit(first, now: 10)
            out += limiter.admit(first, now: 10.1)
            out += limiter.admit(later, now: 10.2)
            out += limiter.admit(first, now: 10.3)
            out += limiter.admit("[Call] end of window", now: 12)
            let summaries = out.filter { $0.hasPrefix("[repeated") }
            XCTAssertEqual(summaries.count, 1)
            XCTAssertTrue(summaries[0].hasPrefix("[repeated x3]"), summaries[0])
            XCTAssertFalse(summaries[0].contains("last="), summaries[0])
            XCTAssertFalse(summaries[0].contains("max="), summaries[0])
            XCTAssertFalse(summaries[0].contains("190025"), summaries[0])
            XCTAssertFalse(summaries[0].contains("77"), summaries[0])
        }
    }

    /// A steady stream of one line costs one scrub per window (the sample), not one per line; a line with no number costs none more.
    func test_aSteadyStreamOfOneLineIsScrubbedOncePerWindow() {
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()
        let limiter = StdoutTeeLines.RateLimiter(redact: { counter.n += 1; return LogRedactor.redact($0) })
        for i in 0..<200 { _ = limiter.admit(glitch, now: 100 + Double(i) * 0.002) }
        XCTAssertEqual(counter.n, 1, "the first line of the window only")
        for i in 0..<50 { _ = limiter.admit("no digits at all here", now: 200 + Double(i) * 0.002) }
        let before = counter.n
        for i in 0..<50 { _ = limiter.admit("no digits at all here", now: 200.2 + Double(i) * 0.002) }
        XCTAssertEqual(counter.n, before, "a line with no number is not scrubbed again")
    }
}
