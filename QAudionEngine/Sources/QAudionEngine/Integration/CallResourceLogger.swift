import Foundation

/// Numeric diagnostics of a call, one short line at a time. Keys and numbers only, built from words the phone-log
/// shipper already admits (`scripts/ship-ios-logs.py`; `scripts/test_ship_ios_display_vocab.py` pins these exact
/// shapes: keep both in sync).
///
/// During the call, `line`:
/// "[Call] cpu=42 st=0 lock=0 therm=0 low=0 gov=0 mem=412 main=18 aud=9 ort=22 rtc=6 g1=640 g2=210 own=380 vce=120 lines=410 stats=45 ui=1"
/// - `cpu`: process CPU over the last interval, as a percentage of ONE core (it can pass 100 on a multi-threaded
///   process), whole number, capped at 9999.
/// - `st`: raw application state (0 active, 1 inactive, 2 background).
/// - `lock`: 1 when protected data is not available, 0 when it is.
/// - `therm`: raw thermal state (0 nominal, 1 fair, 2 serious, 3 critical).
/// - `low`: 1 when Low Power Mode is on.
/// - `gov`: grade of the thermal governor (0 none, 1 thinned, 2 deep).
///
/// The rest is the `Usage` of the interval, present when the logger has a usage source:
/// - `mem`: footprint of the process in MB, at the moment of the line.
/// - `main`, `aud`, `rtc`: CPU of the main thread, of the audio input/output thread and of the three named
///   threads of the media library, each as a percentage of one core (`CallThreadGroup`).
/// - `ort`: CPU of the threads that ran model code, same unit (`CallWorkMeter.Snapshot.modelCpuMs`).
/// - `g1`: milliseconds the received-speech check spent on its windows (speech gate and model run);
///   `g2`: the part of it spent in the speech gate; `own`: milliseconds of microphone-window embeddings;
///   `vce`: milliseconds of the contact-voice engine's models.
/// - `lines`: lines read from the process's own stdout and stderr; `stats`: statistics reports requested from the
///   peer connection.
/// - `ui`: 1 while the call screen is on screen.
/// A value that could not be read is left out.
///
/// The memory line, `memLine`: "[Call] mem=412 peak=640 at=start" at the start of the call, "at=models" at the first
/// tick (the models of the call are loaded by then) and "at=end" at its end; `peak` is the largest footprint any
/// line of this call has read.
///
/// When the user answers an incoming call, `answerLine`: "[Call] answer st=0 lock=0" (`st` and `lock` as above).
public enum CallResourceLine {
    /// What the app layer reads from the device (UIKit and ProcessInfo). Plain values, so the engine does not
    /// depend on UIKit and a test can use any combination.
    public struct Device: Equatable, Sendable {
        public var applicationState: Int
        /// True when protected data is not available.
        public var locked: Bool
        public var thermalState: Int
        public var lowPowerMode: Bool
        /// `ThermalGrade.rawValue` of the pressure flag.
        public var governor: Int
        /// True while the call screen is on screen.
        public var callScreenVisible: Bool

        public init(
            applicationState: Int, locked: Bool, thermalState: Int, lowPowerMode: Bool, governor: Int = 0,
            callScreenVisible: Bool = false
        ) {
            self.applicationState = applicationState
            self.locked = locked
            self.thermalState = thermalState
            self.lowPowerMode = lowPowerMode
            self.governor = governor
            self.callScreenVisible = callScreenVisible
        }
    }

    /// The line printed once when an incoming call is answered.
    public static func answerLine(applicationState: Int, locked: Bool) -> String {
        "[Call] answer st=\(applicationState) lock=\(locked ? 1 : 0)"
    }

    /// What one interval used, beyond the process total. Percentages are of one core; nil = not readable.
    public struct Usage: Equatable, Sendable {
        public var memMB: Int?
        public var mainPercent: Int?
        public var audioPercent: Int?
        public var mediaPercent: Int?
        public var modelPercent: Int = 0
        public var work = CallWorkMeter.Snapshot()

