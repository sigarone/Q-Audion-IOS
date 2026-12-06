import XCTest
import Foundation
@testable import QAudionEngine

/// The decided frames of the local signal: the frame decision from detector windows, the coverage scan, the ring and the analyzer,
/// and the rule that judges an RX chunk by the frames.
final class VoiceTxFramesTests: XCTestCase {

    private let ms: Int64 = 1_000_000
    private let second: Int64 = 1_000_000_000

    // MARK: the frame decision

    /// Windows of 32 ms back to back from `base`, with the given probabilities (and a power that is not silence).
    private func windows(_ probabilities: [Double], base: Int64 = 1_000_000_000, power: Double = 1e-4) -> [VoiceTxWindow] {
        probabilities.enumerated().map { i, p in
            let t0 = base + Int64(i) * 32_000_000
            return VoiceTxWindow(t0Ns: t0, t1Ns: t0 + 32_000_000, probability: p, power: power)
        }
    }

    private func decide(
        _ ws: [VoiceTxWindow], mutes: [(Int64, Bool)] = [], finish: Bool = true
    ) -> (frames: [VoiceTxFrame], builder: VoiceTxFrameBuilder) {
        let b = VoiceTxFrameBuilder()
        for m in mutes { b.addMute(tNs: m.0, muted: m.1) }
        var out: [VoiceTxFrame] = []
        for w in ws { out += b.push(w) }
        if finish { out += b.finish() }
        return (out, b)
    }

    func testTheThresholdIsInclusive() {
        let below = decide(windows([Double](repeating: 0.39, count: 12)))
        XCTAssertFalse(below.frames.isEmpty)
        XCTAssertTrue(below.frames.allSatisfy { !$0.active })
        let at = decide(windows([Double](repeating: 0.4, count: 12)))
        XCTAssertTrue(at.frames.allSatisfy { $0.active })
        // one window of a frame is enough: the maximum counts
        let one = decide(windows([0.1, 0.1, 0.9, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1]))
        XCTAssertTrue(one.frames[0].active)
        XCTAssertEqual(one.frames[0].startNs, 1_000_000_000)
        XCTAssertEqual(one.frames[0].endNs, 1_100_000_000)
    }

    func testFramesAreOnAFixedGridAndBackToBack() {
        let r = decide(windows([Double](repeating: 0.0, count: 40)))
        XCTAssertGreaterThan(r.frames.count, 10)
        for (a, b) in zip(r.frames, r.frames.dropFirst()) {
            XCTAssertEqual(a.endNs, b.startNs)
            XCTAssertEqual(a.endNs - a.startNs, 100 * ms)
        }
        XCTAssertEqual(r.builder.decidedCount, r.frames.count)
    }

    /// A burst of speech, then quiet: the frames that start within 300 ms after the end of the last active one stay active.
    func testHangoverIsThreeHundredMillisecondsAfterTheLastActiveFrame() {
        var p = [Double](repeating: 0.0, count: 3) // frame 0 quiet
        p += [Double](repeating: 0.9, count: 3) // frame 1 speech
        p += [Double](repeating: 0.0, count: 30)
        let r = decide(windows(p))
        XCTAssertFalse(r.frames[0].active)
        XCTAssertTrue(r.frames[1].active)
        XCTAssertTrue(r.frames[2].active && r.frames[3].active && r.frames[4].active, "300 ms: three frames")
        XCTAssertFalse(r.frames[5].active)
        XCTAssertFalse(r.frames[6].active)
        // a hangover frame does not extend the hangover
        XCTAssertEqual(r.frames.filter { $0.active }.count, 4)
    }

    func testAMutedFrameIsInactiveAndDoesNotExtendTheHangover() {
        let p = [Double](repeating: 0.9, count: 24)
        let all = decide(windows(p), mutes: [(0, true)])
        XCTAssertTrue(all.frames.allSatisfy { !$0.active }, "muted at the start and never unmuted")
        // an unmute strictly inside a frame: that frame is not muted
        let mid = decide(windows(p), mutes: [(0, true), (1_150_000_000, false)])
        XCTAssertFalse(mid.frames[0].active) // [1.0, 1.1)
        XCTAssertTrue(mid.frames[1].active) // [1.1, 1.2): muted at its start but unmuted inside: not muted as a whole
        XCTAssertTrue(mid.frames[2].active)
    }

