import AVFoundation
import Foundation
#if canImport(WebRTC)
import WebRTC

public enum GroupPeerError: Error, Equatable, Sendable {
    case notStarted
    case factoryRefused
    case sdpFailed(String)
    case transceiverFailed
    /// The frame cryptor of a sender / receiver could not be attached: the
    /// stream would travel or render in the clear, so the negotiation is refused.
    case cryptorFailed
}

/// Group calls v2 (spec §4.4) — the plumbing both PeerConnections share: the
/// strict M150 configuration of the 1:1 native-SRTP path (GCM only, no TCP host
/// candidates, max-bundle, rtcp-mux require, continual gathering), the
/// delegate -> `GroupPcState` / candidate callbacks, the
/// async SDP helpers and the `transport` stats read of the §4.5 self-check.
///
/// One RTCPeerConnectionFactory for 1:1 and groups: the caller passes
/// `QAudionPeerConnectionFactory.shared`'s factory.
public class GroupPeerBase: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {

    public var onCandidate: ((GroupIceCandidate?) -> Void)?
    public var onState: ((GroupPcState) -> Void)?

    let factory: RTCPeerConnectionFactory
    /// The ICE servers of the next PeerConnection this wrapper builds, and of the
    /// live one after a refresh. Guarded by `stateLock`.
    private var iceServers: [RTCIceServer]
    let stateLock = NSLock()
    var peerConnection: RTCPeerConnection?
    /// The registry of every `statistics` call on this wrapper's connection: a group connection has a gate of its own.
    let statsGate = PeerConnectionStatsGate()
    private var closed = false
    private var tornDown = false

    init(factory: RTCPeerConnectionFactory, iceServers: [RTCIceServer]) {
        self.factory = factory
        self.iceServers = iceServers
        super.init()
    }

    // MARK: Construction

