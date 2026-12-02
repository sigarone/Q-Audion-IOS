import XCTest
import Foundation
@testable import QAudionEngine

/// The device of an outgoing call: the sender of the `call_answer`, used only when the sender of the accept message is the same one,
/// and the pin row of that device, used only for the key that the call's own handshake verified.
final class VoiceAnsweredDeviceTests: XCTestCase {
    private let hour: Int64 = 3_600
    private let t0: Int64 = 1_800_000_000
    private let callId = "11111111-2222-3333-4444-555555555555"
    private let key = Data(repeating: 7, count: 32)
    private let otherKey = Data(repeating: 9, count: 32)

    private func tier(_ trust: VoiceTierTrust?, device: String?, auth: CallIdentityAuth, start: Int64) throws -> Int {
        let line = CallPqProtection(levelToken: "PQ2", auth: "H", pin: "ok", callId: callId)
        let built = VoiceTierInputs.build(
            callId: callId, peerDeviceId: device, trust: trust, auth: auth, protection: line, kcmacOk: true, callStartS: start)
        return VoiceTier.tier(try XCTUnwrap(built))
    }

    private func row(key: Data, pinnedAt: Int64) -> VoiceTierTrust {
        VoiceTierTrust(pinnedKey: key, pinnedAtS: pinnedAt, pendingChange: false, oobVerified: false)
    }

    // MARK: the device

    func testTheAnswerDeviceEqualToTheAcceptSenderIsTheDeviceInEitherOrder() {
        let answerFirst = VoiceDeviceBinding()
        answerFirst.bind(callId: "c1", deviceId: nil)
        answerFirst.noteAnswerSender(callId: "C1", deviceId: "dev-a")
        XCTAssertNil(answerFirst.device(forCall: "c1"), "the accept has not arrived: unknown, no wait")
        answerFirst.noteAccept(callId: "c1", deviceId: "dev-a")
        XCTAssertEqual(answerFirst.device(forCall: "c1"), "dev-a")
        XCTAssertTrue(answerFirst.isFromAnswerSender(forCall: "c1"))

        let acceptFirst = VoiceDeviceBinding()
        acceptFirst.noteAccept(callId: "c1", deviceId: "dev-a")
        acceptFirst.noteAnswerSender(callId: "c1", deviceId: "dev-a")
        XCTAssertEqual(acceptFirst.device(forCall: "c1"), "dev-a", "a late call_answer binds when it agrees")
    }

    func testAnAnswerDeviceDifferentFromTheAcceptSenderLeavesTheDeviceUnknown() {
        let b = VoiceDeviceBinding()
        b.noteAnswerSender(callId: "c1", deviceId: "dev-a")
        b.noteAccept(callId: "c1", deviceId: "dev-b")
        XCTAssertNil(b.device(forCall: "c1"))
        XCTAssertFalse(b.isFromAnswerSender(forCall: "c1"))
    }

    func testAnAnswerWithoutTheFieldLeavesTheDeviceUnknown() {
        let b = VoiceDeviceBinding()
        b.noteAnswerSender(callId: "c1", deviceId: nil)
        b.noteAnswerSender(callId: "c1", deviceId: "")
        b.noteAccept(callId: "c1", deviceId: "dev-a")
        XCTAssertNil(b.device(forCall: "c1"))
    }

    func testAnAcceptWithoutADeviceLeavesTheDeviceUnknown() {
        let b = VoiceDeviceBinding()
        b.noteAnswerSender(callId: "c1", deviceId: "dev-a")
        b.noteAccept(callId: "c1", deviceId: nil)
        XCTAssertNil(b.device(forCall: "c1"))
    }

    func testTheAnswerDeviceOfOneCallNeverReachesTheNextCallOfTheSamePeer() {
        let b = VoiceDeviceBinding()
        b.noteAnswerSender(callId: "c1", deviceId: "dev-a")
        b.noteAccept(callId: "c1", deviceId: "dev-a")
        XCTAssertEqual(b.device(forCall: "c1"), "dev-a")
        b.clear(callId: "c1")
        b.noteAccept(callId: "c2", deviceId: "dev-a")
        XCTAssertNil(b.device(forCall: "c2"), "the new call has no answer of its own")
        XCTAssertNil(b.device(forCall: "c1"))
        let stillThere = VoiceDeviceBinding()
        stillThere.noteAnswerSender(callId: "c1", deviceId: "dev-a")
        stillThere.noteAccept(callId: "c2", deviceId: "dev-a")
        XCTAssertNil(stillThere.device(forCall: "c2"), "keyed by call id, never by peer")
    }

