import XCTest
@testable import QAudionEngine

/// The value behind the in-call confidence badge: a moving average that starts at the first reading of the call,
/// with its levels on the scale of the index the readings are on. The expected numbers are written out by hand.
final class GuardianDisplayConfidenceTests: XCTestCase {

    private func run(_ combines: [Float]) -> [Float] {
        var ema = GuardianDisplayConfidence.noReading
        return combines.map { c in
            ema = GuardianDisplayConfidence.next(ema: ema, combined: c)
            return ema
        }
    }

    func testTheLevelsAreThoseOfTheIndex() {
        XCTAssertEqual(GuardianDisplayConfidence.emaAlpha, 0.15)
        XCTAssertEqual(GuardianDisplayConfidence.noReading, -1)
        // Index of a raw reading df: (0.4 df' + 0.3) / 0.7, df' = df below 0.2 and 0.95 + (df - 0.2) / 16 from it.
        XCTAssertEqual(GuardianDisplayConfidence.amberFloor, 0.5, accuracy: 1e-6)            // df = 0.125
        XCTAssertEqual(GuardianDisplayConfidence.greenFloor, 0.68 / 0.7, accuracy: 1e-6)     // df = 0.2
        XCTAssertEqual(GuardianDisplayConfidence.amberFloor, GuardianMode.guardianIndex(deepfake: 0.125))
        XCTAssertEqual(GuardianDisplayConfidence.greenFloor, GuardianMode.guardianIndex(deepfake: 0.2))
    }

    /// The first reading of a call is the value: nothing is assumed before it.
    func testTheAverageStartsAtTheFirstReading() {
        XCTAssertEqual(run([0.99]), [0.99])
        XCTAssertEqual(run([0.43])[0], 0.43)
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: .nan, combined: 0.6), 0.6)
        // Then the moving average: 0.15 * 0.5 + 0.85 * 0.99 = 0.9165.
        XCTAssertEqual(run([0.99, 0.5])[1], 0.9165, accuracy: 1e-6)
    }

    /// A stream that reads fully synthetic is red from its first window, and stays red.
    func testASyntheticCallIsRedFromItsFirstWindow() {
        let synthetic = GuardianMode.guardianIndex(deepfake: 0)
        XCTAssertEqual(synthetic, 0.3 / 0.7, accuracy: 1e-6)
        for value in run(Array(repeating: synthetic, count: 12)) {
            XCTAssertEqual(GuardianDisplayConfidence.level(of: value), "red")
        }
    }

    /// A genuine caller is green from the first window, for every reading the calibration calls genuine, and an
    /// average of readings that sit exactly on the floor does not fall under it by rounding.
    func testAGenuineCallIsGreenFromItsFirstWindow() {
        for df in [0.2, 0.3, 0.46, 0.9, 1.0] as [Float] {
            let c = GuardianMode.guardianIndex(deepfake: df)
            for value in run(Array(repeating: c, count: 50)) {
                XCTAssertEqual(GuardianDisplayConfidence.level(of: value), "green", "df=\(df)")
            }
        }
    }

    func testBandEdges() {
        XCTAssertEqual(GuardianDisplayConfidence.level(of: 1.0), "green")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: GuardianDisplayConfidence.greenFloor), "green")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: 0.96), "yellow")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: 0.72), "yellow", "below the index of a genuine reading")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: 0.5), "yellow")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: 0.499), "red")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: GuardianMode.guardianIndex(deepfake: 0.1)), "red")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: 0.0), "red")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: GuardianDisplayConfidence.noReading), "green",
                       "no reading keeps the level a call starts at; the badge paints no colour for it")
    }

    /// A genuine call that turns synthetic: amber at the first synthetic window, red at the tenth.
    /// 0.4286 + (1 - 0.4286) * 0.85^n: n = 1 gives 0.9143, n = 9 gives 0.5609, n = 10 gives 0.5411, n = 13 gives 0.4977.
    func testAGenuineCallThatTurnsSyntheticFallsThroughTheLevels() {
        let synthetic = GuardianMode.guardianIndex(deepfake: 0)
        let values = run([1.0] + Array(repeating: synthetic, count: 20))
        XCTAssertEqual(GuardianDisplayConfidence.level(of: values[0]), "green")
        XCTAssertEqual(values[1], 0.9143, accuracy: 1e-4)
        XCTAssertEqual(GuardianDisplayConfidence.level(of: values[1]), "yellow")
        XCTAssertEqual(GuardianDisplayConfidence.level(of: values[12]), "yellow")   // n = 12: 0.5099
        XCTAssertEqual(values[13], 0.4977, accuracy: 1e-4)
        XCTAssertEqual(GuardianDisplayConfidence.level(of: values[13]), "red")
    }

    /// The moving average inside the check starts at 0.5 before any reading; that number is not a reading of the
    /// caller and is never the badge (see `ConfidenceBadgeWiringTests`).
    func testTheAlarmAverageBeforeAnyReadingIsNotABadgeValue() {
        XCTAssertEqual(ConfidenceIndex().currentScore, 0.5)
    }

    func testClampAndNonFiniteInput() {
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: 1, combined: 2), 1)
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: 0, combined: -1), 0)
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: 0.9, combined: .nan), 0.9)
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: 0.9, combined: .infinity), 0.9)
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: GuardianDisplayConfidence.noReading, combined: .nan),
                       GuardianDisplayConfidence.noReading, "a value that is not a reading does not start the average")
        XCTAssertEqual(GuardianDisplayConfidence.next(ema: GuardianDisplayConfidence.noReading, combined: 7), 1)
    }
}
