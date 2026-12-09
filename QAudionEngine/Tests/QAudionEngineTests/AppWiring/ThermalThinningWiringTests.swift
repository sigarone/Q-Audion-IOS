import XCTest

/// The thermal thinning of the security checks, as source invariants (comments stripped, whitespace collapsed): the cheap
/// speech gate comes before the thermal gate, every monitor reports a result that is not clean so the thinning is
/// suspended, and the voice engine files are not edited for it. The behaviour is tested in `ThermalPressureTests`.
final class ThermalThinningWiringTests: XCTestCase {

    private func repoRoot(file: StaticString = #filePath) throws -> URL {
        var dir = URL(fileURLWithPath: "\(file)")
        for _ in 0..<10 {
            dir = dir.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("QAudionApp/Services/LocalCryptoWipe.swift").path) {
                return dir
            }
        }
        throw XCTSkip("repository root not found")
    }

    private func code(_ relative: String, file: StaticString = #filePath) throws -> String {
        let raw = try String(contentsOf: try repoRoot(file: file).appendingPathComponent(relative), encoding: .utf8)
        let stripped = raw
            .split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            .map { line -> Substring in
                if let r = line.range(of: "//") { return line[line.startIndex..<r.lowerBound] }
                return line
            }
            .joined(separator: "\n")
        return stripped.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func assertOrder(_ text: String, _ first: String, before second: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let a = try XCTUnwrap(text.range(of: first), "marker not found: \(first)", file: file, line: line)
        let b = try XCTUnwrap(text.range(of: second), "marker not found: \(second)", file: file, line: line)
        XCTAssertTrue(a.lowerBound < b.lowerBound, "\(first) must come before \(second)", file: file, line: line)
    }

    private let base = "QAudionEngine/Sources/QAudionEngine/"

    func testTheOwnerMonitorRunsTheSpeechGateBeforeTheThermalGateAndBothBeforeTheEmbedding() throws {
        let monitor = try code(base + "Deepfake/OwnerContinuityMonitor.swift")
        try assertOrder(monitor, "guard speechDetector.speechMs(pcm16k: window) >= Self.minSpeechMs else { return }",
                        before: "guard thermalGate.allow() else { return }")
        try assertOrder(monitor, "guard thermalGate.allow() else { return }", before: "verifier.embed(pcm16k: window)")
        XCTAssertEqual(monitor.components(separatedBy: "thermalGate.allow()").count - 1, 1)
    }

    func testTheOwnerMonitorSuspendsTheThinningOnAnythingButACleanWindow() throws {
        let monitor = try code(base + "Deepfake/OwnerContinuityMonitor.swift")
        XCTAssertTrue(monitor.contains("if case .scored(_, let level) = newState, level != .verified { suspicious = true }"))
        XCTAssertTrue(monitor.contains("thermalGate.pressure.setSuspicious(suspicious, source: \"owner\")"))
        XCTAssertTrue(monitor.contains("thermalGate.pressure.setSuspicious(false, source: \"owner\")"), "released when the call monitor stops")
    }

    func testTheReceivedSpeechCheckSuspendsTheThinningOnAResultBelowGreenOnEitherReading() throws {
        let guardian = try code(base + "Deepfake/GuardianMode.swift")
        let update = "let level = (observing ? shadow : confidence).update(score.alarm)"
        try assertOrder(guardian, update, before: "governor?.pressure.setSuspicious(suspicious, source: \"guardian\")")
        // An observed model (not validated on the audio chain of a call) never suspends the thinning.
        XCTAssertTrue(guardian.contains(
            "let suspicious = !observing && (level != .green || combined < ConfidenceIndex.greenThreshold)"))
        // The result of a run is used only after the epoch check, under the same lock as the reset of a call, and
        // a forced reading that is no new evidence is dropped before anything is touched.
        try assertOrder(guardian, "guard epoch == mine else {", before: update)
        try assertOrder(guardian, "if forced, !Self.forcedCounts(", before: update)
        XCTAssertTrue(guardian.contains("governor?.pressure.setSuspicious(false, source: \"guardian\")"),
                      "released when the call ends")
    }

    func testTheGovernorIsAskedBeforeAWindowIsHandedToTheModel() throws {
        let guardian = try code(base + "Deepfake/GuardianMode.swift")
        try assertOrder(guardian, "let decision = governor.decide()", before: "executor { [weak self] in self?.runInference(")
    }

    func testTheGovernorClampsTheForegroundFloorToTheCap() throws {
        let governor = try code(base + "Integration/BackgroundCpuGovernor.swift")
        XCTAssertTrue(governor.contains("ThermalGrade.maxGapSeconds"))
        XCTAssertTrue(governor.contains("config.thermalDeepFloorSeconds"))
    }
}