    func testDigitalSilenceIsInactive() {
        let quiet = decide(windows([Double](repeating: 0.9, count: 12), power: 9e-9)) // below -80 dBFS
        XCTAssertTrue(quiet.frames.allSatisfy { !$0.active })
        let loud = decide(windows([Double](repeating: 0.9, count: 12), power: 1.1e-8))
        XCTAssertTrue(loud.frames.allSatisfy { $0.active })
        // silence after speech: the hangover does not carry over it
        var ws = windows([Double](repeating: 0.9, count: 3))
        ws += windows([Double](repeating: 0.9, count: 9), base: 1_000_000_000 + 3 * 32_000_000, power: 0)
        let r = decide(ws)
        XCTAssertTrue(r.frames[0].active)
        XCTAssertTrue(r.frames.dropFirst().allSatisfy { !$0.active })
    }

    func testAFrameThatIsNotDecidedHasNoFrame() {
        // fewer than three windows in the frame, no speech: nothing
        let b = VoiceTxFrameBuilder()
        var out: [VoiceTxFrame] = []
        out += b.push(VoiceTxWindow(t0Ns: 1_000_000_000, t1Ns: 1_032_000_000, probability: 0.1, power: 1e-4))
        out += b.push(VoiceTxWindow(t0Ns: 1_032_000_000, t1Ns: 1_064_000_000, probability: 0.1, power: 1e-4))
        out += b.finish()
        XCTAssertTrue(out.isEmpty)
        XCTAssertEqual(b.decidedCount, 0)

        // the same cut with speech in it: active
        let c = VoiceTxFrameBuilder()
        _ = c.push(VoiceTxWindow(t0Ns: 1_000_000_000, t1Ns: 1_032_000_000, probability: 0.1, power: 1e-4))
        _ = c.push(VoiceTxWindow(t0Ns: 1_032_000_000, t1Ns: 1_064_000_000, probability: 0.8, power: 1e-4))
        let cut = c.discontinuity()
        XCTAssertEqual(cut, [VoiceTxFrame(startNs: 1_000_000_000, endNs: 1_100_000_000, active: true)])

        // a gap in the middle: the frames in it are absent, and a window of an already closed frame is ignored
        let d = VoiceTxFrameBuilder()
        var all: [VoiceTxFrame] = []
        for w in windows([Double](repeating: 0.0, count: 6)) { all += d.push(w) }
        all += d.discontinuity()
        for w in windows([Double](repeating: 0.0, count: 12), base: 1_600_000_000) { all += d.push(w) }
        all += d.finish()
        XCTAssertEqual(all.first?.startNs, 1_000_000_000)
        let starts = all.map { $0.startNs }
        XCTAssertFalse(starts.contains(1_300_000_000), "no window fell in [1.3, 1.6)")
        XCTAssertFalse(starts.contains(1_400_000_000))
        XCTAssertFalse(starts.contains(1_500_000_000))
        XCTAssertTrue(starts.contains(1_600_000_000))
    }

    // MARK: the coverage scan

