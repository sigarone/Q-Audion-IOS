import Foundation

/// Counters of the work done during a call, read and cleared once per `CallResourceLine` interval.
///
/// The components report from their own threads: the time a model run took (`addBusy`) and plain counts (`count`).
/// `drain()` returns what accumulated since the previous drain. Nothing here reads a clock: the reporter passes
/// the duration it measured.
public final class CallWorkMeter: @unchecked Sendable {
    public static let shared = CallWorkMeter()

    public enum Busy: Int, CaseIterable, Sendable {
        /// Inference of the received-speech check.
        case speechCheck
        /// Speech gate of the received-speech check.
        case speechGate
        /// Embedding of the local microphone windows.
        case owner
        /// Models of the contact-voice engine (embedding and speech chunks).
        case voice
    }

    public enum Count: Int, CaseIterable, Sendable {
        /// Lines read from the process's own stdout and stderr.
        case outputLines
        /// Statistics reports requested from the peer connection.
        case statsRequests
    }

    public struct Snapshot: Equatable, Sendable {
        public var busyMs: [Int]
        public var counts: [Int]
        /// CPU time of the threads that ran model code, measured on the calling thread around each run. The
        /// extra threads of a model session with more than one thread are not in it.
        public var modelCpuMs = 0

        public init() {
            busyMs = [Int](repeating: 0, count: Busy.allCases.count)
            counts = [Int](repeating: 0, count: Count.allCases.count)
        }

        public func ms(_ kind: Busy) -> Int { busyMs[kind.rawValue] }
        public func value(_ kind: Count) -> Int { counts[kind.rawValue] }
    }

    private let lock = NSLock()
    private var busyNs = [UInt64](repeating: 0, count: Busy.allCases.count)
    private var counts = [Int](repeating: 0, count: Count.allCases.count)
    private var modelCpuNs: UInt64 = 0

    public init() {}

    /// CPU time the calling thread has used so far, in nanoseconds (0 where the clock is not available).
    public static func threadCpuNs() -> UInt64 {
        var ts = timespec()
        guard clock_gettime(CLOCK_THREAD_CPUTIME_ID, &ts) == 0 else { return 0 }
        return UInt64(max(0, ts.tv_sec)) &* 1_000_000_000 &+ UInt64(max(0, ts.tv_nsec))
    }

    /// CPU time the calling thread spent in a model run.
    public func addModelCpu(ns: UInt64) {
        lock.lock()
        modelCpuNs &+= ns
        lock.unlock()
    }

    public func addBusy(_ kind: Busy, ns: UInt64) {
        lock.lock()
        busyNs[kind.rawValue] &+= ns
        lock.unlock()
    }

    public func count(_ kind: Count, _ n: Int = 1) {
        guard n > 0 else { return }
        lock.lock()
        counts[kind.rawValue] &+= n
        lock.unlock()
    }

    /// What accumulated since the previous call, and a clean slate. Busy time is rounded down to whole milliseconds;
    /// the remainder below a millisecond stays for the next interval.
    public func drain() -> Snapshot {
        var out = Snapshot()
        lock.lock()
        for kind in Busy.allCases {
            let ms = busyNs[kind.rawValue] / 1_000_000
            out.busyMs[kind.rawValue] = Int(min(ms, UInt64(Int32.max)))
            busyNs[kind.rawValue] -= ms * 1_000_000
        }
        out.counts = counts
        counts = [Int](repeating: 0, count: Count.allCases.count)
        let cpuMs = modelCpuNs / 1_000_000
        out.modelCpuMs = Int(min(cpuMs, UInt64(Int32.max)))
        modelCpuNs -= cpuMs * 1_000_000
        lock.unlock()
        return out
    }

    /// Runs `work` and reports its wall time under `kind`, and (unless `countCpu` is false, for work that runs
    /// inside another measured run) the CPU time of the calling thread as model CPU.
    @discardableResult
    public func measure<T>(_ kind: Busy, countCpu: Bool = true, _ work: () throws -> T) rethrows -> T {
        let started = DispatchTime.now().uptimeNanoseconds
        let cpuStarted = countCpu ? Self.threadCpuNs() : 0
        defer {
            addBusy(kind, ns: DispatchTime.now().uptimeNanoseconds &- started)
            if countCpu {
                let cpuNow = Self.threadCpuNs()
                if cpuNow > cpuStarted { addModelCpu(ns: cpuNow - cpuStarted) }
            }
        }
        return try work()
    }
}
