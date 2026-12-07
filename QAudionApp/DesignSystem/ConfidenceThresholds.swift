import Foundation
import QAudionEngine

/// The levels of the confidence value of a call, for every view that paints it.
///
/// One definition for the whole app: the levels are those of the in-call badge (`GuardianDisplayConfidence`), on the
/// scale of the index the value is on. `verified` from the index of a genuine reading, `caution` down to the index
/// below which a reading counts as synthetic, high risk under it. A view that colours this value goes through
/// `tone(of:)` or `category(of:)`, so it can never show another level than the badge does for the same value.
public enum ConfidenceThresholds {
    /// `index >= verified`: verified (green).
    public static let verified: Double = Double(GuardianDisplayConfidence.greenFloor)
    /// `verified > index >= caution`: caution (amber). Below: high risk (red).
    public static let caution: Double = Double(GuardianDisplayConfidence.amberFloor)

    /// 0 (verified), 1 (caution), 2 (high risk): the level the badge shows for the same value. The value is
    /// clamped to [0, 1] first, so a value below zero reads as high risk; a view that can receive "no reading"
    /// uses `tone(of:)`.
    public static func category(of index: Double) -> Int {
        let clamped = Float(max(0, min(1, index)))
        switch GuardianDisplayConfidence.level(of: clamped) {
        case "green": return 0
        case "yellow": return 1
        default: return 2
        }
    }

    /// Display tone of a confidence value that may be "no reading".
    public enum Tone: Equatable {
        /// No score yet (`AppState.confidenceScore`'s -1 sentinel, or a non-finite value): painted neutral,
        /// like the "C=—" text — never green, amber or red.
        case noReading
        case verified
        case caution
        case highRisk
    }

    /// The tone of a value that may be "no reading" (below zero, or not finite): that is painted neutral, and
    /// every other value has the level of `category(of:)`.
    public static func tone(of index: Double) -> Tone {
        guard index.isFinite, index >= 0 else { return .noReading }
        switch category(of: index) {
        case 0:  return .verified
        case 1:  return .caution
        default: return .highRisk
        }
    }
}
