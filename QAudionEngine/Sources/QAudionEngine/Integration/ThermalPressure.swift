import Foundation

/// How much optional periodic work is held back because the device is hot or the process is using a lot of CPU.
///
/// - `none`: nothing is held back.
/// - `thinned`: the periodic checks run at most once per `ThermalGrade.thinnedFloorSeconds`.
/// - `deep`: the same, at most once per `ThermalGrade.deepFloorSeconds`.
///
/// Hard cap: a security check never goes more than `ThermalGrade.maxGapSeconds` between two runs because of this
/// thinning. The floors are chosen so that the floor plus the longest period of any thinned check (a 4 s window, a
/// 3 s tick) stays under the cap, and the gate and the governor clamp the floor to the cap.
public enum ThermalGrade: Int, Comparable, Sendable {
    case none = 0
    case thinned = 1
    case deep = 2

    public static func < (lhs: ThermalGrade, rhs: ThermalGrade) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Least time between two runs of a periodic check at the `thinned` grade.
    public static let thinnedFloorSeconds: Double = 15
    /// Least time between two runs of a periodic check at the `deep` grade.
    public static let deepFloorSeconds: Double = 20
    /// The most a security check may go without a run because of the thinning.
    public static let maxGapSeconds: Double = 30

    /// The least time between two runs of a periodic check, nil when nothing is held back.
    public var floorSeconds: Double? {
        switch self {
        case .none: return nil
        case .thinned: return min(Self.thinnedFloorSeconds, Self.maxGapSeconds)
        case .deep: return min(Self.deepFloorSeconds, Self.maxGapSeconds)
        }
    }
}

/// The decision of the grade, with no clock, no timer and no device access: the inputs are passed in.
///
/// Input: the raw thermal state (0 nominal, 1 fair, 2 serious, 3 critical) and the average CPU of the process in
/// cores (nil when it is not known).
/// - Target grade: `deep` at thermal 3, `thinned` at thermal 2, `thinned` while the CPU is high at thermal 1 or
///   more, `none` otherwise. The CPU is high once it stays at or above `cpuHighCores` for `cpuSustainSeconds`, and
///   stops being high when it falls below `cpuLowCores` (or the thermal state goes back to nominal).
/// - A higher target is taken at once.
/// - A lower target is taken only after it has been the target for `restoreHoldSeconds` without interruption, so a
///   state that hovers around a boundary does not make the grade flip.
struct ThermalGovernorLogic {
    struct Config: Equatable {
        var restoreHoldSeconds: Double = 30
        var cpuHighCores: Double = 1.5
        var cpuLowCores: Double = 1.0
        var cpuSustainSeconds: Double = 30

        static let standard = Config()
    }

    private let config: Config
    private(set) var grade: ThermalGrade = .none
    private var lowerSince: Double?
    private var cpuHighSince: Double?
    private var cpuLatched = false

    init(config: Config = .standard) {
        self.config = config
    }

    /// True while the CPU rule is what holds the grade up (diagnostics and tests).
    var cpuRuleActive: Bool { cpuLatched }

    /// Returns true when the grade changed.
    @discardableResult
    mutating func update(thermal: Int, cpuCores: Double?, now: Double) -> Bool {
        updateCpuRule(thermal: thermal, cpuCores: cpuCores, now: now)
        let target: ThermalGrade
        if thermal >= 3 {
            target = .deep
        } else if thermal == 2 || cpuLatched {
            target = .thinned
        } else {
            target = .none
        }

        if target > grade {
            grade = target
            lowerSince = nil
            return true
        }
        if target < grade {
            if let since = lowerSince {
                if now < since { lowerSince = now }
            } else {
                lowerSince = now
            }
            if let since = lowerSince, now - since >= config.restoreHoldSeconds {
                grade = target
                lowerSince = nil
                return true
            }
            return false
        }
        lowerSince = nil
        return false
    }

    /// Back to `none`, as at the start. Returns true when the grade was not `none`.
    mutating func reset() -> Bool {
        let changed = grade != .none
        grade = .none
        lowerSince = nil
        cpuHighSince = nil
        cpuLatched = false
        return changed
    }

    private mutating func updateCpuRule(thermal: Int, cpuCores: Double?, now: Double) {
        guard thermal >= 1, let cpu = cpuCores else {
            cpuHighSince = nil
            cpuLatched = false
            return
        }
        if cpu >= config.cpuHighCores {
            if cpuHighSince == nil { cpuHighSince = now }
            if let since = cpuHighSince, now - since >= config.cpuSustainSeconds { cpuLatched = true }
        } else {
            cpuHighSince = nil
            if cpu < config.cpuLowCores { cpuLatched = false }
        }
    }
}

