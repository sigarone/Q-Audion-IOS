import XCTest
@testable import QAudionEngine

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// Display-only call work (voice ribbon analysis, spectrum, confidence wave) is
/// skipped while the app is in the background and resumes in the foreground.
final class BackgroundDisplayWorkTests: XCTestCase {

    // MARK: - AppBackgroundFlag

    func testFlagDefaultsToForegroundAndFollowsSet() {
        let flag = AppBackgroundFlag()
        XCTAssertFalse(flag.isInBackground)
        flag.set(isInBackground: true)
        XCTAssertTrue(flag.isInBackground)
        flag.set(isInBackground: false)
        XCTAssertFalse(flag.isInBackground)
    }

    func testFlagIsReadableFromOtherQueuesWhileItIsWritten() {
        let flag = AppBackgroundFlag()
        let done = expectation(description: "readers done")
        done.expectedFulfillmentCount = 4
        for _ in 0..<4 {
            DispatchQueue.global().async {
                for i in 0..<2000 {
                    _ = flag.isInBackground
                    if i % 100 == 0 { flag.set(isInBackground: i % 200 == 0) }
                }
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 10)
        flag.set(isInBackground: true)
        let seen = expectation(description: "seen on another queue")
        DispatchQueue.global().async {
            XCTAssertTrue(flag.isInBackground)
            seen.fulfill()
        }
        wait(for: [seen], timeout: 5)
    }

    func testSetReportsWhetherTheValueChanged() {
        let flag = AppBackgroundFlag()
        XCTAssertFalse(flag.set(isInBackground: false), "already foreground")
        XCTAssertTrue(flag.set(isInBackground: true))
        XCTAssertFalse(flag.set(isInBackground: true), "a repeated notification is not a transition")
        XCTAssertTrue(flag.set(isInBackground: false))
    }

    // MARK: - pause / resume marker

    func testMarkerLinesDistinguishPausedFromRanAtZero() {
        XCTAssertEqual(DisplayWorkMarker.line(background: true), "display bg=1")
        XCTAssertEqual(DisplayWorkMarker.line(background: false), "display bg=0")
    }

    func testAMarkerIsDueOnlyOnATransitionOfTheFlag() {
        // Same rule the app applies: one line per real change, none for a repeated notification.
        let flag = AppBackgroundFlag()
        var lines: [String] = []
        for value in [true, true, false, false, true, false] {
            if flag.set(isInBackground: value) { lines.append(DisplayWorkMarker.line(background: value)) }
        }
        XCTAssertEqual(lines, ["display bg=1", "display bg=0", "display bg=1", "display bg=0"])
    }

    // MARK: - DisplayWorkGate (fake clock)

    func testGateRunsAtItsNormalCadenceInTheForeground() {
        var gate = DisplayWorkGate(minIntervalNs: 66_000_000)
        var runs = 0
        // 20 ms steps for 1 s: one run every 4th step (80 ms >= 66 ms).
        for step in 1...50 {
            if gate.shouldRun(nowNs: UInt64(step) * 20_000_000, isInBackground: false) { runs += 1 }
        }
        XCTAssertEqual(runs, 12)
    }

    func testGateNeverRunsInTheBackgroundAndResumesImmediatelyOnReturn() {
        var gate = DisplayWorkGate(minIntervalNs: 66_000_000)
        XCTAssertTrue(gate.shouldRun(nowNs: 1_000_000_000, isInBackground: false))
        var runsInBackground = 0
        for step in 1...200 {
            if gate.shouldRun(nowNs: 1_000_000_000 + UInt64(step) * 20_000_000, isInBackground: true) {
                runsInBackground += 1
            }
        }
        XCTAssertEqual(runsInBackground, 0)
        // Back in the foreground: the very next call runs (the schedule was not advanced), then the cadence holds.
        let back: UInt64 = 1_000_000_000 + 201 * 20_000_000
        XCTAssertTrue(gate.shouldRun(nowNs: back, isInBackground: false))
        XCTAssertFalse(gate.shouldRun(nowNs: back + 20_000_000, isInBackground: false))
        XCTAssertTrue(gate.shouldRun(nowNs: back + 80_000_000, isInBackground: false))
    }

    // MARK: - QAudionCallIntegration.analyze (through the native-SRTP RX tap)

    /// 20 ms of a 300 Hz tone at 48 kHz, Int16 mono little-endian.
    private func toneFrame(phase: Int) -> Data {
        var out = Data(capacity: 960 * 2)
        for i in 0..<960 {
            let v = Int16(8000 * sin(2 * Double.pi * 300 * Double(phase + i) / 48_000))
            withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    private func feedFrames(_ integration: QAudionCallIntegration, frames: Int) {
        // The RX ring is bounded (drop-oldest): hand the frames over in small batches.
        for n in 0..<frames {
            integration.feedNativeAudioSrtpRxPcm(toneFrame(phase: n * 960))
            if n % 5 == 4 { integration.drainAnalysisForTesting() }
        }
        integration.drainAnalysisForTesting()
        // Spectrum bands are delivered on the main queue.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    /// A demand in which a call screen with its voice gauges is on screen.
    private func screenUp() -> CallDisplayDemand {
        let demand = CallDisplayDemand()
        demand.appeared(.callScreen)
        demand.appeared(.voiceGauges)
        return demand
    }

    func testRibbonAnalysisAndSpectrumRunInTheForeground() {
        let integration = QAudionCallIntegration()
        integration.backgroundFlag = AppBackgroundFlag()
        integration.displayDemand = screenUp()
        let analysis = Counter()
        let spectrum = Counter()
        integration.getVoiceAnalysis().onResult = { _ in analysis.bump() }
        integration.onVoiceSpectrum = { _ in spectrum.bump() }

        feedFrames(integration, frames: 100)   // 2 s of audio

        XCTAssertGreaterThan(analysis.value, 0, "voice analysis must run in the foreground")
        XCTAssertGreaterThan(spectrum.value, 0, "spectrum must run in the foreground")
    }

    func testRibbonAnalysisAndSpectrumStopInTheBackgroundAndResume() {
        let integration = QAudionCallIntegration()
        let flag = AppBackgroundFlag()
        integration.backgroundFlag = flag
        integration.displayDemand = screenUp()
        let analysis = Counter()
        let spectrum = Counter()
        integration.getVoiceAnalysis().onResult = { _ in analysis.bump() }
        integration.onVoiceSpectrum = { _ in spectrum.bump() }

        flag.set(isInBackground: true)
        feedFrames(integration, frames: 100)
        XCTAssertEqual(analysis.value, 0, "no voice analysis in the background")
        XCTAssertEqual(spectrum.value, 0, "no spectrum in the background")

        flag.set(isInBackground: false)
        feedFrames(integration, frames: 100)
        XCTAssertGreaterThan(analysis.value, 0, "voice analysis resumes in the foreground")
        XCTAssertGreaterThan(spectrum.value, 0, "spectrum resumes in the foreground")
    }

    /// The gauges are analysed only while a view shows them and the spectrum only while a call screen is up; with the
    /// phone at the ear neither runs, and both resume when the screen is back.
    func testRibbonAnalysisAndSpectrumFollowWhatIsOnScreen() {
        let integration = QAudionCallIntegration()
        integration.backgroundFlag = AppBackgroundFlag()
        let demand = CallDisplayDemand()
        integration.displayDemand = demand
        let analysis = Counter()
        let spectrum = Counter()
        integration.getVoiceAnalysis().onResult = { _ in analysis.bump() }
        integration.onVoiceSpectrum = { _ in spectrum.bump() }

        feedFrames(integration, frames: 100)
        XCTAssertEqual(analysis.value, 0, "no view shows the gauges")
        XCTAssertEqual(spectrum.value, 0, "no call screen is up")

        demand.appeared(.callScreen)
        feedFrames(integration, frames: 100)
        XCTAssertEqual(analysis.value, 0, "the call screen alone does not ask for the gauges")
        XCTAssertGreaterThan(spectrum.value, 0)

        demand.appeared(.voiceGauges)
        feedFrames(integration, frames: 100)
        XCTAssertGreaterThan(analysis.value, 0)

        demand.screenCovered = true
        let analysisAtEar = analysis.value
        let spectrumAtEar = spectrum.value
        feedFrames(integration, frames: 100)
        XCTAssertEqual(analysis.value, analysisAtEar, "nothing is analysed for a screen that is off")
        XCTAssertEqual(spectrum.value, spectrumAtEar)

        demand.screenCovered = false
        feedFrames(integration, frames: 100)
        XCTAssertGreaterThan(analysis.value, analysisAtEar)
        XCTAssertGreaterThan(spectrum.value, spectrumAtEar)
    }

    /// Under load the spectrum is computed five times a second instead of fifteen.
    func testSpectrumRateUnderLoad() {
        var gate = DisplayWorkGate(minIntervalNs: 66_000_000)
        var normal = 0
        var reduced = 0
        var now: UInt64 = 1_000_000_000
        for _ in 0..<100 {                                  // 2 s of 20 ms frames
            if gate.shouldRun(nowNs: now, isInBackground: false) { normal += 1 }
            now += 20_000_000
        }
        for _ in 0..<100 {
            if gate.shouldRun(nowNs: now, isInBackground: false, minIntervalNs: CallDisplayLoad.reduced.spectrumIntervalNs) {
                reduced += 1
            }
            now += 20_000_000
        }
        XCTAssertEqual(normal, 25, "every fourth 20 ms frame: 12.5 a second on this frame grid")
        XCTAssertEqual(reduced, 10, "five a second")
    }

    // MARK: - App-layer wiring (source invariants: AppState needs a live app to run)

    private func repoSource(_ relative: String) throws -> String {
        var dir = URL(fileURLWithPath: #filePath)
        for _ in 0..<10 {
            dir = dir.deletingLastPathComponent()
            let candidate = dir.appendingPathComponent(relative)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return try String(contentsOf: candidate, encoding: .utf8)
            }
        }
        throw XCTSkip("could not locate \(relative) from \(#filePath)")
    }

    func testTheAppLayerKeepsTheFlagCurrentFromBothLifecycleNotifications() throws {
        let src = try repoSource("QAudionApp/AppState.swift")
        let fg = src.components(separatedBy: "AppBackgroundFlag.shared.set(isInBackground: false)").count - 1
        let bg = src.components(separatedBy: "AppBackgroundFlag.shared.set(isInBackground: true)").count - 1
        XCTAssertEqual(fg, 1, "willEnterForeground must clear the flag")
        XCTAssertEqual(bg, 1, "didEnterBackground must set the flag")
        XCTAssertTrue(src.contains("UIApplication.shared.applicationState == .background"),
                      "the start-up value is read once, on the main thread")
    }

    func testTheAppLogsTheMarkerOnTransitionsInACallAndWhenACallStartsInTheBackground() throws {
        let src = try repoSource("QAudionApp/AppState.swift")
        XCTAssertEqual(src.components(separatedBy: "noteDisplayWorkTransition(changed: flagChanged, background: true)").count - 1, 1)
        XCTAssertEqual(src.components(separatedBy: "noteDisplayWorkTransition(changed: flagChanged, background: false)").count - 1, 1)
        guard let fn = src.range(of: "private func noteDisplayWorkTransition(changed: Bool, background: Bool)") else {
            return XCTFail("transition helper not found")
        }
        let body = String(src[fn.lowerBound...].prefix(300))
        XCTAssertTrue(body.contains("guard changed, isInCall else { return }"), "only on a real change, only in a call")
        XCTAssertTrue(body.contains("DisplayWorkMarker.line(background: background)"))
        guard let sampler = src.range(of: "private func startVoiceConfidenceWaveSampler()") else {
            return XCTFail("sampler not found")
        }
        let head = String(src[sampler.lowerBound...].prefix(500))
        XCTAssertTrue(head.contains("DisplayWorkMarker.line(background: true)"),
                      "a call that starts in the background says so once")
    }

    func testTheConfidenceWaveSamplerSkipsItsTickInTheBackgroundBeforeHoppingToTheMainActor() throws {
        let src = try repoSource("QAudionApp/AppState.swift")
        guard let start = src.range(of: "private func startVoiceConfidenceWaveSampler()") else {
            return XCTFail("sampler not found")
        }
        let body = String(src[start.lowerBound...].prefix(1500))
        guard let guardRange = body.range(of: "if AppBackgroundFlag.shared.isInBackground { return }"),
              let taskRange = body.range(of: "Task { @MainActor") else {
            return XCTFail("background guard or Task hop not found")
        }
        XCTAssertLessThan(guardRange.lowerBound, taskRange.lowerBound,
                          "the guard must come before the per-tick Task is created")
    }
}
