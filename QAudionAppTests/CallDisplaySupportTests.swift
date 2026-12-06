import XCTest
@testable import QAudionApp

/// The parts of the call screen's display support that need no screen: the fall of the spectrum bars over time, the
/// spectrum feed and the frame schedule.
final class CallDisplaySupportTests: XCTestCase {

    func testTheFallOfABarIsTheSameOverTheSameTimeAtAnyFrameRate() {
        // One frame at sixty a second is the tuned factor itself.
        XCTAssertEqual(CallSpectrumSchedule.keep(over: 1.0 / 60.0), 0.78, accuracy: 1e-5)
        // Two frames at sixty a second, or one at thirty: the same fall.
        let twoFrames = CallSpectrumSchedule.keep(over: 1.0 / 60.0) * CallSpectrumSchedule.keep(over: 1.0 / 60.0)
        XCTAssertEqual(CallSpectrumSchedule.keep(over: 1.0 / 30.0), twoFrames, accuracy: 1e-5)
        // Twelve frames at sixty a second, or one at five.
        var twelve: Float = 1
        for _ in 0..<12 { twelve *= CallSpectrumSchedule.keep(over: 1.0 / 60.0) }
        XCTAssertEqual(CallSpectrumSchedule.keep(over: 0.2), twelve, accuracy: 1e-5)
        XCTAssertEqual(CallSpectrumSchedule.keep(over: 1.0 / 60.0, perFrame: 0.85), 0.85, accuracy: 1e-5)
    }

    func testAPauseDoesNotEmptyTheBarsInOneFrameAndTimeNeverRunsBackwards() {
        XCTAssertEqual(CallSpectrumSchedule.keep(over: 30), CallSpectrumSchedule.keep(over: 0.25), accuracy: 1e-7)
        XCTAssertGreaterThan(CallSpectrumSchedule.keep(over: 30), 0.02)
        XCTAssertEqual(CallSpectrumSchedule.keep(over: 0), 1)
        XCTAssertEqual(CallSpectrumSchedule.keep(over: -5), 1)
    }

    func testTheScheduleIsThirtyFramesASecondAndFiveWhilePaused() {
        XCTAssertEqual(CallSpectrumSchedule.normalInterval, 1.0 / 30.0, accuracy: 1e-9)
        XCTAssertEqual(CallSpectrumSchedule.pausedInterval, 0.2, accuracy: 1e-9)
    }

    func testTheFeedHoldsTheLatestSpectrum() {
        let feed = CallSpectrumFeed()
        XCTAssertNil(feed.bands)
        feed.bands = [0.1, 0.9]
        XCTAssertEqual(feed.bands, [0.1, 0.9])
        feed.bands = nil
        XCTAssertNil(feed.bands)
    }
}