    func testCoverageScan() {
        let f = [
            VoiceTxFrame(startNs: 100, endNs: 200, active: false),
            VoiceTxFrame(startNs: 200, endNs: 300, active: false),
            VoiceTxFrame(startNs: 400, endNs: 500, active: true)
        ]
        // nothing overlaps: the whole range is a gap
        var s = VoiceTxCoverage.scan(frames: f, from: 600, to: 700)
        XCTAssertFalse(s.activeHit)
        XCTAssertEqual(s.gaps.count, 1)
        XCTAssertEqual(s.gaps[0].startNs, 600)
        XCTAssertEqual(s.gaps[0].endNs, 700)
        // a frame that ends at the start of the range does not overlap it; one that starts at its end does not either
        s = VoiceTxCoverage.scan(frames: f, from: 500, to: 600)
        XCTAssertFalse(s.activeHit)
        XCTAssertEqual(s.gaps.count, 1)
        s = VoiceTxCoverage.scan(frames: f, from: 300, to: 400)
        XCTAssertFalse(s.activeHit)
        XCTAssertEqual(s.gaps.count, 1)
        // covered whole by inactive frames
        s = VoiceTxCoverage.scan(frames: f, from: 120, to: 280)
        XCTAssertFalse(s.activeHit)
        XCTAssertTrue(s.gaps.isEmpty)
        // gaps at both ends and in the middle
        s = VoiceTxCoverage.scan(frames: f, from: 50, to: 350)
        XCTAssertEqual(s.gaps.map { [$0.startNs, $0.endNs] }, [[50, 100], [300, 350]])
        // an active frame anywhere in the range
        s = VoiceTxCoverage.scan(frames: f, from: 50, to: 450)
        XCTAssertTrue(s.activeHit)
    }

    // MARK: the ring

