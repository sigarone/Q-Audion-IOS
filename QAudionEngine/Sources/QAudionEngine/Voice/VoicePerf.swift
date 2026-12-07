import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS)
import UIKit
#endif

/// The cost of the contact-voice check on the phone, for one call: the time of each speaker-model inference and of each speech
/// model chunk, the memory footprint, the battery and the thermal state. It is read from the wrappers below, which sit between the
/// engine and its two models, so the engine itself (a deterministic state machine pinned by the reference vectors) never reads a clock
/// or a device value. Written as one `QA-VOICE v=1 ev=perf` line at the end of the call, with the other per-call lines. The line has numbers and fixed words only: no contact, number, address or id.
final class VoicePerfProbe: @unchecked Sendable {
    /// Samples kept per model; a call longer than that stops adding to the percentiles (the count goes on).
    private static let maxSamples = 200_000

    private let lock = NSLock()
    private var embedMs: [Int32] = []
    private var vadUs: [Int32] = []
    private var vadCount = 0
    private var footprintPeakBytes: UInt64 = 0
    private var thermalStart = 0
    private var batteryStart = -1
    private var batteryLatest = -1
    private var ticks = 0

    init() {
        thermalStart = ProcessInfo.processInfo.thermalState.rawValue
        refreshBattery(enable: true)
        noteFootprint()
    }

    /// Reads the battery on the main thread and stores the value when it arrives; never waits for it. The first value is the start
    /// of the call, the last one the end.
    func refreshBattery(enable: Bool = false) {
        #if os(iOS)
        DispatchQueue.main.async { [weak self] in
            let value = Self.batteryPercentOnMain(enable: enable)
            self?.storeBattery(value)
        }
        #endif
    }

    /// One poll tick of the call: the battery is read again every tenth one.
    func tick() {
        lock.lock()
        ticks += 1
        let due = ticks % 10 == 0
        lock.unlock()
        if due { refreshBattery() }
    }

    private func storeBattery(_ value: Int) {
        lock.lock()
        if batteryStart < 0 { batteryStart = value }
        batteryLatest = value
        lock.unlock()
    }

    func noteEmbed(costNs: Int64) {
        lock.lock()
        if embedMs.count < Self.maxSamples { embedMs.append(Int32(clamping: max(0, costNs / 1_000_000))) }
        lock.unlock()
        noteFootprint()
    }

    func noteVad(costNs: Int64) {
        lock.lock()
        vadCount += 1
        if vadUs.count < Self.maxSamples { vadUs.append(Int32(clamping: max(0, costNs / 1000))) }
        let sample = vadCount % 64 == 1
        lock.unlock()
        if sample { noteFootprint() }
    }

    func noteFootprint() {
        guard let bytes = Self.physFootprint() else { return }
        lock.lock()
        footprintPeakBytes = max(footprintPeakBytes, bytes)
        lock.unlock()
    }

    /// The `perf` line: `nw` windows embedded (embedding time in ms: p50, p95, max), `vn` speech-model chunks (time in us: p50, p95,
    /// max), the peak footprint in MB, the battery level at the start and the end in percent ("-" when unknown), the thermal state at
    /// the start and the end (0 nominal, 1 fair, 2 serious, 3 critical), the quality-of-service class of the queue the work ran on,
    /// and the hardware model.
    func line(call: String, qos: String) -> String {
        noteFootprint()
        lock.lock()
        let batteryEnd = batteryLatest
        let e = embedMs.sorted()
        let v = vadUs.sorted()
        let nChunks = vadCount
        let peak = footprintPeakBytes
        lock.unlock()
        func pct(_ a: [Int32], _ q: Double) -> Int32 {
            a.isEmpty ? 0 : min(a[Int((q * Double(a.count - 1)).rounded(.down))], 999_999)
        }
        func battery(_ p: Int) -> String { p < 0 ? "-" : String(min(p, 100)) }
        let mb = min(Int(peak / 1_048_576), 99_999)
        return "QA-VOICE v=1 ev=perf call=\(call) nw=\(min(e.count, 9999)) emb50=\(pct(e, 0.5)) emb95=\(pct(e, 0.95)) embmax=\(min(e.last ?? 0, 999_999)) "
            + "vn=\(min(nChunks, 999_999)) vad50=\(pct(v, 0.5)) vad95=\(pct(v, 0.95)) vadmax=\(min(v.last ?? 0, 999_999)) mem=\(mb) "
            + "bat0=\(battery(batteryStart)) bat1=\(battery(batteryEnd)) th0=\(min(thermalStart, 3)) "
            + "th1=\(min(ProcessInfo.processInfo.thermalState.rawValue, 3)) qos=\(qos) dev=\(Self.deviceModel())"
    }

