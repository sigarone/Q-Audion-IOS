import XCTest
@testable import QAudionEngine

final class MeshScanPolicyTests: XCTestCase {

    func testDuplicatesAreReportedOnlyWithNoCallAndNoThermalPressure() {
        XCTAssertTrue(MeshScanPolicy.allowsDuplicates(callActive: false, thermalThinned: false))
        XCTAssertFalse(MeshScanPolicy.allowsDuplicates(callActive: true, thermalThinned: false))
        XCTAssertFalse(MeshScanPolicy.allowsDuplicates(callActive: false, thermalThinned: true))
        XCTAssertFalse(MeshScanPolicy.allowsDuplicates(callActive: true, thermalThinned: true))
        XCTAssertEqual(MeshScanPolicy.refreshSeconds, 30)
    }

    /// Three parked messages for a whole call: one line when they are first seen, none at the passes that follow.
    func testAPassThatFindsTheSameEntriesWaitingWritesNothing() {
        var gate = MeshOutboxLogGate()
        XCTAssertFalse(gate.shouldLog(pending: 0, retried: 0, gaveUp: 0), "an empty outbox that was empty")
        XCTAssertTrue(gate.shouldLog(pending: 3, retried: 0, gaveUp: 0))
        var lines = 0
        for _ in 0..<216 where gate.shouldLog(pending: 3, retried: 0, gaveUp: 0) { lines += 1 }
        XCTAssertEqual(lines, 0)
    }

    func testAPassThatDidSomethingOrChangedTheCountWritesItsLine() {
        var gate = MeshOutboxLogGate()
        XCTAssertTrue(gate.shouldLog(pending: 2, retried: 0, gaveUp: 0))
        XCTAssertTrue(gate.shouldLog(pending: 2, retried: 1, gaveUp: 0), "an attempt was repeated")
        XCTAssertTrue(gate.shouldLog(pending: 2, retried: 0, gaveUp: 1), "an entry was given up")
        XCTAssertFalse(gate.shouldLog(pending: 2, retried: 0, gaveUp: 0))
        XCTAssertTrue(gate.shouldLog(pending: 1, retried: 0, gaveUp: 0), "one was delivered")
        XCTAssertTrue(gate.shouldLog(pending: 0, retried: 0, gaveUp: 0), "the outbox emptied: said once")
        XCTAssertFalse(gate.shouldLog(pending: 0, retried: 0, gaveUp: 0))
    }
}