    /// Builds the PeerConnection. `QaudionRuntimeTuning.setRequireDtlsPqc` is NOT
    /// called here: the setting is process-wide, so a group start would change the
    /// requirement of a 1:1 call running at the same time (the 1:1 path sets it at every
    /// call start from the `calls.dtls_pqc_required` remote gate). The group level is enforced by
    /// qjanus itself (DTLS 1.3 + X25519MLKEM768 only, fail-closed), the DTLS pin
    /// binds the node to its published certificate and `GroupTransportPolicy`
    /// checks version / cipher / SRTP profile after connect.
    func makePeerConnection() throws -> RTCPeerConnection {
        // A wrapper closed before it started (the session was torn down while the
        // start was in flight) must never build a PeerConnection nobody closes.
        guard !isClosed else { throw GroupPeerError.notStarted }
        stateLock.lock()
        let servers = iceServers
        stateLock.unlock()
        let configuration = QAudionPeerConnectionFactory.defaultConfiguration(
            iceServers: servers, nativeSrtpEnabledLocally: true)
        configuration.iceTransportPolicy = .all
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
            throw GroupPeerError.factoryRefused
        }
        stateLock.lock()
        if closed {
            stateLock.unlock()
            pc.close()
            throw GroupPeerError.notStarted
        }
        peerConnection = pc
        stateLock.unlock()
        return pc
    }

    /// Refreshed TURN credentials (hourly): the same configuration the PeerConnection
    /// was built with, only `iceServers` differ, so nothing else is reset. Best effort:
    /// the next restart or rejoin carries fresh credentials anyway. Mirrors the 1:1
    /// `QAudionPeerConnection.updateIceServers`.
    public func updateIceServers(_ servers: [GroupCallWire.IceServer]) {
        let updated = servers.map { RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential) }
        stateLock.lock()
        iceServers = updated
        let pc = closed ? nil : peerConnection
        stateLock.unlock()
        guard let pc = pc else { return }
        let configuration = QAudionPeerConnectionFactory.defaultConfiguration(
            iceServers: updated, nativeSrtpEnabledLocally: true)
        configuration.iceTransportPolicy = .all
        _ = pc.setConfiguration(configuration)
    }

    var currentPeerConnection: RTCPeerConnection? {
        stateLock.lock(); defer { stateLock.unlock() }
        return peerConnection
    }

    var isClosed: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return closed
    }

    /// Keeps only mid / rid / repaired-rid / transport-wide-cc negotiable on
    /// `transceiver` (spec §4.4). The SDP munging of `GroupSdpRules` is the
    /// backstop; asking the transceiver first means a well-behaved SDP needs no
    /// munging at all.
    func restrictHeaderExtensions(_ transceiver: RTCRtpTransceiver) {
        let extensions = transceiver.headerExtensionsToNegotiate
        var changed = false
        for entry in extensions where !GroupSdpRules.isAllowedExtension(uri: entry.uri) {
            entry.direction = .stopped
            changed = true
        }
        guard changed else { return }
        _ = try? transceiver.setHeaderExtensionsToNegotiate(extensions)
    }

    // MARK: Async SDP helpers

    func createOffer(_ constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        guard let pc = currentPeerConnection else { throw GroupPeerError.notStarted }
        return try await withCheckedThrowingContinuation { continuation in
            pc.offer(for: constraints) { description, error in
                if let description = description {
                    continuation.resume(returning: description)
                } else {
                    continuation.resume(throwing: error ?? GroupPeerError.sdpFailed("offer"))
                }
            }
        }
    }

    func createAnswer(_ constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
        guard let pc = currentPeerConnection else { throw GroupPeerError.notStarted }
        return try await withCheckedThrowingContinuation { continuation in
            pc.answer(for: constraints) { description, error in
                if let description = description {
                    continuation.resume(returning: description)
                } else {
                    continuation.resume(throwing: error ?? GroupPeerError.sdpFailed("answer"))
                }
            }
        }
    }

    func setLocal(_ description: RTCSessionDescription) async throws {
        guard let pc = currentPeerConnection else { throw GroupPeerError.notStarted }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(description) { error in
                if let error = error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    func setRemote(_ description: RTCSessionDescription) async throws {
        guard let pc = currentPeerConnection else { throw GroupPeerError.notStarted }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(description) { error in
                if let error = error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    // MARK: GroupPeerLink (shared part)

    public func addRemoteCandidate(_ candidate: GroupIceCandidate?) async {
        guard let pc = currentPeerConnection, let candidate = candidate else { return }
        let ice = RTCIceCandidate(sdp: candidate.candidate, sdpMLineIndex: candidate.sdpMLineIndex, sdpMid: candidate.sdpMid)
        try? await pc.add(ice)
    }

    /// The `transport` stats row: DTLS version, DTLS cipher, SRTP cipher and the
    /// selected local candidate type. nil until the row exists.
    public func transportObservation() async -> GroupTransportPolicy.Observed? {
        guard let report = await statsReport() else { return nil }
        for (_, stat) in report.statistics where stat.type == "transport" {
            let tls = stat.values["tlsVersion"] as? String
            let cipher = stat.values["dtlsCipher"] as? String
            let srtp = stat.values["srtpCipher"] as? String
            var candidateType: String?
            if let pairId = stat.values["selectedCandidatePairId"] as? String,
               let pair = report.statistics[pairId],
               let localId = pair.values["localCandidateId"] as? String,
               let local = report.statistics[localId] {
                candidateType = local.values["candidateType"] as? String
            }
            return GroupTransportPolicy.Observed(tlsVersion: tls, dtlsCipher: cipher, srtpCipher: srtp, candidateType: candidateType)
        }
        return nil
    }

    func statsReport() async -> RTCStatisticsReport? {
        guard let pc = currentPeerConnection else { return nil }
        return await withCheckedContinuation { continuation in
            statsGate.statistics(of: pc) { report in continuation.resume(returning: report) }
        }
    }

    /// True for exactly ONE caller: the `close()` that owns the ordered teardown
    /// (spec §12.1). A wrapper is single-use, and the hub is shared by every
    /// wrapper of the call, so a second `close()` must not forget the cryptors a
    /// newer wrapper attached.
    func beginTeardown() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if tornDown { return false }
        tornDown = true
        return true
    }

    /// Closes the PeerConnection; idempotent. The frame cryptors are never
    /// disabled before this (a disabled cryptor passes frames in the clear on this
    /// build, spec §12.1): callers silence + detach their tracks first, close, and
    /// only then drop the cryptors.
    func closePeerConnection() {
        stateLock.lock()
        if closed {
            stateLock.unlock()
            return
        }
        closed = true
        let pc = peerConnection
        peerConnection = nil
        stateLock.unlock()
        onState = nil
        onCandidate = nil
        statsGate.close()
        pc?.close()
    }

    // MARK: RTCPeerConnectionDelegate

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        guard !isClosed else { return }
        let mapped: GroupPcState
        switch newState {
        case .new: mapped = .new
        case .connecting: mapped = .connecting
        case .connected: mapped = .connected
        case .disconnected: mapped = .disconnected
        case .failed: mapped = .failed
        case .closed: mapped = .closed
        @unknown default: mapped = .connecting
        }
        onState?(mapped)
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete, !isClosed { onCandidate?(nil) }
    }

    public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard !isClosed else { return }
        onCandidate?(GroupIceCandidate(sdpMid: candidate.sdpMid, sdpMLineIndex: candidate.sdpMLineIndex, candidate: candidate.sdp))
    }
}

// MARK: - Publisher

/// The publisher PeerConnection (spec §4.2): audio (Opus 60 ms / 32 kbps CBR,
/// the 1:1 profile) and video (VP8 simulcast l/m/h) transceivers, send-only,
/// with the frame cryptors attached BEFORE the offer exists.
public final class GroupPublisherPeer: GroupPeerBase, GroupPublisherLink, @unchecked Sendable {

    /// Spec §4.4: rid, downscale, fps, bitrate of the three encodings. The frame rate is the
    /// SAME on all three: libvpx refuses a simulcast set whose layers differ in it (-15 at
    /// `InitEncode`, no video ever sent), see `GroupSimulcastLadder`.
    static let simulcast: [GroupSimulcastLadder.Layer] = GroupSimulcastLadder.layers

