import XCTest
@testable import QAudionApp
import QAudionEngine

/// W-CONFNEUTRAL (2026-10-07) — no confidence reading is painted neutral, never red or amber.
///
/// Since #208 the in-call "C=" value (`AppState.confidenceScore`) is -1 until Tier 2's first reading (10-16 s
/// into a call, or the whole call if it never reads). `ConfidenceThresholds.category(of:)` clamps first, so the
/// avatar halo (which used it) turned -1 into 0 and painted RED. Views now go through `tone(of:)`, which maps a
/// negative or non-finite value to `.noReading`. On the previous main `tone(of:)` did not exist and the halo's
/// mapping was `category(of: -1) == 2` (high risk), pinned below as the reason the views must not use it.
///
/// Wired into CI: on the include list of `QAudionApp/project-apptests.yml` and in the `-only-testing` list of
/// `.github/workflows/ios-ci.yml`.
final class ConfidenceToneTests: XCTestCase {

    func testNoReadingIsNeitherGreenNorAmberNorRed() {
        XCTAssertEqual(ConfidenceThresholds.tone(of: -1), .noReading)
        XCTAssertEqual(ConfidenceThresholds.tone(of: -0.0001), .noReading)
        XCTAssertEqual(ConfidenceThresholds.tone(of: .nan), .noReading)
        XCTAssertEqual(ConfidenceThresholds.tone(of: -.infinity), .noReading)
        XCTAssertEqual(ConfidenceThresholds.tone(of: .infinity), .noReading)
    }

    /// The clamping band function maps the sentinel to high risk: the defect when a view used it directly.
    func testCategoryClampsTheSentinelToHighRiskWhichIsWhyViewsUseTone() {
        XCTAssertEqual(ConfidenceThresholds.category(of: -1), 2)
    }

    /// Real readings have the levels of the badge (verified from 0.9714, caution from 0.5, high risk below), edges
    /// included; 0 is a real reading (high risk), only a negative value is "no reading".
    func testRealReadingsHaveTheLevelsOfTheBadge() {
        XCTAssertEqual(ConfidenceThresholds.verified, Double(GuardianDisplayConfidence.greenFloor))
        XCTAssertEqual(ConfidenceThresholds.caution, Double(GuardianDisplayConfidence.amberFloor))
        XCTAssertEqual(ConfidenceThresholds.verified, 0.68 / 0.7, accuracy: 1e-6)
        XCTAssertEqual(ConfidenceThresholds.caution, 0.5, accuracy: 1e-6)
        XCTAssertEqual(ConfidenceThresholds.tone(of: 1.0), .verified)
        XCTAssertEqual(ConfidenceThresholds.tone(of: ConfidenceThresholds.verified), .verified)
        XCTAssertEqual(ConfidenceThresholds.tone(of: 0.96), .caution)
        XCTAssertEqual(ConfidenceThresholds.tone(of: 0.70), .caution, "under the index of a genuine reading")
        XCTAssertEqual(ConfidenceThresholds.tone(of: 0.5), .caution)
        XCTAssertEqual(ConfidenceThresholds.tone(of: 0.499), .highRisk)
        XCTAssertEqual(ConfidenceThresholds.tone(of: 0.3 / 0.7), .highRisk, "the index of a fully synthetic reading")
        XCTAssertEqual(ConfidenceThresholds.tone(of: 0.0), .highRisk)
        XCTAssertEqual(ConfidenceThresholds.tone(of: 1.5), .verified)
    }

    /// Whatever the value, a view that goes through these levels shows what the badge shows.
    func testEveryViewAgreesWithTheBadge() {
        var value: Double = 0
        while value <= 1.0 {
            let badge: String = GuardianDisplayConfidence.level(of: Float(value))
            let expected: ConfidenceThresholds.Tone = badge == "green" ? .verified : (badge == "yellow" ? .caution : .highRisk)
            XCTAssertEqual(ConfidenceThresholds.tone(of: value), expected, "value=\(value)")
            value += 0.0005
        }
    }

    /// "Autenticità": `VoiceAnalysisResult.confidence` is 0 only when no frame of the averaged second was voiced
    /// (a voiced frame scores >= 0.5), so 0 is no reading; any positive value is a reading.
    func testAuthenticityZeroIsNoReading() {
        XCTAssertEqual(ConfidenceThresholds.tone(of: InCallScreen.authenticityReading(0)), .noReading)
        XCTAssertEqual(ConfidenceThresholds.tone(of: InCallScreen.authenticityReading(.nan)), .noReading)
        XCTAssertEqual(InCallScreen.authenticityReading(0.85), Double(Float(0.85)))
        XCTAssertEqual(ConfidenceThresholds.tone(of: InCallScreen.authenticityReading(0.99)), .verified)
        XCTAssertEqual(ConfidenceThresholds.tone(of: InCallScreen.authenticityReading(0.85)), .caution)
    }
}
