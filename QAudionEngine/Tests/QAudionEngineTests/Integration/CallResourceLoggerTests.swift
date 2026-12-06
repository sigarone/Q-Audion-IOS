import XCTest
@testable import QAudionEngine

/// A world the tests move by hand: the wall clock and the process CPU seconds.
private final class ResourceWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 1_000.0
    private var cpu = 50.0
    private var cpuAvailable = true

    var time: Double { lock.lock(); defer { lock.unlock() }; return now }

    /// Moves the clock by `seconds` and the process CPU by `cores` x `seconds`.
    func advance(_ seconds: Double, cores: Double) {
        lock.lock()
        now += seconds
        cpu += cores * seconds
        lock.unlock()
    }

    func setCpuAvailable(_ available: Bool) {
        lock.lock(); cpuAvailable = available; lock.unlock()
    }

    var clock: CallResourceLogger.Clock {
        return { [self] in self.time }
    }

    var meter: CallResourceLogger.CpuMeter {
        return { [self] in
            self.lock.lock(); defer { self.lock.unlock() }
            return self.cpuAvailable ? self.cpu : nil
        }
    }
}

/// Stand-in for the dispatch timer: remembers every (first delay, period) it was armed with and lets a test fire
/// the live timer by hand. A cancelled timer never fires, as with the real one.
private final class ResourceFakeArm: @unchecked Sendable {
    struct Armed: Equatable {
        let firstDelay: Double
        let interval: Double
    }

    private final class Entry {
        let handler: @Sendable () -> Void
        var cancelled = false
        init(_ handler: @escaping @Sendable () -> Void) { self.handler = handler }
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var log: [Armed] = []

    var armed: [Armed] { lock.lock(); defer { lock.unlock() }; return log }
    var liveCount: Int { lock.lock(); defer { lock.unlock() }; return entries.filter { !$0.cancelled }.count }

    var arm: BackgroundAwareTimer.Arm {
        return { [self] _, firstDelay, interval, handler in
            self.lock.lock()
            let entry = Entry(handler)
            self.entries.append(entry)
            self.log.append(Armed(firstDelay: firstDelay, interval: interval))
            self.lock.unlock()
            return { [self] in
                self.lock.lock()
                entry.cancelled = true
                self.lock.unlock()
            }
        }
    }

    /// Fires every live timer once (there is at most one).
    func fireLive() {
        lock.lock()
        let live = entries.filter { !$0.cancelled }.map { $0.handler }
        lock.unlock()
        for handler in live { handler() }
    }

    /// Fires the handler of the timer armed at `index` even if it was cancelled: a fire that was already queued
    /// when the timer was cancelled.
    func fireStale(at index: Int) {
        lock.lock()
        let handler = entries[index].handler
        lock.unlock()
        handler()
    }
}

private final class ResourceLines: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ line: String) { lock.lock(); all.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return all }
}

/// The device as the app layer would read it, set by the test; the answer is either immediate or held until the
/// test releases it (the real reader hops to the main thread).
private final class ResourceDevice: @unchecked Sendable {
    private let lock = NSLock()
    private var current = CallResourceLine.Device(applicationState: 0, locked: false, thermalState: 0, lowPowerMode: false)
    private var held: [@Sendable (CallResourceLine.Device) -> Void] = []
    private var holding = false
    private var reads = 0

    var device: CallResourceLine.Device {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }
    var holdAnswers: Bool {
        get { lock.lock(); defer { lock.unlock() }; return holding }
        set { lock.lock(); holding = newValue; lock.unlock() }
    }

    var reader: CallResourceLogger.DeviceReader {
        return { [self] deliver in
            self.lock.lock()
            self.reads += 1
            let now = self.current
            if self.holding {
                self.held.append { _ in deliver(now) }
                self.lock.unlock()
            } else {
                self.lock.unlock()
                deliver(now)
            }
        }
    }

    /// Delivers every held answer, in the order they were asked.
    func releaseHeld() {
        lock.lock()
        let pending = held
        held = []
        let latest = current
        lock.unlock()
        for deliver in pending { deliver(latest) }
    }
}

final class CallResourceLoggerTests: XCTestCase {

    private let world = ResourceWorld()
    private let fake = ResourceFakeArm()
    private let sink = ResourceLines()
    private let device = ResourceDevice()