    // MARK: device values

    /// Resident footprint of the process as the system counts it (`phys_footprint`), in bytes.
    static func physFootprint() -> UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
        #else
        return nil
        #endif
    }

    #if os(iOS)
    /// The battery level in percent, or -1 when the system does not tell. Main thread only. `enable` switches the monitoring on
    /// first (UIKit gives no level without it).
    private static func batteryPercentOnMain(enable: Bool) -> Int {
        let device = UIDevice.current
        if enable && !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel
        return level < 0 ? -1 : Int((level * 100).rounded())
    }
    #endif

    /// The hardware identifier of the device (for example `iPhone12,1`); on a simulator the identifier it stands for.
    static func deviceModel() -> String {
        var name = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
        #if canImport(Darwin)
        if name.isEmpty {
            var system = utsname()
            uname(&system)
            name = withUnsafeBytes(of: &system.machine) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
        #endif
        let allowed = name.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ",") }
        return allowed.isEmpty ? "unk" : String(allowed.prefix(20))
    }

    /// The quality-of-service class of the calling thread, as the word the line uses.
    static func currentQosName() -> String {
        #if canImport(Darwin)
        switch qos_class_self() {
        case QOS_CLASS_USER_INTERACTIVE: return "ui"
        case QOS_CLASS_USER_INITIATED: return "init"
        case QOS_CLASS_DEFAULT: return "dflt"
        case QOS_CLASS_UTILITY: return "util"
        case QOS_CLASS_BACKGROUND: return "bg"
        default: return "unsp"
        }
        #else
        return "unsp"
        #endif
    }
}

/// The speaker model with its time and footprint recorded.
final class VoicePerfEmbedder: VoiceWindowEmbedder {
    private let inner: VoiceWindowEmbedder
    private let probe: VoicePerfProbe

    init(_ inner: VoiceWindowEmbedder, probe: VoicePerfProbe) {
        self.inner = inner
        self.probe = probe
    }

    func embed(window: VoiceWindowResult) throws -> VoiceEmbedding? {
        let result = try inner.embed(window: window)
        if let result {
            probe.noteEmbed(costNs: result.costNs)
            // One thread runs the model, so its CPU time is the time of the run.
            CallWorkMeter.shared.addBusy(.voice, ns: UInt64(max(0, result.costNs)))
            CallWorkMeter.shared.addModelCpu(ns: UInt64(max(0, result.costNs)))
        }
        return result
    }
}

/// The speech model with the time of each chunk recorded.
final class VoicePerfVad: TimedVadModel {
    private let inner: TimedVadModel
    private let probe: VoicePerfProbe

    init(_ inner: TimedVadModel, probe: VoicePerfProbe) {
        self.inner = inner
        self.probe = probe
    }

    var lastCostNs: Int64 { inner.lastCostNs }

    func reset() { inner.reset() }

    func step(_ chunk: [Float]) throws -> Float {
        let p = try inner.step(chunk)
        probe.noteVad(costNs: inner.lastCostNs)
        CallWorkMeter.shared.addBusy(.voice, ns: UInt64(max(0, inner.lastCostNs)))
        CallWorkMeter.shared.addModelCpu(ns: UInt64(max(0, inner.lastCostNs)))
        return p
    }
}