/// Process-wide thermal and CPU pressure, read by the periodic checks of a call (`BackgroundCpuGovernor` in the
/// foreground, `ThermalThinGate`) and by the radio and the log tee.
///
/// It measures only while monitoring is on (`setMonitoring`, driven by the call state): then every
/// `sampleIntervalSeconds`, and at each thermal state notification, it reads the thermal state and the CPU time
/// of the process and feeds `ThermalGovernorLogic`. Readers only look at the result (`grade`): one locked read.
/// One line is written per change of grade. With monitoring off the grade is `none`.
///
/// Thinning is safe by design: a check that sees something suspicious (a low or uncertain score, a streak that has
/// started) calls `setSuspicious(true, source:)`; while any source is suspicious the grade reads `none`, so every
/// check runs at its full rate. The source calls `setSuspicious(false, ...)` when its result is clean again, and
/// the whole set is cleared when the monitoring stops. Thinning therefore applies only while every source is clean.
///
/// It never acts on anything by itself and never touches the audio path.
/// Thread-safe.
public final class ThermalPressureFlag: @unchecked Sendable {
    public static let shared = ThermalPressureFlag()

    public static let sampleIntervalSeconds: Double = 5
    /// Length of the window the average CPU is taken over, and the least history before it is trusted.
    static let cpuWindowSeconds: Double = 30
    static let cpuMinSpanSeconds: Double = 15

    typealias Clock = @Sendable () -> Double
    typealias CpuMeter = @Sendable () -> Double?
    typealias ThermalReader = @Sendable () -> Int
    typealias Emit = @Sendable (String) -> Void

    private let clock: Clock
    private let cpuMeter: CpuMeter
    private let thermalReader: ThermalReader
    private let emit: Emit
    private let queue = DispatchQueue(label: "qaudion.thermal-pressure", qos: .utility)

    private let lock = NSLock()
    private var logic: ThermalGovernorLogic
    private var suspicious: Set<String> = []
    private var thermalRaw = 0
    private var cpuPercent = 0
    private var samples: [(time: Double, cpu: Double)] = []
    private var observers: [UUID: @Sendable (ThermalGrade) -> Void] = [:]
    private var monitoring = false
    private var timer: DispatchSourceTimer?
    private var thermalObserver: NSObjectProtocol?

    public convenience init() {
        self.init(
            config: .standard,
            clock: { ProcessInfo.processInfo.systemUptime },
            cpuMeter: { ProcessCpu.seconds() },
            thermalReader: { ProcessInfo.processInfo.thermalState.rawValue },
            emit: { print($0) })
    }

    init(
        config: ThermalGovernorLogic.Config,
        clock: @escaping Clock,
        cpuMeter: @escaping CpuMeter,
        thermalReader: @escaping ThermalReader,
        emit: @escaping Emit
    ) {
        self.logic = ThermalGovernorLogic(config: config)
        self.clock = clock
        self.cpuMeter = cpuMeter
        self.thermalReader = thermalReader
        self.emit = emit
    }

    /// The current grade: `none` while any source is suspicious.
    public var grade: ThermalGrade {
        lock.lock(); defer { lock.unlock() }
        return effectiveLocked()
    }

    /// True while some source is suspicious (thinning is suspended).
    public var isEscalated: Bool {
        lock.lock(); defer { lock.unlock() }
        return !suspicious.isEmpty
    }

    private func effectiveLocked() -> ThermalGrade {
        suspicious.isEmpty ? logic.grade : .none
    }

    /// A check reports its state: suspicious (true) suspends the thinning for every check until all sources are clean
    /// again; clean (false) takes this source back. Idempotent.
    public func setSuspicious(_ on: Bool, source: String) {
        var handlers: [@Sendable (ThermalGrade) -> Void] = []
        var line: String?
        var newGrade = ThermalGrade.none
        lock.lock()
        let before = effectiveLocked()
        if on { suspicious.insert(source) } else { suspicious.remove(source) }
        let after = effectiveLocked()
        if before != after {
            newGrade = after
            handlers = Array(observers.values)
            line = Self.line(grade: after, thermal: thermalRaw, cpuPercent: cpuPercent, escalated: !suspicious.isEmpty)
        }
        lock.unlock()
        if let line { emit(line) }
        for handler in handlers { handler(newGrade) }
    }

    /// True while any optional periodic work is held back.
    public var isThinned: Bool { grade != .none }

    /// The raw thermal state at the last sample (0 while not monitoring).
    public var lastThermalState: Int {
        lock.lock(); defer { lock.unlock() }
        return thermalRaw
    }

    public var isMonitoring: Bool {
        lock.lock(); defer { lock.unlock() }
        return monitoring
    }

    /// Registers a handler called on every change of grade, on the sampling queue: keep it cheap and never block
    /// in it. Returns the id for `removeChangeObserver`.
    public func addChangeObserver(_ handler: @escaping @Sendable (ThermalGrade) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = handler
        lock.unlock()
        return id
    }

