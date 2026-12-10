import XCTest
import Foundation
@testable import QAudionEngine

/// While no model is validated, a call of an account without the diagnostic lines runs no Guardian model at all: no warm-up, no
/// window, no run, nothing published. An account with the diagnostic lines keeps the observation, and the validated-model path
/// is the one it always was.
final class GuardianInertGateTests: XCTestCase {
    private let window = GuardianWindowAccumulator.defaultWindowSamples

    override func tearDown() {
        GuardianInertPolicy.setForceInertProvider { false }
        super.tearDown()
    }

    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var warm = 0, released = 0, scored = 0
        func addWarm() { lock.lock(); warm += 1; lock.unlock() }
        func addRelease() { lock.lock(); released += 1; lock.unlock() }
        func addScore() { lock.lock(); scored += 1; lock.unlock() }
        var warmUps: Int { lock.lock(); defer { lock.unlock() }; return warm }
        var releases: Int { lock.lock(); defer { lock.unlock() }; return released }
        var scores: Int { lock.lock(); defer { lock.unlock() }; return scored }
    }

    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var on: Bool
        init(_ on: Bool) { self.on = on }
        func set(_ value: Bool) { lock.lock(); on = value; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return on }
    }

    private func chunk(from start: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: window * 2)
        for i in 0..<window {
            let bits = UInt16(bitPattern: Int16(8000 * sin(Double(start + i) * 0.05)))
            bytes[2 * i] = UInt8(bits & 0xFF)
            bytes[2 * i + 1] = UInt8(bits >> 8)
        }
        return Data(bytes)
    }

    private func make(counts: Counts, inert: Switch?, sha: String? = nil, validated: Set<String> = []) -> GuardianMode {
        let scorer: GuardianMode.WindowScorer = { _, _ in
            counts.addScore()
            return .scored(GuardianMode.WindowScore(alarm: 0.9, genuine: 0.9))
        }
        let provider: (@Sendable () -> String?)? = sha.map { fixed in { @Sendable () -> String? in fixed } }
        let policy: (@Sendable () -> Bool)? = inert.map { s in { @Sendable () -> Bool in s.get() } }
        return GuardianMode(
            windowScorer: scorer,
            warmUpScorer: { counts.addWarm() },
            releaseScorer: { counts.addRelease() },
            executor: { job in job() },
            nowMs: { 0 },
            modelSha: provider,
            validatedModels: validated,
            inertPolicy: policy)
    }

    // MARK: - The rule

    func testTheRuleTable() {
        // Nothing validated: inert unless the account has the diagnostic lines.
        XCTAssertTrue(GuardianInertPolicy.isInert(validated: [], forceInert: false, diagLinesOn: false))
        XCTAssertFalse(GuardianInertPolicy.isInert(validated: [], forceInert: false, diagLinesOn: true))
        // The remote flag makes it inert for every account, the diagnostic ones too.
        XCTAssertTrue(GuardianInertPolicy.isInert(validated: [], forceInert: true, diagLinesOn: true))
        XCTAssertTrue(GuardianInertPolicy.isInert(validated: [], forceInert: true, diagLinesOn: false))
        // A validated model runs for everyone (the path as it was) unless the flag says otherwise.
        XCTAssertFalse(GuardianInertPolicy.isInert(validated: ["ab"], forceInert: false, diagLinesOn: false))
        XCTAssertFalse(GuardianInertPolicy.isInert(validated: ["ab"], forceInert: false, diagLinesOn: true))
        XCTAssertTrue(GuardianInertPolicy.isInert(validated: ["ab"], forceInert: true, diagLinesOn: false))
    }

    func testTheDiagnosticFlagIsOnlyAskedWhenItCanMatter() {
        var asked = 0
        func diag() -> Bool { asked += 1; return false }
        _ = GuardianInertPolicy.isInert(validated: [], forceInert: true, diagLinesOn: diag())
        _ = GuardianInertPolicy.isInert(validated: ["ab"], forceInert: false, diagLinesOn: diag())
        XCTAssertEqual(asked, 0, "no read of the main-thread flag when force or a validated model already decides")
        _ = GuardianInertPolicy.isInert(validated: [], forceInert: false, diagLinesOn: diag())
        XCTAssertEqual(asked, 1)
    }

    func testTheAllowListIsStillEmptySoTheProductionRuleIsInertUnlessDiagnostic() {
        XCTAssertTrue(GuardianMode.validatedModelSha256.isEmpty)
        // The process default (no app wiring in a test): diagnostic lines off, no force: inert.
        XCTAssertTrue(GuardianInertPolicy.currentlyInert(validated: GuardianMode.validatedModelSha256))
        GuardianInertPolicy.setForceInertProvider { true }
        XCTAssertTrue(GuardianInertPolicy.currentlyInert(validated: GuardianMode.validatedModelSha256))
    }

    func testTheLineIsAWordAndANumber() {
        XCTAssertEqual(GuardianMode.inertLine(inert: true), "[Guardian] inert=1")
        XCTAssertEqual(GuardianMode.inertLine(inert: false), "[Guardian] inert=0")
    }

    // MARK: - An inert call

    func testAnInertCallLoadsNothingScoresNothingAndPublishesNothing() {
        let counts = Counts()
        let guardian = make(counts: counts, inert: Switch(true), sha: "ab12cd34" + String(repeating: "0", count: 56))
        var updated = 0, breakdown = 0, alerts = 0
        guardian.onScoreUpdated = { _ in updated += 1 }
        guardian.onScoreBreakdown = { _, _ in breakdown += 1 }
        guardian.onAlert = { _, _ in alerts += 1 }

        guardian.beginCall()
        XCTAssertTrue(guardian.isInert)
        XCTAssertTrue(guardian.isObserving, "observing: nothing is published, announced or audited")
        XCTAssertEqual(counts.warmUps, 0, "no model load ahead of the first window")

        var g = 0
        for _ in 0..<12 {
            guardian.processFrame(chunk(from: g))
            g += window
        }
        XCTAssertEqual(counts.scores, 0, "no run")
        XCTAssertEqual(guardian.tier1Stats.windowsReady, 0, "no window was even built")
        XCTAssertEqual(guardian.tier1Stats.pendingSamples, 0)
        XCTAssertEqual(updated + breakdown + alerts, 0)
        XCTAssertTrue(guardian.getConfidenceIndex().scoreHistory.isEmpty)

        guardian.endCall()
        XCTAssertEqual(counts.releases, 0, "a model that was never opened is not given back")
        XCTAssertFalse(guardian.isInert, "the state belongs to the call")
    }

    func testAnActiveCallWarmsUpScoresAndReleasesAsBefore() {
        let counts = Counts()
        let guardian = make(counts: counts, inert: Switch(false), sha: nil)
        guardian.beginCall()
        XCTAssertFalse(guardian.isInert)
        XCTAssertEqual(counts.warmUps, 1)
        var g = 0
        for _ in 0..<3 {
            guardian.processFrame(chunk(from: g))
            g += window
        }
        XCTAssertEqual(counts.scores, 3)
        guardian.endCall()
        XCTAssertEqual(counts.releases, 1)
    }

    func testTheDecisionIsTakenAtEveryCallStart() {
        let counts = Counts()
        let flag = Switch(true)
        let guardian = make(counts: counts, inert: flag)
        guardian.beginCall()
        guardian.processFrame(chunk(from: 0))
        XCTAssertEqual(counts.scores, 0)
        guardian.endCall()

        flag.set(false)   // the account got the diagnostic lines (or the flag was lifted) between two calls
        guardian.beginCall()
        guardian.processFrame(chunk(from: 0))
        XCTAssertEqual(counts.scores, 1)
        XCTAssertEqual(counts.warmUps, 1)
        guardian.endCall()
        XCTAssertEqual(counts.releases, 1)

        flag.set(true)
        guardian.beginCall()
        guardian.processFrame(chunk(from: 0))
        XCTAssertEqual(counts.scores, 1, "inert again")
    }

    func testAStartedCallKeepsItsDecisionWhenTheFlagMovesMidCall() {
        let counts = Counts()
        let flag = Switch(false)
        let guardian = make(counts: counts, inert: flag)
        guardian.beginCall()
        flag.set(true)
        guardian.processFrame(chunk(from: 0))
        XCTAssertEqual(counts.scores, 1, "decided once, at the start")
    }

    func testACheckBuiltWithoutAPolicyIsNeverInert() {
        let counts = Counts()
        let guardian = make(counts: counts, inert: nil)
        guardian.beginCall()
        XCTAssertFalse(guardian.isInert)
        XCTAssertEqual(counts.warmUps, 1)
    }

    // MARK: - Source pins (the production wiring)

    private func source(_ path: String) throws -> String {
        try VoiceTierInputsTests.source(path)
    }

    func testTheProductionCheckAsksThePolicyAndTheAppProvidesTheFlag() throws {
        let guardian = try source("QAudionEngine/Sources/QAudionEngine/Deepfake/GuardianMode.swift")
        XCTAssertTrue(guardian.contains("inertPolicy: { GuardianInertPolicy.currentlyInert(validated: GuardianMode.validatedModelSha256) }"))
        XCTAssertTrue(guardian.contains("VoiceProcess.shared.diagLinesOn"))
        let bridge = try source("QAudionApp/Services/VoiceBackgroundTaskBridge.swift")
        XCTAssertTrue(bridge.contains("GuardianInertPolicy.setForceInertProvider { forceInertFlag() }"))
        XCTAssertTrue(bridge.contains("FeatureFlags.bool(\"guardian.force_inert\", false)"))
    }
}