    /// The `sendEncodings` of the video transceiver, built from `simulcast`.
    static func videoSendEncodings() -> [RTCRtpEncodingParameters] {
        simulcast.map { layer in
            let encoding = RTCRtpEncodingParameters()
            encoding.rid = layer.rid
            encoding.isActive = true
            encoding.scaleResolutionDownBy = NSNumber(value: layer.scale)
            encoding.maxFramerate = NSNumber(value: layer.fps)
            encoding.maxBitrateBps = NSNumber(value: layer.maxBps)
            encoding.numTemporalLayers = NSNumber(value: layer.temporalLayers)
            return encoding
        }
    }

    public typealias CameraResult = GroupCameraResult

    private let hub: GroupFrameCryptorHub
    private let selfPseudonym: String
    private var audioTrack: RTCAudioTrack?
    private var videoTrack: RTCVideoTrack?
    private var videoSource: RTCVideoSource?
    private var audioSender: RTCRtpSender?
    private var videoSender: RTCRtpSender?
    /// `start()` cleared the hub's sender books for this wrapper: `close()` owes
    /// them a release (and only then).
    private var ownsSenderCryptors = false
    private var capturer: RTCCameraVideoCapturer?
    private var tuning: GroupNativeTuning?
    private var micEnabled = true
    /// Guards `sourceLayerCap`, `requestedLayerCount`, `singleLayerFallback` and the
    /// read-modify-write of the video sender's parameters: the publish policy calls
    /// `setActiveLayers` from notification / timer threads while `applyAnswer` runs on the
    /// publisher queue and the camera / encoder watch run in their own tasks. Held across
    /// `sender.parameters` (a blocking hop to the WebRTC signaling thread), so it is never
    /// taken by `close()` or by anything else the signaling thread runs.
    private let layerLock = NSLock()
    /// The media references (`capturer`, `tuning`, both tracks, the video source, both senders),
    /// `micEnabled` and `closing`. Leaf lock: never held across a WebRTC call, a `stopCapture` or
    /// a last release, so `close()` may take it on the signaling thread. Order: layerLock -> senderLock.
    private let senderLock = NSLock()
    /// Set by `close()` in the same locked section that takes the references out; read and
    /// written only under `senderLock`. A camera start that finishes after it stops its capturer
    /// instead of storing it.
    private var closing = false
    /// How many of the three simulcast encodings the CAPTURE can feed: libwebrtc drops
    /// the top layer for a source below ~720p, so a smaller source publishes l,m (or l).
    private var sourceLayerCap = 3
    /// How many encodings the publish policy wants active (3 = all), re-applied after every
    /// answer (see `applyAnswer`).
    private var requestedLayerCount = 3
    /// Set by `fallBackToSingleLayer()` (the camera is on, the encoder produced no frame):
    /// caps every later `setActiveLayers` at the l layer until the camera is switched on again.
    private var singleLayerFallback = false

    /// 720p and up feeds l+m+h (1280x720), 360p and up l+m, anything smaller only l.
    static func layerCap(forHeight height: Int32) -> Int {
        if height >= 720 { return 3 }
        if height >= 360 { return 2 }
        return 1
    }

    /// Our own camera track (nil while the camera is off), for the self tile.
    public var onLocalVideoTrack: ((RTCVideoTrack?) -> Void)?

    /// The numeric `grp audio cap ...` line of the audio sender's read-back (a diagnostic line for the
    /// session's `diagLog`). Set before `start()`.
    public var onAudioSenderLine: ((String) -> Void)?

    public init(factory: RTCPeerConnectionFactory, iceServers: [RTCIceServer],
                cryptors: GroupFrameCryptorHub, selfPseudonym: String) {
        self.hub = cryptors
        self.selfPseudonym = selfPseudonym
        super.init(factory: factory, iceServers: iceServers)
    }

    /// A start that fails (a cryptor that cannot be attached included, spec §12.9)
    /// tears the wrapper down at once, in the §12.1 order: nothing half-built is
    /// left open for a caller to forget.
    public func start() async throws {
        do {
            try await startTransceivers()
        } catch {
            close()
            throw error
        }
    }

