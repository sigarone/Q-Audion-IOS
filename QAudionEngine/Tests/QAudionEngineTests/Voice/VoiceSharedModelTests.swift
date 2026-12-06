import XCTest
@testable import QAudionEngine

/// One model for the process: loaded by the first use, kept while a lease is held, closed with the last lease.
final class VoiceSharedModelTests: XCTestCase {
    private final class Model {}
    private struct LoadFailed: Error {}

    private final class Closed: @unchecked Sendable {
        var count = 0
    }

    func testALeaseAloneLoadsNothing() {
        let shared = SharedModel<Model>()
        shared.retain()
        XCTAssertEqual(shared.loads, 0)
        XCTAssertFalse(shared.isLoaded)
        shared.release()
        XCTAssertEqual(shared.loads, 0)
    }

    func testTwoUsersShareOneLoadAndTheLastReleaseCloses() {
        let closed = Closed()
        let shared = SharedModel<Model>(close: { _ in closed.count += 1 })
        shared.retain()                                   // the engine of a call
        shared.retain()                                   // the monitor of the local microphone
        let a = shared.get { Model() }
        let b = shared.get { XCTFail("the second user must not load again"); return Model() }
        XCTAssertTrue(a === b)
        XCTAssertEqual(shared.loads, 1)
        shared.release()
        XCTAssertTrue(shared.isLoaded, "one user is left")
        XCTAssertEqual(closed.count, 0)
        shared.release()
        XCTAssertFalse(shared.isLoaded)
        XCTAssertEqual(closed.count, 1)
        shared.retain()
        XCTAssertFalse(shared.get { Model() } === a, "the next call loads a new one")
        XCTAssertEqual(shared.loads, 2)
        shared.release()
        XCTAssertEqual(closed.count, 2)
    }

    func testAFailedLoadIsNotRetriedUntilTheLastRelease() {
        let shared = SharedModel<Model>()
        shared.retain()
        var attempts = 0
        XCTAssertNil(shared.get { attempts += 1; throw LoadFailed() })
        XCTAssertNil(shared.get { attempts += 1; return Model() })
        XCTAssertEqual(attempts, 1)
        shared.release()
        shared.retain()
        XCTAssertNotNil(shared.get { attempts += 1; return Model() })
        XCTAssertEqual(attempts, 2)
        shared.release()
    }

    func testAModelLoadedWithoutALeaseIsClosedOnRequestOnly() {
        let closed = Closed()
        let shared = SharedModel<Model>(close: { _ in closed.count += 1 })
        XCTAssertNotNil(shared.get { Model() })
        XCTAssertTrue(shared.isLoaded)
        shared.retain()
        shared.closeIfUnused()
        XCTAssertTrue(shared.isLoaded, "a lease is held")
        shared.release()
        XCTAssertEqual(closed.count, 1)
        XCTAssertNotNil(shared.get { Model() })
        shared.closeIfUnused()
        XCTAssertFalse(shared.isLoaded)
        XCTAssertEqual(closed.count, 2)
    }

    func testAnUnpairedReleaseDoesNotGoBelowZero() {
        let shared = SharedModel<Model>()
        shared.release()
        shared.retain()
        XCTAssertEqual(shared.leaseCount, 1)
        XCTAssertNotNil(shared.get { Model() })
        XCTAssertTrue(shared.isLoaded)
        shared.release()
    }

    func testConcurrentFirstUsesLoadOnce() {
        let shared = SharedModel<Model>()
        shared.retain()
        let loads = Closed()
        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            _ = shared.get {
                Thread.sleep(forTimeInterval: 0.01)
                loads.count += 1
                return Model()
            }
        }
        XCTAssertEqual(loads.count, 1)
        XCTAssertEqual(shared.loads, 1)
        shared.release()
    }

    /// A model that was loaded with no lease is closed a little later, unless a lease was taken meanwhile; a burst
    /// of such uses closes it once, after the last one.
    func testAModelLoadedWithNoLeaseIsClosedLater() {
        let closed = Closed()
        let shared = SharedModel<Model>(close: { _ in closed.count += 1 })
        let queue = DispatchQueue(label: "test.shared-model")
        XCTAssertNotNil(shared.get { Model() })
        shared.closeIfUnusedLater(after: 0.05, on: queue)
        shared.closeIfUnusedLater(after: 0.30, on: queue)       // a later use replaces the earlier request
        Thread.sleep(forTimeInterval: 0.15)
        queue.sync {}
        XCTAssertTrue(shared.isLoaded, "the earlier request was replaced")
        Thread.sleep(forTimeInterval: 0.30)
        queue.sync {}
        XCTAssertFalse(shared.isLoaded)
        XCTAssertEqual(closed.count, 1)

        XCTAssertNotNil(shared.get { Model() })
        shared.closeIfUnusedLater(after: 0.05, on: queue)
        shared.retain()                                         // the next call took its lease in time
        Thread.sleep(forTimeInterval: 0.15)
        queue.sync {}
        XCTAssertTrue(shared.isLoaded, "a model that is held is not closed")
        shared.release()
        XCTAssertEqual(closed.count, 2)
    }
}
