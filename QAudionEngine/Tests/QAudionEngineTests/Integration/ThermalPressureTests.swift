import XCTest
@testable import QAudionEngine

/// A value shared between a test and the closures it hands over.
private final class ThermalBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// The decision of the grade: nothing is read from the device, every input is passed in.
final class ThermalGovernorLogicTests: XCTestCase {

    private var logic = ThermalGovernorLogic()

    func test_nominalAndFairWithALowCpuHoldNothingBack() {
        for t in stride(from: 0.0, through: 300.0, by: 5.0) {
            XCTAssertFalse(logic.update(thermal: Int(t) % 2, cpuCores: 0.7, now: t))
        }
        XCTAssertEqual(logic.grade, .none)
    }

    func test_seriousThinsAtOnceAndCriticalGoesDeeperAtOnce() {
        XCTAssertTrue(logic.update(thermal: 2, cpuCores: nil, now: 0))
        XCTAssertEqual(logic.grade, .thinned)
        XCTAssertFalse(logic.update(thermal: 2, cpuCores: nil, now: 5))
        XCTAssertTrue(logic.update(thermal: 3, cpuCores: nil, now: 10))
        XCTAssertEqual(logic.grade, .deep)
    }

    func test_aLowerStateIsTakenOnlyAfterTheRestoreHold() {
        logic.update(thermal: 3, cpuCores: nil, now: 0)
        XCTAssertFalse(logic.update(thermal: 2, cpuCores: nil, now: 5))
        XCTAssertEqual(logic.grade, .deep)
        XCTAssertFalse(logic.update(thermal: 2, cpuCores: nil, now: 34))
        XCTAssertEqual(logic.grade, .deep, "29 s at the lower target is not enough")
        XCTAssertTrue(logic.update(thermal: 2, cpuCores: nil, now: 35))
        XCTAssertEqual(logic.grade, .thinned)
        XCTAssertFalse(logic.update(thermal: 1, cpuCores: nil, now: 40))
        XCTAssertTrue(logic.update(thermal: 1, cpuCores: nil, now: 70))
        XCTAssertEqual(logic.grade, .none)
    }

    func test_aStateThatHoversAroundTheBoundaryNeverFlipsTheGradeDown() {
        logic.update(thermal: 2, cpuCores: nil, now: 0)
        var now = 0.0
        for _ in 0..<40 {
            now += 5
            logic.update(thermal: 1, cpuCores: nil, now: now)       // lower target for 5 s ...
            now += 5
            logic.update(thermal: 2, cpuCores: nil, now: now)       // ... then back: the hold starts again
        }
        XCTAssertEqual(logic.grade, .thinned)
    }

    func test_aHighCpuThinsOnlyOnceItHasLastedAndNeverAtNominal() {
        XCTAssertFalse(logic.update(thermal: 0, cpuCores: 2.5, now: 0))
        XCTAssertFalse(logic.update(thermal: 0, cpuCores: 2.5, now: 100))
        XCTAssertEqual(logic.grade, .none, "at nominal a high CPU is not a reason")

        XCTAssertFalse(logic.update(thermal: 1, cpuCores: 1.6, now: 200))
        XCTAssertFalse(logic.update(thermal: 1, cpuCores: 1.6, now: 229))
        XCTAssertEqual(logic.grade, .none)
        XCTAssertTrue(logic.update(thermal: 1, cpuCores: 1.6, now: 230))
        XCTAssertEqual(logic.grade, .thinned)
        XCTAssertTrue(logic.cpuRuleActive)
    }

    func test_aCpuSpikeThatDoesNotLastIsIgnored() {
        logic.update(thermal: 1, cpuCores: 1.8, now: 0)
        logic.update(thermal: 1, cpuCores: 1.8, now: 20)
        logic.update(thermal: 1, cpuCores: 1.2, now: 25)   // below the high bar: the clock of the rule starts again
        logic.update(thermal: 1, cpuCores: 1.8, now: 30)
        logic.update(thermal: 1, cpuCores: 1.8, now: 55)
        XCTAssertEqual(logic.grade, .none)
    }