    private func makeLogger() -> CallResourceLogger {
        CallResourceLogger(
            intervalSeconds: 15,
            queue: DispatchQueue(label: "test.call-resource"),
            clock: world.clock,
            cpuSeconds: world.meter,
            arm: fake.arm,
            readDevice: device.reader,
            emit: { [sink] in sink.add($0) })
    }

    // MARK: Format

    func testLineFormatWithTypicalValues() {
        let d = CallResourceLine.Device(applicationState: 0, locked: false, thermalState: 0, lowPowerMode: false)
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 42, device: d), "[Call] cpu=42 st=0 lock=0 therm=0 low=0 gov=0")
    }

    func testLineFormatEveryStateAndFlag() {
        for state in 0...2 {
            for locked in [false, true] {
                for thermal in 0...3 {
                    for low in [false, true] {
                        let d = CallResourceLine.Device(
                            applicationState: state, locked: locked, thermalState: thermal, lowPowerMode: low)
                        XCTAssertEqual(
                            CallResourceLine.line(cpuPercent: 7, device: d),
                            "[Call] cpu=7 st=\(state) lock=\(locked ? 1 : 0) therm=\(thermal) low=\(low ? 1 : 0) gov=0")
                    }
                }
            }
        }
    }

    func testLineFormatCpuExtremes() {
        let d = CallResourceLine.Device(applicationState: 2, locked: true, thermalState: 3, lowPowerMode: true)
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 0, device: d), "[Call] cpu=0 st=2 lock=1 therm=3 low=1 gov=0")
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 9999, device: d), "[Call] cpu=9999 st=2 lock=1 therm=3 low=1 gov=0")
        // Out of range values are held to the printed range, the same as the governor's summary line.
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 123_456, device: d), "[Call] cpu=9999 st=2 lock=1 therm=3 low=1 gov=0")
        XCTAssertEqual(CallResourceLine.line(cpuPercent: -5, device: d), "[Call] cpu=0 st=2 lock=1 therm=3 low=1 gov=0")
    }

    func testAnswerLineFormatEveryStateAndLock() {
        for state in 0...2 {
            for locked in [false, true] {
                XCTAssertEqual(
                    CallResourceLine.answerLine(applicationState: state, locked: locked),
                    "[Call] answer st=\(state) lock=\(locked ? 1 : 0)")
            }
        }
        XCTAssertEqual(CallResourceLine.answerLine(applicationState: 2, locked: true), "[Call] answer st=2 lock=1")
        XCTAssertEqual(CallResourceLine.answerLine(applicationState: 0, locked: false), "[Call] answer st=0 lock=0")
    }

    func testPercentIsDeltaCpuOverDeltaTime() {
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 6.3, wallSeconds: 15), 42)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 15, wallSeconds: 15), 100)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 37.5, wallSeconds: 15), 250)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 0, wallSeconds: 15), 0)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 1, wallSeconds: 0), 0)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 1, wallSeconds: -3), 0)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: -1, wallSeconds: 15), 0)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 1_000_000, wallSeconds: 1), 9999)
        XCTAssertEqual(CallResourceLine.percent(cpuSeconds: 1, wallSeconds: Double.nan), 0)
    }

    // MARK: Start, cadence, end

    func testOpeningLineIsEmittedAtStartWithEmptyInterval() {
        let logger = makeLogger()
        device.device = .init(applicationState: 2, locked: true, thermalState: 1, lowPowerMode: false)
        logger.update(callActive: true)
        XCTAssertEqual(sink.lines, ["[Call] cpu=0 st=2 lock=1 therm=1 low=0 gov=0"])
        XCTAssertEqual(fake.armed, [.init(firstDelay: 15, interval: 15)])
    }

    func testOneLineEveryFifteenSecondsWithCpuOverTheLastInterval() {
        let logger = makeLogger()
        logger.update(callActive: true)
        XCTAssertEqual(sink.lines.count, 1)

        // First sample is measured from the start of the call: 0.42 core for 15 s.
        world.advance(15, cores: 0.42)
        fake.fireLive()
        // The next one only looks at its own interval: 1.5 cores for 15 s.
        world.advance(15, cores: 1.5)
        fake.fireLive()
        // And a quiet one.
        world.advance(15, cores: 0)
        fake.fireLive()

        XCTAssertEqual(sink.lines, [
            "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0",
            "[Call] cpu=42 st=0 lock=0 therm=0 low=0 gov=0",
            "[Call] cpu=150 st=0 lock=0 therm=0 low=0 gov=0",
            "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0",
        ])
    }

    func testCadenceDoesNotDependOnTheAppState() {
        let logger = makeLogger()
        logger.update(callActive: true)
        for state in [0, 1, 2, 2, 0] {
            device.device = .init(applicationState: state, locked: state == 2, thermalState: 0, lowPowerMode: false)
            world.advance(15, cores: 0.1)
            fake.fireLive()
        }
        XCTAssertEqual(sink.lines.count, 6)
        XCTAssertEqual(
            sink.lines.dropFirst().map { $0.split(separator: " ")[2] },
            ["st=0", "st=1", "st=2", "st=2", "st=0"])
        XCTAssertEqual(device.readCount, 6)
    }

    func testClosingLineIsEmittedAtEndWithTheLastPartialInterval() {
        let logger = makeLogger()
        logger.update(callActive: true)
        world.advance(15, cores: 0.2)
        fake.fireLive()
        // The call ends 5 s later, using 0.6 core over those 5 s.
        world.advance(5, cores: 0.6)
        device.device = .init(applicationState: 1, locked: false, thermalState: 2, lowPowerMode: true)
        logger.update(callActive: false)

        XCTAssertEqual(sink.lines, [
            "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0",
            "[Call] cpu=20 st=0 lock=0 therm=0 low=0 gov=0",
            "[Call] cpu=60 st=1 lock=0 therm=2 low=1 gov=0",
        ])
    }

    // MARK: One timer per call

    func testNoTimerLeftAfterTheEndAndNoFurtherLines() {
        let logger = makeLogger()
        logger.update(callActive: true)
        XCTAssertEqual(fake.liveCount, 1)
        XCTAssertTrue(logger.isRunning)
        logger.update(callActive: false)
        XCTAssertEqual(fake.liveCount, 0)
        XCTAssertFalse(logger.isRunning)

        let count = sink.lines.count
        world.advance(15, cores: 1)
        fake.fireLive()
        XCTAssertEqual(sink.lines.count, count)
    }

    func testRepeatedUpdatesDoNotStackTimersOrDuplicateLines() {
        let logger = makeLogger()
        logger.update(callActive: true)
        logger.update(callActive: true)
        logger.update(callActive: true)
        XCTAssertEqual(fake.armed.count, 1)
        XCTAssertEqual(fake.liveCount, 1)
        XCTAssertEqual(sink.lines.count, 1)

        logger.update(callActive: false)
        logger.update(callActive: false)
        XCTAssertEqual(sink.lines.count, 2)
        XCTAssertEqual(fake.liveCount, 0)
    }

    func testStopWithoutStartDoesNothing() {
        let logger = makeLogger()
        logger.update(callActive: false)
        XCTAssertTrue(sink.lines.isEmpty)
        XCTAssertEqual(device.readCount, 0)
        XCTAssertTrue(fake.armed.isEmpty)
    }

    func testAnotherCallStartsFreshWithItsOwnTimerAndBaseline() {
        let logger = makeLogger()
        logger.update(callActive: true)
        world.advance(15, cores: 0.5)
        fake.fireLive()
        logger.update(callActive: false)

        // Time and CPU pass between the calls; none of it may count in the next call.
        world.advance(600, cores: 0.9)
        logger.update(callActive: true)
        XCTAssertEqual(fake.armed.count, 2)
        XCTAssertEqual(fake.liveCount, 1)
        world.advance(15, cores: 0.1)
        fake.fireLive()

        let last = sink.lines.suffix(2)
        XCTAssertEqual(Array(last), ["[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0", "[Call] cpu=10 st=0 lock=0 therm=0 low=0 gov=0"])
        XCTAssertEqual(fake.liveCount, 1)
    }

    func testAFireQueuedBeforeTheEndNeverPrintsAfterIt() {
        let logger = makeLogger()
        logger.update(callActive: true)
        logger.update(callActive: false)
        let count = sink.lines.count

        // The old timer's fire was already queued when it was cancelled.
        world.advance(15, cores: 1)
        fake.fireStale(at: 0)
        XCTAssertEqual(sink.lines.count, count)

        // The same fire arriving during the NEXT call is not that call's tick either.
        logger.update(callActive: true)
        let afterStart = sink.lines.count
        fake.fireStale(at: 0)
        XCTAssertEqual(sink.lines.count, afterStart)
    }

    func testADeviceReadingStillOnItsWayWhenTheCallEndsIsDropped() {
        let logger = makeLogger()
        logger.update(callActive: true)
        world.advance(15, cores: 0.3)

        device.holdAnswers = true
        fake.fireLive()                       // tick: reading requested, not answered yet
        logger.update(callActive: false)      // call ends: closing reading requested too
        XCTAssertEqual(sink.lines.count, 1)   // only the opening line so far
        device.holdAnswers = false
        device.releaseHeld()

        // The tick's late answer is dropped; the closing line is kept.
        XCTAssertEqual(sink.lines.count, 2)
        XCTAssertEqual(sink.lines[1], "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0")
    }

    // MARK: Meter

    func testNoCpuReadingGivesZeroAndRecoversOnTheNextInterval() {
        let logger = makeLogger()
        logger.update(callActive: true)

        world.setCpuAvailable(false)
        world.advance(15, cores: 0.5)
        fake.fireLive()
        world.setCpuAvailable(true)
        // No baseline yet after a missing reading: still 0, then measured from here.
        world.advance(15, cores: 0.5)
        fake.fireLive()
        world.advance(15, cores: 0.5)
        fake.fireLive()

        XCTAssertEqual(sink.lines.map { String($0.split(separator: " ")[1]) }, ["cpu=0", "cpu=0", "cpu=0", "cpu=50"])
    }
}