        public init() {}
    }

    static func line(cpuPercent: Int, device: Device, usage: Usage? = nil) -> String {
        var out = "[Call] cpu=\(min(9999, max(0, cpuPercent))) st=\(device.applicationState) lock=\(device.locked ? 1 : 0)"
            + " therm=\(device.thermalState) low=\(device.lowPowerMode ? 1 : 0) gov=\(min(2, max(0, device.governor)))"
        guard let usage else { return out }
        func field(_ key: String, _ value: Int?, cap: Int) {
            guard let value else { return }
            out += " \(key)=\(min(cap, max(0, value)))"
        }
        field("mem", usage.memMB, cap: 99_999)
        field("main", usage.mainPercent, cap: 9999)
        field("aud", usage.audioPercent, cap: 9999)
        field("ort", usage.modelPercent, cap: 9999)
        field("rtc", usage.mediaPercent, cap: 9999)
        field("g1", usage.work.ms(.speechCheck), cap: 99_999)
        field("g2", usage.work.ms(.speechGate), cap: 99_999)
        field("own", usage.work.ms(.owner), cap: 99_999)
        field("vce", usage.work.ms(.voice), cap: 99_999)
        field("lines", usage.work.value(.outputLines), cap: 99_999)
        field("stats", usage.work.value(.statsRequests), cap: 9999)
        out += " ui=\(device.callScreenVisible ? 1 : 0)"
        return out
    }

    /// Where in the call a memory line is written.
    public enum MemoryPoint: String, Sendable {
        case start
        case models
        case end
    }

    /// "[Call] mem=412 peak=640 at=start".
    static func memLine(memMB: Int, peakMB: Int, at point: MemoryPoint) -> String {
        "[Call] mem=\(min(99_999, max(0, memMB))) peak=\(min(99_999, max(0, peakMB))) at=\(point.rawValue)"
    }

    /// Nanoseconds of CPU over `wallSeconds`, as a whole percentage of one core.
    static func percent(cpuNs: UInt64, wallSeconds: Double) -> Int {
        percent(cpuSeconds: Double(cpuNs) / 1_000_000_000, wallSeconds: wallSeconds)
    }

    /// CPU seconds used over `wallSeconds` of wall clock, as a whole percentage of one core. An empty or negative
    /// interval, or a negative CPU delta, gives 0.
    static func percent(cpuSeconds: Double, wallSeconds: Double) -> Int {
        guard wallSeconds > 0, cpuSeconds > 0 else { return 0 }
        let value = (cpuSeconds / wallSeconds * 100).rounded()
        return value.isFinite ? Int(min(9999, max(0, value))) : 0
    }
}

/// Logs `CallResourceLine` while a call is active: once when the call becomes active, then every
/// `intervalSeconds`, and once more when it ends. Diagnostic only: it reads and prints, it never acts, and it
/// does not depend on the app state (the app state is one of the values it reports).
///
/// One timer per call. `update(callActive:)` is idempotent: it starts the timer on the first `true` and stops it on
/// the first `false`, so the caller can pass the call state on every transition without tracking anything. A tick
/// whose device reading was still on its way when the call ended is dropped, so a tick is never logged after the
/// final line, and a new call never inherits the old one's timer or baseline.
///
/// CPU: `getrusage` (the same meter as `BackgroundCpuGovernor`, `ProcessCpu`) read at the tick, divided by the
/// wall time since the previous sample; the first sample of a call is measured from the start of the call. The
/// opening line has an empty interval behind it, so its `cpu` is 0 by construction; it is there for the other
/// four values.
///
/// The device values come from `readDevice`, which the app layer implements. It is asked on the timer's queue
/// and delivers its answer when it has it: UIKit's `applicationState` and `isProtectedDataAvailable` must be read
/// on the main thread, so the app hops there asynchronously (never `DispatchQueue.main.sync`, which deadlocks when
/// already on main).
///
/// Thread-safe.
public final class CallResourceLogger: @unchecked Sendable {
    public static let intervalSeconds: Double = 15