    func test_theCpuRuleHasItsOwnHysteresis() {
        logic.update(thermal: 1, cpuCores: 1.6, now: 0)
        logic.update(thermal: 1, cpuCores: 1.6, now: 30)
        XCTAssertEqual(logic.grade, .thinned)
        // Between the two bars the rule stays on.
        for t in stride(from: 35.0, through: 200.0, by: 5.0) {
            logic.update(thermal: 1, cpuCores: 1.2, now: t)
        }
        XCTAssertEqual(logic.grade, .thinned)
        XCTAssertTrue(logic.cpuRuleActive)
        // Below the low bar it lets go, after the restore hold.
        XCTAssertFalse(logic.update(thermal: 1, cpuCores: 0.8, now: 205))
        XCTAssertFalse(logic.cpuRuleActive)
        XCTAssertFalse(logic.update(thermal: 1, cpuCores: 0.8, now: 234))
        XCTAssertTrue(logic.update(thermal: 1, cpuCores: 0.8, now: 235))
        XCTAssertEqual(logic.grade, .none)
    }

    func test_anUnknownCpuDoesNotHoldTheCpuRuleUp() {
        logic.update(thermal: 1, cpuCores: 1.6, now: 0)
        logic.update(thermal: 1, cpuCores: 1.6, now: 30)
        XCTAssertEqual(logic.grade, .thinned)
        logic.update(thermal: 1, cpuCores: nil, now: 35)
        XCTAssertFalse(logic.cpuRuleActive)
        XCTAssertTrue(logic.update(thermal: 1, cpuCores: nil, now: 65))
        XCTAssertEqual(logic.grade, .none)
    }

    func test_resetGoesBackToNone() {
        logic.update(thermal: 3, cpuCores: nil, now: 0)
        XCTAssertTrue(logic.reset())
        XCTAssertEqual(logic.grade, .none)
        XCTAssertFalse(logic.reset())
    }

    func test_aClockThatGoesBackDoesNotRestoreEarly() {
        logic.update(thermal: 3, cpuCores: nil, now: 1000)
        logic.update(thermal: 1, cpuCores: nil, now: 1010)
        XCTAssertFalse(logic.update(thermal: 1, cpuCores: nil, now: 5))
        XCTAssertEqual(logic.grade, .deep)
    }
}

/// The flag: readings in, one line and one callback per change of grade out.
final class ThermalPressureFlagTests: XCTestCase {

    private func makeFlag(
        thermal: @escaping @Sendable () -> Int = { 0 },
        lines: ThermalBox<[String]> = ThermalBox([])
    ) -> ThermalPressureFlag {
        ThermalPressureFlag(
            config: .standard,
            clock: { 0 },
            cpuMeter: { nil },
            thermalReader: thermal,
            emit: { line in lines.value.append(line) })
    }

    func test_oneLineAndOneCallbackPerChangeOfGrade() {
        let lines = ThermalBox<[String]>([])
        let flag = makeFlag(lines: lines)
        let seen = ThermalBox<[ThermalGrade]>([])
        _ = flag.addChangeObserver { seen.value.append($0) }

        flag.sample(thermal: 0, cpuSeconds: 100, now: 0)
        XCTAssertEqual(flag.grade, .none)
        XCTAssertTrue(lines.value.isEmpty)

        flag.sample(thermal: 2, cpuSeconds: 110, now: 5)
        flag.sample(thermal: 2, cpuSeconds: 120, now: 10)
        XCTAssertEqual(flag.grade, .thinned)
        XCTAssertTrue(flag.isThinned)
        XCTAssertEqual(lines.value, ["[Thermal] gov=1 therm=2 cpu=0 esc=0"])

        flag.sample(thermal: 3, cpuSeconds: 130, now: 15)
        XCTAssertEqual(flag.grade, .deep)
        XCTAssertEqual(seen.value, [.thinned, .deep])
        XCTAssertEqual(lines.value.count, 2)
        XCTAssertEqual(flag.lastThermalState, 3)
    }

