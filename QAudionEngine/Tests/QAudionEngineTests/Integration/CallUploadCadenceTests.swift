import XCTest
@testable import QAudionEngine

/// During a call the diagnostic uploads leave less often; outside a call, and for anything urgent, nothing changes.
final class CallUploadCadenceTests: XCTestCase {

    func testOutsideACallEveryPassUploads() {
        for seconds in [0.0, 0.5, 3, 100] {
            XCTAssertTrue(CallUploadCadence.uploadDue(inCall: false, urgent: false, secondsSinceLast: seconds, inCallSeconds: 10))
        }
    }

    func testDuringACallAPassUploadsWhenThePeriodHasPassed() {
        XCTAssertFalse(CallUploadCadence.uploadDue(inCall: true, urgent: false, secondsSinceLast: 3, inCallSeconds: 10))
        XCTAssertFalse(CallUploadCadence.uploadDue(inCall: true, urgent: false, secondsSinceLast: 9.99, inCallSeconds: 10))
        XCTAssertTrue(CallUploadCadence.uploadDue(inCall: true, urgent: false, secondsSinceLast: 10, inCallSeconds: 10))
        XCTAssertTrue(CallUploadCadence.uploadDue(inCall: true, urgent: false, secondsSinceLast: .infinity, inCallSeconds: 10),
                      "the first pass of a run")
    }

    func testSomethingUrgentIsNeverHeld() {
        XCTAssertTrue(CallUploadCadence.uploadDue(inCall: true, urgent: true, secondsSinceLast: 0, inCallSeconds: 10))
        XCTAssertTrue(CallUploadCadence.uploadDue(inCall: true, urgent: true, secondsSinceLast: 3, inCallSeconds: 15))
    }

    func testAClockThatWentBackDoesNotHoldAnUpload() {
        XCTAssertTrue(CallUploadCadence.uploadDue(inCall: true, urgent: false, secondsSinceLast: -4, inCallSeconds: 10))
    }

    /// A pass every 3 s for a minute of call: 5 uploads instead of 20; a 5 s timer for telemetry: 4 instead of 12.
    func testUploadsPerMinuteOfCall() {
        func uploads(passEvery: Double, period: Double) -> Int {
            var last = -Double.infinity
            var count = 0
            var now = 0.0
            while now < 60 {
                if CallUploadCadence.uploadDue(inCall: true, urgent: false, secondsSinceLast: now - last, inCallSeconds: period) {
                    count += 1
                    last = now
                }
                now += passEvery
            }
            return count
        }
        XCTAssertEqual(uploads(passEvery: 3, period: CallUploadCadence.liveLogInCallSeconds), 5)
        XCTAssertEqual(uploads(passEvery: 5, period: CallUploadCadence.telemetryInCallSeconds), 4)
        XCTAssertEqual(CallUploadCadence.liveLogInCallSeconds, 10)
        XCTAssertEqual(CallUploadCadence.telemetryInCallSeconds, 15)
    }

    func testTheFlagIsWhatWasLastSet() {
        let flag = CallActiveFlag()
        XCTAssertFalse(flag.isActive)
        flag.set(true)
        XCTAssertTrue(flag.isActive)
        flag.set(false)
        XCTAssertFalse(flag.isActive)
    }
}
