import XCTest
import Foundation
@testable import QAudionEngine

/// A model whose score is not validated on the audio chain of a call is observed: scored and logged, and driving nothing.
final class GuardianObserveGateTests: XCTestCase {
    private let window = GuardianWindowAccumulator.defaultWindowSamples
    private let shaA = "ab12cd34" + String(repeating: "0", count: 56)

    private func chunk(from start: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: window * 2)
        for i in 0..<window {
            let bits = UInt16(bitPattern: Int16(8000 * sin(Double(start + i) * 0.05)))
            bytes[2 * i] = UInt8(bits & 0xFF)
            bytes[2 * i + 1] = UInt8(bits >> 8)
        }
        return Data(bytes)
    }

    private func make(sha: String?, validated: Set<String>, gated: Bool = true) -> GuardianMode {
        let provider: (@Sendable () -> String?)?
        if gated {
            let fixed: String? = sha
            provider = { @Sendable () -> String? in fixed }
        } else {
            provider = nil
        }
        let scorer: GuardianMode.WindowScorer = { _, _ in .scored(GuardianMode.WindowScore(alarm: 0, genuine: 0)) }
        let executor: GuardianMode.Executor = { job in job() }
        return GuardianMode(
            windowScorer: scorer, executor: executor, nowMs: { 0 },
            modelSha: provider, validatedModels: validated)
    }

    private struct Seen { var updated = 0, breakdown = 0, alerts = 0 }

    private func run(_ guardian: GuardianMode, windows: Int) -> Seen {
        var seen = Seen()
        guardian.onScoreUpdated = { _ in seen.updated += 1 }
        guardian.onScoreBreakdown = { _, _ in seen.breakdown += 1 }
        guardian.onAlert = { _, _ in seen.alerts += 1 }
        var g = 0
        for _ in 0..<windows {
            guardian.processFrame(chunk(from: g))
            g += window
        }
        return seen
    }

    func testTheAllowListIsEmptyForNow() {
        XCTAssertTrue(GuardianMode.validatedModelSha256.isEmpty)
    }

    func testAnUnvalidatedModelDrivesNeitherTheAlertNorTheBadgeNorTheRekey() {
        let guardian = make(sha: shaA, validated: [])
        let seen = run(guardian, windows: 12)
        XCTAssertEqual(guardian.tier1Stats.inferences, 12, "the score is computed")
        XCTAssertEqual(seen.updated, 0, "no re-key period and no announce")
        XCTAssertEqual(seen.breakdown, 0, "no badge")
        XCTAssertEqual(seen.alerts, 0, "no alert, however low and however long")
        XCTAssertTrue(guardian.getConfidenceIndex().scoreHistory.isEmpty, "the wave of the call screen is not fed")
    }

    func testAValidatedModelEnforcesAsBefore() {
        let guardian = make(sha: shaA, validated: [shaA])
        let seen = run(guardian, windows: 12)
        XCTAssertEqual(seen.updated, 12)
        XCTAssertEqual(seen.breakdown, 12)
        XCTAssertGreaterThanOrEqual(seen.alerts, 1)
        XCTAssertEqual(guardian.getConfidenceIndex().scoreHistory.count, 12)
    }

    func testNoModelHashIsObservedAndACheckWithoutAGateAlwaysEnforces() {
        XCTAssertEqual(run(make(sha: nil, validated: []), windows: 6).updated, 0, "a model with no known hash is not validated")
        XCTAssertEqual(run(make(sha: nil, validated: [], gated: false), windows: 6).updated, 6, "injected scorers enforce")
    }

    func testTheModeIsDecidedByTheHashAndTheLineNamesItBriefly() {
        XCTAssertTrue(GuardianMode.isObserving(sha: shaA, gated: true, validated: []))
        XCTAssertFalse(GuardianMode.isObserving(sha: shaA.uppercased(), gated: true, validated: [shaA]), "case does not matter")
        XCTAssertFalse(GuardianMode.isObserving(sha: shaA, gated: false, validated: []))
        XCTAssertEqual(GuardianMode.modeLine(observing: true, sha: shaA), "[Guardian] observe=1 id=ab12cd34")
        XCTAssertEqual(GuardianMode.modeLine(observing: false, sha: shaA), "[Guardian] observe=0 id=ab12cd34")
        XCTAssertEqual(GuardianMode.modeLine(observing: true, sha: nil), "[Guardian] observe=1 id=none")
        XCTAssertEqual(GuardianMode.observedLine(alarm: 0.971, index: 0.455), "[Guardian] observe=1 alarm=97 idx=46")
    }

    func testTheShippedModelsAreObservedUntilValidated() throws {
        // the two bundled models are known by hash and none is in the allow-list
        let manager = ModelManager()
        XCTAssertNil(manager.activeModelSha256, "nothing loaded, no hash")
        XCTAssertTrue(GuardianMode.isObserving(sha: "ec3468a2bbfb82f0385f3a024319424990c883363b273d734557368c8f04c78e", gated: true,
                                               validated: GuardianMode.validatedModelSha256))
        XCTAssertTrue(GuardianMode.isObserving(sha: "3a675ee542eccedaf1535e8298285986b99858ebafe46caa22aa3d23aae20a0b", gated: true,
                                               validated: GuardianMode.validatedModelSha256))
    }

    // MARK: how each bundled model is read

    /// The base model ends in a sigmoid: its output is P(genuine) (label 1 = genuine, higher = more genuine) and must not go through
    /// a second sigmoid, which squashed every reading to 0.50-0.73 and so to "genuine" after the calibration.
    func testTheBaseModelOutputIsReadAsAProbabilityAndTheOtherAsALogit() throws {
        let base = "ec3468a2bbfb82f0385f3a024319424990c883363b273d734557368c8f04c78e"
        let small = "3a675ee542eccedaf1535e8298285986b99858ebafe46caa22aa3d23aae20a0b"
        XCTAssertTrue(ModelManager.outputIsProbability(sha: base))
        XCTAssertTrue(ModelManager.outputIsProbability(sha: base.uppercased()))
        XCTAssertFalse(ModelManager.outputIsProbability(sha: small))
        XCTAssertFalse(ModelManager.outputIsProbability(sha: nil), "an unknown model is read as a logit")
        let low = try XCTUnwrap(VoiceprintAnalyzer.windowScore(probabilityOfGenuine: 0.05))
        XCTAssertLessThan(low.alarm, 0.5)
        XCTAssertEqual(low.genuine, 0.05, accuracy: 1e-6)
        let high = try XCTUnwrap(VoiceprintAnalyzer.windowScore(probabilityOfGenuine: 0.9))
        XCTAssertEqual(high.alarm, VoiceprintAnalyzer.calibrate(0.9), accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(VoiceprintAnalyzer.windowScore(probabilityOfGenuine: 1.7)).genuine, 1, "clamped")
        XCTAssertEqual(try XCTUnwrap(VoiceprintAnalyzer.windowScore(probabilityOfGenuine: -0.2)).alarm, 0)
        XCTAssertNil(VoiceprintAnalyzer.windowScore(probabilityOfGenuine: .nan))
        // the same number read as a logit is what hid the score: 0.05 as a logit is "genuine" after the calibration
        let asLogit = try XCTUnwrap(VoiceprintAnalyzer.windowScore(bonafide: 0.05, spoof: 0))
        XCTAssertGreaterThan(asLogit.alarm, 0.9)
    }

    // MARK: what an observing phone does not let in, and what it does not log

    func testTheStateOfTheGateIsPublicForTheAppAndOnlyTheGatedFormIsBuilt() throws {
        XCTAssertTrue(make(sha: shaA, validated: []).isObserving)
        XCTAssertFalse(make(sha: shaA, validated: [shaA]).isObserving)
        XCTAssertFalse(make(sha: nil, validated: [], gated: false).isObserving)
        // every GuardianMode( outside comments in the sources is the no-argument (gated) form
        var dir = URL(fileURLWithPath: "\(#filePath)")
        var root: URL?
        for _ in 0..<10 {
            dir = dir.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("QAudionEngine/Sources/QAudionEngine").path) { root = dir; break }
        }
        let repo = try XCTUnwrap(root)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: repo.appendingPathComponent("QAudionEngine/Sources/QAudionEngine"), includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var found = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                var rest = Substring(line)
                while let r = rest.range(of: "GuardianMode(") {
                    let before = rest[..<r.lowerBound]
                    let isType = before.hasSuffix("class ") || before.hasSuffix("init") || before.hasSuffix("convenience ")
                    if !isType {
                        found += 1
                        if !rest[r.upperBound...].hasPrefix(")") { offenders.append(url.lastPathComponent) }
                    }
                    rest = rest[r.upperBound...]
                }
            }
        }
        XCTAssertGreaterThan(found, 0)
        XCTAssertEqual(offenders, [], "a GuardianMode built with arguments has no model gate")
    }

    func testTheAppIgnoresReceivedAnnouncesWhileObservingAndLogsPerWindowValuesOnlyWhereDiagnosticLinesAreOn() throws {
        let app = try VoiceTierInputsTests.source("QAudionApp/AppState.swift")
        let start = try XCTUnwrap(app.range(of: "case .voiceConfidence(let callId, let sealedPayload):"))
        let end = try XCTUnwrap(app.range(of: "case .fpSet(let callId, _):", range: start.upperBound..<app.endIndex))
        let body = String(app[start.lowerBound..<end.lowerBound])
        let guardAt = try XCTUnwrap(body.range(of: "if callService.callIntegration?.getGuardianMode().isObserving ?? true {"))
        let effectAt = try XCTUnwrap(body.range(of: "reKeyScheduler.observeConfidence(combined)"))
        let openAt = try XCTUnwrap(body.range(of: "VoiceConfidenceAnnounceCipher.open("))
        let replayAt = try XCTUnwrap(body.range(of: "guard announce.seq > vcaLastSeenPeerSeq else {"))
        let advanceAt = try XCTUnwrap(body.range(of: "vcaLastSeenPeerSeq = announce.seq"))
        XCTAssertLessThan(openAt.lowerBound, guardAt.lowerBound, "the open still runs while observing")
        XCTAssertLessThan(replayAt.lowerBound, guardAt.lowerBound, "so does the replay check")
        XCTAssertLessThan(advanceAt.lowerBound, guardAt.lowerBound, "and the sequence advances")
        XCTAssertLessThan(guardAt.lowerBound, effectAt.lowerBound)
        XCTAssertTrue(body.contains("vcaIgnoredWhileObserving += 1"))
        let analyzer = try VoiceTierInputsTests.source("QAudionEngine/Sources/QAudionEngine/Deepfake/VoiceprintAnalyzer.swift")
        let hashAt = try XCTUnwrap(analyzer.range(of: "let isProbability = ModelManager.outputIsProbability(sha: modelManager.activeModelSha256)"))
        let runAt = try XCTUnwrap(analyzer.range(of: "try modelManager.runLogits(waveform: input16k)"))
        XCTAssertLessThan(hashAt.lowerBound, runAt.lowerBound, "the hash is read before the run")
        XCTAssertTrue(body.contains("\"[Guardian] observe=1 ignored n="))
        XCTAssertTrue(app.contains("if VoiceDiagLines.isOn {\n                RTLog.info(\n                    \"rekey\",\n                    \"guardian3sig df=\""))
        let guardian = try VoiceTierInputsTests.source("QAudionEngine/Sources/QAudionEngine/Deepfake/GuardianMode.swift")
        XCTAssertTrue(guardian.contains("if Self.isLogged(s.inferences) { Self.printObserved(alarm: score.alarm, index: combined) }"))
        XCTAssertTrue(guardian.contains("guard VoiceProcess.shared.diagLinesOn else { return }"))
    }
}