    func test_theLineCarriesTheMeasuredCpuAsAPercentageOfOneCore() {
        let lines = ThermalBox<[String]>([])
        let flag = makeFlag(lines: lines)
        // 2.04 cores for 20 s.
        flag.sample(thermal: 1, cpuSeconds: 0, now: 0)
        flag.sample(thermal: 1, cpuSeconds: 20.4, now: 10)
        flag.sample(thermal: 3, cpuSeconds: 40.8, now: 20)
        XCTAssertEqual(lines.value, ["[Thermal] gov=2 therm=3 cpu=204 esc=0"])
    }

    func test_theLineShapeAndItsClamps() {
        XCTAssertEqual(ThermalPressureFlag.line(grade: .thinned, thermal: 2, cpuPercent: 204), "[Thermal] gov=1 therm=2 cpu=204 esc=0")
        XCTAssertEqual(ThermalPressureFlag.line(grade: .none, thermal: 9, cpuPercent: 123_456), "[Thermal] gov=0 therm=3 cpu=9999 esc=0")
        XCTAssertEqual(ThermalPressureFlag.line(grade: .deep, thermal: -1, cpuPercent: -5, escalated: true), "[Thermal] gov=2 therm=0 cpu=0 esc=1")
    }

    func test_aRemovedObserverIsNotCalled() {
        let flag = makeFlag()
        let seen = ThermalBox(0)
        let id = flag.addChangeObserver { _ in seen.value += 1 }
        flag.removeChangeObserver(id)
        flag.sample(thermal: 3, cpuSeconds: nil, now: 0)
        XCTAssertEqual(seen.value, 0)
    }

    /// Monitoring on reads the device at once; monitoring off puts the grade back to none and says so.
    func test_stoppingTheMonitoringPutsTheGradeBackToNone() {
        let lines = ThermalBox<[String]>([])
        let flag = makeFlag(thermal: { 3 }, lines: lines)
        let seen = ThermalBox<[ThermalGrade]>([])
        _ = flag.addChangeObserver { seen.value.append($0) }
        XCTAssertFalse(flag.isMonitoring)

        flag.setMonitoring(true)
        flag.setMonitoring(true)
        XCTAssertTrue(flag.isMonitoring)
        waitUntil { flag.grade == .deep }

        flag.setMonitoring(false)
        waitUntil { flag.grade == .none }
        waitUntil { seen.value == [.deep, .none] }
        XCTAssertEqual(lines.value, ["[Thermal] gov=2 therm=3 cpu=0 esc=0", "[Thermal] gov=0 therm=3 cpu=0 esc=0"])
        XCTAssertFalse(flag.isMonitoring)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }
}

/// The foreground half of `BackgroundCpuGovernor` and `ThermalThinGate`.
final class ThermalThinningTests: XCTestCase {

    private let background = AppBackgroundFlag()
    private let world = GovWorld()
    private let pressure = ThermalPressureFlag(
        config: .standard, clock: { 0 }, cpuMeter: { nil }, thermalReader: { 0 }, emit: { _ in })

    private func makeGovernor() -> BackgroundCpuGovernor {
        BackgroundCpuGovernor(
            config: .standard, flag: background,
            clock: { [world] in world.time },
            cpuSeconds: { [world] in world.readCpu() },
            pressure: pressure)
    }

    func test_inTheForegroundWithoutPressureEveryCheckRunsAndNothingIsMeasured() {
        let governor = makeGovernor()
        for _ in 0..<20 {
            world.advance(3, cores: 3)
            XCTAssertTrue(governor.decide().run)
        }
        XCTAssertEqual(world.reads, 0, "the foreground never measures")
        XCTAssertEqual(governor.totals, BackgroundCpuGovernor.Totals(ran: 0, skipped: 0))
    }

