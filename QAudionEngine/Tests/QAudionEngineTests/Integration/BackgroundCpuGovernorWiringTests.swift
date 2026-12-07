import XCTest
@testable import QAudionEngine

private final class GovCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class GovGuardianClock: @unchecked Sendable {
    var ms: Int64 = 0
}

/// A held tick delivers nothing: the last score stays, no result is added to or taken from a run of results, no
/// alert can come out of it. In the foreground the governor is not there at all.
final class BackgroundCpuGovernorWiringTests: XCTestCase {

    private let flag = AppBackgroundFlag()
    private let world = GovWorld()

    /// Brings `governor` to "holding back", with the last tick that ran at t = 10 and now t = 20.
    private func holdBack(_ governor: BackgroundCpuGovernor) {
        flag.set(isInBackground: true)
        _ = governor.decide()                       // t = 0 runs
        world.advance(10, cores: 0.9)
        _ = governor.decide()                       // t = 10 runs
        world.advance(10, cores: 0.9)
        XCTAssertFalse(governor.decide().run)       // t = 20: judged, held back
        XCTAssertTrue(governor.isHoldingBack)
    }

    // MARK: The check of the received speech (GuardianMode)

    private func voiced(samples: Int) -> Data {
        let bits = UInt16(bitPattern: 4000)
        var bytes = [UInt8](repeating: 0, count: samples * 2)
        for i in 0..<samples {
            bytes[2 * i] = UInt8(bits & 0xFF)
            bytes[2 * i + 1] = UInt8(bits >> 8)
        }
        return Data(bytes)
    }

    private func makeTier1(
        governor: BackgroundCpuGovernor, scored: GovCount, clock: GovGuardianClock = GovGuardianClock()
    ) -> GuardianMode {
        GuardianMode(
            scorer: { _ in scored.bump(); return 0.95 },
            executor: { job in job() },
            nowMs: { clock.ms },
            governor: governor)
    }

    /// One whole 4.04 s window of voiced audio.
    private func feedWindow(_ guardian: GuardianMode) {
        guardian.processFrame(voiced(samples: GuardianWindowAccumulator.defaultWindowSamples))
    }

    func testAHeldTier1WindowIsNotScoredAndChangesNothing() {
        let governor = world.governor(flag: flag)
        let scored = GovCount()
        let guardian = makeTier1(governor: governor, scored: scored)
        var alerts = 0
        guardian.onAlert = { _, _ in alerts += 1 }
        let scoreBefore = guardian.getConfidenceIndex().currentScore
        let historyBefore = guardian.getConfidenceIndex().scoreHistory

        holdBack(governor)               // last tick that ran: t = 10, now t = 20
        world.advance(5, cores: 0.9)     // t = 25
        feedWindow(guardian)             // window 1: held (15 s since the last tick that ran)
        world.advance(10, cores: 0.9)    // t = 35
        feedWindow(guardian)             // window 2: held (25 s)

        XCTAssertEqual(scored.value, 0, "a held window is not scored")
        XCTAssertEqual(guardian.tier1Stats.windowsHeld, 2)
        XCTAssertEqual(guardian.tier1Stats.inferences, 0)
        XCTAssertEqual(guardian.tier1Stats.windowsSkipped, 0,
                       "held is not the speech gate: a held window never reached it")
        XCTAssertEqual(guardian.getConfidenceIndex().currentScore, scoreBefore)
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory, historyBefore)
        XCTAssertEqual(alerts, 0)

        world.advance(10, cores: 0.9)    // t = 45: 35 s after the last tick that ran, past the floor
        feedWindow(guardian)             // window 3: runs, and is scored right away
        XCTAssertEqual(scored.value, 1)
        XCTAssertEqual(guardian.tier1Stats.windowsHeld, 2)
        XCTAssertEqual(guardian.tier1Stats.inferences, 1)
        XCTAssertEqual(guardian.tier1Stats.windowsSkipped, 0)
        XCTAssertEqual(alerts, 0)
    }

    func testEveryWindowIsScoredWhileTheGovernorLetsItRun() {
        let governor = world.governor(flag: flag)
        let scored = GovCount()
        let guardian = makeTier1(governor: governor, scored: scored)
        flag.set(isInBackground: true)
        for _ in 0..<3 { feedWindow(guardian) }
        XCTAssertEqual(scored.value, 3)
        XCTAssertEqual(guardian.tier1Stats.windowsSkipped, 0)
        XCTAssertEqual(guardian.tier1Stats.windowsHeld, 0)
    }

    func testTier1NeverHoldsAWindowBackInTheForeground() {
        let meterReads = GovCount()
        let world = self.world
        let governor = BackgroundCpuGovernor(
            config: .standard, flag: flag, clock: { world.time },
            cpuSeconds: { meterReads.bump(); return 1e9 })
        let scored = GovCount()
        let guardian = makeTier1(governor: governor, scored: scored)
        for _ in 0..<5 {
            world.advance(4, cores: 50)
            feedWindow(guardian)
        }
        // Every window is scored; none is held.
        XCTAssertEqual(scored.value, 5)
        XCTAssertEqual(guardian.tier1Stats.windowsHeld, 0)
        XCTAssertEqual(meterReads.value, 0)
    }

    func testTier1WithoutAGovernorIsUnchanged() {
        let scored = GovCount()
        let guardian = GuardianMode(scorer: { _ in scored.bump(); return 0.95 }, executor: { job in job() }, nowMs: { 0 })
        flag.set(isInBackground: true)
        for _ in 0..<3 { feedWindow(guardian) }
        XCTAssertEqual(scored.value, 3)
        XCTAssertEqual(guardian.tier1Stats.windowsHeld, 0)
    }
}
