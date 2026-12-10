import XCTest
@testable import QAudionEngine

/// The sw3 rule, pinned at its thresholds: off below 2 percent, on from 4, the previous state in between.
final class PlpSw3PolicyTests: XCTestCase {

    func testACleanCallStaysWithoutRedundancy() {
        var p = PlpSw3Policy()
        XCTAssertEqual(p.hintPct, 0)
        for loss in [0.0, 0.0, 0.5, 1.0, 3.9, 0.0, 2.0, 3.0] {
            XCTAssertEqual(p.onReport(loss), 0, "loss \(loss)")
        }
    }

    func testItSwitchesOnAtFourPercentExactly() {
        var below = PlpSw3Policy()
        XCTAssertEqual(below.onReport(3.99), 0)
        var at = PlpSw3Policy()
        XCTAssertEqual(at.onReport(4.0), 3)
        var high = PlpSw3Policy()
        XCTAssertEqual(high.onReport(15.0), 3)
        XCTAssertEqual(PlpSw3Policy.hintOn, 3)
    }

    func testItReleasesOnlyBelowTwoPercent() {
        var p = PlpSw3Policy()
        XCTAssertEqual(p.onReport(5.0), 3)
        // 5 x 0.85 per clean report: 4.25 3.61 3.07 2.61 2.22 are all still >= 2, the sixth is 1.88.
        for i in 1...5 { XCTAssertEqual(p.onReport(0.0), 3, "clean report \(i)") }
        XCTAssertEqual(p.onReport(0.0), 0)
        // The dead band does not switch it back on: 3 percent from a released state is below 4.
        XCTAssertEqual(p.onReport(3.0), 0)
        XCTAssertEqual(p.onReport(3.0), 0)
    }

    func testBetweenTwoAndFourPercentTheStateHolds() {
        var p = PlpSw3Policy()
        XCTAssertEqual(p.onReport(8.0), 3)
        for i in 0..<20 { XCTAssertEqual(p.onReport(3.0), 3, "report \(i)") }
        var reports = 0
        while p.onReport(1.9) == 3 && reports < 50 { reports += 1 }
        XCTAssertEqual(p.hintPct, 0)
        XCTAssertLessThan(reports, 50)
    }

    func testNonsenseInputDoesNotBreakIt() {
        var p = PlpSw3Policy()
        XCTAssertEqual(p.onReport(5.0), 3)
        XCTAssertEqual(p.onReport(.nan), 3)
        XCTAssertEqual(p.onReport(.infinity), 3)
        XCTAssertEqual(p.onReport(-7.0), 3)  // counts as 0 percent: one release step
        var q = PlpSw3Policy()
        XCTAssertEqual(q.onReport(1e9), 3)
        XCTAssertLessThanOrEqual(q.estimatePct, 100.0)
    }

    func testTheHintsStayInsideTheEncoderKnobRange() {
        XCTAssertGreaterThanOrEqual(PlpSw3Policy.hintOff, 0)
        XCTAssertLessThanOrEqual(PlpSw3Policy.hintOn, PlpPolicy.maxPct)
    }
}
