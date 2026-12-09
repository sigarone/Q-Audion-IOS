import XCTest
import Foundation
@testable import QAudionEngine

/// A pin that cannot be read (the Keychain is locked, -25308) reads as "no pin" unless the status is kept: the tier input of a call
/// must not flip to `unpinned` for it.
final class VoiceTierRowMemoryTests: XCTestCase {
    private let call = "11111111-2222-3333-4444-555555555555"
    private let row = VoiceTierTrust(pinnedKey: Data(repeating: 7, count: 32), pinnedAtS: 1_700_000_000, pendingChange: false, oobVerified: false)

    private final class Phone {
        /// The pins can be read.
        var readable = true
        var pin: VoiceTierTrust?
        var reads = 0
        /// A change of the contact is pending (the contact store is readable whatever the state of the pins).
        var pending = false
    }

    private func resolve(_ m: VoiceTierRowMemory, _ p: Phone, call: String? = nil) -> (deviceId: String?, trust: VoiceTierTrust?)? {
        m.resolve(callId: call ?? self.call, livePendingChange: { p.pending }, read: {
            p.reads += 1
            return p.readable
                ? VoiceTierRead(deviceId: "device-1", trust: p.pin, unreadable: false)
                : VoiceTierRead(deviceId: "device-1", trust: nil, unreadable: true)
        })
    }

    func testAStablePinGivesTheSameRowWhateverTheStateOfTheKeychainIs() {
        let m = VoiceTierRowMemory(), p = Phone()
        p.pin = row
        XCTAssertEqual(resolve(m, p)?.trust, row)
        p.readable = false
        let locked = resolve(m, p)
        XCTAssertEqual(locked?.trust, row, "the remembered row, not 'no pin'")
        XCTAssertEqual(locked?.deviceId, "device-1")
        p.readable = true
        XCTAssertEqual(resolve(m, p)?.trust, row)
    }

    func testAnUnreadableMomentWithNothingRememberedWaitsAndIsNeverUnpinned() {
        let m = VoiceTierRowMemory(), p = Phone()
        p.pin = row
        p.readable = false
        XCTAssertNil(resolve(m, p), "nothing is reported")
        p.readable = true
        XCTAssertEqual(resolve(m, p)?.trust, row)
    }

    func testARealNoPinAnswerIsReportedAndForgetsTheRow() {
        let m = VoiceTierRowMemory(), p = Phone()
        p.pin = row
        XCTAssertEqual(resolve(m, p)?.trust, row)
        p.pin = nil
        let r = resolve(m, p)
        XCTAssertNotNil(r)
        XCTAssertNil(r?.trust, "a pin that is really gone is not kept alive")
        p.readable = false
        XCTAssertNil(resolve(m, p), "and a later unreadable moment has nothing to repeat")
    }

    /// The pending identity change is read from the contact store, which stays readable: a change that came after the row was
    /// remembered is in the row that is reported again, so that it gives `identityChanged` as an unlocked phone does.
    func testAPendingChangeThatCameLaterIsInTheRememberedRow() throws {
        let m = VoiceTierRowMemory(), p = Phone()
        p.pin = row
        XCTAssertEqual(resolve(m, p)?.trust?.pendingChange, false)
        p.readable = false
        p.pending = true
        let kept = try XCTUnwrap(resolve(m, p)?.trust)
        XCTAssertTrue(kept.pendingChange)
        let input = try XCTUnwrap(VoiceTierInputs.build(
            callId: call, peerDeviceId: "device-1", trust: kept, auth: .authenticated(callId: call, key: row.pinnedKey),
            protection: CallPqProtection(levelToken: "PQ2", auth: "H", pin: "ok", callId: call), kcmacOk: true,
            callStartS: 1_800_000_000))
        XCTAssertEqual(input.pinState, .identityChanged)
        // and the stored row of the memory is not changed by it: a pending change that was settled is not remembered
        p.pending = false
        XCTAssertFalse(try XCTUnwrap(resolve(m, p)?.trust).pendingChange)
    }

    func testRowsAreKeptPerCallAndForgottenAtTheEnd() {
        let m = VoiceTierRowMemory(), p = Phone()
        p.pin = row
        XCTAssertEqual(resolve(m, p)?.trust, row)
        p.readable = false
        XCTAssertNil(resolve(m, p, call: "other-call"))
        XCTAssertEqual(resolve(m, p, call: call.uppercased())?.trust, row, "the call id is case-insensitive")
        m.forget(callId: call)
        XCTAssertNil(resolve(m, p))
    }

    func testTheAppReportsTheTierMomentThroughTheMemoryOnTheClassifiedStatusAndRetriesAtUnlock() throws {
        let app = try VoiceTierInputsTests.source("QAudionApp/AppState.swift")
        let start = try XCTUnwrap(app.range(of: "private func reportVoiceTierMoment() {"))
        let end = try XCTUnwrap(app.range(of: "controller.voiceReportTier(", range: start.upperBound..<app.endIndex))
        let body = String(app[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(body.contains("rowMemory.resolve("))
        XCTAssertTrue(body.contains("store.exactLookup("), "the status of the read, not the lock flag")
        XCTAssertFalse(body.contains("ProtectedDataFlag"))
        XCTAssertTrue(app.contains("self?.reportVoiceTierMoment()"), "a moment that waited is reported at unlock")
    }
}
