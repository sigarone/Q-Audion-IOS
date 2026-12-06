import Foundation

/// One callback of the capture tap as the ring saw it.
struct VoiceTxBlock: Equatable {
    /// The clock at the callback: the time of the position just after the last sample of the block.
    var tNs: Int64
    var count: Int
    /// Samples before this block were refused (the ring was full or busy): the stream is cut here.
    var gapBefore: Bool
}

/// What the worker takes out of the ring: the blocks in order and their samples, back to back.
struct VoiceTxDrain {
    var blocks: [VoiceTxBlock]
    var samples: [Int16]
}

/// The producer side of the local-signal tap: it sits in the capture post-processing callback, copies the samples of the buffer
/// that the callback already converted (mono 16-bit little-endian at 48 kHz) into a ring that is allocated once, and stamps the
/// callback with the same clock as the RX tap. On the callback thread it does a copy and nothing else: no allocation, no wait.
/// When the consumer holds the ring at that moment, or the ring is full, the block is refused and the next accepted block says so.
///
/// The consumer is the voice worker: `drain` takes everything that is in the ring.
final class VoiceTxTap: @unchecked Sendable {
    static let rateHz = 48_000

    private let sampleCapacity: Int
    private let blockCapacity: Int
    private let clock: () -> Int64
    private let samples: UnsafeMutablePointer<Int16>
    private let times: UnsafeMutablePointer<Int64>
    private let counts: UnsafeMutablePointer<Int32>
    private let gaps: UnsafeMutablePointer<Bool>

    private let lock = NSLock()
    // Guarded by `lock`.
    private var usedSamples = 0
    private var usedBlocks = 0
    private var stopped = false
    private var refusedTotal = 0

    // Touched only by the callback thread.
    private var gapPending = false
    private var refusedPending = 0

    /// `seconds` of audio fit in the ring (about 100 blocks a second are expected).
    init(seconds: Int = 2, clock: @escaping () -> Int64 = VoiceClock.nowNs) {
        sampleCapacity = max(1, seconds) * Self.rateHz
        blockCapacity = max(1, seconds) * 512
        self.clock = clock
        samples = UnsafeMutablePointer<Int16>.allocate(capacity: sampleCapacity)
        times = UnsafeMutablePointer<Int64>.allocate(capacity: blockCapacity)
        counts = UnsafeMutablePointer<Int32>.allocate(capacity: blockCapacity)
        gaps = UnsafeMutablePointer<Bool>.allocate(capacity: blockCapacity)
    }

    deinit {
        samples.deallocate()
        times.deallocate()
        counts.deallocate()
        gaps.deallocate()
    }

    /// After this the tap ignores every buffer (the call ended); what is in the ring can still be drained.
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// Blocks refused since the start, as far as the accepted ones have reported (read from any thread).
    var refusedBlocks: Int {
        lock.lock()
        defer { lock.unlock() }
        return refusedTotal
    }

    /// One callback: little-endian 16-bit mono samples at `rateHz`. Called on the audio-processing thread.
    func ingest(littleEndian data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            put(base, count: raw.count / MemoryLayout<Int16>.size)
        }
    }

    /// The same for samples that are already 16-bit integers (and for the tests).
    func ingest(samples input: UnsafeBufferPointer<Int16>) {
        guard let base = input.baseAddress else { return }
        put(UnsafeRawPointer(base), count: input.count)
    }

    private func put(_ source: UnsafeRawPointer, count n: Int) {
        guard n > 0 else { return }
        let now = clock()
        guard lock.try() else {
            gapPending = true
            refusedPending += 1
            return
        }
        defer { lock.unlock() }
        if stopped { return }
        guard usedBlocks < blockCapacity, usedSamples + n <= sampleCapacity else {
            gapPending = true
            refusedPending += 1
            return
        }
        memcpy(samples + usedSamples, source, n * MemoryLayout<Int16>.size)
        times[usedBlocks] = now
        counts[usedBlocks] = Int32(truncatingIfNeeded: n)
        gaps[usedBlocks] = gapPending
        usedSamples += n
        usedBlocks += 1
        refusedTotal += refusedPending
        gapPending = false
        refusedPending = 0
    }

    /// Everything that is in the ring, in order; the ring is empty after it. Called on the worker.
    func drain() -> VoiceTxDrain {
        lock.lock()
        defer { lock.unlock() }
        var blocks: [VoiceTxBlock] = []
        blocks.reserveCapacity(usedBlocks)
        for i in 0..<usedBlocks {
            blocks.append(VoiceTxBlock(tNs: times[i], count: Int(counts[i]), gapBefore: gaps[i]))
        }
        let pcm = Array(UnsafeBufferPointer(start: samples, count: usedSamples))
        usedSamples = 0
        usedBlocks = 0
        return VoiceTxDrain(blocks: blocks, samples: pcm)
    }

    /// Samples that wait in the ring.
    var pendingSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return usedSamples
    }
}