/// What the usage source would read, set by the test.
private final class ResourceUsage: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: UInt64? = 400 * 1_048_576
    private var list: [CallThreadSample]? = []
    private let meter = CallWorkMeter()

    var footprintMB: Int? {
        get { lock.lock(); defer { lock.unlock() }; return bytes.map { Int($0 / 1_048_576) } }
        set { lock.lock(); bytes = newValue.map { UInt64($0) * 1_048_576 }; lock.unlock() }
    }
    var threads: [CallThreadSample]? {
        get { lock.lock(); defer { lock.unlock() }; return list }
        set { lock.lock(); list = newValue; lock.unlock() }
    }
    var work: CallWorkMeter { meter }

    var source: CallResourceLogger.UsageSource {
        CallResourceLogger.UsageSource(
            footprintBytes: { [self] in self.lock.lock(); defer { self.lock.unlock() }; return self.bytes },
            threads: { [self] in self.threads },
            drainWork: { [self] in self.meter.drain() })
    }
}

/// The usage part of the line and the memory lines.
final class CallResourceUsageTests: XCTestCase {

    private let world = ResourceWorld()
    private let fake = ResourceFakeArm()
    private let sink = ResourceLines()
    private let device = ResourceDevice()
    private let usage = ResourceUsage()

    private func makeLogger() -> CallResourceLogger {
        CallResourceLogger(
            intervalSeconds: 15,
            queue: DispatchQueue(label: "test.call-usage"),
            clock: world.clock,
            cpuSeconds: world.meter,
            arm: fake.arm,
            readDevice: device.reader,
            emit: { [sink] in sink.add($0) },
            usage: usage.source)
    }

