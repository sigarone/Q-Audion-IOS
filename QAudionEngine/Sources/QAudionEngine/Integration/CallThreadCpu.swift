import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Which part of the process a thread belongs to, for the CPU split of the call resource line.
public enum CallThreadGroup: Int, CaseIterable, Sendable {
    /// The main thread.
    case main
    /// The audio input/output thread of the system audio unit.
    case audio
    /// The three named threads of the media library (signaling, worker, network). Its task queues run on unnamed
    /// dispatch threads and are not in this group.
    case media
    /// Every other thread.
    case other

    /// The group of a thread from its name and whether it is the main thread.
    public static func of(name: String, isMain: Bool) -> CallThreadGroup {
        if isMain { return .main }
        if name.contains("AURemoteIO") || name.contains("com.apple.audio") { return .audio }
        if name.contains("signaling_thread") || name.contains("worker_thread") || name.contains("network_thread") {
            return .media
        }
        return .other
    }
}

/// One thread at one instant: its system-wide id, its group and the CPU time it has used since it started.
public struct CallThreadSample: Equatable, Sendable {
    public var id: UInt64
    public var group: CallThreadGroup
    public var cpuNs: UInt64

    public init(id: UInt64, group: CallThreadGroup, cpuNs: UInt64) {
        self.id = id
        self.group = group
        self.cpuNs = cpuNs
    }
}

/// Turns successive lists of thread samples into the CPU time each group used between two lists.
///
/// The first list is only the baseline. After it, a thread that was in the previous list contributes the growth of
/// its CPU time, a thread that is new contributes all of its CPU time (it started inside the interval), and a
/// thread that ended inside the interval contributes nothing for its last stretch (its counter is gone with it).
/// Pure value type.
public struct CallThreadAccounting: Sendable {
    private var last: [UInt64: UInt64]?

    public init() {}

    /// CPU nanoseconds per group (indexed by `CallThreadGroup.rawValue`) since the previous list, or nil for the
    /// first list.
    public mutating func deltas(_ samples: [CallThreadSample]) -> [UInt64]? {
        var current: [UInt64: UInt64] = [:]
        current.reserveCapacity(samples.count)
        var out = [UInt64](repeating: 0, count: CallThreadGroup.allCases.count)
        for sample in samples {
            current[sample.id] = sample.cpuNs
            guard let previous = last else { continue }
            if let before = previous[sample.id] {
                if sample.cpuNs > before { out[sample.group.rawValue] &+= sample.cpuNs - before }
            } else {
                out[sample.group.rawValue] &+= sample.cpuNs
            }
        }
        let first = last == nil
        last = current
        return first ? nil : out
    }
}

/// Reads the threads of this process: id, name and CPU time of each. Darwin only; elsewhere there is no list.
public enum CallThreadReader {
    #if canImport(Darwin)
    private final class MainThread: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0
        var id: UInt64 {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    private static let mainThread = MainThread()

    /// Call once from the main thread (repeats are free): remembers which thread is the main one.
    public static func noteMainThread() {
        guard Thread.isMainThread else { return }
        var tid: UInt64 = 0
        guard pthread_threadid_np(nil, &tid) == 0 else { return }
        mainThread.id = tid
    }

    /// The live threads of the process, or nil when the system does not give the list.
    public static func samples() -> [CallThreadSample]? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let threads = list else { return nil }
        defer {
            let size = vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), size)
        }
        let mainId = mainThread.id

        var out: [CallThreadSample] = []
        out.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let thread = threads[index]
            defer { mach_port_deallocate(mach_task_self_, thread) }

            var identifier = thread_identifier_info()
            var identifierCount = mach_msg_type_number_t(
                MemoryLayout<thread_identifier_info>.size / MemoryLayout<natural_t>.size)
            let identified = withUnsafeMutablePointer(to: &identifier) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(identifierCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &identifierCount)
                }
            }
            guard identified == KERN_SUCCESS else { continue }

            var extended = thread_extended_info()
            var extendedCount = mach_msg_type_number_t(
                MemoryLayout<thread_extended_info>.size / MemoryLayout<natural_t>.size)
            let read = withUnsafeMutablePointer(to: &extended) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(extendedCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &extendedCount)
                }
            }
            guard read == KERN_SUCCESS else { continue }

            let name = withUnsafeBytes(of: &extended.pth_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            let id = identifier.thread_id
            out.append(CallThreadSample(
                id: id,
                group: CallThreadGroup.of(name: name, isMain: mainId != 0 && id == mainId),
                cpuNs: extended.pth_user_time &+ extended.pth_system_time))
        }
        return out
    }

    /// The footprint of the process as the system counts it, in bytes.
    public static func footprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
    #else
    public static func noteMainThread() {}
    public static func samples() -> [CallThreadSample]? { nil }
    public static func footprintBytes() -> UInt64? { nil }
    #endif
}
