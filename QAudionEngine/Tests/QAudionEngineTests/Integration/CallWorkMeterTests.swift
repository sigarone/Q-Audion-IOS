import XCTest
@testable import QAudionEngine

final class CallWorkMeterTests: XCTestCase {

    func testDrainReturnsWhatAccumulatedAndStartsAgain() {
        let meter = CallWorkMeter()
        meter.addBusy(.speechCheck, ns: 212_400_000)
        meter.addBusy(.speechCheck, ns: 300_700_000)
        meter.addBusy(.owner, ns: 999_999)
        meter.count(.statsRequests)
        meter.count(.statsRequests, 2)
        meter.count(.outputLines, 410)
        meter.count(.outputLines, 0)
        meter.count(.outputLines, -5)
        let first = meter.drain()
        XCTAssertEqual(first.ms(.speechCheck), 513)
        XCTAssertEqual(first.ms(.speechGate), 0)
        XCTAssertEqual(first.ms(.owner), 0, "under a millisecond: kept for the next interval")
        XCTAssertEqual(first.value(.statsRequests), 3)
        XCTAssertEqual(first.value(.outputLines), 410)

        meter.addBusy(.owner, ns: 1)
        let second = meter.drain()
        XCTAssertEqual(second.ms(.owner), 1, "the remainder was carried")
        XCTAssertEqual(second.ms(.speechCheck), 0)
        XCTAssertEqual(second.value(.statsRequests), 0)
        XCTAssertEqual(meter.drain(), CallWorkMeter.Snapshot())
    }

    func testMeasureReportsTheTimeOfTheWorkAndReturnsItsValue() {
        let meter = CallWorkMeter()
        let value = meter.measure(.voice) { () -> Int in
            Thread.sleep(forTimeInterval: 0.03)
            return 7
        }
        XCTAssertEqual(value, 7)
        let ms = meter.drain().ms(.voice)
        XCTAssertGreaterThanOrEqual(ms, 25)
        XCTAssertLessThan(ms, 2_000)
    }

    func testReportsFromManyThreadsAreAllCounted() {
        let meter = CallWorkMeter()
        DispatchQueue.concurrentPerform(iterations: 64) { _ in
            for _ in 0..<100 {
                meter.count(.outputLines)
                meter.addBusy(.speechGate, ns: 1_000_000)
            }
        }
        let snapshot = meter.drain()
        XCTAssertEqual(snapshot.value(.outputLines), 6_400)
        XCTAssertEqual(snapshot.ms(.speechGate), 6_400)
    }
}