    private func startTransceivers() async throws {
        let pc = try makePeerConnection()
        // The claim (ownership of the hub's sender books and the tuning store) is taken under the
        // leaf lock, before any effect on the hub: a `close()` that already ran raised `closing`
        // and never releases the books, so a start that lost the race must leave them untouched.
        let newTuning = GroupNativeTuning()
        let claimed = senderLock.withLock { () -> Bool in
            guard !closing else { return false }
            ownsSenderCryptors = true
            tuning = newTuning
            return true
        }
        guard claimed else {
            newTuning.stop()
            throw GroupPeerError.notStarted
        }
        // Sender ids are the (fixed) track ids: entries left by a previous
        // publisher PeerConnection of this call (which has been closed by now)
        // must not make `attachSender` believe a sender of THIS one already has
        // its cryptor. Forgetting an entry disables nothing.
        hub.releaseSenders()

        // Audio.
        let audioSource = factory.audioSource(with: nil)
        let audio = factory.audioTrack(with: audioSource, trackId: "audio0")
        let initialMic = senderLock.withLock { micEnabled }
        audio.isEnabled = initialMic
        let audioInit = RTCRtpTransceiverInit()
        audioInit.direction = .sendOnly
        audioInit.streamIds = ["qa"]
        guard let audioTransceiver = pc.addTransceiver(with: audio, init: audioInit) else { throw GroupPeerError.transceiverFailed }
        // Kept before the cryptor attach: a start that fails from here on is torn
        // down by `close()`, which must be able to detach this sender's track.
        // `micEnabled` is read in the same locked section that publishes the track, so a mute
        // pressed while this start was running is applied to the new track, not lost.
        let audioSenderRef = audioTransceiver.sender
        // A `close()` that already ran took the references out and raised `closing`: nothing is
        // published into a wrapper that was closed meanwhile (`start()` closes again, a no-op).
        let published: Bool? = senderLock.withLock {
            guard !closing else { return nil }
            audioTrack = audio
            audioSender = audioSenderRef
            return micEnabled
        }
        guard let currentMic = published else { throw GroupPeerError.notStarted }
        if currentMic != initialMic { audio.isEnabled = currentMic }
        restrictHeaderExtensions(audioTransceiver)
        applyAudioSenderProfile(audioTransceiver.sender)
        // Fail closed (spec §12.9): a sender without its cryptor would publish in
        // the clear, so a cryptor that cannot be created aborts the publish.
        guard hub.attachSender(audioTransceiver.sender, participantId: selfPseudonym) else { throw GroupPeerError.cryptorFailed }

        // Video: always present (a camera toggle is a `configure`, never a
        // renegotiation), disabled until the camera runs.
        let source = factory.videoSource(forScreenCast: false)
        let video = factory.videoTrack(with: source, trackId: "video0")
        video.isEnabled = false
        let videoInit = RTCRtpTransceiverInit()
        videoInit.direction = .sendOnly
        videoInit.streamIds = ["qa"]
        videoInit.sendEncodings = Self.videoSendEncodings()
        guard let videoTransceiver = pc.addTransceiver(with: video, init: videoInit) else { throw GroupPeerError.transceiverFailed }
        let videoSenderRef = videoTransceiver.sender
        let videoPublished: Bool = senderLock.withLock {
            guard !closing else { return false }
            videoSource = source
            videoTrack = video
            videoSender = videoSenderRef
            return true
        }
        guard videoPublished else { throw GroupPeerError.notStarted }
        restrictHeaderExtensions(videoTransceiver)
        guard hub.attachSender(videoTransceiver.sender, participantId: selfPseudonym) else { throw GroupPeerError.cryptorFailed }
    }