    func test_underPressureAForegroundCheckRunsOncePerFloor() {
        let governor = makeGovernor()
        pressure.sample(thermal: 2, cpuSeconds: nil, now: 0)
        var runs: [Bool] = []
        for _ in 0..<12 {            // ticks every 3 s for 36 s
            runs.append(governor.decide().run)
            world.advance(3, cores: 1)
        }
        // t = 0 runs, 3...12 are held back, 15 runs, 18...27 are held back, 30 runs, 33 is held back.
        XCTAssertEqual(runs, [true, false, false, false, false, true, false, false, false, false, true, false])
        XCTAssertEqual(governor.totals, BackgroundCpuGovernor.Totals(ran: 3, skipped: 9))
        XCTAssertEqual(world.reads, 0, "still no measuring in the foreground")
    }

    func test_atTheDeepGradeTheFloorIsTwentySeconds() {
        let governor = makeGovernor()
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        var runs: [Bool] = []
        for _ in 0..<21 {            // ticks every 3 s for 63 s
            runs.append(governor.decide().run)
            world.advance(3, cores: 1)
        }
        XCTAssertEqual(runs.filter { $0 }.count, 3, "t = 0, 21 and 42")
        XCTAssertTrue(runs[0])
        XCTAssertFalse(runs[6])
        XCTAssertTrue(runs[7])
        XCTAssertTrue(runs[14])
    }

    func test_whenThePressureEndsEveryCheckRunsAgainAndTheNextPressureStartsWithARun() {
        let governor = makeGovernor()
        pressure.sample(thermal: 2, cpuSeconds: nil, now: 0)
        XCTAssertTrue(governor.decide().run)
        world.advance(3, cores: 1)
        XCTAssertFalse(governor.decide().run)

        pressure.sample(thermal: 0, cpuSeconds: nil, now: 100)   // the restore hold is not over yet
        XCTAssertEqual(pressure.grade, .thinned)
        pressure.sample(thermal: 0, cpuSeconds: nil, now: 131)
        XCTAssertEqual(pressure.grade, .none)
        for _ in 0..<5 {
            world.advance(1, cores: 1)
            XCTAssertTrue(governor.decide().run)
        }

        pressure.sample(thermal: 2, cpuSeconds: nil, now: 200)
        XCTAssertTrue(governor.decide().run, "a new stretch of pressure starts with a check")
        world.advance(3, cores: 1)
        XCTAssertFalse(governor.decide().run)
    }

    func test_theBackgroundGovernorIsUnchangedByThePressure() {
        let governor = makeGovernor()
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        background.set(isInBackground: true)
        // In the background the CPU rule decides: 0.2 core is under the bar, so every tick runs.
        for _ in 0..<6 {
            world.advance(10, cores: 0.2)
            XCTAssertTrue(governor.decide().run)
        }
        XCTAssertFalse(governor.isHoldingBack)
        // And it still holds back at 1 core, with its own 30 s floor.
        var runs: [Bool] = []
        for _ in 0..<6 {
            world.advance(10, cores: 1.0)
            runs.append(governor.decide().run)
        }
        XCTAssertTrue(governor.isHoldingBack)
        XCTAssertTrue(runs.contains(false))
    }

    func test_theGateLetsEveryCheckThroughWithoutPressureAndOnePerFloorUnder() {
        let now = ThermalBox(0.0)
        let gate = ThermalThinGate(pressure: pressure, clock: { now.value })
        XCTAssertTrue(gate.allow())
        XCTAssertTrue(gate.allow())

        pressure.sample(thermal: 2, cpuSeconds: nil, now: 0)
        XCTAssertTrue(gate.allow())
        now.value = 14
        XCTAssertFalse(gate.allow())
        now.value = 15
        XCTAssertTrue(gate.allow())

        pressure.sample(thermal: 3, cpuSeconds: nil, now: 1)
        now.value = 34
        XCTAssertFalse(gate.allow(), "the deep floor is 20 s")
        now.value = 35
        XCTAssertTrue(gate.allow())
    }

    func test_theFloorsOfTheGrades() {
        XCTAssertNil(ThermalGrade.none.floorSeconds)
        XCTAssertEqual(ThermalGrade.thinned.floorSeconds, 15)
        XCTAssertEqual(ThermalGrade.deep.floorSeconds, 20)
        XCTAssertEqual(BackgroundCpuGovernor.Config.standard.thermalFloorSeconds, 15)
        XCTAssertEqual(BackgroundCpuGovernor.Config.standard.thermalDeepFloorSeconds, 20)
        XCTAssertEqual(ThermalGrade.maxGapSeconds, 30)
        // The longest period of a thinned check (a window of 4 s, a tick of up to 10 s) on top of the floor stays under the cap.
        XCTAssertLessThanOrEqual(ThermalGrade.deepFloorSeconds + 10, ThermalGrade.maxGapSeconds)
    }
}