    /// Asked for the device values. Calls `deliver` once, from any thread, now or later.
    public typealias DeviceReader = @Sendable (_ deliver: @escaping @Sendable (CallResourceLine.Device) -> Void) -> Void

    typealias Clock = @Sendable () -> Double
    typealias CpuMeter = @Sendable () -> Double?
    typealias Emit = @Sendable (String) -> Void

    /// Where the usage of an interval is read from. Each closure is called on the logger's lock, once per line.
    struct UsageSource: Sendable {
        /// Footprint of the process in bytes.
        var footprintBytes: @Sendable () -> UInt64?
        /// The live threads of the process.
        var threads: @Sendable () -> [CallThreadSample]?
        /// The work counters since the previous call, cleared.
        var drainWork: @Sendable () -> CallWorkMeter.Snapshot

        /// The process itself.
        static let live = UsageSource(
            footprintBytes: { CallThreadReader.footprintBytes() },
            threads: { CallThreadReader.samples() },
            drainWork: { CallWorkMeter.shared.drain() })
    }

    private let intervalSeconds: Double
    private let queue: DispatchQueue
    private let clock: Clock
    private let cpuSeconds: CpuMeter
    private let arm: BackgroundAwareTimer.Arm
    private let readDevice: DeviceReader
    private let emit: Emit
    private let usageSource: UsageSource?

    private let lock = NSLock()
    private var running = false
    /// Bumped at every start and stop, so a tick belongs to exactly one call.
    private var epoch = 0
    private var cancelTimer: (() -> Void)?
    private var lastTime = 0.0
    private var lastCpu: Double?
    private var threadAccounting = CallThreadAccounting()
    private var peakMemMB = 0
    private var modelsLineDue = false

    /// The production logger: every 15 s, printed through the stdout tee.
    public convenience init(readDevice: @escaping DeviceReader) {
        self.init(
            intervalSeconds: CallResourceLogger.intervalSeconds,
            queue: DispatchQueue(label: "qaudion.call-resource", qos: .utility),
            clock: BackgroundCpuGovernor.uptimeSeconds,
            cpuSeconds: { ProcessCpu.seconds() },
            arm: BackgroundAwareTimer.dispatchArm,
            readDevice: readDevice,
            emit: { print($0) },
            usage: .live)
    }

    init(
        intervalSeconds: Double,
        queue: DispatchQueue,
        clock: @escaping Clock,
        cpuSeconds: @escaping CpuMeter,
        arm: @escaping BackgroundAwareTimer.Arm,
        readDevice: @escaping DeviceReader,
        emit: @escaping Emit,
        usage: UsageSource? = nil
    ) {
        self.intervalSeconds = intervalSeconds
        self.queue = queue
        self.clock = clock
        self.cpuSeconds = cpuSeconds
        self.arm = arm
        self.readDevice = readDevice
        self.emit = emit
        self.usageSource = usage
    }

    /// True while a call's timer is armed.
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    /// Starts logging on the first `true`, stops (with a final line) on the first `false`. Repeats do nothing.
    public func update(callActive: Bool) {
        if callActive { start() } else { stop() }
    }

    func start() {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        epoch += 1
        let mine = epoch
        lastTime = clock()
        lastCpu = cpuSeconds()
        // The counters of whatever ran before this call are not this call's: both baselines start here.
        threadAccounting = CallThreadAccounting()
        peakMemMB = 0
        modelsLineDue = usageSource != nil
        let usage = takeUsageLocked(wallSeconds: 0)
        let memory = memoryLineLocked(usage, at: .start)
        cancelTimer = arm(queue, intervalSeconds, intervalSeconds) { [weak self] in self?.tick(epoch: mine) }
        lock.unlock()
        if let memory { emit(memory) }
        report(cpuPercent: 0, usage: usage, onlyIfEpoch: nil)
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        epoch += 1
        let cancel = cancelTimer
        cancelTimer = nil
        let sample = takeSampleLocked()
        let memory = memoryLineLocked(sample.usage, at: .end)
        lock.unlock()
        cancel?()
        report(cpuPercent: sample.cpu, usage: sample.usage, onlyIfEpoch: nil)
        if let memory { emit(memory) }
    }