    private func thread(_ id: UInt64, _ group: CallThreadGroup, ms: UInt64) -> CallThreadSample {
        CallThreadSample(id: id, group: group, cpuNs: ms * 1_000_000)
    }

    func testTheFullLineShape() {
        var u = CallResourceLine.Usage()
        u.memMB = 412
        u.mainPercent = 18
        u.audioPercent = 9
        u.modelPercent = 22
        u.mediaPercent = 6
        var work = CallWorkMeter.Snapshot()
        work.busyMs[CallWorkMeter.Busy.speechCheck.rawValue] = 640
        work.busyMs[CallWorkMeter.Busy.speechGate.rawValue] = 210
        work.busyMs[CallWorkMeter.Busy.owner.rawValue] = 380
        work.busyMs[CallWorkMeter.Busy.voice.rawValue] = 120
        work.counts[CallWorkMeter.Count.outputLines.rawValue] = 410
        work.counts[CallWorkMeter.Count.statsRequests.rawValue] = 45
        u.work = work
        let d = CallResourceLine.Device(
            applicationState: 0, locked: false, thermalState: 0, lowPowerMode: false, governor: 0, callScreenVisible: true)
        XCTAssertEqual(
            CallResourceLine.line(cpuPercent: 67, device: d, usage: u),
            "[Call] cpu=67 st=0 lock=0 therm=0 low=0 gov=0 mem=412 main=18 aud=9 ort=22 rtc=6 g1=640 g2=210 own=380 vce=120"
                + " lines=410 stats=45 ui=1")
    }

