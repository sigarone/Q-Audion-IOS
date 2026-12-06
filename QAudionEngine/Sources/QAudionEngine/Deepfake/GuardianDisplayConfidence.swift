import Foundation

/// The value behind the in-call confidence badge (`AppState.confidenceScore` / `confidenceLevel`).
///
/// It is a moving average of the confidence value of each relayed window of received speech
/// (`GuardianMode.onScoreBreakdown`'s `combined`) and nothing else. Before the first reading of a call there is no
/// value (`noReading`); the first reading is the value, so a stream that reads low is shown low from its first
/// window instead of starting from an assumed good value. One reading arrives per 4.04 s of received speech.
///
/// The levels are those of the index the readings are on (`GuardianMode.guardianIndex`): red below the index of a
/// raw genuine reading of 0.125, green from the index of 0.2 (where the calibration places a genuine voice),
/// amber in between. A stream that reads fully synthetic has index 0.3 / 0.7 = 0.43 and is red.
///
/// The moving average inside `GuardianMode` (`ConfidenceIndex`) is a different quantity, on the other reading of the
/// same model run: it drives the sustained-low alarm and the confidence wave, never this badge.
public enum GuardianDisplayConfidence {

    public static let emaAlpha: Float = 0.15
    /// No reading yet in this call.
    public static let noReading: Float = -1
    /// Green from this value: the index of a raw genuine reading at the calibration floor.
    public static let greenFloor: Float = GuardianMode.guardianIndex(deepfake: 0.2)
    /// Amber from this value, red below: the index of a raw genuine reading of 0.125.
    public static let amberFloor: Float = GuardianMode.guardianIndex(deepfake: 0.125)
    /// Slack of the comparisons, so that an average of readings that sit exactly on a floor is not thrown under
    /// it by rounding.
    private static let slack: Float = 1e-4

    /// The average after one more reading. With no reading before (`noReading`, or a value that is not finite) the
    /// reading itself is the average. A reading that is not finite is not a reading: the average is returned as
    /// it was.
    public static func next(ema: Float, combined: Float) -> Float {
        guard combined.isFinite else { return ema.isFinite ? ema : noReading }
        let c = min(1, max(0, combined))
        guard ema.isFinite, ema >= 0 else { return c }
        return min(1, max(0, emaAlpha * c + (1 - emaAlpha) * ema))
    }

    /// "green" / "yellow" / "red", the strings `AppState.confidenceLevel` carries. A value below zero (no reading)
    /// is "green", the level a call starts at; the badge paints no colour for it.
    public static func level(of value: Float) -> String {
        guard value.isFinite, value >= 0 else { return "green" }
        if value >= greenFloor - slack { return "green" }
        if value >= amberFloor - slack { return "yellow" }
        return "red"
    }
}
