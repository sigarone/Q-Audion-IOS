import Foundation

/// A decided stretch of the local microphone signal: `[startNs, endNs)` on the tap clock, speech present or not. A stretch that
/// the detector did not decide has no frame at all.
struct VoiceTxFrame: Equatable {
    var startNs: Int64
    var endNs: Int64
    var active: Bool
}

/// One detector window of the local signal: its tap-clock span, the speech probability and the mean square of its samples.
struct VoiceTxWindow: Equatable {
    var t0Ns: Int64
    var t1Ns: Int64
    var probability: Double
    var power: Double
}

/// Which part of `[q0, q1)` is covered by decided frames, and whether an active one touches it.
enum VoiceTxCoverage {
    struct Scan {
        /// A decided active frame overlaps `[q0, q1)`.
        var activeHit: Bool
        /// The parts of `[q0, q1)` that no decided frame covers, in time order.
        var gaps: [(startNs: Int64, endNs: Int64)]
    }

    /// `frames` are in time order and do not overlap. A frame overlaps the range when it starts before `q1` and ends after `q0`.
    static func scan(frames: [VoiceTxFrame], from q0: Int64, to q1: Int64) -> Scan {
        var gaps: [(startNs: Int64, endNs: Int64)] = []
        var cursor = q0
        for f in frames where f.startNs < q1 && f.endNs > q0 {
            if f.active {
                return Scan(activeHit: true, gaps: [])
            }
            if f.startNs > cursor {
                gaps.append((startNs: cursor, endNs: min(f.startNs, q1)))
            }
            cursor = max(cursor, f.endNs)
        }
        if cursor < q1 {
            gaps.append((startNs: cursor, endNs: q1))
        }
        return Scan(activeHit: false, gaps: gaps)
    }
}

/// Turns the detector windows of the local signal into 100 ms frames.
///
/// The grid starts at the first window and is fixed from then on. A window belongs to the frame that holds its centre. A frame is
/// closed by the first window of a later frame (or by a discontinuity or the end of the stream) and is DECIDED when at least
/// `minWindows` windows fell in it and no discontinuity cut it. A frame that a discontinuity or the end cut, or that has fewer
/// windows, is decided only by evidence of speech (active); otherwise it is not decided.
///
/// A decided frame is active when it is not muted, its mean power is not digital silence, and the largest speech probability of its
/// windows reaches `threshold`; also when it starts within `hangoverNs` after the end of the last frame that was active by that
/// rule. Muted and silent frames are inactive and do not extend the hangover.
///
/// A muted frame is one that is muted at its start with no unmute strictly inside it (the rule of the stats intervals).
final class VoiceTxFrameBuilder {
    static let frameNs: Int64 = 100_000_000
    static let threshold = 0.4
    static let hangoverNs: Int64 = 300_000_000
    /// -80 dBFS as a mean square of samples in [-1, 1).
    static let silencePower = 1e-8
    static let minWindows = 3

    private struct Accumulator {
        var index: Int64
        var count = 0
        var maxProbability = 0.0
        var powerSum = 0.0
    }

    private var origin: Int64?
    private var open: Accumulator?
    private var lastClosedIndex: Int64?
    private var lastActiveEndNs: Int64?
    private var mutes: [(tNs: Int64, muted: Bool)] = []

    /// Decided frames and the active ones among them, since the start.
    private(set) var decidedCount = 0
    private(set) var activeCount = 0

    /// A change of the mute state at tap-clock time `tNs`.
    func addMute(tNs: Int64, muted: Bool) {
        var at = mutes.count
        while at > 0 && mutes[at - 1].tNs > tNs {
            at -= 1
        }
        mutes.insert((tNs: tNs, muted: muted), at: at)
    }

    /// One window, in time order. Returns the frames that it closed.
    func push(_ w: VoiceTxWindow) -> [VoiceTxFrame] {
        if origin == nil {
            origin = w.t0Ns
        }
        guard let base = origin else { return [] }
        let centre = w.t0Ns + (w.t1Ns - w.t0Ns) / 2
        let index = Self.floorQuotient(centre - base, Self.frameNs)
        if let last = lastClosedIndex, index <= last {
            return []
        }
        var out: [VoiceTxFrame] = []
        if let current = open {
            if index < current.index {
                return []
            }
            if index > current.index {
                if let f = close(current, cut: false) {
                    out.append(f)
                }
                open = nil
            }
        }
        var acc = open ?? Accumulator(index: index)
        acc.count += 1
        acc.maxProbability = max(acc.maxProbability, w.probability)
        acc.powerSum += w.power
        open = acc
        return out
    }

    /// The stream is cut here (a dropped stretch, a restart of the detector): the frame in progress is closed as cut.
    func discontinuity() -> [VoiceTxFrame] {
        guard let current = open else { return [] }
        open = nil
        return close(current, cut: true).map { [$0] } ?? []
    }

    /// The end of the stream.
    func finish() -> [VoiceTxFrame] {
        discontinuity()
    }

    private func close(_ acc: Accumulator, cut: Bool) -> VoiceTxFrame? {
        lastClosedIndex = acc.index
        guard let base = origin else { return nil }
        let start = base + acc.index * Self.frameNs
        let end = start + Self.frameNs
        let muted = mutedWhole(start: start, end: end)
        let mean = acc.count > 0 ? acc.powerSum / Double(acc.count) : 0
        let silent = mean < Self.silencePower
        let speech = !muted && !silent && acc.maxProbability >= Self.threshold
        pruneMutes(before: start)
        let active: Bool
        if cut || acc.count < Self.minWindows {
            guard speech else { return nil }
            active = true
        } else if speech {
            active = true
        } else if !muted && !silent, let last = lastActiveEndNs, start < last + Self.hangoverNs {
            active = true
        } else {
            active = false
        }
        if speech {
            lastActiveEndNs = end
        }
        decidedCount += 1
        if active { activeCount += 1 }
        return VoiceTxFrame(startNs: start, endNs: end, active: active)
    }

    private func mutedWhole(start: Int64, end: Int64) -> Bool {
        var state = false
        for m in mutes where m.tNs <= start {
            state = m.muted
        }
        if !state {
            return false
        }
        for m in mutes where m.tNs > start && m.tNs < end && !m.muted {
            return false
        }
        return true
    }

    /// Forgets the changes before the last one at or before `t`: frames only move forward.
    private func pruneMutes(before t: Int64) {
        var j = -1
        for i in 0..<mutes.count {
            if mutes[i].tNs <= t {
                j = i
            } else {
                break
            }
        }
        if j > 0 {
            mutes.removeSubrange(0..<j)
        }
    }

    private static func floorQuotient(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }
}