    func testTheIdentityCheckDeviceOfAnIncomingCallIsUnchanged() {
        let b = VoiceDeviceBinding()
        b.bind(callId: "c1", deviceId: "dev-a")
        b.noteAnswerSender(callId: "c1", deviceId: "dev-b")
        XCTAssertEqual(b.device(forCall: "c1"), "dev-a")
        XCTAssertFalse(b.isFromAnswerSender(forCall: "c1"))
    }

    // MARK: the pin row

    func testADeviceLessRowOnlyIsTierZero() throws {
        let auth = CallIdentityAuth.authenticated(callId: callId, key: key)
        XCTAssertEqual(try tier(nil, device: "dev-a", auth: auth, start: t0 + 100 * hour), 0)
        XCTAssertEqual(try tier(nil, device: nil, auth: auth, start: t0 + 100 * hour), 0)
    }

    func testARowForThatDeviceWithTheVerifiedKeyAndOldEnoughGivesTheTierOfTheInputs() throws {
        let auth = CallIdentityAuth.authenticated(callId: callId, key: key)
        let kept = VoiceTierInputs.rowForAnsweredDevice(row(key: key, pinnedAt: t0), auth: auth, callId: callId.uppercased())
        XCTAssertNotNil(kept)
        XCTAssertGreaterThanOrEqual(try tier(kept, device: "dev-a", auth: auth, start: t0 + 25 * hour), 1)
        XCTAssertEqual(try tier(kept, device: "dev-a", auth: auth, start: t0 + hour), 0, "control: younger than 24 hours")
    }

    func testARowWithAnotherKeyIsTierZeroAndTheIdentityVerdictIsNotTouched() throws {
        let auth = CallIdentityAuth.authenticated(callId: callId, key: key)
        let before = auth
        let kept = VoiceTierInputs.rowForAnsweredDevice(row(key: otherKey, pinnedAt: t0), auth: auth, callId: callId)
        XCTAssertNil(kept)
        XCTAssertEqual(try tier(kept, device: "dev-a", auth: auth, start: t0 + 100 * hour), 0)
        XCTAssertEqual(auth, before)
    }

    func testARowCountsOnlyWhileThisCallHasAVerifiedKey() {
        let r = row(key: key, pinnedAt: t0)
        XCTAssertNil(VoiceTierInputs.rowForAnsweredDevice(r, auth: .pending, callId: callId))
        XCTAssertNil(VoiceTierInputs.rowForAnsweredDevice(r, auth: .noIdentity(callId: callId), callId: callId))
        XCTAssertNil(VoiceTierInputs.rowForAnsweredDevice(
            r, auth: .authenticated(callId: "99999999-2222-3333-4444-555555555555", key: key), callId: callId))
        XCTAssertNil(VoiceTierInputs.rowForAnsweredDevice(nil, auth: .authenticated(callId: callId, key: key), callId: callId))
    }

    // MARK: the moments of an outgoing call

    /// One moment, the way the app reports it: the device and the row are read from the binding at that moment.
    private func moment(_ binding: VoiceDeviceBinding, pins: [String: VoiceTierTrust], start: Int64) throws -> Int {
        let auth = CallIdentityAuth.authenticated(callId: callId, key: key)
        let resolved = VoiceTierInputs.deviceAndTrust(callId: callId, binding: binding, auth: auth) { device, _ in pins[device] }
        return try tier(resolved.trust, device: resolved.deviceId, auth: auth, start: start)
    }

