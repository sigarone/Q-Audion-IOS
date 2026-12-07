import XCTest
@testable import QAudionEngine

/// The check of the received speech: every non-silent sample reaches a window, whole and in order; the windows are
/// back to back and each is offered to one inference job (one in flight, no backlog); the alarm counts red windows
/// in a row; a window without speech is not a reading; a slow run makes the stream rest.
final class GuardianTier1ContiguityTests: XCTestCase {

    // MARK: - fixtures

    private let window = GuardianWindowAccumulator.defaultWindowSamples   // 64 600 * 3 = 193 800

    /// Sample `g` of a voiced test stream: alternating sign, magnitude 1000...5999, so RMS > 0.03 (the VAD
    /// threshold is 360/32768 = 0.011) and every position is identifiable.
    private func value(_ g: Int) -> Int16 {
        let magnitude = 1000 + g % 5000
        return Int16(g % 2 == 0 ? magnitude : -magnitude)
    }

    private func expected(_ g: Int) -> Float { Float(value(g)) / 32_768.0 }

    /// Little-endian Int16 bytes of stream samples `start ..< start + samples`.
    private func chunk(from start: Int, samples: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: samples * 2)
        for i in 0..<samples {
            let bits = UInt16(bitPattern: value(start + i))
            bytes[2 * i] = UInt8(bits & 0xFF)
            bytes[2 * i + 1] = UInt8(bits >> 8)
        }
        return Data(bytes)
    }

    private func constantChunk(_ v: Int16, samples: Int) -> Data {
        let bits = UInt16(bitPattern: v)
        var bytes = [UInt8](repeating: 0, count: samples * 2)
        for i in 0..<samples {
            bytes[2 * i] = UInt8(bits & 0xFF)
            bytes[2 * i + 1] = UInt8(bits >> 8)
        }
        return Data(bytes)
    }

    private final class ManualExecutor: @unchecked Sendable {
        var jobs: [@Sendable () -> Void] = []
        var maxPending = 0
        func submit(_ job: @escaping @Sendable () -> Void) {
            jobs.append(job)
            maxPending = max(maxPending, jobs.count)
        }
        func runNext() { jobs.removeFirst()() }
    }

    private final class ScorerProbe: @unchecked Sendable {
        var lengths: [Int] = []
        var firstSamples: [Float] = []
        var next: Float? = 0.97
    }

    private final class TestClock: @unchecked Sendable {
        var ms: Int64 = 0
    }

    private func makeGuardian(
        probe: ScorerProbe, clock: TestClock = TestClock(), executor: ManualExecutor? = nil,
        scorerAvailable: Bool = true
    ) -> GuardianMode {
        let exec: GuardianMode.Executor
        if let executor {
            exec = { job in executor.submit(job) }
        } else {
            exec = { job in job() }
        }
        return GuardianMode(
            scorer: { w in
                probe.lengths.append(w.count)
                probe.firstSamples.append(w[0])
                return probe.next
            },
            scorerAvailable: scorerAvailable,
            executor: exec,
            nowMs: { clock.ms }
        )
    }

    // MARK: - the accumulator: contiguous, every chunk length, silence ignored

    /// 10 ms native-SRTP chunks (480 samples): 403 chunks are 193 440 samples, short of the 193 800 window; the
    /// 404th completes it with 360 of its samples and carries the other 120. The window is exactly samples
    /// 0...193 799 of the stream, in order, and the next one starts at 193 800.
    func testTenMsChunksReachTheWindowWholeAndInOrder() {
        var acc = GuardianWindowAccumulator()
        var g = 0
        for _ in 0..<403 {
            XCTAssertTrue(acc.append(int16LE: chunk(from: g, samples: 480)).isEmpty)
            g += 480
        }
        XCTAssertEqual(acc.pendingSamples, 193_440)

        let first = acc.append(int16LE: chunk(from: g, samples: 480))
        g += 480
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].count, window)
        var mismatches = 0
        for k in 0..<window where first[0][k] != expected(k) { mismatches += 1 }
        XCTAssertEqual(mismatches, 0, "every sample of the stream, in order, no gap")
        XCTAssertEqual(acc.pendingSamples, 120, "the crossing chunk's remainder is carried, not dropped")

        var second: [[Float]] = []
        while second.isEmpty {
            second = acc.append(int16LE: chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertEqual(second[0][0], expected(window), "no overlap: the next window starts where the last ended")
        XCTAssertEqual(second[0][window - 1], expected(2 * window - 1))
    }

    /// 60 s of voiced audio is 2 880 000 samples = 14 windows + 166 800 pending, at 10, 20 and 60 ms chunks
    /// alike: one window per 4.0375 s of voiced audio whatever the transport.
    func testWindowCadenceIsTheSameForTenTwentyAndSixtyMsChunks() {
        for chunkSamples in [480, 960, 2880] {
            var acc = GuardianWindowAccumulator()
            var windows = 0
            var g = 0
            while g < 60 * 48_000 {
                windows += acc.append(int16LE: chunk(from: g, samples: chunkSamples)).count
                g += chunkSamples
            }
            XCTAssertEqual(windows, 14, "chunk of \(chunkSamples) samples")
            XCTAssertEqual(acc.pendingSamples, 166_800, "chunk of \(chunkSamples) samples")
            XCTAssertEqual(acc.voicedChunks, 60 * 48_000 / chunkSamples)
        }
    }

    /// Silent chunks (all zero, and a steady level just under the gate: 300/32768 = 0.0092 < 0.0110) add
    /// nothing; the window holds the voiced samples only, back to back.
    func testSilenceNeitherFeedsTheWindowNorCountsTowardIt() {
        var acc = GuardianWindowAccumulator()
        var g = 0
        var produced: [[Float]] = []
        var silentFed = 0
        while produced.isEmpty {
            XCTAssertTrue(acc.append(int16LE: constantChunk(0, samples: 480)).isEmpty)
            XCTAssertTrue(acc.append(int16LE: constantChunk(300, samples: 480)).isEmpty)
            silentFed += 2
            produced = acc.append(int16LE: chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertEqual(g, 404 * 480, "only voiced samples count toward the window")
        XCTAssertEqual(acc.silentChunks, silentFed)
        XCTAssertEqual(produced[0][0], expected(0))
        XCTAssertEqual(produced[0][window - 1], expected(window - 1))
        // Just over the gate (400/32768 = 0.0122) is voice.
        XCTAssertTrue(acc.append(int16LE: constantChunk(400, samples: 480)).isEmpty)
        XCTAssertEqual(acc.silentChunks, silentFed)
    }

    // MARK: - GuardianMode: first inference, 8 s interval, one in flight, no backlog

    func testFirstInferenceAfterExactlyOneWindowOfVoicedTenMsAudio() {
        let probe = ScorerProbe()
        let guardian = makeGuardian(probe: probe)
        var g = 0
        for _ in 0..<403 {
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertTrue(probe.lengths.isEmpty, "no inference before a full window (4.0375 s of voiced audio)")
        guardian.processFrame(chunk(from: g, samples: 480))
        XCTAssertEqual(probe.lengths, [window])
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory.count, 1)
        XCTAssertEqual(guardian.tier1Stats.inferences, 1)
    }

    /// Every window is scored: one run per 4.04 s of non-silent audio, back to back, none skipped.
    func testEveryWindowIsScoredBackToBack() {
        let probe = ScorerProbe()
        let guardian = makeGuardian(probe: probe)
        var g = 0
        while g < 60 * 48_000 {
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        let s = guardian.tier1Stats
        XCTAssertEqual(s.windowsReady, 14)
        XCTAssertEqual(s.inferences, 14)
        XCTAssertEqual(s.windowsSkipped, 0)
        XCTAssertEqual(s.windowsDropped, 0)
        XCTAssertEqual(probe.firstSamples, (0..<14).map { expected($0 * window) }, "no gap and no overlap between windows")
    }

    /// The first inference is still running when window 3 (the next eligible one) completes: it is dropped,
    /// not queued (window 2 was already skipped by the interval). Once the job finishes, window 4 (3 * 193 800
    /// samples after window 1 ended, past the interval) is scored: FRESH audio, never a stale window.
    func testOneInferenceInFlightAndNoBacklog() {
        let probe = ScorerProbe()
        let executor = ManualExecutor()
        let guardian = makeGuardian(probe: probe, executor: executor)
        var g = 0
        for _ in 0..<1212 {                       // 1212 * 480 = 581 760 >= 3 * 193 800
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertEqual(executor.jobs.count, 1)
        XCTAssertEqual(executor.maxPending, 1)
        var s = guardian.tier1Stats
        XCTAssertEqual(s.windowsReady, 3)
        XCTAssertEqual(s.windowsSkipped, 0)
        XCTAssertEqual(s.windowsDropped, 2, "windows that complete during a run are dropped, never queued")
        XCTAssertTrue(s.inferenceInFlight)

        executor.runNext()
        s = guardian.tier1Stats
        XCTAssertFalse(s.inferenceInFlight)
        XCTAssertEqual(s.inferences, 1)
        XCTAssertEqual(probe.firstSamples, [expected(0)])

        while executor.jobs.isEmpty {             // window 4
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertEqual(executor.maxPending, 1)
        executor.runNext()
        XCTAssertEqual(probe.firstSamples, [expected(0), expected(3 * window)], "window 4, not a stale one")
        XCTAssertEqual(guardian.tier1Stats.inferences, 2)
    }

    /// No real score (model not loaded, inference error): nothing enters the EMA or the wave, and the next
    /// eligible window is still accepted.
    func testNilScoreLeavesTheIndexUntouched() {
        let probe = ScorerProbe()
        probe.next = nil
        let guardian = makeGuardian(probe: probe)
        var g = 0
        while probe.lengths.count < 2 {
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        let ci = guardian.getConfidenceIndex()
        XCTAssertEqual(ci.currentScore, 0.5)
        XCTAssertTrue(ci.scoreHistory.isEmpty)
        XCTAssertEqual(guardian.tier1Stats.nilScores, 2)
        XCTAssertFalse(guardian.tier1Stats.inferenceInFlight)
    }

    func testDisabledGuardianTakesNoAudio() {
        let probe = ScorerProbe()
        let guardian = makeGuardian(probe: probe)
        guardian.setEnabled(false)
        var g = 0
        for _ in 0..<500 {
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertTrue(probe.lengths.isEmpty)
        XCTAssertEqual(guardian.tier1Stats.pendingSamples, 0)
    }

    // MARK: - alarm semantics with one score per 8 s: 5 s of sustained red, 30 s cooldown

    /// Score 0.0 on every inference, one inference per 8 075 ms (one window in two). EMA (alpha 0.1, seed 0.5)
    /// = 0.5 * 0.9^n: 0.2657 at n = 6 (yellow, >= 0.25), 0.2391 at n = 7 (red: the first red opens the run at
    /// t = 6 * 8075 = 48 450). The next red, n = 8 at t = 56 525, is 8 075 ms in, >= 5 s: it closes the run and
    /// the alarm fires there. Next alert needs 30 s since that one (t >= 86 525): n = 11 is t = 80 750 (no),
    /// n = 12 is t = 88 825 (alert). So alerts at n = 8, 12, 16, 20.
    func testSustainedRedAlarmFiresOnTheSecondRedWindowInARowThenCooldown() {
        let probe = ScorerProbe()
        probe.next = 0.0
        let clock = TestClock()
        let guardian = makeGuardian(probe: probe, clock: clock)
        var alertsAt: [Int] = []
        guardian.onAlert = { level, _ in
            XCTAssertEqual(level, .red)
            alertsAt.append(probe.lengths.count)
        }
        var g = 0
        for n in 1...20 {
            clock.ms = Int64(n - 1) * 8075
            while probe.lengths.count < n {
                guardian.processFrame(chunk(from: g, samples: 2880))   // 60 ms chunks: cadence is not under test here
                g += 2880
            }
        }
        XCTAssertEqual(alertsAt, [8, 12, 16, 20])
    }

    /// A non-red update ends the run. Scores 0.0 for n = 1...7, then 0.5 on even n and 0.0 on odd n, one
    /// inference per 8 075 ms. EMA: red at n = 7 (0.2391), yellow at 8 (0.2652), red at 9 (0.2387), yellow at 10
    /// (0.2648), and so on to n = 16 (0.2641): never two red scores in a row, no alert. If a yellow update did
    /// NOT restart the run, the run opened at n = 7 would be 16 150 ms old at n = 9 and alert there.
    func testAWindowThatIsNotRedRestartsTheRunOfRedWindows() {
        let probe = ScorerProbe()
        let clock = TestClock()
        let guardian = makeGuardian(probe: probe, clock: clock)
        var alerts = 0
        guardian.onAlert = { _, _ in alerts += 1 }
        var g = 0
        for n in 1...16 {
            clock.ms = Int64(n - 1) * 8075
            probe.next = (n > 7 && n % 2 == 0) ? 0.5 : 0.0
            while probe.lengths.count < n {
                guardian.processFrame(chunk(from: g, samples: 2880))   // 60 ms chunks: cadence is not under test here
                g += 2880
            }
        }
        XCTAssertEqual(alerts, 0)
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory.count, 16)
    }

    // MARK: - no model, diagnostic line

    // MARK: the cadence of the alarm, in windows

    private func feedWindows(_ guardian: GuardianMode, _ n: Int, from g: inout Int) {
        for _ in 0..<n {
            guardian.processFrame(chunk(from: g, samples: window))
            g += window
        }
    }

    /// From a settled genuine level a stream that reads 0 fires at its 15th window (60.6 s of received speech); from
    /// the level a call starts at, at its 8th (32.3 s). The clock does not matter: the run is counted in windows.
    func testWorstCaseWindowsToTheAlarm() {
        XCTAssertEqual(GuardianMode.sustainedRedWindows, 2)
        let probe = ScorerProbe()
        let guardian = makeGuardian(probe: probe)
        var firstAlertAt: Int?
        guardian.onAlert = { _, _ in if firstAlertAt == nil { firstAlertAt = probe.lengths.count } }
        var g = 0
        probe.next = 1.0
        feedWindows(guardian, 200, from: &g)
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, 1.0, accuracy: 1e-3)
        XCTAssertNil(firstAlertAt)
        probe.next = 0.0
        feedWindows(guardian, 20, from: &g)
        XCTAssertEqual(firstAlertAt, 200 + 15)

        let fresh = ScorerProbe()
        fresh.next = 0.0
        let second = makeGuardian(probe: fresh)
        var freshAlertAt: Int?
        second.onAlert = { _, _ in if freshAlertAt == nil { freshAlertAt = fresh.lengths.count } }
        var h = 0
        feedWindows(second, 12, from: &h)
        XCTAssertEqual(freshAlertAt, 8)
    }

    /// The speech gate: a window without enough speech is not scored and changes nothing, and it does not end a run
    /// of red windows either (it is not a reading).
    func testAWindowWithoutSpeechIsNotAReading() {
        final class Script: @unchecked Sendable { var results: [GuardianMode.WindowResult] = []; var asked = 0 }
        let script = Script()
        let red = GuardianMode.WindowResult.scored(GuardianMode.WindowScore(alarm: 0, genuine: 0))
        script.results = Array(repeating: red, count: 7) + [.noSpeech(speechMs: 0), .noSpeech(speechMs: 0), red]
        let guardian = GuardianMode(
            windowScorer: { _, _ in
                defer { script.asked += 1 }
                return script.results[script.asked]
            },
            executor: { job in job() }, nowMs: { 0 })
        var alerts = 0
        var relayed = 0
        guardian.onAlert = { _, _ in alerts += 1 }
        guardian.onScoreUpdated = { _ in relayed += 1 }
        var g = 0
        feedWindows(guardian, 7, from: &g)
        let levelAfterSeven = guardian.getConfidenceIndex().currentScore
        XCTAssertEqual(guardian.getConfidenceIndex().currentLevel, .red)
        XCTAssertEqual(alerts, 0, "one red window is not a run")
        feedWindows(guardian, 2, from: &g)
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, levelAfterSeven)
        XCTAssertEqual(guardian.tier1Stats.windowsSkipped, 2)
        XCTAssertEqual(guardian.tier1Stats.inferences, 7)
        XCTAssertEqual(relayed, 7)
        XCTAssertEqual(alerts, 0)
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(alerts, 1, "the second red reading completes the run across the windows without speech")
    }

    /// Both readings of one run are used: the alarm reading drives the level, the genuine reading the relayed value.
    func testOneRunFeedsTheAlarmAndTheConfidenceValue() {
        let guardian = GuardianMode(
            windowScorer: { _, _ in .scored(GuardianMode.WindowScore(alarm: 0.9, genuine: 0.1)) },
            executor: { job in job() }, nowMs: { 0 })
        var updated: [Float] = []
        var breakdown: [(Float, Float)] = []
        guardian.onScoreUpdated = { updated.append($0) }
        guardian.onScoreBreakdown = { breakdown.append(($0, $1)) }
        var g = 0
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory, [0.9])
        let expected = GuardianMode.guardianIndex(deepfake: 0.1)
        XCTAssertEqual(expected, (0.4 * 0.1 + 0.3) / 0.7, accuracy: 1e-6, "below the calibration floor the reading enters as it is")
        XCTAssertEqual(updated, [expected])
        XCTAssertEqual(breakdown.first?.0, 0.1)
        XCTAssertEqual(breakdown.first?.1, expected)
    }

    // MARK: forced runs

    private final class GateScript: @unchecked Sendable {
        /// What the gate says of each window, in order: nil = enough speech (scored), a number = held with that
        /// much speech.
        var gate: [Int?] = []
        var normal = GuardianMode.WindowScore(alarm: 0, genuine: 0)
        var forcedScore = GuardianMode.WindowScore(alarm: 0, genuine: 0)
        var window = 0
        var forcedAt: [Int] = []
        var scoredAt: [Int] = []

        func score(force: Bool) -> GuardianMode.WindowResult {
            if force {
                forcedAt.append(window)
                return .scored(forcedScore)
            }
            window += 1
            let held = window - 1 < gate.count ? gate[window - 1] : nil
            if let held { return .noSpeech(speechMs: held) }
            scoredAt.append(window)
            return .scored(normal)
        }
    }

    private func makeGated(_ script: GateScript) -> GuardianMode {
        GuardianMode(windowScorer: { _, force in script.score(force: force) }, executor: { job in job() }, nowMs: { 0 })
    }

    /// A stream with about 30% speech: every window stays under the gate. It is scored at every third window all
    /// the same, and a stream that reads 0 reaches the alarm at its eighth run.
    func testSparseSpeechIsScoredAtBoundedIntervalsAndReachesTheAlarm() {
        XCTAssertEqual(GuardianMode.forcedAfterGatedWindows, 3)
        XCTAssertEqual(GuardianMode.forcedSpeechMs, 4037)
        let script = GateScript()
        script.gate = Array(repeating: 1_200, count: 30)
        let guardian = makeGated(script)
        var alertAt: Int?
        var relays: [Float] = []
        guardian.onAlert = { _, _ in if alertAt == nil { alertAt = script.window } }
        guardian.onScoreUpdated = { relays.append($0) }
        var g = 0
        feedWindows(guardian, 30, from: &g)
        XCTAssertEqual(script.forcedAt, [3, 6, 9, 12, 15, 18, 21, 24, 27, 30], "one run per three gated windows")
        XCTAssertEqual(guardian.tier1Stats.forcedRuns, 10)
        XCTAssertEqual(guardian.tier1Stats.inferences, 10)
        XCTAssertEqual(guardian.tier1Stats.windowsSkipped, 20)
        // 0.5 * 0.9^7 = 0.239 is the first red level, the eighth run completes the run of two.
        XCTAssertEqual(alertAt, 24)
        XCTAssertEqual(guardian.tier1Stats.forcedIgnored, 0, "each reading is below the moving average: each counts")
        XCTAssertEqual(relays.count, 10, "a forced reading that counts is relayed like any other")
        XCTAssertEqual(relays.first, GuardianMode.guardianIndex(deepfake: 0))
    }

    /// The speech of the gated windows adds up: two windows that together hold a whole window of speech force a run.
    func testAWholeWindowOfGatedSpeechForcesARun() {
        let script = GateScript()
        script.gate = [2_100, 2_100, 2_100, 2_100]
        let guardian = makeGated(script)
        var g = 0
        feedWindows(guardian, 4, from: &g)
        XCTAssertEqual(script.forcedAt, [2, 4])
    }

    /// Windows with no speech at all are never forced and do not count towards a forced run.
    func testSilenceIsNeverForced() {
        let script = GateScript()
        script.gate = Array(repeating: 0, count: 50)
        let guardian = makeGated(script)
        var g = 0
        feedWindows(guardian, 50, from: &g)
        XCTAssertTrue(script.forcedAt.isEmpty)
        XCTAssertEqual(guardian.tier1Stats.inferences, 0)
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, 0.5)

        let mixed = GateScript()
        mixed.gate = [1_200, 0, 0, 1_200, 0, 1_200, 0]
        let second = makeGated(mixed)
        var h = 0
        feedWindows(second, 7, from: &h)
        XCTAssertEqual(mixed.forcedAt, [6], "the third window with speech, whatever silence lies between")
    }

    /// An ordinary run starts the count of gated windows again.
    func testAnOrdinaryRunRestartsTheCountOfGatedSpeech() {
        let script = GateScript()
        script.gate = [1_200, 1_200, nil, 1_200, 1_200, nil, 1_200, 1_200, 1_200]
        script.normal = GuardianMode.WindowScore(alarm: 1, genuine: 1)
        let guardian = makeGated(script)
        var g = 0
        feedWindows(guardian, 9, from: &g)
        XCTAssertEqual(script.scoredAt, [3, 6])
        XCTAssertEqual(script.forcedAt, [9])
    }

    /// Ordinary windows that read red, with forced windows that read genuine in between: a forced reading that
    /// is not worse than what the check holds is no evidence and is skipped, so the run of red windows goes on
    /// and the alarm comes.
    func testForcedGenuineReadingsDoNotHideARedStream() {
        let script = GateScript()
        // Seven red windows bring the level to red (a run of one), then three gated windows whose forced run
        // reads fully genuine, then one more red window.
        script.gate = Array(repeating: nil, count: 7) + [1_200, 1_200, 1_200] + [nil]
        script.normal = GuardianMode.WindowScore(alarm: 0, genuine: 0)
        script.forcedScore = GuardianMode.WindowScore(alarm: 1, genuine: 1)
        let guardian = makeGated(script)
        var alerts = 0
        var relays = 0
        guardian.onAlert = { _, _ in alerts += 1 }
        guardian.onScoreUpdated = { _ in relays += 1 }
        var g = 0
        feedWindows(guardian, 7, from: &g)
        let levelBefore = guardian.getConfidenceIndex().currentScore
        let historyBefore = guardian.getConfidenceIndex().scoreHistory
        XCTAssertEqual(guardian.getConfidenceIndex().currentLevel, .red)
        XCTAssertEqual(alerts, 0)

        feedWindows(guardian, 3, from: &g)
        XCTAssertEqual(script.forcedAt, [10])
        XCTAssertEqual(guardian.tier1Stats.forcedIgnored, 1)
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, levelBefore)
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory, historyBefore)
        XCTAssertEqual(relays, 7, "nothing is relayed for it")
        XCTAssertEqual(alerts, 0)

        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(alerts, 1, "the run of red windows went on across the skipped reading")
    }

    /// One ordinary window reads red by mistake, then the caller speaks little and every run is a forced one that
    /// reads genuine: none of them is worse than what the check holds, so nothing is relayed again, the one low
    /// value is not repeated and no alarm comes. The next ordinary genuine window lets the caller recover.
    func testAFalseRedFollowedBySparseGenuineSpeechNeitherAlarmsNorRepeatsTheLowValue() {
        let script = GateScript()
        script.gate = [nil] + Array(repeating: 1_200, count: 9) + [nil]
        script.normal = GuardianMode.WindowScore(alarm: 0, genuine: 0)
        script.forcedScore = GuardianMode.WindowScore(alarm: 1, genuine: 1)
        let guardian = makeGated(script)
        var alerts = 0
        var relays: [Float] = []
        guardian.onAlert = { _, _ in alerts += 1 }
        guardian.onScoreUpdated = { relays.append($0) }
        var g = 0
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(relays, [GuardianMode.guardianIndex(deepfake: 0)])
        let afterTheFalseRed = guardian.getConfidenceIndex().currentScore
        XCTAssertEqual(afterTheFalseRed, 0.45, accuracy: 1e-6)

        feedWindows(guardian, 9, from: &g)
        XCTAssertEqual(script.forcedAt, [4, 7, 10], "three forced runs")
        XCTAssertEqual(guardian.tier1Stats.forcedIgnored, 3)
        XCTAssertEqual(relays.count, 1, "the low value is not relayed again")
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, afterTheFalseRed)
        XCTAssertEqual(alerts, 0)

        script.normal = GuardianMode.WindowScore(alarm: 1, genuine: 1)
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(relays.count, 2)
        XCTAssertEqual(relays.last, 1)
        XCTAssertGreaterThan(guardian.getConfidenceIndex().currentScore, afterTheFalseRed, "an ordinary reading lets the level recover")
        XCTAssertEqual(alerts, 0)
    }

    /// A forced reading is no new evidence only when it is above both moving averages; lower or equal on either
    /// counts, and so does the first reading of a call.
    func testWhenAForcedReadingIsNewEvidence() {
        let none = GuardianDisplayConfidence.noReading
        XCTAssertTrue(GuardianMode.forcedCounts(alarm: 1, combined: 1, alarmAverage: 0.5, relayedAverage: none), "the first reading of a call")
        XCTAssertFalse(GuardianMode.forcedCounts(alarm: 0.9, combined: 0.99, alarmAverage: 0.5, relayedAverage: 0.98), "better on both")
        XCTAssertTrue(GuardianMode.forcedCounts(alarm: 0.5, combined: 0.99, alarmAverage: 0.5, relayedAverage: 0.98), "equal counts")
        XCTAssertTrue(GuardianMode.forcedCounts(alarm: 0.9, combined: 0.98, alarmAverage: 0.5, relayedAverage: 0.98), "equal counts")
        XCTAssertTrue(GuardianMode.forcedCounts(alarm: 0.49, combined: 0.99, alarmAverage: 0.5, relayedAverage: 0.98))
        XCTAssertTrue(GuardianMode.forcedCounts(alarm: 0.9, combined: 0.5, alarmAverage: 0.5, relayedAverage: 0.98))
    }

    /// A sparse stream whose forced readings are all the same low value, equal to what was relayed before: every
    /// one of them counts (equal is not better), and the alarm comes within the bound of eight runs.
    func testASparseStreamThatKeepsReadingTheSameLowValueReachesTheAlarm() {
        let script = GateScript()
        script.gate = Array(repeating: 1_300, count: 30)
        // The alarm reading sits exactly on the average it has reached; the confidence value never changes.
        script.forcedScore = GuardianMode.WindowScore(alarm: 0, genuine: 0.05)
        let guardian = makeGated(script)
        var alertAt: Int?
        var relays: [Float] = []
        guardian.onAlert = { _, _ in if alertAt == nil { alertAt = script.window } }
        guardian.onScoreUpdated = { relays.append($0) }
        var g = 0
        feedWindows(guardian, 30, from: &g)
        XCTAssertEqual(guardian.tier1Stats.forcedRuns, 10)
        XCTAssertEqual(guardian.tier1Stats.forcedIgnored, 0, "equal is not better: none is dropped")
        XCTAssertEqual(Set(relays).count, 1, "the same value every time")
        XCTAssertEqual(relays.count, 10)
        XCTAssertEqual(alertAt, 24, "the eighth run, 24 windows of 4.04 s")
    }

    /// A run that ends after its call ended touches nothing: not the moving average, not the suspicious flag.
    func testARunOfAnEndedCallDoesNotSetTheSuspiciousFlag() {
        let pressure = ThermalPressureFlag(
            config: .standard, clock: { 0 }, cpuMeter: { nil }, thermalReader: { 0 }, emit: { _ in })
        let governor = BackgroundCpuGovernor(flag: AppBackgroundFlag(), pressure: pressure)
        let executor = ManualExecutor()
        let guardian = GuardianMode(
            scorer: { _ in 0.0 },
            executor: { job in executor.submit(job) }, nowMs: { 0 }, governor: governor)
        var relayed = 0
        guardian.onScoreUpdated = { _ in relayed += 1 }
        var g = 0
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(executor.jobs.count, 1)
        guardian.endCall()
        while !executor.jobs.isEmpty { executor.runNext() }
        XCTAssertFalse(pressure.isEscalated, "the run belonged to the call that is over")
        XCTAssertEqual(relayed, 0)
        XCTAssertTrue(guardian.getConfidenceIndex().scoreHistory.isEmpty)

        // The same reading in a live call does set it, and the end of that call clears it.
        guardian.beginCall()
        while !executor.jobs.isEmpty { executor.runNext() }
        feedWindows(guardian, 1, from: &g)
        while !executor.jobs.isEmpty { executor.runNext() }
        XCTAssertTrue(pressure.isEscalated)
        guardian.endCall()
        XCTAssertFalse(pressure.isEscalated)
    }

    /// A new call starts clean, and a run that was in flight when the call ended leaves no trace in the next one.
    func testBeginCallStartsCleanAndALateResultIsDiscarded() {
        let probe = ScorerProbe()
        probe.next = 0.0
        let executor = ManualExecutor()
        let guardian = makeGuardian(probe: probe, executor: executor)
        var relayed = 0
        guardian.onScoreUpdated = { _ in relayed += 1 }
        var g = 0
        feedWindows(guardian, 1, from: &g)
        guardian.processFrame(chunk(from: g, samples: 4800))
        XCTAssertEqual(executor.jobs.count, 1)
        XCTAssertEqual(guardian.tier1Stats.pendingSamples, 4800)
        guardian.endCall()
        XCTAssertEqual(guardian.tier1Stats.pendingSamples, 0, "no audio of the call is kept")
        while !executor.jobs.isEmpty { executor.runNext() }
        XCTAssertEqual(relayed, 0)
        XCTAssertTrue(guardian.getConfidenceIndex().scoreHistory.isEmpty)
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, 0.5)
        XCTAssertFalse(guardian.tier1Stats.inferenceInFlight)

        guardian.beginCall()
        while !executor.jobs.isEmpty { executor.runNext() }
        feedWindows(guardian, 1, from: &g)
        while !executor.jobs.isEmpty { executor.runNext() }
        XCTAssertEqual(relayed, 1)
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory.count, 1)
    }

    // MARK: the duty gate

    func testTheDutyGateRestsThreeTimesTheLengthOfARunAndAtMostTheLongestGap() {
        var gate = InferenceDutyGate()
        XCTAssertTrue(gate.allows(nowNs: 0))
        gate.finished(nowNs: 1_000_000_000, tookNs: 300_000_000)
        XCTAssertFalse(gate.allows(nowNs: 1_899_999_999))
        XCTAssertTrue(gate.allows(nowNs: 1_900_000_000))
        gate.finished(nowNs: 50_000_000_000, tookNs: 13_000_000_000)
        XCTAssertFalse(gate.allows(nowNs: 79_999_999_999))
        XCTAssertTrue(gate.allows(nowNs: 80_000_000_000), "never longer than the largest gap between two runs")
        XCTAssertEqual(InferenceDutyGate.maxRestNs, 30_000_000_000)
        gate.finished(nowNs: 500_000_000_000, tookNs: 1_000_000_000)
        XCTAssertTrue(gate.allows(nowNs: 100_000_000_000), "a clock that went far back is not trusted")
    }

    /// A slow run keeps the next windows out until its rest is over; an ordinary run never does.
    func testASlowRunMakesTheStreamRest() {
        final class Uptime: @unchecked Sendable { var ns: UInt64 = 0; var cost: UInt64 = 0 }
        let uptime = Uptime()
        let probe = ScorerProbe()
        let guardian = GuardianMode(
            scorer: { w in
                probe.lengths.append(w.count)
                uptime.ns += uptime.cost
                return 0.97
            },
            executor: { job in job() }, nowMs: { 0 }, uptimeNs: { uptime.ns })
        var g = 0
        uptime.cost = 300_000_000                     // an ordinary run: 0.9 s of rest, under one window
        for _ in 0..<3 {
            feedWindows(guardian, 1, from: &g)
            uptime.ns += 4_037_500_000 - uptime.cost
        }
        XCTAssertEqual(probe.lengths.count, 3)
        XCTAssertEqual(guardian.tier1Stats.windowsDropped, 0)
        uptime.cost = 13_000_000_000                  // a run that took 13 s: 30 s of rest
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(probe.lengths.count, 4)
        uptime.cost = 300_000_000
        for _ in 0..<7 {                              // 7 windows, 28.3 s: all inside the rest
            uptime.ns += 4_037_500_000
            feedWindows(guardian, 1, from: &g)
        }
        XCTAssertEqual(probe.lengths.count, 4)
        XCTAssertEqual(guardian.tier1Stats.windowsDropped, 7)
        uptime.ns += 4_037_500_000                    // 32.3 s after the slow run ended
        feedWindows(guardian, 1, from: &g)
        XCTAssertEqual(probe.lengths.count, 5)
    }

    /// Without a model (always on the Simulator) the scorer can never score: `processFrame` does no per-chunk
    /// work at all, no VAD, no copy, no hand-off, as before W-GUARDIAN1CONTIG.
    func testNoModelMeansNoPerChunkWork() {
        let probe = ScorerProbe()
        let guardian = makeGuardian(probe: probe, scorerAvailable: false)
        var g = 0
        for _ in 0..<1000 {                        // 480 000 voiced samples, more than two windows
            guardian.processFrame(chunk(from: g, samples: 480))
            g += 480
        }
        XCTAssertTrue(probe.lengths.isEmpty)
        XCTAssertEqual(guardian.tier1Stats, GuardianMode.Tier1Stats())
    }

    /// Exact text of the diagnostic line; `scripts/test_ship_ios_guardian_vocab.py` checks that this shape goes
    /// through the phone-log shipper verbatim (keep both in sync).
    func testDiagnosticLineShape() {
        var s = GuardianMode.Tier1Stats()
        s.inferences = 10
        s.windowsReady = 19
        s.windowsSkipped = 9
        s.windowsDropped = 0
        s.nilScores = 0
        XCTAssertEqual(GuardianMode.diagnosticLine(s, ms: 412),
                       "[Guardian] count=10 ms=412 windows=19 skipped=9 dropped=0 nil=0")
        s.inferences = 0
        s.nilScores = 1
        XCTAssertEqual(GuardianMode.diagnosticLine(s, ms: 3),
                       "[Guardian] count=0 ms=3 windows=19 skipped=9 dropped=0 nil=1")
    }

    /// First occurrence, then every 10th; the nil path uses the same rule on its own counter.
    func testDiagnosticThrottle() {
        XCTAssertEqual((0...31).filter(GuardianMode.isLogged), [1, 10, 20, 30])
    }
}