    public func createOffer(iceRestart: Bool) async throws -> String {
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: iceRestart ? ["IceRestart": "true"] : nil, optionalConstraints: nil)
        let offer = try await createOffer(constraints)
        let munged = GroupSdpRules.mungeLocal(offer.sdp, role: .publisherOffer)
        try await setLocal(RTCSessionDescription(type: .offer, sdp: munged))
        reassertAudioSenderProfile()
        return munged
    }

    public func applyAnswer(_ sdp: String) async throws {
        // Spec §12.8: an answer whose video is not VP8 is refused, not decoded.
        guard GroupSdpRules.activeVideoSectionsWithoutVp8(in: sdp).isEmpty else { throw GroupPeerError.sdpFailed("video_codec") }
        try await setRemote(RTCSessionDescription(type: .answer, sdp: GroupSdpRules.mungeRemote(sdp)))
        reassertAudioSenderProfile()
        // An answer sets every encoding's `active` from its simulcast line, and the offer
        // never marks a layer inactive (`GroupSdpRules.activateSimulcastLayers`): the layers
        // the thermal / congestion policy wants off are switched off again here.
        // The request is re-applied as it stands under the lock, never read and written back:
        // a policy change landing meanwhile must not be overwritten by a stale count.
        layerLock.withLock { applyActiveLayersLocked() }
    }

    /// Cumulative outbound counters (diagnosis only): audio bytes, and video bytes /
    /// encoded frames summed over the simulcast layers (one `outbound-rtp` row each).
    public func outboundStats() async -> GroupPublisherStats? {
        guard let report = await statsReport() else { return nil }
        var audioBytes = 0
        var videoBytes = 0
        var frames = 0
        var rows = 0
        for (_, stat) in report.statistics where stat.type == "outbound-rtp" {
            rows += 1
            let bytes = (stat.values["bytesSent"] as? NSNumber)?.intValue ?? 0
            if (stat.values["kind"] as? String) == "video" {
                videoBytes += bytes
                frames += (stat.values["framesEncoded"] as? NSNumber)?.intValue ?? 0
            } else {
                audioBytes += bytes
            }
        }
        guard rows > 0 else { return nil }
        return GroupPublisherStats(audioBytesSent: audioBytes, videoBytesSent: videoBytes, framesEncoded: frames)
    }

    /// Spec §12.1 teardown order. The sender cryptors stay ENABLED the whole time
    /// (a disabled one passes frames in the clear on this build, and the live
    /// microphone track would feed it):
    ///  1. silence the tracks,
    ///  2. detach them from their senders (`replaceTrack(null)`): no frame is left
    ///     to travel,
    ///  3. close the PeerConnection,
    ///  4. only then drop the cryptors (only OUR senders': the receivers belong to
    ///     the subscriber).
    /// Runs once; a second `close()` (the session and the link both close) is a no-op.
    public func close() {
        guard beginTeardown() else { return }
        // Every reference is taken out under the leaf lock and `closing` is raised in the same
        // section; the calls on them run outside it (and keep the objects alive until the end).
        var cap: RTCCameraVideoCapturer?
        var tun: GroupNativeTuning?
        var aT: RTCAudioTrack?
        var vT: RTCVideoTrack?
        var vS: RTCVideoSource?
        var aS: RTCRtpSender?
        var vSn: RTCRtpSender?
        senderLock.withLock {
            closing = true
            cap = capturer
            tun = tuning
            aT = audioTrack
            vT = videoTrack
            vS = videoSource
            aS = audioSender
            vSn = videoSender
            capturer = nil
            tuning = nil
            audioTrack = nil
            videoTrack = nil
            videoSource = nil
            audioSender = nil
            videoSender = nil
        }
        cap?.stopCapture()
        tun?.stop()
        aT?.isEnabled = false
        vT?.isEnabled = false
        aS?.track = nil
        vSn?.track = nil
        closePeerConnection()
        if ownsSenderCryptors { hub.releaseSenders() }
        onLocalVideoTrack = nil
        withExtendedLifetime((cap, tun, aT, vT, vS, aS, vSn)) {}
    }

    // MARK: Controls

    public func setMicrophoneEnabled(_ enabled: Bool) {
        let track: RTCAudioTrack? = senderLock.withLock {
            micEnabled = enabled
            return audioTrack
        }
        track?.isEnabled = enabled
        // A second call may have landed between the locked store and the assignment above and
        // had its value overwritten here: the last stored value wins (one re-read, no loop).
        let current = senderLock.withLock { micEnabled }
        if current != enabled { track?.isEnabled = current }
    }

    /// Camera on / off. Started only after the permission is granted.
    public func setCameraEnabled(_ enabled: Bool) async -> CameraResult {
        let (videoRef, sourceRef, isClosing) = senderLock.withLock { (videoTrack, videoSource, closing) }
        guard !isClosing, let video = videoRef, let source = sourceRef else { return .notReady }
        if !enabled {
            stopCapturer()
            video.isEnabled = false
            layerLock.withLock { singleLayerFallback = false }
            onLocalVideoTrack?(nil)
            return .stopped
        }
        // A new attempt starts from the full ladder again.
        layerLock.withLock { singleLayerFallback = false }
        #if os(iOS)
        let granted = await Self.cameraAccess()
        guard granted else { return .permissionDenied }
        let devices = RTCCameraVideoCapturer.captureDevices()
        guard let camera = devices.first(where: { $0.position == .front }) ?? devices.first else { return .noCamera }
        let format = Self.closestFormat(for: camera)
        guard let selected = format else { return .noCamera }
        let cap = Self.layerCap(forHeight: CMVideoFormatDescriptionGetDimensions(selected.formatDescription).height)
        layerLock.withLock { sourceLayerCap = cap }
        let fps = selected.videoSupportedFrameRateRanges.compactMap { Int($0.maxFrameRate) }.filter { $0 <= 30 }.max() ?? 30
        let newCapturer = RTCCameraVideoCapturer(delegate: source)
        let started: Bool = await withCheckedContinuation { continuation in
            newCapturer.startCapture(with: camera, format: selected, fps: fps) { error in
                continuation.resume(returning: error == nil)
            }
        }
        guard started else { return .noCamera }
        // The decision and the store share one locked section with `close()`'s swap: either the
        // capturer is stored (and `close()` stops it) or it is stopped here, never left running.
        // A capturer that this one replaces is handed back and stopped outside the lock.
        let (stored, old) = senderLock.withLock { () -> (Bool, RTCCameraVideoCapturer?) in
            guard !closing else { return (false, nil) }
            let previous = capturer
            capturer = newCapturer
            return (true, previous)
        }
        if !stored {
            await newCapturer.stopCapture()
            return .stopped
        }
        if let old = old {
            await old.stopCapture()
        }
        video.isEnabled = true
        layerLock.withLock { applyActiveLayersLocked() }
        // A `close()` that ran while the camera was starting has torn the track down:
        // do not hand it to the self tile.
        let stillOpen = senderLock.withLock { !closing }
        guard stillOpen else { return .stopped }
        onLocalVideoTrack?(video)
        return .started
        #else
        return .noCamera
        #endif
    }

    /// Sync on purpose: inside an `async` function `stopCapture()` would bind to the
    /// completion-handler overload the SDK imports as `async` and need an `await`.
    private func stopCapturer() {
        let old: RTCCameraVideoCapturer? = senderLock.withLock {
            let current = capturer
            capturer = nil
            return current
        }
        old?.stopCapture()
    }

    /// Keeps `count` of the three simulcast encodings active (1 = l only,
    /// 2 = l+m, 3 = all): the thermal / congestion policy of `GroupPublishPolicy`.
    public func setActiveLayers(_ count: Int) {
        layerLock.withLock {
            requestedLayerCount = count
            applyActiveLayersLocked()
        }
    }

    /// Safety net of the camera's first-frame watch: the camera is on, the publisher is
    /// connected and the encoder still produced no frame (a failed `InitEncode` stays failed).
    /// Re-configures the sender to the l layer alone, which makes libwebrtc rebuild the
    /// encoder for the reduced set; the cap survives the policy's later `setActiveLayers`
    /// calls until the camera is switched on again.
    public func fallBackToSingleLayer() {
        layerLock.withLock {
            singleLayerFallback = true
            applyActiveLayersLocked()
        }
    }

    /// Caller holds `layerLock` (an `NSLock`, not re-entrant).
    private func applyActiveLayersLocked() {
        guard let sender = senderLock.withLock({ videoSender }) else { return }
        let allowed = min(requestedLayerCount, sourceLayerCap, singleLayerFallback ? 1 : Self.simulcast.count)
        let parameters = sender.parameters
        for (index, encoding) in parameters.encodings.enumerated() { encoding.isActive = index < allowed }
        sender.parameters = parameters
    }

    // MARK: Internals

    /// The 1:1 native-audio sender profile: 32 kbps min = max, a fixed packet time
    /// (`adaptiveAudioPacketTime` stated off, not left to the library default), DSCP high.
    /// Applied when the sender is created and again after every offer / answer, and the
    /// parameters are read back into one numeric `grp audio cap` line.
    private func applyAudioSenderProfile(_ sender: RTCRtpSender) {
        let parameters = sender.parameters
        guard !parameters.encodings.isEmpty else {
            onAudioSenderLine?(GroupDiagnostics.audioSenderLine(
                encodings: 0, minBps: -1, maxBps: -1, adaptivePacketTime: -1, ok: false))
            return
        }
        let pinnedBps: Int = AudioSdpPolicy.maxAverageBitrateBps
        let bps = NSNumber(value: pinnedBps)
        for encoding in parameters.encodings {
            encoding.minBitrateBps = bps
            encoding.maxBitrateBps = bps
            encoding.adaptiveAudioPacketTime = false
        }
        parameters.encodings[0].networkPriority = .high
        sender.parameters = parameters
        let readBack = sender.parameters.encodings
        let first = readBack.first
        let readMin: Int = first?.minBitrateBps?.intValue ?? -1
        let readMax: Int = first?.maxBitrateBps?.intValue ?? -1
        var readAdaptive: Int = -1
        if let first { readAdaptive = first.adaptiveAudioPacketTime ? 1 : 0 }
        let readHighPriority: Bool = first?.networkPriority == .high
        let accepted: Bool = readMin == pinnedBps && readMax == pinnedBps && readAdaptive == 0 && readHighPriority
        onAudioSenderLine?(GroupDiagnostics.audioSenderLine(
            encodings: readBack.count, minBps: readMin, maxBps: readMax, adaptivePacketTime: readAdaptive, ok: accepted))
    }

    /// Re-pins the audio sender after a negotiation (see ``applyAudioSenderProfile``).
    private func reassertAudioSenderProfile() {
        guard let sender = senderLock.withLock({ audioSender }) else { return }
        applyAudioSenderProfile(sender)
    }

    #if os(iOS)
    private static func cameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .video) { granted in continuation.resume(returning: granted) }
            }
        default: return false
        }
    }

    private static func closestFormat(for camera: AVCaptureDevice) -> AVCaptureDevice.Format? {
        RTCCameraVideoCapturer.supportedFormats(for: camera).min { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return abs(da.width - 1280) + abs(da.height - 720) < abs(db.width - 1280) + abs(db.height - 720)
        }
    }
    #endif
}

