import XCTest
@testable import QAudionEngine

// MARK: - Fake links

final class FakePublisherLink: GroupPublisherLink, @unchecked Sendable {
    var onCandidate: ((GroupIceCandidate?) -> Void)?
    var onState: ((GroupPcState) -> Void)?
    private let lock = NSLock()
    private var log: [String] = []
    var offerSdp = FakeJanusServer.sdp(setup: "a=setup:actpass")
    var observation: GroupTransportPolicy.Observed? = FakePublisherLink.goodTransport
    var failStart: Error?
    private var _stats: GroupPublisherStats?
    private var _fallbacks = 0

    /// What `outboundStats()` reports (nil = no stats), settable from the test.
    var stats: GroupPublisherStats? {
        get { lock.lock(); defer { lock.unlock() }; return _stats }
        set { lock.lock(); _stats = newValue; lock.unlock() }
    }

    /// How many times the session asked for the single-layer fallback.
    var fallbackCount: Int { lock.lock(); defer { lock.unlock() }; return _fallbacks }

    static let goodTransport = GroupTransportPolicy.Observed(
        tlsVersion: "FEFC", dtlsCipher: "TLS_AES_256_GCM_SHA384", srtpCipher: "AEAD_AES_256_GCM", candidateType: "host")

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    private func record(_ entry: String) {
        lock.lock(); log.append(entry); lock.unlock()
    }

    func start() async throws {
        record("start")
        if let error = failStart { throw error }
    }

    func createOffer(iceRestart: Bool) async throws -> String {
        record(iceRestart ? "offer-restart" : "offer")
        return offerSdp
    }

    func applyAnswer(_ sdp: String) async throws { record("answer") }
    func outboundStats() async -> GroupPublisherStats? { stats }
    func fallBackToSingleLayer() { lock.lock(); _fallbacks += 1; lock.unlock() }
    func transportObservation() async -> GroupTransportPolicy.Observed? { observation }
    func addRemoteCandidate(_ candidate: GroupIceCandidate?) async { record("remote-candidate") }
    func updateIceServers(_ servers: [GroupCallWire.IceServer]) { record("ice=\(servers.first?.username ?? "")") }
    func close() { record("close") }
}

final class FakeSubscriberLink: GroupSubscriberLink, @unchecked Sendable {
    var onCandidate: ((GroupIceCandidate?) -> Void)?
    var onState: ((GroupPcState) -> Void)?
    private let lock = NSLock()
    private var log: [String] = []
    private var _offers: [[VideoRoomStream]] = []
    var observation: GroupTransportPolicy.Observed? = FakePublisherLink.goodTransport
    var stats: GroupSubscriberStats?
    var answerSdp = FakeJanusServer.sdp(setup: "a=setup:passive")

    var calls: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    var acceptedStreams: [[VideoRoomStream]] {
        lock.lock(); defer { lock.unlock() }
        return _offers
    }

    private func record(_ entry: String) {
        lock.lock(); log.append(entry); lock.unlock()
    }

    func start() async throws { record("start") }

    func acceptOffer(_ sdp: String, streams: [VideoRoomStream]) async throws -> String {
        record("offer")
        lock.withLock { _offers.append(streams) }
        return answerSdp
    }

    func inboundStats() async -> GroupSubscriberStats? { stats }
    func transportObservation() async -> GroupTransportPolicy.Observed? { observation }
    func addRemoteCandidate(_ candidate: GroupIceCandidate?) async { record("remote-candidate") }
    func updateIceServers(_ servers: [GroupCallWire.IceServer]) { record("ice=\(servers.first?.username ?? "")") }
    func close() { record("close") }
}

// MARK: - Harness

final class SessionHarness: @unchecked Sendable {
    let server: FakeJanusServer
    let publisher: FakePublisherLink
    let subscriber: FakeSubscriberLink
    let session: GroupMediaSession
    let policy: GroupLayerPolicy
    private let lock = NSLock()
    private var _events: [GroupMediaSession.Event] = []

    init(publishersOnJoin: [[String: Any]] = [], config: GroupMediaSession.Config? = nil, timeout: Double = 0.4,
         fingerprintPair: String = FakeJanusServer.fingerprintPair, layerPolicy: GroupLayerPolicy? = nil) {
        let serverLocal = FakeJanusServer()
        let publisherLocal = FakePublisherLink()
        let subscriberLocal = FakeSubscriberLink()
        let policyLocal = layerPolicy ?? GroupLayerPolicy()
        serverLocal.publishersOnJoin = publishersOnJoin
        var janusConfig = JanusClient.Config()
        janusConfig.requestTimeoutSeconds = timeout
        let janus = JanusClient(config: janusConfig, makeSocket: { serverLocal }, token: { "tok" })
        let room = VideoRoomClient(janus: janus, room: GroupCallFixtures.room, pseudonym: GroupCallFixtures.pseudoA,
                                   joinToken: GroupCallFixtures.joinToken)
        var sessionConfig = config ?? GroupMediaSession.Config()
        if config == nil {
            sessionConfig.reconnectBackoffSeconds = [0.05, 0.05]
            sessionConfig.restartWatchdogSeconds = 0.3
            sessionConfig.statsIntervalSeconds = 0.05
            sessionConfig.transportCheckAttempts = 3
            sessionConfig.transportCheckIntervalMs = 10
            sessionConfig.debounceMs = 10
        }
        server = serverLocal
        publisher = publisherLocal
        subscriber = subscriberLocal
        policy = policyLocal
        session = GroupMediaSession(
            janus: janus, room: room, publisher: publisherLocal,
            makeSubscriber: { subscriberLocal },
            dtlsFingerprint: GroupCallFixtures.fingerprint(fingerprintPair),
            layerPolicy: policyLocal, config: sessionConfig)
        session.onEvent = { [weak self] event in
            guard let self = self else { return }
            self.lock.lock(); self._events.append(event); self.lock.unlock()
        }
    }

    var events: [GroupMediaSession.Event] {
        lock.lock(); defer { lock.unlock() }
        return _events
    }

    func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func lastPublishers() -> [VideoRoomPublisher]? {
        for event in events.reversed() { if case .remotePublishers(let list) = event { return list } }
        return nil
    }

    func telemetryKinds() -> [String] {
        events.compactMap { if case .telemetry(let item) = $0 { return item.kind } else { return nil } }
    }

    /// The `GroupDiagnostics` lines the session handed to the controller.
    func diagLines() -> [String] {
        events.compactMap { event -> String? in
            guard case .telemetry(let item) = event, item.kind == GroupTelemetry.Kind.diagLine else { return nil }
            return item.attrs["line"] as? String
        }
    }

    func rejoinReasons() -> [String] {
        events.compactMap { if case .needsRejoin(let reason) = $0 { return reason } else { return nil } }
    }

    func failures() -> [GroupMediaSession.Failure] {
        events.compactMap { if case .failed(let failure) = $0 { return failure } else { return nil } }
    }
}