    func testWithoutAUsageSourceTheLineIsTheShortOne() {
        let d = CallResourceLine.Device(applicationState: 2, locked: true, thermalState: 3, lowPowerMode: true, governor: 2)
        XCTAssertEqual(CallResourceLine.line(cpuPercent: 5, device: d), "[Call] cpu=5 st=2 lock=1 therm=3 low=1 gov=2")
    }

    func testAValueThatCouldNotBeReadIsLeftOutAndTheRestIsCapped() {
        var u = CallResourceLine.Usage()
        u.modelPercent = 123_456
        u.work.busyMs[CallWorkMeter.Busy.speechCheck.rawValue] = 1_234_567
        u.work.counts[CallWorkMeter.Count.statsRequests.rawValue] = 1_234_567
        let d = CallResourceLine.Device(applicationState: 0, locked: false, thermalState: 0, lowPowerMode: false)
        XCTAssertEqual(
            CallResourceLine.line(cpuPercent: 1, device: d, usage: u),
            "[Call] cpu=1 st=0 lock=0 therm=0 low=0 gov=0 ort=9999 g1=99999 g2=0 own=0 vce=0 lines=0 stats=9999 ui=0")
    }

    func testMemoryLineShape() {
        XCTAssertEqual(CallResourceLine.memLine(memMB: 412, peakMB: 640, at: .start), "[Call] mem=412 peak=640 at=start")
        XCTAssertEqual(CallResourceLine.memLine(memMB: 0, peakMB: 0, at: .models), "[Call] mem=0 peak=0 at=models")
        XCTAssertEqual(CallResourceLine.memLine(memMB: 1_000_000, peakMB: -4, at: .end), "[Call] mem=99999 peak=0 at=end")
    }

    func testACallWritesTheUsageOfEachIntervalAndThreeMemoryLines() {
        let logger = makeLogger()
        usage.work.count(.outputLines, 999)                       // before the call: not this call's
        usage.threads = [thread(1, .main, ms: 5_000), thread(2, .audio, ms: 900), thread(3, .media, ms: 100)]
        logger.start()
        XCTAssertEqual(sink.lines, [
            "[Call] mem=400 peak=400 at=start",
            "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0 mem=400 ort=0 g1=0 g2=0 own=0 vce=0 lines=0 stats=0 ui=0",
        ])

        // 15 s: the main thread used 3 s, the audio thread 1.5 s, the media threads 0.75 s, a new thread 6 s.
        world.advance(15, cores: 0.6)
        usage.footprintMB = 640
        usage.threads = [
            thread(1, .main, ms: 8_000), thread(2, .audio, ms: 2_400), thread(3, .media, ms: 850),
            thread(4, .other, ms: 6_000),
        ]
        usage.work.addBusy(.speechCheck, ns: 900_000_000)
        usage.work.addBusy(.speechGate, ns: 150_000_000)
        usage.work.addBusy(.owner, ns: 450_000_000)
        usage.work.addBusy(.voice, ns: 75_000_000)
        usage.work.addModelCpu(ns: 1_500_000_000)
        usage.work.count(.outputLines, 30)
        usage.work.count(.statsRequests, 45)
        device.device = CallResourceLine.Device(
            applicationState: 0, locked: false, thermalState: 1, lowPowerMode: false, governor: 0, callScreenVisible: true)
        fake.fireLive()
        XCTAssertEqual(Array(sink.lines.dropFirst(2)), [
            "[Call] cpu=60 st=0 lock=0 therm=1 low=0 gov=0 mem=640 main=20 aud=10 ort=10 rtc=5 g1=900 g2=150 own=450 vce=75"
                + " lines=30 stats=45 ui=1",
            "[Call] mem=640 peak=640 at=models",
        ])

        // The next interval: nothing ran, the footprint went down; the models line is not written again.
        world.advance(15, cores: 0.1)
        usage.footprintMB = 500
        fake.fireLive()
        XCTAssertEqual(Array(sink.lines.dropFirst(4)), [
            "[Call] cpu=10 st=0 lock=0 therm=1 low=0 gov=0 mem=500 main=0 aud=0 ort=0 rtc=0 g1=0 g2=0 own=0 vce=0"
                + " lines=0 stats=0 ui=1",
        ])

        world.advance(5, cores: 0.2)
        logger.stop()
        XCTAssertEqual(Array(sink.lines.dropFirst(5)).sorted(), [
            "[Call] cpu=20 st=0 lock=0 therm=1 low=0 gov=0 mem=500 main=0 aud=0 ort=0 rtc=0 g1=0 g2=0 own=0 vce=0"
                + " lines=0 stats=0 ui=1",
            "[Call] mem=500 peak=640 at=end",
        ])
    }