    func testAnOutgoingCallEndsWithThePinnedTierWhenTheAcceptRevealsTheDeviceAfterTheStart() throws {
        let binding = VoiceDeviceBinding()
        let pins = ["dev-a": row(key: key, pinnedAt: t0)]
        let start = t0 + 25 * hour
        // The check starts with the answer only: the device is not known yet and nothing is reported.
        binding.bind(callId: callId, deviceId: nil)
        binding.noteAnswerSender(callId: callId, deviceId: "dev-a")
        XCTAssertNil(binding.device(forCall: callId))
        // The accept of the same device arrives; the next moment reads it.
        binding.noteAccept(callId: callId, deviceId: "dev-a")
        XCTAssertEqual(binding.device(forCall: callId), "dev-a")
        XCTAssertGreaterThanOrEqual(try moment(binding, pins: pins, start: start), 1)
    }

    func testTheRowOfTheAnsweringDeviceStillNeedsTheKeyThatThisCallVerified() throws {
        let binding = VoiceDeviceBinding()
        binding.noteAnswerSender(callId: callId, deviceId: "dev-a")
        binding.noteAccept(callId: callId, deviceId: "dev-a")
        XCTAssertEqual(try moment(binding, pins: ["dev-a": row(key: otherKey, pinnedAt: t0)], start: t0 + 100 * hour), 0)
        XCTAssertEqual(try moment(binding, pins: [:], start: t0 + 100 * hour), 0, "no row for that device")
    }

    func testADifferentAcceptDeviceLeavesTheMomentAtTierZero() throws {
        let binding = VoiceDeviceBinding()
        binding.noteAnswerSender(callId: callId, deviceId: "dev-a")
        binding.noteAccept(callId: callId, deviceId: "dev-b")
        let pins = ["dev-a": row(key: key, pinnedAt: t0), "dev-b": row(key: key, pinnedAt: t0)]
        XCTAssertEqual(try moment(binding, pins: pins, start: t0 + 100 * hour), 0)
    }

    func testTheAnsweredDevicePinIsWrittenOnlyForTheKeyThatTheHandshakeChecked() {
        XCTAssertTrue(VoiceTierInputs.shouldPinAnsweredDevice(barePinned: nil, authKey: key, existingExact: nil, changePending: false), "first contact")
        XCTAssertTrue(VoiceTierInputs.shouldPinAnsweredDevice(barePinned: key, authKey: key, existingExact: nil, changePending: false), "same key")
        XCTAssertFalse(VoiceTierInputs.shouldPinAnsweredDevice(barePinned: otherKey, authKey: key, existingExact: nil, changePending: false), "refused rotation")
        XCTAssertFalse(VoiceTierInputs.shouldPinAnsweredDevice(barePinned: key, authKey: key, existingExact: nil, changePending: true), "change pending")
        XCTAssertFalse(VoiceTierInputs.shouldPinAnsweredDevice(barePinned: key, authKey: key, existingExact: key, changePending: false), "never replaces")
        XCTAssertFalse(VoiceTierInputs.shouldPinAnsweredDevice(barePinned: nil, authKey: key, existingExact: otherKey, changePending: false), "never replaces")
    }

    func testTheCallFeedsTheMomentsFromTheBindingAndNotFromACopyTakenAtTheStart() throws {
        let app = try VoiceTierInputsTests.source("QAudionApp/AppState.swift")
        XCTAssertFalse(app.contains("call.deviceId"), "no device copy in the call record")
        XCTAssertTrue(app.contains("store.pinExactIfAbsent(contactId: call.peerId, deviceId: device, ed25519Pub: authKey)"))
    }

    // MARK: the app

    func testTheAppFeedsTheAnswerDeviceOnlyToTheVoiceBindingAndNeverToTheIdentityStash() throws {
        let app = try VoiceTierInputsTests.source("QAudionApp/AppState.swift")
        XCTAssertTrue(app.contains("self.voiceDeviceBinding.noteAnswerSender(callId: bound, deviceId: answerSenderDeviceId)"))
        XCTAssertFalse(app.contains("senderDeviceIdByCallId[bound] = "), "the identity check keeps reading only the call_incoming stash")
        XCTAssertTrue(app.contains("VoiceTierInputs.deviceAndTrust(callId: call.callId, binding: binding, auth: auth)"))
    }
}