// MARK: - Tests

final class GroupMediaSessionTests: XCTestCase {

    private let bob = GroupCallFixtures.pseudoB
    private let carol = GroupCallFixtures.pseudoC

    private func bobStreams() -> [(feed: String, feedMid: String, type: String, mid: String)] {
        [(feed: bob, feedMid: "0", type: "audio", mid: "0"), (feed: bob, feedMid: "1", type: "video", mid: "1")]
    }

    // MARK: bring-up

    func testStartRunsTheSpecSequenceCreateAttachJoinPublish() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        let janusKinds = h.server.requests.compactMap { $0["janus"] as? String }
        XCTAssertEqual(Array(janusKinds.prefix(4)), ["create", "attach", "message", "message"])
        XCTAssertEqual(h.server.pluginRequests, ["join", "publish"])
        XCTAssertEqual(h.publisher.calls, ["start", "offer", "answer"], "PC and cryptors exist BEFORE the offer is created")
        XCTAssertEqual(h.session.currentState, .active)
        h.session.close()
    }

    func testJoinAsPublisherCarriesRoomPseudonymAndJoinToken() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        let join = try XCTUnwrap(h.server.bodies(for: "join").first)
        XCTAssertEqual(join["ptype"] as? String, "publisher")
        XCTAssertEqual(join["room"] as? String, GroupCallFixtures.room)
        XCTAssertEqual(join["id"] as? String, GroupCallFixtures.pseudoA)
        XCTAssertEqual(join["display"] as? String, GroupCallFixtures.pseudoA)
        XCTAssertEqual(join["token"] as? String, GroupCallFixtures.joinToken)
        h.session.close()
    }

    func testPublishCarriesE2eeFlagCameraDescriptionAndTheOffer() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        let publish = try XCTUnwrap(h.server.bodies(for: "publish").first)
        XCTAssertNil(publish["e2ee"], "the flag belongs on the JSEP object, not in the body (spec 11)")
        XCTAssertEqual(publish["audio"] as? Bool, true)
        XCTAssertEqual(publish["video"] as? Bool, true)
        let descriptions = try XCTUnwrap(publish["descriptions"] as? [[String: String]])
        XCTAssertEqual(descriptions, [["mid": "1", "description": "camera"]])
        let jsep = try XCTUnwrap(h.server.jsep(for: "publish").first)
        XCTAssertEqual(jsep["type"] as? String, "offer")
        XCTAssertEqual(jsep["sdp"] as? String, h.publisher.offerSdp)
        XCTAssertEqual(jsep["e2ee"] as? Bool, true, "spec 11: e2ee:true on the JSEP object")
        h.session.close()
    }

    func testPublishDeclaresTheAscendingRidOrderOfTheSimulcastLayers() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        XCTAssertEqual(h.server.jsep(for: "publish").first?["rid_order"] as? String, "lmh", "spec 11: rid_order on the publish JSEP")
        XCTAssertNil(h.server.bodies(for: "publish").first?["rid_order"])
        h.session.close()
    }

    func testAnActiveFalseStreamIsADisabledStream() {
        let removed = VideoRoomStream.parse(["type": "video", "mid": "3", "feed_id": "x", "feed_mid": "1", "active": false])
        XCTAssertEqual(removed?.disabled, true)
        let live = VideoRoomStream.parse(["type": "video", "mid": "3", "feed_id": "x", "feed_mid": "1", "active": true])
        XCTAssertEqual(live?.disabled, false)
        XCTAssertEqual(VideoRoomStream.parse(["type": "audio", "mid": "0", "feed_id": "x", "feed_mid": "0"])?.disabled, false)
    }

    func testAudioOnlyCallPublishesWithVideoOff() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: false)
        XCTAssertEqual(h.server.bodies(for: "publish").first?["video"] as? Bool, false)
        h.session.close()
    }

    func testAPublishAnswerWithAnotherFingerprintIsRefusedAndEverythingClosed() async {
        let h = SessionHarness()
        h.server.publishAnswerSdp = FakeJanusServer.sdp(setup: "a=setup:active", fingerprintPair: "CD")
        do {
            try await h.session.start(publishVideo: true)
            XCTFail("must refuse")
        } catch {
            XCTAssertEqual(error as? GroupMediaSession.Failure, .dtlsPinMismatch(pc: .pub))
        }
        XCTAssertFalse(h.publisher.calls.contains("answer"), "the answer is never applied")
        XCTAssertTrue(h.publisher.calls.contains("close"))
        XCTAssertTrue(h.server.closedByClient)
        XCTAssertTrue(h.telemetryKinds().contains(GroupTelemetry.Kind.dtlsPinMismatch))
        XCTAssertEqual(h.session.currentState, .closed)
    }

    func testTheEndToEndTokenIsSentOnEveryRequest() async throws {
        let h = SessionHarness()
        h.server.requireToken = "tok"
        try await h.session.start(publishVideo: true)
        XCTAssertTrue(h.server.requests.allSatisfy { ($0["token"] as? String) == "tok" })
        h.session.close()
    }

    // MARK: subscriptions

    func testExistingPublishersAreSubscribedThroughOneMultistreamSubscriberHandle() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        let ok = await h.waitUntil { h.subscriber.acceptedStreams.count == 1 && h.server.pluginRequests.contains("start") }
        XCTAssertTrue(ok)
        let join = try XCTUnwrap(h.server.bodies(for: "join").last)
        XCTAssertEqual(join["ptype"] as? String, "subscriber")
        XCTAssertEqual((join["private_id"] as? NSNumber)?.int64Value, 4242)
        XCTAssertNil(join["token"], "the subscriber join needs only the private id")
        let streams = try XCTUnwrap(join["streams"] as? [[String: Any]])
        XCTAssertEqual(Set(streams.compactMap { $0["mid"] as? String }), ["0", "1"])
        XCTAssertTrue(streams.allSatisfy { ($0["feed"] as? String) == bob })
        let start = try XCTUnwrap(h.server.jsep(for: "start").first)
        XCTAssertEqual(start["type"] as? String, "answer")
        XCTAssertEqual(h.subscriber.acceptedStreams[0].map { $0.mid }.sorted(), ["0", "1"])
        XCTAssertEqual(h.subscriber.acceptedStreams[0].first?.feedId, bob)
        h.session.close()
    }

    func testANewPublisherEventTriggersASubscribeNotASecondJoin() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.server.subscriberStreams += [(feed: carol, feedMid: "0", type: "audio", mid: "2"), (feed: carol, feedMid: "1", type: "video", mid: "3")]
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom",
                                      "data": ["videoroom": "event", "room": "r", "publishers": [FakeJanusServer.publisher(id: carol)]]]])
        let ok = await h.waitUntil { h.server.pluginRequests.filter { $0 == "subscribe" }.count == 1 }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.server.bodies(for: "join").count, 2, "publisher join + ONE subscriber join")
        let subscribe = try XCTUnwrap(h.server.bodies(for: "subscribe").first)
        let streams = try XCTUnwrap(subscribe["streams"] as? [[String: Any]])
        XCTAssertTrue(streams.allSatisfy { ($0["feed"] as? String) == carol })
        XCTAssertEqual(h.subscriber.calls.filter { $0 == "start" }.count, 1, "one subscriber PeerConnection")
        h.session.close()
    }

    func testACallWithoutPublishersNeverCreatesTheSubscriberPeerConnection() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(h.subscriber.calls.isEmpty)
        XCTAssertEqual(h.server.pluginRequests, ["join", "publish"])
        h.session.close()
    }

    func testARemovedStreamComingBackAsActiveFalseIsForgottenBeforeTheNextAnswer() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.subscriber.acceptedStreams.count == 1 }
        // Bob leaves: Janus re-offers with his mids left in the SDP as active:false, no feed.
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "subscriber") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom",
                                      "data": ["videoroom": "updated", "room": "r", "streams": [
                                          ["type": "audio", "mindex": 0, "mid": "0", "active": false],
                                          ["type": "video", "mindex": 1, "mid": "1", "active": false],
                                      ]]],
                       "jsep": ["type": "offer", "sdp": FakeJanusServer.sdp(setup: "a=setup:actpass")]])
        let ok = await h.waitUntil { h.subscriber.acceptedStreams.count == 2 }
        XCTAssertTrue(ok)
        XCTAssertTrue(h.subscriber.acceptedStreams[1].isEmpty, "the answer is built without the departed publisher's streams")
        h.session.close()
    }

    func testAPublisherWhoLeavesIsRemovedWithoutAnUnsubscribeRequest() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom", "data": ["videoroom": "event", "leaving": bob]]])
        let ok = await h.waitUntil { h.lastPublishers()?.isEmpty == true }
        XCTAssertTrue(ok)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(h.server.pluginRequests.contains("unsubscribe"), "Janus drops the streams itself")
        h.session.close()
    }

    func testPublishersOutsideTheRosterAreNeverSubscribed() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob), FakeJanusServer.publisher(id: carol)])
        h.server.subscriberStreams = bobStreams()
        h.session.publisherFilter = { $0 == GroupCallFixtures.pseudoB }
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        let join = try XCTUnwrap(h.server.bodies(for: "join").last)
        let streams = try XCTUnwrap(join["streams"] as? [[String: Any]])
        XCTAssertTrue(streams.allSatisfy { ($0["feed"] as? String) == bob })
        XCTAssertEqual(h.lastPublishers()?.map { $0.id }, [bob])
        h.session.close()
    }

    func testAFilterRefreshLetsALateRosterEntryIn() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        var allowed = false
        h.session.publisherFilter = { _ in allowed }
        try await h.session.start(publishVideo: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.subscriber.calls.isEmpty)
        allowed = true
        h.session.refreshPublisherFilter()
        let ok = await h.waitUntil { h.server.pluginRequests.contains("start") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testAnOfferFromTheNodeWithAnotherFingerprintClosesEverything() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        h.server.subscriberOfferSdp = FakeJanusServer.sdp(setup: "a=setup:actpass", fingerprintPair: "CD")
        try await h.session.start(publishVideo: true)
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.failures().first, .dtlsPinMismatch(pc: .sub))
        XCTAssertTrue(h.subscriber.acceptedStreams.isEmpty, "the offer is never applied")
        XCTAssertTrue(h.publisher.calls.contains("close"))
        XCTAssertEqual(h.session.currentState, .closed)
    }

    func testALaterOfferFromTheNodeWithAnotherFingerprintIsRefusedToo() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        XCTAssertEqual(h.subscriber.acceptedStreams.count, 1)
        // Carol appears; Janus' renegotiation offer now carries another certificate.
        h.server.subscriberOfferSdp = FakeJanusServer.sdp(setup: "a=setup:actpass", fingerprintPair: "CD")
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom",
                                      "data": ["videoroom": "event", "publishers": [FakeJanusServer.publisher(id: carol)]]]])
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.failures().first, .dtlsPinMismatch(pc: .sub))
        XCTAssertEqual(h.subscriber.acceptedStreams.count, 1, "the second offer is never applied")
        XCTAssertEqual(h.session.currentState, .closed)
    }

    // MARK: layers

    func testTileChangesBecomeSubstreamConfigureRequestsOnTheSubscriberMid() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        let ok = await h.waitUntil {
            h.server.bodies(for: "configure").contains { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int == 2 }
        }
        XCTAssertTrue(ok)
        let body = try XCTUnwrap(h.server.bodies(for: "configure").last { $0["streams"] != nil })
        let entry = try XCTUnwrap((body["streams"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["mid"] as? String, "1", "the subscriber-side mid of the video stream")
        XCTAssertEqual(entry["substream"] as? Int, 2)
        XCTAssertEqual(entry["temporal"] as? Int, 2)
        h.session.close()
    }

    func testHidingATileUnsubscribesItsVideoButKeepsItsAudio() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .grid, visible: false)
        let ok = await h.waitUntil { h.server.pluginRequests.contains("unsubscribe") }
        XCTAssertTrue(ok)
        let body = try XCTUnwrap(h.server.bodies(for: "unsubscribe").first)
        let streams = try XCTUnwrap(body["streams"] as? [[String: Any]])
        XCTAssertEqual(streams.count, 1)
        XCTAssertEqual(streams[0]["feed"] as? String, bob)
        XCTAssertEqual(streams[0]["mid"] as? String, "1", "only the video stream (the publisher's mid)")
        h.session.close()
    }

    func testBackgroundingUnsubscribesEveryRemoteVideo() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setBackgrounded(true)
        let ok = await h.waitUntil { h.server.pluginRequests.contains("unsubscribe") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testSlowlinkOnTheSubscriberStepsTheLayerDown() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        _ = await h.waitUntil { h.server.bodies(for: "configure").contains { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int == 2 } }
        let sub = h.server.handle(forRole: "subscriber") ?? 0
        h.server.push(["janus": "slowlink", "sender": sub, "uplink": false, "nacks": 20])
        let ok = await h.waitUntil { h.server.bodies(for: "configure").contains { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int == 1 } }
        XCTAssertTrue(ok)
        XCTAssertTrue(h.telemetryKinds().contains(GroupTelemetry.Kind.layer))
        h.session.close()
    }

    func testALayerChangeIsReportedBeforeItsConfigureCanBeSent() async throws {
        // No stats tick, so nothing but this test evaluates the policy.
        var config = GroupMediaSession.Config()
        config.statsIntervalSeconds = 3600
        config.debounceMs = 10
        config.transportCheckAttempts = 3
        config.transportCheckIntervalMs = 10
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], config: config)
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        func layerReports() -> Int { h.telemetryKinds().filter { $0 == GroupTelemetry.Kind.layer }.count }
        let before = layerReports()
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        // Not waited for: the report is emitted by `setTile` itself (never from a background
        // queue), so it is there by the time `setTile` returns, before any `configure` is sent.
        XCTAssertEqual(layerReports(), before + 1)
        h.server.push(["janus": "slowlink", "sender": h.server.handle(forRole: "subscriber") ?? 0, "uplink": false, "nacks": 20])
        let stepped = await h.waitUntil { layerReports() == before + 2 }
        XCTAssertTrue(stepped, "a slowlink on the subscriber is a second reported layer change")
        h.session.close()
    }

    func testALayerChangeThatLandsWhileAConfigureIsInFlightIsStillSent() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        func substreams() -> [Int] {
            h.server.bodies(for: "configure").compactMap { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int }
        }
        _ = await h.waitUntil { substreams().contains(1) }            // the initial grid layer
        let before = substreams().count
        h.server.swallowOnce = ["configure"]                          // the next request is answered late (after the retry)
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        _ = await h.waitUntil { substreams().count == before + 1 }    // substream 2 is in flight
        let sub = h.server.handle(forRole: "subscriber") ?? 0
        h.server.push(["janus": "slowlink", "sender": sub, "uplink": false, "nacks": 20])
        // The step down must not be recorded as applied by the request that only carried
        // substream 2: it is sent afterwards.
        let ok = await h.waitUntil(6) { substreams().count >= before + 3 && substreams().last == 1 }
        XCTAssertTrue(ok, "layers sent: \(substreams())")
        h.session.close()
    }

    // MARK: layer switch confirmation (R1)

    private func unconfirmedPolicy(confirmAfterMs: Int64) -> GroupLayerPolicy {
        var layerConfig = GroupLayerPolicy.Config()
        layerConfig.confirmAfterMs = confirmAfterMs
        return GroupLayerPolicy(config: layerConfig)
    }

    private func configuresSent(_ h: SessionHarness, substream: Int) -> Int {
        h.server.bodies(for: "configure").filter { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int == substream }.count
    }

    private func telemetryCount(_ h: SessionHarness, kind: String, to: Int) -> Int {
        h.events.filter { event in
            if case .telemetry(let item) = event, item.kind == kind, (item.attrs["to"] as? Int) == to { return true }
            return false
        }.count
    }

    func testALayerSwitchJanusNeverConfirmsIsSentAgainThreeTimesThenGivenUp() async throws {
        // A window comfortably longer than a `configure` round trip on a loaded machine: two
        // re-sends falling due while one request is still in flight go out as one.
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], layerPolicy: unconfirmedPolicy(confirmAfterMs: 200))
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        let gaveUp = await h.waitUntil(6) { self.telemetryCount(h, kind: GroupTelemetry.Kind.layerUnconfirmed, to: 2) == 1 }
        XCTAssertTrue(gaveUp, "telemetry: the switch to substream 2 was never confirmed")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(configuresSent(h, substream: 2), 4, "the switch itself and three identical re-sends, no more")
        XCTAssertEqual(telemetryCount(h, kind: GroupTelemetry.Kind.layerResend, to: 2), 3)
        let attempts = h.events.compactMap { event -> Int? in
            if case .telemetry(let item) = event, item.kind == GroupTelemetry.Kind.layerResend, (item.attrs["to"] as? Int) == 2 {
                return item.attrs["attempt"] as? Int
            }
            return nil
        }
        XCTAssertEqual(attempts, [1, 2, 3])
        h.session.close()
    }

    func testAReSendThatFallsDueWhileTheSwitchIsStillInFlightIsSentAfterIt() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], layerPolicy: unconfirmedPolicy(confirmAfterMs: 150))
        h.server.subscriberStreams = bobStreams()
        // The first `configure` for substream 2 is answered after 250 ms (under the 400 ms
        // request timeout): the first re-send falls due while it is still in flight.
        let delayed = NSLock()
        var delayedOnce = false
        h.server.replyDelay = { body in
            guard (body["request"] as? String) == "configure",
                  (body["streams"] as? [[String: Any]])?.first?["substream"] as? Int == 2 else { return nil }
            return delayed.withLock { () -> TimeInterval? in
                if delayedOnce { return nil }
                delayedOnce = true
                return 0.25
            }
        }
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        let gaveUp = await h.waitUntil(6) { self.telemetryCount(h, kind: GroupTelemetry.Kind.layerUnconfirmed, to: 2) == 1 }
        XCTAssertTrue(gaveUp)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(telemetryCount(h, kind: GroupTelemetry.Kind.layerResend, to: 2), 3)
        XCTAssertEqual(configuresSent(h, substream: 2), 4, "every reported re-send is put on the wire")
        h.session.close()
    }

    func testAJanusSubstreamEventConfirmsTheSwitchSoItIsNeverSentAgain() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], layerPolicy: unconfirmedPolicy(confirmAfterMs: 1500))
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        let sent = await h.waitUntil { self.configuresSent(h, substream: 2) == 1 }
        XCTAssertTrue(sent)
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "subscriber") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom",
                                      "data": ["videoroom": "event", "room": "r", "mid": "1", "substream": 2, "temporal": 2]]])
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(configuresSent(h, substream: 2), 1, "confirmed: never asked again")
        XCTAssertEqual(telemetryCount(h, kind: GroupTelemetry.Kind.layerUnconfirmed, to: 2), 0)
        XCTAssertEqual(telemetryCount(h, kind: GroupTelemetry.Kind.layerResend, to: 2), 0)
        h.session.close()
    }

    func testTheSizeOfTheDecodedFramesConfirmsTheSwitchToo() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], layerPolicy: unconfirmedPolicy(confirmAfterMs: 250))
        h.server.subscriberStreams = bobStreams()
        h.subscriber.stats = GroupSubscriberStats(
            videos: [GroupInboundVideoStat(mid: "1", packetsLost: 0, packetsReceived: 100, frameWidth: 1280, frameHeight: 720)],
            availableIncomingBps: nil)
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        let sent = await h.waitUntil { self.configuresSent(h, substream: 2) == 1 }
        XCTAssertTrue(sent)
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(configuresSent(h, substream: 2), 1, "frames of the requested size confirm it without a Janus event")
        XCTAssertEqual(telemetryCount(h, kind: GroupTelemetry.Kind.layerUnconfirmed, to: 2), 0)
        h.session.close()
    }

    // MARK: whose kick (missed: F2 broader / iOS rejoin self-kick)

    /// Janus tells EVERY participant `kicked: <id>` when somebody is kicked, and the server kicks on
    /// every ordinary leave. Only OUR OWN pseudonym is our kick: for anybody else it is that publisher
    /// going away, it must not make every phone in the room rejoin its media.
    func testSomebodyElsesKickIsThatPublisherLeavingNotOurOwnKick() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom", "data": ["videoroom": "event", "room": "r", "kicked": bob]]])
        let gone = await h.waitUntil { h.lastPublishers()?.isEmpty == true }
        XCTAssertTrue(gone, "the kicked publisher is removed from the room view")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(h.events.contains { if case .kicked = $0 { return true } else { return false } }, "not our kick")
        XCTAssertTrue(h.rejoinReasons().isEmpty)
        h.session.close()
    }

    func testAKickBroadcastThatNamesOurOwnPseudonymIsOurKick() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom",
                                      "data": ["videoroom": "event", "room": "r", "kicked": GroupCallFixtures.pseudoA]]])
        let ok = await h.waitUntil { h.events.contains { if case .kicked = $0 { return true } else { return false } } }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testSlowlinkOnThePublisherRaisesUplinkCongestion() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.push(["janus": "slowlink", "sender": h.server.handle(forRole: "publisher") ?? 0, "uplink": true, "nacks": 9])
        let ok = await h.waitUntil { h.events.contains { if case .uplinkCongested = $0 { return true } else { return false } } }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testReceiverSideAudioLevelsAreReportedPerPublisher() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        h.subscriber.stats = GroupSubscriberStats(videos: [], availableIncomingBps: nil, audioLevels: ["0": 0.3])
        try await h.session.start(publishVideo: true)
        let ok = await h.waitUntil {
            h.events.contains { if case .audioLevels(let levels) = $0 { return levels[self.bob] == 0.3 } else { return false } }
        }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testLossReportedByTheSubscriberStatsStepsTheLayerDown() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        h.subscriber.stats = GroupSubscriberStats(videos: [GroupInboundVideoStat(mid: "1", packetsLost: 0, packetsReceived: 100)], availableIncomingBps: nil)
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.setTile(pseudonym: bob, tile: .fullscreen, visible: true)
        _ = await h.waitUntil { h.server.bodies(for: "configure").contains { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int == 2 } }
        try await Task.sleep(nanoseconds: 150_000_000)
        h.subscriber.stats = GroupSubscriberStats(videos: [GroupInboundVideoStat(mid: "1", packetsLost: 30, packetsReceived: 170)], availableIncomingBps: nil)
        let ok = await h.waitUntil { h.server.bodies(for: "configure").contains { ($0["streams"] as? [[String: Any]])?.first?["substream"] as? Int == 1 } }
        XCTAssertTrue(ok)
        h.session.close()
    }

    // MARK: transport self-check

    func testAConnectedPeerConnectionWithTheRequiredLevelEmitsTransportTelemetry() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        let ok = await h.waitUntil { h.telemetryKinds().contains(GroupTelemetry.Kind.transport) }
        XCTAssertTrue(ok)
        XCTAssertTrue(h.failures().isEmpty)
        XCTAssertEqual(h.session.currentState, .active)
        h.session.close()
    }

    func testADowngradedTransportClosesThePeerConnections() async throws {
        let h = SessionHarness()
        h.publisher.observation = GroupTransportPolicy.Observed(tlsVersion: "FEFD", dtlsCipher: "TLS_AES_256_GCM_SHA384", srtpCipher: "AEAD_AES_256_GCM")
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.failures().first, .transportPolicy(pc: .pub, fields: ["tls"]))
        XCTAssertTrue(h.telemetryKinds().contains(GroupTelemetry.Kind.transportPolicyViolation))
        XCTAssertTrue(h.publisher.calls.contains("close"))
        XCTAssertEqual(h.session.currentState, .closed)
    }

    func testTransportStatsThatNeverFillInAreRefused() async throws {
        let h = SessionHarness()
        h.publisher.observation = nil
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.failures().first, .transportPolicy(pc: .pub, fields: ["stats"]))
    }

    func testAnEmptyTransportRowThatNeverFillsInIsRefusedToo() async throws {
        let h = SessionHarness()
        h.publisher.observation = GroupTransportPolicy.Observed(tlsVersion: nil, dtlsCipher: nil, srtpCipher: nil)
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok, "a row that exists but never carries a level proves nothing")
        XCTAssertEqual(h.failures().first, .transportPolicy(pc: .pub, fields: ["stats"]))
    }

    func testTheSubscriberPeerConnectionIsCheckedToo() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        h.subscriber.observation = GroupTransportPolicy.Observed(tlsVersion: "FEFC", dtlsCipher: "TLS_AES_128_GCM_SHA256", srtpCipher: "AEAD_AES_256_GCM")
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.subscriber.onState?(.connected)
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.failures().first, .transportPolicy(pc: .sub, fields: ["cipher"]))
    }

    // MARK: failures and recovery

    func testAFailedPeerConnectionAsksForARejoin() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.failed)
        let ok = await h.waitUntil { h.rejoinReasons().contains("pc_failed") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testAPeerConnectionStuckDisconnectedAsksForARejoinAfterTheWatchdog() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.disconnected)
        let ok = await h.waitUntil { h.rejoinReasons().contains("pc_disconnected") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testAFirstConnectThatNeverCompletesAsksForARejoin() async throws {
        var config = GroupMediaSession.Config()
        config.startWatchdogSeconds = 0.2
        config.statsIntervalSeconds = 0.05
        config.debounceMs = 10
        let h = SessionHarness(config: config)
        try await h.session.start(publishVideo: true)
        // The publisher PC never reports `connected`.
        let ok = await h.waitUntil { h.rejoinReasons().contains("ice_restart_timeout") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testAPublisherThatConnectsInTimeNeverTripsTheStartWatchdog() async throws {
        var config = GroupMediaSession.Config()
        config.startWatchdogSeconds = 0.2
        config.statsIntervalSeconds = 0.05
        config.transportCheckAttempts = 3
        config.transportCheckIntervalMs = 10
        config.debounceMs = 10
        let h = SessionHarness(config: config)
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(h.rejoinReasons().contains("ice_restart_timeout"))
        h.session.close()
    }

    func testReconnectingInTimeCancelsTheDisconnectWatchdog() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.disconnected)
        h.publisher.onState?(.connected)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(h.rejoinReasons().contains("pc_disconnected"))
        h.session.close()
    }

    func testAJanusHangupAsksForARejoin() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.push(["janus": "hangup", "sender": h.server.handle(forRole: "publisher") ?? 0, "reason": "DTLS alert"])
        let ok = await h.waitUntil { h.rejoinReasons().contains("janus_hangup") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testBeingKickedIsReported() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom", "data": ["videoroom": "event", "leaving": "ok", "reason": "kicked"]]])
        let ok = await h.waitUntil { h.events.contains { if case .kicked = $0 { return true } else { return false } } }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testAWebSocketDropIsReclaimedWhilstThePeerConnectionsStayUp() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.dropConnection()
        let reconnecting = await h.waitUntil { h.events.contains { if case .state(.reconnecting) = $0 { return true } else { return false } } }
        XCTAssertTrue(reconnecting)
        let recovered = await h.waitUntil { h.session.currentState == .active }
        XCTAssertTrue(recovered)
        XCTAssertFalse(h.publisher.calls.contains("close"), "the media path is untouched")
        XCTAssertTrue(h.server.requests.contains { ($0["janus"] as? String) == "claim" })
        XCTAssertTrue(h.rejoinReasons().isEmpty)
        h.session.close()
    }

    func testAGoneSessionSkipsStraightToARejoin() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.claimError = 458
        h.server.dropConnection()
        let ok = await h.waitUntil { h.rejoinReasons().contains("ws_lost") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    // MARK: timeouts and Janus errors (spec §8)

    func testOneLostReplyIsRetriedOnce() async throws {
        let h = SessionHarness(timeout: 0.15)
        h.server.swallowOnce = ["publish"]
        try await h.session.start(publishVideo: true)
        XCTAssertEqual(h.server.pluginRequests.filter { $0 == "publish" }.count, 2)
        XCTAssertEqual(h.session.currentState, .active)
        h.session.close()
    }

    func testTwoLostRepliesFailTheStart() async {
        // The timeout covers every request of the bring-up (create, attach, join), not only the swallowed
        // publish: at 0.1 s a slow runner timed out before publish was ever sent (count 0).
        let h = SessionHarness(timeout: 0.5)
        h.server.swallow = ["publish"]
        do {
            try await h.session.start(publishVideo: true)
            XCTFail("must fail")
        } catch {
            XCTAssertEqual(error as? JanusClientError, .timeout)
        }
        XCTAssertEqual(h.server.pluginRequests.filter { $0 == "publish" }.count, 2, "one retry, no more")
    }

    func testAnUnauthorizedJoinFailsTheStartWith433() async {
        let h = SessionHarness()
        h.server.pluginErrors["join"] = 433
        do {
            try await h.session.start(publishVideo: true)
            XCTFail("must fail")
        } catch {
            XCTAssertEqual((error as? JanusClientError)?.code, 433)
        }
    }

    func testASubscribeErrorThatIsRetryableAsksForARejoin() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.server.pluginErrors["subscribe"] = 433
        h.server.subscriberStreams += [(feed: carol, feedMid: "0", type: "audio", mid: "2")]
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom", "data": ["videoroom": "event", "publishers": [FakeJanusServer.publisher(id: carol)]]]])
        let ok = await h.waitUntil { h.rejoinReasons().contains("janus_433") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testNoSuchFeedOnASubscribeWaitsForThePublishersEventInsteadOfRejoining() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        // Carol was listed a moment before she stopped publishing: 428.
        h.server.pluginErrors["subscribe"] = 428
        h.server.subscriberStreams += [(feed: carol, feedMid: "0", type: "audio", mid: "2")]
        let announce: () -> Void = {
            h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                           "plugindata": ["plugin": "janus.plugin.videoroom",
                                          "data": ["videoroom": "event", "publishers": [FakeJanusServer.publisher(id: self.carol)]]]])
        }
        announce()
        _ = await h.waitUntil { h.server.pluginRequests.filter { $0 == "subscribe" }.count == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(h.rejoinReasons().isEmpty, "a vanished feed is not a broken media path")
        XCTAssertEqual(h.server.pluginRequests.filter { $0 == "subscribe" }.count, 1, "not retried on its own")
        // She publishes again: the next publishers event subscribes her.
        announce()
        let ok = await h.waitUntil { h.server.pluginRequests.filter { $0 == "subscribe" }.count == 2 }
        XCTAssertTrue(ok)
        h.session.close()
    }

    func testNoSuchFeedOnTheFirstSubscriberJoinDropsThatPeerConnectionAndRetriesOnThePublishersEvent() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        h.server.subscriberJoinError = 428
        try await h.session.start(publishVideo: true)
        let dropped = await h.waitUntil { h.subscriber.calls.contains("close") }
        XCTAssertTrue(dropped, "the unusable subscriber (PC + handle) is torn down")
        XCTAssertTrue(h.rejoinReasons().isEmpty)
        // Bob (re)appears: a fresh subscriber handle joins and is answered.
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom",
                                      "data": ["videoroom": "event", "publishers": [FakeJanusServer.publisher(id: bob)]]]])
        let ok = await h.waitUntil { h.server.pluginRequests.contains("start") }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.server.bodies(for: "join").filter { ($0["ptype"] as? String) == "subscriber" }.count, 2)
        h.session.close()
    }

    func testOneVanishedFeedAmongSeveralDoesNotMakeTheOthersUnavailable() async throws {
        // Janus refuses the whole join when ANY feed of it is gone: the feeds must be
        // retried one at a time, so only Carol (who left) is set aside and Bob is heard.
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob), FakeJanusServer.publisher(id: carol)])
        h.server.subscriberStreams = bobStreams()
        h.server.missingFeeds = [carol]
        try await h.session.start(publishVideo: true)
        let ok = await h.waitUntil { h.server.pluginRequests.contains("start") }
        XCTAssertTrue(ok, "Bob's subscription is answered although the batch that named Carol was refused")
        XCTAssertTrue(h.subscriber.acceptedStreams.last?.contains(where: { $0.feedId == bob }) == true)
        let joins = h.server.bodies(for: "join").filter { ($0["ptype"] as? String) == "subscriber" }
        XCTAssertGreaterThanOrEqual(joins.count, 2, "the refused batch, then Bob on his own")
        // The feeds are retried one after the other, so Carol's own attempt may still be
        // on its way when Bob's `start` is seen: count only once it has been sent.
        let carolAloneRequests: () -> Int = {
            (h.server.bodies(for: "subscribe") + h.server.bodies(for: "join")).filter { body in
                guard let streams = body["streams"] as? [[String: Any]], !streams.isEmpty else { return false }
                return streams.allSatisfy { ($0["feed"] as? String) == self.carol }
            }.count
        }
        let carolTried = await h.waitUntil { carolAloneRequests() > 0 }
        XCTAssertTrue(carolTried, "Carol is asked for on her own")
        // Carol is not asked for again until a `publishers` event names her.
        let subscribesBefore = h.server.pluginRequests.filter { $0 == "subscribe" }.count
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.server.pluginRequests.filter { $0 == "subscribe" }.count, subscribesBefore)
        XCTAssertEqual(carolAloneRequests(), 1)
        XCTAssertTrue(h.rejoinReasons().isEmpty, "a vanished feed is not a broken media path")
        h.session.close()
    }

    func testASubscribeErrorThatIsNotRetryableIsSurfaced() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.server.pluginErrors["subscribe"] = 432
        h.server.push(["janus": "event", "session_id": 1001, "sender": h.server.handle(forRole: "publisher") ?? 0,
                       "plugindata": ["plugin": "janus.plugin.videoroom", "data": ["videoroom": "event", "publishers": [FakeJanusServer.publisher(id: carol)]]]])
        let ok = await h.waitUntil { h.events.contains { if case .janusFailure = $0 { return true } else { return false } } }
        XCTAssertTrue(ok)
        h.session.close()
    }

    // MARK: ICE restart (spec §4.7)

    func testANetworkChangeRestartsIceOnBothPeerConnections() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.publisher.onState?(.connected)
        h.subscriber.onState?(.connected)
        await h.session.networkPathChanged(reason: "wifi_cell")
        XCTAssertTrue(h.publisher.calls.contains("offer-restart"))
        let restart = try XCTUnwrap(h.server.bodies(for: "configure").first { $0["restart"] as? Bool == true && h.server.jsep(for: "configure").count >= 1 })
        XCTAssertEqual(restart["restart"] as? Bool, true)
        let configureJsep = h.server.jsep(for: "configure")
        XCTAssertEqual(configureJsep.first?["type"] as? String, "offer", "publisher: configure restart + a new offer")
        XCTAssertEqual(configureJsep.first?["rid_order"] as? String, "lmh", "the restart offer lists the rids ascending too")
        XCTAssertEqual(configureJsep.first?["e2ee"] as? Bool, true, "and is end-to-end encrypted like the first offer")
        XCTAssertNil(restart["rid_order"])
        XCTAssertNil(restart["e2ee"])
        XCTAssertEqual(h.publisher.calls.filter { $0 == "answer" }.count, 2, "the answer of the restart is applied")
        XCTAssertGreaterThanOrEqual(h.subscriber.acceptedStreams.count, 2, "subscriber: Janus' new offer is answered")
        XCTAssertTrue(h.telemetryKinds().contains(GroupTelemetry.Kind.iceRestart))
        h.session.close()
    }

    func testARestartThatDoesNotReconnectAsksForARejoin() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        // `connecting` arms no disconnect timer of its own: only the restart
        // watchdog (spec 4.7: not connected within 10 s of a restart) can fire.
        h.publisher.onState?(.connecting)
        await h.session.networkPathChanged(reason: "ip_change")
        let ok = await h.waitUntil { h.rejoinReasons().contains("ice_restart_timeout") }
        XCTAssertTrue(ok)
        XCTAssertFalse(h.rejoinReasons().contains("pc_disconnected"))
        h.session.close()
    }

    func testARestartThatKeepsTheStateConnectedIsNotAFailure() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        await h.session.networkPathChanged(reason: "wifi_cell")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(h.rejoinReasons().isEmpty)
        h.session.close()
    }

    func testARestartAnswerWithAnotherFingerprintIsRefused() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.server.publishAnswerSdp = FakeJanusServer.sdp(setup: "a=setup:active", fingerprintPair: "CD")
        await h.session.networkPathChanged(reason: "wifi_cell")
        let ok = await h.waitUntil { !h.failures().isEmpty }
        XCTAssertTrue(ok)
        XCTAssertEqual(h.failures().first, .dtlsPinMismatch(pc: .pub))
    }

    // MARK: publisher controls

    func testCameraToggleIsAConfigureNotARenegotiation() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: false)
        await h.session.setPublishVideo(true)
        let body = try XCTUnwrap(h.server.bodies(for: "configure").last)
        XCTAssertEqual(body["video"] as? Bool, true)
        XCTAssertNil(h.server.jsep(for: "configure").first, "no SDP for a camera toggle")
        XCTAssertEqual(h.publisher.calls.filter { $0.hasPrefix("offer") }.count, 1)
        h.session.close()
    }

    /// 2026-10-02: the outcome of the camera `configure` used to be dropped by a `try?`.
    func testCameraToggleWritesTheConfigureOutcomeToTheDiagnosisLog() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: false)
        await h.session.setPublishVideo(true)
        let lines = h.diagLines()
        XCTAssertTrue(lines.contains("grp video camera=1 phase=3 ok=1 code=0 ms=0"), "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("grp video camera=1 phase=4 ok=1 code=0 ms=") }, "\(lines)")
        h.session.close()
    }

    private func fallbackConfig() -> GroupMediaSession.Config {
        var config = GroupMediaSession.Config()
        config.reconnectBackoffSeconds = [0.05, 0.05]
        config.restartWatchdogSeconds = 0.3
        config.statsIntervalSeconds = 0.05
        config.transportCheckAttempts = 3
        config.transportCheckIntervalMs = 10
        config.debounceMs = 10
        config.encoderFallbackSeconds = 0.2
        return config
    }

    /// iPhone 1.0.1205: the VP8 encoder failed to initialise, `framesEncoded` stayed 0 with the
    /// camera on and nothing was ever sent. A connected publisher whose encoder stays silent is
    /// re-configured to a single layer, ONCE, and the phone log says so.
    func testASilentEncoderOnAConnectedPublisherFallsBackToASingleLayerOnce() async throws {
        let h = SessionHarness(config: fallbackConfig())
        h.publisher.stats = GroupPublisherStats(audioBytesSent: 100, videoBytesSent: 0, framesEncoded: 0)
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        await h.session.setPublishVideo(true)
        let fell = await h.waitUntil { h.publisher.fallbackCount == 1 }
        XCTAssertTrue(fell, "\(h.diagLines())")
        let logged = await h.waitUntil { h.diagLines().contains { $0.hasPrefix("grp video camera=1 phase=7 ok=1 code=0 ms=") } }
        XCTAssertTrue(logged, "\(h.diagLines())")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(h.publisher.fallbackCount, 1, "once per watch")
        h.session.close()
    }

    func testAnEncoderThatProducesFramesNeverTriggersTheFallback() async throws {
        let h = SessionHarness(config: fallbackConfig())
        h.publisher.stats = GroupPublisherStats(audioBytesSent: 100, videoBytesSent: 0, framesEncoded: 0)
        try await h.session.start(publishVideo: true)
        h.publisher.onState?(.connected)
        await h.session.setPublishVideo(true)
        h.publisher.stats = GroupPublisherStats(audioBytesSent: 200, videoBytesSent: 5_000, framesEncoded: 12)
        let reported = await h.waitUntil { h.diagLines().contains { $0.hasPrefix("grp video camera=1 phase=5 ok=1") } }
        XCTAssertTrue(reported, "\(h.diagLines())")
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(h.publisher.fallbackCount, 0)
        h.session.close()
    }

    func testAPublisherThatIsNotConnectedYetNeverTriggersTheFallback() async throws {
        let h = SessionHarness(config: fallbackConfig())
        h.publisher.stats = GroupPublisherStats(audioBytesSent: 0, videoBytesSent: 0, framesEncoded: 0)
        try await h.session.start(publishVideo: true)
        await h.session.setPublishVideo(true)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(h.publisher.fallbackCount, 0)
        h.session.close()
    }

    /// 2026-10-02: per remote audio stream, what this phone received since the previous
    /// heartbeat (nothing logged the iPhone's group audio reception before).
    func testTheHeartbeatReportsTheAudioReceivedPerRemoteStream() async throws {
        var config = GroupMediaSession.Config()
        config.reconnectBackoffSeconds = [0.05, 0.05]
        config.restartWatchdogSeconds = 0.3
        config.statsIntervalSeconds = 0.05
        config.heartbeatSeconds = 0.1
        config.transportCheckAttempts = 3
        config.transportCheckIntervalMs = 10
        config.debounceMs = 10
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], config: config)
        h.server.subscriberStreams = bobStreams()
        h.subscriber.stats = GroupSubscriberStats(videos: [], availableIncomingBps: nil, audioLevels: ["0": 0.3],
                                                  audios: [GroupInboundAudioStat(mid: "0", bytesReceived: 4000, packetsLost: 0)])
        try await h.session.start(publishVideo: true)
        let rx = await h.waitUntil { h.diagLines().contains("grp hb audio mid=0 bytes=4000 lost=0 rxlvl=30") }
        XCTAssertTrue(rx, "\(h.diagLines())")
        XCTAssertTrue(h.diagLines().contains { $0.hasPrefix("grp hb ice send=") })
        // Unchanged counters on the next heartbeat: nothing received in between.
        let silent = await h.waitUntil { h.diagLines().contains("grp hb audio mid=0 bytes=0 lost=0 rxlvl=30") }
        XCTAssertTrue(silent, "\(h.diagLines())")
        h.session.close()
    }

    func testKeyFrameRequestGoesThroughJanusConfigure() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        await h.session.requestPublisherKeyFrame()
        let body = try XCTUnwrap(h.server.bodies(for: "configure").last)
        XCTAssertEqual(body["keyframe"] as? Bool, true)
        h.session.close()
    }

    // MARK: session token refresh (spec 11)

    private func refreshReasons(_ h: SessionHarness) -> [String] {
        h.events.compactMap { if case .tokenRefresh(let reason) = $0 { return reason } else { return nil } }
    }

    func testTheSessionAsksForAFreshTokenOnItsRefreshInterval() async throws {
        var config = GroupMediaSession.Config()
        config.tokenRefreshSeconds = 0.05
        let h = SessionHarness(config: config)
        try await h.session.start(publishVideo: true)
        let ok = await h.waitUntil { self.refreshReasons(h).count >= 3 }
        XCTAssertTrue(ok, "the refresh repeats for as long as the session is up")
        XCTAssertEqual(Set(refreshReasons(h)), ["periodic"])
        h.session.close()
        try await Task.sleep(nanoseconds: 100_000_000)
        let afterClose = refreshReasons(h).count
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(refreshReasons(h).count, afterClose, "no refresh once the session is closed")
    }

    func testTheTurnCredentialsAreRefreshedHourlyAndAppliedToBothPeerConnectionsInPlace() async throws {
        XCTAssertEqual(GroupMediaSession.Config().iceRefreshSeconds, 3600, "hourly, like the desktop")
        var config = GroupMediaSession.Config()
        config.iceRefreshSeconds = 0.05
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)], config: config)
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        let due = await h.waitUntil { h.events.contains { if case .iceRefresh = $0 { return true } else { return false } } }
        XCTAssertTrue(due, "the session asks for a fresh hand-out every interval")
        let fresh = [GroupCallWire.IceServer(urls: ["turn:turn.example.invalid:3478"], username: "fresh-user", credential: "fresh-secret")]
        h.session.updateIceServers(fresh)
        XCTAssertTrue(h.publisher.calls.contains("ice=fresh-user"))
        XCTAssertTrue(h.subscriber.calls.contains("ice=fresh-user"))
        XCTAssertEqual(h.publisher.calls.filter { $0 == "offer" }.count, 1, "no renegotiation, no restart")
        XCTAssertTrue(h.rejoinReasons().isEmpty)
        h.session.close()
        let callsAfterClose = h.publisher.calls
        h.session.updateIceServers(fresh)
        XCTAssertEqual(h.publisher.calls, callsAfterClose, "nothing is applied to a closed session")
    }

    func testTheDefaultRefreshIntervalIsFiveMinutes() {
        XCTAssertEqual(GroupMediaSession.Config().tokenRefreshSeconds, 300, "spec 11: every 300 s")
    }

    func testAFreshTokenIsRequestedBeforeTheMediaWebSocketIsReconnected() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        XCTAssertFalse(refreshReasons(h).contains("ws_reconnect"))
        h.server.dropConnection()
        let ok = await h.waitUntil { self.refreshReasons(h).contains("ws_reconnect") }
        XCTAssertTrue(ok)
        h.session.close()
    }

    // MARK: candidates and shutdown

    func testLocalCandidatesAreTrickledToTheirHandle() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        h.publisher.onCandidate?(GroupIceCandidate(sdpMid: "0", sdpMLineIndex: 0, candidate: "candidate:1 1 udp 1 192.0.2.1 9 typ host"))
        h.publisher.onCandidate?(nil)
        let ok = await h.waitUntil { h.server.requests.filter { ($0["janus"] as? String) == "trickle" }.count == 2 }
        XCTAssertTrue(ok)
        let trickles = h.server.requests.filter { ($0["janus"] as? String) == "trickle" }
        XCTAssertEqual((trickles[0]["handle_id"] as? NSNumber)?.int64Value, h.server.handle(forRole: "publisher"))
        XCTAssertEqual((trickles[1]["candidate"] as? [String: Any])?["completed"] as? Bool, true)
        h.session.close()
    }

    func testCloseDestroysTheSessionAndClosesBothPeerConnections() async throws {
        let h = SessionHarness(publishersOnJoin: [FakeJanusServer.publisher(id: bob)])
        h.server.subscriberStreams = bobStreams()
        try await h.session.start(publishVideo: true)
        _ = await h.waitUntil { h.server.pluginRequests.contains("start") }
        h.session.close()
        XCTAssertTrue(h.server.requests.contains { ($0["janus"] as? String) == "destroy" })
        XCTAssertTrue(h.publisher.calls.contains("close"))
        XCTAssertTrue(h.subscriber.calls.contains("close"))
        XCTAssertEqual(h.session.currentState, .closed)
        h.session.close()      // idempotent
    }

    func testNothingIsEmittedAfterClose() async throws {
        let h = SessionHarness()
        try await h.session.start(publishVideo: true)
        // `close()` clears the link's handler, so keep the one a PeerConnection
        // delegate callback still in flight would call.
        let lateCallback = try XCTUnwrap(h.publisher.onState)
        h.session.close()
        let before = h.events.count
        lateCallback(.failed)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.events.count, before)
        XCTAssertTrue(h.rejoinReasons().isEmpty)
    }

    func testASessionClosedBeforeItStartedNeverConnects() async {
        let h = SessionHarness()
        h.session.close()
        do {
            try await h.session.start(publishVideo: true)
            XCTFail("a closed session must refuse to start")
        } catch {
            XCTAssertEqual(error as? JanusClientError, .closed)
        }
        XCTAssertTrue(h.server.requests.isEmpty, "nothing was sent to the node")
        XCTAssertFalse(h.publisher.calls.contains("start"))
    }
}