    func testTheNextCallStartsFromItsOwnBaselines() {
        let logger = makeLogger()
        usage.threads = [thread(1, .main, ms: 1_000)]
        logger.start()
        world.advance(15, cores: 0.5)
        usage.threads = [thread(1, .main, ms: 4_000)]
        usage.footprintMB = 900
        fake.fireLive()
        logger.stop()
        let before = sink.lines.count

        // Between the calls the main thread worked for a minute, and work was counted.
        usage.threads = [thread(1, .main, ms: 64_000)]
        usage.work.addBusy(.owner, ns: 5_000_000_000)
        usage.footprintMB = 300
        world.advance(60, cores: 1)
        logger.start()
        world.advance(15, cores: 0.5)
        usage.threads = [thread(1, .main, ms: 65_500)]
        fake.fireLive()
        let lines = Array(sink.lines.dropFirst(before))
        XCTAssertEqual(lines, [
            "[Call] mem=300 peak=300 at=start",
            "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0 mem=300 ort=0 g1=0 g2=0 own=0 vce=0 lines=0 stats=0 ui=0",
            "[Call] cpu=50 st=0 lock=0 therm=0 low=0 gov=0 mem=300 main=10 aud=0 ort=0 rtc=0 g1=0 g2=0 own=0 vce=0"
                + " lines=0 stats=0 ui=0",
            "[Call] mem=300 peak=300 at=models",
        ])
        logger.stop()
    }

    func testWithoutAThreadListOrAFootprintThoseFieldsAreLeftOut() {
        let logger = makeLogger()
        usage.threads = nil
        usage.footprintMB = nil
        logger.start()
        world.advance(15, cores: 0.3)
        usage.work.count(.statsRequests, 15)
        fake.fireLive()
        logger.stop()
        XCTAssertEqual(Array(sink.lines.prefix(2)), [
            "[Call] cpu=0 st=0 lock=0 therm=0 low=0 gov=0 ort=0 g1=0 g2=0 own=0 vce=0 lines=0 stats=0 ui=0",
            "[Call] cpu=30 st=0 lock=0 therm=0 low=0 gov=0 ort=0 g1=0 g2=0 own=0 vce=0 lines=0 stats=15 ui=0",
        ])
        XCTAssertFalse(sink.lines.contains { $0.contains("at=") }, "no memory line without a footprint")
    }
}

/// The CPU split by thread group.
final class CallThreadAccountingTests: XCTestCase {

    func testGroupsByNameAndMainFlag() {
        XCTAssertEqual(CallThreadGroup.of(name: "", isMain: true), .main)
        XCTAssertEqual(CallThreadGroup.of(name: "AURemoteIO::IOThread", isMain: false), .audio)
        XCTAssertEqual(CallThreadGroup.of(name: "com.apple.audio.IOThread.client", isMain: false), .audio)
        XCTAssertEqual(CallThreadGroup.of(name: "signaling_thread", isMain: false), .media)
        XCTAssertEqual(CallThreadGroup.of(name: "worker_thread 0x1", isMain: false), .media)
        XCTAssertEqual(CallThreadGroup.of(name: "network_thread", isMain: false), .media)
        XCTAssertEqual(CallThreadGroup.of(name: "", isMain: false), .other)
        XCTAssertEqual(CallThreadGroup.of(name: "com.apple.NSURLSession-delegate", isMain: false), .other)
        XCTAssertEqual(CallThreadGroup.of(name: "AURemoteIO::IOThread", isMain: true), .main, "the flag wins")
    }