    private func tick(epoch mine: Int) {
        lock.lock()
        guard running, epoch == mine else { lock.unlock(); return }
        let sample = takeSampleLocked()
        var memory: String?
        if modelsLineDue {
            modelsLineDue = false
            memory = memoryLineLocked(sample.usage, at: .models)
        }
        lock.unlock()
        report(cpuPercent: sample.cpu, usage: sample.usage, onlyIfEpoch: mine)
        if let memory { emit(memory) }
    }

    /// CPU over the time since the previous sample (or the start of the call), the usage of the same interval,
    /// and the new baseline. `lock` held.
    private func takeSampleLocked() -> (cpu: Int, usage: CallResourceLine.Usage?) {
        let now = clock()
        let reading = cpuSeconds()
        let wall = now - lastTime
        defer { lastTime = now; lastCpu = reading }
        let usage = takeUsageLocked(wallSeconds: wall)
        guard let cpu = reading, let previous = lastCpu else { return (0, usage) }
        return (CallResourceLine.percent(cpuSeconds: cpu - previous, wallSeconds: wall), usage)
    }

    /// The usage since the previous line. With an empty interval (the opening line) the counters are only cleared
    /// and the thread baseline taken: the line then carries the memory and zeros. `lock` held.
    private func takeUsageLocked(wallSeconds: Double) -> CallResourceLine.Usage? {
        guard let source = usageSource else { return nil }
        var usage = CallResourceLine.Usage()
        if let bytes = source.footprintBytes() {
            let mb = Int(min(bytes / 1_048_576, 99_999))
            usage.memMB = mb
            peakMemMB = max(peakMemMB, mb)
        }
        let work = source.drainWork()
        let groups = source.threads().flatMap { threadAccounting.deltas($0) }
        guard wallSeconds > 0 else { return usage }
        usage.work = work
        usage.modelPercent = CallResourceLine.percent(
            cpuSeconds: Double(work.modelCpuMs) / 1000, wallSeconds: wallSeconds)
        if let groups {
            usage.mainPercent = CallResourceLine.percent(cpuNs: groups[CallThreadGroup.main.rawValue], wallSeconds: wallSeconds)
            usage.audioPercent = CallResourceLine.percent(cpuNs: groups[CallThreadGroup.audio.rawValue], wallSeconds: wallSeconds)
            usage.mediaPercent = CallResourceLine.percent(cpuNs: groups[CallThreadGroup.media.rawValue], wallSeconds: wallSeconds)
        }
        return usage
    }

    /// The memory line for `point`, or nil without a usage source or a readable footprint. `lock` held.
    private func memoryLineLocked(_ usage: CallResourceLine.Usage?, at point: CallResourceLine.MemoryPoint) -> String? {
        guard let mb = usage?.memMB else { return nil }
        return CallResourceLine.memLine(memMB: mb, peakMB: peakMemMB, at: point)
    }

    private func isCurrent(_ mine: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && epoch == mine
    }

    /// Asks for the device values and prints the line when they arrive. A tick (`onlyIfEpoch` set) that arrives
    /// after its call ended prints nothing; the opening and closing lines always print.
    private func report(cpuPercent: Int, usage: CallResourceLine.Usage?, onlyIfEpoch expected: Int?) {
        let emit = self.emit
        readDevice { [weak self] device in
            if let expected {
                guard let self, self.isCurrent(expected) else { return }
            }
            emit(CallResourceLine.line(cpuPercent: cpuPercent, device: device, usage: usage))
        }
    }
}