    public func removeChangeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    /// Starts or stops the measuring. Idempotent. Stopping puts the grade back to `none`.
    public func setMonitoring(_ on: Bool) {
        lock.lock()
        if on == monitoring { lock.unlock(); return }
        monitoring = on
        lock.unlock()
        if on { startSampling() } else { stopSampling() }
    }

    private func startSampling() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + Self.sampleIntervalSeconds, repeating: Self.sampleIntervalSeconds)
        source.setEventHandler { [weak self] in self?.sample() }
        lock.lock()
        timer = source
        lock.unlock()
        source.resume()
        #if canImport(Darwin)
        let token = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.sample() }
        }
        lock.lock()
        thermalObserver = token
        lock.unlock()
        #endif
        queue.async { [weak self] in self?.sample() }
    }

    private func stopSampling() {
        lock.lock()
        let source = timer
        timer = nil
        let token = thermalObserver
        thermalObserver = nil
        lock.unlock()
        source?.cancel()
        if let token { NotificationCenter.default.removeObserver(token) }
        queue.async { [weak self] in self?.endMeasuring() }
    }

    private func endMeasuring() {
        var handlers: [@Sendable (ThermalGrade) -> Void] = []
        var line: String?
        lock.lock()
        // A call that started again in the meantime owns the state.
        if !monitoring {
            samples.removeAll()
            cpuPercent = 0
            let before = effectiveLocked()
            _ = logic.reset()
            suspicious.removeAll()
            if before != .none {
                handlers = Array(observers.values)
                line = Self.line(grade: .none, thermal: thermalRaw, cpuPercent: 0, escalated: false)
            }
            thermalRaw = 0
        }
        lock.unlock()
        if let line { emit(line) }
        for handler in handlers { handler(.none) }
    }

    /// Reads the device now and feeds the logic.
    func sample() {
        sample(thermal: thermalReader(), cpuSeconds: cpuMeter(), now: clock())
    }

    /// One sample, with the readings passed in (tests).
    func sample(thermal: Int, cpuSeconds: Double?, now: Double) {
        var handlers: [@Sendable (ThermalGrade) -> Void] = []
        var line: String?
        var newGrade = ThermalGrade.none
        lock.lock()
        thermalRaw = thermal
        let cores = averageCoresLocked(cpuSeconds: cpuSeconds, now: now)
        let before = effectiveLocked()
        logic.update(thermal: thermal, cpuCores: cores, now: now)
        let after = effectiveLocked()
        if before != after {
            newGrade = after
            handlers = Array(observers.values)
            line = Self.line(grade: after, thermal: thermal, cpuPercent: cpuPercent, escalated: !suspicious.isEmpty)
        }
        lock.unlock()
        if let line { emit(line) }
        for handler in handlers { handler(newGrade) }
    }

    private func averageCoresLocked(cpuSeconds: Double?, now: Double) -> Double? {
        guard let cpu = cpuSeconds else {
            samples.removeAll()
            return nil
        }
        if let last = samples.last, now < last.time { samples.removeAll() }
        samples.append((time: now, cpu: cpu))
        while samples.count >= 2 && samples[1].time <= now - Self.cpuWindowSeconds {
            samples.removeFirst()
        }
        guard let oldest = samples.first, now - oldest.time >= Self.cpuMinSpanSeconds else { return nil }
        let average = max(0, (cpu - oldest.cpu) / (now - oldest.time))
        cpuPercent = Int(min(9999, (average * 100).rounded()))
        return average
    }

    /// "[Thermal] gov=1 therm=2 cpu=204 esc=0". Whole numbers only; `esc` is 1 while a check is suspicious.
    static func line(grade: ThermalGrade, thermal: Int, cpuPercent: Int, escalated: Bool = false) -> String {
        "[Thermal] gov=\(grade.rawValue) therm=\(min(3, max(0, thermal))) cpu=\(min(9999, max(0, cpuPercent)))"
            + " esc=\(escalated ? 1 : 0)"
    }
}

/// Lets a periodic check through at most once per floor while `ThermalPressureFlag` holds work back; lets every
/// check through otherwise. A held check is skipped whole (nothing is computed and the caller keeps its last
/// result), the same contract as `BackgroundCpuGovernor`. One gate per check. Thread-safe.
final class ThermalThinGate: @unchecked Sendable {
    typealias Clock = @Sendable () -> Double

    let pressure: ThermalPressureFlag
    private let clock: Clock
    private let lock = NSLock()
    private var lastRunAt: Double?

    init(pressure: ThermalPressureFlag = .shared, clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime }) {
        self.pressure = pressure
        self.clock = clock
    }

    func allow() -> Bool {
        let grade = pressure.grade
        lock.lock(); defer { lock.unlock() }
        guard let floor = grade.floorSeconds else {
            lastRunAt = nil
            return true
        }
        let now = clock()
        if let last = lastRunAt, now >= last, now - last < floor { return false }
        lastRunAt = now
        return true
    }
}