    func testTheRingKeepsOrderAndStampsTheCallbacks() {
        var now: Int64 = 1_000
        let tap = VoiceTxTap(seconds: 1, clock: { defer { now += 10 }; return now })
        let a: [Int16] = [1, 2, 3, 4]
        let b: [Int16] = [5, 6]
        a.withUnsafeBufferPointer { tap.ingest(samples: $0) }
        b.withUnsafeBufferPointer { tap.ingest(samples: $0) }
        let d = tap.drain()
        XCTAssertEqual(d.samples, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(d.blocks, [
            VoiceTxBlock(tNs: 1_000, count: 4, gapBefore: false),
            VoiceTxBlock(tNs: 1_010, count: 2, gapBefore: false)
        ])
        XCTAssertTrue(tap.drain().blocks.isEmpty)
        // little-endian bytes
        tap.ingest(littleEndian: Data([0x01, 0x00, 0xFF, 0xFF]))
        XCTAssertEqual(tap.drain().samples, [1, -1])
    }

    func testAFullRingRefusesAndTheNextBlockSaysSo() {
        let tap = VoiceTxTap(seconds: 1, clock: { 5 })
        let big = [Int16](repeating: 7, count: 48_000)
        big.withUnsafeBufferPointer { tap.ingest(samples: $0) }
        [Int16](repeating: 1, count: 10).withUnsafeBufferPointer { tap.ingest(samples: $0) } // refused: no room
        XCTAssertEqual(tap.drain().samples.count, 48_000)
        [Int16](repeating: 2, count: 10).withUnsafeBufferPointer { tap.ingest(samples: $0) }
        let d = tap.drain()
        XCTAssertEqual(d.blocks, [VoiceTxBlock(tNs: 5, count: 10, gapBefore: true)])
        XCTAssertEqual(tap.refusedBlocks, 1)
    }

    func testAStoppedRingTakesNothingButKeepsWhatItHas() {
        let tap = VoiceTxTap(seconds: 1, clock: { 5 })
        [Int16](repeating: 1, count: 10).withUnsafeBufferPointer { tap.ingest(samples: $0) }
        tap.stop()
        [Int16](repeating: 2, count: 10).withUnsafeBufferPointer { tap.ingest(samples: $0) }
        XCTAssertEqual(tap.drain().samples, [Int16](repeating: 1, count: 10))
    }

    // MARK: the analyzer

    private final class FakeVad: TimedVadModel {
        var calls = 0
        var resets = 0
        let probability: (Int) -> Float
        var lastCostNs: Int64 = 1_000
        init(_ probability: @escaping (Int) -> Float) { self.probability = probability }
        func reset() { resets += 1 }
        func step(_ chunk: [Float]) throws -> Float {
            defer { calls += 1 }
            return probability(calls)
        }
    }

    /// 10 ms blocks of a tone at 48 kHz, called at `start + 10 ms (j + 1)`.
    private func tone(blocks n: Int, from first: Int = 0, start: Int64 = 2_000_000_000, gapAt: Int? = nil) -> VoiceTxDrain {
        var blocks: [VoiceTxBlock] = []
        var pcm: [Int16] = []
        for j in first..<(first + n) {
            blocks.append(VoiceTxBlock(tNs: start + Int64(j + 1) * 10 * ms, count: 480, gapBefore: j == gapAt))
            for i in 0..<480 {
                pcm.append(Int16(3000.0 * sin(2.0 * Double.pi * 440.0 * Double(j * 480 + i) / 48_000.0)))
            }
        }
        return VoiceTxDrain(blocks: blocks, samples: pcm)
    }

    func testTheAnalyzerCutsDetectorWindowsIntoFrames() throws {
        let constants = try VoiceKat.bundle().constants
        let vad = FakeVad { call in (call >= 20 && call < 40) ? 0.9 : 0.05 } // windows 20...39 are speech
        let a = try XCTUnwrap(VoiceTxAnalyzer(constants: constants, vad: vad))
        var steps: Int64 = 0
        a.onStepCost = { steps += $0 }
        var frames = a.process(tone(blocks: 300)) // 3 s -> about 93 windows
        frames += a.finish()
        XCTAssertGreaterThan(a.windowCount, 80)
        XCTAssertEqual(vad.calls, a.windowCount)
        XCTAssertEqual(steps, Int64(a.windowCount) * 1_000)
        XCTAssertFalse(frames.isEmpty)
        for (x, y) in zip(frames, frames.dropFirst()) { XCTAssertEqual(x.endNs, y.startNs) }
        let active = frames.filter { $0.active }
        XCTAssertFalse(active.isEmpty)
        // the active frames are one run; it starts near window 20 (about 0.64 s of signal) and ends about 300 ms after window 39
        let run = frames.drop { !$0.active }.prefix { $0.active }
        XCTAssertEqual(run.count, active.count, "one run")
        let signalStart = frames[0].startNs
        let runStartS = Double(run.first!.startNs - signalStart) / 1e9
        let runEndS = Double(run.last!.endNs - signalStart) / 1e9
        XCTAssertEqual(runStartS, 0.64, accuracy: 0.16)
        XCTAssertEqual(runEndS, 40 * 0.032 + 0.3, accuracy: 0.2)
        XCTAssertEqual(a.activeFrames, active.count)
        XCTAssertEqual(a.decidedFrames, frames.count)
    }

    func testAGapInTheRingRestartsTheDetector() throws {
        let constants = try VoiceKat.bundle().constants
        let vad = FakeVad { _ in 0.05 }
        let a = try XCTUnwrap(VoiceTxAnalyzer(constants: constants, vad: vad))
        _ = a.process(tone(blocks: 100))
        XCTAssertEqual(vad.resets, 0)
        // the next block is flagged as after a gap, and starts 500 ms later
        let after = a.process(tone(blocks: 100, from: 150, gapAt: 150))
        XCTAssertEqual(vad.resets, 1)
        XCTAssertFalse(after.isEmpty)
        // a hole in the clock without a flag cuts too
        _ = a.process(tone(blocks: 10, from: 400))
        XCTAssertEqual(vad.resets, 2)
        // a stretch that was not analysed
        _ = a.discontinuity()
        XCTAssertEqual(vad.resets, 3)
    }

    func testAFailedDetectorEndsTheAnalysis() throws {
        struct Boom: Error {}
        final class Failing: TimedVadModel {
            var lastCostNs: Int64 = 0
            func reset() {}
            func step(_ chunk: [Float]) throws -> Float { throw Boom() }
        }
        let a = try XCTUnwrap(VoiceTxAnalyzer(constants: try VoiceKat.bundle().constants, vad: Failing()))
        XCTAssertTrue(a.process(tone(blocks: 50)).isEmpty)
        XCTAssertTrue(a.failed)
        XCTAssertTrue(a.process(tone(blocks: 50, from: 50)).isEmpty)
        XCTAssertTrue(a.finish().isEmpty)
    }

    // MARK: the chunk rule

    private func trackWithLoudIntervals(_ gates: VoiceConstants.Gates, seconds: Int = 20) -> VoiceStatsTrack {
        var track = VoiceStatsTrack(gates: gates)
        for k in 0..<seconds {
            var iv = VoiceStatsInterval(
                key: Int64(k + 1), startNs: Int64(k) * second, endNs: Int64(k + 1) * second, known: true, isGuard: false)
            iv.preNs = 1_000 * ms
            iv.txActive = true // the level rule says that the local user talks all the time
            track.intervals.append(iv)
        }
        return track
    }

    private func frames(_ spans: [(Double, Double, Bool)]) -> [VoiceTxFrame] {
        spans.map { VoiceTxFrame(startNs: Int64($0.0 * 1e9), endNs: Int64($0.1 * 1e9), active: $0.2) }
    }

    private func flags(_ track: VoiceStatsTrack, chunkAt t0: Double) -> (excluded: Bool, unknown: Bool) {
        let a = Int64(t0 * 1e9)
        return track.txFlags(t0: a, t1: a + 32 * ms, mediaStart: 0)
    }

    func testSteadyLoudNonSpeechLeavesChunksAdmitted() throws {
        let gates = try VoiceKat.bundle().constants.gates
        var track = trackWithLoudIntervals(gates)
        XCTAssertTrue(flags(track, chunkAt: 8.0).excluded, "the level rule alone excludes everything")
        track.txFrames = frames([(0, 20, false)])
        for t in [2.0, 5.4, 8.0, 12.0, 17.5] {
            XCTAssertFalse(flags(track, chunkAt: t).excluded, "chunk at \(t)")
        }
    }

    func testASpeechBurstExcludesTheChunksThatItReaches() throws {
        let gates = try VoiceKat.bundle().constants.gates
        var track = trackWithLoudIntervals(gates)
        let post = Double(gates.tx.postMs) / 1000.0
        // inactive everywhere but one active frame [5.0, 5.1); pre is 1.0 s here
        track.txFrames = frames([(0, 5.0, false), (5.0, 5.1, true), (5.1, 20, false)])
        XCTAssertTrue(flags(track, chunkAt: 5.5).excluded, "just after the burst")
        XCTAssertTrue(flags(track, chunkAt: 6.0).excluded, "pre = 1.0 s reaches back to 5.0")
        XCTAssertTrue(flags(track, chunkAt: 4.9).excluded, "the burst is inside the post margin")
        XCTAssertFalse(flags(track, chunkAt: 6.2).excluded, "the look-back starts after the burst")
        XCTAssertFalse(flags(track, chunkAt: 8.0).excluded)
        XCTAssertFalse(flags(track, chunkAt: 2.0).excluded)
        // the post edge: a frame that starts exactly at t1 + post does not overlap
        let t1 = 3.0 + 0.032
        track.txFrames = frames([(0, t1 + post, false), (t1 + post, t1 + post + 0.1, true), (t1 + post + 0.1, 20, false)])
        XCTAssertFalse(flags(track, chunkAt: 3.0).excluded)
        track.txFrames = frames([(0, t1 + post - 0.001, false), (t1 + post - 0.001, t1 + post + 0.099, true), (t1 + post + 0.099, 20, false)])
        XCTAssertTrue(flags(track, chunkAt: 3.0).excluded)
    }

    func testAStretchWithoutFramesKeepsTheRuleOfTheIntervals() throws {
        let gates = try VoiceKat.bundle().constants.gates
        var track = trackWithLoudIntervals(gates)
        // start of the call: no frame before 6.0
        track.txFrames = frames([(6.0, 20, false)])
        XCTAssertTrue(flags(track, chunkAt: 5.4).excluded, "wholly uncovered")
        XCTAssertTrue(flags(track, chunkAt: 6.5).excluded, "the look-back reaches into the uncovered part [5.5, 6.0)")
        XCTAssertFalse(flags(track, chunkAt: 7.5).excluded, "covered whole")
        // a gap in the middle
        track.txFrames = frames([(0, 8.0, false), (9.0, 20, false)])
        XCTAssertTrue(flags(track, chunkAt: 8.4).excluded, "the stretch [8.0, 9.0) is uncovered")
        XCTAssertFalse(flags(track, chunkAt: 12.0).excluded)
        // where the intervals do not call it talking, an uncovered stretch is not excluded
        for i in 0..<track.intervals.count { track.intervals[i].txActive = false }
        XCTAssertFalse(flags(track, chunkAt: 8.4).excluded)
        XCTAssertFalse(flags(track, chunkAt: 5.4).excluded)
    }

    func testFramesNeverChangeTheUnknownFlag() throws {
        let gates = try VoiceKat.bundle().constants.gates
        var track = trackWithLoudIntervals(gates, seconds: 10)
        track.intervals[7] = track.intervals[7].asUnknown()
        let before = flags(track, chunkAt: 7.5).unknown
        XCTAssertTrue(before)
        track.txFrames = frames([(0, 20, false)])
        XCTAssertEqual(flags(track, chunkAt: 7.5).unknown, before)
        XCTAssertFalse(flags(track, chunkAt: 3.5).unknown)
    }

    /// The rule that was in force before the frames, kept here as the reference for a track without frames.
    private func legacyFlags(_ track: VoiceStatsTrack, gates: VoiceConstants.Gates, t0: Int64, t1: Int64) -> Bool {
        let e = t1 + Int64(gates.tx.postMs) * ms
        var pre = Int64(gates.tx.preMsFloor) * ms
        let atE = track.intervals.filter { $0.startNs < e + 1 && $0.endNs > e }
        if !atE.isEmpty && atE.allSatisfy({ $0.known }) {
            pre = atE.map { $0.preNs }.max() ?? pre
        }
        let q0 = t0 - pre
        return track.intervals.contains { $0.known && $0.txActive && $0.startNs < e && $0.endNs > q0 }
    }

    func testWithoutFramesTheResultIsTheOldRule() throws {
        let gates = try VoiceKat.bundle().constants.gates
        var track = trackWithLoudIntervals(gates)
        var state: UInt64 = 0x1234_5678
        func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        for i in 0..<track.intervals.count {
            track.intervals[i].txActive = next() % 3 == 0
            track.intervals[i].known = next() % 7 != 0
            track.intervals[i].preNs = Int64(1_000 + next() % 1_500) * ms
        }
        for _ in 0..<400 {
            let t0 = Int64(next() % 19_000) * ms
            let r = track.txFlags(t0: t0, t1: t0 + 32 * ms, mediaStart: 0)
            XCTAssertEqual(r.excluded, legacyFlags(track, gates: gates, t0: t0, t1: t0 + 32 * ms), "t0=\(t0)")
        }
        // a stream that was never fed a frame, and one fed an empty list, release the same flags
        XCTAssertEqual(track.txFrames.count, 0)
    }

    // MARK: through the stream

    private func snapshot(_ k: Int, energyPerSecond: Double) -> VoiceStatsSnapshot {
        let req = second / 2 + Int64(k) * second
        return VoiceStatsSnapshot(
            reqNs: req, arriveNs: req + 20 * ms, oldestNs: req, reportNs: Int64(k), rxSsrc: 7, concealed: 0, silentConcealed: 0,
            concealmentEvents: 0, totalSamples: 48_000 * Int64(k), insertedDecel: 0, removedAccel: 0, jbDelayS: 0.01 * Double(k),
            jbEmitted: 48_000 * Int64(k), txEnergy: energyPerSecond * Double(k), txDurationS: Double(k), rttPairS: 0.08)
    }

    /// A 30 s call whose local level is steady and loud (every interval is "talking" by the level rule) and three chunks, at 5.4 s,
    /// 12.0 s and 21.0 s. Returns the flags of the three after the end of the call.
    private func run(gates: VoiceConstants.Gates, framesFirst: [VoiceTxFrame]?) -> [Int: VoiceChunkFlags] {
        let stream = VoiceStatsStream(gates: gates)
        stream.setMediaStart(0)
        struct Item {
            var t: Int64
            var rank: Int
            var run: () -> Void
        }
        var items: [Item] = []
        for j in 1...3000 {
            let t = Int64(j) * 10 * 1_000_000
            items.append(Item(t: t, rank: 0) { stream.addTapBlock(tNs: t, ticks: Int64(j) * 960) })
        }
        for k in 0..<30 {
            let s = snapshot(k, energyPerSecond: 0.01) // -20 dBFS
            items.append(Item(t: s.arriveNs, rank: 2) { stream.addSnapshot(s) })
        }
        let msn: Int64 = 1_000_000
        let starts: [Int64] = [5_400 * msn, 12_000 * msn, 21_000 * msn]
        for (i, t0) in starts.enumerated() {
            items.append(Item(t: t0 + 32 * msn, rank: 3) { stream.addChunk(index: i, t0Ns: t0, t1Ns: t0 + 32 * msn) })
        }
        items.sort { a, b in a.t != b.t ? a.t < b.t : a.rank < b.rank }
        if let f = framesFirst { stream.addTxFrames(f) }
        var released: [Int: VoiceChunkFlags] = [:]
        for item in items {
            item.run()
            while let f = stream.pollFinal() { released[f.index] = f }
        }
        stream.finish(endNs: 30 * second)
        while let f = stream.pollFinal() { released[f.index] = f }
        return released
    }

    func testThroughTheStreamAFeedOfFramesJudgesTheChunks() throws {
        let gates = try VoiceKat.bundle().constants.gates
        let none = run(gates: gates, framesFirst: nil)
        XCTAssertEqual(none.count, 3)
        XCTAssertTrue(none.values.allSatisfy { $0.excluded && !$0.overdue }, "the level rule excludes all three")

        let empty = run(gates: gates, framesFirst: [])
        for i in 0..<3 {
            XCTAssertEqual(empty[i]?.excluded, none[i]?.excluded)
            XCTAssertEqual(empty[i]?.txUnknown, none[i]?.txUnknown)
            XCTAssertEqual(empty[i]?.releaseNs, none[i]?.releaseNs)
        }

        // speech only near 5 s: the chunk at 5.4 s is excluded, the one at 12 s is admitted; the one at 21 s has no frame behind
        // it and keeps the level rule
        let judged = run(gates: gates, framesFirst: frames([(0, 5.0, false), (5.0, 5.1, true), (5.1, 20, false)]))
        XCTAssertEqual(judged[0]?.excluded, true)
        XCTAssertEqual(judged[1]?.excluded, false)
        XCTAssertEqual(judged[2]?.excluded, true)
        XCTAssertEqual(judged[0]?.txUnknown, none[0]?.txUnknown)
        XCTAssertEqual(judged[1]?.txUnknown, none[1]?.txUnknown)
    }

    func testTheStreamCountsFramesAndDropsLateOnes() throws {
        let gates = try VoiceKat.bundle().constants.gates
        let stream = VoiceStatsStream(gates: gates)
        stream.addTxFrames(frames([(1, 1.1, true), (1.1, 1.2, false), (1.05, 1.15, true), (1.2, 1.3, true), (2, 2, true)]))
        XCTAssertEqual(stream.lateTxFrameCount, 1)
        XCTAssertEqual(stream.txFrameStats.decided, 3)
        XCTAssertEqual(stream.txFrameStats.active, 2)
        stream.finish(endNs: 0)
        stream.addTxFrames(frames([(5, 5.1, true)]))
        XCTAssertEqual(stream.txFrameStats.decided, 3, "nothing after the end")
    }
}
