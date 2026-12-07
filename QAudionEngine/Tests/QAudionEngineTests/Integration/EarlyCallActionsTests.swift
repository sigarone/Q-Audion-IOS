import XCTest
@testable import QAudionEngine

/// What the push delegate and the call provider keep while the app state does not exist yet.
final class EarlyCallActionsTests: XCTestCase {
    private let a = UUID()
    private let b = UUID()

    // MARK: rings reported with no owner

    func testACancelForAnEarlyRingEndsItOnce() {
        var ledger = EarlyRingLedger()
        ledger.ringReported(a)
        XCTAssertTrue(ledger.holds(a))
        XCTAssertFalse(ledger.wasCancelled(a))
        XCTAssertTrue(ledger.cancelArrived(a), "the ring is ended")
        XCTAssertTrue(ledger.wasCancelled(a))
        XCTAssertFalse(ledger.cancelArrived(a), "a second cancel push ends nothing again")
    }

    func testACancelForAnotherCallEndsNothing() {
        var ledger = EarlyRingLedger()
        ledger.ringReported(a)
        XCTAssertFalse(ledger.cancelArrived(b))
        XCTAssertFalse(ledger.wasCancelled(a))
        var empty = EarlyRingLedger()
        XCTAssertFalse(empty.cancelArrived(a), "no early ring at all")
    }

    /// The owner was attached while the system was still answering the early report, and the cancel push came
    /// then: the ledger still holds the ring, so the cancel marks it whoever owns the delegate, and the ring is
    /// settled as a call that is over. Once the ring is settled a cancel is the owner's alone.
    func testACancelMarksARingTheLedgerStillHoldsUntilItIsSettled() {
        var ledger = EarlyRingLedger()
        ledger.ringReported(a)                 // reported with no owner; the system has not answered yet
        // (the owner is attached here: nothing in the ledger changes)
        XCTAssertTrue(ledger.holds(a))
        XCTAssertTrue(ledger.cancelArrived(a), "the cancel push that came with an owner")
        XCTAssertTrue(ledger.wasCancelled(a), "settle takes the path of a call that is over")
        ledger.settled(a)
        XCTAssertFalse(ledger.cancelArrived(a), "a ring the owner has taken over is not the ledger's any more")
    }

    func testASettledRingIsForgotten() {
        var ledger = EarlyRingLedger()
        ledger.ringReported(a)
        _ = ledger.cancelArrived(a)
        ledger.settled(a)
        XCTAssertFalse(ledger.holds(a))
        XCTAssertFalse(ledger.wasCancelled(a))
        XCTAssertEqual(ledger, EarlyRingLedger())
    }

    // MARK: actions that arrive before the handlers

    func testActionsAreHandedBackInTheOrderTheyArrived() {
        var pending = PendingCallActions<String>()
        XCTAssertTrue(pending.isEmpty)
        pending.enqueue(.answer, uuid: a, action: "answer a", now: 10)
        pending.enqueue(.end, uuid: a, action: "end a", now: 11)
        pending.enqueue(.end, uuid: b, action: "end b", now: 12)
        XCTAssertEqual(pending.count, 3)
        XCTAssertEqual(pending.kinds(for: a), [.answer, .end])
        XCTAssertEqual(pending.kinds(for: b), [.end])
        let drained = pending.drain()
        XCTAssertEqual(drained.map { $0.action }, ["answer a", "end a", "end b"])
        XCTAssertEqual(drained.map { $0.kind }, [.answer, .end, .end])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(pending.drain().isEmpty, "handed back once")
    }

    func testAnActionThatWaitedTooLongIsGivenUpAndTheOthersStay() {
        var pending = PendingCallActions<String>()
        pending.enqueue(.answer, uuid: a, action: "old", now: 0)
        pending.enqueue(.end, uuid: b, action: "new", now: 5)
        XCTAssertTrue(pending.takeExpired(now: 7.9).isEmpty)
        XCTAssertEqual(pending.takeExpired(now: 8).map { $0.action }, ["old"])
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.takeExpired(now: 13).map { $0.action }, ["new"])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(PendingCallActions<String>.maxWaitSeconds, 8)
    }

    // MARK: the early registry

    func testTheEarlyRegistryIsNeverInstalledWithoutTheSystemCallScreenOrWhenThatIsNotKnown() {
        // The protected storage is readable: its value decides, whatever the copy says.
        XCTAssertTrue(EarlyRegistryGate.mayInstall(copy: nil, stored: false))
        XCTAssertTrue(EarlyRegistryGate.mayInstall(copy: true, stored: false))
        XCTAssertFalse(EarlyRegistryGate.mayInstall(copy: nil, stored: true))
        XCTAssertFalse(EarlyRegistryGate.mayInstall(copy: false, stored: true))
        // Before the first unlock only the copy can be read.
        XCTAssertTrue(EarlyRegistryGate.mayInstall(copy: false, stored: nil))
        XCTAssertFalse(EarlyRegistryGate.mayInstall(copy: true, stored: nil))
        // Neither is readable: not known, so not installed.
        XCTAssertFalse(EarlyRegistryGate.mayInstall(copy: nil, stored: nil))
    }
}