    func testTheFirstListIsTheBaselineThenEachGroupGetsItsGrowth() {
        var accounting = CallThreadAccounting()
        XCTAssertNil(accounting.deltas([
            CallThreadSample(id: 1, group: .main, cpuNs: 1_000),
            CallThreadSample(id: 2, group: .audio, cpuNs: 500),
        ]))
        let second = accounting.deltas([
            CallThreadSample(id: 1, group: .main, cpuNs: 1_700),
            CallThreadSample(id: 2, group: .audio, cpuNs: 500),
            CallThreadSample(id: 3, group: .media, cpuNs: 40),       // started inside the interval
            CallThreadSample(id: 4, group: .media, cpuNs: 60),
        ])
        XCTAssertEqual(second, [700, 0, 100, 0])
        // Thread 2 ended, thread 1 went back (never negative), thread 3 grew.
        let third = accounting.deltas([
            CallThreadSample(id: 1, group: .main, cpuNs: 1_600),
            CallThreadSample(id: 3, group: .media, cpuNs: 90),
            CallThreadSample(id: 4, group: .media, cpuNs: 60),
        ])
        XCTAssertEqual(third, [0, 0, 50, 0])
        XCTAssertEqual(accounting.deltas([]), [0, 0, 0, 0])
    }

    func testAnIdThatComesBackAfterAGapCountsAsNew() {
        var accounting = CallThreadAccounting()
        _ = accounting.deltas([CallThreadSample(id: 9, group: .other, cpuNs: 10)])
        _ = accounting.deltas([])
        XCTAssertEqual(accounting.deltas([CallThreadSample(id: 9, group: .other, cpuNs: 25)]), [0, 0, 0, 25])
    }
}

/// The display rules of the call screen under load.
final class CallDisplayLoadTests: XCTestCase {

    func testReducedAtSeriousOrCriticalAndInLowPowerMode() {
        XCTAssertEqual(CallDisplayLoad.of(thermalState: 0, lowPowerMode: false), .normal)
        XCTAssertEqual(CallDisplayLoad.of(thermalState: 1, lowPowerMode: false), .normal)
        XCTAssertEqual(CallDisplayLoad.of(thermalState: 2, lowPowerMode: false), .reduced)
        XCTAssertEqual(CallDisplayLoad.of(thermalState: 3, lowPowerMode: false), .reduced)
        XCTAssertEqual(CallDisplayLoad.of(thermalState: 0, lowPowerMode: true), .reduced)
    }

    func testWhatReducedMeans() {
        XCTAssertFalse(CallDisplayLoad.normal.pausesDecorativeAnimations)
        XCTAssertTrue(CallDisplayLoad.reduced.pausesDecorativeAnimations)
        XCTAssertEqual(CallDisplayLoad.normal.spectrumHz, 15)
        XCTAssertEqual(CallDisplayLoad.reduced.spectrumHz, 5)
        XCTAssertEqual(CallDisplayLoad.normal.spectrumIntervalNs, 66_666_667)
        XCTAssertEqual(CallDisplayLoad.reduced.spectrumIntervalNs, 200_000_000)
    }

    func testASurfaceIsVisibleWhileAViewShowsItAndTheScreenIsNotCovered() {
        let demand = CallDisplayDemand()
        XCTAssertFalse(demand.callScreenVisible)
        XCTAssertFalse(demand.voiceGaugesVisible)
        demand.appeared(.callScreen)
        demand.appeared(.voiceGauges)
        demand.appeared(.voiceGauges)                      // the ribbon and the security sheet
        XCTAssertTrue(demand.callScreenVisible)
        XCTAssertTrue(demand.voiceGaugesVisible)
        demand.disappeared(.voiceGauges)
        XCTAssertTrue(demand.voiceGaugesVisible, "one view still shows the gauges")
        demand.screenCovered = true                        // the phone is at the ear
        XCTAssertFalse(demand.callScreenVisible)
        XCTAssertFalse(demand.voiceGaugesVisible)
        demand.screenCovered = false
        XCTAssertTrue(demand.voiceGaugesVisible)
        demand.disappeared(.voiceGauges)
        demand.disappeared(.voiceGauges)                   // an unpaired report
        XCTAssertFalse(demand.voiceGaugesVisible)
        demand.appeared(.voiceGauges)
        XCTAssertTrue(demand.voiceGaugesVisible, "the count did not go below zero")
        demand.reset()
        XCTAssertFalse(demand.callScreenVisible)
        XCTAssertFalse(demand.voiceGaugesVisible)
    }
}