/// Thinning is safe by design: a suspicious result suspends it, and it never opens a gap beyond the hard cap.
final class ThermalEscalationTests: XCTestCase {

    private let background = AppBackgroundFlag()
    private let world = GovWorld()
    private let lines = ThermalBox<[String]>([])
    private lazy var pressure = ThermalPressureFlag(
        config: .standard, clock: { 0 }, cpuMeter: { nil }, thermalReader: { 0 },
        emit: { [lines] line in lines.value.append(line) })

    private func makeGovernor() -> BackgroundCpuGovernor {
        BackgroundCpuGovernor(
            config: .standard, flag: background,
            clock: { [world] in world.time },
            cpuSeconds: { [world] in world.readCpu() },
            pressure: pressure)
    }

    func test_aSuspiciousSourceSuspendsTheThinningAndACleanOneRestoresIt() {
        let seen = ThermalBox<[ThermalGrade]>([])
        _ = pressure.addChangeObserver { seen.value.append($0) }
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        XCTAssertEqual(pressure.grade, .deep)

        pressure.setSuspicious(true, source: "owner")
        XCTAssertEqual(pressure.grade, .none)
        XCTAssertTrue(pressure.isEscalated)
        pressure.setSuspicious(true, source: "owner")           // idempotent
        pressure.setSuspicious(true, source: "guardian")
        pressure.setSuspicious(false, source: "owner")
        XCTAssertEqual(pressure.grade, .none, "one source is still suspicious")
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 5)    // a sample does not lift it
        XCTAssertEqual(pressure.grade, .none)