// MARK: - Subscriber

/// The multistream subscriber PeerConnection (spec §4.3): Janus offers, we
/// answer. Every receiver gets its frame cryptor (participantId = the
/// publisher's pseudonym) BEFORE the answer exists, so no frame is ever
/// rendered without one.
public final class GroupSubscriberPeer: GroupPeerBase, GroupSubscriberLink, @unchecked Sendable {

    public enum TrackKind: Sendable { case audio, video }

    public struct RemoteTrack {
        /// Publisher pseudonym.
        public let feedId: String
        /// Subscriber-side mid.
        public let mid: String
        public let kind: TrackKind
        public let isScreenShare: Bool
        /// nil = the stream went away.
        public let track: RTCMediaStreamTrack?
    }

    public var onRemoteTrack: ((RemoteTrack) -> Void)?

    private let hub: GroupFrameCryptorHub
    private var streamsByMid: [String: VideoRoomStream] = [:]
    private var reported: [String: (signature: String, feedId: String, kind: TrackKind, screen: Bool)] = [:]
    private var restrictedMids: Set<String> = []
    /// `start()` cleared the hub's receiver books for this wrapper: `close()` owes
    /// them a release (and only then).
    private var ownsReceiverCryptors = false

    public init(factory: RTCPeerConnectionFactory, iceServers: [RTCIceServer], cryptors: GroupFrameCryptorHub) {
        self.hub = cryptors
        super.init(factory: factory, iceServers: iceServers)
    }

    public func start() async throws {
        _ = try makePeerConnection()
        // Receiver ids can repeat across PeerConnections: entries of a previous
        // subscriber (closed by now) must not make `attachReceiver` believe a
        // receiver of THIS one already has its cryptor. Forgetting an entry
        // disables nothing.
        hub.releaseReceivers()
        ownsReceiverCryptors = true
    }

