import XCTest
@testable import QAudionEngine

/// The flag that says whether protected data is readable reports a change only when the value changes.
final class ProtectedDataGateTests: XCTestCase {

    func testFlagReportsChangesOnly() {
        let flag = ProtectedDataFlag()
        XCTAssertTrue(flag.isAvailable)
        XCTAssertFalse(flag.set(isAvailable: true))
        XCTAssertTrue(flag.set(isAvailable: false))
        XCTAssertFalse(flag.isAvailable)
        XCTAssertTrue(flag.set(isAvailable: true))
    }
}