        pressure.setSuspicious(false, source: "guardian")
        XCTAssertEqual(pressure.grade, .deep)
        XCTAssertFalse(pressure.isEscalated)
        XCTAssertEqual(seen.value, [.deep, .none, .deep])
        XCTAssertEqual(lines.value, [
            "[Thermal] gov=2 therm=3 cpu=0 esc=0",
            "[Thermal] gov=0 therm=3 cpu=0 esc=1",
            "[Thermal] gov=2 therm=3 cpu=0 esc=0"])
    }

    func test_aSuspiciousSourceWithNoPressureChangesNothingVisible() {
        _ = pressure.addChangeObserver { _ in XCTFail("no change of grade") }
        pressure.setSuspicious(true, source: "owner")
        pressure.setSuspicious(false, source: "owner")
        XCTAssertTrue(lines.value.isEmpty)
    }

    func test_theThinningFollowsTheStateEvenWhenThePressureStartsDuringTheSuspicion() {
        pressure.setSuspicious(true, source: "owner")
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        XCTAssertEqual(pressure.grade, .none)
        pressure.setSuspicious(false, source: "owner")
        XCTAssertEqual(pressure.grade, .deep)
    }

    func test_theGovernorRunsEveryTickWhileAnythingIsSuspicious() {
        let governor = makeGovernor()
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        XCTAssertTrue(governor.decide().run)
        world.advance(3, cores: 1)
        XCTAssertFalse(governor.decide().run, "clean: thinned")

        pressure.setSuspicious(true, source: "verifier")
        for _ in 0..<10 {
            world.advance(3, cores: 1)
            XCTAssertTrue(governor.decide().run, "suspicious: every tick")
        }
        pressure.setSuspicious(false, source: "verifier")
        world.advance(3, cores: 1)
        XCTAssertTrue(governor.decide().run, "the stretch of thinning starts with a run")
        world.advance(3, cores: 1)
        XCTAssertFalse(governor.decide().run)
    }

    func test_theGateLetsEveryWindowThroughWhileAnythingIsSuspicious() {
        let now = ThermalBox(0.0)
        let gate = ThermalThinGate(pressure: pressure, clock: { now.value })
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        XCTAssertTrue(gate.allow())
        now.value = 4
        XCTAssertFalse(gate.allow())

        gate.pressure.setSuspicious(true, source: "owner")
        for step in 2...10 {
            now.value = Double(step) * 4
            XCTAssertTrue(gate.allow())
        }
    }

    /// Under thinning, with everything clean, the time between two runs of a check that is asked every `period`
    /// seconds never reaches the cap, whatever the period up to 10 s.
    func test_noGapAtEitherGradeReachesTheHardCap() {
        for thermal in [2, 3] {
            for period in 1...10 {
                let now = ThermalBox(0.0)
                let flag = ThermalPressureFlag(
                    config: .standard, clock: { 0 }, cpuMeter: { nil }, thermalReader: { 0 }, emit: { _ in })
                flag.sample(thermal: thermal, cpuSeconds: nil, now: 0)
                let gate = ThermalThinGate(pressure: flag, clock: { now.value })
                var lastRun: Double?
                var worst = 0.0
                for tick in 0...(900 / period) {
                    now.value = Double(tick * period)
                    if gate.allow() {
                        if let last = lastRun { worst = max(worst, now.value - last) }
                        lastRun = now.value
                    }
                }
                XCTAssertLessThanOrEqual(worst, ThermalGrade.maxGapSeconds, "thermal \(thermal), period \(period)")
                XCTAssertLessThan(worst, (thermal == 3 ? 20.0 : 15.0) + Double(period), "thermal \(thermal), period \(period)")
            }
        }
    }

    /// The worst case of a monitor that sees a mismatch while thinned: the first suspicious window waits for the
    /// allowance (under the cap), and from then on every window is scored.
    func test_aMonitorThatTurnsSuspiciousIsScoredAtTheFullRateAtOnce() throws {
        let now = ThermalBox(0.0)
        let gate = ThermalThinGate(pressure: pressure, clock: { now.value })
        pressure.sample(thermal: 3, cpuSeconds: nil, now: 0)
        var scored: [Double] = []
        var suspiciousFrom: Double?
        // Speech windows every 4 s; from t = 61 the voice is another one.
        for tick in 0..<60 {
            now.value = Double(tick) * 4
            guard gate.allow() else { continue }
            scored.append(now.value)
            if now.value >= 61 {
                if suspiciousFrom == nil { suspiciousFrom = now.value }
                gate.pressure.setSuspicious(true, source: "owner")
            }
        }
        let first = try XCTUnwrap(suspiciousFrom)
        XCTAssertLessThanOrEqual(first - 61, ThermalGrade.deepFloorSeconds + 4, "the first suspicious window waits at most one floor")
        let after = scored.filter { $0 > first }
        XCTAssertEqual(after.count, Int((236 - first) / 4), "every window after it is scored")
    }

    func test_stoppingTheMonitoringClearsTheSuspicion() {
        let flag = ThermalPressureFlag(
            config: .standard, clock: { 0 }, cpuMeter: { nil }, thermalReader: { 3 }, emit: { _ in })
        flag.setMonitoring(true)
        flag.setSuspicious(true, source: "owner")
        XCTAssertTrue(flag.isEscalated)
        flag.setMonitoring(false)
        let deadline = Date().addingTimeInterval(5)
        while flag.isEscalated && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertFalse(flag.isEscalated)
        XCTAssertEqual(flag.grade, .none)
    }
}

final class CallResourceLineGovernorTests: XCTestCase {
    func test_theLineCarriesTheGovernorGrade() {
        let d = CallResourceLine.Device(applicationState: 0, locked: false, thermalState: 3, lowPowerMode: false, governor: 2)
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 204, device: d), "[Call] cpu=204 st=0 lock=0 therm=3 low=0 gov=2")
        let out = CallResourceLine.Device(applicationState: 0, locked: false, thermalState: 0, lowPowerMode: false, governor: 7)
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 1, device: out), "[Call] cpu=1 st=0 lock=0 therm=0 low=0 gov=2")
    }
}