    public func acceptOffer(_ sdp: String, streams: [VideoRoomStream]) async throws -> String {
        guard let pc = currentPeerConnection else { throw GroupPeerError.notStarted }
        // Spec §12.8: an offer with a video stream that is not VP8 is refused, not decoded.
        guard GroupSdpRules.activeVideoSectionsWithoutVp8(in: sdp).isEmpty else { throw GroupPeerError.sdpFailed("video_codec") }
        try await setRemote(RTCSessionDescription(type: .offer, sdp: GroupSdpRules.mungeRemote(sdp)))
        let mapped = Dictionary(streams.filter { $0.feedId != nil }.map { ($0.mid, $0) }, uniquingKeysWith: { _, new in new })
        stateLock.withLock { streamsByMid = mapped }
        try prepareTransceivers(of: pc)
        let answer = try await createAnswer(RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let munged = GroupSdpRules.mungeLocal(answer.sdp, role: .subscriberAnswer)
        try await setLocal(RTCSessionDescription(type: .answer, sdp: munged))
        return munged
    }

    /// After every remote offer: restrict extensions of new transceivers, bind
    /// cryptors to the right publisher, report tracks that appeared, moved or
    /// went away. Fail closed (spec §4.3 / §5.3): every audio / video receiver
    /// gets a cryptor before the answer exists, and a receiver that is not a
    /// known, enabled publisher stream gets one bound to an id nobody holds a
    /// key for, so whatever arrives on it is discarded, never played in the clear.
    private func prepareTransceivers(of pc: RTCPeerConnection) throws {
        stateLock.lock()
        let byMid = streamsByMid
        stateLock.unlock()
        var seen = Set<String>()
        for transceiver in pc.transceivers {
            let mid = transceiver.mid
            guard !mid.isEmpty else { continue }
            seen.insert(mid)
            if !restrictedMids.contains(mid) {
                restrictedMids.insert(mid)
                restrictHeaderExtensions(transceiver)
            }
            guard transceiver.mediaType == .audio || transceiver.mediaType == .video else { continue }
            guard let stream = byMid[mid], let feed = stream.feedId, !stream.disabled else {
                // Spec §12.1: an unmapped / inactive / unknown receiver ALWAYS has an
                // enabled cryptor, bound to the sentinel that holds no key, so its
                // frames are dropped; it is never switched off (a disabled cryptor
                // would pass them through). One that cannot be created refuses the
                // negotiation (§12.9). The second guard: an unmapped AUDIO track is
                // also muted, so nothing of it can be played.
                guard hub.attachReceiver(transceiver.receiver, participantId: GroupFrameCryptorHub.unboundParticipantId) else {
                    throw GroupPeerError.cryptorFailed
                }
                if transceiver.mediaType == .audio { transceiver.receiver.track?.isEnabled = false }
                if let old = reported.removeValue(forKey: mid) {
                    onRemoteTrack?(RemoteTrack(feedId: old.feedId, mid: mid, kind: old.kind, isScreenShare: old.screen, track: nil))
                }
                continue
            }
            // A mid that moved to another publisher is REBOUND: the hub attaches the
            // new cryptor before it forgets the old one.
            guard hub.attachReceiver(transceiver.receiver, participantId: feed) else { throw GroupPeerError.cryptorFailed }
            if transceiver.mediaType == .audio { transceiver.receiver.track?.isEnabled = true }
            let kind: TrackKind = transceiver.mediaType == .video ? .video : .audio
            let screen = stream.isScreenShare
            let signature = "\(feed)|\(screen)"
            if reported[mid]?.signature == signature { continue }
            if let old = reported[mid] {
                onRemoteTrack?(RemoteTrack(feedId: old.feedId, mid: mid, kind: old.kind, isScreenShare: old.screen, track: nil))
            }
            reported[mid] = (signature: signature, feedId: feed, kind: kind, screen: screen)
            if let track = transceiver.receiver.track {
                onRemoteTrack?(RemoteTrack(feedId: feed, mid: mid, kind: kind, isScreenShare: screen, track: track))
            }
        }
        for (mid, old) in reported where !seen.contains(mid) {
            reported[mid] = nil
            onRemoteTrack?(RemoteTrack(feedId: old.feedId, mid: mid, kind: old.kind, isScreenShare: old.screen, track: nil))
        }
    }

    /// Per-mid inbound video loss counters, decoded audio levels (measured after
    /// decryption) and the available incoming bitrate.
    public func inboundStats() async -> GroupSubscriberStats? {
        guard let pc = currentPeerConnection, let report = await statsReport() else { return nil }
        var midByTrack: [String: String] = [:]
        for transceiver in pc.transceivers {
            if let trackId = transceiver.receiver.track?.trackId, !transceiver.mid.isEmpty { midByTrack[trackId] = transceiver.mid }
        }
        var videos: [GroupInboundVideoStat] = []
        var levels: [String: Double] = [:]
        var audios: [GroupInboundAudioStat] = []
        var available: Double?
        for (_, stat) in report.statistics {
            if stat.type == "inbound-rtp" {
                let mid = (stat.values["mid"] as? String) ?? (stat.values["trackIdentifier"] as? String).flatMap { midByTrack[$0] }
                guard let mid = mid else { continue }
                let kind = stat.values["kind"] as? String
                if kind == "video" {
                    videos.append(GroupInboundVideoStat(
                        mid: mid,
                        packetsLost: (stat.values["packetsLost"] as? NSNumber)?.intValue ?? 0,
                        packetsReceived: (stat.values["packetsReceived"] as? NSNumber)?.intValue ?? 0,
                        frameWidth: (stat.values["frameWidth"] as? NSNumber)?.intValue ?? 0,
                        frameHeight: (stat.values["frameHeight"] as? NSNumber)?.intValue ?? 0))
                } else if kind == "audio" {
                    levels[mid] = (stat.values["audioLevel"] as? NSNumber)?.doubleValue ?? 0
                    audios.append(GroupInboundAudioStat(
                        mid: mid,
                        bytesReceived: (stat.values["bytesReceived"] as? NSNumber)?.intValue ?? 0,
                        packetsLost: (stat.values["packetsLost"] as? NSNumber)?.intValue ?? 0))
                }
            } else if stat.type == "candidate-pair",
                      (stat.values["nominated"] as? NSNumber)?.boolValue == true,
                      let bps = (stat.values["availableIncomingBitrate"] as? NSNumber)?.doubleValue {
                available = bps
            }
        }
        return GroupSubscriberStats(videos: videos, availableIncomingBps: available, audioLevels: levels, audios: audios)
    }

    public func close() {
        guard beginTeardown() else { return }
        for (mid, old) in reported {
            onRemoteTrack?(RemoteTrack(feedId: old.feedId, mid: mid, kind: old.kind, isScreenShare: old.screen, track: nil))
        }
        reported.removeAll()
        onRemoteTrack = nil
        // Spec §12.1: mute what is still playing, close the PeerConnection, drop the
        // receiver cryptors only afterwards (none is ever disabled). Only the
        // receivers: our own senders belong to the publisher, which keeps running
        // when just the subscriber is dropped.
        if let pc = currentPeerConnection {
            for transceiver in pc.transceivers where transceiver.mediaType == .audio {
                transceiver.receiver.track?.isEnabled = false
            }
        }
        closePeerConnection()
        if ownsReceiverCryptors { hub.releaseReceivers() }
    }
}

// MARK: - Native tuning

/// Process-wide native Opus tuning of the 1:1 native path, applied for the
/// life of a group call: FEC floor 10 %, adaptive encoder / decoder
/// complexity that follows the thermal and power state (same policies and
/// hysteresis drivers as `QAudionPeerConnection`).
final class GroupNativeTuning {
    private let lock = NSLock()
    private var encoderDriver: ComplexityHysteresisDriver?
    private var decoderDriver: ComplexityHysteresisDriver?
    private var thermalObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?