/// Runs a speech detector of its own over the local signal that the ring delivers and gives back decided frames. The samples are
/// cut into the same 512-sample chunks at 16 kHz as the RX stream (`VoiceChunker`, so the same resampler and the same timing).
/// Not thread safe: the voice worker calls it.
final class VoiceTxAnalyzer {
    /// A block that starts this far from the end of the one before it cuts the stream.
    static let contiguityNs: Int64 = 30_000_000

    private let chunker: VoiceChunker
    private let vad: VoiceVadModel
    private let builder = VoiceTxFrameBuilder()
    private let rateHz: Int
    private var previousEndNs: Int64?
    private var started = false
    private(set) var failed = false
    private(set) var windowCount = 0

    /// Called with the time that each detector step took, in ns.
    var onStepCost: ((Int64) -> Void)?
    private let costOf: (() -> Int64)?

    /// Nil when the resampler has no filter for `rateHz`.
    init?(constants: VoiceConstants, vad: TimedVadModel, rateHz: Int = VoiceTxTap.rateHz) {
        let chunker = VoiceChunker(constants: constants)
        guard chunker.startTapSegment(rateHz: rateHz) else { return nil }
        self.chunker = chunker
        self.vad = vad
        self.rateHz = rateHz
        self.costOf = { vad.lastCostNs }
    }

    var decidedFrames: Int { builder.decidedCount }
    var activeFrames: Int { builder.activeCount }

    func addMute(tNs: Int64, muted: Bool) {
        builder.addMute(tNs: tNs, muted: muted)
    }

    /// Consumes what `drain` returned; returns the frames that it closed.
    func process(_ drain: VoiceTxDrain) -> [VoiceTxFrame] {
        if failed { return [] }
        var out: [VoiceTxFrame] = []
        var offset = 0
        for block in drain.blocks {
            let end = offset + block.count
            guard end <= drain.samples.count else { break }
            let startNs = block.tNs - Int64(block.count) * 1_000_000_000 / Int64(rateHz)
            var cut = block.gapBefore
            if let previous = previousEndNs, abs(startNs - previous) > Self.contiguityNs {
                cut = true
            }
            if cut && started {
                out += restart()
            }
            previousEndNs = block.tNs
            started = true
            chunker.registerBlock(count: block.count, tNs: block.tNs)
            for i in offset..<end {
                guard let chunk = chunker.push(drain.samples[i]) else { continue }
                let p: Float
                do {
                    p = try vad.step(chunk.samples)
                } catch {
                    return fail(into: out)
                }
                if !p.isFinite {
                    return fail(into: out)
                }
                windowCount += 1
                if let cost = costOf?() {
                    onStepCost?(cost)
                }
                out += builder.push(VoiceTxWindow(
                    t0Ns: chunk.t0Ns, t1Ns: chunk.t1Ns, probability: Double(p), power: chunk.power))
            }
            offset = end
        }
        return out
    }

    /// A stretch of the signal was not analysed (the work was held back, or the ring was cut): the next samples start a new run.
    func discontinuity() -> [VoiceTxFrame] {
        if failed || !started { return [] }
        return restart()
    }

    /// The end of the stream.
    func finish() -> [VoiceTxFrame] {
        if failed { return [] }
        return builder.finish()
    }

    private func restart() -> [VoiceTxFrame] {
        let frames = builder.discontinuity()
        chunker.reset()
        vad.reset()
        previousEndNs = nil
        return frames
    }

    private func fail(into frames: [VoiceTxFrame]) -> [VoiceTxFrame] {
        failed = true
        return frames + builder.discontinuity()
    }
}
