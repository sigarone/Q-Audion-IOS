import XCTest
@testable import QAudionEngine

/// The kept lookup of the stats poll, and the rule for when the video statistics are polled.
final class KeptLookupTests: XCTestCase {
    private final class Endpoint {}

    func testTheValueIsLookedUpOnceAndKept() {
        let kept = KeptLookup<Endpoint>()
        let first = kept.pair { Endpoint() }
        for _ in 0..<100 {
            XCTAssertTrue(kept.pair { XCTFail("kept: no second lookup"); return Endpoint() } === first)
        }
        XCTAssertEqual(kept.lookups, 1)
    }

    func testInvalidateMakesTheNextUseLookUpAgain() {
        let kept = KeptLookup<Endpoint>()
        let first = kept.pair { Endpoint() }
        kept.invalidate()
        let second = kept.pair { Endpoint() }
        XCTAssertFalse(first === second)
        XCTAssertEqual(kept.lookups, 2)
        kept.invalidate()
        kept.invalidate()
        XCTAssertEqual(kept.lookups, 2, "invalidating looks nothing up")
    }

    func testALookupThatFindsNothingIsNotKept() {
        let kept = KeptLookup<Endpoint>()
        XCTAssertNil(kept.pair { nil })
        XCTAssertNil(kept.pair { nil })
        XCTAssertNotNil(kept.pair { Endpoint() })
        XCTAssertEqual(kept.lookups, 3)
        XCTAssertNotNil(kept.pair { nil })
        XCTAssertEqual(kept.lookups, 3)
    }

    /// Sixty seconds of a 1 s poll with one renegotiation in the middle: two lookups instead of sixty.
    func testAPollPerSecondLooksUpOncePerNegotiation() {
        let kept = KeptLookup<Endpoint>()
        for second in 0..<60 {
            if second == 30 { kept.invalidate() }
            XCTAssertNotNil(kept.pair { Endpoint() })
        }
        XCTAssertEqual(kept.lookups, 2)
    }

    /// The lookup waits for another thread, and that thread invalidates before it lets the lookup go on: nobody
    /// waits for the lock, the stale result is handed to its one caller and is not kept.
    func testInvalidateDuringALookupNeitherWaitsNorLetsTheResultBeKept() {
        let kept = KeptLookup<Endpoint>()
        let lookupStarted = DispatchSemaphore(value: 0)
        let invalidated = DispatchSemaphore(value: 0)
        let stale = Endpoint()
        let done = expectation(description: "the lookup returned")
        final class Box: @unchecked Sendable { var value: Endpoint? }
        let got = Box()
        DispatchQueue.global().async {
            got.value = kept.pair {
                lookupStarted.signal()
                // Released only after the other thread's invalidate() has returned.
                XCTAssertEqual(invalidated.wait(timeout: .now() + 10), .success, "invalidate() must not wait for the lookup")
                return stale
            }
            done.fulfill()
        }
        XCTAssertEqual(lookupStarted.wait(timeout: .now() + 10), .success)
        kept.invalidate()
        invalidated.signal()
        wait(for: [done], timeout: 10)
        XCTAssertTrue(got.value === stale, "the caller gets what it looked up")
        let fresh = Endpoint()
        XCTAssertTrue(kept.pair { fresh } === fresh, "the result of the interrupted lookup was not kept")
        XCTAssertEqual(kept.lookups, 2)
    }

    /// Users on many threads while another thread invalidates: no hang, and every user gets a value.
    func testConcurrentUsersAndInvalidations() {
        let kept = KeptLookup<Endpoint>()
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            for _ in 0..<200 {
                if index % 8 == 0 { kept.invalidate() }
                XCTAssertNotNil(kept.pair { Endpoint() })
            }
        }
        let settled = kept.pair { Endpoint() }
        XCTAssertTrue(kept.pair { XCTFail("kept"); return Endpoint() } === settled)
    }

    func testVideoStatisticsArePolledOnlyForACallWithVideo() {
        XCTAssertFalse(VideoStatsPolicy.wanted(hasLocalVideoTrack: false, videoTxBytes: -1, videoRxBytes: -1), "no video rows at all")
        XCTAssertFalse(VideoStatsPolicy.wanted(hasLocalVideoTrack: false, videoTxBytes: 0, videoRxBytes: 0),
                       "a video section that was negotiated ahead and carries nothing")
        XCTAssertTrue(VideoStatsPolicy.wanted(hasLocalVideoTrack: true, videoTxBytes: -1, videoRxBytes: -1))
        XCTAssertTrue(VideoStatsPolicy.wanted(hasLocalVideoTrack: false, videoTxBytes: 1, videoRxBytes: 0))
        XCTAssertTrue(VideoStatsPolicy.wanted(hasLocalVideoTrack: false, videoTxBytes: 0, videoRxBytes: 4096))
    }
}