    init() {
        let hint = DeviceCapabilityHint(
            isOldDevice: QaudionDeviceClass.isA11OrEarlier(),
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled)
        let tier = ThermalTier(from: ProcessInfo.processInfo.thermalState)
        let clock: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
        let encoder = ComplexityHysteresisDriver(
            initial: AdaptiveOpusComplexityPolicy.target(thermalTier: tier, device: hint),
            ladder: AdaptiveOpusComplexityPolicy.ladder(for: hint), nowMs: clock)
        let decoder = ComplexityHysteresisDriver(
            initial: AdaptiveOpusDecoderComplexityPolicy.target(thermalTier: tier, device: hint),
            ladder: AdaptiveOpusDecoderComplexityPolicy.ladder(for: hint), nowMs: clock)
        encoderDriver = encoder
        decoderDriver = decoder
        QaudionRuntimeTuning.setMinPacketLossPercent(PlpPolicy.minPct)
        QaudionRuntimeTuning.applyLossPolicySw3()
        QaudionRuntimeTuning.setEncoderComplexity(encoder.currentComplexity)
        QaudionRuntimeTuning.setDecoderComplexity(decoder.currentComplexity)
        let reapply: () -> Void = { [weak self] in self?.reapply() }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in reapply() }
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { _ in reapply() }
    }

    private func reapply() {
        let hint = DeviceCapabilityHint(
            isOldDevice: QaudionDeviceClass.isA11OrEarlier(),
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled)
        let tier = ThermalTier(from: ProcessInfo.processInfo.thermalState)
        lock.lock()
        let newEncoder = encoderDriver?.update(target: AdaptiveOpusComplexityPolicy.target(thermalTier: tier, device: hint))
        let newDecoder = decoderDriver?.update(target: AdaptiveOpusDecoderComplexityPolicy.target(thermalTier: tier, device: hint))
        lock.unlock()
        if let newEncoder = newEncoder { QaudionRuntimeTuning.setEncoderComplexity(newEncoder) }
        if let newDecoder = newDecoder { QaudionRuntimeTuning.setDecoderComplexity(newDecoder) }
    }

    func stop() {
        if let observer = thermalObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = powerObserver { NotificationCenter.default.removeObserver(observer) }
        thermalObserver = nil
        powerObserver = nil
    }
}
#endif
