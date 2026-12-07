import XCTest

/// Source invariants (comments stripped, whitespace collapsed) of the work a call does around its audio: what is
/// polled, what is published and what is animated. The rules themselves are tested where they live
/// (`KeptLookupTests`, `CallResourceUsageTests`, `BackgroundDisplayWorkTests`, `NativeLogLinesTests`).
final class CallWorkWiringTests: XCTestCase {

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

    private func count(_ needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private let engine = "QAudionEngine/Sources/QAudionEngine/"

    // MARK: statistics

    func testTheVoicePollKeepsItsEndpointsAndDropsThemWhenTheNegotiationCanHaveChanged() throws {
        let pc = try code(engine + "WebRTC/QAudionPeerConnection.swift")
        XCTAssertTrue(pc.contains("guard let pair = voicePollEndpoints.pair(lookUp: {"))
        XCTAssertEqual(count("pc.transceivers.filter { $0.mediaType == .audio }", in: pc), 2,
                       "the poll lists the transceivers in its lookup only (the other site is the activation of the audio path)")
        XCTAssertTrue(pc.contains(
            "didChange stateChanged: RTCSignalingState) { voicePollEndpoints.invalidate()"))
        XCTAssertTrue(pc.contains("statsGate.close() voicePollEndpoints.invalidate()"))
        XCTAssertTrue(pc.contains("if !rows.contains(where: { $0.type == \"inbound-rtp\" }) { endpoints.invalidate() }"))
    }

    func testTheVideoStatisticsPollStartsOnlyForVideo() throws {
        let controller = try code(engine + "WebRTC/QAudionWebRtcCallController.swift")
        XCTAssertEqual(count("startVideoStatsTelemetry()", in: controller), 5,
                       "the definition, the two upgrade paths, and the two guarded starts")
        XCTAssertTrue(controller.contains(
            "if VideoStatsPolicy.wanted( hasLocalVideoTrack: peerConnection?.hasLocalVideoTrack() ?? false, videoTxBytes: -1,"
                + " videoRxBytes: -1) { startVideoStatsTelemetry() }"))
        XCTAssertTrue(controller.contains(
            "if VideoStatsPolicy.wanted( hasLocalVideoTrack: false, videoTxBytes: videoTxBytesTotal, videoRxBytes: videoRxBytesTotal)"
                + " { DispatchQueue.main.async { [weak self] in self?.startVideoStatsTelemetry() } }"))
    }

    func testEveryStatisticsRequestIsCounted() throws {
        let gate = try code(engine + "WebRTC/PeerConnectionStatsGate.swift")
        XCTAssertTrue(gate.contains("completion: @escaping (Report, Stamp) -> Void ) { CallWorkMeter.shared.count(.statsRequests)"))
    }

    // MARK: one model session each

    func testTheReceivedSpeechCheckHasOneModelOwnerAndIsReleasedWithTheCall() throws {
        let guardian = try code(engine + "Deepfake/GuardianMode.swift")
        XCTAssertTrue(guardian.contains("let analyzer = VoiceprintAnalyzer.shared"))
        XCTAssertTrue(guardian.contains("releaseScorer: { analyzer.release() }"))
        let integration = try code(engine + "Integration/QAudionCallIntegration.swift")
        XCTAssertTrue(integration.contains(
            "guardianMode.endCall() voiceModelQueue.async { CamPlusSpeakerEmbedder.shared.endUse()"
                + " SileroWindowSpeechDetector.shared.releaseModel() }"))
        XCTAssertTrue(integration.contains("if first { voiceModelQueue.async { CamPlusSpeakerEmbedder.shared.beginUse() } }"))
        XCTAssertFalse(integration.contains("ContactVoiceVerifier"))
        let app = try code("QAudionApp/AppState.swift")
        XCTAssertTrue(app.contains("DispatchQueue.global(qos: .utility).async { VoiceprintAnalyzer.shared.release() }"),
                      "never on the main thread: the release can wait for a load")
        let manager = try code(engine + "Deepfake/ModelManager.swift")
        XCTAssertFalse(manager.contains("appendCoreMLExecutionProvider"), "one provider: no partitioned graph")
        XCTAssertEqual(count("ORTSession(", in: manager), 1)
    }

    func testTheSpeakerModelAndTheSpeechDetectorHaveOneSessionEach() throws {
        let owner = try code(engine + "Deepfake/CamPlusSpeakerEmbedder.swift")
        XCTAssertFalse(owner.contains("ORTSession("), "the microphone monitor runs on the shared session")
        XCTAssertTrue(owner.contains("SpeakerModel.embedder(expectedSha256: Self.trustedHash)"))
        let process = try code(engine + "Voice/VoiceProcess.swift")
        XCTAssertFalse(process.contains("OrtCamPlusEmbedder.load("), "the engine does not load the model when a call starts")
        XCTAssertTrue(process.contains("model: SharedSpeakerEmbedder(expectedSha256: b.scoring.model.embedderSha256)"))
        XCTAssertTrue(process.contains("if users == 0 { SpeakerModel.shared.retain() }"))
        XCTAssertTrue(process.contains("if hadUser { SpeakerModel.shared.release() }"))
        let vad = try code(engine + "Voice/VoiceSileroVad.swift")
        XCTAssertEqual(count("ORTSession(", in: vad), 1, "created in the shared session type only")
        XCTAssertTrue(vad.contains("guard let box = shared.get({ try SpeechDetectorSession(modelURL: modelURL) })"))
    }

    // MARK: the screen

    func testTheSpectrumIsNotPublishedAndTheWaveHistoryOnlyWhenItChanges() throws {
        let app = try code("QAudionApp/AppState.swift")
        XCTAssertFalse(app.contains("@Published var voiceSpectrum"))
        XCTAssertTrue(app.contains("var voiceSpectrum: [Float]? { get { callSpectrumFeed.bands } set { callSpectrumFeed.bands = newValue } }"))
        XCTAssertTrue(app.contains("if history != self.voiceConfidenceHistory { self.voiceConfidenceHistory = history }"))
        let live = try code("QAudionApp/Views/Call/LiveInCallScreen.swift")
        XCTAssertTrue(live.contains("voiceSpectrumFeed: appState.callSpectrumFeed,"))
        XCTAssertTrue(live.contains(".reportsCallSurface(.callScreen)"))
    }

    func testTheDecorativeAnimationsFollowThePausedFlagAndTheBackgroundDrawsNothingPerFrame() throws {
        let screen = try code("QAudionApp/Views/Call/InCallScreen.swift")
        XCTAssertFalse(screen.contains("paused: reduceMotion"), "every timeline of the screen follows animationsPaused")
        XCTAssertEqual(count("TimelineView(.animation(paused: animationsPaused", in: screen), 3)
        XCTAssertTrue(screen.contains("private var animationsPaused: Bool { reduceMotion || displayLoad.animationsPaused }"))
        XCTAssertTrue(screen.contains("if let bands = voiceSpectrumFeed?.bands ?? voiceSpectrum {"))
        XCTAssertEqual(count(".reportsCallSurface(.voiceGauges)", in: screen), 2, "the ribbon and the security sheet")
        let background = try code("QAudionApp/Views/Call/Components/CallMeshBackground.swift")
        XCTAssertFalse(background.contains("TimelineView"))
        XCTAssertFalse(background.contains("Canvas"))
        XCTAssertTrue(background.contains("CABasicAnimation(keyPath: \"position\")"))
    }

    func testDisplayOnlyAudioWorkFollowsWhatIsOnScreen() throws {
        let integration = try code(engine + "Integration/QAudionCallIntegration.swift")
        XCTAssertTrue(integration.contains("let gaugesShown = !inBackground && displayDemand.voiceGaugesVisible"))
        XCTAssertTrue(integration.contains("if let spectrumSink = onVoiceSpectrum, displayDemand.callScreenVisible {"))
        XCTAssertTrue(integration.contains(
            "let interval = load == .reduced ? load.spectrumIntervalNs : spectrumGate.minIntervalNs"))
    }

    // MARK: the log

    func testTheTeeDropsTheLibraryCopiesBeforeAnyOtherWorkAndCountsItsLines() throws {
        let sink = try code("QAudionApp/Services/RuntimeLogSink.swift")
        let handler = try XCTUnwrap(sink.range(of: "let lines = assembler.lines(from: buf[0..<n])"))
        let rest = String(sink[handler.lowerBound...])
        let drop = try XCTUnwrap(rest.range(of: "} else if NativeLogLines.isDirectCopy(line) { continue }"))
        let mirror = try XCTUnwrap(rest.range(of: "if StdoutTeeLines.isOwnOSLogMirror(line) { continue }"))
        let redact = try XCTUnwrap(rest.range(of: "RuntimeLogSink.redact(line)"))
        XCTAssertTrue(drop.lowerBound < mirror.lowerBound)
        XCTAssertTrue(mirror.lowerBound < redact.lowerBound)
        XCTAssertTrue(rest.contains("CallWorkMeter.shared.count(.outputLines, lines.count)"))
        let factory = try code(engine + "WebRTC/QAudionPeerConnectionFactory.swift")
        XCTAssertTrue(factory.contains("warnings.severity = .warning"))
        XCTAssertTrue(factory.contains("if let line = NativeLogLines.marked(message) { print(line) }"))
    }
}
