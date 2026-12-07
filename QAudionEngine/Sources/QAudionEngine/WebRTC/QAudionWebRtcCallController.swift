import Foundation
import CryptoKit
import Network
#if canImport(WebRTC)
import WebRTC
#if os(iOS)
import AVFoundation
#endif

/// Orchestrates a single 1:1 WebRTC call from the iOS side. Bridges the
/// existing CallingApi signaling (call_offer / call_answer / call_ice /
/// call_hangup) onto a [QAudionPeerConnection].
///
/// **Caller flow:**
/// ```swift
///   let ctrl = QAudionWebRtcCallController(callingApi: callingApi,
///                                            relayProvider: relayProvider)
///   try await ctrl.startOutgoingCall(recipientId: peerId, audioOnly: true)
/// ```
/// `startOutgoingCall` fetches TURN credentials, builds the peer
/// connection, generates the SDP offer, and ships via
/// `CallingApi.sendCallOffer`. Subsequent inbound `call_answer` /
/// `call_ice` envelopes must be routed through the
/// `handleRemoteAnswer(sdp:)` / `handleRemoteIce(...)` methods.
///
/// **Callee flow:**
/// ```swift
///   try await ctrl.acceptIncomingCall(callerId: peerId, offerSdp: sdp)
/// ```
/// Builds the peer connection, applies the remote offer, generates the
/// answer, ships via `CallingApi.sendCallAnswer`. Subsequent inbound
/// `call_ice` envelopes are also routed through `handleRemoteIce(...)`.
public final class QAudionWebRtcCallController: NSObject, QAudionPeerConnection.Delegate, @unchecked Sendable {

    public enum State: Equatable {
        case idle
        case outgoingOffering
        case incomingAnswering
        case connecting
        case connected
        case disconnected
        case failed(String)
    }

    public private(set) var state: State = .idle {
        didSet { onStateChange?(state) }
    }
    public var onStateChange: ((State) -> Void)?
    public var onIceConnectionState: ((RTCIceConnectionState) -> Void)?

    /// W-SHIELDWIRE (2026-08-17) — fired once per ICE connect/reconnect with
    /// the ACTUAL negotiated candidate-pair type ("relay", "srflx", "prflx",
    /// or "host"), read live from `RTCStatistics` — never re-derived from
    /// `TransportGate.forcesRelay`. Before this, the in-call shield's P2P/
    /// TURN/RELAY badge just echoed back the static Settings choice at the
    /// moment ICE connected, so it showed "P2P" under AUTO/P2P mode even on
    /// the real occasions ICE itself fell back to a relay candidate, and
    /// showed the identical "TURN" label for both the TURN-only and the
    /// (distinct, WS-relay) Relay-only settings — the shield could never
    /// actually disagree with what the user had picked, which is what made
    /// it look like the setting "did nothing" (Pavel, live device test).
    public var onActiveCandidatePairType: ((String) -> Void)?

    /// W-VPNCALLGATE (2026-08-26) — the selected candidate pair's REMOTE
    /// address (not the type — `onActiveCandidatePairType` above already
    /// covers that), for the VPN call-media gate: `AppState`/`VpnService`
    /// punch this one destination out of the WireGuard tunnel's `allowedIPs`
    /// for the call's duration (see `CidrExclusion` kdoc — mirrors Android's
    /// `07c517b9a` `CallController`-state gate, which iOS has no per-app
    /// exclusion API to replicate directly). `nil` when no pair has resolved
    /// yet or the resolved remote candidate's stat carries no address field.
    /// Fires from the SAME `resolveAndApplyRouteTier` poll as
    /// `onActiveCandidatePairType`, so it shares that method's cadence and
    /// the same "no confirmed delegate event, stats-polling only" gap noted
    /// in that method's doc.
    public var onActiveCandidatePairRemoteHost: ((String?) -> Void)?

    /// W419/W-ICEVIS — this engine target cannot reach `RTLog` (app-target
    /// only, same constraint `CallKitProvider.log` was added for earlier).
    /// Every `print("[WebRTC] ...")` in this file was therefore invisible
    /// in every remote log pull no matter how many calls were made — the
    /// ICE/DTLS state comments below say "crucial for diagnosing" while
    /// shipping nothing. Set from the app target alongside construction.
    public var log: ((String) -> Void)?
    public var onRemoteAudioTrack: ((RTCAudioTrack) -> Void)?
    public var onRemoteVideoTrack: ((RTCVideoTrack) -> Void)?

    /// IOS-C4b / PCM-TAP PARITY (2026-08-26) — fired with each little-endian
    /// Int16 mono 48 kHz chunk of the REMOTE peer's decoded native-SRTP
    /// audio. `CallService` wires this to
    /// `QAudionCallIntegration.feedNativeAudioSrtpRxPcm(_:)`, which reuses
    /// the exact same Guardian/VoiceAnalysis
    /// consumer chain the sealed-DataChannel decode
    /// path already feeds — see `NativeAudioPcmTap`'s doc for why this
    /// exists. May be invoked from WebRTC's own audio callback thread;
    /// consumers must not block (same contract as
    /// `QAudionCallIntegration.enqueueForAnalysis`).
    public var onNativeAudioSrtpRxPcm: ((Data) -> Void)?
    /// TX/local-mic counterpart — mirrors Android's `feedOwnerContinuity`
    /// wiring on `audioSrtpTxSink`. `CallService` wires this to
    /// `QAudionCallIntegration.feedNativeAudioSrtpTxPcm(_:)`.
    public var onNativeAudioSrtpTxPcm: ((Data) -> Void)?

    /// W-SRTPFALLBACK (2026-08-26) — fired when a native-audio-srtp call's
    /// ICE has been bad for the full debounce window (see
    /// `SrtpFallbackDecisions`). `CallService` wires this to (re-)start its
    /// manual AVAudioEngine capture/decode path — the one it bypasses for
    /// the whole call while native audio owns TX/RX — so the call does not
    /// go silent while ICE is down. Never fires on a call that did not
    /// negotiate `audioSrtpV1` (nothing to fall back from).
    public var onAudioSrtpFallbackEngage: (() -> Void)?
    /// Counterpart — fired the instant ICE recovers after an engage.
    /// `CallService` wires this to stop the manual capture path again so
    /// native audio resumes as the sole TX/RX owner (bounding the
    /// double-audio window).
    public var onAudioSrtpFallbackRecover: (() -> Void)?

    /// W-CAPTURELIVE-SIGNAL (2026-09-08) — gate for the native-mic liveness
    /// check below: `AppState` wires it to CallService's
    /// `audioSessionActive && peerAnswered`. The check polls this (off-main,
    /// from its own Task) and does not start judging until it returns true.
    /// nil ⇒ treated as open (pre-wiring / video-only controllers, where
    /// native audio-srtp is never installed anyway).
    public var isNativeCaptureExpectedLive: (() -> Bool)?

    // MARK: - W-CAPTURELIVE — confirm the native mic actually produced a
    // frame, not just that attach/enable reported success
    //
    // `installAudioSrtpIfPossible`'s existing retry (see that method) only
    // fires when `activateNativeAudioSrtp` itself returns `false` — a
    // cryptor-attach failure. A live call (4e6d4fa5, 2026-09-07) hit a
    // different, quieter shape: attach reported success (`en=1 att=1`,
    // `audiosrtp tx=1` all logged) and yet the sender never moved a single
    // real byte for the whole call — the underlying capture hardware simply
    // never engaged, which every API call along the way is blind to. This
    // is a documented Core Audio failure class, not specific to this app or
    // to WebRTC: a tap can report a valid format and throw no error while
    // delivering nothing (or all-silence) forever.
    //
    // The fix does not touch AVAudioSession/RTCAudioSession activation at
    // all — that path was tried once already (see NativeAudioSessionGate's
    // own history) and made capture worse. It instead watches the ONE
    // signal that is unambiguous either way: whether `txSink` below —
    // `NativeAudioPcmTap.render(pcmBuffer:)`'s own real-audio callback,
    // firing roughly every 10-20 ms in the healthy case — has EVER actually
    // delivered a frame. A bounded wait for that real event (not a blind
    // retry on a timer regardless of outcome) is the whole mechanism:
    // confirmed live → nothing to do; still silent → nudge the native
    // sender once (mute/unmute, a track-level operation with no session
    // bookkeeping involved) and check again on the same bounded terms;
    // still nothing → hand off to the SAME relay fallback ICE-loss already
    // uses (`onAudioSrtpFallbackEngage`), now that it releases the native
    // sender first instead of contending with it for the mic.
    private let captureLiveLock = NSLock()
    private var hasConfirmedNativeAudioCaptureLive = false
    private var captureLiveCheckGeneration = 0

    private func markNativeAudioCaptureLive() {
        captureLiveLock.lock()
        let alreadyConfirmed = hasConfirmedNativeAudioCaptureLive
        hasConfirmedNativeAudioCaptureLive = true
        captureLiveLock.unlock()
        if !alreadyConfirmed {
            // Token ≤ 11 chars on purpose: the remote-log redactor blobs any
            // longer token ("capturelive=1" shipped as `[REDACTED:blob]`).
            // via=1 = the local-track PCM tap fired (never observed on this
            // WebRTC build so far — see CaptureLiveDecisions).
            log?("audiosrtp caplive=1 via=1")
        }
    }

    /// Starts (or restarts) the bounded liveness check for the local
    /// capture that `installAudioSrtpIfPossible` just reported as
    /// installed. `generation` lets a later call — a rekey, or the same
    /// check re-armed — invalidate an older in-flight check instead of two
    /// overlapping ones racing to nudge/escalate independently.
    private func armNativeAudioCaptureLiveCheck() {
        // W-NUDGEOWN (2026-09-27) — the owner of this check: the manual-audio
        // arm token of the PeerConnection it is armed for (0 = it did not arm).
        // Read once, here; the manual-mode nudge presents it to the gate.
        let armToken: Int = peerConnection?.nativeAudioArmToken ?? 0
        captureLiveLock.lock()
        hasConfirmedNativeAudioCaptureLive = false
        captureLiveCheckGeneration += 1
        let generation = captureLiveCheckGeneration
        captureLiveLock.unlock()
        Task { [weak self] in
            await self?.verifyNativeAudioCaptureLiveOrRecover(generation: generation, armToken: armToken)
        }
    }

    private func isCurrentCaptureLiveCheck(_ generation: Int) -> Bool {
        captureLiveLock.lock(); defer { captureLiveLock.unlock() }
        return generation == captureLiveCheckGeneration
    }

    private func hasConfirmedCaptureLive() -> Bool {
        captureLiveLock.lock(); defer { captureLiveLock.unlock() }
        return hasConfirmedNativeAudioCaptureLive
    }

    /// W-CAPTURELIVE-SIGNAL (2026-09-08) — rewritten: see `CaptureLiveDecisions`
    /// for why the tap-only signal was a 100% false negative on this WebRTC
    /// build and why the check must wait for the audio session + answer.
    ///
    /// Shape: (1) poll `isNativeCaptureExpectedLive` until the gate opens
    /// (bounded; every wait re-checks `generation` and the peer connection so
    /// a check that outlives its call can never act on the NEXT call);
    /// (2) snapshot `audioRtpPacketsSent`, then for up to `growthWindowMs`
    /// accept EITHER the tap OR packet growth as proof of life; (3) only then
    /// the mute/unmute nudge, one more window, and — still nothing — the same
    /// relay fallback ICE-loss uses. Every log token ≤ 11 chars (redactor).
    ///
    /// W-NUDGEOWN (2026-09-27) — `armToken`: the arm token of the
    /// PeerConnection this check was armed for (see
    /// `armNativeAudioCaptureLiveCheck`); the manual-mode nudge acts only for it.
    private func verifyNativeAudioCaptureLiveOrRecover(generation: Int, armToken: Int) async {
        var waitedMs: Int64 = 0
        var gateWaits = 0
        while !(isNativeCaptureExpectedLive?() ?? true) {
            guard isCurrentCaptureLiveCheck(generation), peerConnection != nil else { return }
            if waitedMs >= CaptureLiveDecisions.gateWaitCapMs {
                log?("audiosrtp caplive=9 wait=\(gateWaits)")
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(CaptureLiveDecisions.gatePollIntervalMs) * 1_000_000)
            waitedMs += CaptureLiveDecisions.gatePollIntervalMs
            gateWaits += 1
        }
        guard isCurrentCaptureLiveCheck(generation), peerConnection != nil else { return }
        // W-CAPTURELIVE-SIGNAL (adversarial review 2026-09-08) — freshen the
        // stats row and let ONE poll interval land before snapshotting the
        // growth baseline. Without this, `audioRtpPacketsSent` at arm time is
        // whatever `pollMediaRttOnce` last wrote — possibly -1 (no report has
        // ever landed; common on the callee, whose 1 Hz sampler starts only at
        // the answer tap) or up to ~1 s stale. A sender that moved a few
        // packets before the gate opened and then genuinely died would read
        // `packetsNow > packetsAtArm` on the very first fresh poll and pass as
        // "live" — exactly the shape W-DEADTXNET exists to catch.
        pollMediaRttOnce()
        try? await Task.sleep(nanoseconds: UInt64(CaptureLiveDecisions.growthPollIntervalMs) * 1_000_000)
        guard isCurrentCaptureLiveCheck(generation), peerConnection != nil else { return }
        let ptxAtArm = audioRtpPacketsSent
        if await waitForNativeCaptureLive(
            generation: generation, ptxAtArm: ptxAtArm,
            windowMs: CaptureLiveDecisions.growthWindowMs, via: 2, gateWaits: gateWaits
        ) { return }
        guard isCurrentCaptureLiveCheck(generation), peerConnection != nil else { return }
        // W-CAPTURELIVE-SIGNAL (adversarial review) — an ICE-owned outage
        // already has its OWN engage/recover cycle (SrtpFallbackDecisions,
        // srtpFallbackEngaged), which mutes the native sender via the exact
        // same `setNativeAudioSrtpMuted`/`muteNativeAudioSrtpSender` latch this
        // nudge would flip. Nudging (which force-UN-mutes) or escalating here
        // while that outage owns the flag would re-enable a sender the ICE
        // path deliberately released — the two-stack contention IOS-C4b and
        // W-DEADTXRELEASE both exist to prevent. Back off; the ICE path's own
        // debounce already decides this outage's fate.
        guard !srtpFallbackEngaged, !isIceStateBad(lastIceConnectionState) else {
            log?("audiosrtp caplive=8")
            return
        }
        // W-NUDGEOWN — set when the manual-mode branch below ran: the relay
        // fallback escalation at the end then also requires the arm to still
        // be this check's.
        var manualModeNudge = false
        if peerConnection?.nativeSrtpEnabledForThisCall == true, NativeAudioSessionGate.isArmed {
            manualModeNudge = true
            // W-ADMNUDGE (2026-09-26) — manual audio mode: the nudge restarts
            // WebRTC's own audio unit (isAudioEnabled false, then the
            // CallService gate re-decides) — WebRTC's supported unit restart:
            // reconfigure, re-initialize and start VoiceProcessingIO. The old
            // track mute/unmute never touched the unit (the dead-TX shape is
            // a unit that never delivers frames), and force-UNmuted a sender
            // the user may have muted. Re-enabling goes through the gate, so
            // a relay fallback or teardown during the 150 ms wins.
            log?("audiosrtp caplive=0 nudge=2")
            // W-NUDGEOWN (2026-09-27) — owner-checked against THIS check's
            // PeerConnection arm, atomically with the switch (inside the
            // gate). The unowned stop it replaces could pass the generation
            // check above just before a duplicate-offer/replacement closed this
            // controller and, once the replacement had armed and enabled its
            // unit, switch the SUCCESSOR's unit off. A stale owner stops here:
            // no restart request and no relay-fallback escalation below.
            let nudgeReason: Int = NativeAudioUnitGateDecisions.ChangeReason.captureLiveNudge.rawValue
            let stopped: Bool = await NativeAudioSessionGate.switchOnQueue(
                false, ifCurrent: armToken, reason: nudgeReason)
            let ownership = NativeAudioUnitGateDecisions.nudgeOwnership(
                ownerToken: armToken,
                stopped: stopped,
                ownerStillCurrent: NativeAudioSessionGate.isCurrent(token: armToken))
            guard ownership == .restart else {
                log?("audiosrtp W-NUDGEOWN stale=1 tok=\(armToken)")
                return
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
            if isCurrentCaptureLiveCheck(generation), peerConnection != nil {
                guard NativeAudioSessionGate.requestGateReapply(ifCurrent: armToken, reason: nudgeReason) else {
                    log?("audiosrtp W-NUDGEOWN stale=2 tok=\(armToken)")
                    return
                }
            }
        } else {
            log?("audiosrtp caplive=0 nudge=1")
            peerConnection?.setNativeAudioSrtpMuted(true, source: "nudge")
            try? await Task.sleep(nanoseconds: 150_000_000)
            peerConnection?.setNativeAudioSrtpMuted(false, source: "nudge")
        }
        if await waitForNativeCaptureLive(
            generation: generation, ptxAtArm: ptxAtArm,
            windowMs: CaptureLiveDecisions.afterNudgeWindowMs, via: 3, gateWaits: gateWaits
        ) { return }
        guard isCurrentCaptureLiveCheck(generation), peerConnection != nil,
              !srtpFallbackEngaged, !isIceStateBad(lastIceConnectionState) else {
            log?("audiosrtp caplive=8")
            return
        }
        // W-NUDGEOWN — a manual-mode check whose PeerConnection no longer owns
        // the unit (replaced meanwhile) does not escalate on the successor's
        // behalf.
        if manualModeNudge, !NativeAudioSessionGate.isCurrent(token: armToken) {
            log?("audiosrtp W-NUDGEOWN stale=3 tok=\(armToken)")
            return
        }
        log?("audiosrtp caplive=0 after=0 fb=1")
        voiceLatch.noteFallback()
        onAudioSrtpFallbackEngage?()
    }

    /// One bounded observation window. Returns `true` when there is nothing
    /// left to do — the mic proved live (tap or packet growth), or the check
    /// was superseded / the call closed; `false` when the window expired with
    /// no proof. `via` labels HOW it was proven in the log (2 = packet growth
    /// before the nudge, 3 = after the nudge; 1 is the tap, logged by
    /// `markNativeAudioCaptureLive` itself).
    private func waitForNativeCaptureLive(
        generation: Int, ptxAtArm: Int64, windowMs: Int64, via: Int, gateWaits: Int
    ) async -> Bool {
        var elapsedMs: Int64 = 0
        while elapsedMs < windowMs {
            try? await Task.sleep(nanoseconds: UInt64(CaptureLiveDecisions.growthPollIntervalMs) * 1_000_000)
            elapsedMs += CaptureLiveDecisions.growthPollIntervalMs
            guard isCurrentCaptureLiveCheck(generation), peerConnection != nil else { return true }
            if hasConfirmedCaptureLive() { return true }
            // Refresh the stats row ourselves instead of depending on the UI
            // sampler's 1 Hz cadence (which on the callee only starts at the
            // answer tap); the report lands asynchronously, so the value read
            // on the NEXT iteration reflects this poll.
            pollMediaRttOnce()
            if CaptureLiveDecisions.packetsProveLive(packetsAtArm: ptxAtArm, packetsNow: audioRtpPacketsSent) {
                captureLiveLock.withLock { hasConfirmedNativeAudioCaptureLive = true }
                log?("audiosrtp caplive=1 via=\(via) wait=\(gateWaits)")
                return true
            }
        }
        return false
    }

    /// W-UPGRADEICEWATCHDOG-ANCHOR (2026-08-24, mirrors Android's
    /// W-ICEANCHOR / `remoteDescriptionAppliedAtMs`) — fired once
    /// `setRemoteOffer` has actually succeeded inside
    /// `acceptUpgradeOfferBuildingPeerConnection`, i.e. the moment ICE
    /// negotiation can genuinely begin. Exists so a caller-armed "give up on
    /// ICE after N seconds" watchdog can anchor its countdown here instead
    /// of at controller-construction time — `fetchIceServers()` (an await
    /// just above the call site) can itself eat part of a fixed budget
    /// otherwise, undercounting how long ICE actually had. `nil` by default;
    /// only `AppState.makeUpgradeResponderController()` currently sets it.
    public var onRemoteDescriptionApplied: (() -> Void)?

    /// WIRE_SPEC §8.7 — fired ONCE per call when the RECEIVER-side native
    /// video cryptor is BOTH attached to the inbound RTP receiver AND
    /// keyed (the round's frame keys installed). The argument is the established inbound
    /// video mid, or `nil` when the transceiver mid could not be resolved.
    /// AppState wires this to `sendCallMediaReady(dir:"recv", keyEpoch:0)`
    /// so the sender forces an IDR the moment we can actually decrypt.
    /// May be invoked from the WebRTC signalling thread OR from whichever
    /// thread published the PQC key last — consumers must hop to
    /// @MainActor themselves (same contract as onRemoteVideoTrack).
    public var onInboundVideoReady: ((String?) -> Void)?

    /// WIRE_SPEC §8.7 v1.2 — fired once a mid-call REKEY (`key_epoch > 0`)
    /// has installed a new key for `media` ("audio"/"video") and armed the
    /// matching `RekeySwitchGate` (see `videoSwitchGate`/`audioSwitchGate`
    /// below). Asks the app layer to announce readiness to the peer —
    /// `call_media_ready(media:, keyEpoch:, dir:"recv")` — same
    /// closure-callback indirection as `onInboundVideoReady` (CLAUDE.md
    /// §16: this controller must not import AppState/BCryptoCallingApiImpl
    /// directly). AppState is responsible for its own send-side dedup
    /// (a redundant re-arm of the same epoch must not double-send — see
    /// `sendRekeyMediaReady`'s doc). May fire from the WebRTC signalling
    /// thread or wherever the PQC key was last published — consumers hop
    /// to @MainActor themselves (same contract as `onInboundVideoReady`).
    public var onRekeyReady: ((_ media: String, _ epoch: Int32) -> Void)?

    /// W-ICERECOVERYCAP (2026-09-04) — fired when
    /// `armIceRecoveryWatchdogIfNeeded`'s escalation loop hit
    /// `RestartIceDecisions.iceRecoveryMaxTotalDurationMs` of continuously
    /// bad ICE with no self-heal and no external cancellation
    /// (`disarmIceRecoveryWatchdog`/`closeSynchronously` never ran). The
    /// call cannot be revived P2P at this point; same closure-indirection
    /// contract as `onRekeyReady` (CLAUDE.md §16) — the app layer decides
    /// how to tear the call down (mirrors `CallService.onMediaDead`'s
    /// shape: in-band control hangup, explicit hangup-by-id, local
    /// teardown). Fires from wherever the watchdog Task runs; consumers
    /// hop to @MainActor themselves.
    public var onIceRecoveryExhausted: (() -> Void)?

    /// WIRE_SPEC §8.7 (INT-4a) — fired when the RECEIVER-side video decode
    /// has STALLED: the inbound video track exists and bytes are arriving,
    /// but `framesDecoded` has not advanced for ~5s (the decoder is missing
    /// its keyframe — the E2EE frame-transform suppresses libwebrtc's native
    /// PLI, so recovery needs an explicit wire nudge). AppState wires this to
    /// `sendVideoKeyframeRequest` (rate-limited 1/s at the API layer per §8.7).
    ///
    /// INT-4a rails (updated): the receiver detects the stall (from the
    /// `framesDecoded` stat it already polls) and nudges the sender over
    /// the already-wired `video_keyframe_request`. On the WS-HEVC relay
    /// rail the sender's honor path is `videoPipeline.forceKeyFrame()`;
    /// on the pure WebRTC RTP rail it is `forceWebRtcKeyframe()` — the
    /// `KeyframeForcingVideoEncoder` wrapper installed by
    /// `HevcPreferredVideoEncoderFactory.createEncoder` rewrites the next
    /// `encode()` call's `frameTypes` to `.videoFrameKey` (exactly how
    /// libwebrtc itself requests an IDR on a PLI), plus a ~5s periodic
    /// safety net — mirroring Android's KeyframeForcingVideoEncoder.
    /// (An earlier note here claimed sender-side forcing was impossible
    /// on this binary; that was wrong — the ObjC encoder protocol makes
    /// `frameTypes` substitutable by any wrapper.)
    /// May fire from the WebRTC stats callback thread — consumers hop to
    /// @MainActor themselves.
    public var onVideoStallDetected: (() -> Void)?

    /// W-KFFAST (2026-08-25) — fired the moment the RECEIVER-side native
    /// video cryptor's own state callback reports DECRYPTIONFAILED /
    /// MISSINGKEY / INTERNALERROR (rekey skew, a storm of failing frames,
    /// ratchet gap). The E2EE frame transform suppresses libwebrtc's
    /// native PLI, so before this the only recovery signal was the
    /// multi-second `onVideoStallDetected` ladder above (3s poll x 2 ≈
    /// 6s minimum) — this fires within ONE frame of the cryptor detecting
    /// the failure, matching Android's `FrameCryptor.setObserver` hook in
    /// `PeerConnectionHolder.enableVideoFrameCryptorOnReceiver`
    /// (PeerConnectionHolder.kt:1551-1562, W-KFFAST 2026-08-25). AppState
    /// wires this to the SAME `requestKeyframeFromSender` AppState already
    /// uses for `onVideoStallDetected`, so the wire-layer 1/s limiter
    /// (`BCryptoCallingApiImpl.checkKeyframeRequestRateLimit`, matching
    /// Android's `KEYFRAME_WIRE_RATE_LIMIT_MS = 1_000L`) absorbs a storm
    /// of failing frames into one `video_keyframe_request` per second.
    /// Healthy states (NEW/OK/KEYRATCHETED) do not trigger. May fire from
    /// the WebRTC signalling thread (the native cryptor's own callback
    /// thread) — consumers hop to @MainActor themselves, same contract as
    /// `onVideoStallDetected`.
    public var onDecryptFailureDetected: (() -> Void)?

    /// W-AUDIOAEADREKEY (2026-09-02) — B3: audio mirror of
    /// `onDecryptFailureDetected` above, fired by the native SRTP AUDIO
    /// FrameCryptor's own decrypt-fail state callback (see
    /// `NativeAudioFrameCryptor.onDecryptFailure`, previously unwired —
    /// "reserved for future rekey-skew diagnostics"). Unlike video, audio
    /// has no keyframe to request, so this does NOT feed a per-frame
    /// nudge: the consumer is expected to run it through a burst/cooldown
    /// policy (`AudioAeadFailureRekeyPolicy`) before acting, since a
    /// single failing frame is normal background noise. May fire from the
    /// WebRTC signalling thread — consumers hop to @MainActor themselves,
    /// same contract as `onDecryptFailureDetected`.
    public var onAudioDecryptFailureDetected: (() -> Void)?

    /// W-NATIVESRTPDIAG (this task) — true once this call has logged its
    /// one-shot "native SRTP enabled locally / announced by peer /
    /// negotiated" summary line (see ``acceptPeerCapabilities(_:)``). This
    /// controller is one-per-call, so a plain instance flag is enough to
    /// guarantee exactly one such line even though `acceptPeerCapabilities`
    /// is itself idempotent and may run more than once per call (duplicate
    /// envelope, W418-style).
    private var didLogNativeSrtpCallStartSummary = false

    /// W-DCAUDIO — inbound sealed-audio frames received over the WebRTC
    /// DataChannel ("qaudion-audio"). Set by the app layer (CallService) to route
    /// the raw WireRelayFrameCodec bytes into `handleIncomingEncryptedFrame`,
    /// exactly as the WS "audio_frame" handler does. Forwarded to the live
    /// `QAudionPeerConnection.onAudioDataChannelFrame` when the PC is created.
    public var onAudioDataChannelFrame: ((Data) -> Void)?

    /// W-DCMUX (2026-08-11) — sealed-audio DataChannel lifecycle as the raw
    /// `RTCDataChannelState` (0 connecting, 1 open, 2 closing, 3 closed). Set by
    /// the app layer, forwarded to the live `QAudionPeerConnection
    /// .onAudioDataChannelStateChange` at every PC construction site, exactly
    /// like `onAudioDataChannelFrame` beside it. Fires on the WebRTC signalling
    /// thread; the consumer hops to the main actor itself if it needs to.
    public var onAudioDataChannelStateChange: ((Int) -> Void)?

    /// W-DCAUDIO — send a sealed audio frame over the DataChannel if it is open.
    /// `.queued` if handed to the DC; `.shed` if the back-pressure gate dropped it
    /// (not sent anywhere — W-DCWEDGE, see `QAudionPeerConnection.sendAudioFrameData`);
    /// `.useRelay` if the DC is not open or is wedged, in which case the caller
    /// (CallService) falls back to the WS relay.
    ///
    /// W-DCTXICEGATE (2026-08-30) — ALSO answers `.useRelay` while ICE is not
    /// actually carrying, because "the DataChannel is open" stops meaning
    /// "the DataChannel can deliver" the moment ICE goes down mid-call.
    /// This controller repairs a handoff with `restartIce` on the SAME
    /// PeerConnection, so the SCTP association and the `qaudion-audio`
    /// channel sit out an ICE `.disconnected`/`.failed`/`.checking`
    /// episode in `.open` — and with `maxRetransmits = 0` every frame
    /// written into it during the outage is simply gone. Before this gate,
    /// that was the WHOLE outage: the W-DCAUDIO relay escape below never
    /// fired, and the iOS leg was one-way silent for up to the full
    /// restart budget. Android hit the same two-timers gap and fixed it
    /// the same way (W-RELAYSENDWHILEGRACE,
    /// CallTransportFactory.shouldDivertToRelayLeg): route THIS frame to
    /// the leg that can deliver it, without touching the recovery machine.
    /// The instant ICE reports `.connected`/`.completed` again, the very
    /// next frame goes back to the DataChannel — no mode, no debounce — UNLESS
    /// the DataChannel is wedged (W-DCWEDGE, 2026-09-25): ICE `connected` says
    /// nothing about whether SCTP is draining (call 7727f262: ICE back at
    /// 17:10:12, queue stuck until 17:10:27), so `DcWedgeDetector` keeps the
    /// frames on the relay until the queue has drained AND the peer's frames
    /// arrive on the channel again. ICE is not an input of that detector.
    /// That holds once the detector has DECLARED the wedge: it is sampled only
    /// by the frames that get past this gate, so a stall that starts DURING an
    /// ICE outage is not seen while the gate is closed, and after it reopens the
    /// detector needs ~1 s / 15 shed frames to declare it. Android's transport
    /// samples before its own ICE check, so it sees the queue during the outage
    /// too: a known gap of this port, not closed here.
    @discardableResult
    public func sendAudioFrameData(_ data: Data) -> AudioDcSendOutcome {
        guard Self.iceIsCarrying(lastIceConnectionState) else { return .useRelay }
        return peerConnection?.sendAudioFrameData(data) ?? .useRelay
    }

    /// W-DCTXICEGATE — the single definition of "ICE is actually carrying
    /// media". `.checking` is deliberately NOT carrying: during a mid-call
    /// restart the pair is being rebuilt and frames sent there are lost.
    /// On a fresh call this gate changes nothing — the DataChannel is not
    /// `.open` before ICE first connects, so both predicates were already
    /// `false` together.
    static func iceIsCarrying(_ s: RTCIceConnectionState) -> Bool {
        s == .connected || s == .completed
    }

    /// The W3C name of an ICE connection state, for the in-call diagnostics panel.
    static func iceStateName(_ s: RTCIceConnectionState) -> String {
        switch s {
        case .new: return "new"
        case .checking: return "checking"
        case .connected: return "connected"
        case .completed: return "completed"
        case .failed: return "failed"
        case .disconnected: return "disconnected"
        case .closed: return "closed"
        case .count: return "unknown"
        @unknown default: return "unknown"
        }
    }

    /// W-DCTXICEGATE — diagnostic twin for the W-DCMUX fallback-reason
    /// closure in AppState: `true` when the gate above (and nothing else)
    /// is what is diverting audio to the WS relay right now.
    public var audioTxIceGateClosed: Bool {
        !Self.iceIsCarrying(lastIceConnectionState)
    }

    /// W-DCWEDGE — second diagnostic twin: `true` when the wedge detector (and
    /// nothing else) is what is diverting audio to the WS relay right now — ICE is
    /// carrying and the channel reads `.open`, yet frames go to the relay because
    /// SCTP is not draining. The app's W-DCMUX fallback-reason closure reports it as
    /// `why=wedge`; without it that state would read as `openbug`.
    ///
    /// The channel must really read `.open` here: the detector's `wedged` flag is
    /// only changed by a sample (taken by frames that get past the `.open` guard in
    /// `sendAudioFrameData`) and the detector is never reset in production, so it
    /// stays `true` after the channel closes. Without this check a channel that
    /// closed while wedged (ICE still up) would keep reporting `why=wedge` instead
    /// of the raw `closing`/`closed` state. Diagnostic only: routing already sends
    /// those frames to the relay through the `.open` guard.
    public var audioTxWedgeDiverting: Bool {
        (peerConnection?.isAudioDataChannelOpen() ?? false) &&
            (peerConnection?.isAudioDcWedged ?? false) && DcWedgeKillSwitch.shared.divertEnabled
    }

    /// W-DCMUX (2026-08-11) — the DataChannel's raw `RTCDataChannelState`, or
    /// `-1` when this controller has a PeerConnection but no channel object, or
    /// `-4` when it has no PeerConnection at all.
    ///
    /// Read-only diagnostic. `-4` is deliberately not `-2`: the app layer uses
    /// `-2` for "no controller", and "no controller" and "a controller whose PC
    /// is gone" are different failures — the first means this call never built a
    /// WebRTC leg, the second means it built one and lost it.
    /// ``sendAudioFrameData`` answers the same `.useRelay` for both.
    public var audioDataChannelStateRaw: Int {
        guard let pc = peerConnection else { return -4 }
        return pc.audioDataChannelStateRaw()
    }

    /// Diagnostic telemetry sink for the video pipeline (kind, attrs).
    /// Mirrors the Android `PeerConnectionHolder.videoTelemetry` hook so an
    /// iOS↔Android video failure is diagnosable REMOTELY from the admin
    /// telemetry API. Set by AppState to `TelemetryService.shared.emit`.
    /// The engine cannot reach the app-layer TelemetryService directly,
    /// hence the closure indirection.
    public var videoTelemetry: ((String, [String: Any]) -> Void)?
    /// Repeating timer that polls outbound/inbound video RTP stats while a
    /// call is connected. Created on ICE-connected, invalidated on close.
    private var videoStatsTimer: Timer?

    // ── W-NETVIS (Android→iOS parity, 2026-08-10) — media-path RTT ───────────
    //
    // Android reads RTT from the SELECTED ICE candidate pair
    // (`PeerConnectionHolder.collectDiagnostics`, PeerConnectionHolder.kt:3914
    // -3922: first a `candidate-pair` with state=="succeeded" AND
    // (nominated||selected), else any succeeded pair; `currentRoundTripTime`
    // × 1000). This is the identical statistic, read the identical way, so the
    // two platforms' RITARDO columns describe the same quantity during one
    // call.
    //
    // What is NOT copied from Android is WHEN the number is shown. On Android
    // the WS-relay downgrade never closes the PeerConnection
    // (`CallTransportFactory.downgradeToWsRelay`, CallTransportFactory.kt:944
    // -973) and the stats call is wired straight to it regardless of transport
    // mode (CallModule.kt:293-294), so a relay call — every Android↔iOS call —
    // still shows a plausible RTT measured on an ICE pair that carries no
    // voice at all. Here the reading is published only while the sealed-audio
    // DataChannel is open, i.e. only while this pair IS the leg carrying the
    // audio (`isAudioDataChannelOpen`, checked by the caller). On the WS-relay
    // path the value stays nil and the band renders "—", which is the honest
    // answer: no measurement of the media path exists there.
    private var _mediaRttMs: Double?
    /// NSLock-protected for the same reason as [answerLock]: `pc.statistics`
    /// delivers its report on a WebRTC-internal thread while the sampler that
    /// reads this runs on the main actor.
    private let mediaRttLock = NSLock()

    /// Last RTT measured on the selected ICE candidate pair, in milliseconds.
    /// `nil` when no succeeded pair exists yet (ICE still converging, ICE
    /// failed, or the peer connection is gone) — never a stale or invented
    /// number. Refreshed by [pollMediaRttOnce].
    public var mediaRttMs: Double? {
        mediaRttLock.lock()
        defer { mediaRttLock.unlock() }
        return _mediaRttMs
    }

    // ── IOS-E6 (W-DELAYSPLIT parity, 2026-08-25) ──────────────────────────
    //
    // Android's `CallDiagnostics.audioJitterBufferDelaySec` /
    // `audioJitterBufferEmittedCount` (feature-call
    // `.../diagnostics/CallDiagnostics.kt:79-80`) are the CUMULATIVE
    // `inbound-rtp` (kind=audio) `jitterBufferDelay` seconds /
    // `jitterBufferEmittedCount` samples straight off `RTCStatsReport`
    // (`PeerConnectionHolder.kt:5087-5088`). The ViewModel derives a
    // WINDOWED average playout-buffer delay in ms from the DELTA between
    // two consecutive polls (`CallViewModel.computeBufWindowMs`,
    // CallViewModel.kt:2469-2481) and shows it next to RTT as
    // "<rtt>+<buf>ms" once ≥10 ms (`InCallScreen.kt:1170-1176`).
    //
    // These two properties are the iOS mirror of the RAW cumulative pair —
    // the windowing/delta math lives in `AppState.sampleCallNetworkStats`
    // (the same layer that already owns the RTT windowing/gating), exactly
    // where Android's ViewModel owns it, not here.
    //
    // Honesty note (graph-verified iOS reality, not Android's): iOS has NO
    // SRTP audio track today — W574d disables the inbound SRTP audio track
    // at receiver-discovery (`QAudionPeerConnection.swift`, `didAdd
    // rtpReceiver`) and voice rides the sealed DataChannel / WS relay
    // instead. Android's OWN field is documented "Zero on the DataChannel
    // path" — so this reading zero on every iOS call today is not iOS-
    // specific breakage, it is the SAME documented behaviour the metric
    // already has on Android whenever DC carries the audio. This is
    // observability infrastructure for the day iOS/audio-srtp ships (or for
    // any future SRTP-audio call), not a dormant iOS-only feature — the
    // playbook explicitly asks for the instrumentation prerequisite ahead
    // of the capability, not gated behind it.
    private var _mediaJitterBufferDelaySec: Double = 0.0
    private var _mediaJitterBufferEmittedCount: Int64 = 0

    /// Cumulative seconds audio samples have spent in the jitter buffer,
    /// straight off `inbound-rtp.jitterBufferDelay` (kind=audio). Pair with
    /// [mediaJitterBufferEmittedCount] and diff across polls for a windowed
    /// average — see the class-level IOS-E6 note above for why the delta
    /// math belongs one layer up, not here.
    public var mediaJitterBufferDelaySec: Double {
        mediaRttLock.lock(); defer { mediaRttLock.unlock() }
        return _mediaJitterBufferDelaySec
    }

    /// Cumulative `inbound-rtp.jitterBufferEmittedCount` (kind=audio) paired
    /// with [mediaJitterBufferDelaySec].
    public var mediaJitterBufferEmittedCount: Int64 {
        mediaRttLock.lock(); defer { mediaRttLock.unlock() }
        return _mediaJitterBufferEmittedCount
    }

    /// True while the sealed-audio DataChannel ("qaudion-audio") is open AND
    /// ICE is actually carrying, i.e. while voice is riding the P2P WebRTC
    /// leg rather than the WS relay. Same predicate `sendAudioFrameData`
    /// itself tests — the DC-open half via `QAudionPeerConnection
    /// .isAudioDataChannelOpen` and the ICE half via W-DCTXICEGATE — so
    /// "is RTT meaningful" and "where does audio actually go" can never
    /// disagree. (Before W-DCTXICEGATE this was DC-open only, which during
    /// an ICE outage reported a meaningful RTT for a leg delivering
    /// nothing.) W-DCWEDGE adds the third half: while the wedge detector diverts
    /// the frames to the relay the ICE pair carries no voice either.
    public var isAudioDataChannelOpen: Bool {
        Self.iceIsCarrying(lastIceConnectionState) &&
            (peerConnection?.isAudioDataChannelOpen() ?? false) &&
            !audioTxWedgeDiverting
    }

    private func setMediaRttMs(_ value: Double?) {
        mediaRttLock.lock()
        _mediaRttMs = value
        mediaRttLock.unlock()
    }

    /// IOS-E6 — set the raw cumulative jitter-buffer counters read from the
    /// same statistics report `pollMediaRttOnce` already fetches.
    private func setMediaJitterBuffer(delaySec: Double, emittedCount: Int64) {
        mediaRttLock.lock()
        _mediaJitterBufferDelaySec = delaySec
        _mediaJitterBufferEmittedCount = emittedCount
        mediaRttLock.unlock()
    }

    /// Sample the selected candidate pair's `currentRoundTripTime` once, AND
    /// (IOS-E6) the audio `inbound-rtp` jitter-buffer counters, off the SAME
    /// `getStats` report — one poll, two readings, no extra async round trip
    /// per tick. Async (libwebrtc delivers the stats report on its own
    /// thread); results land in [mediaRttMs] / [mediaJitterBufferDelaySec] /
    /// [mediaJitterBufferEmittedCount] for the next read. Cheap enough for
    /// the 1 Hz call sampler — one `getStats` per second is well under the
    /// video telemetry poll this file already runs at 3 s.
    /// W-MEDIADEADSRTP (2026-08-29) — latest audio `inbound-rtp.bytesReceived`
    /// seen by ``pollMediaRttOnce()``, or -1 when the report carries no audio
    /// `inbound-rtp` row (every call whose audio rides the sealed
    /// DataChannel/WS relay). Read by `CallService`'s media-dead watchdog as
    /// its RTP-side liveness source; growth between ticks proves bytes really
    /// arrived from the network, which NetEQ concealment cannot fake.
    public private(set) var audioRtpBytesReceived: Int64 = -1

    /// W-SRTPWIREMETRICS (2026-08-29) — latest audio `outbound-rtp.bytesSent`
    /// seen by ``pollMediaRttOnce()``, or -1 when the report carries no audio
    /// `outbound-rtp` row (every call whose audio rides the sealed
    /// DataChannel/WS relay, where the app's own wire counters are the real
    /// measurement). Paired with ``audioRtpBytesReceived`` to drive the call
    /// UI's throughput readout on a native-SRTP call.
    public private(set) var audioRtpBytesSent: Int64 = -1

    /// W-SRTPCOUNTERS (2026-08-29) — audio RTP packet counts from
    /// ``pollMediaRttOnce()``, or -1 when the report carries no such row.
    /// These are the native path's answer to "how many units of audio has
    /// this call actually protected and moved", which is what the crypto
    /// activity meter and the TX/RX diagnostic rows are really asking —
    /// their own frame counters only ever count sealed DataChannel frames.
    public private(set) var audioRtpPacketsReceived: Int64 = -1
    public private(set) var audioRtpPacketsSent: Int64 = -1

    /// W-SRTPLOSSDIAG — the audio
    /// `inbound-rtp` row's own `packetsLost` (RFC 3550 cumulative count) and
    /// `jitter` (RFC 3550 interarrival jitter estimate, seconds), plus the
    /// two standard WebRTC audio concealment counters. Before this, the
    /// only signal available for "audio sounded choppy" was the raw
    /// tx/rx byte/packet counters sampled every 5s — those cannot tell
    /// real network loss, cleanly-absorbed reordering, and an undersized
    /// jitter buffer apart from each other. -1 = no audio inbound-rtp row
    /// (every call on the sealed DataChannel/WS relay), same convention as
    /// every other field on this report.
    public private(set) var audioRtpPacketsLost: Int64 = -1
    public private(set) var audioRtpJitterSec: Double = -1
    public private(set) var audioRtpConcealedSamples: Int64 = -1
    public private(set) var audioRtpConcealmentEvents: Int64 = -1

    /// W-NATIVESRTPDIAG (this task) — every additional WebRTC stat this
    /// task's diagnostics need, beyond the fields already read above by
    /// earlier work, off the SAME `getStats` report ``pollMediaRttOnce()``
    /// already fetches once per second — no extra round trip. `-1`/`nil`
    /// (per field's own type) means "no such row in this report", same
    /// convention as every other field on this file. `Sendable` so it can
    /// cross the `getStats` callback's own thread boundary as a value type,
    /// same as this file's other stat properties.
    public struct NativeAudioSrtpStatsSnapshot: Sendable {
        public var outboundRetransmittedPacketsSent: Int64 = -1
        public var mediaSourceAudioLevel: Double = -1
        public var mediaSourceTotalAudioEnergy: Double = -1
        public var inboundTotalSamplesReceived: Int64 = -1
        public var inboundAudioLevel: Double = -1
        public var inboundInsertedSamplesForDeceleration: Int64 = -1
        public var inboundRemovedSamplesForAcceleration: Int64 = -1
        public var transportDtlsState: String?
        public var transportSrtpCipher: String?
        public var transportDtlsCipher: String?
        public var transportTlsVersion: String?
        public var transportDtlsRole: String?
        public var selectedCandidatePairState: String?
        public var localCandidateType: String?
        public var localCandidateProtocol: String?
        public var remoteCandidateType: String?
        public var remoteCandidateProtocol: String?
        public var codecMimeType: String?
        public var codecClockRate: Int?
        public var codecChannels: Int?
        public var codecSdpFmtpLine: String?

        // Audio wire shape -- the counters and the send-side codec behind the shared `audiowire` lines
        // (`AudioWireLines`). All from the SAME report as every field above: the window deltas are taken
        // between two snapshots, so the six counters are one consistent sample. Each counter is the SUM over
        // the audio rows of its direction (one row in practice; a sender or receiver whose SSRC changed can
        // leave a second one in the report for a while, and the counters are cumulative per row).
        /// `ProcessInfo.systemUptime` in milliseconds at the moment the stats callback ran, `-1` until the first
        /// report. The `audiowire` window is bounded by the capture stamps of two reports, not by the clock of
        /// the heartbeat that happens to read them: a heartbeat that reads the same report twice sees the same
        /// stamp and writes no window.
        public var capturedAtUptimeMs: Int64 = -1
        /// `outbound-rtp` (kind=audio) `packetsSent` -- cumulative, every RTP packet including padding-only ones.
        public var outboundPacketsSent: Int64 = -1
        /// `outbound-rtp` (kind=audio) `bytesSent` -- cumulative payload bytes (headers and padding excluded).
        public var outboundBytesSent: Int64 = -1
        /// `outbound-rtp` (kind=audio) `headerBytesSent` -- cumulative RTP header AND padding bytes.
        public var outboundHeaderBytesSent: Int64 = -1
        /// `inbound-rtp` (kind=audio) `packetsReceived` -- cumulative.
        public var inboundPacketsReceived: Int64 = -1
        /// `inbound-rtp` (kind=audio) `bytesReceived` -- cumulative payload bytes.
        public var inboundBytesReceived: Int64 = -1
        /// `sdpFmtpLine` of the codec row the OUTBOUND `outbound-rtp` row points to (`codecId`): the codec the
        /// sender is actually configured with. NOT the inbound one (`codecSdpFmtpLine` above follows the
        /// inbound row), which is the peer's choice for what it sends us.
        public var outboundCodecSdpFmtpLine: String?
        /// What the SDP negotiated for the audio section (packet times, header extensions); `nil` until the
        /// descriptions exist.
        public var audioWireSdpFacts: AudioWireLines.SdpFacts?

        // N7 (network-resilience-max, this task) — the additional raw stats
        // the heartbeat's new INTERVAL-delta fields (`CallService`'s
        // `jitter_ms`/`target_ms`/`plc`/`fec_recv`/`fec_drop`/`nack` log
        // keys — see `NativeAudioHeartbeatDeltas`) and instantaneous fields
        // (`remote_loss`/`remote_rtt`/`relay`/`network_type`) are computed/
        // read from. `-1`/`nil` = "no such row this report", same convention
        // as every field above.

        /// `inbound-rtp` (kind=audio) `jitterBufferDelay` — cumulative
        /// seconds. A SEPARATE copy of the same value the class's own
        /// pre-existing (lock-guarded) `mediaJitterBufferDelaySec` property
        /// already carries — duplicated here, from the SAME parsing pass in
        /// `pollMediaRttOnce()`, so `CallService`'s heartbeat (which only
        /// reads this snapshot via `getNativeAudioSrtpStats`, not the
        /// controller's other properties directly) has everything the N7
        /// interval-delta computation needs in ONE place, with no new
        /// cross-target closure to wire.
        public var inboundJitterBufferDelaySec: Double = -1
        /// `inbound-rtp` (kind=audio) `jitterBufferEmittedCount` — cumulative.
        /// Same duplication rationale as `inboundJitterBufferDelaySec` above,
        /// paired with it for the interval-averaging math
        /// (`NativeAudioHeartbeatDeltas.compute`).
        public var inboundJitterBufferEmittedCount: Int64 = -1
        /// `inbound-rtp` (kind=audio) `jitterBufferTargetDelay` — cumulative
        /// seconds, pairs with `inboundJitterBufferEmittedCount` the SAME way
        /// `inboundJitterBufferDelaySec` does; NetEQ's TARGET rather than the
        /// delay actually experienced.
        public var inboundJitterBufferTargetDelaySec: Double = -1
        /// `inbound-rtp` (kind=audio) `concealedSamples` — cumulative. A
        /// SEPARATE copy of the same value the class's own pre-existing
        /// `audioRtpConcealedSamples` property already carries, duplicated
        /// here for the same "one self-contained snapshot" reason as
        /// `inboundJitterBufferDelaySec` above.
        public var inboundConcealedSamples: Int64 = -1
        /// `inbound-rtp` `silentConcealedSamples` - cumulative; the part of `concealedSamples` produced while the sender
        /// was silent or in DTX (not audible as a fault). AUDIBLE concealment = concealed - silent.
        public var inboundSilentConcealedSamples: Int64 = -1
        /// `inbound-rtp` `concealmentEvents` - cumulative number of concealment events.
        public var inboundConcealmentEvents: Int64 = -1
        /// `inbound-rtp` (kind=audio) `fecPacketsReceived` — cumulative.
        public var inboundFecPacketsReceived: Int64 = -1
        /// `inbound-rtp` (kind=audio) `fecPacketsDiscarded` — cumulative.
        public var inboundFecPacketsDiscarded: Int64 = -1
        /// `inbound-rtp` (kind=audio) `nackCount` — cumulative count of NACK
        /// feedback packets THIS receiver has sent for the inbound stream
        /// (RFC 4585 generic NACK, the same mechanism ``NativeAudioSdpPolicy``
        /// negotiates `a=rtcp-fb:<pt> nack` for).
        public var inboundNackCount: Int64 = -1
        /// `remote-inbound-rtp` (kind=audio) `fractionLost` — the PEER's most
        /// recently reported RTCP receiver-report fraction lost for OUR
        /// outbound audio, 0.0...1.0. Instantaneous (a report field, not a
        /// running sum) — read as-is each heartbeat, never delta'd.
        public var remoteInboundFractionLost: Double = -1
        /// `remote-inbound-rtp` (kind=audio) `roundTripTime` — the peer's own
        /// RTCP-measured RTT for our outbound audio, seconds. Instantaneous,
        /// same as `remoteInboundFractionLost` above.
        public var remoteInboundRoundTripTimeSec: Double = -1
        /// `local-candidate` row (of the selected/fallback pair already
        /// resolved for `mediaRttMs`) `relayProtocol` — "udp"/"tcp"/"tls",
        /// only present when that candidate's own `candidateType == "relay"`.
        /// Never logged as this raw string (see
        /// `NativeAudioHeartbeatDeltas.relayProtocolCode`) — no addresses,
        /// hostnames or other identifying data are carried by this field
        /// regardless, but the numeric-only heartbeat-line discipline this
        /// file already follows for every enum-shaped value applies here too.
        public var localCandidateRelayProtocol: String?
        /// `local-candidate` row `networkType` —
        /// "wifi"/"ethernet"/"cellular"/"vpn"/"loopback"/"unknown", best-effort
        /// (requires an entitlement Apple does not guarantee is always
        /// granted). Same "never logged as a raw string" note as
        /// `localCandidateRelayProtocol` above.
        public var localCandidateNetworkType: String?
        /// N7 review fix — `true` when the selected local candidate is the
        /// relay allocated THROUGH this call's WSS-TURN bridge (its stats
        /// `url` is the bridge's own loopback `turn:` endpoint). Such a pair
        /// reports `relayProtocol == "udp"` (the loopback hop), which would
        /// otherwise be indistinguishable from a real UDP relay in the
        /// heartbeat — and "did the call fall back to the WSS bridge" is
        /// exactly what the UDP-blocked test needs to read. Only a Bool
        /// leaves this snapshot; the URL itself is never stored or logged.
        public var localCandidateViaWssBridge: Bool = false

        // In-call diagnostics panel -- the extra readings the panel shows and no earlier consumer needed. Same
        // report as every field above, same convention: -1 / nil = no such row or field in this report.
        /// ICE connection state of the peer connection at the time of the report ("connected", "completed", ...).
        public var iceConnectionState: String?
        /// `availableOutgoingBitrate` / `availableIncomingBitrate` of the selected candidate pair, bits per second.
        public var pairAvailableOutgoingBitrate: Double = -1
        public var pairAvailableIncomingBitrate: Double = -1
        /// `bytesSent` / `bytesReceived` of the transport row: everything on the wire, all streams.
        public var transportBytesSent: Int64 = -1
        public var transportBytesReceived: Int64 = -1
        /// ICE server URL the selected LOCAL candidate was gathered from, only for a relay candidate (the TURN node).
        public var localRelayCandidateUrl: String?
        /// Cumulative video RTP bytes (outbound / inbound), summed over the video rows. -1 = no video row.
        public var videoBytesSent: Int64 = -1
        public var videoBytesReceived: Int64 = -1

        public init() {}
    }

    /// Latest snapshot from ``pollMediaRttOnce()``, or every field at its
    /// "absent" value before the first poll / on a call with no audio
    /// `inbound`/`outbound-rtp` row (every call on the sealed
    /// DataChannel/WS relay).
    public private(set) var nativeAudioSrtpStats = NativeAudioSrtpStatsSnapshot()

    /// W-DTLSWAIT (2026-10-07) -- when a `dtls wait` line is due (see `DtlsWaitLine`). Written from the ICE delegate
    /// and from the `getStats` callback thread, hence the lock. Once the DTLS state has read connected the probe is
    /// finished for the life of this controller and `pollMediaRttOnce` skips every bit of the extra work.
    private let dtlsWaitLock = NSLock()
    private var dtlsWaitProbe = DtlsWaitProbe()

    public func pollMediaRttOnce() {
        guard let pc = peerConnection?.peerConnection else {
            setMediaRttMs(nil)
            setMediaJitterBuffer(delaySec: 0.0, emittedCount: 0)
            return
        }
        statsGate.statistics(of: pc) { [weak self] report in
            guard let self else { return }
            // Audio wire shape -- the capture stamp of this report (monotonic uptime), taken first thing in the
            // callback: the bound of the `audiowire` window.
            let capturedAtUptimeMs = Int64(ProcessInfo.processInfo.systemUptime * 1000)
            // Android's pair choice, verbatim: a succeeded pair that is
            // nominated or selected; failing that, the first succeeded pair.
            // The RTT is carried out of the loop rather than the stats object
            // itself so this reads no SDK type name beyond what
            // `pollVideoStatsOnce` above already relies on.
            var havePreferred = false
            var haveFallback = false
            var preferredRttSec: Double?
            var fallbackRttSec: Double?
            // IOS-E6 — mirrors PeerConnectionHolder.kt:5087-5088 exactly:
            // `inbound-rtp` row, kind=audio, `jitterBufferDelay` (Double
            // seconds) / `jitterBufferEmittedCount` (integer samples). Zero
            // by default (see the class-level IOS-E6 note): no such row
            // exists while audio rides the sealed DataChannel.
            var jbDelaySec = 0.0
            var jbEmitted: Int64 = 0
            // W-MEDIADEADSRTP (2026-08-29) — read the audio RX byte counter
            // off the SAME report (no extra round trip) so the media-dead
            // watchdog has the liveness source an `audio-srtp-v1` call
            // actually produces. -1 = no audio inbound-rtp row at all, which
            // is every call that stays on the sealed DataChannel/WS relay:
            // the watchdog treats that as "no opinion" and keeps using the
            // decode stamp exactly as before.
            var audioRxBytes: Int64 = -1
            // W-SRTPWIREMETRICS (2026-08-29) — the outbound twin, for the same
            // reason: on an `audio-srtp-v1` call the app's own wire counters
            // never move (nothing rides the sealed DataChannel), so the UI's
            // CODEC and FLUSSO columns read zero while real audio is flowing.
            var audioTxBytes: Int64 = -1
            // W-SRTPCOUNTERS (2026-08-29) — packet counts, the native-path
            // equivalent of the app's own sealed/opened FRAME counters. Every
            // remaining readout that counted frames (crypto activity meter,
            // the TX/RX diagnostic rows) reported zero on an `audio-srtp-v1`
            // call for the same reason the byte counters did: nothing rides
            // the sealed DataChannel there.
            var audioRxPackets: Int64 = -1
            var audioTxPackets: Int64 = -1
            // W-SRTPLOSSDIAG — see the property kdocs above.
            var audioPacketsLost: Int64 = -1
            var audioJitterSec: Double = -1
            var audioConcealedSamples: Int64 = -1
            var audioConcealmentEvents: Int64 = -1
            // W-NATIVESRTPDIAG (this task) — see NativeAudioSrtpStatsSnapshot's
            // own field docs for what each of these is.
            var snapshot = NativeAudioSrtpStatsSnapshot()
            snapshot.capturedAtUptimeMs = capturedAtUptimeMs
            var audioCodecId: String?
            var outboundCodecId: String?
            // Audio wire shape -- cumulative counters summed over the audio rows of each direction (-1 = no row
            // carried the field).
            var wireTxPackets: Int64 = -1, wireTxBytes: Int64 = -1, wireTxHeaderBytes: Int64 = -1
            var wireTxRetransmitted: Int64 = -1, wireRxPackets: Int64 = -1, wireRxBytes: Int64 = -1
            func addCounter(_ total: inout Int64, _ raw: Any?) {
                guard let value = (raw as? NSNumber)?.int64Value, value >= 0 else { return }
                total = total < 0 ? value : total + value
            }
            var videoTxBytesTotal: Int64 = -1, videoRxBytesTotal: Int64 = -1
            var preferredLocalCandidateId: String?
            var preferredRemoteCandidateId: String?
            var fallbackLocalCandidateId: String?
            var fallbackRemoteCandidateId: String?
            // W-DTLSWAIT -- the handshake-wait probe reads the SAME report (no second poller). It is asked once, up
            // front: after the DTLS state has read connected (or past 20 lines) this is false and the loop below
            // collects nothing extra.
            let waitNowMs = Self.nowMs()
            self.dtlsWaitLock.lock()
            let wantWait = self.dtlsWaitProbe.wantsSample(nowMs: waitNowMs)
            self.dtlsWaitLock.unlock()
            var waitPairs: [DtlsWaitLine.Pair] = []
            var waitSelectedPairId: String?
            var waitBytesSent: Int64 = -1
            var waitBytesReceived: Int64 = -1
            for (statId, s) in report.statistics {
                if s.type == "inbound-rtp", (s.values["kind"] as? String) == "audio" {
                    jbDelaySec = (s.values["jitterBufferDelay"] as? NSNumber)?.doubleValue ?? 0.0
                    jbEmitted = (s.values["jitterBufferEmittedCount"] as? NSNumber)?.int64Value ?? 0
                    audioRxBytes = (s.values["bytesReceived"] as? NSNumber)?.int64Value ?? -1
                    audioRxPackets = (s.values["packetsReceived"] as? NSNumber)?.int64Value ?? -1
                    audioPacketsLost = (s.values["packetsLost"] as? NSNumber)?.int64Value ?? -1
                    audioJitterSec = (s.values["jitter"] as? NSNumber)?.doubleValue ?? -1
                    audioConcealedSamples = (s.values["concealedSamples"] as? NSNumber)?.int64Value ?? -1
                    audioConcealmentEvents = (s.values["concealmentEvents"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundTotalSamplesReceived = (s.values["totalSamplesReceived"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundAudioLevel = (s.values["audioLevel"] as? NSNumber)?.doubleValue ?? -1
                    snapshot.inboundInsertedSamplesForDeceleration =
                        (s.values["insertedSamplesForDeceleration"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundRemovedSamplesForAcceleration =
                        (s.values["removedSamplesForAcceleration"] as? NSNumber)?.int64Value ?? -1
                    audioCodecId = s.values["codecId"] as? String
                    // N7 (network-resilience-max, this task) — see
                    // `NativeAudioSrtpStatsSnapshot`'s own field docs. The
                    // first three duplicate `jbDelaySec`/`jbEmitted`/
                    // `audioConcealedSamples` (already computed a few lines
                    // up in this same pass) into the snapshot so
                    // `CallService`'s heartbeat has them without a new
                    // closure — see those fields' own kdoc for why.
                    snapshot.inboundJitterBufferDelaySec = jbDelaySec
                    snapshot.inboundJitterBufferEmittedCount = jbEmitted
                    snapshot.inboundConcealedSamples = audioConcealedSamples
                    snapshot.inboundJitterBufferTargetDelaySec =
                        (s.values["jitterBufferTargetDelay"] as? NSNumber)?.doubleValue ?? -1
                    snapshot.inboundFecPacketsReceived =
                        (s.values["fecPacketsReceived"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundFecPacketsDiscarded =
                        (s.values["fecPacketsDiscarded"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundNackCount = (s.values["nackCount"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundSilentConcealedSamples = (s.values["silentConcealedSamples"] as? NSNumber)?.int64Value ?? -1
                    snapshot.inboundConcealmentEvents = audioConcealmentEvents
                    addCounter(&wireRxPackets, s.values["packetsReceived"])
                    addCounter(&wireRxBytes, s.values["bytesReceived"])
                }
                if s.type == "outbound-rtp", (s.values["kind"] as? String) == "video" {
                    addCounter(&videoTxBytesTotal, s.values["bytesSent"])
                }
                if s.type == "inbound-rtp", (s.values["kind"] as? String) == "video" {
                    addCounter(&videoRxBytesTotal, s.values["bytesReceived"])
                }
                if s.type == "outbound-rtp", (s.values["kind"] as? String) == "audio" {
                    audioTxBytes = (s.values["bytesSent"] as? NSNumber)?.int64Value ?? -1
                    audioTxPackets = (s.values["packetsSent"] as? NSNumber)?.int64Value ?? -1
                    addCounter(&wireTxPackets, s.values["packetsSent"])
                    addCounter(&wireTxBytes, s.values["bytesSent"])
                    addCounter(&wireTxHeaderBytes, s.values["headerBytesSent"])
                    addCounter(&wireTxRetransmitted, s.values["retransmittedPacketsSent"])
                    outboundCodecId = s.values["codecId"] as? String
                }
                // N7 — the PEER's RTCP receiver-report view of OUR outbound
                // audio: fractionLost/roundTripTime. Instantaneous per report,
                // never delta'd (see the snapshot field docs).
                if s.type == "remote-inbound-rtp", (s.values["kind"] as? String) == "audio" {
                    snapshot.remoteInboundFractionLost =
                        (s.values["fractionLost"] as? NSNumber)?.doubleValue ?? -1
                    snapshot.remoteInboundRoundTripTimeSec =
                        (s.values["roundTripTime"] as? NSNumber)?.doubleValue ?? -1
                }
                if s.type == "media-source", (s.values["kind"] as? String) == "audio" {
                    snapshot.mediaSourceAudioLevel = (s.values["audioLevel"] as? NSNumber)?.doubleValue ?? -1
                    snapshot.mediaSourceTotalAudioEnergy = (s.values["totalAudioEnergy"] as? NSNumber)?.doubleValue ?? -1
                }
                if s.type == "transport", snapshot.transportDtlsState == nil {
                    // W-NATIVESRTPDIAG — bundlePolicy is `.maxBundle`
                    // (`defaultConfiguration`), so a 1:1 call has exactly one
                    // transport row in practice; take the first one seen.
                    snapshot.transportDtlsState = s.values["dtlsState"] as? String
                    snapshot.transportSrtpCipher = s.values["srtpCipher"] as? String
                    snapshot.transportDtlsCipher = s.values["dtlsCipher"] as? String
                    snapshot.transportTlsVersion = s.values["tlsVersion"] as? String
                    snapshot.transportDtlsRole = s.values["dtlsRole"] as? String
                    snapshot.transportBytesSent = (s.values["bytesSent"] as? NSNumber)?.int64Value ?? -1
                    snapshot.transportBytesReceived = (s.values["bytesReceived"] as? NSNumber)?.int64Value ?? -1
                    if wantWait {
                        waitSelectedPairId = s.values["selectedCandidatePairId"] as? String
                        waitBytesSent = (s.values["bytesSent"] as? NSNumber)?.int64Value ?? -1
                        waitBytesReceived = (s.values["bytesReceived"] as? NSNumber)?.int64Value ?? -1
                    }
                }
                // W-DTLSWAIT -- every candidate pair whatever its state: the choice below needs the in-progress ones
                // the succeeded-only guard right after this block throws away.
                if wantWait, s.type == "candidate-pair" {
                    waitPairs.append(DtlsWaitLine.Pair(
                        id: statId,
                        state: s.values["state"] as? String,
                        nominated: (s.values["nominated"] as? NSNumber)?.boolValue ?? false,
                        localId: s.values["localCandidateId"] as? String,
                        remoteId: s.values["remoteCandidateId"] as? String))
                }
                guard s.type == "candidate-pair",
                      (s.values["state"] as? String) == "succeeded" else { continue }
                let rttSec = (s.values["currentRoundTripTime"] as? NSNumber)?.doubleValue
                let pairState = s.values["state"] as? String
                let localId = s.values["localCandidateId"] as? String
                let remoteId = s.values["remoteCandidateId"] as? String
                if !haveFallback {
                    haveFallback = true
                    fallbackRttSec = rttSec
                    fallbackLocalCandidateId = localId
                    fallbackRemoteCandidateId = remoteId
                }
                let nominated = (s.values["nominated"] as? NSNumber)?.boolValue ?? false
                let selected = (s.values["selected"] as? NSNumber)?.boolValue ?? false
                if (nominated || selected), !havePreferred {
                    havePreferred = true
                    preferredRttSec = rttSec
                    preferredLocalCandidateId = localId
                    preferredRemoteCandidateId = remoteId
                    snapshot.selectedCandidatePairState = pairState
                    snapshot.pairAvailableOutgoingBitrate =
                        (s.values["availableOutgoingBitrate"] as? NSNumber)?.doubleValue ?? -1
                    snapshot.pairAvailableIncomingBitrate =
                        (s.values["availableIncomingBitrate"] as? NSNumber)?.doubleValue ?? -1
                }
            }
            // No succeeded pair ⇒ ICE never converged (or has failed) ⇒ there
            // is nothing to report. nil, not a carried-over previous value.
            let seconds = havePreferred ? preferredRttSec : fallbackRttSec
            self.setMediaRttMs(seconds.map { $0 * 1000.0 })
            // W-MEDIADEADSRTP — see `audioRxBytes` above.
            self.audioRtpBytesReceived = audioRxBytes
            // W-SRTPWIREMETRICS — see `audioTxBytes` above.
            self.audioRtpBytesSent = audioTxBytes
            // W-SRTPCOUNTERS — see `audioRxPackets` above.
            self.audioRtpPacketsReceived = audioRxPackets
            self.audioRtpPacketsSent = audioTxPackets
            // W-SRTPLOSSDIAG — see the property kdocs above.
            self.audioRtpPacketsLost = audioPacketsLost
            self.audioRtpJitterSec = audioJitterSec
            self.audioRtpConcealedSamples = audioConcealedSamples
            self.audioRtpConcealmentEvents = audioConcealmentEvents
            self.setMediaJitterBuffer(delaySec: jbDelaySec, emittedCount: jbEmitted)

            // W-NATIVESRTPDIAG — second, cheap dictionary lookup pass to
            // resolve the foreign-key references collected above (codecId /
            // local+remoteCandidateId) into their own stats rows — still the
            // SAME `getStats` report, no extra round trip.
            if let codecId = audioCodecId, let codecStats = report.statistics[codecId] {
                snapshot.codecMimeType = codecStats.values["mimeType"] as? String
                snapshot.codecClockRate = (codecStats.values["clockRate"] as? NSNumber)?.intValue
                snapshot.codecChannels = (codecStats.values["channels"] as? NSNumber)?.intValue
                snapshot.codecSdpFmtpLine = codecStats.values["sdpFmtpLine"] as? String
            }
            // Audio wire shape -- the SEND-side codec: the codec row the OUTBOUND row points to.
            if let outboundCodecId, let outboundCodec = report.statistics[outboundCodecId] {
                snapshot.outboundCodecSdpFmtpLine = outboundCodec.values["sdpFmtpLine"] as? String
                snapshot.audioWireSdpFacts = AudioWireLines.sdpFacts(
                    local: pc.localDescription?.sdp, remote: pc.remoteDescription?.sdp)
            }
            let localCandidateId = havePreferred ? preferredLocalCandidateId : fallbackLocalCandidateId
            let remoteCandidateId = havePreferred ? preferredRemoteCandidateId : fallbackRemoteCandidateId
            if let localCandidateId, let localStats = report.statistics[localCandidateId] {
                snapshot.localCandidateType = localStats.values["candidateType"] as? String
                snapshot.localCandidateProtocol = localStats.values["protocol"] as? String
                // N7 — relayProtocol only populated by libwebrtc when
                // candidateType=="relay"; networkType is best-effort (needs
                // an entitlement). Neither is an address/hostname.
                snapshot.localCandidateRelayProtocol = localStats.values["relayProtocol"] as? String
                snapshot.localCandidateNetworkType = localStats.values["networkType"] as? String
                // N7 review fix — see `localCandidateViaWssBridge`. Compared
                // up to the query (`?transport=`), which libwebrtc rebuilds
                // itself when it reports the relay candidate's server URL.
                if (localStats.values["candidateType"] as? String) == "relay" {
                    snapshot.localRelayCandidateUrl = localStats.values["url"] as? String
                }
                if (localStats.values["candidateType"] as? String) == "relay",
                   let candidateUrl = localStats.values["url"] as? String,
                   let bridgeIceUrl = self.wssTurnBridgeIceUrl,
                   let bridgeEndpoint = bridgeIceUrl.split(separator: "?").first {
                    snapshot.localCandidateViaWssBridge = candidateUrl.hasPrefix(String(bridgeEndpoint))
                }
            }
            if let remoteCandidateId, let remoteStats = report.statistics[remoteCandidateId] {
                snapshot.remoteCandidateType = remoteStats.values["candidateType"] as? String
                snapshot.remoteCandidateProtocol = remoteStats.values["protocol"] as? String
            }
            snapshot.videoBytesSent = videoTxBytesTotal
            snapshot.videoBytesReceived = videoRxBytesTotal
            // Video is flowing on a call that did not start the video statistics poll: start it (the timer lives
            // on the main run loop; starting twice is a no-op).
            if VideoStatsPolicy.wanted(
                hasLocalVideoTrack: false, videoTxBytes: videoTxBytesTotal, videoRxBytes: videoRxBytesTotal) {
                DispatchQueue.main.async { [weak self] in self?.startVideoStatsTelemetry() }
            }
            snapshot.iceConnectionState = Self.iceStateName(self.lastIceConnectionState)
            snapshot.outboundPacketsSent = wireTxPackets
            snapshot.outboundBytesSent = wireTxBytes
            snapshot.outboundHeaderBytesSent = wireTxHeaderBytes
            snapshot.outboundRetransmittedPacketsSent = wireTxRetransmitted
            snapshot.inboundPacketsReceived = wireRxPackets
            snapshot.inboundBytesReceived = wireRxBytes
            self.nativeAudioSrtpStats = snapshot

            // W-DTLSWAIT -- one `dtls wait` line (at most one per ~1 s, 20 per call leg, none after the DTLS state
            // reads connected). The pair is chosen from ALL pairs, not the heartbeat's succeeded-only one.
            if wantWait {
                let chosen = DtlsWaitLine.pick(waitPairs, selectedId: waitSelectedPairId)
                var waitLocalType: String?
                var waitNetworkType: String?
                var waitRemoteType: String?
                if let waitLocalId = chosen?.localId, let waitLocal = report.statistics[waitLocalId] {
                    waitLocalType = waitLocal.values["candidateType"] as? String
                    waitNetworkType = waitLocal.values["networkType"] as? String
                }
                if let waitRemoteId = chosen?.remoteId, let waitRemote = report.statistics[waitRemoteId] {
                    waitRemoteType = waitRemote.values["candidateType"] as? String
                }
                let waitDtlsState = snapshot.transportDtlsState
                self.dtlsWaitLock.lock()
                let due = self.dtlsWaitProbe.take(nowMs: waitNowMs, dtlsState: waitDtlsState)
                self.dtlsWaitLock.unlock()
                if let due {
                    self.log?(DtlsWaitLine.format(
                        count: due.count,
                        elapsedMs: due.elapsedMs,
                        localType: waitLocalType,
                        networkTypeCode: NativeAudioHeartbeatDeltas.networkTypeCode(waitNetworkType),
                        remoteType: waitRemoteType,
                        pairState: chosen?.state,
                        bytesSent: waitBytesSent,
                        bytesReceived: waitBytesReceived,
                        dtlsState: waitDtlsState))
                }
            }
        }
    }

    // WIRE_SPEC §8.7 (INT-4a) — receiver-side decode-stall detector state,
    // driven off the 3s `pollVideoStatsOnce` cadence. `framesDecoded` is
    // monotonic; when it fails to advance across consecutive polls WHILE
    // bytes are still arriving, the decoder is stuck on a missing keyframe.
    // Two stalled polls (~6s, ≥ the §8.7 ~5s guidance) trigger the nudge.
    private var _lastFramesDecoded: Int = -1
    private var _lastBytesReceived: Int = -1
    private var _videoStallPolls: Int = 0
    /// Consecutive stalled polls before firing (3s cadence × 2 ≈ 6s ≥ ~5s).
    private let videoStallPollThreshold: Int = 2

    // W-ROUTECLAMP (2026-08-25) / W-BWCAP (2026-08-25) / W-BACKPRESSURE
    // (2026-08-25) / W-BWECOMPOSE (2026-08-27) — sender-side video bitrate
    // ceiling state. The effective ceiling is composed as
    //   effectiveMaxBps = routeTier.senderMaxBitrateBps × backpressureFactor
    // then intersected with the peer's reported VBWCAP via
    // `VideoBandwidthCap.clamp`, then intersected with the locally-measured
    // GoogCC BWE ceiling —
    // mirrors Android's documented `cap = min(local, remote-requested,
    // relay)` composition (`AdaptiveQualityRuntime.localCapBps` doc,
    // PeerConnectionHolder.kt W-ROUTECLAMP), now with a real local-BWE term
    // instead of just the two static ceilings. Driven off
    // `resolveAndApplyRouteTier` (called once on ICE-connect AND every 3s
    // from `pollVideoStatsOnce` — see that method's doc for the
    // event-driven verification gap), `evaluateBackpressure` (called every
    // 3s from `pollVideoStatsOnce`), and `_bweSenderCeiling.observe` (fed
    // every 3s poll from the SAME `pollVideoStatsOnce` stats callback that
    // already read `availableOutgoingBitrate` for telemetry — see that read
    // site's own kdoc).
    /// W-ROUTETIERDWELL (2026-08-26) — was a bare `RouteTier`, committing a
    /// Direct↔Relay reclassification (and its 4.5x ceiling swing) on a
    /// single poll. Now routed through `RouteTierDwell`, which requires the
    /// same multi-poll dwell agreement `evaluateBackpressure` already
    /// applies to the CPU-backpressure knob before committing a transition —
    /// see that type's doc.
    private var _routeTierDwell = RouteTierDwell()
    /// W-BWECOMPOSE — GoogCC's own
    /// `availableOutgoingBitrate` congestion estimate, composed as one more
    /// narrowing clamp in the same chain. See `BweSenderCeiling`'s own kdoc
    /// for the full rationale and the asymmetric-hysteresis shape it
    /// mirrors from `AbrController`/`evaluateBackpressure`.
    private var _bweSenderCeiling = BweSenderCeiling()
    /// W-VPNCALLGATE — de-dupe guard for `onActiveCandidatePairRemoteHost`,
    /// same reset-at-teardown discipline as `_routeTierDwell` right above.
    private var _lastReportedRemoteHost: String?
    private var _cpuLimitedPolls: Int = 0
    private var _healthyPolls: Int = 0
    private var _backpressureSteps: Int = 0
    /// Consecutive CPU-limited polls before stepping DOWN (3s cadence × 2 ≈ 6s).
    private let backpressureSustainPolls: Int = 2
    /// Consecutive healthy polls before stepping back UP (3s cadence × 3 ≈ 9s
    /// — slower to recover than to back off, same asymmetry as Android's
    /// AIMD bitrate controller and this file's own AbrController sibling).
    private let backpressureRecoverPolls: Int = 3
    /// Same multiplicative decrease factor as `AbrController.abrDecreaseFactor`
    /// (VideoConstants.abrDecreaseFactor = 0.7) — kept as its own literal here
    /// because that legacy-pipeline constant lives in the app target, not
    /// this engine module.
    private let backpressureStepFactor: Double = 0.7
    /// Caps the step ladder so a persistently CPU-bound device never
    /// spirals the ceiling to near-zero (0.7^3 ≈ 34% of the route ceiling).
    private let backpressureMaxSteps: Int = 3
    /// Fired when the route tier ceiling actually CHANGES (not every poll)
    /// with the new tier's bps ceiling — AppState wires this to a VBWCAP
    /// wire emit (`CallPiggyBack.serializeVideoBwCap`), mirroring
    /// `onVideoStallDetected`'s contract. May fire from the WebRTC stats
    /// callback thread — consumers hop to @MainActor themselves.
    public var onLocalVideoCapBpsChanged: ((Int) -> Void)?

    /// W-PLPBWTIER (2026-08-25) — fired the same instant `_routeTier`
    /// actually changes (same guard as `onLocalVideoCapBpsChanged` right
    /// above, fired from `resolveAndApplyRouteTier`), carrying the raw
    /// tier rather than a derived bps number. AppState wires this to
    /// `CallService.updateRouteTier`, which feeds `PlpPolicy`'s route-
    /// tier-aware floor — see that overload's kdoc. Unlike
    /// `onLocalVideoCapBpsChanged` this is NOT video-gated: the resolve
    /// call fires on every call's ICE `.connected`/`.completed` (see the
    /// switch above), audio-only calls included — only the PERIODIC
    /// re-poll (inside `pollVideoStatsOnce`) is video-telemetry-gated, so
    /// an audio-only call still gets one real classification near call
    /// start, just not a live-updating one. May fire from the WebRTC
    /// stats callback thread — consumers hop to @MainActor themselves.
    public var onRouteTierChanged: ((RouteTier) -> Void)?

    /// W-BACKPRESSURE-RES (2026-08-26) — fired whenever `_backpressureSteps`
    /// actually changes (both the engage-side step-down and the recover-
    /// side step-up branches in `evaluateBackpressure`), carrying the new
    /// step count (`0...backpressureMaxSteps`). Before this, sustained CPU
    /// overuse only tightened the RTP sender's bitrate CEILING
    /// (`applyComposedVideoSenderClamp`) — the encoder kept doing the same
    /// per-frame work at the same source resolution/fps, just told to spend
    /// fewer bits on it. AppState wires this to `AbrController
    /// .applyCpuBackpressure(steps:)`, which composes it with that
    /// controller's own network-driven resolution/fps ladder (whichever
    /// wants the LOWER quality wins) and, when it's the binding constraint,
    /// actually calls `VideoCallPipeline.setEncoderResolution`/
    /// `setEncoderFps` — real work reduction, not just a bitrate number.
    /// This controller cannot make that call itself: `VideoCallPipeline`
    /// lives in the QAudionApp target, which this QAudionEngine-target
    /// class cannot import (same layering reason `onLocalVideoCapBpsChanged`
    /// is a callback rather than a direct call). May fire from the WebRTC
    /// stats callback thread — consumers hop to @MainActor themselves.
    public var onCpuBackpressureStepsChanged: ((Int) -> Void)?

    /// R-4 (vkey-v1 / sovereign-only) — injectable policy hook consulted
    /// when a remote VIDEO track arrives. When it returns `true` the
    /// controller REJECTS the incoming video: it disables the track and
    /// does NOT forward `onRemoteVideoTrack`, so nothing renders. The
    /// engine module cannot read the app-layer `CallsGate` directly, so
    /// the app wires this to `{ CallsGate.shouldRejectIncomingVideo }`
    /// (see `AppState`). Defaults to allowing video (`{ false }`) so
    /// engine-only / test targets are unaffected. Mirrors Android
    /// rejecting incoming video under the sovereign-only policy.
    public var shouldRejectIncomingVideo: () -> Bool = { false }

    /// R-4 (vkey-v1 / sovereign-only) — injectable filter applied to the
    /// capability list advertised on EVERY outgoing `call_offer` AND
    /// `call_answer` from this controller. The engine module cannot read
    /// the app-layer `CallsGate`, so the app wires this to
    /// `{ CallsGate.filterAdvertisedCapabilities($0) }` (see `AppState`),
    /// which strips `vkey-v1` when sovereign-only is on. Defaults to the
    /// identity transform so engine-only / test targets advertise the
    /// full local set. Applied to both the WebRTC-rail offer and the
    /// answer so a sovereign-only user who ANSWERS also strips `vkey-v1`,
    /// not just one who originates (DEFECT 2 fix). Read live (not
    /// captured) so a mid-session policy toggle takes effect on the next
    /// advertised envelope.
    public var advertisedCapabilitiesFilter: ([String]) -> [String] = { $0 }

    /// M-15 — call-session identifier to bind the HKDF-derived PQC key.
    /// Set this BEFORE (or atomically with) `pqcSessionKey` so the sealer
    /// uses the bound info string `"q-audion-srtp-master-v1:<pqcCallId>"`.
    /// Both parties must use the same callId (e.g. the CallKit UUID string).
    /// ⚠️ Requires coordinated update on Android + Desktop before deployment.
    public var pqcCallId: String = ""

    /// WIRE_SPEC §3.8 — this call's DTLS context: its explicit per-call certificate (presented by
    /// the PeerConnection), its fingerprint and the PEER fingerprint the signed handshake pins.
    /// MUST be set (from `CallDtlsContextStore`) BEFORE `startOutgoingCall` /
    /// `acceptIncomingCall` / the upgrade-responder build: without it no PeerConnection is created.
    public var dtlsContext: CallDtlsContext?

    /// True when THIS device is the OFFERER of the call's signed handshake (the original caller),
    /// whatever the role in a later negotiation: it selects which directional frame key encrypts
    /// (`OneToOneFrameKeys`). Set by the app at every construction site.
    public var isHandshakeOfferer: Bool = false

    /// The frame-key scheme of the call, read from the call's key state. Set by the app where the controller is bound; it may run on
    /// any thread, so it holds nothing of the app. nil: every call runs the v5 keys.
    public var frameKeyModeProvider: (@Sendable () -> FrameKeyDecision)?
    private let frameKeyLatch = FrameKeyLatch()

    /// A DTLS fingerprint check failed (WIRE_SPEC §3.5 / §3.6). Verdict-only stage string:
    /// `sdp_remote`, `sdp_local`, `stats`, `stats_timeout` (no verdict within the deadline:
    /// unverified, not proven benign) or `pin_timeout`. The app ends the call with reason
    /// `dtls_fp_mismatch` whatever the stage (the stage is for local logs only). May fire on any
    /// thread.
    public var onDtlsFingerprintFailure: ((String) -> Void)?

    /// T5: milliseconds the DTLS statistics check (b) has waited since the latest `connected` (0 when none ran). The app
    /// reads it when the failure stage is `stats_timeout`, to report the `confirm_timeout` event of that expiry.
    public var dtlsStatsElapsedMs: Int { peerConnection?.dtlsStatsElapsedMs ?? 0 }

    /// The directional frame keys of the CURRENT key round (`OneToOneFrameKeys`): the key this
    /// device's outbound frames are encrypted with and the key the peer's frames are decrypted
    /// with. `nil` until a 32-byte session key and the call id are both known. The call id is the
    /// WIRE call id (lowercased) the handshake transcript carries — the id of `dtlsContext` —
    /// NOT `pqcCallId`, which on the caller device is CallKit's own random UUID.
    ///
    /// The scheme comes from the call's key state through `frameKeyModeProvider`: v5 keys (one pair for audio and video), v6 keys (one
    /// pair per kind) or no key at all while the scheme is not resolved. Without a provider the keys are the v5 ones, as before.
    /// May run on any thread.
    func currentFrameKeys(kind: FrameKeysV6.Kind = .audio) -> (send: Data, recv: Data)? {
        guard let sessionKey = pqcSessionKey, sessionKey.count == 32,
              let callId = dtlsContext?.callId, !callId.isEmpty else {
            return nil
        }
        let decision: FrameKeyDecision
        if let provider = frameKeyModeProvider {
            decision = frameKeyLatch.resolve(provider())
        } else {
            decision = FrameKeyDecision(mode: .v5(gen: 0))
        }
        let keys = FrameKeyResolver.keys(
            decision: decision, sessionKey: sessionKey, wireCallId: callId, isOfferer: isHandshakeOfferer, kind: kind)
        if keys == nil, let word = Self.frameKeyWithholdWord(decision.mode), frameKeyLatch.noteWithheld(word) {
            log?("live fk why=\(word)")
        }
        return keys
    }

    /// The reason a key is withheld, as the number of the log line: 1 the scheme is not resolved, 2 the key is not usable under v6.
    private static func frameKeyWithholdWord(_ mode: FrameKeyMode) -> Int? {
        switch mode {
        case .pending: return 1
        case .v6: return 2
        case .v5: return nil
        }
    }

    /// Forward the PeerConnection's DTLS fingerprint verdicts: the app ends the call on a
    /// failure; the remote log carries numeric verdicts only, never a fingerprint:
    /// `dtls fail s=<n> ok=0` with `s` 1 sdp_remote, 2 sdp_local, 3 stats = a real certificate
    /// mismatch, 4 pin_timeout, 5 stats_timeout = no verdict within the 15 s deadline (unverified,
    /// not proven benign; see `DtlsFingerprint.failureCode`), and `dtls ok=1` when check (b)
    /// passed (the pass is always the stats stage, so it carries no `s`).
    ///
    /// The line words are `dtls fail` / `dtls ok` on purpose: the log shipper's positive gate
    /// (`scripts/ship-ios-logs.py`) drops a body with words it does not know, and the old single
    /// token `dtlsfp` (no vowel, not a plausible word) was dropped, so neither verdict ever reached
    /// the server logs. The pass line is `dtls ok=1`, which ships with the existing vocabulary (no
    /// new global word such as `pass`, which would let credential-shaped prose through): a
    /// change of these line words needs the same check against the real shipper (the cases are in
    /// `scripts/test_ship_ios_redactor_hardening.py`, group DTLSB).
    /// The arm token of the call's own peer connection, reported once it is created (the call service
    /// records it as the owner of the call's unit switches). Set before the connection exists, or after:
    /// an arm that already exists is reported at once.
    public var onNativeAudioArmed: ((Int) -> Void)? {
        didSet {
            if let pc = peerConnection, pc.nativeAudioArmToken != 0 {
                onNativeAudioArmed?(pc.nativeAudioArmToken)
            }
        }
    }

    private func reportNativeAudioArm(of pc: QAudionPeerConnection) {
        onNativeAudioArmed?(pc.nativeAudioArmToken)
    }

    private func wireDtlsFailureHook(on pc: QAudionPeerConnection) {
        pc.onDtlsFingerprintFailure = { [weak self] stage in
            let code = DtlsFingerprint.failureCode(stage: stage)
            self?.log?("dtls fail s=\(code) ok=0")
            self?.onDtlsFingerprintFailure?(stage)
        }
        pc.onDtlsMediaGateOpened = { [weak self] in
            self?.log?("dtls ok=1")
        }
    }

    /// W383: optional PQC session key of the call (the FrameCryptor keys are derived from it).
    /// W-KEYSLOTROTATE — the call-crypto epoch for the CURRENT
    /// `pqcSessionKey` (0 = first real key, +1 per completed rekey).
    /// Set by AppState BEFORE `pqcSessionKey` at every delivery site; the
    /// slot handed to the FrameCryptors is `epoch % 16`, matching
    /// Android's ring exactly.
    public var pqcSessionKeyEpoch: Int32 = 0

    /// WIRE_SPEC §8.7 v1.2 — re-key media-deafness fix. Coordinates
    /// deferring THIS device's own sender switch to a newly-installed
    /// re-key epoch until the peer confirms readiness (`call_media_ready`)
    /// or a 2s timeout elapses (`armRekeySwitch`/`attemptRekeySwitch`
    /// below). One gate per media kind, mirroring Android's shape, even
    /// though both are typically armed to the SAME epoch today given the
    /// one shared `pqcSessionKeyEpoch` above (see the design doc's own
    /// note on this — docs/superpowers/specs/2026-09-04-rekey-media-
    /// deafness-skew.md). `var`, not `let`: reset to a fresh instance in
    /// `closeSynchronously()` — this class's own teardown comments
    /// ("reset ... for the NEXT call") show it is written to tolerate
    /// being reused across calls, so a stale armed/switched epoch must
    /// never leak into a later call (the exact bug class Android's Task 4
    /// implementer found and fixed on the Kotlin side).
    /// ⚠️ NSLock-protected by `txHoldLock`, same as `_videoTxHoldTimeoutTask`
    /// below — this class is `@unchecked Sendable` (rekeys can arm from the
    /// WebRTC signalling thread while `closeSynchronously()` reassigns these
    /// from @MainActor teardown). NEVER read or write these two vars
    /// directly outside `txHoldLock` — use `switchGate(for:)`, which is the
    /// only lock-guarded accessor.
    var videoSwitchGate = RekeySwitchGate()
    var audioSwitchGate = RekeySwitchGate()

    /// In-flight 2s rekey-switch timeout tasks (one per `armRekeySwitch`
    /// call). Cancelled in `closeSynchronously()` — without this, a stale
    /// timeout from a call that already ended could fire against a REUSED
    /// controller's next call and, on an unlucky same-epoch coincidence,
    /// spuriously switch the new call's own still-pending rekey early.
    /// Mirrors this file's existing task-cancel-on-teardown discipline
    /// (`restartPathMonitor`, `iceRecoveryWatchdogTask`,
    /// `_videoTxHoldTimeoutTask`, all cancelled in the same method).
    /// ⚠️ NSLock-protected by `txHoldLock` — same reasoning as
    /// `videoSwitchGate`/`audioSwitchGate` above (appended from
    /// `armRekeySwitch`, possibly off-@MainActor; cleared from
    /// `closeSynchronously()`). Every read/write site must hold the lock.
    private var rekeySwitchTimeoutTasks: [Task<Void, Never>] = []

    public var pqcSessionKey: Data? {
        didSet {
            // W539 — when the PQC key arrives (or rotates), retry the
            // video pipeline pick. ensureVideoSealer needs BOTH the
            // peer's negotiated caps AND the round's frame keys to install the
            // native cryptor; whichever arrives last triggers the
            // install via this didSet or acceptPeerCapabilities below.
            _ = ensureVideoSealerInternal()
            // IOS-C4b — same "whichever arrives last" pattern for the
            // native audio-srtp path: install/rekey the moment BOTH the
            // peer's audioSrtpV1 negotiation AND a fresh key are available.
            installAudioSrtpIfPossible()
        }
    }

    /// Settings > Trasporto, mode (AppState copies `TransportGate.mode` here
    /// before startOutgoingCall / acceptIncomingCall). Together with
    /// `customTurnUrl` it fully decides the ICE configuration of this call
    /// through `TransportPlan`: the ICE transport policy, which servers of the
    /// relay pool go to libwebrtc and whether the WSS-TURN bridge is started.
    /// `.auto` (the default) is the behaviour every call had before the
    /// screen did anything: policy `.all`, STUN and TURN of the pool.
    public var transportMode: TransportSettingsViewModel.Mode = .auto

    /// Settings > Trasporto, custom TURN server (`TransportGate`): the saved
    /// server with its own user name and password, as one text
    /// (`turn:user:password@host:port`; `TransportPreferences` puts it together
    /// from the address in UserDefaults and the credentials in the Keychain, and
    /// it only lives in memory). When the mode can use it (not p2p) it
    /// replaces the whole relay pool: no pool server, no bridge, and the pool
    /// is not even requested. The server gets the credentials the user wrote,
    /// never the temporary ones of the BCrypto server. An address without
    /// credentials reads as none here (libwebrtc rejects a TURN server
    /// without them). See `TransportPlan` and `TransportCustomTurn`.
    public var customTurnUrl: URL?

    /// The plan of this call before any bridge exists: what the settings
    /// above say. `relayIceServers` asks again with the real bridge answer.
    private var transportPlan: TransportPlan {
        TransportPlan.make(mode: transportMode, customTurnUrl: customTurnUrl, bridgeAvailable: false)
    }

    /// The ICE transport policy of this call, for the PeerConnection:
    /// `.relay` for the turn and relay modes, `.all` for auto and p2p.
    private var callIceTransportPolicy: RTCIceTransportPolicy {
        transportPlan.icePolicy == .relay ? .relay : .all
    }

    /// D6 (2026-09-28, TURN-stuck-on-P2P fix, owner-requested) — remote
    /// kill switch getter for the P2P-probe ICE restart, wired by AppState
    /// the same way `transportMode` is (this engine target
    /// cannot import `FeatureFlags`, which lives in the app target — see
    /// that property's own wiring sites in `AppState.swift`). AppState sets
    /// this to a closure that reads `FeatureFlags.bool("calls.p2p_probe_kill",
    /// false)` via `MainActor.assumeIsolated` (guarded by `Thread.isMainThread`
    /// — same idiom as `CallsGate.bypassEchoDuckEnabled()`), right alongside
    /// its `TransportGate.forcesRelay` wiring. Deliberately a plain
    /// (non-`@MainActor`) closure type: this controller is `@unchecked
    /// Sendable`, NOT `@MainActor`, and `evaluateP2pProbeTick` calls this
    /// synchronously from a `Timer` on `RunLoop.main` — which genuinely IS
    /// the main thread at call time, hence `assumeIsolated` rather than an
    /// `await` hop. Read LIVE on every `P2pProbeDecisions` tick — unlike the
    /// native-SRTP kill switch (snapshotted once per call at
    /// `logNativeSrtpSnapshot`) this one re-invokes the closure every tick,
    /// since the probe only ever fires minutes into an already-connected
    /// call and a flag flip should take effect immediately. `nil` (no
    /// AppState wiring — e.g. a unit test constructing the controller
    /// directly) resolves to `false`, same fail-open-to-"probe active"
    /// default as the flag's own compiled default.
    public var p2pProbeKillSwitchProvider: (() -> Bool)?

    /// Remote gate for the faster media switch on a network change (flag
    /// `calls.ice_fastswitch`, default off): the signalling socket reconnects on a path edge
    /// during the call, an interface-change ICE restart reuses the ICE servers the connection
    /// already holds (no relay UDP re-probe) and primes gathering at once. Same indirection as
    /// the providers above (this target cannot import `FeatureFlags`): `AppState` hands a
    /// snapshot taken on the main actor at call wiring. `nil` resolves to `false`.
    public var iceFastSwitchProvider: (() -> Bool)?

    /// Time of the last OS interface change that started an ICE restart (monotonic-enough wall
    /// ms), the audio packet count seen then, and whether each timing line was already logged.
    /// Guarded by `fastSwitchLock`; reset by every new trigger and at teardown.
    private let fastSwitchLock = NSLock()
    private var fastSwitchTriggerMs: Int64?
    private var fastSwitchPendingTriggerMs: Int64?
    private var fastSwitchFast: Bool = false
    private var fastSwitchSentLogged: Bool = false
    private var fastSwitchRxTask: Task<Void, Never>?
    private var fastSwitchFallbackTask: Task<Void, Never>?
    /// Which trigger the current timing lines belong to ("peer_req" for a peer request, nil for an interface change).
    /// Guarded by `fastSwitchLock`.
    private var fastSwitchTrigLabel: String?

    /// The last restart offer sent on the fast path (cached servers) and the connection it belongs to. While no
    /// answer has come back, a peer request for another restart re-sends exactly this offer. Guarded by
    /// `restartIceDebounceLock`; cleared when a new offer is built the normal way and at teardown.
    private struct InflightRestartOffer {
        let sdp: String
        let capabilities: [String]
        let connection: ObjectIdentifier
        /// `answerSlotGeneration` when the offer was created.
        let slotGeneration: Int
    }
    private var inflightRestartOffer: InflightRestartOffer?
    /// Wall-clock ms of the last accepted peer request and of the last new offer made for one.
    /// Guarded by `restartIceDebounceLock`.
    private var lastPeerRequestAcceptedMs: Int64?
    private var lastPeerRequestOfferMs: Int64?

    /// Delivery of this side's `restart_ice_request` (flag `calls.ice_fastswitch`), built on first use.
    /// Guarded by `restartIceDebounceLock`.
    private var restartRequestDeliveryStorage: RestartRequestDelivery?
    /// Latest classification of the SELECTED pair, no dwell (see `resolveAndApplyRouteTier`).
    private var _latestSelectedPairTier: RouteTier = .unknown
    /// Read and written from different threads (stats callback, probe timer): always through
    /// `restartIceDebounceLock`.
    private func latestSelectedPairTier() -> RouteTier {
        restartIceDebounceLock.withLock { _latestSelectedPairTier }
    }
    private func setLatestSelectedPairTier(_ tier: RouteTier) {
        restartIceDebounceLock.withLock { _latestSelectedPairTier = tier }
    }

    /// I2/I4 (webrtc-plan.md v2 §3.3, M150 migration, 2026-09-29) — remote
    /// gate for `QaudionRuntimeTuning.setRequireDtlsPqc(_:)`. Same indirection
    /// reason as `p2pProbeKillSwitchProvider` right above (QAudionEngine
    /// cannot import `FeatureFlags`): AppState sets this to a closure that
    /// reads `FeatureFlags.bool("calls.dtls_pqc_required", false)`, wired
    /// right alongside `p2pProbeKillSwitchProvider` at every call-setup site.
    ///
    /// Read ONCE, synchronously, at `QAudionPeerConnection.init` (forwarded
    /// through as an init parameter — unlike the P2P-probe provider this
    /// cannot be read later, `setRequireDtlsPqc(_:)` has to run before the
    /// native-SRTP transceiver is pre-attached). `nil` (no AppState wiring,
    /// e.g. a unit test constructing the controller directly) resolves to
    /// `false` — PQC stays OPTIONAL, matching the flag's own compiled
    /// default and Android's `NativeAudioTuning` gate. Owner rationale
    /// (2026-09-29): requiring PQC unconditionally makes every call fail
    /// closed against a peer whose DTLS stack does not offer
    /// X25519MLKEM768 (e.g. a desktop peer on a Chromium build that lacks
    /// it yet) — that peer's DTLS fails while ICE stays healthy, which
    /// `didChangeConnectionState`'s I6 branch then correctly routes to the
    /// sealed WS relay instead of ending the call, but for a fleet that is
    /// not yet PQC-uniform that is strictly worse than just not requiring
    /// it. Flipping the remote flag to `true` once the fleet is ready
    /// restores "AES256 senza compromessi" without another release.
    public var dtlsPqcRequiredProvider: (() -> Bool)?

    /// TRACK B (2026-09-29, "phone always DTLS server when answering") —
    /// remote kill switch for forcing OUR OWN answer's DTLS role to
    /// `passive` (server) on the first negotiation of a call, when the
    /// remote offer carried `a=setup:actpass`. Same indirection reason as
    /// `dtlsPqcRequiredProvider` right above (QAudionEngine cannot import
    /// `FeatureFlags`): AppState sets this to a closure that reads
    /// `FeatureFlags.bool("calls.dtls_answer_passive_kill", false)`, wired
    /// right alongside `dtlsPqcRequiredProvider` at every call-setup site.
    ///
    /// Read ONCE, synchronously, at `QAudionPeerConnection.init` (forwarded
    /// through as an init parameter, same as `dtlsPqcRequiredProvider` — a
    /// fresh `QAudionPeerConnection` per call makes "once at init" the same
    /// as "once per call"). `nil` (no AppState wiring, e.g. a unit test
    /// constructing the controller directly) resolves to `false` — the fix
    /// stays ACTIVE, matching the flag's own compiled default (`absent`/
    /// `false` = fix active; `true` = revert to libwebrtc's stock `active`
    /// answerer default). See
    /// `forcePassiveRoleForFreshAnswer`'s kdoc in `QAudionPeerConnection.swift`
    /// for the full BoringSSL/SDP-munging rationale.
    public var dtlsAnswerPassiveKillSwitchProvider: (() -> Bool)?

    /// JWT bearer token forwarded to the WSS-TURN WebSocket handshake.
    /// Must be set (from AppState) before `startOutgoingCall` /
    /// `acceptIncomingCall` so the server-side auth check on
    /// `/api/v1/turn-ws` succeeds. Mirrors Desktop `WssTurnBridge.ts`
    /// `accessToken` option and Android's `@Named("ws")` OkHttpClient
    /// interceptor that auto-attaches the Bearer token.
    public var accessToken: String?

    /// Discriminator for the active video pipeline on this call.
    /// Resolved at video setup time by ``ensureVideoSealer()`` based
    /// on the peer's negotiated capabilities — once set it stays
    /// fixed for the call's lifetime (matches Android's "construct
    /// pipeline once" rule, NVIDIA Llama-3.3-70b reviewed).
    public enum VideoCallSealer {
        /// Legacy iOS video path — frames flow through plain WebRTC
        /// SRTP only (no E2EE on video). Used when the peer didn't
        /// advertise any compatible video sealer cap.
        case legacy
        /// Native libwebrtc RTCFrameCryptor (insertable streams), attached to
        /// the RTP video sender/receiver — the cross-platform 1:1 path on the
        /// webrtc-sdk binary. Encrypts post-packetization so it is codec-agnostic
        /// (H265-safe) and byte-compatible with Android's native FrameCryptor.
        /// The cryptor objects live on `QAudionPeerConnection`.
        case native
    }
    public private(set) var videoSealer: VideoCallSealer?

    /// When `true`, `startOutgoingCall` / `acceptIncomingCall` add the
    /// local video track to the SDP (so the m=video section is present)
    /// but do NOT start `RTCCameraVideoCapturer`. Used when AppState's
    /// `VideoCallPipeline` already owns the camera and will bridge its
    /// captured frames into the `RTCVideoSource` — avoids the dual
    /// `AVCaptureSession` conflict on outgoing video calls.
    /// Set BEFORE `startOutgoingCall` / `acceptIncomingCall`.
    public var useExternalVideoSource: Bool = false

    /// W-SCREENPROFILE (2026-08-25) — true while the local video track
    /// carries screen-share content (ReplayKit) rather than camera frames.
    /// AppState sets this BEFORE `upgradeToVideo()` in `startScreenShare()`
    /// (mirroring how it already sets `useExternalVideoSource` there) so a
    /// freshly-created video source is flagged `isScreencast` at
    /// `QAudionPeerConnection.addLocalVideoTrack` — see that method's kdoc.
    /// The `didSet` below ALSO applies (or clears) the sender-level
    /// `degradationPreference` override directly, independent of whether a
    /// fresh source was created this call: it is the only fix that reaches
    /// the case where a camera video track already existed (an active
    /// video call that then shares its screen) and
    /// `addLocalVideoTrack`'s `localVideoTrack == nil` guard makes the
    /// `isScreencast` source flag a no-op for that reused source.
    public var isScreenSharing: Bool = false {
        didSet {
            guard isScreenSharing != oldValue else { return }
            peerConnection?.setVideoDegradationPreference(isScreenSharing ? .maintainResolution : nil)
        }
    }

    private let callingApi: CallingApi
    private let relayProvider: RelayCredentialsProvider?
    /// W-CALLERUNMUTELOST (2026-09-27) — root-cause fix for the native-SRTP
    /// mic staying muted for a whole call. The bug: a genuine accept
    /// (`CallService.handleCallAnswered`/`.activateIncomingCallAudio`) can
    /// land while THIS controller's `QAudionPeerConnection` is still being
    /// constructed on another thread (measured 150-370 ms, `acceptIncomingCall`
    /// awaits `fetchIceServers()`/`sharedFactory()` before `init` even
    /// starts) — `setNativeAudioSrtpMuted(false)` reached `peerConnection?...`
    /// while it was `nil` and was silently dropped; the freshly-built PC then
    /// started from its own hardcoded-muted default and nothing ever retried.
    /// The `didSet` below closes that gap unconditionally, for every
    /// assignment (the three creation sites — outgoing, incoming, the
    /// video-upgrade rebuild — and any future one): the moment a
    /// PeerConnection exists, it is told the LATCHED intent this controller
    /// currently wants, not whatever that PC's own constructor defaulted to.
    /// The gate of the live connection; a call that has no connection any more asks through a gate of its own, whose
    /// registry nothing else uses.
    private var statsGate: PeerConnectionStatsGate { peerConnection?.statsGate ?? detachedStatsGate }
    private let detachedStatsGate = PeerConnectionStatsGate()

    /// What this call keeps for the contact-voice check from the moment it exists: a fallback to the data channel that comes
    /// before media start is replayed to the session when it is created. Inert while the check is off.
    private let voiceLatch = VoiceCallLatch()

    /// Media start of the contact-voice check, at the genuine-accept points of the call. Does nothing while the flag is off, and
    /// only once per call. `peerDeviceId` is the device that THIS call pinned.
    /// `held` is the hold state of the call right now (this side or the peer): the check starts from it.
    /// True when there is nothing more to do for this call (started, already started, or the check is off); false while the
    /// connection does not exist yet, so the caller tries again.
    @discardableResult
    public func voiceMediaStart(
        callId: String, contactId: String, peerDeviceId: String?, tStartS: Int, utcOffsetS: Int, held: Bool = false
    ) -> Bool {
        guard VoiceFeature.isEnabled, voiceLatch.currentSession == nil else { return true }
        guard let pc = peerConnection else { return false }
        let binding = VoiceCallBinding(
            callId: callId, contactId: contactId, peerDeviceId: peerDeviceId, tStartS: tStartS, utcOffsetS: utcOffsetS)
        guard let session = VoiceProcess.shared.beginCall(binding) else { return true }
        voiceLatch.attach(session)
        // The poll asks the CURRENT connection every time: a rebuild of the connection (video upgrade) moves the source with it.
        session.attachStatsSource(VoiceClosureStatsSource { [weak self] deliver in
            guard let live = self?.peerConnection else {
                deliver(.unavailable)
                return
            }
            live.pollOnce(deliver)
        })
        // The tap is attached only while the check will run for this call (the owner setting and the availability): otherwise every
        // buffer would be copied for nothing.
        if VoiceProcess.shared.ownerOn {
            pc.setVoiceRxTap(session.rxTap)
            pc.setVoiceTxTap(session.txTap)
        }
        session.mediaStart(held: held)
        return true
    }

    /// True while the contact-voice check has a session for this call (never while the flag is off): the app reads the trust
    /// stores for a tier moment only then.
    public var voiceCheckActive: Bool { voiceLatch.currentSession != nil }

    /// One moment of the trust inputs of this call, for the tier of the contact-voice check. The engine keeps the lowest tier of
    /// every moment it is given, so nothing is passed before every input is known: the caller reports from the moment the peer's
    /// round-1 key-confirmation MAC verified AND this call has a protection line. `peerDeviceId` is the device that THIS call is
    /// bound to (see `VoiceTierInputs.peerDeviceId(forCall:callScopedStash:)`), `trust` the exact (peer, device) pin or nil.
    /// A repeated identical input is not passed again. Does nothing while the check is off or has no session for this call.
    public func voiceReportTier(
        callId: String, peerDeviceId: String?, trust: VoiceTierTrust?, auth: CallIdentityAuth,
        protection: CallPqProtection?, kcmacOk: Bool, callStartS: Int64
    ) {
        guard let session = voiceLatch.currentSession,
              session.binding.callId.lowercased() == callId.lowercased() else { return }
        guard let input = VoiceTierInputs.build(
            callId: callId, peerDeviceId: peerDeviceId, trust: trust, auth: auth, protection: protection,
            kcmacOk: kcmacOk, callStartS: callStartS) else { return }
        session.reportTier(input)
    }

    /// The peer's announcement, opened and decoded: the engine reads the route class, an allow = 0 or withdraw = 1 blocks the check
    /// for the call (a withdrawal also deletes the contact's record, before the engine exists too). Does nothing while the check is off.
    public func voicePeerVcons(seq: UInt32, allow: Bool, withdraw: Bool, routeClass: Int) {
        guard VoiceFeature.isEnabled else { return }
        voiceLatch.noteVcons(
            VoiceVcons(seq: Int(seq), allow: allow, withdraw: withdraw, routeClass: routeClass),
            wallS: Int(Date().timeIntervalSince1970))
    }

    /// The learning and verifying bits of this device's own announcement (0 when there is no check in this call).
    public var voiceAnnouncedFlags: Int { voiceLatch.currentSession?.announcedFlags ?? 0 }

    /// The owner chose "It was <name>" on the Differs sheet of this call.
    public func voiceWasHim() {
        voiceLatch.currentSession?.wasHimTapped()
    }

    /// The call is on hold (this side or the peer) or resumed: the voice check starts a new stretch.
    public func voiceHoldChanged(_ held: Bool) {
        voiceLatch.currentSession?.holdChanged(held)
    }

    /// The call is over: the tap is removed and the session runs its post-call work.
    private func voiceEndCall() {
        guard let session = voiceLatch.detach() else { return }
        peerConnection?.setVoiceRxTap(nil)
        peerConnection?.setVoiceTxTap(nil)
        session.callEnded()
    }

    /// Told when this call's connection exists (a new one is set): the app asks again to start the contact-voice check of an
    /// answered call. May be called from any thread.
    public var voiceConnectionReady: (() -> Void)?

    private var peerConnection: QAudionPeerConnection? {
        didSet {
            guard let pc = peerConnection, pc !== oldValue else { return }
            voiceConnectionReady?()
            if let voice = voiceLatch.currentSession, VoiceProcess.shared.ownerOn {
                pc.setVoiceRxTap(voice.rxTap)
                pc.setVoiceTxTap(voice.txTap)
            }
            cryptorAttachQueue.async { [weak self] in
                guard let self, self.peerConnection === pc else { return }
                pc.setNativeAudioSrtpMuted(self.nativeSenderMuted, source: "pcinit")
            }
        }
    }
    /// W-CALLERUNMUTELOST — the mute state THIS controller currently wants
    /// applied to the native-SRTP sender, independent of whether a
    /// `QAudionPeerConnection` exists yet to apply it to. Survives a
    /// PeerConnection replacement (video-upgrade rebuild, a future retry
    /// path) — see the `didSet` above, which re-pushes it onto every new
    /// one. Touched ONLY on `cryptorAttachQueue` (set here, read there, and
    /// in `installAudioSrtpOnQueue`/`activateNativeAudioSrtp`'s own
    /// serialization) so there is no cross-thread race with
    /// `QAudionPeerConnection.pendingAudioSrtpMuted`, which this mirrors.
    /// Defaults to muted, same as that property, so a controller that never
    /// receives an explicit unmute (a call that never gets answered) stays
    /// muted for its whole (short) life.
    private var nativeSenderMuted = true
    private var wssTurnBridge: WssTurnBridge?
    /// N6 review fix — the ICE URL of the LIVE `wssTurnBridge` (its loopback
    /// `turn:` endpoint), set together with it and cleared together with it.
    /// An ICE restart on a network that still gives no UDP evidence REUSES
    /// this bridge instead of dialing a new one: stopping the old bridge
    /// mid-restart would kill the relay path the current ICE generation may
    /// still be using (the bridge's own W-WSSTURNHEAL keeps its loopback port
    /// stable across WSS reconnects precisely so that path survives a
    /// network change). Also lets the heartbeat tell a bridged relay pair
    /// apart from a plain UDP one (`NativeAudioSrtpStatsSnapshot
    /// .localCandidateViaWssBridge`). Lock-guarded: the stats callback
    /// (WebRTC signaling thread) reads it while setup/restart/teardown write
    /// it from other threads.
    private let wssTurnBridgeIceUrlLock = NSLock()
    private var _wssTurnBridgeIceUrl: String?
    private var wssTurnBridgeIceUrl: String? {
        get { wssTurnBridgeIceUrlLock.lock(); defer { wssTurnBridgeIceUrlLock.unlock() }; return _wssTurnBridgeIceUrl }
        set { wssTurnBridgeIceUrlLock.lock(); _wssTurnBridgeIceUrl = newValue; wssTurnBridgeIceUrlLock.unlock() }
    }
    private var recipientId: String?

    // MARK: - W-SILENTPATHDEATH / W-OFFERGLARE / W-RESTARTOFFERPARK
    // (2026-08-25) — ICE-restart recovery machine. Parity plan Fase E3,
    // ported from Android's `PeerConnectionHolder.restartIce` /
    // `.handleRemoteOffer` + `CallController.notifyNetworkChanged` /
    // `.iceFailedRecoveryJob`. See `RestartIceDecisions` for the pure
    // decision logic these methods drive.

    /// The ORIGINAL role of this call, fixed for its whole lifetime —
    /// `true` set by `startOutgoingCall`, `false` by `acceptIncomingCall`.
    /// This is iOS's equivalent of Android's `activeAsInitiator`: the
    /// restart-offer glare tiebreak in `applyRemoteRestartOffer` is keyed
    /// to this, never to the mutual-dial call-id comparison `GlareDecisions`
    /// uses (that mechanism doesn't apply to a same-call-id restart race).
    private(set) var isInitiator: Bool = false

    /// W-SILENTPATHDEATH — call-scoped path monitor. Deliberately owned by
    /// the controller (not the shared `BCryptoWebSocketClient` one, which
    /// only ever retunes WS ping cadence — see the item's kdoc in the
    /// parity plan) so the call layer gets its OWN OS network-change
    /// signal, independent of and un-coupled from the WS client's internal
    /// reconnect/debounce policy. Started in `startOutgoingCall`/
    /// `acceptIncomingCall`, stopped in `closeSynchronously()`.
    private var restartPathMonitor: NWPathMonitor?
    private let restartPathMonitorQueue = DispatchQueue(label: "qaudion.webrtc.restart-path-monitor")

    /// W-SILENTPATHDEATH — timestamp of the last EXTERNAL (OS-driven)
    /// network-change signal, excluding this controller's own recovery
    /// watchdog re-entrant calls. `nil` (never seen one this call) behaves
    /// like Android's zero-initialized `lastExternalNetworkChangeAtMs`
    /// default — see `RestartIceDecisions.selfRepairWindowMs`.
    private var lastExternalNetworkChangeAt: Date?

    /// W-PROACTIVEHANDOFF (2026-08-26) — the dominant interface type as of
    /// the LAST `armRestartPathMonitor` callback, so that handler can tell
    /// "the active interface actually changed" (wifi<->cellular<->wired,
    /// a real handover) apart from "some other path property changed on
    /// the SAME interface" (IP renewal, DNS change, etc. — `NWPathMonitor`
    /// fires its handler for any of these, not just interface swaps).
    /// `nil` until the first callback — deliberately not treated as a
    /// "change" (see `armRestartPathMonitor`'s kdoc: the very first
    /// callback on monitor start always looks like a transition from
    /// nothing and must not trigger a restart on a call that hasn't even
    /// connected yet).
    private var lastActiveInterfaceType: NWInterface.InterfaceType?

    /// Debounce guard mirroring Android's `lastIceRestartAtMs` +
    /// `ICE_RESTART_DEBOUNCE_MS` — a flapping interface must not spam
    /// fresh CallOffer frames.
    private var lastIceRestartAt: Date?
    /// W-ICERESTARTGATE — single-flight convergence gate (second layer on
    /// top of the 3s debounce; see RestartIceDecisions). Guarded by the
    /// same `restartIceDebounceLock`.
    private var iceRestartGateUntil: Date?
    /// Independent-review fix (nim.ps1 security pass, W-PROACTIVEHANDOFF/
    /// W-RESPONDERRESTART): `restartIce` now has THREE independent call
    /// sites that can race each other (the reactive ICE-failure watchdog,
    /// the new interface-change trigger, and any future caller) — before
    /// this lock, two concurrent invocations could both read
    /// `lastIceRestartAt` as "old enough" before either wrote a fresh
    /// timestamp, defeating the debounce exactly the flapping-interface
    /// case it exists for. Held ONLY for the synchronous
    /// check-then-set below, released BEFORE the `await pc.createOffer`
    /// that follows — same discipline this file already uses for
    /// `answerLock`/`shutdownLock` (see those properties' own kdoc): a
    /// lock spanning an `await` is a bug class this codebase deliberately
    /// avoids, not introduces.
    private let restartIceDebounceLock = NSLock()

    /// The recovery watchdog: armed the moment ICE first enters a bad
    /// state, cancelled the moment it genuinely recovers (`.connected`/
    /// `.completed`) or the call tears down. Mirrors Android's
    /// `iceFailedRecoveryJob`.
    private var iceRecoveryWatchdogTask: Task<Void, Never>?

    /// Latest ICE connection state, written once from the single
    /// `didChangeIceConnectionState` delegate callback — see that
    /// method's kdoc. Read by the watchdog to re-check "still bad?"
    /// without touching WebRTC objects from its own Task.
    private var lastIceConnectionState: RTCIceConnectionState = .new

    // ── IOS-C4b / W-SRTPFALLBACK (2026-08-26) ────────────────────────────

    /// Monotonic ms timestamp the CURRENT bad-ICE streak started, or `nil`
    /// when ICE is not currently bad. Feeds `SrtpFallbackDecisions
    /// .shouldEngageFallback`'s debounce. Reset to `nil` the instant ICE
    /// recovers.
    private var iceBadSinceMs: Int64?
    /// True once `onAudioSrtpFallbackEngage` has fired for the CURRENT
    /// outage and not yet recovered — the "never double-engage" guard
    /// `SrtpFallbackDecisions` checks.
    private var srtpFallbackEngaged: Bool = false
    /// N7 (network-resilience-max, this task) — monotonic ms timestamp the
    /// fallback actually ENGAGED (distinct from `iceBadSinceMs`, which marks
    /// when ICE first went bad — the fallback engages
    /// `SrtpFallbackDecisions.fallbackEngageDebounceMs` later, see
    /// `armSrtpFallbackIfNeeded`). Feeds the `duration_ms=` field on the
    /// `audiosrtp fallback=0 recover=1` line. `nil` when not currently engaged.
    private var srtpFallbackEngagedAtMs: Int64?
    /// Times the owner gave the relay-capture start up and handed the call back to the
    /// native sender during this call (see `audioSrtpFallbackHandedBack`).
    private var srtpFallbackGiveUps: Int = 0
    /// Debounce task for the fallback engage decision. Cancelled on genuine
    /// ICE recovery (mirrors `iceRecoveryWatchdogTask`'s own cancel-on-heal
    /// discipline) so a self-healed blip never fires the engage callback
    /// after the fact.
    private var srtpFallbackTask: Task<Void, Never>?

    // ── W-VIDEOSENDGATE (2026-08-26) ──────────────────────────────────────
    //
    // Same shape as the audio pair above, inverted: audio debounces
    // ENGAGING a second capture path (the risky edge — opening a redundant
    // path). Here the risky edge is the OPPOSITE action — SKIPPING the
    // always-on WS-relay video send — so the debounce guards that instead,
    // and falling back to the relay (the safe direction) stays instant.
    // See `AppState`'s `onOutboundFragment` wiring.

    /// Monotonic ms timestamp the CURRENT good-ICE streak started
    /// (`.connected`/`.completed`), or `nil` when ICE is not currently in a
    /// confirmed-good state. Feeds `isVideoSendConfirmedHealthy`'s debounce.
    /// Reset to `nil` the instant ICE leaves `.connected`/`.completed` —
    /// deliberately ungated, so a caller reading this after a bad-ICE edge
    /// falls back to the WS-relay safety net on the very next frame.
    private var iceGoodSinceMs: Int64?

    /// N7 (network-resilience-max, this task) — monotonic ms timestamp the
    /// CURRENT bad-ICE streak started (`.failed`/`.disconnected`), or `nil`
    /// when ICE is not currently bad. Distinct from `iceBadSinceMs` above:
    /// that one is gated on `peerConnection?.usingNativeAudioSrtp == true`
    /// (only armed for the SRTP-fallback decision) and reset differently;
    /// this one is unconditional, for every call, so the "ICE restart
    /// recovered after Nms" telemetry (`resilience-assessment.md` §4, "Cosa
    /// manca" item 5: "eventi di ICE restart con il tempo di ripristino")
    /// exists for every call, not only a native-SRTP one.
    private var iceBadStateEnteredAtMs: Int64?

    // MARK: - D6 (2026-09-28, TURN-stuck-on-P2P fix, owner-requested) —
    // P2P-probe ICE restart. See `P2pProbeDecisions` for the pure gating
    // logic these fields feed, ported from Android's `P2pProbeGate` /
    // `PeerConnectionHolder.kt`.

    /// Monotonic ms timestamp the selected pair was last (re)classified as
    /// `.relay` by `resolveAndApplyRouteTier`'s dwell commit, or `nil` while
    /// it is not currently relay. Feeds `P2pProbeDecisions.Input
    /// .relayPairSinceMs`; reset to `nil` the moment the pair leaves relay
    /// so a later re-entry starts a fresh 8s window instead of reusing a
    /// stale one — mirrors Android's `relayPairSinceMs` exactly.
    private var relayPairSinceMs: Int64?

    /// True once the peer has sent at least one host/srflx/prflx (i.e.
    /// non-relay) ICE candidate this call. Set once in `handleRemoteIce`;
    /// never cleared mid-call. Mirrors Android's
    /// `peerSentNonRelayCandidateThisCall`.
    private var peerSentNonRelayCandidateThisCall: Bool = false

    /// Monotonic ms timestamp of the most recent ICE DISCONNECTED/FAILED
    /// transition this call, or `nil` if none occurred yet. Unlike
    /// `iceBadStateEnteredAtMs` this is NEVER cleared on recovery — D6 needs
    /// to know how long ago the last rocky patch was, even after ICE has
    /// since reconnected. Mirrors Android's `lastIceBadAtMs`.
    private var lastIceBadAtMs: Int64?

    /// True once this call has attempted its single P2P-probe restart,
    /// regardless of outcome. D6 is single-shot per call.
    private var p2pProbeAttempted: Bool = false

    /// The watcher started on CONNECTED/COMPLETED that evaluates
    /// `P2pProbeDecisions` every `p2pProbePollIntervalSec` until it fires
    /// once. Mirrors Android's `p2pProbeJob`.
    private var p2pProbeTimer: Timer?

    private static let p2pProbePollIntervalSec: TimeInterval = 1.0

    /// How long `launchP2pProbeResultTelemetry` waits after firing the probe
    /// before classifying the outcome. Generous relative to a clean ICE
    /// restart's measured ~7s convergence (see `RestartIceDecisions`'s kdoc).
    private static let p2pProbeResultSettleSec: TimeInterval = 12.0

    private static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// `true` once ICE has connected at least once THIS call. Gates the
    /// recovery watchdog to MID-CALL path death (parity plan Fase E3's
    /// actual target — a handoff after the call is already up) rather
    /// than also taking over INITIAL connection-failure handling, which
    /// has its own existing path (the call never reaches `.connected` at
    /// all, and AppState/CallKit already surface that as a failed call).
    private var hasEverConnectedIce: Bool = false

    /// The most recently APPLIED remote restart-offer SDP — mirrors
    /// Android's `lastAppliedRemoteSdp` duplicate guard at the top of
    /// `handleRemoteOffer`. A retried/duplicated restart-offer resend
    /// (this controller's own park logic, or the peer's) must not be
    /// re-applied.
    private var lastAppliedRemoteRestartSdp: String?
    /// N6 review fix — how many remote restart offers this call has applied
    /// (bumped next to `lastAppliedRemoteRestartSdp`). `restartIce` snapshots
    /// it before its relay refresh await and aborts its own attempt when a
    /// peer-driven restart landed meanwhile, so the refresh window can never
    /// turn one network event into two back-to-back ICE restarts. Guarded
    /// by `restartIceDebounceLock`.
    private var remoteRestartOffersApplied: Int = 0

    /// Fired once per restart ATTEMPT (offer creation kicked off, not
    /// necessarily sent) — AppState uses this to extend the pre-existing
    /// W-ICEGRACE teardown countdown so a live restart round-trip is not
    /// preempted by the short self-heal-only grace that timer was tuned
    /// for. See `AppState.handleIceTermination`'s kdoc for the full
    /// reasoning: without this, iOS's existing 3s ICE-disconnect grace
    /// would `endCall()` the call before any restart offer/answer round
    /// trip (which, across a real handoff, routinely takes several
    /// seconds) could possibly land — making this entire machine
    /// decorative in practice.
    public var onRestartAttemptStarted: (() -> Void)?
    #if os(iOS)
    private var localVideoCapturer: RTCCameraVideoCapturer?
    /// Non-nil when useExternalVideoSource == true. AppState wires
    /// VideoCallPipeline.onCapturedPixelBuffer → push() after
    /// startOutgoingCall / acceptIncomingCall returns.
    public private(set) var webrtcPixelBufferCapturer: WebRTCPixelBufferCapturer?
    #endif

    /// W418 — idempotency guard for `handleRemoteAnswer`. The WS layer
    /// has been observed dispatching `call_answer` twice in rapid
    /// succession (timestamp-identical), spawning two `Task { ... }`
    /// blocks that race into `setRemoteDescription`. Both read the
    /// underlying signaling state as `.haveLocalOffer` BEFORE either
    /// suspends; both call `setRemoteDescription`; the first succeeds
    /// (state → .stable), the second fails with `Code=-1 "wrong state:
    /// stable"` and surfaces as a visible error to the user.
    ///
    /// Fix: a synchronous flag set BEFORE the await suspension closes
    /// the race window — when Task 2 runs the early-return branch, it
    /// has already missed the window where it could have submitted a
    /// duplicate `setRemoteDescription`. NSLock-protected for safety
    /// because the controller is `@unchecked Sendable` (NOT @MainActor).
    private let answerLock = NSLock()
    private var _hasAppliedRemoteAnswer = false
    /// Moves whenever the answer slot changes (an answer applied, or a new offer opening the slot): an offer kept for
    /// a re-send is only still pending while this is unchanged. Guarded by `answerLock`.
    private var _answerSlotGeneration = 0
    private var answerSlotGeneration: Int { answerLock.lock(); defer { answerLock.unlock() }; return _answerSlotGeneration }
    private var hasAppliedRemoteAnswer: Bool {
        get { answerLock.lock(); defer { answerLock.unlock() }; return _hasAppliedRemoteAnswer }
        set { answerLock.lock(); _hasAppliedRemoteAnswer = newValue; _answerSlotGeneration &+= 1; answerLock.unlock() }
    }
    /// Atomic test-and-set: returns `true` if the caller "won" the
    /// race and should proceed; returns `false` if another caller has
    /// already started the apply. Both branches release the lock
    /// before returning.
    private func tryAcquireAnswerSlot() -> Bool {
        answerLock.lock()
        defer { answerLock.unlock() }
        if _hasAppliedRemoteAnswer { return false }
        _hasAppliedRemoteAnswer = true
        _answerSlotGeneration &+= 1
        return true
    }

    /// Bug-C guard (async-construction race — same class of bug already
    /// fixed on Desktop; see `test/calling/callLaunchAndUpgradeGuards.spec.ts`
    /// "Bug C"). Set synchronously as the first line of `closeSynchronously()`
    /// (and therefore also `hangup()` / `sendHangupAndClose()`, which both
    /// funnel through it), so a `startOutgoingCall` / `acceptIncomingCall` /
    /// `acceptUpgradeOfferBuildingPeerConnection` still suspended on
    /// `fetchIceServers()` can detect the teardown on resume and abort
    /// instead of installing an orphaned `RTCPeerConnection` — one that
    /// keeps sending ICE candidates via a `recipientId` nobody ever clears.
    /// NSLock-protected for the same reason as [answerLock]: the controller
    /// is `@unchecked Sendable`, not `@MainActor`.
    private let shutdownLock = NSLock()
    private var _intentionalShutdown = false
    private var intentionalShutdown: Bool {
        get { shutdownLock.lock(); defer { shutdownLock.unlock() }; return _intentionalShutdown }
        set { shutdownLock.lock(); _intentionalShutdown = newValue; shutdownLock.unlock() }
    }

    public init(callingApi: CallingApi, relayProvider: RelayCredentialsProvider? = nil) {
        self.callingApi = callingApi
        self.relayProvider = relayProvider
        // A call starts (this controller is built for one call, incoming or outgoing): the post-call work of the contact-voice
        // check of an earlier call is cancelled and never resumed. Nothing happens while the check is off.
        VoiceCallWiring.callStarting()
    }

    // MARK: - Outgoing

    /// Build the peer connection, generate an SDP offer, and ship via
    /// `CallingApi.sendCallOffer`. Returns once the offer has been sent;
    /// the call is connected later when the peer's answer arrives via
    /// `handleRemoteAnswer(sdp:)`.
    ///
    /// `callerDisplay` (optional) — pure-digits public phone number the
    /// caller wants the callee's CallKit caller-id to show. When nil,
    /// the field is omitted on the wire and the server fills it with the
    /// caller's internal extension. See `LocalCallerIdSettings`.
    /// W462-iOS ghost-call fix: when a `callId` is supplied the WebRTC
    /// offer reuses the SAME server call-session UUID that the PQC path
    /// already registered via `sendCallOfferWithId`. This prevents the
    /// server from creating a second call session and the callee from
    /// receiving a duplicate `call_incoming` that confuses the state
    /// machine. Defaults to nil (mints a fresh UUID) for backwards
    /// compatibility with callers that have no PQC session running.
    public func startOutgoingCall(
        recipientId: String,
        audioOnly: Bool = true,
        callerDisplay: String? = nil,
        callId: String? = nil
    ) async throws {
        guard state == .idle || state == .disconnected else {
            throw ControllerError.wrongState(String(describing: state))
        }
        hasAppliedRemoteAnswer = false   // W418 — fresh call, reset idempotency flag
        intentionalShutdown = false      // Bug-C guard — fresh call, clear any prior teardown latch
        state = .outgoingOffering
        self.recipientId = recipientId
        // W-SILENTPATHDEATH — this device placed the call: the original
        // initiator, fixed for the rest of the call's life.
        isInitiator = true
        armRestartPathMonitor()

        let iceServers = await fetchIceServers()
        // Bug-C guard: a hangup/closeSynchronously racing the fetchIceServers()
        // suspension must not go on to construct a PeerConnection nobody will
        // ever close.
        guard !intentionalShutdown else {
            throw ControllerError.wrongState("intentional-shutdown-raced-setup")
        }
        let (factory, audioProcessingModule) = await QAudionPeerConnectionFactory.shared.sharedFactory()
        let pc = QAudionPeerConnection(
            factory: factory,
            audioProcessingModule: audioProcessingModule,
            iceServers: iceServers,
            iceTransportPolicy: callIceTransportPolicy,
            delegate: self,
            dtlsContext: dtlsContext,
            dtlsPqcRequiredProvider: dtlsPqcRequiredProvider,
            dtlsAnswerPassiveKillSwitchProvider: dtlsAnswerPassiveKillSwitchProvider)
        // WIRE_SPEC §3.8 — no per-call DTLS certificate, no PeerConnection: fail the setup.
        guard pc.peerConnection != nil else {
            throw ControllerError.wrongState("no-dtls-context")
        }
        wireDtlsFailureHook(on: pc)
        reportNativeAudioArm(of: pc)
        // Bug-C guard: same race, closed a moment later — pc was just built
        // synchronously (no further suspension since the check above), but a
        // teardown could still have landed on another thread. Dispose rather
        // than orphan it.
        guard !intentionalShutdown else {
            pc.close()
            throw ControllerError.wrongState("intentional-shutdown-raced-setup")
        }
        peerConnection = pc
        pc.addLocalAudioTrack()
        // W-DCAUDIO — wire inbound DataChannel audio to the app, then create the
        // outbound sealed-audio DataChannel (CALLER side, BEFORE createOffer so
        // the SDP carries the m=application audio section). Voice rides this DC
        // (P2P) with the WS relay as fallback; there is no m=audio SRTP track.
        pc.onAudioDataChannelFrame = { [weak self] data in self?.onAudioDataChannelFrame?(data) }
        // W-DCMUX — wire the state hook BEFORE createAudioDataChannel(), which
        // fires it synchronously on success. Wiring it after would drop the
        // creation event, which is the one that proves the caller even got as
        // far as putting an m=application section in the offer.
        pc.onAudioDataChannelStateChange = { [weak self] st in self?.onAudioDataChannelStateChange?(st) }
        // W-DCWEDGE — the wedge enter/exit line goes out through the same `log` hook
        // as every other numeric-only diagnostic of this controller.
        pc.onAudioDcWedgeChange = { [weak self] line in self?.log?(line) }
        // W-NATIVESRTPDIAG (this task) — native audio FrameCryptor state
        // transitions (sender + receiver), same `log` hook.
        pc.onNativeAudioFrameCryptorStateChange = { [weak self] line in self?.log?(line) }
        // W-CALLERUNMUTELOST (2026-09-27) — same wiring pattern as the
        // cryptor-state line right above, for the new mute-apply diagnostic.
        pc.onNativeSenderMuteApplied = { [weak self] line in self?.log?(line) }
        // Audio wire shape: sender-parameter read-back lines.
        pc.onNativeAudioDiagLine = { [weak self] line in self?.log?(line) }
        pc.createAudioDataChannel()
        if !audioOnly {
            // Add the local camera track before creating the offer so the
            // SDP m=video section is populated. Mirrors Android
            // VideoTrackManager called on the originator path.
            if let videoSource = pc.addLocalVideoTrack() {
                startCameraCapture(for: videoSource)
            }
        }
        let sdp: String = try await withCheckedThrowingContinuation { cont in
            pc.createOffer(audioOnly: audioOnly) { result in
                switch result {
                case .success(let sdp): cont.resume(returning: sdp)
                case .failure(let err): cont.resume(throwing: err)
                }
            }
        }
        // Commit 540b79c0 parity — advertise the local SFrame caps on
        // every outgoing call_offer. Pass hasVideo so the wire envelope
        // sets call_type:"video" and has_video:true for video calls,
        // matching Android WsCodec.kt CallOffer serialization.
        // W462-iOS: if a canonical callId was supplied (from the PQC
        // path), reuse it via sendCallOfferWithId so only ONE server
        // call session is created. Without this, the WebRTC rail minted
        // its own UUID and the callee received two call_incoming events.
        let callHasVideo: Bool = !audioOnly
        if let cid = callId {
            try await callingApi.sendCallOfferWithId(
                callId: cid,
                recipientId: recipientId,
                sdp: sdp,
                // R-4: same sovereign-only strip on the WebRTC-rail offer.
                capabilities: advertisedCapabilitiesFilter(CallCapabilities.localCaps()),
                callerDisplay: callerDisplay,
                hasVideo: callHasVideo
            )
        } else {
            try await callingApi.sendCallOffer(
                recipientId: recipientId,
                sdp: sdp,
                capabilities: advertisedCapabilitiesFilter(CallCapabilities.localCaps()),
                callerDisplay: callerDisplay,
                hasVideo: callHasVideo
            )
        }
        state = .connecting
    }

    /// Apply the remote answer SDP that arrived on `call_answer`.
    /// Idempotent: a duplicate `call_answer` dispatch (observed in
    /// production via the W417 LiveLogStreamer chunks) is silently
    /// swallowed instead of throwing the misleading "wrong state:
    /// stable" error. See `tryAcquireAnswerSlot()` doc above.
    public func handleRemoteAnswer(sdp: String) async throws {
        guard let pc = peerConnection else {
            throw ControllerError.noPeerConnection
        }
        // Synchronous test-and-set BEFORE any await — closes the race
        // window between concurrent Task{} blocks dispatched by a
        // duplicate WS event.
        guard tryAcquireAnswerSlot() else {
            // Another concurrent call already started the apply; this
            // is a duplicate call_answer dispatch. No-op.
            return
        }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                pc.setRemoteAnswer(sdp: sdp) { err in
                    if let err = err { cont.resume(throwing: err) } else { cont.resume() }
                }
            }
        } catch {
            // Apply failed — release the slot so a subsequent retry
            // with valid SDP (different WS event) can succeed.
            hasAppliedRemoteAnswer = false
            throw error
        }
        // W-ICELATEQUEUE — caller side: the peer's candidates raced this
        // answer over the WS; hand the queued ones to ICE now.
        drainPendingRemoteIce()
    }

    // MARK: - Incoming

    public func acceptIncomingCall(callerId: String, offerSdp: String, audioOnly: Bool = true,
                                    peerCapabilities: [String]? = nil) async throws {
        guard state == .idle || state == .disconnected else {
            throw ControllerError.wrongState(String(describing: state))
        }
        hasAppliedRemoteAnswer = false   // W418 — fresh call, reset idempotency flag
        intentionalShutdown = false      // Bug-C guard — fresh call, clear any prior teardown latch
        pendingIceLock.withLock { remoteDescriptionApplied = false }  // W-ICELATEQUEUE
        state = .incomingAnswering
        self.recipientId = callerId
        // W-SILENTPATHDEATH — this device answered: the original
        // responder, fixed for the rest of the call's life.
        isInitiator = false
        armRestartPathMonitor()

        let iceServers = await fetchIceServers()
        // Bug-C guard: see startOutgoingCall's identical check.
        guard !intentionalShutdown else {
            throw ControllerError.wrongState("intentional-shutdown-raced-setup")
        }
        let (factory, audioProcessingModule) = await QAudionPeerConnectionFactory.shared.sharedFactory()
        let pc = QAudionPeerConnection(
            factory: factory,
            audioProcessingModule: audioProcessingModule,
            iceServers: iceServers,
            iceTransportPolicy: callIceTransportPolicy,
            delegate: self,
            dtlsContext: dtlsContext,
            dtlsPqcRequiredProvider: dtlsPqcRequiredProvider,
            dtlsAnswerPassiveKillSwitchProvider: dtlsAnswerPassiveKillSwitchProvider)
        // WIRE_SPEC §3.8 — no per-call DTLS certificate, no PeerConnection: fail the setup.
        guard pc.peerConnection != nil else {
            throw ControllerError.wrongState("no-dtls-context")
        }
        wireDtlsFailureHook(on: pc)
        reportNativeAudioArm(of: pc)
        // Bug-C guard: see startOutgoingCall's identical check.
        guard !intentionalShutdown else {
            pc.close()
            throw ControllerError.wrongState("intentional-shutdown-raced-setup")
        }
        peerConnection = pc
        // IOS-C4b BUGFIX (2026-08-26) — apply the peer's capabilities BEFORE
        // `setRemoteOffer` below, mirroring the caller-side fix already in
        // place at `AppState.handleIncomingWebRtcAnswer` ("Cache them before
        // applying the SDP so the pipeline pick has the right negotiation
        // state"). Root-caused from a real cross-platform call
        // (d7e7ece6..., Android caller -> iOS callee, 2026-08-26): the
        // caller previously applied `acceptPeerCapabilities` only AFTER this
        // whole function returned (AppState.swift, right after the
        // `acceptIncomingCall` await). `setRemoteOffer` is what fires
        // `didAdd rtpReceiver` for the inbound m=audio track, and
        // `QAudionPeerConnection`'s W574d hardening branch reads
        // `peerCallCapabilities` AT THAT EXACT MOMENT to decide whether the
        // inbound SRTP audio track is the real call audio (audioSrtpV1) or
        // must be disabled (`audio.isEnabled = false`, permanently — nothing
        // downstream ever re-enables it). With capabilities applied too
        // late, `peerCallCapabilities` was always nil at that moment, so
        // every incoming call answered by THIS device took the disable
        // branch even when both peers had negotiated audioSrtpV1 —
        // confirmed live: mic capture (TX, driven by the separately-timed
        // `activateNativeAudioSrtp`/`installLiveMediaKeys` path) worked, the
        // peer heard this device fine, but this device heard nothing at all
        // from the peer. Applying capabilities here, before `setRemoteOffer`,
        // closes the same race the caller path already closed.
        pc.acceptPeerCapabilities(peerCapabilities)
        pc.addLocalAudioTrack()
        // W-DCAUDIO — CALLEE side: wire inbound DataChannel audio to the app. The
        // caller created the sealed-audio DataChannel; we receive it via the PC's
        // `didOpen` delegate. No m=audio SRTP track is added.
        pc.onAudioDataChannelFrame = { [weak self] data in self?.onAudioDataChannelFrame?(data) }
        // W-DCMUX — on this side the hook's first firing IS the `didOpen`
        // receipt: it is how the callee proves the channel arrived at all.
        pc.onAudioDataChannelStateChange = { [weak self] st in self?.onAudioDataChannelStateChange?(st) }
        // W-DCWEDGE — the wedge enter/exit line goes out through the same `log` hook
        // as every other numeric-only diagnostic of this controller.
        pc.onAudioDcWedgeChange = { [weak self] line in self?.log?(line) }
        // W-NATIVESRTPDIAG (this task) — native audio FrameCryptor state
        // transitions (sender + receiver), same `log` hook.
        pc.onNativeAudioFrameCryptorStateChange = { [weak self] line in self?.log?(line) }
        // W-CALLERUNMUTELOST (2026-09-27) — same wiring pattern as the
        // cryptor-state line right above, for the new mute-apply diagnostic.
        pc.onNativeSenderMuteApplied = { [weak self] line in self?.log?(line) }
        // Audio wire shape: sender-parameter read-back lines.
        pc.onNativeAudioDiagLine = { [weak self] line in self?.log?(line) }
        if !audioOnly {
            // Add the local camera track before creating the answer so the
            // SDP m=video section is populated. Mirrors Android
            // PeerConnectionHolder.addVideoTrack() called on the responder path.
            if let videoSource = pc.addLocalVideoTrack() {
                startCameraCapture(for: videoSource)
            }
        }
        // 1. Apply remote offer.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteOffer(sdp: offerSdp) { err in
                if let err = err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        // W-ICELATEQUEUE — responder side: the caller's candidates arrived
        // with (or before) the offer and were queued; ICE can take them now.
        drainPendingRemoteIce()
        // 2. Build local answer — mirror the peer's video intent.
        let answerSdp: String = try await withCheckedThrowingContinuation { cont in
            pc.createAnswer(hasVideo: !audioOnly) { result in
                switch result {
                case .success(let sdp): cont.resume(returning: sdp)
                case .failure(let err): cont.resume(throwing: err)
                }
            }
        }
        // 3. Ship answer back. Commit 540b79c0 parity — advertise the
        //    local SFrame caps on every outgoing call_answer. Echo
        //    hasVideo so Android WsCodec.kt knows the callee's camera
        //    state and doesn't mute remote video on its side.
        try await callingApi.sendCallAnswer(
            recipientId: callerId,
            sdp: answerSdp,
            // R-4 (DEFECT 2): strip `vkey-v1` when sovereign-only is on so
            // a sovereign user who ANSWERS also refuses phone-level video.
            capabilities: advertisedCapabilitiesFilter(CallCapabilities.localCaps()),
            hasVideo: !audioOnly
        )
        state = .connecting
    }

    /// W-VIDUP — responder side with NO pre-existing PeerConnection.
    ///
    /// On an iOS↔Android call whose AUDIO runs over the sealed WS relay (not
    /// WebRTC), this controller has no live PC, so [acceptUpgradeOffer] (which
    /// requires `peerConnection`) cannot answer a peer's video-upgrade offer —
    /// the old code returned an empty SDP and the peer rolled the camera back.
    ///
    /// Here we build a FRESH PeerConnection from the peer's upgrade OFFER,
    /// generate the answer, and RETURN it (AppState ships it via
    /// `sendCallUpgradeResponse`, NOT `call_answer`). Because the peer's own PC
    /// never completed ICE/DTLS for the WS-relay call, this is a clean first
    /// offer/answer (externally reviewed): ICE + DTLS establish for the first
    /// time and video flows both ways. Mirrors [acceptIncomingCall] (audio +
    /// video tracks, PQC sealer) but does NOT send a call_answer and does not
    /// guard on `state == .idle` (the controller is freshly built).
    ///
    /// Falls through to [acceptUpgradeOffer] when a PC already exists (a call
    /// that started as video / already negotiated) — that path is a true
    /// renegotiation and must be preserved.
    public func acceptUpgradeOfferBuildingPeerConnection(
        callerId: String,
        remoteSdp: String,
        peerCapabilities: [String]?
    ) async throws -> String {
        if peerConnection != nil {
            if peerCapabilities != nil { acceptPeerCapabilities(peerCapabilities) }
            return try await acceptUpgradeOffer(remoteSdp: remoteSdp)
        }
        hasAppliedRemoteAnswer = false
        intentionalShutdown = false      // Bug-C guard — fresh build, clear any prior teardown latch
        self.recipientId = callerId
        let iceServers = await fetchIceServers()
        // Bug-C guard: this path builds a PC with NO `state == .idle` gate
        // (see the kdoc above), so it needs the check most — see
        // startOutgoingCall's identical check.
        guard !intentionalShutdown else {
            throw ControllerError.wrongState("intentional-shutdown-raced-setup")
        }
        let (factory, audioProcessingModule) = await QAudionPeerConnectionFactory.shared.sharedFactory()
        let pc = QAudionPeerConnection(
            factory: factory,
            audioProcessingModule: audioProcessingModule,
            iceServers: iceServers,
            iceTransportPolicy: callIceTransportPolicy,
            delegate: self,
            dtlsContext: dtlsContext,
            dtlsPqcRequiredProvider: dtlsPqcRequiredProvider,
            dtlsAnswerPassiveKillSwitchProvider: dtlsAnswerPassiveKillSwitchProvider)
        // WIRE_SPEC §3.8 — no per-call DTLS certificate, no PeerConnection: fail the setup.
        guard pc.peerConnection != nil else {
            throw ControllerError.wrongState("no-dtls-context")
        }
        wireDtlsFailureHook(on: pc)
        reportNativeAudioArm(of: pc)
        // Bug-C guard: see startOutgoingCall's identical check.
        guard !intentionalShutdown else {
            pc.close()
            throw ControllerError.wrongState("intentional-shutdown-raced-setup")
        }
        peerConnection = pc
        pc.addLocalAudioTrack()
        pc.onAudioDataChannelFrame = { [weak self] data in self?.onAudioDataChannelFrame?(data) }
        // W-DCMUX — video-upgrade responder PC. Audio on this call shape is
        // pinned to the WS relay by AppState (`audioPinnedToWsRelay`), so this
        // hook is expected to stay quiet; that silence is itself the evidence
        // that distinguishes Phase 0 outcome (c) from (a).
        pc.onAudioDataChannelStateChange = { [weak self] st in self?.onAudioDataChannelStateChange?(st) }
        // W-DCWEDGE — the wedge enter/exit line goes out through the same `log` hook
        // as every other numeric-only diagnostic of this controller.
        pc.onAudioDcWedgeChange = { [weak self] line in self?.log?(line) }
        // W-NATIVESRTPDIAG (this task) — native audio FrameCryptor state
        // transitions (sender + receiver), same `log` hook.
        pc.onNativeAudioFrameCryptorStateChange = { [weak self] line in self?.log?(line) }
        // W-CALLERUNMUTELOST (2026-09-27) — same wiring pattern as the
        // cryptor-state line right above, for the new mute-apply diagnostic.
        pc.onNativeSenderMuteApplied = { [weak self] line in self?.log?(line) }
        // Audio wire shape: sender-parameter read-back lines.
        pc.onNativeAudioDiagLine = { [weak self] line in self?.log?(line) }
        // Video track BEFORE createAnswer so the answer's m=video is sendrecv
        // with a real encoder-bound codec (avoids codec=null / purple video).
        if let videoSource = pc.addLocalVideoTrack() {
            startCameraCapture(for: videoSource)
        }
        // 1. Apply the peer's upgrade offer.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteOffer(sdp: remoteSdp) { err in
                if let err = err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        // W-ICELATEQUEUE — fresh upgrade PC: drain candidates queued while
        // it was being built.
        drainPendingRemoteIce()
        // W-UPGRADEICEWATCHDOG-ANCHOR — remote description is applied; ICE
        // can genuinely start now. Fire before any further await (createAnswer
        // etc.) so a caller-armed give-up watchdog gets the full budget.
        onRemoteDescriptionApplied?()
        // 2. Build the local answer (mirror the peer's video intent).
        let answerSdp: String = try await withCheckedThrowingContinuation { cont in
            pc.createAnswer(hasVideo: true) { result in
                switch result {
                case .success(let s): cont.resume(returning: s)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        // 3. Apply the peer caps NOW — AFTER the PC exists (caps live on the
        //    QAudionPeerConnection). This makes peerNegotiated() non-nil so
        //    ensureVideoSealer (called inside acceptPeerCapabilities) creates and
        //    KEYS the native video FrameCryptor with the round's frame keys. Applying caps before
        //    the PC was built silently dropped them → cryptor never keyed →
        //    discardFrameWhenCryptorNotReady drops every frame → black video.
        acceptPeerCapabilities(peerCapabilities)
        // W-ORPHANSENDER (2026-07-28) — this fresh PC has ZERO transceivers
        // when addLocalVideoTrack() (above, before setRemoteOffer) adds the
        // camera track: WebRTC creates one to hold it. setRemoteOffer then
        // negotiates Android's own m=video section against that same
        // brand-new transceiver in the common case — but when it doesn't
        // (an ambiguous/unmatched pairing), WebRTC ends up with the camera's
        // track sitting on a transceiver that never gets associated (no mid,
        // never answered), while a SEPARATE transceiver carries the real,
        // negotiated m=video Android actually receives an answer for — with
        // no track attached. The answer SDP still looks correct (every
        // offered m-line must be answered) and ICE/DTLS connect fine, so the
        // peer sees a fully "healthy" call that simply never gets any video:
        // acceptPeerCapabilities -> ensureVideoSealer just kept the cryptor
        // on `videoSender`, captured from addLocalVideoTrack() BEFORE this
        // negotiation ran — the wrong, orphaned sender either way.
        // Live-reproduced 2026-07-28 (call ef6307dd...): the camera pipeline
        // pushed 12,000+ real frames into the RTCVideoSource the whole call
        // (confirmed via W-CAPTUREDIAG), delegate always set, yet the peer's
        // rx-arrived counter stayed at literal 0 throughout.
        // rebindVideoSenderCryptorPostNegotiation() re-queries pc.senders
        // NOW — after setRemoteOffer + createAnswer have both completed, so
        // the transceiver is guaranteed associated — updates `videoSender`
        // to whichever sender is CURRENTLY carrying a video track, and
        // rebinds the cryptor onto it. Exact same pair of calls
        // applyUpgradeAnswer already runs after setRemoteAnswer for the
        // INITIATOR side of a video upgrade (BUG2 fix, 2026-07-11) — this
        // fresh-PC-build RESPONDER path never got the equivalent call.
        // rebindVideoReceiverCryptorPostNegotiation() alongside it for the
        // same reason on the receive side, mirroring applyUpgradeAnswer's
        // pairing of the two calls.
        _ = pc.rebindVideoReceiverCryptorPostNegotiation()
        _ = pc.rebindVideoSenderCryptorPostNegotiation()
        // WIRE_SPEC §8.7 (SHOULD) — upgradee path (fresh-PC build):
        // same TX-hold as acceptUpgradeOffer above.
        beginVideoTxHold()
        state = .connecting
        return answerSdp
    }

    // MARK: - W536 — mid-call audio↔video upgrade

    /// Idempotency flag for upgradeToVideo. Set BEFORE the awaits on
    /// addLocalVideoTrack / createOffer so a concurrent
    /// acceptUpgradeOffer (peer-initiated upgrade racing with our
    /// own button press) cannot double-add the video track. Cleared
    /// on applyUpgradeAnswer success or any failure path.
    private var videoUpgradeInProgress: Bool = false

    /// W536 — initiator side. Add a local video track to the live
    /// peer connection, generate a fresh SDP offer that contains the
    /// new m=video section, and return the SDP for AppState to ship
    /// via `CallingApi.sendCallUpgradeRequest`. AppState awaits the
    /// peer's response then calls `applyUpgradeAnswer(sdp:)`.
    ///
    /// Mirrors qaudion-desktop PeerConnectionManager.upgradeToVideo
    /// at the same wire boundary, so iOS↔desktop↔Android upgrades
    /// interoperate.
    ///
    /// Throws:
    /// - `.noPeerConnection` if the call has no live PC.
    /// - `.alreadyHasVideo` if the PC already carries video (either
    ///   the call started with video=true, or the peer raced us).
    /// - `.videoAddFailed` if addLocalVideoTrack returned nil.
    /// - Any underlying WebRTC error from createOffer /
    ///   setLocalDescription.
    public func upgradeToVideo() async throws -> String {
        guard let pc = peerConnection else {
            throw ControllerError.noPeerConnection
        }
        if pc.hasLocalVideoTrack() || videoUpgradeInProgress {
            throw ControllerError.alreadyHasVideo
        }
        videoUpgradeInProgress = true

        // Adding the track BEFORE createOffer is what gets the
        // m=video section into the SDP. RTCPeerConnection's offer
        // generation enumerates current transceivers — order matters.
        // W-SCREENPROFILE — `isScreenSharing` is set by AppState's
        // `startScreenShare()` BEFORE this call (mirroring
        // `useExternalVideoSource` just above it there) so a freshly
        // created source is flagged screencast; see addLocalVideoTrack's
        // kdoc for why this alone doesn't cover every case.
        let source: RTCVideoSource? = pc.addLocalVideoTrack(isScreencast: isScreenSharing)
        guard let videoSource = source else {
            videoUpgradeInProgress = false
            throw ControllerError.videoAddFailed
        }
        // startCameraCapture branches on useExternalVideoSource:
        // - true  → creates WebRTCPixelBufferCapturer, AppState will
        //           re-wire VideoCallPipeline.onCapturedPixelBuffer.
        // - false → opens the front camera via RTCCameraVideoCapturer.
        startCameraCapture(for: videoSource)

        // W-VIDTELGAP (2026-07-20, call 40f6d641) — a mid-call upgrade adds
        // m=video to an ALREADY-negotiated PeerConnection (audio was live
        // long before the user tapped video). `startVideoStatsTelemetry()`
        // was previously reachable ONLY from `didChangeIceConnectionState`'s
        // `.connected`/`.completed` cases — but ICE reached `.connected`
        // during the ORIGINAL audio handshake and, since neither this
        // method nor `acceptUpgradeOffer` requests an ICE restart, never
        // transitions through `.connected` again for this renegotiation.
        // Net effect: iOS silently emits ZERO `video.stats` telemetry for
        // the rest of the call — the tuning card shows the peer's leg with
        // real (if sentinel) values while iOS's leg is entirely absent
        // ("! video tx: ios blind"), which reads as "iOS never touched the
        // camera" even when it did. Starting the poll here (idempotent —
        // guarded by `videoStatsTimer == nil`) makes telemetry track
        // "a local video track now exists" instead of "ICE just connected",
        // which is the condition that actually matters and is still true
        // on call start (ICE connects once, this call remains a no-op
        // there since the ICE-connected path already started it).
        startVideoStatsTelemetry()

        // SENDER-CRYPTOR MID-CALL-UPGRADE FIX (2026-07-10) — root cause of
        // Desktop receiving 100% garbage/plaintext H265 from an iOS CALLER
        // (this initiator/offerer path) that started AUDIO-ONLY then
        // upgraded (device-confirmed via per-SSRC rxdiag: a single ssrc,
        // ZERO successful FrameCryptor opens for the whole call, trailer
        // bytes not our wire format at all = literal plaintext, not a
        // parse bug).
        //
        // Exact same bug class as `acceptUpgradeOffer`'s (line ~1007) and
        // `acceptUpgradeOfferBuildingPeerConnection`'s callee-side fixes —
        // just never applied HERE, the offerer/initiator path. On an
        // audio-only call, `ensureVideoSealerInternal()` runs (idempotent/
        // latched) the moment peer caps + PQC key are ready — i.e. at call
        // setup, before ANY video track exists — so `attachVideoSenderCryptor()`
        // sees `videoSender == nil`, returns false, and (being latched to
        // `.native`) never re-runs its install branch again. `addLocalVideoTrack()`
        // above creates the sender for the FIRST time in THIS call, but
        // nothing re-attaches the already-latched cryptor to it, so
        // libwebrtc's Insertable-Streams sender transform is never
        // installed and every outbound frame goes out unencrypted.
        // `ensureVideoSealerInternal()` re-run while `videoSealer == .native`
        // takes its top "rekey" branch, which unconditionally re-calls
        // `setKey` + `attachVideoSenderCryptor()` — the same call used by
        // the two already-fixed callee paths. A call-from-the-start video
        // call is unaffected (its sender already existed when
        // ensureVideoSealerInternal first ran, so this is a no-op there).
        _ = ensureVideoSealerInternal()

        // Reset the answer-applied flag so the upgrade response isn't
        // mistaken for a duplicate call_answer (the original audio-
        // call answer already set hasAppliedRemoteAnswer=true).
        hasAppliedRemoteAnswer = false

        do {
            let sdp: String = try await withCheckedThrowingContinuation { cont in
                pc.createOffer(audioOnly: false) { result in
                    switch result {
                    case .success(let s): cont.resume(returning: s)
                    case .failure(let e): cont.resume(throwing: e)
                    }
                }
            }
            return sdp
        } catch {
            videoUpgradeInProgress = false
            throw error
        }
    }

    /// W536 — initiator side. Apply the SDP answer the peer shipped
    /// in `call_upgrade_response`. Idempotent: a duplicate response
    /// from the relay is silently swallowed via the
    /// `tryAcquireAnswerSlot()` gate.
    public func applyUpgradeAnswer(sdp: String) async throws {
        guard let pc = peerConnection else {
            throw ControllerError.noPeerConnection
        }
        guard tryAcquireAnswerSlot() else {
            // Duplicate call_upgrade_response. No-op.
            return
        }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                pc.setRemoteAnswer(sdp: sdp) { err in
                    if let err = err { cont.resume(throwing: err) } else { cont.resume() }
                }
            }
            videoUpgradeInProgress = false
            // W-CRYPTORQUEUE (2026-09-27 follow-up) — this call runs on
            // MainActor (see AppState's `Task { @MainActor ... } { try
            // await controller.applyUpgradeAnswer(...) }`). Both rebinds
            // below reconstruct a native RTCFrameCryptor via
            // attachReceiver/attachSender (NativeVideoFrameCryptor.
            // rebindReceiver/rebindSender), whose RTCFrameCryptor(...) init
            // marshals onto the WebRTC signalling thread and blocks the
            // CALLING thread on the same untimed Event::Wait documented on
            // `cryptorAttachQueue` above — the queue that install/retry/
            // rekey already moved off MainActor/the signalling thread for
            // exactly this reason. Running these two synchronously here left
            // MainActor exposed to that same marshal wait whenever the
            // signalling thread is busy (concurrent SetRemoteDescription, an
            // ICE-restart burst) — no lock-order inversion (attachSender/
            // attachReceiver already release `lock` before the native init,
            // see their own docs), so not the 0x8BADF00D deadlock, but the
            // same class of MainActor stall. Hopping onto `cryptorAttachQueue`
            // closes that gap the same way; `beginVideoTxHold()` below
            // already mutes the local video track synchronously and only
            // releases it on the peer's call_media_ready or a 2s timeout, so
            // deferring these rebinds by one queue hop does not risk sending
            // a frame through a not-yet-rebound cryptor.
            cryptorAttachQueue.async { [weak self] in
                guard let self, self.peerConnection === pc else { return }
                // OFFERER-UPGRADE DECODE FIX (2026-07-05) — this is the ONLY
                // flow where our video transceiver was created by a LOCAL
                // addTrack on a second-round offer; the receiver cryptor
                // attached at didAdd-time binds before the receiver's RTP
                // channel is live and inbound video then reaches the decoder
                // STILL ENCRYPTED (framesDecoded pinned at 0 forever — the
                // black-screen bug). Re-create it now, against the receiver as
                // it exists AFTER the answer associated the transceiver. See
                // QAudionPeerConnection.rebindVideoReceiverCryptorPostNegotiation.
                _ = pc.rebindVideoReceiverCryptorPostNegotiation()
                // BUG2 fix (2026-07-11) — SENDER half of the exact same
                // pre-negotiation-attach-timing bug. upgradeToVideo()'s
                // attachVideoSenderCryptor() call ran right after
                // addLocalVideoTrack(), before this answer ever came back —
                // rebind it now against the sender as it exists post-
                // negotiation, mirroring the receiver rebind above. See
                // QAudionPeerConnection.rebindVideoSenderCryptorPostNegotiation.
                _ = pc.rebindVideoSenderCryptorPostNegotiation()
            }
            // WIRE_SPEC §8.7 (SHOULD) — upgrader path: we start sending
            // video now that the answer is applied. Hold TX until the
            // peer's call_media_ready (or 2s), then enable + force IDR.
            beginVideoTxHold()
        } catch {
            videoUpgradeInProgress = false
            throw error
        }
    }

    /// W536 — initiator side, decline/timeout rollback. Undo everything
    /// `upgradeToVideo()` did so the call cleanly returns to audio-only and
    /// a LATER upgrade (ours or the peer's) starts from a clean slate.
    ///
    /// Without this, a single decline (or 30s response timeout) poisoned the
    /// call permanently: `videoUpgradeInProgress` stayed latched and the
    /// local video track stayed attached (so our retries threw
    /// `.alreadyHasVideo` and sent nothing), and the PC stayed parked in
    /// `have-local-offer` (so the PEER's next upgrade offer failed
    /// setRemoteOffer wrong-state and got auto-declined) — upgrades dead in
    /// both directions for the rest of the call.
    ///
    /// Steps mirror Android CallController's decline path: stop camera,
    /// remove the upgrade's video track, JSEP-rollback the pending offer,
    /// re-latch the answer slot (the ORIGINAL audio answer had been applied;
    /// `upgradeToVideo` cleared the slot for the upgrade answer, so a stray
    /// late `call_upgrade_response` must be swallowed as a duplicate again).
    /// Safe no-op when no upgrade is in flight.
    /// 2026-07-04 fix — responder-side counterpart of `cancelVideoUpgrade()`.
    /// When `acceptUpgradeOffer(remoteSdp:)` fails (a live-call renegotiation
    /// on this ALREADY-EXISTING controller, as opposed to the on-demand PC
    /// built by `makeUpgradeResponderController`), the shared PeerConnection
    /// can be left parked in `have-local-offer` — see
    /// `QAudionPeerConnection.rollbackLocalOffer`'s kdoc for the exact
    /// mechanism (libwebrtc's "Called in wrong state" on the next
    /// `setRemoteOffer`). Unlike `cancelVideoUpgrade()`, this does NOT gate
    /// on `videoUpgradeInProgress` (that flag is caller-side-only — a pure
    /// responder failure never sets it, which made calling
    /// `cancelVideoUpgrade()` here a no-op) and does NOT touch camera
    /// capture / TX-hold / `videoUpgradeInProgress` — those belong to a
    /// LOCAL upgrade attempt, not this device's incoming-offer failure.
    /// `rollbackLocalOffer` is self-guarding (no-op unless
    /// signalingState == .haveLocalOffer), so this is safe to call
    /// unconditionally and never touches a healthy PC or the live audio leg.
    public func recoverPeerConnectionAfterFailedIncomingUpgrade() async {
        guard let pc = peerConnection else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            pc.rollbackLocalOffer { _ in cont.resume() }
        }
    }

    public func cancelVideoUpgrade() async {
        guard videoUpgradeInProgress else { return }
        stopCameraCapture()
        if let pc = peerConnection {
            pc.removeLocalVideoTrack()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                pc.rollbackLocalOffer { _ in cont.resume() }
            }
        }
        hasAppliedRemoteAnswer = true
        videoUpgradeInProgress = false
        // §8.7 TX-hold — a hold can only be armed AFTER a successful
        // answer, so none should exist here; clear defensively so a
        // rolled-back upgrade can't leave the track latched disabled.
        clearVideoTxHold()
        print("[WebRTC] video upgrade cancelled — rolled back to audio-only stable state")
    }

    /// WIRE_SPEC §8.3 — glare, polite side ONLY. Roll back OUR pending
    /// upgrade OFFER's JSEP state so the peer's colliding offer can be
    /// applied right after — but, unlike `cancelVideoUpgrade()`, do NOT stop
    /// the camera or remove the local video track.
    ///
    /// Device-confirmed (call acd516b8, 2026-07-28, camera confirmed ON):
    /// `AppState.handleGlareCollision`'s polite branch called
    /// `cancelVideoUpgrade()` before accepting the peer's offer, on the
    /// assumption (its own comment: "accepting the peer's upgrade means
    /// bidirectional video anyway") that our camera/track would survive.
    /// `cancelVideoUpgrade()` calls `removeLocalVideoTrack()`, which calls
    /// `pc.removeTrack(sender)` — a JSEP-level operation, not just clearing
    /// `.track`, that marks the transceiver for a sendrecv→recvonly downgrade
    /// on the NEXT negotiation. The immediately-following
    /// `acceptUpgradeOffer()` → `addLocalVideoTrack()` only does
    /// `existing.sender.track = track` (a soft reattach) on that SAME
    /// transceiver, which cannot undo `removeTrack()`'s effect — so our own
    /// answer to the peer's upgrade came back `recvonly` despite the camera
    /// being on and a track being set. Skipping the camera-stop/track-remove
    /// here makes the existing comment's assumption actually hold.
    public func rollbackLocalVideoOfferForGlare() async {
        guard videoUpgradeInProgress else { return }
        if let pc = peerConnection {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                pc.rollbackLocalOffer { _ in cont.resume() }
            }
        }
        hasAppliedRemoteAnswer = true
        videoUpgradeInProgress = false
        clearVideoTxHold()
        print("[WebRTC] video upgrade offer rolled back for glare — camera/track kept for peer accept")
    }

    // MARK: - WIRE_SPEC §8.7 — sender-side IDR forcing + TX-hold

    /// §8.7 TX-hold state. `true` while the LOCAL video track is held
    /// disabled waiting for the peer's `call_media_ready` (or the 2s
    /// timeout). NSLock-protected because the controller is
    /// `@unchecked Sendable` (upgrade methods resume on arbitrary
    /// executors; the release can come from the WS handler hop).
    private let txHoldLock = NSLock()
    private var _videoTxHoldArmed = false
    private var _videoTxHoldTimeoutTask: Task<Void, Never>?
    /// §8.7 — true once the peer's `call_media_ready` has been seen this
    /// call. `call_media_ready` is sent once per (callId, mid) and will
    /// NOT be re-sent on a re-upgrade of the same mid, so arming a fresh
    /// TX-hold after it arrived would ALWAYS run into the 2s timeout
    /// (2s of pointless black on every camera off→on). Mirrors Android
    /// CallController's `peerMediaReadySeen` skip in `armVideoTxHold`.
    /// Reset in `closeSynchronously()` for the next call.
    private var _peerMediaReadySeen = false

    /// WIRE_SPEC §8.7 (INT-4a) — force an IDR on the next WebRTC-rail
    /// `encode()`: sets the process-wide force-next flag consumed by the
    /// `KeyframeForcingVideoEncoder` wrapper that
    /// `HevcPreferredVideoEncoderFactory` installs around every encoder.
    /// Harmless no-op when no video encoder is live (flag is consumed by
    /// the next encoder that starts). Callable from any thread.
    public func forceWebRtcKeyframe() {
        VideoKeyframeController.shared.requestKeyFrame()
    }

    /// VIDEODIAG (§8.7 self-heal watchdog) — read-only diagnostic: is the
    /// RECEIVER-side native video cryptor BOTH attached and keyed right
    /// now? Mirrors the `notifyInboundVideoReadyIfNeeded` readiness pair
    /// so the watchdog's stall log can pinpoint "frames arrive but the
    /// cryptor can't open them" vs a renderer problem. Callable from any
    /// thread (reads only).
    public var inboundVideoCryptorReady: Bool {
        guard let pc = peerConnection,
              let cryptor = pc.nativeVideoCryptor else { return false }
        return cryptor.keyIsSet && cryptor.receiverIsAttached
    }

    /// WIRE_SPEC §8.7 (SHOULD) — hold LOCAL video TX at upgrade time:
    /// disable the local video track until EITHER the peer's
    /// `call_media_ready` arrives (`releaseVideoTxHold`) OR a 2s timeout
    /// elapses. Never blocks: the timeout path degrades to today's
    /// behavior (signal-not-kill). One-shot per upgrade — re-arming
    /// replaces any previous hold. No-op without a local video track.
    func beginVideoTxHold() {
        guard let pc = peerConnection, pc.hasLocalVideoTrack() else { return }
        txHoldLock.lock()
        // §8.7 skip (Android armVideoTxHold parity): the peer's receiver
        // was already proven ready this call — media_ready is once per
        // (callId, mid), so a fresh hold could only end by timeout.
        if _peerMediaReadySeen {
            txHoldLock.unlock()
            print("[WebRTC] §8.7 TX-hold skipped — peer call_media_ready already seen this call")
            return
        }
        _videoTxHoldArmed = true
        _videoTxHoldTimeoutTask?.cancel()
        // Mute INSIDE the lock — otherwise an early release (peer's
        // call_media_ready racing the arm) could unmute BEFORE this
        // mute lands, latching the track disabled until endCall.
        pc.setVideoMuted(true)
        _videoTxHoldTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.releaseVideoTxHold(reason: "2s timeout")
        }
        txHoldLock.unlock()
        print("[WebRTC] §8.7 TX-hold armed — local video held until peer call_media_ready (max 2s)")
    }

    /// §8.7 — record that the peer's `call_media_ready` was seen this
    /// call, so any LATER TX-hold arm (re-upgrade / camera off→on on the
    /// same mid) is skipped instead of dying on the 2s timeout. Called by
    /// AppState's `handleInboundKeyframeSignal` alongside
    /// `releaseVideoTxHold` (kept separate: the timeout release must NOT
    /// set this). Callable from any thread.
    public func notePeerMediaReadySeen() {
        txHoldLock.lock()
        _peerMediaReadySeen = true
        txHoldLock.unlock()
    }

    /// Release the §8.7 TX-hold: enable the local video track and force
    /// one keyframe so the (now-ready) peer decoder bootstraps from a
    /// clean IDR. Idempotent — the first caller (peer readiness or
    /// timeout) wins, later calls are no-ops. Callable from any thread.
    public func releaseVideoTxHold(reason: String) {
        txHoldLock.lock()
        let wasArmed = _videoTxHoldArmed
        _videoTxHoldArmed = false
        _videoTxHoldTimeoutTask?.cancel()
        _videoTxHoldTimeoutTask = nil
        // Unmute inside the lock, symmetric with beginVideoTxHold's mute
        // (see the race note there).
        if wasArmed { peerConnection?.setVideoMuted(false) }
        txHoldLock.unlock()
        guard wasArmed else { return }
        forceWebRtcKeyframe()
        print("[WebRTC] §8.7 TX-hold released (\(reason)) — video track enabled + IDR forced")
    }

    /// Drop TX-hold state WITHOUT touching the track (teardown paths —
    /// the PC is going away or the upgrade was rolled back).
    private func clearVideoTxHold() {
        txHoldLock.lock()
        _videoTxHoldArmed = false
        _videoTxHoldTimeoutTask?.cancel()
        _videoTxHoldTimeoutTask = nil
        txHoldLock.unlock()
    }

    /// W536 — responder side. Accept a `call_upgrade_request`: add a
    /// local video track if not already present, apply the remote
    /// offer, generate the local answer, and return the answer SDP.
    /// AppState ships the answer via
    /// `CallingApi.sendCallUpgradeResponse(accepted: true)`.
    public func acceptUpgradeOffer(remoteSdp: String) async throws -> String {
        guard let pc = peerConnection else {
            throw ControllerError.noPeerConnection
        }
        if !pc.hasLocalVideoTrack() {
            if let source = pc.addLocalVideoTrack() {
                startCameraCapture(for: source)
            }
        }
        // Re-run the sealer pick now that a local video track exists.
        // The audio-only call already ran ensureVideoSealerInternal via
        // acceptPeerCapabilities (CallCapabilities.swift advertises
        // sframe-v1 on every call, video or not) — that attempt silently
        // failed to attach the sender cryptor because videoSender was
        // still nil. Without this call, the peer-initiated (Android→iOS)
        // upgrade path never retries the attach: iOS ships UNSEALED video
        // RTP, and the peer's discardFrameWhenCryptorNotReady receiver
        // drops every frame — bytes/packets arrive, framesDecoded stays 0
        // (purple screen). Mirrors the same fix already applied to the
        // fresh-PC-build upgrade path below (see the W536 comment there)
        // and to acceptPeerCapabilities.
        _ = ensureVideoSealerInternal()
        // 1. Remote offer (with new m=video section).
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteOffer(sdp: remoteSdp) { err in
                if let err = err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        // 2. Local answer.
        let answerSdp: String = try await withCheckedThrowingContinuation { cont in
            pc.createAnswer(hasVideo: true) { result in
                switch result {
                case .success(let s): cont.resume(returning: s)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        // WIRE_SPEC §8.7 (SHOULD) — upgradee path: our answer is built,
        // video TX starts once it ships. Hold TX until the peer's
        // call_media_ready (or 2s), then enable + force IDR.
        beginVideoTxHold()
        // W-VIDTELGAP (2026-07-20, call 40f6d641) — same gap as
        // `upgradeToVideo()` above, responder side: this renegotiation
        // reuses the ALREADY-connected PC from the audio phase, so
        // `didChangeIceConnectionState` will not fire `.connected`/
        // `.completed` again and `startVideoStatsTelemetry()` would
        // otherwise never run for a peer-initiated mid-call upgrade.
        // Idempotent (guarded by `videoStatsTimer == nil`).
        startVideoStatsTelemetry()
        return answerSdp
    }

    // MARK: - ICE

    // W-ICELATEQUEUE (2026-08-30) — remote candidates that arrive before
    // this controller's peer connection exists AND has its remote
    // description applied. Two silent drops used to stack here: AppState's
    // W-ICEQUEUE flush runs the moment the controller is BUILT — before
    // `acceptIncomingCall`/`startOutgoingCall` has even created the
    // RTCPeerConnection — so `peerConnection?.` swallowed the whole batch;
    // and even with a PC, `pc.add(candidate)` before setRemoteDescription
    // fails with an error the completion discarded. Measured live (call
    // 19638b21, 2026-08-30): "ice candidate flush n=7" on the iOS leg,
    // then ZERO connectivity checks ever sent — on a LAN the peer's
    // direct pings still rescued the pair via triggered checks, which is
    // why same-WiFi calls connected all day while EVERY cross-network
    // call sat in CHECKING forever (no outbound ping ⇒ no NAT hole toward
    // srflx, no TURN permission toward the peer's relay — both paths need
    // OUR first packet). Android buffers and pumps candidates after open;
    // this queue is that same discipline.
    private let pendingIceLock = NSLock()
    private var pendingRemoteIceQueue: [(sdp: String, mid: String?, mline: Int32)] = []
    private var remoteDescriptionApplied = false

    public func handleRemoteIce(candidate: String, sdpMid: String?, sdpMLineIndex: Int32) {
        // D6 — the peer proved it can offer a non-relay path; `P2pProbeDecisions`
        // refuses to fire without this, since a relay-only peer can never pair
        // directly no matter how many times we probe. Same substring check as
        // Android's `peerSentNonRelayCandidateThisCall` counterpart.
        if !peerSentNonRelayCandidateThisCall,
           candidate.contains(" typ host") || candidate.contains(" typ srflx") || candidate.contains(" typ prflx") {
            peerSentNonRelayCandidateThisCall = true
        }
        let queued: Int? = pendingIceLock.withLock {
            guard peerConnection != nil, remoteDescriptionApplied else {
                pendingRemoteIceQueue.append((candidate, sdpMid, sdpMLineIndex))
                return pendingRemoteIceQueue.count
            }
            return nil
        }
        if let n = queued {
            log?("ice queued_pc=1 n=\(n)")
            return
        }
        peerConnection?.addRemoteIce(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)
    }

    /// W-ICELATEQUEUE — mark the remote description applied and hand every
    /// queued candidate to the ICE agent. Called from the three SRD
    /// success sites (incoming offer, caller answer, restart offer).
    private func drainPendingRemoteIce() {
        let toApply: [(sdp: String, mid: String?, mline: Int32)] = pendingIceLock.withLock {
            remoteDescriptionApplied = true
            let q = pendingRemoteIceQueue
            pendingRemoteIceQueue.removeAll()
            return q
        }
        guard !toApply.isEmpty else { return }
        log?("ice drain n=\(toApply.count)")
        for c in toApply {
            peerConnection?.addRemoteIce(candidate: c.sdp, sdpMid: c.mid, sdpMLineIndex: c.mline)
        }
    }

    /// W-ICEBATCH (2026-08-25) — batch-form candidate removal (`removed:
    /// true` entry in a `candidates` array): the peer withdrew this
    /// candidate, prune it from the ICE agent immediately.
    public func handleRemoteIceRemoval(candidate: String, sdpMid: String?, sdpMLineIndex: Int32) {
        peerConnection?.removeRemoteIce(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)
    }

    // MARK: - Mute / hangup

    public func setMicrophoneMuted(_ muted: Bool) {
        peerConnection?.setMicrophoneMuted(muted)
    }

    public func hangup() async {
        if let rid = recipientId {
            do {
                try await callingApi.sendHangup(recipientId: rid)
            } catch {
                // W-SIGSWALLOW — a failed send is logged, not swallowed.
                // Delivery is parked inside the impl; this only surfaces it.
                print("[WebRtcCallController] sigsend fail kind=call_hangup site=hangup err=\(error)")
            }
        }
        closeSynchronously()
    }

    /// H-6 — synchronous teardown of the local media stack. Closes the
    /// RTCPeerConnection and clears per-call state WITHOUT the async
    /// `sendHangup` network round-trip. Idempotent: a second call is a
    /// no-op once `peerConnection` is already nil. AppState.endCall()
    /// calls this directly (before dropping its controller reference)
    /// so a double endCall can't leak the RTCPeerConnection while a
    /// fire-and-forget `hangup()` Task is still in flight.
    public func closeSynchronously() {
        // Bug-C guard — set BEFORE the early-return so it fires even when
        // this teardown races a start method that hasn't assigned
        // `peerConnection` yet (the exact gap the early-return used to miss).
        intentionalShutdown = true
        voiceEndCall()
        // W-SILENTPATHDEATH — stop the call-scoped path monitor and the
        // recovery watchdog/park unconditionally, even on the early-return
        // below: `armRestartPathMonitor()` can have started them during a
        // `startOutgoingCall`/`acceptIncomingCall` that then failed before
        // `peerConnection` was ever assigned (Bug-C guard race), same class
        // of leak this early-return already exists to close for other
        // per-call resources.
        restartPathMonitor?.cancel()
        restartPathMonitor = nil
        CallFastSwitchGate.shared.set(false)
        cancelFastSwitchTiming()
        iceRecoveryWatchdogTask?.cancel()
        iceRecoveryWatchdogTask = nil
        // W-FALLBACKLATCH (2026-10-03) — the SRTP-fallback engage debounce is call-scoped too,
        // and used to be cancelled only by the ICE `.closed` callback — which arrives AFTER
        // `AppState.endCall` already reset the CallService latch. A task still sleeping here
        // fired `onAudioSrtpFallbackEngage` for a call that was already over (field: an iPad's
        // next incoming call stayed silent). Unconditional, before the early-return below, for
        // the same Bug-C reason as the watchdog above. The order of `AppState.endCall` (audio
        // unit off before the PeerConnection closes, W-ADMGATE) is deliberately untouched.
        srtpFallbackTask?.cancel()
        srtpFallbackTask = nil
        iceBadSinceMs = nil
        srtpFallbackEngaged = false
        srtpFallbackEngagedAtMs = nil
        srtpFallbackGiveUps = 0
        // D6 — same early-teardown-race reasoning as the watchdog above:
        // startP2pProbeWatch() can have armed this during a setup that then
        // failed before `peerConnection` was ever assigned.
        p2pProbeTimer?.invalidate()
        p2pProbeTimer = nil
        // W-CAPTURELIVE-SIGNAL — invalidate any in-flight native-mic liveness
        // check. The check's Task retains `self` across waits of up to two
        // minutes, and without this bump an old controller's check could open
        // on the NEXT call's gate and mute/fall back that call. Unconditional,
        // before the early-return below. Deliberately does NOT nil
        // `onAudioSrtpFallbackEngage`/`onAudioSrtpFallbackRecover`/
        // `isNativeCaptureExpectedLive` here (adversarial review 2026-09-08):
        // those are plain `var` closures with no lock of their own, so writing
        // them from this thread while the Task's loop reads
        // `isNativeCaptureExpectedLive?()` at its head — BEFORE its own
        // generation guard — would be an unsynchronized ARC race on the
        // closure storage. The generation bump alone is sufficient: every
        // point that actually INVOKES one of those closures is already gated
        // on `isCurrentCaptureLiveCheck(generation)` immediately before the
        // call, so a superseded Task returns there without ever firing them,
        // whether or not the closures are still assigned.
        captureLiveLock.lock()
        captureLiveCheckGeneration += 1
        hasConfirmedNativeAudioCaptureLive = false
        captureLiveLock.unlock()
        // NOTE: `sendIceRestartOffer`'s own W-RESTARTOFFERPARK resend
        // (BCryptoCallingApiImpl) is intentionally NOT cancelled here — it
        // is a detached, fire-and-forget Task scoped to the CallingApi
        // layer, not this controller. If it fires after this call already
        // ended, the envelope carries a call_id the server no longer
        // tracks; the server's W-STALEOFFER path (`recentCallEndings`)
        // bounces a `call_hangup` back at the sender, which this app's
        // existing idempotent hangup handler absorbs as a no-op — same
        // safety argument `deliverHangup`'s identically-shaped park
        // already relies on for a hangup landing after the call is gone.
        lastExternalNetworkChangeAt = nil
        lastIceRestartAt = nil
        iceRestartGateUntil = nil   // W-ICERESTARTGATE — fresh call, fresh gate
        restartIceDebounceLock.withLock {
            inflightRestartOffer = nil
            lastPeerRequestAcceptedMs = nil
            lastPeerRequestOfferMs = nil
        }
        restartRequestDelivery().cancel()
        lastAppliedRemoteRestartSdp = nil
        lastIceConnectionState = .new
        hasEverConnectedIce = false
        iceGoodSinceMs = nil
        // N6 review fix — stop the WSS-TURN bridge BEFORE the early return
        // below: a bridge dialed by a setup (or restart) refresh that raced
        // this teardown can exist while `peerConnection` is still nil, and
        // must not keep its WSS slot and loopback socket until the
        // controller happens to be deallocated.
        wssTurnBridge?.stop()
        wssTurnBridge = nil
        wssTurnBridgeIceUrl = nil
        guard peerConnection != nil else {
            state = .disconnected
            return
        }
        stopCameraCapture()
        stopVideoStatsTelemetry()
        // W-NETVIS — the pair this was measured on is gone; the band must show
        // "—" for the next call rather than the previous call's last RTT.
        setMediaRttMs(nil)
        peerConnection?.close()
        peerConnection = nil
        // W-CALLERUNMUTELOST — re-arm the latch for hygiene (this controller
        // instance is discarded per call — a fresh one always starts `true`
        // — so this mainly guards a hypothetical future reuse, same as
        // `QAudionPeerConnection.close()`'s symmetric reset).
        cryptorAttachQueue.async { [weak self] in self?.nativeSenderMuted = true }
        recipientId = nil
        hasAppliedRemoteAnswer = false   // W418 — reset for next call
        videoSealer = nil                // commit 3db2cd81 parity — reset
                                         // pipeline pick so the next call
                                         // re-runs ensureVideoSealer().
        // WIRE_SPEC §8.7 — re-arm the one-shot inbound-video-ready latch
        // so the NEXT call fires onInboundVideoReady again.
        inboundReadyLock.lock()
        _inboundVideoReadyFired = false
        inboundReadyLock.unlock()
        // WIRE_SPEC §8.7 (INT-4a) — reset the receiver decode-stall detector
        // so the next call's monotonic counters start from a clean baseline.
        _lastFramesDecoded = -1
        _lastBytesReceived = -1
        _videoStallPolls = 0
        // W-ROUTECLAMP / W-BWCAP / W-BACKPRESSURE — per-call state must not
        // bleed into the next call (mirrors Android's
        // `PeerBitrateCap.reset()` at call teardown).
        _routeTierDwell.reset()
        setLatestSelectedPairTier(.unknown)
        if _lastReportedRemoteHost != nil {
            _lastReportedRemoteHost = nil
            onActiveCandidatePairRemoteHost?(nil)
        }
        _cpuLimitedPolls = 0
        _healthyPolls = 0
        _backpressureSteps = 0
        VideoBandwidthCap.reset()
        // W-BWECOMPOSE — same per-call reset discipline as the other three
        // clamp-chain state holders right above.
        _bweSenderCeiling.reset()
        // WIRE_SPEC §8.7 — drop any armed TX-hold (endCall funnels through
        // here via sendHangupAndClose): cancel the 2s watchdog and clear
        // the one-shot latch so the next call/upgrade starts clean. The
        // track itself is gone with the closed PC — nothing to unmute.
        clearVideoTxHold()
        // §8.7 — the peer-readiness memo is per call: the NEXT call's
        // upgrades must arm a real TX-hold again.
        txHoldLock.lock()
        _peerMediaReadySeen = false
        txHoldLock.unlock()
        // WIRE_SPEC §8.7 v1.2 — drop any in-flight rekey-switch timeouts
        // and re-arm both gates fresh, so a REUSED controller's next call
        // starts with no pending/switched epoch (see videoSwitchGate's own
        // doc for the exact bug class this closes). Guarded by the SAME
        // txHoldLock as `_videoTxHoldTimeoutTask` right above — this class
        // is `@unchecked Sendable` and genuinely multi-threaded (rekeys can
        // arm from the WebRTC signalling thread while teardown runs from
        // @MainActor), so the array append/clear and the two var
        // reassignments below need the identical lock discipline, not just
        // the identical cancel-on-teardown behavior.
        txHoldLock.lock()
        rekeySwitchTimeoutTasks.forEach { $0.cancel() }
        rekeySwitchTimeoutTasks.removeAll()
        videoSwitchGate = RekeySwitchGate()
        audioSwitchGate = RekeySwitchGate()
        txHoldLock.unlock()
        state = .disconnected
    }

    /// W495 — send WS call_hangup THEN close the peer connection.
    ///
    /// Problem fixed: the old AppState.endCall() pattern was:
    ///   closeSynchronously()        // sets recipientId = nil
    ///   Task { await ctrl.hangup() } // reads recipientId — already nil!
    /// → call_hangup was NEVER sent → remote waited for ICE timeout (~3s)
    ///   before ending the call.
    ///
    /// This method captures recipientId BEFORE closeSynchronously() clears
    /// it, closes the peer connection synchronously (no leak), then fires
    /// the WS hangup on a detached Task (unblocked by MainActor teardown).
    public func sendHangupAndClose() {
        let rid = recipientId          // capture BEFORE closeSynchronously
        let api = callingApi           // W497 — strong capture: after closeSynchronously()
                                       // AppState sets webRtcController = nil which
                                       // releases the controller; [weak self] would
                                       // then see self == nil and skip sendHangup.
                                       // Capturing `api` directly keeps the CallingApi
                                       // alive for the lifetime of the Task regardless
                                       // of whether `self` has been released.
        closeSynchronously()           // closes peer connection, clears fields
        guard let r = rid else { return }
        Task.detached(priority: .userInitiated) {
            do {
                try await api.sendHangup(recipientId: r)
            } catch {
                // W-SIGSWALLOW (2026-09-01) — see `hangup()` above.
                print("[WebRtcCallController] sigsend fail kind=call_hangup site=close err=\(error)")
            }
        }
    }

    // MARK: - W-SILENTPATHDEATH — ICE-restart recovery machine
    //
    // Parity plan Fase E3 (docs/interop/2026-08-25-cross-platform-parity-
    // plan.md), ported from Android's real, shipped implementation:
    // `PeerConnectionHolder.restartIce`/`.handleRemoteOffer` +
    // `CallController.notifyNetworkChanged`/`.iceFailedRecoveryJob`. See
    // `RestartIceDecisions` for the pure decision logic (self-repair window
    // sizing, glare verdicts) — this section is the imperative wiring
    // around it.

    /// W-PROACTIVEHANDOFF: numeric-safe encoding of an interface type for
    /// `log?(...)` lines (this repo's log redactor blobs any non-numeric
    /// free text token, so a raw `\(type)` interpolation would be silently
    /// dropped before it ever reaches Loki; every other log line in this
    /// file already encodes enum/bool state as an Int for the same
    /// reason, e.g. `route tier=\(tier == .relay ? 1 : 0)` above).
    private static func interfaceTypeCode(_ type: NWInterface.InterfaceType?) -> Int {
        switch type {
        case .none: return 0
        case .some(.wifi): return 1
        case .some(.cellular): return 2
        case .some(.wiredEthernet): return 3
        case .some(.loopback): return 4
        case .some: return 5 // .other, or any future case
        }
    }

    /// W-PROACTIVEHANDOFF: best-effort "which interface is actually
    /// carrying this path" classification — `NWPath` can report several
    /// interfaces simultaneously usable, so this picks ONE in the same
    /// wifi > cellular > wired > loopback > other priority order most iOS
    /// networking code uses for display purposes. Good enough for "did the
    /// ACTIVE interface change" purposes, not meant as a precise routing
    /// decision.
    private static func dominantInterfaceType(of path: NWPath) -> NWInterface.InterfaceType? {
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wiredEthernet }
        if path.usesInterfaceType(.loopback) { return .loopback }
        if path.usesInterfaceType(.other) { return .other }
        return nil
    }

    /// Start the call-scoped OS network-change signal. Idempotent — a
    /// second call (e.g. a defensive re-invocation) is a no-op.
    private func armRestartPathMonitor() {
        guard restartPathMonitor == nil else { return }
        CallFastSwitchGate.shared.set(iceFastSwitchProvider?() ?? false)
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // ANY path callback is an external, OS-driven network signal
            // (interface up/down, transport switch). Mirrors Android's
            // `NetworkChangeReactor` -> `CallController
            // .notifyNetworkChanged`: timestamps the signal so the
            // recovery watchdog below can size its self-repair window
            // (W-SILENTPATHDEATH: a bad ICE state shortly after a real
            // OS event gets the FULL self-repair window because fresh
            // candidates are probably already arriving; a bad ICE state
            // with NO such event is the silent-path-death case this item
            // is named for — same-SSID AP roam, carrier NAT rebind — and
            // gets a SHORT window because nothing is coming). The
            // watchdog itself reacts to the PeerConnection's OWN ICE
            // state (`didChangeIceConnectionState`), which fires
            // independent of any OS event at all — that native
            // consent-freshness/STUN-check detection, not this monitor,
            // is what covers the silent case.
            self.lastExternalNetworkChangeAt = Date()

            // W-PROACTIVEHANDOFF (2026-08-26) — a SECOND, PROACTIVE
            // trigger on top of the reactive watchdog above: a genuine
            // active-interface change (wifi<->cellular<->wired) on an
            // ALREADY-connected call is near-certain to invalidate the
            // existing ICE candidate pair's local IP (the old candidates
            // are bound to an interface that's no longer the one
            // carrying traffic) — restart preemptively instead of only
            // waiting for ICE to independently degrade and the reactive
            // watchdog to notice. Gated on:
            //   - `path.status == .satisfied` — a new USABLE path exists
            //     to move onto; `.unsatisfied`/`.requiresConnection`
            //     means the interface just went DOWN with nothing to
            //     restart onto yet — the reactive watchdog (ICE will
            //     independently go bad) already covers that half.
            //   - the resolved interface actually DIFFERS from last
            //     time, AND there WAS a last time (`previous != nil`) —
            //     the very first callback on monitor start always looks
            //     like a transition from nothing and must not fire on a
            //     call that hasn't even connected yet.
            //   - `hasEverConnectedIce` — only an already-connected call
            //     benefits from a preemptive refresh.
            //   - `!isIceStateBad(lastIceConnectionState)` (independent-
            //     review fix, nim.ps1 security pass) — if ICE is ALREADY
            //     in a bad state, the reactive watchdog above is already
            //     the one driving recovery; this trigger's whole value is
            //     getting AHEAD of a failure that hasn't happened yet, not
            //     firing a second, redundant restart attempt into a
            //     recovery the watchdog is already running.
            // `restartIce`'s own `iceRestartDebounceMs` (3s), now made
            // race-safe against concurrent callers by
            // `restartIceDebounceLock` (independent-review fix — this
            // trigger and the reactive watchdog can now genuinely fire
            // concurrently, which the plain unguarded debounce read+write
            // wasn't safe against), is the
            // safety net against a flapping interface spamming restart
            // offers — the SAME mechanism its own kdoc already documents
            // for exactly this case, not a new debounce invented here.
            // Known, accepted trade-off (not solvable without live-device
            // tuning this pass didn't have): a bearer-type flag CAN flip
            // for reasons that aren't a real handover (radio-technology
            // renegotiation, a VPN adapter re-registering), so this can
            // occasionally fire a restart offer for a link that didn't
            // actually need one. That is a harmless extra renegotiation,
            // not a correctness risk: `RestartIceDecisions`' existing
            // glare tiebreak (reachable from either role as of this same
            // change — see `restartIce` below) resolves any resulting
            // race safely either way.
            let interfaceType = Self.dominantInterfaceType(of: path)
            let previous = self.lastActiveInterfaceType
            // W-PATHMEMLOSS (2026-08-30) — remember only a REAL, satisfied
            // interface. This used to assign unconditionally, so the
            // transportless callback a handoff emits first (old interface
            // gone, new one not up yet -> `nil`) erased the memory of WiFi,
            // and the "cellular is up" callback ~2 s later found
            // `previous == nil`, failed the `let previous` bind below, and
            // the proactive restart was silently dropped — recovery then
            // waited on the reactive watchdog instead (~5-10 s of dead P2P
            // where this trigger fires in ~2 s). Same defect class Android
            // fixed as W-RESTARTDEBOUNCEBURN (the useless network-loss
            // event spending state the useful arrival event needs), and the
            // same fix this repo already applied to three other
            // NWPathMonitor consumers (see BCryptoRestClient's
            // satisfied-sentinel). An unsatisfied callback now changes
            // nothing at all.
            if path.status == .satisfied, let realInterface = interfaceType {
                self.lastActiveInterfaceType = realInterface
            }
            if path.status == .satisfied,
               let interfaceType, let previous, interfaceType != previous,
               self.hasEverConnectedIce,
               !self.isIceStateBad(self.lastIceConnectionState) {
                self.log?("restart_ice trigger=1 from_if=\(Self.interfaceTypeCode(previous)) to_if=\(Self.interfaceTypeCode(interfaceType))")
                self.noteFastSwitchTrigger()
                // `[weak self]` again here even though `self` is already a
                // strongly-unwrapped local in this scope (from the `guard
                // let self` above) — capturing that strong local directly
                // would keep the controller alive for this Task's whole
                // duration (bounded by `restartIce`'s own ~45s worst-case
                // park budget, but still an avoidable extension past
                // teardown) — same discipline `iceRecoveryWatchdogTask`
                // already uses for its own `restartIce` call.
                Task { [weak self] in await self?.restartIce(reason: "interface-change") }
            }
        }
        monitor.start(queue: restartPathMonitorQueue)
        restartPathMonitor = monitor
    }

    private func isIceStateBad(_ s: RTCIceConnectionState) -> Bool {
        s == .failed || s == .disconnected
    }

    /// W-SILENTPATHDEATH — cancel the recovery watchdog. Called on genuine
    /// ICE recovery (`.connected`/`.completed`) and on `.closed`/teardown.
    private func disarmIceRecoveryWatchdog() {
        iceRecoveryWatchdogTask?.cancel()
        iceRecoveryWatchdogTask = nil
    }

    /// W-SILENTPATHDEATH — arm the recovery watchdog if ICE just went bad
    /// and nothing is already running. Mirrors Android's
    /// `iceFailedRecoveryJob`: size a self-repair window (short if no
    /// recent OS network event — silent path death — long otherwise),
    /// wait it out, and if ICE is STILL bad afterwards escalate to
    /// `restartIce`, retrying on a backed-off settle-window cadence for as
    /// long as ICE stays bad. Cooperative cancellation (Task.sleep
    /// throwing on `.cancel()`) is what makes this event-driven rather
    /// than polling: `disarmIceRecoveryWatchdog` cancels this task the
    /// INSTANT `didChangeIceConnectionState` reports recovery, so a
    /// self-heal that lands mid-window is not waited out.
    private func armIceRecoveryWatchdogIfNeeded() {
        guard hasEverConnectedIce else { return }
        guard iceRecoveryWatchdogTask == nil else { return }
        let elapsedMs: Int64? = lastExternalNetworkChangeAt.map {
            Int64(Date().timeIntervalSince($0) * 1000)
        }
        let repairWindowMs = RestartIceDecisions.selfRepairWindowMs(msSinceLastExternalNetworkChange: elapsedMs)
        let silentPathDeath = (elapsedMs == nil) || (elapsedMs! > RestartIceDecisions.silentPathDeathLookbackMs)
        // Numeric-safe (this repo's redactor rule): no free-text word run.
        log?("ice_recovery armed=1 silent=\(silentPathDeath ? 1 : 0) window_ms=\(repairWindowMs)")
        iceRecoveryWatchdogTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(repairWindowMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            guard self.isIceStateBad(self.lastIceConnectionState) else {
                self.log?("ice_recovery self_healed=1")
                self.iceRecoveryWatchdogTask = nil
                return
            }
            self.log?("ice_recovery escalate=1")
            let escalationStartedAtMs = Self.nowMs()
            var settleMs = RestartIceDecisions.recoverySettleInitialMs
            while !Task.isCancelled && self.isIceStateBad(self.lastIceConnectionState) {
                // W-ICERECOVERYCAP (2026-09-04) — this loop used to have no
                // total-duration ceiling: a call whose peer is already gone
                // (no self-heal ever comes) retried `restartIce` forever,
                // each attempt rejected by the server's W-STALEOFFER defense
                // once it no longer tracks the call_id. Give up once the
                // escalation has run for `iceRecoveryMaxTotalDurationMs`
                // regardless of ICE state, and let the app layer tear the
                // call down instead of retrying past the point of no return.
                let escalationElapsedMs = Self.nowMs() - escalationStartedAtMs
                if escalationElapsedMs >= RestartIceDecisions.iceRecoveryMaxTotalDurationMs {
                    self.log?("ice_recovery exhausted=1 elapsed_ms=\(escalationElapsedMs)")
                    self.iceRecoveryWatchdogTask = nil
                    self.onIceRecoveryExhausted?()
                    return
                }
                await self.restartIce(reason: "ice-failed-recovery-watchdog")
                guard !Task.isCancelled else { return }
                // W-WATCHDOGDEBOUNCE (2026-08-30) — sleep at least past
                // `iceRestartDebounceMs` before the next attempt. The raw
                // 1.5 s initial settle put the second `restartIce` inside
                // the 3 s debounce, where it was ALWAYS dropped — so the
                // real ladder was 0 s, then nothing until 4.5 s, with a
                // wasted wakeup in between that logged an attempt it never
                // made. The settle backoff itself is unchanged; only the
                // floor is new. See RestartIceDecisions
                // .recoveryRetrySettleMs for the pinned rule.
                let sleepMs = RestartIceDecisions.recoveryRetrySettleMs(proposedMs: settleMs)
                try? await Task.sleep(nanoseconds: UInt64(sleepMs) * 1_000_000)
                guard !Task.isCancelled else { return }
                if !self.isIceStateBad(self.lastIceConnectionState) { break }
                settleMs = min(settleMs * 2, RestartIceDecisions.recoverySettleMaxMs)
            }
            self.iceRecoveryWatchdogTask = nil
        }
    }

    /// W-SRTPFALLBACK — arm the fallback-engage debounce if ICE just went
    /// bad on a native-audio-srtp call and nothing is already running.
    /// Independent of `armIceRecoveryWatchdogIfNeeded` above — that watchdog
    /// tries to RECOVER ICE itself (restart offers); this one only decides
    /// whether to reopen the manual audio capture path while ICE stays down,
    /// on a completely separate timer (`SrtpFallbackDecisions
    /// .fallbackEngageDebounceMs`, 1 s — deliberately shorter than the ICE
    /// self-repair window, because every second of an audio-srtp outage is
    /// a second of one-way silence, not merely a routing inefficiency).
    private func armSrtpFallbackIfNeeded() {
        // W-FALLBACKLATCH (2026-10-03) — a controller that is being closed never arms a
        // new engage debounce (an ICE `.disconnected` after `closeSynchronously` began).
        guard !intentionalShutdown else { return }
        guard peerConnection?.usingNativeAudioSrtp == true else { return }
        guard iceBadSinceMs == nil else { return }
        let since = Self.nowMs()
        iceBadSinceMs = since
        guard srtpFallbackTask == nil else { return }
        // W-SRTPFALLBACKRETRY (2026-08-30) — a LOOP, not a one-shot. The
        // one-shot evaluated exactly once per outage: if ICE happened to sit
        // in `.checking` at the 1 s mark (the recovery watchdog fires
        // `restartIce` on the same edge, so it often does), `engage` came
        // back false, the task nilled itself WITHOUT clearing
        // `iceBadSinceMs`, and every later bad-ICE edge of the same outage
        // bounced off the `guard iceBadSinceMs == nil` above — the whole
        // outage passed with the fallback never engaging. Re-evaluate every
        // debounce period for as long as the streak is officially alive
        // (`iceBadSinceMs` set; only genuine recovery clears it via
        // `disarmSrtpFallbackIfRecovered`, which also cancels this task).
        // A `.checking` round simply keeps waiting; the next `.disconnected`
        // round engages. `shouldEngageFallback` itself is unchanged.
        srtpFallbackTask = Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: UInt64(SrtpFallbackDecisions.fallbackEngageDebounceMs) * 1_000_000)
                guard !Task.isCancelled, let self else { return }
                let engage = SrtpFallbackDecisions.shouldEngageFallback(
                    usingNativeAudioSrtp: self.peerConnection?.usingNativeAudioSrtp == true,
                    iceBad: self.isIceStateBad(self.lastIceConnectionState),
                    iceBadSinceMs: self.iceBadSinceMs,
                    nowMs: Self.nowMs(),
                    fallbackAlreadyEngaged: self.srtpFallbackEngaged,
                    // W-FALLBACKLATCH (2026-10-03) — re-checked HERE, after the sleep, on the
                    // lock-guarded shutdown latch: `closeSynchronously` sets it first thing and
                    // also cancels this task, but a task that already woke up must not call out
                    // for a call whose teardown has started.
                    callClosed: self.intentionalShutdown
                )
                if engage {
                    self.srtpFallbackTask = nil
                    self.srtpFallbackEngaged = true
                    // N7 (network-resilience-max, this task) — engage
                    // instant, so `disarmSrtpFallbackIfRecovered` can log
                    // how long the fallback actually stayed engaged.
                    self.srtpFallbackEngagedAtMs = Self.nowMs()
                    self.log?("audiosrtp fallback=1 engage=1")
                    self.voiceLatch.noteFallback()
                    self.onAudioSrtpFallbackEngage?()
                    return
                }
                if !SrtpFallbackDecisions.shouldKeepWaitingToEngage(
                    streakAlive: self.iceBadSinceMs != nil,
                    fallbackAlreadyEngaged: self.srtpFallbackEngaged,
                    callClosed: self.intentionalShutdown
                ) {
                    self.srtpFallbackTask = nil
                    return
                }
            }
        }
    }

    /// W-SRTPFALLBACK — the recover edge is deliberately ungated (no
    /// debounce): the moment ICE leaves the bad states, native audio is
    /// carrying the call again and the second capture path must stop
    /// promptly. Cancels any still-pending engage debounce too, so a blip
    /// that heals inside the debounce window never fires the engage
    /// callback after the fact.
    private func disarmSrtpFallbackIfRecovered() {
        srtpFallbackTask?.cancel()
        srtpFallbackTask = nil
        iceBadSinceMs = nil
        guard SrtpFallbackDecisions.shouldRecoverFromFallback(
            fallbackEngaged: srtpFallbackEngaged,
            iceBad: false
        ) else { return }
        srtpFallbackEngaged = false
        // N7 (network-resilience-max, this task) — W-SRTPFALLBACK
        // activation+duration telemetry (`resilience-assessment.md` §4,
        // "Cosa manca" item 5: "attivazione e durata di W-SRTPFALLBACK").
        // `engagedAt` should always be set here (recovery only reaches this
        // line when `fallbackEngaged` was true, and engaging always sets
        // it first) — the `if let` is defensive, never a silent bug mask:
        // an absent timestamp simply omits `duration_ms=` rather than
        // logging a fabricated one.
        if let engagedAt = srtpFallbackEngagedAtMs {
            let durationMs = Self.nowMs() - engagedAt
            log?("audiosrtp fallback=0 recover=1 ms=\(durationMs)")
            srtpFallbackEngagedAtMs = nil
        } else {
            log?("audiosrtp fallback=0 recover=1")
        }
        onAudioSrtpFallbackRecover?()
    }

    /// The owner could not start the relay capture and handed the call back to the
    /// native sender. Resets the engaged state exactly as a recovery does (without the
    /// recover callback: the owner already restored the native path), so a later
    /// ICE-down can engage again. The engage loop is re-armed only after
    /// `SrtpFallbackDecisions.giveUpCooldownMs`, and not at all after
    /// `maxGiveUpsPerCall` give-ups in one call, so there is no tight engage/give-up loop.
    public func audioSrtpFallbackHandedBack() {
        guard !intentionalShutdown else { return }
        srtpFallbackGiveUps += 1
        srtpFallbackEngaged = false
        srtpFallbackEngagedAtMs = nil
        srtpFallbackTask?.cancel()
        srtpFallbackTask = nil
        guard srtpFallbackGiveUps < SrtpFallbackDecisions.maxGiveUpsPerCall else {
            return
        }
        log?("audiosrtpfb handback=1")
        // The cool-down is the task: ICE recovery cancels it (`disarmSrtpFallbackIfRecovered`),
        // a closing call cancels it, and while it sleeps the streak marker keeps every new
        // bad-ICE edge from arming a second loop.
        let cooldownMs = SrtpFallbackDecisions.giveUpCooldownMs
        srtpFallbackTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(cooldownMs) * 1_000_000)
            guard !Task.isCancelled, let self, !self.intentionalShutdown else { return }
            self.srtpFallbackTask = nil
            if self.iceBadSinceMs != nil {
                self.iceBadSinceMs = nil
                self.armSrtpFallbackIfNeeded()
            }
        }
    }

    /// W-VIDEOSENDGATE (2026-08-26) — true only once ICE has stayed in a
    /// confirmed-good state (`.connected`/`.completed`) for at least
    /// `debounceMs`. `AppState`'s video WS-relay send leg
    /// (`onOutboundFragment`) reads this — alongside confirming
    /// `webrtcPixelBufferCapturer` is actually wired — before treating the
    /// custom relay as redundant with native RTP for this frame. `false`
    /// covers every other case exactly like today's unconditional send did:
    /// not yet negotiated (this call never reached `.connected`), an
    /// in-progress ICE restart, or ICE genuinely down. Debounce defaults to
    /// `SrtpFallbackDecisions.fallbackEngageDebounceMs` — same 1 s constant,
    /// reused rather than forked, for the same risky-edge reasoning
    /// documented on `iceGoodSinceMs` above.
    public func isVideoSendConfirmedHealthy(
        debounceMs: Int64 = SrtpFallbackDecisions.fallbackEngageDebounceMs
    ) -> Bool {
        // W-VIDEOSENDHEALTH (2026-08-27) — ICE being connected proves the
        // TRANSPORT is healthy, not that THIS call's video sender cryptor
        // ever actually attached. `attachVideoSenderCryptor()`'s own Bool
        // result was discarded at both its call sites — a transient
        // RTCFrameCryptor init failure left native RTP video silently
        // sending nothing (or nothing the peer's own cryptor would accept)
        // while this gate, keyed only on ICE timing, still declared native
        // video "confirmed healthy" and shut off the one working transport
        // (WS-relay) covering it. Live-call evidence (2026-08-27, two
        // consecutive iOS-iOS calls): video_frame relay traffic stopped
        // dead almost exactly at the 1s debounce mark every time, and no
        // video reached either peer for the rest of either call.
        guard let cryptor = peerConnection?.nativeVideoCryptor,
              cryptor.senderIsAttached, cryptor.keyIsSet else { return false }
        guard let since = iceGoodSinceMs else { return false }
        return Self.nowMs() - since >= debounceMs
    }

    /// Trigger an ICE restart by sending a fresh restart offer.
    ///
    /// W-RESPONDERRESTART (2026-08-26): BOTH roles ship a fresh offer now
    /// — previously only the ORIGINAL call initiator did, with the
    /// responder side a documented no-op (Android's own
    /// `pc.restartIce()` proactive-priming call for the responder side
    /// was never ported, for lack of toolchain to grep-verify that native
    /// symbol against this app's vendored webrtc-sdk binary). That left a
    /// real gap: a mid-call network change on the RESPONDER's own device
    /// had no fast recovery path of its own — only the initiator's
    /// independent ICE-bad detection eventually re-offering, strictly
    /// sequential and only as fast as the SLOWER side's own watchdog.
    ///
    /// This is safe to lift, verified against the real call graph rather
    /// than assumed:
    ///   - `sendIceRestartOffer` (`BCryptoCallingApiImpl.swift`) is
    ///     already role-agnostic — a plain `call_offer` envelope keyed by
    ///     `call_id`/`recipient_id`, nothing initiator-specific.
    ///   - `AppState`'s `call_incoming` restart-offer ROUTING (the check
    ///     that recognizes "this is a mid-call restart for my live call,
    ///     not a fresh call") is also role-agnostic — it matches on
    ///     `call_id`/sender/call-state alone, never `isInitiator`.
    ///   - `applyRemoteRestartOffer` already documents that its
    ///     `.responderRollbackThenApply` branch "can be reached by
    ///     either role" and was only unreachable for the initiator
    ///     because the responder never used to offer — i.e. the
    ///     receiving side was ALREADY built to expect this.
    ///   - `RestartIceDecisions.resolveIncomingOffer`'s glare tiebreak is
    ///     keyed on the call's FIXED original role (`isInitiator`), never
    ///     on who sent the offer that raced — so a responder's own offer
    ///     racing the initiator's still correctly loses under the exact
    ///     same, already-unit-tested politeness rule, no new conflict
    ///     resolution needed.
    /// W-RESPONDERPRIME (2026-09-05) — Android's responder proactive-
    /// priming HEAD START (local candidates already gathering the instant
    /// the network changes, before any offer round trip completes) is now
    /// reproduced too, but only where it was actually missing: the
    /// W-RESPONDERREQFIRST branch below, which never builds a local offer
    /// at all (see `primeIceRestart`'s doc). The OTHER responder path —
    /// the fresh-offer fallback for peers that never advertised
    /// `restart-ice-req-v1` — already gets the equivalent effect for free
    /// from `createOffer(iceRestart: true)`'s own `setLocalDescription`
    /// call (the "IceRestart" constraint kicks local re-gather the moment
    /// that commits), so it needed no separate priming call.
    ///
    /// Debounced by `RestartIceDecisions.iceRestartDebounceMs` — a
    /// flapping interface must not spam fresh CallOffer frames. This is
    /// also what protects the new `W-PROACTIVEHANDOFF` interface-change
    /// trigger (`armRestartPathMonitor` above) from spamming on a bearer
    /// flag that flips without a real handover.
    /// Address of the TURN relay this call's SELECTED candidate pair is
    /// currently traversing, or nil when the pair is direct, none has been
    /// nominated yet, or the stats could not be read.
    ///
    /// Only the LOCAL candidate is consulted. A remote relay candidate is the
    /// peer's own allocation on the peer's relay: it is not ours to reason
    /// about, and it would never appear in the bundle this server hands US, so
    /// reading it would produce a permanent false "my relay vanished".
    ///
    /// Feeds the `relays_updated` gate — see `RelayFleetReselection`. Every
    /// ambiguous outcome deliberately collapses to nil, because nil means
    /// "leave this call alone".
    public func selectedRelayAddress() async -> String? {
        guard let pc = peerConnection?.peerConnection else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            statsGate.statistics(of: pc) { report in
                // Same pair choice `pollMediaRttOnce` uses: a succeeded pair
                // that is nominated or selected, else the first succeeded one.
                var preferredLocalId: String?
                var fallbackLocalId: String?
                for (_, s) in report.statistics {
                    guard s.type == "candidate-pair",
                          (s.values["state"] as? String) == "succeeded" else { continue }
                    let localId = s.values["localCandidateId"] as? String
                    if fallbackLocalId == nil { fallbackLocalId = localId }
                    let nominated = (s.values["nominated"] as? NSNumber)?.boolValue ?? false
                    let selected = (s.values["selected"] as? NSNumber)?.boolValue ?? false
                    if (nominated || selected), preferredLocalId == nil { preferredLocalId = localId }
                }
                guard let localId = preferredLocalId ?? fallbackLocalId,
                      let local = report.statistics[localId],
                      (local.values["candidateType"] as? String) == "relay" else {
                    continuation.resume(returning: nil)
                    return
                }
                // `address` is the current spelling; `ip` is what older builds
                // report for the same value.
                let address = (local.values["address"] as? String)
                    ?? (local.values["ip"] as? String)
                continuation.resume(returning: address)
            }
        }
    }

    /// The park delivery of a fast restart: re-sends THIS offer on socket recovery (no second offer is made),
    /// then does what an immediate send does, unless the call ended or the connection was replaced meanwhile.
    private func makeFastParkDelivery(sdp: String, capabilities: [String], recipientId rid: String,
                                      connection: ObjectIdentifier) -> (@Sendable () async -> Void) {
        return { [weak self] in
            guard let self, !self.intentionalShutdown,
                  self.peerConnection.map({ ObjectIdentifier($0) }) == connection else { return }
            let delivered = await self.callingApi.sendIceRestartOffer(
                recipientId: rid, sdp: sdp, capabilities: capabilities, onParkDelivery: nil)
            if delivered {
                self.noteFastSwitchSent()
                self.startFastSwitchProbeFallback()
            }
        }
    }

    /// Delivery of this side's restart request, wired to the signalling socket of `callingApi`.
    private func restartRequestDelivery() -> RestartRequestDelivery {
        restartIceDebounceLock.withLock {
            if let d = restartRequestDeliveryStorage { return d }
            let api = callingApi
            let d = RestartRequestDelivery(environment: RestartRequestDelivery.Environment(
                write: { [weak self] in
                    guard let self, !self.intentionalShutdown, let rid = self.recipientId else { return nil }
                    return api.writeRestartIceRequestOnLiveSocket(recipientId: rid)
                },
                liveGeneration: { api.liveSignalingGeneration() },
                ensureReady: { timeout in await api.awaitSignalingReady(timeoutSec: timeout) },
                now: { Date().timeIntervalSinceReferenceDate },
                sleep: { sec in try? await Task.sleep(nanoseconds: UInt64(sec * 1_000_000_000)) },
                log: { [weak self] line in self?.log?(line) }))
            restartRequestDeliveryStorage = d
            return d
        }
    }

    public func restartIce(reason: String, forceProbe: Bool = false) async {
        guard peerConnection != nil, !intentionalShutdown else { return }
        guard let rid = recipientId else { return }
        // Atomic check-then-set — see `restartIceDebounceLock`'s own kdoc
        // for why this can no longer be a plain unguarded read+write now
        // that more than one trigger can call this method concurrently.
        let now = Date()
        // W-ASYNCLOCK (2026-08-29) — scoped `withLock` instead of a bare
        // `lock()`/`unlock()` pair: this method is `async`, where manual
        // lock/unlock is unavailable (a hard error under the Swift 6
        // language mode) because the two calls can land on different threads
        // and a suspension between them would hold the lock across an await.
        // The check-then-set stays exactly as atomic as before — that
        // atomicity is the whole point of this lock, and the scoped form
        // preserves it while making the no-suspension-inside guarantee
        // structural rather than a thing to remember.
        // W-ICERESTARTGATE — a parked resend is the CONTINUATION of the
        // attempt that armed the gate, never a new attempt: it bypasses
        // both layers or the park would deadlock against itself.
        let isParkedResend = reason.hasSuffix(RestartIceDecisions.parkedResendReasonSuffix)
        let fastSwitchOn: Bool = iceFastSwitchProvider?() ?? false
        // Flag on, offering side, peer request: a request that follows our own unanswered offer, or that arrives while
        // ICE is down, is not dropped by the debounce or the gate (see `FastSwitchDecisions.peerRequestAction`).
        let nowMs = Self.nowMs()
        // Decide and record in ONE lock section: two concurrent peer requests cannot both get a new offer.
        let (peerAction, inflightOffer): (FastSwitchDecisions.PeerRequestAction, InflightRestartOffer?) =
            restartIceDebounceLock.withLock {
            var inflight: InflightRestartOffer?
            if let o = inflightRestartOffer, let pc = peerConnection, o.connection == ObjectIdentifier(pc) {
                inflight = o
            }
            let unanswered = FastSwitchDecisions.hasUnansweredRestartOffer(
                inflightSlotGeneration: inflight?.slotGeneration,
                currentSlotGeneration: answerSlotGeneration,
                answerApplied: hasAppliedRemoteAnswer)
            let action = FastSwitchDecisions.peerRequestAction(
                flagOn: fastSwitchOn, initiator: isInitiator, reason: reason,
                hasUnansweredOffer: unanswered,
                sinceLastAcceptedMs: lastPeerRequestAcceptedMs.map { nowMs - $0 },
                sinceLastNewOfferMs: lastPeerRequestOfferMs.map { nowMs - $0 })
            if action == .bypassGates || action == .resendInflight { lastPeerRequestAcceptedMs = nowMs }
            if action == .bypassGates { lastPeerRequestOfferMs = nowMs }
            return (action, inflight)
        }
        if peerAction == .drop {
            log?("restart_ice fast=1 trig=\(FastSwitchDecisions.peerRequestTrigLabel) dup=1")
            return
        }
        let refusal: String? = restartIceDebounceLock.withLock {
            if isParkedResend {
                lastIceRestartAt = now
                return nil
            }
            if peerAction != .normal {
                lastIceRestartAt = now
                iceRestartGateUntil = now.addingTimeInterval(
                    Double(RestartIceDecisions.iceRestartConvergenceWindowMs) / 1000.0)
                return nil
            }
            if let last = lastIceRestartAt,
               now.timeIntervalSince(last) * 1000 < Double(RestartIceDecisions.iceRestartDebounceMs) {
                return "debounced"
            }
            // Single-flight convergence window (port of Android's
            // IceRestartGate): while a prior attempt is still converging
            // (~7s measured on a clean handoff), an overlapping offer
            // resets the checklist and doubles the outage.
            if let gate = iceRestartGateUntil, now < gate {
                return "gated"
            }
            lastIceRestartAt = now
            iceRestartGateUntil = now.addingTimeInterval(
                Double(RestartIceDecisions.iceRestartConvergenceWindowMs) / 1000.0)
            return nil
        }
        if let refusal {
            // Answering side, flag on: an interface change inside the debounce or the gate still sends the request
            // (the gate guards against overlapping offers; this side makes none).
            if FastSwitchDecisions.requestStillSentInsideGate(
                flagOn: fastSwitchOn, initiator: isInitiator, reason: reason,
                peerUsesRequest: peerNegotiated()?.useRestartIceRequest == true) {
                log?("restart_ice fast=1 role=responder \(refusal)=1 request=1")
                peerConnection?.primeIceRestart()
                guard !intentionalShutdown, recipientId == rid else { return }
                let accepted = await restartRequestDelivery().start()
                log?("restart_ice req_sent=\(accepted ? 1 : 0) reason=\(reason)")
                return
            }
            log?("restart_ice \(refusal)=1 reason=\(reason)")
            return
        }
        onRestartAttemptStarted?()

        // The peer asked again while our restart offer is still unanswered: that offer, not a new one.
        if peerAction == .resendInflight, let offer = inflightOffer, let rid = recipientId {
            adoptFastSwitchTrigger(fast: true, trigLabel: FastSwitchDecisions.peerRequestTrigLabel)
            log?("restart_ice fast=1 trig=\(FastSwitchDecisions.peerRequestTrigLabel) resend=1")
            let delivered = await callingApi.sendIceRestartOffer(
                recipientId: rid, sdp: offer.sdp, capabilities: offer.capabilities,
                onParkDelivery: makeFastParkDelivery(
                    sdp: offer.sdp, capabilities: offer.capabilities, recipientId: rid,
                    connection: offer.connection))
            if delivered {
                noteFastSwitchSent()
                startFastSwitchProbeFallback()
            } else {
                let parkUntil = Date().addingTimeInterval(RestartIceDecisions.restartOfferParkTimeoutSec)
                restartIceDebounceLock.withLock { iceRestartGateUntil = parkUntil }
            }
            return
        }

        // Faster switch (flag `calls.ice_fastswitch`): the interface-change restart reuses the
        // ICE servers the connection already holds. There is no separate priming call: the one
        // restart offer below is created at once (no probe await any more) and applying it
        // starts gathering while the send waits for the signalling socket, so exactly one
        // restart offer exists per trigger. Everything else keeps the probe below.
        let cachedServers = FastSwitchDecisions.usesCachedServersForRestart(
            flagOn: fastSwitchOn, reason: reason, forceProbe: forceProbe,
            peerRequestBypass: peerAction == .bypassGates)
        // Only an ACCEPTED interface-change restart (past the debounce and the gate) adopts the
        // trigger stamp and replaces a pending fallback; a refused one leaves both alone.
        if reason == FastSwitchDecisions.interfaceChangeReason { adoptFastSwitchTrigger(fast: fastSwitchOn) }
        if peerAction == .bypassGates {
            adoptFastSwitchTrigger(fast: true, trigLabel: FastSwitchDecisions.peerRequestTrigLabel)
            log?("restart_ice fast=1 trig=\(FastSwitchDecisions.peerRequestTrigLabel) bypass=1")
        }
        if cachedServers {
            log?("restart_ice fast=1 probe=0 cached=1")
        }

        // N6 (network-resilience-max, this task) — re-evaluate relay
        // reachability + the WSS-TURN bridge on EVERY ICE restart, proactive
        // (W-PROACTIVEHANDOFF, a real interface change) or reactive (the
        // ICE-failed-recovery watchdog above) — both trigger paths funnel
        // through this one method, already single-flighted by the
        // debounce/gate check just above (this point in the method is only
        // ever reached once per genuine restart attempt).
        //
        // Same re-evaluation call SETUP does (`relayIceServers(from:)`:
        // re-probe every relay's UDP STUN RTT, reorder by latency, and
        // insert the WSS-bridge ICE server only when the probe round came
        // back empty — W-RELAYGATE's "no positive evidence direct UDP
        // works" gate), applied to the LIVE PeerConnection via
        // `setConfiguration` (`QAudionPeerConnection.updateIceServers`)
        // BEFORE the restart offer / local re-gather below: libwebrtc only
        // hands new ICE servers to the NEXT gathering session, which is
        // exactly the one this restart creates. It also makes a
        // `relay-fleet-changed` restart actually move off the departed
        // relay (AppState refreshes the bundle right before calling this).
        //
        // Review hardening (see `refreshIceServersForRestart`): bounded by
        // the probe's own ~1.2 s budget (cached credentials only — never
        // the 15 s credentials HTTP fetch on a network mid-handover), a
        // running bridge is REUSED rather than replaced, and nothing is
        // started or applied for a call that ended meanwhile.
        //
        // After the await: a hangup, a replaced PeerConnection, or a
        // PEER-driven restart offer applied while this side was probing
        // (old builds that still offer from the responder, or a crossing
        // initiator offer on the request-first path) all make this attempt
        // redundant — sending our own offer/request on top would restart
        // ICE a second time and reset the checks that are already
        // converging. The single-flight gate armed above stays armed, so the
        // watchdog still backs off while that other restart converges.
        if !cachedServers, let liveConnection = peerConnection {
            let remoteRestartsBefore = restartIceDebounceLock.withLock { remoteRestartOffersApplied }
            await refreshIceServersForRestart(on: liveConnection)
            guard !intentionalShutdown, peerConnection === liveConnection else { return }
            let remoteRestartsAfter = restartIceDebounceLock.withLock { remoteRestartOffersApplied }
            if remoteRestartsAfter != remoteRestartsBefore {
                log?("restart_ice skip=1 peer=1")
                return
            }
        }

        // W-RESPONDERREQFIRST (2026-08-30) — the RESPONDER asks the
        // offering leg to drive the fresh offer (`restart_ice_request`)
        // whenever the peer negotiated `restart-ice-req-v1`, instead of
        // shipping an offer of its own. W-RESPONDERRESTART's "both roles
        // offer" held only against iOS's own receive path: Android's
        // mid-call offer pump applies a crossing offer ONLY on the
        // responder (`!activeAsInitiator`) and its ring layer suppresses
        // the same call_incoming as a stale replay — so a responder offer
        // toward an Android initiator is discarded on arrival, and a
        // simultaneous two-sided handoff becomes offer-glare where BOTH
        // offers die (live: call 9df47801, 2026-08-30 — initiator stuck
        // CHECKING for minutes, responder convinced it recovered).
        // Request-first also removes the glare by construction: exactly
        // one leg ever authors restart offers. The fresh-offer path below
        // remains as the fallback for peers that never advertised the
        // request capability (old builds), where the receive paths that
        // DO accept responder offers are the only recovery there is.
        if !isInitiator, peerNegotiated()?.useRestartIceRequest == true {
            // W-RESPONDERPRIME (2026-09-05) — this branch never builds its
            // own offer (that is the point of request-first), so nothing
            // here previously started local candidate re-gathering before
            // the peer's own restart offer arrives. Prime it now, in
            // parallel with the request, so gathering runs WHILE that
            // round trip is in flight — see `primeIceRestart`'s own doc for
            // why this needed a genuine native call rather than the
            // `createOffer`-constraint substitute used elsewhere in this
            // method.
            peerConnection?.primeIceRestart()
            // The awaits above may have outlived the call: never start a runner for a closed one.
            guard !intentionalShutdown, recipientId == rid else { return }
            let reqSent: Bool
            if fastSwitchOn {
                // Written only on an authenticated socket, confirmed or re-sent (see `RestartRequestDelivery`).
                reqSent = await restartRequestDelivery().start()
            } else {
                reqSent = await callingApi.sendRestartIceRequest(recipientId: rid)
            }
            log?("restart_ice req_sent=\(reqSent ? 1 : 0) reason=\(reason)")
            return
        }
        guard let pc = peerConnection else { return }
        // `audioOnly: true` here does NOT mean "drop video on restart" —
        // it only gates `createOffer`'s BUG2 pre-allocation of an EMPTY
        // sendrecv video transceiver when none exists yet. By the time a
        // restart can happen the call is already connected, so this PC's
        // transceivers (video included, if the call has video) are
        // whatever the ORIGINAL negotiation already established; that
        // existing state, not this flag, is what `createOffer` renegotiates
        // around — exactly the same as every other renegotiation path in
        // this class (e.g. `upgradeToVideo`) reusing the same `pc`. Android
        // mirrors this: its restart `createOffer(pc, iceRestart=true)` has
        // no audio/video distinction at all.
        let offerSdp: String? = await withCheckedContinuation { cont in
            pc.createOffer(audioOnly: true, iceRestart: true) { result in
                switch result {
                case .success(let sdp): cont.resume(returning: sdp)
                case .failure: cont.resume(returning: nil)
                }
            }
        }
        guard let sdp = offerSdp else {
            log?("restart_ice create_offer_failed=1 reason=\(reason)")
            return
        }
        // W-RESTARTANSWERLATCH — the W418 one-shot answer latch was armed by
        // the ORIGINAL call_answer and, unlike the video-upgrade path (which
        // resets it when it creates its renegotiation offer), nothing reset
        // it here: the peer's answer to THIS restart offer was silently
        // swallowed by tryAcquireAnswerSlot(), the PC stayed in
        // have-local-offer forever, the peer's new-generation candidates
        // could never pair, and the call died at the end of the ICE grace —
        // the exact "peer changed network and the call never recovered"
        // failure. Re-open the slot the moment a restart offer exists;
        // duplicate dispatches of the restart answer itself are still
        // deduped because the first apply re-arms the latch.
        hasAppliedRemoteAnswer = false
        log?("restart_ice offer_created=1 answer_slot_reopened=1 reason=\(reason)")
        // W-RESTARTOFFERPARK — `sendIceRestartOffer` owns the send+park
        // budget end to end (BCryptoCallingApiImpl, up to 45s under the
        // server's 60s disconnect-grace ceiling); this call does not block
        // on the park itself finishing beyond that method's own 5s
        // fast-path attempt.
        var parkDelivery: (@Sendable () async -> Void)? = nil
        if FastSwitchDecisions.parkedResendMintsNewOffer(cachedServers: cachedServers) {
            parkDelivery = { [weak self] in
                await self?.restartIce(
                    reason: reason + RestartIceDecisions.parkedResendReasonSuffix)
            }
        } else {
            // Fast path: on socket recovery re-send THIS offer (no second offer is made), then do what an
            // immediate send does: log trigger -> sent from the original trigger and arm the
            // fallback, unless the call ended or the connection was replaced meanwhile.
            let capabilities = advertisedCapabilitiesFilter(CallCapabilities.localCaps())
            let offerConnectionId = ObjectIdentifier(pc)
            restartIceDebounceLock.withLock {
                inflightRestartOffer = InflightRestartOffer(
                    sdp: sdp, capabilities: capabilities, connection: offerConnectionId,
                    slotGeneration: answerSlotGeneration)
            }
            parkDelivery = makeFastParkDelivery(
                sdp: sdp, capabilities: capabilities, recipientId: rid, connection: offerConnectionId)
        }
        if !cachedServers { restartIceDebounceLock.withLock { inflightRestartOffer = nil } }
        let sent = await callingApi.sendIceRestartOffer(
            recipientId: rid,
            sdp: sdp,
            capabilities: advertisedCapabilitiesFilter(CallCapabilities.localCaps()),
            // W-PARKFRESHOFFER — if the send parks, the delivery re-runs
            // restartIce so the wire carries an offer minted at delivery
            // time, never the (by then stale) `sdp` above. The suffix
            // exempts the continuation from the debounce and the gate.
            // Fast path (flag on, interface change): nil, so the park re-sends THIS offer,
            // already applied locally, and no second createOffer(iceRestart) exists.
            onParkDelivery: parkDelivery
        )
        if !sent {
            // W-ICERESTARTGATE — the attempt parked: extend the single-
            // flight window across the whole park budget so no second
            // attempt overlaps the deferred continuation (Android extends
            // to RESTART_OFFER_PARK_BUDGET_MS the same way).
            let parkUntil = Date().addingTimeInterval(
                RestartIceDecisions.restartOfferParkTimeoutSec)
            restartIceDebounceLock.withLock { iceRestartGateUntil = parkUntil }
        }
        log?("restart_ice sent=\(sent ? 1 : 0) reason=\(reason)")
        if sent, reason == FastSwitchDecisions.interfaceChangeReason || peerAction == .bypassGates {
            noteFastSwitchSent()
            if cachedServers { startFastSwitchProbeFallback() }
        }
    }

    /// D6 (2026-09-28, TURN-stuck-on-P2P fix, owner-requested) — watches
    /// `P2pProbeDecisions` every `p2pProbePollIntervalSec` while ICE stays
    /// CONNECTED/COMPLETED, and fires ONE probing `restartIce` the moment
    /// all of its preconditions hold. Started from the same CONNECTED/
    /// COMPLETED branch as `startVideoStatsTelemetry`; idempotent —
    /// re-entry invalidates the previous timer, and the gate's own
    /// `p2pProbeAttempted` latch means a call that already probed just
    /// stops on the first tick every time this is re-armed by a later
    /// CONNECTED/COMPLETED flap.
    ///
    /// This does NOT implement its own ICE-restart mechanics — it only
    /// decides *when* to call the existing, already-shipped `restartIce`
    /// (the same offerer-side fresh-offer path a network-change handoff
    /// uses), so DTLS/SRTP, FrameCryptor keys, the DataChannel and
    /// `AudioSdpPolicy` are untouched by this feature, exactly like every
    /// other `restartIce` caller.
    private func startP2pProbeWatch() {
        if p2pProbeAttempted { return }
        p2pProbeTimer?.invalidate()
        let timer = Timer(timeInterval: Self.p2pProbePollIntervalSec, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            self.evaluateP2pProbeTick(timer: t)
        }
        RunLoop.main.add(timer, forMode: .common)
        p2pProbeTimer = timer
    }

    private func evaluateP2pProbeTick(timer: Timer) {
        guard lastIceConnectionState == .connected || lastIceConnectionState == .completed else {
            timer.invalidate()
            return
        }
        if p2pProbeAttempted || intentionalShutdown {
            timer.invalidate()
            return
        }
        let nowMs = Self.nowMs()
        let renegotiating: Bool = restartIceDebounceLock.withLock {
            if let gate = iceRestartGateUntil, Date() < gate { return true }
            return false
        }
        // D6 — iOS has no ICE-layer FORCE_WS equivalent to Android's
        // `TransportPreferences.Mode.FORCE_WS`: the sealed-frame WS-relay
        // bypass is architecturally separate from the RTCPeerConnection
        // this gate restarts (see `P2pProbeDecisions.Input`'s kdoc), so this
        // is always `false` here.
        let input = P2pProbeDecisions.Input(
            isInitiator: isInitiator,
            pairKind: P2pProbeDecisions.effectivePairKind(committed: _routeTierDwell.committed,
                                                          latestSelected: latestSelectedPairTier()),
            relayPairSinceMs: relayPairSinceMs,
            nowMs: nowMs,
            peerSentNonRelayCandidate: peerSentNonRelayCandidateThisCall,
            lastDisconnectOrFailedAtMs: lastIceBadAtMs,
            transportForcesTurn: transportPlan.icePolicy == .relay,
            transportForcesWs: false,
            renegotiationInProgress: renegotiating,
            callActive: !intentionalShutdown,
            alreadyProbedThisCall: p2pProbeAttempted,
            killSwitchActive: p2pProbeKillSwitchProvider?() ?? false
        )
        guard P2pProbeDecisions.shouldProbe(input) else { return }
        p2pProbeAttempted = true
        timer.invalidate()
        let startMs = nowMs
        log?("w-p2pprobe start")
        Task { [weak self] in
            await self?.restartIce(reason: "p2p-probe")
            await self?.launchP2pProbeResultTelemetry(startMs: startMs)
        }
    }

    /// D6 — logs the probe's outcome without ever acting on it: the gate
    /// must never itself cause a downgrade, so this is pure observation.
    /// Waits a fixed, generous settle budget (`p2pProbeResultSettleSec`) for
    /// the restart to converge and `resolveAndApplyRouteTier` (already
    /// triggered again by the restart's own CONNECTED transition) to
    /// produce a fresh classification, then reports:
    ///   - `result=direct` — the restart moved the call off the relay pair;
    ///   - `result=relay`  — ICE reconnected but the pair is still relay
    ///     (not a failure — a single attempt is intentional; see
    ///     `P2pProbeDecisions`'s kdoc for why NAT-symmetric peers should not
    ///     be retried);
    ///   - `result=failed` — ICE never made it back to CONNECTED/COMPLETED
    ///     in the settle budget.
    /// No IPs, no full ids — only candidate-pair TYPE and elapsed ms, per
    /// this task's own privacy rule.
    private func launchP2pProbeResultTelemetry(startMs: Int64) async {
        try? await Task.sleep(nanoseconds: UInt64(Self.p2pProbeResultSettleSec * 1_000_000_000))
        let elapsed = Self.nowMs() - startMs
        guard lastIceConnectionState == .connected || lastIceConnectionState == .completed else {
            log?("w-p2pprobe result=failed ms=\(elapsed)")
            return
        }
        let label = _routeTierDwell.committed == .relay ? "relay" : "direct"
        log?("w-p2pprobe result=\(label) ms=\(elapsed)")
    }

    /// W-OFFERGLARE — apply an incoming restart-offer `call_offer` for
    /// THIS already-connected call (same call_id, a NEW SDP body — the
    /// initiator's `restartIce` fresh offer). `AppState`'s `call_incoming`
    /// handler routes here INSTEAD OF `handleIncomingWebRtcOffer`'s
    /// "always build a fresh controller" path, which would discard this
    /// live call's entire PQC/audio/video state.
    ///
    /// SIGNALING-LOCK REENTRANCY CHECK (2026-08-25) — Android's
    /// `handleRemoteOffer` paid for this exact lesson live: the glare
    /// rollback is done INLINE, never via a helper that re-acquires
    /// `signalingMutex`, because Kotlin's coroutine `Mutex` is NOT
    /// reentrant and a nested `withLock` there deadlocks the call forever
    /// (see that method's own kdoc, `PeerConnectionHolder.kt`). Before
    /// writing the rollback call below, `QAudionPeerConnection.swift` was
    /// read in full for iOS's own analog of that lock. FINDING: this class
    /// holds NO app-level serializing lock/actor around its SDP operation
    /// sequence AT ALL — `createOffer`/`setRemoteOffer`/`createAnswer`/
    /// `rollbackLocalOffer` are thin completion-handler wrappers directly
    /// over `RTCPeerConnection`'s OWN native signaling-thread
    /// serialization, with no NSLock/DispatchQueue/actor wrapping the
    /// CALL CHAIN of "read state, decide, act" the way Android's
    /// `signalingMutex.withLock { ... }` wraps `handleRemoteOffer`'s
    /// entire body. The NSLock-guarded flags this file DOES use for the
    /// analogous class of race (`answerLock`/`hasAppliedRemoteAnswer`,
    /// `shutdownLock`/`intentionalShutdown`) are, by this codebase's own
    /// established convention, held ONLY for a synchronous test-and-set
    /// and released BEFORE any `await` — never spanning an SDP operation —
    /// which structurally rules out the reentrancy bug class Android hit,
    /// rather than requiring an "inline vs. helper" workaround to dodge
    /// it. This method follows that same discipline: it calls
    /// `pc.rollbackLocalOffer` / `pc.setRemoteOffer` / `pc.createAnswer`
    /// DIRECTLY, introduces no new lock of its own, and therefore cannot
    /// re-enter anything already held by its caller (the plain
    /// `DispatchQueue.main.async`-hopped WS handler closure in AppState —
    /// not a lock, just serial main-actor dispatch, which this `async`
    /// method suspends across normally, exactly like every other
    /// controller method already does).
    public func applyRemoteRestartOffer(sdp: String) async {
        guard let pc = peerConnection, let rid = recipientId else {
            log?("restart_offer_apply dropped=1 reason=noPeerConnection")
            return
        }
        guard sdp != lastAppliedRemoteRestartSdp else {
            log?("restart_offer_apply dropped=1 reason=duplicate")
            return
        }
        let localState: RestartIceDecisions.LocalSignalingState
        switch pc.signalingState {
        case .some(.stable):         localState = .stable
        case .some(.haveLocalOffer): localState = .haveLocalOffer
        default:                     localState = .other
        }
        switch RestartIceDecisions.resolveIncomingOffer(signalingState: localState, isInitiator: isInitiator) {
        case .initiatorIgnoreKeepPendingOffer:
            log?("restart_offer_apply glare=1 verdict=initiator_wins")
        case .ignoreUnexpectedState:
            log?("restart_offer_apply dropped=1 reason=unexpectedState")
        case .responderRollbackThenApply:
            log?("restart_offer_apply glare=1 verdict=responder_rollback")
            // W-SILENTPATHDEATH — real SDP work is about to happen on THIS
            // side too (rollback + setRemoteOffer + createAnswer, a real
            // round trip): extend the base W-ICEGRACE grace here as well,
            // mirroring `restartIce`'s own call on the offering side. Fires
            // on whichever role actually ends up doing the work — this
            // branch can be reached by either role (see
            // `RestartIceDecisions.resolveIncomingOffer`'s kdoc: an
            // initiator can land here too on a genuine glare loss, though
            // that never happens for the initiator by construction).
            onRestartAttemptStarted?()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                pc.rollbackLocalOffer { _ in cont.resume() }
            }
            await applyRestartOfferAndAnswer(pc: pc, sdp: sdp, recipientId: rid)
        case .applyNormally:
            onRestartAttemptStarted?()
            await applyRestartOfferAndAnswer(pc: pc, sdp: sdp, recipientId: rid)
        }
    }

    /// Second half of `applyRemoteRestartOffer`: set the (possibly
    /// post-rollback) remote offer, create the answer, ship it back.
    /// Extracted so both the glare and non-glare branches above share one
    /// copy. `hasVideo: true` unconditionally on `createAnswer` mirrors
    /// this class's OWN `createOffer`'s unconditional
    /// `"OfferToReceiveVideo": "true"` mandatory constraint (see
    /// `QAudionPeerConnection.createOffer`) — on a RENEGOTIATION the
    /// actual negotiated direction is governed by the already-established
    /// transceivers, not by this legacy constraint, so it is not read as
    /// "this restart turns video on".
    private func applyRestartOfferAndAnswer(pc: QAudionPeerConnection, sdp: String, recipientId: String) async {
        let setOk: Bool = await withCheckedContinuation { cont in
            pc.setRemoteOffer(sdp: sdp) { err in cont.resume(returning: err == nil) }
        }
        guard setOk else {
            log?("restart_offer_apply set_remote_failed=1")
            return
        }
        // W-ICELATEQUEUE — the restart offer's fresh candidates may have
        // raced it over the WS; drain whatever queued during the SRD.
        drainPendingRemoteIce()
        lastAppliedRemoteRestartSdp = sdp
        // N6 review fix — see `remoteRestartOffersApplied`.
        restartIceDebounceLock.withLock { remoteRestartOffersApplied += 1 }
        // The peer's offer is what this side's restart request asked for.
        restartRequestDelivery().peerOfferArrived()
        let answerSdp: String? = await withCheckedContinuation { cont in
            pc.createAnswer(hasVideo: true) { result in
                switch result {
                case .success(let s): cont.resume(returning: s)
                case .failure: cont.resume(returning: nil)
                }
            }
        }
        guard let answer = answerSdp else {
            log?("restart_offer_apply create_answer_failed=1")
            return
        }
        do {
            // W-SETUPRETRY's ladder is a no-op post-connection (see
            // `sendIceRestartOffer`'s kdoc for the same reasoning applied
            // to the offer side) — sent once, best-effort. The robustness
            // net here is the OFFERER's own recovery watchdog: if this
            // answer is lost, ICE stays bad on the initiator's side and
            // its watchdog re-fires `restartIce` on its backed-off settle
            // cadence, exactly mirroring how Android's watchdog loop (not
            // a dedicated answer-retry) is what actually makes a lost
            // restart-answer self-heal there too.
            try await callingApi.sendCallAnswer(
                recipientId: recipientId,
                sdp: answer,
                capabilities: advertisedCapabilitiesFilter(CallCapabilities.localCaps()),
                hasVideo: true
            )
            log?("restart_offer_apply answered=1")
        } catch {
            log?("restart_offer_apply send_answer_failed=1")
        }
    }

    // MARK: - Capability handshake (commit 540b79c0 parity)

    /// Forward the peer's `capabilities` array (extracted from the
    /// raw `call_offer` / `call_answer` / `call_incoming` envelope
    /// data dictionary) to the underlying peer connection for caching.
    ///
    /// `peer` is `nil` when the field is absent from the envelope —
    /// that's a legacy peer and the negotiated `useSFrame` will be
    /// `false` (no SFrame). Idempotent — calling twice in a row
    /// (e.g. duplicate call_answer like W418) is a no-op semantically.
    ///
    /// **Wiring** (AppState side, mirrors Kotlin
    /// `CallSetupHandler.onCallOfferEvent`):
    /// ```swift
    ///   ws.registerHandler(type: "call_offer") { _, data in
    ///       let caps = data["capabilities"] as? [String]
    ///       webRtcController.acceptPeerCapabilities(caps)
    ///       …
    ///   }
    /// ```
    public func acceptPeerCapabilities(_ peer: [String]?) {
        peerConnection?.acceptPeerCapabilities(peer)
        // W-NATIVESRTPDIAG (this task) — one-shot, remote-visible summary of
        // the three distinct "is native SRTP a thing on this call" questions,
        // for EVERY call (not gated on any of them being true): whether THIS
        // build/device would use it at all (``isNativeSrtpEnabledLocally``,
        // the compiled switch or the debug override), whether the PEER's raw
        // advertised list says it can too (before intersection), and whether
        // the two sides actually agreed (the intersection). Distinguishing
        // "enabled locally but peer doesn't have it" from "peer has it but we
        // don't" from "both do but something else emptied the intersection"
        // is exactly the split a silent-call
        // archaeology session on this feature would otherwise have to
        // reconstruct from absence of evidence.
        if !didLogNativeSrtpCallStartSummary, let negotiated = peerNegotiated() {
            didLogNativeSrtpCallStartSummary = true
            let enabledLocally = CallCapabilities.isNativeSrtpEnabledLocally
            let announcedByPeer = negotiated.peerRawTags.contains(CallCapabilities.audioSrtpV1)
            let negotiatedSrtp = negotiated.useAudioSrtp
            log?("audiosrtp summary local=\(enabledLocally ? 1 : 0) peer=\(announcedByPeer ? 1 : 0) negotiated=\(negotiatedSrtp ? 1 : 0)")
        }
        // WIRE_SPEC §8.7 / .legacy-latch fix — UPWARD re-evaluation only.
        // The AES-256 fail-close path (ensureVideoSealer) latches
        // `videoSealer = .legacy` when the caps known AT THAT MOMENT don't
        // advertise sframe-aes256-v1 (e.g. a caps-less duplicate envelope
        // negotiated an empty tag set first). Before this fix the latch was
        // permanent until closeSynchronously: a LATER caps update that DOES
        // satisfy the AES-256 requirement left the receiver cryptor
        // attached-but-unkeyed and discardFrameWhenCryptorNotReady dropped
        // every inbound frame — permanent black video. Clear the latch and
        // let ensureVideoSealerInternal below re-run the pick ONLY when the
        // fresh negotiation would now select the native path (useSFrame AND
        // the AES-256 gate satisfied). Strictly an upgrade: a peer that
        // still does NOT advertise aes256 keeps the fail-closed .legacy
        // latch (never auto-downgrade — downgrades stay explicit/close-only,
        // and a `.native` pick is never touched).
        if case .legacy = videoSealer,
           let negotiated = peerNegotiated(),
           negotiated.useSFrame,
           !CallCapabilities.v4SFrameAes256Enabled || negotiated.useSFrameAes256 {
            let tags = negotiated.agreedTags
            print("[WebRtcCallController] .legacy latch CLEARED — caps update satisfies the video-sealer requirements (agreed=\(tags)); re-running pipeline pick")
            videoSealer = nil
        }
        // W539 — opportunistic install: if the PQC key is already
        // present (typical on responder path where the PQC handshake
        // ran BEFORE the WebRTC offer applied), install the native
        // cryptor now. On the caller path the key arrives later
        // via the pqcSessionKey didSet which also calls this.
        _ = ensureVideoSealerInternal()
        // F-02 — the re-run above may have installed the native cryptor after an
        // earlier evaluation fail-closed the lane. Lift the latch only once the
        // pick actually landed on `.native`: reopening on the strength of the caps
        // alone would send the frames before the cryptor exists.
        if case .native = videoSealer {
            peerConnection?.reopenVideoAfterE2eeAgreed()
        }
        // IOS-C4b — opportunistic install, same reasoning as the video
        // cryptor above: on the responder path the PQC key can already be
        // held by the time the peer's caps arrive.
        installAudioSrtpIfPossible()
    }

    // MARK: - WIRE_SPEC §8.7 v1.2 — rekey sender-switch gate

    /// Snapshot the `media` gate's CURRENT object reference under
    /// `txHoldLock`. This class is `@unchecked Sendable` and genuinely
    /// multi-threaded (rekeys arm from the WebRTC signalling thread while
    /// `closeSynchronously()` can reassign `videoSwitchGate`/
    /// `audioSwitchGate` to fresh instances from @MainActor teardown) — so
    /// reading the `var` property itself needs the same lock discipline as
    /// `_videoTxHoldTimeoutTask`, independent of `RekeySwitchGate`'s own
    /// internal NSLock (which only protects ITS state, not this class's
    /// reference to it). Once a valid reference is captured here, calling
    /// its own thread-safe `arm`/`attemptSwitch`/`currentPendingEpoch` needs
    /// no further lock — `RekeySwitchGate` already serializes those itself.
    private func switchGate(for media: String) -> RekeySwitchGate {
        txHoldLock.lock()
        defer { txHoldLock.unlock() }
        return (media == "audio") ? audioSwitchGate : videoSwitchGate
    }

    /// After installing a REKEYED (`epoch > 0`) key for `media`, arm the
    /// matching `RekeySwitchGate`, ask the app layer to announce readiness
    /// (`onRekeyReady`), and race the SAME 2s signal-not-kill timeout this
    /// file already uses for the video TX-hold (`beginVideoTxHold` above —
    /// same `Task { try? await Task.sleep(nanoseconds: 2_000_000_000) }`
    /// idiom) against the peer's own `call_media_ready`. Whichever side
    /// wins calls `attemptRekeySwitch` — idempotent, so the loser's call
    /// is a harmless no-op. Never called for `epoch == 0` (the original
    /// first-key-of-a-call behavior stays an immediate, ungated switch —
    /// see the two call sites below).
    private func armRekeySwitch(media: String, epoch: Int32) {
        let gate = switchGate(for: media)
        gate.arm(epoch)
        onRekeyReady?(media, epoch)
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.attemptRekeySwitch(media: media, epoch: epoch)
        }
        // txHoldLock-guarded append — see switchGate's doc for why this
        // array needs the same lock as the gate references: it is mutated
        // from whichever thread arms a rekey AND cleared from
        // closeSynchronously()'s @MainActor teardown. Entries are only
        // pruned in bulk at teardown, not per-completion — this file has no
        // cheap "has this Task finished" check for a non-throwing
        // `Task<Void, Never>`, and RekeySwitchGate's own idempotency makes a
        // stale entry harmless (its eventual fire is a no-op), so the array
        // is bounded by "rekeys this call", not by anything unbounded.
        txHoldLock.lock()
        rekeySwitchTimeoutTasks.append(task)
        txHoldLock.unlock()
    }

    /// Attempt to switch THIS device's own `media` sender to `epoch`,
    /// honoring `RekeySwitchGate`'s idempotent exact-epoch match. Called
    /// from both sides of the race: this file's own 2s timeout task above,
    /// and AppState's inbound `call_media_ready` handler (only once it has
    /// confirmed `epoch` is the one this gate is actually waiting on — see
    /// `rekeySwitchGateArmedEpoch(media:)` below). Returns `false` for a
    /// stale, premature, or already-switched epoch — a legitimate no-op,
    /// not an error.
    @discardableResult
    public func attemptRekeySwitch(media: String, epoch: Int32) -> Bool {
        let gate = switchGate(for: media)
        guard gate.attemptSwitch(epoch) else { return false }
        let slot = epoch % 16
        if media == "audio" {
            peerConnection?.nativeAudioCryptor?.switchSender(slot: slot)
        } else {
            peerConnection?.nativeVideoCryptor?.switchSender(slot: slot)
        }
        return true
    }

    /// The epoch `media`'s `RekeySwitchGate` is currently armed for, or
    /// `-1` if `arm` has never been called this call. AppState MUST check
    /// this equals the received `key_epoch` BEFORE calling
    /// `attemptRekeySwitch` — a `call_media_ready` with `key_epoch > 0` is
    /// NOT by itself proof this is the rekey-ready this controller is
    /// waiting on (e.g. a legacy/self-heal reannounce could in principle
    /// carry a live nonzero epoch for an unrelated reason); only an EXACT
    /// match against the currently-armed epoch means fall through to the
    /// dedicated rekey handling instead of the pre-existing epoch-0-style
    /// path. This is the specific check Android's final review added after
    /// catching a bug of exactly this shape.
    public func rekeySwitchGateArmedEpoch(media: String) -> Int32 {
        switchGate(for: media).currentPendingEpoch()
    }

    // MARK: - W-CRYPTORQUEUE (2026-09-27) — off-thread native sender-cryptor attach

    /// Serializes every native sender-cryptor attach this controller makes
    /// (video AND audio) off whichever thread triggered it.
    ///
    /// Root cause this closes (watchdog 0x8BADF00D, iOS TestFlight
    /// 1.0.1187, main thread blocked 10s in `RtpSenderProxy::track()`,
    /// 2026-09-27): `RTCFrameCryptor(factory:rtpSender:...)`'s init calls
    /// `sender.track()`, which `WebRTCMethodCall` marshals onto the WebRTC
    /// signalling thread and blocks the CALLING thread on `Event::Wait`
    /// (no timeout) until the signalling thread services it.
    /// `retryVideoSenderCryptorAttachIfNeeded`/`installAudioSrtpIfPossible`
    /// used to call `attachSender` straight from whichever thread reached
    /// `ensureVideoSealer`: the app's own MainActor (`pqcSessionKey`
    /// didSet, via `AppState.forwardPqcSessionKeyToController`) OR the
    /// signalling thread itself (`didReceiveRemoteVideoReceiver`/
    /// `didReceiveNativeAudioSrtpReceiver`, and the `ensureVideoSealer`
    /// rekey branch reached from either). Two entries racing from each side
    /// — one blocked on the marshal, holding `NativeVideoFrameCryptor.lock`
    /// (before this task's other `lock`-scoping fix), the other stuck on
    /// that same lock from INSIDE a SetRemoteDescription still running on
    /// the signalling thread — is a lock-order inversion: neither side can
    /// ever make progress, and the main-thread half of it is exactly what
    /// MetricKit's symbolicated stack showed.
    ///
    /// Running the attach here instead means the CALLING thread (MainActor
    /// or signalling) never blocks on the marshal at all — `.async` returns
    /// immediately — and the only thread that ever waits on
    /// `Event::Wait` is this queue's own worker, which neither MainActor
    /// nor the signalling thread needs serviced to make progress. One
    /// shared serial queue for both media kinds preserves this class's
    /// existing "whichever trigger fires last wins" ordering (video and
    /// audio installs were never ordered against each other to begin with —
    /// they use separate `RekeySwitchGate`s and separate native cryptors —
    /// so FIFO-behind-each-other here is a strictly stronger guarantee than
    /// before, not a new constraint).
    private let cryptorAttachQueue = DispatchQueue(label: "qaudion.webrtc.cryptor-attach")

    /// IOS-C4b (2026-08-26) — install/rekey the native SRTP audio path the
    /// moment BOTH the peer's negotiated capabilities (`audioSrtpV1` in the
    /// intersection) AND a 32-byte PQC session key are available. Mirrors
    /// `ensureVideoSealerInternal` exactly: called from the SAME two trigger
    /// sites (`pqcSessionKey` didSet, `acceptPeerCapabilities`) plus the
    /// `didReceiveNativeAudioSrtpReceiver` opportunistic-install call —
    /// whichever of the three fires last completes the activation.
    /// Idempotent: `QAudionPeerConnection.activateNativeAudioSrtp` only
    /// creates the mic track/cryptor once; repeat calls (rekey) just
    /// re-publish the key.
    ///
    /// W-AUDIOSENDERGATE (2026-08-27) — `activateNativeAudioSrtp` now
    /// honestly reports whether the native FrameCryptor actually attached
    /// (it used to silently claim success and enable the mic regardless —
    /// see its own doc for the live-call symptom that produced). The three
    /// opportunistic trigger sites above cover the common "not ready yet"
    /// case, but none of them specifically retries a genuine attach
    /// *failure* (a transient RTCFrameCryptor construction race) — this
    /// bounded retry closes that gap without inventing new call-state:
    /// `installAudioSrtpIfPossible` already re-checks every precondition
    /// and is safe to call from any thread (NativeAudioFrameCryptor's own
    /// NSLock, RTCRtpTransceiver access unchanged from the existing
    /// multi-trigger design).
    private func installAudioSrtpIfPossible(retriesRemaining: Int = 5) {
        // W-SRTPKEYFWDRACE (2026-08-29) — these two guards used to return
        // completely silently. Live evidence (calls 27f4fb2a/3b184c12,
        // iOS<->iOS): audio-srtp negotiated true on both legs yet this
        // function never produced a single "audiosrtp tx=1", nor a retry
        // line, nor an exhaustion line — proof it was bailing HERE, at one
        // of these two guards, every single time it was invoked, with zero
        // way to tell which one without exactly this kind of archaeology.
        // Mirrors Android's loud PQC_DIAG-style logging at every such gate.
        // Numeric-only fields (see `startAudioIOIfReady`'s gate=N precedent
        // in CallService.swift): the remote-log redactor drops any
        // word=word field or compound word that isn't a bare number.
        // Cheap, plain-Swift-property reads — no WebRTC proxy call — so
        // these stay synchronous on whatever thread triggered the install.
        guard let negotiated = peerNegotiated(), negotiated.useAudioSrtp else {
            print("audiosrtp install skip=1 reason=1")
            return
        }
        guard let frameKeys = currentFrameKeys() else {
            print("audiosrtp install skip=1 reason=2")
            return
        }
        guard let pc = peerConnection else { return }
        // W-CRYPTORQUEUE (this task) — everything from here on touches
        // WebRTC (rebindAudioReceiverCryptorPostNegotiation,
        // activateNativeAudioSrtp -> attachSender, the two
        // logNativeSrtp* diagnostics' proxied reads) and now runs on
        // `cryptorAttachQueue` instead of on whichever thread reached this
        // guard (MainActor via the `pqcSessionKey` didSet, or the WebRTC
        // signalling thread via `didReceiveNativeAudioSrtpReceiver` /
        // `acceptPeerCapabilities`). See `cryptorAttachQueue`'s own doc.
        cryptorAttachQueue.async { [weak self] in
            guard let self, self.peerConnection === pc else { return }
            self.installAudioSrtpOnQueue(pc: pc, keys: frameKeys, retriesRemaining: retriesRemaining)
        }
    }

    /// W-CRYPTORQUEUE — the WebRTC-touching body of `installAudioSrtpIfPossible`,
    /// always running on `cryptorAttachQueue`. See that method's doc for why,
    /// and `cryptorAttachQueue`'s own doc for the root cause this closes.
    private func installAudioSrtpOnQueue(pc: QAudionPeerConnection, keys: (send: Data, recv: Data), retriesRemaining: Int) {
        // W-AUDIORXPOSTNEG (2026-08-28) — this call site is reached only
        // once `negotiated.useAudioSrtp` is confirmed, which means the SDP
        // round that negotiated it has completed — the same "safe to
        // rebind" point the video path's post-negotiation rebind calls run
        // from. `didReceiveNativeAudioSrtpReceiver`'s own attach (fired
        // earlier, the moment the receiver track first appears) may have
        // bound against a pre-negotiation receiver object; re-binding here
        // is a no-op when it didn't (same receiver, cryptor already live)
        // and a real fix when it did. See NativeAudioFrameCryptor.
        // rebindReceiver's own doc for the live-call failure this closes.
        _ = pc.rebindAudioReceiverCryptorPostNegotiation()
        let epoch = pqcSessionKeyEpoch
        let slot = epoch % 16
        let attachStartedMs = Self.nowMs()
        let installed = pc.activateNativeAudioSrtp(
            sendKey: keys.send,
            recvKey: keys.recv,
            slot: slot,
            txSink: { [weak self] pcm in
                // W-CAPTURELIVE — this closure firing AT ALL is the real
                // signal: a genuinely dead capture never calls it, no
                // matter what `activateNativeAudioSrtp`'s own return value
                // claimed. See markNativeAudioCaptureLive's kdoc.
                self?.markNativeAudioCaptureLive()
                // PCM-TAP PARITY (TX/local mic) — mirrors Android's
                // `feedOwnerContinuity` wiring on `audioSrtpTxSink`. Tier 1
                // ("voce come chiave") is the only TX-side consumer; RX has
                // the larger consumer set (see the RX sink above).
                self?.onNativeAudioSrtpTxPcm?(pcm)
            },
            // W-AUDIOSENDDIAG — route the engine's decision line to the
            // remote log; the engine itself can only print().
            diag: { [weak self] line in self?.log?(line) }
        )
        let attachMs = Self.nowMs() - attachStartedMs
        if installed {
            print("[WebRtcCallController] IOS-C4b: native audio-srtp TX activated")
            print("audiosrtp tx=1")
            log?("cryattach media=audio ok=1 ms=\(attachMs)")
            // WIRE_SPEC §8.7 v1.2 — `activateNativeAudioSrtp` only installs
            // the key now (see its own updated doc); it no longer switches
            // the sender itself. Epoch 0 (this call's first audio key)
            // switches immediately — original, ungated behavior, unchanged.
            // Epoch > 0 (a live rekey) defers the switch until the peer's
            // `call_media_ready` for this exact epoch or a 2s timeout,
            // exactly like the video path below.
            if epoch > 0 {
                armRekeySwitch(media: "audio", epoch: epoch)
            } else {
                pc.nativeAudioCryptor?.switchSender(slot: slot)
                // W-CAPTURELIVE — only the FIRST activation of a call needs
                // this: a rekey (epoch > 0) is switching an already-proven
                // live sender, `armRekeySwitch` above already confirms that
                // switch on its own terms.
                armNativeAudioCaptureLiveCheck()
                // W-NATIVESRTPDIAG (this task) — one-shot diagnostics, ONLY
                // on this call's FIRST activation (epoch 0 — a rekey is not
                // "activation").
                logNativeSrtpActivationDiagnostics()
                logNativeSrtpAudioSdpSummary()
            }
        } else if retriesRemaining > 0 {
            print("[WebRtcCallController] IOS-C4b: native audio-srtp TX attach failed, retrying (\(retriesRemaining) left)")
            log?("cryattach media=audio ok=0 retry=\(retriesRemaining) ms=\(attachMs)")
            cryptorAttachQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.peerConnection === pc else { return }
                self.installAudioSrtpIfPossible(retriesRemaining: retriesRemaining - 1)
            }
        } else {
            print("[WebRtcCallController] IOS-C4b: native audio-srtp TX attach exhausted retries — mic stays muted this call")
            log?("cryattach media=audio ok=0 exhausted=1 ms=\(attachMs)")
        }
    }

    /// W-NATIVESRTPDIAG (this task) — one-shot, remote-visible snapshot of
    /// everything relevant to "did the native audio path actually come up
    /// cleanly": the selected transceiver's negotiated state, whether the
    /// sender track is enabled, whether the FrameCryptor key was installed
    /// by the time this line is emitted (this call site runs synchronously
    /// AFTER `activateNativeAudioSrtp` already installed it — see that
    /// method's own doc — so `keyok=0` here would itself be a bug), and
    /// the full `RTCAudioSession`/route state WebRTC's native audio unit is
    /// about to start against.
    ///
    /// `RTCRtpTransceiver.currentDirection:` — an out-param METHOD on this
    /// pinned SDK (the property form failed the CI simulator build); see the
    /// call site below.
    private func logNativeSrtpActivationDiagnostics() {
        var parts: [String] = []
        if let transceiver = peerConnection?.nativeAudioTransceiverForDiagnostics {
            parts.append("mid=\(transceiver.mid.isEmpty ? "none" : transceiver.mid)")
            parts.append("dir=\(transceiver.direction.rawValue)")
            // W-NATIVESRTPBUILDFIX (2026-09-26) — on this pinned SDK
            // `currentDirection` is the ObjC out-param METHOD
            // `-currentDirection:(RTCRtpTransceiverDirection *)`, not a
            // property (the CI simulator build rejected the property form).
            // It returns NO before the transceiver has a negotiated
            // direction; logged as -1 then.
            var currentDir = RTCRtpTransceiverDirection.inactive
            let hasCurrentDir = transceiver.currentDirection(&currentDir)
            let currentDirRaw: Int = hasCurrentDir ? Int(currentDir.rawValue) : -1
            parts.append("curdir=\(currentDirRaw)")
        }
        let senderTrackEnabled = peerConnection?.nativeAudioSender?.track?.isEnabled ?? false
        parts.append("senden=\(senderTrackEnabled ? 1 : 0)")
        // See this method's own doc — always expected to read 1 here; a 0
        // would mean `activateNativeAudioSrtp`'s own install-then-attach
        // ordering broke.
        let keyInstalled = peerConnection?.nativeAudioCryptor?.keyIsSet ?? false
        parts.append("keyok=\(keyInstalled ? 1 : 0)")

        // RTCAudioSession's own wrapper state — the fields WebRTC's native
        // audio unit itself is about to start against, distinct from the
        // app's manual AVAudioEngine session bookkeeping this task
        // deliberately does not touch (see this task's own scope note).
        let rtcSession = RTCAudioSession.sharedInstance()
        parts.append("cat=\(rtcSession.category)")
        parts.append("mode=\(rtcSession.mode)")
        parts.append("opts=\(rtcSession.categoryOptions.rawValue)")
        parts.append("active=\(rtcSession.isActive ? 1 : 0)")
        parts.append("manual=\(rtcSession.useManualAudio ? 1 : 0)")
        parts.append("audioen=\(rtcSession.isAudioEnabled ? 1 : 0)")

        // Route/hardware fields read off the plain AVAudioSession (same
        // proven-correct API `CallService.sampleWireThroughput`'s own
        // `audiosrtp hb=` line already uses for output ports/volume), rather
        // than guessing whether `RTCAudioSession` re-exposes each of these
        // under the identical name.
        let avSession = AVAudioSession.sharedInstance()
        let inPorts = avSession.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: "+")
        let outPorts = avSession.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: "+")
        parts.append("inp=\(inPorts.isEmpty ? "none" : inPorts)")
        parts.append("outp=\(outPorts.isEmpty ? "none" : outPorts)")
        parts.append("inavail=\(avSession.isInputAvailable ? 1 : 0)")
        parts.append("sr=\(Int(avSession.sampleRate))")
        parts.append("iobufms=\(Int(avSession.ioBufferDuration * 1000))")

        log?("audiosrtp activation " + parts.joined(separator: " "))
    }

    /// W-NATIVESRTPDIAG (this task) — one-shot, sanitized summary of the
    /// negotiated audio m=section (see ``AudioSdpSummary`` for exactly what
    /// it reads and why nothing sensitive can appear in it). Reads the
    /// CURRENT local description: by the time this runs (this call's first
    /// native-SRTP activation), a full offer/answer round has already
    /// completed on both roles, so `localDescription` reflects the final
    /// negotiated state either way.
    private func logNativeSrtpAudioSdpSummary() {
        guard let sdp = peerConnection?.peerConnection?.localDescription?.sdp,
              let summary = AudioSdpSummary.summarize(sdp) else { return }
        log?("audiosrtp sdp " + summary)
    }

    /// Read the current peer-negotiated capability set. Returns `nil`
    /// when the peer has not yet been heard from (call_offer/answer
    /// not yet processed) — callers should treat that as "not ready
    /// to pick the video pipeline" and defer.
    public func peerNegotiated() -> CallCapabilities.Negotiated? {
        peerConnection?.peerNegotiated()
    }

    /// W-DEADTXRELEASE — release (or restore) the native audio-srtp sender
    /// track so `CallService.engageAudioSrtpFallback()` can start the manual
    /// `AVAudioEngine` path without contending for the mic against a native
    /// WebRTC audio unit that `W-DEADTXNET` already found isn't moving real
    /// packets. Thin pass-through to `QAudionPeerConnection
    /// .setNativeAudioSrtpMuted` — see that method's kdoc; harmless no-op
    /// when this call never negotiated `audio-srtp-v1` (`peerConnection`
    /// nil or `localAudioSrtpTrack` nil there).
    ///
    /// W-CALLERUNMUTELOST (2026-09-27) — latches ``nativeSenderMuted`` on
    /// `cryptorAttachQueue` FIRST, unconditionally, THEN forwards to
    /// whichever `peerConnection` exists (possibly none yet, e.g. an
    /// answer racing this controller's PeerConnection construction — see
    /// this property's own kdoc): the latch is what makes the request
    /// survive a `peerConnection` that is still `nil` right now, since the
    /// `didSet` above re-pushes ``nativeSenderMuted`` the moment one is
    /// assigned. Hopping onto `cryptorAttachQueue` also serializes this
    /// against `installAudioSrtpOnQueue`/`activateNativeAudioSrtp`, which
    /// already run there — no separate lock needed for the shared latch.
    /// `source` is a bare vocabulary token surfaced in the
    /// `audiosrtp muteapply` line — see `QAudionPeerConnection
    /// .onNativeSenderMuteApplied`'s kdoc.
    public func setNativeAudioSrtpMuted(_ muted: Bool, source: String = "user") {
        voiceLatch.currentSession?.muteChanged(muted)
        cryptorAttachQueue.async { [weak self] in
            guard let self else { return }
            self.nativeSenderMuted = muted
            self.peerConnection?.setNativeAudioSrtpMuted(muted, source: source)
        }
    }

    /// WIRE_SPEC §8.7 — one-shot latch for `onInboundVideoReady`. Set via
    /// the atomic test-and-set below (the controller is `@unchecked
    /// Sendable`: the receiver attach fires on the WebRTC signalling
    /// thread while the key can land from MainActor). Reset in
    /// `closeSynchronously()` for the next call.
    private let inboundReadyLock = NSLock()
    private var _inboundVideoReadyFired = false
    private func tryMarkInboundVideoReadyFired() -> Bool {
        inboundReadyLock.lock()
        defer { inboundReadyLock.unlock() }
        if _inboundVideoReadyFired { return false }
        _inboundVideoReadyFired = true
        return true
    }

    /// WIRE_SPEC §8.7 — fire `onInboundVideoReady` exactly once per call,
    /// the moment the receiver-side native cryptor is BOTH attached and
    /// keyed. Called from every site that can complete the pair last:
    /// the receiver attach (`didReceiveRemoteVideoReceiver`) and the
    /// keying paths (`ensureVideoSealerInternal`, reached from the
    /// `pqcSessionKey` didSet and `acceptPeerCapabilities`). Cheap no-op
    /// until both halves are true.
    private func notifyInboundVideoReadyIfNeeded() {
        guard let pc = peerConnection,
              let cryptor = pc.nativeVideoCryptor,
              cryptor.keyIsSet,
              cryptor.receiverIsAttached else { return }
        guard tryMarkInboundVideoReadyFired() else { return }
        let mid = pc.establishedVideoReceiverMid
        let midDesc: String = mid ?? "nil"
        print("[WebRtcCallController] inbound video READY (receiver cryptor attached+keyed, mid=" + midDesc + ") — signalling call_media_ready")
        // Android parity (PeerConnectionHolder.flushPendingCryptors): the
        // moment OUR receiver cryptor is ready, force OUR encoder's next
        // frame to be an IDR too — the peer's decoder gets a fresh
        // reference in <1s instead of waiting for the next ~5s periodic
        // one. Flag-queue only (consumed by KeyframeForcingVideoEncoder on
        // the next encode); harmless no-op if we are not sending video.
        VideoKeyframeController.shared.requestKeyFrame()
        onInboundVideoReady?(mid)
    }

    /// Internal autopilot: install the native video FrameCryptor as soon as BOTH the peer's
    /// negotiated caps and the current round's directional frame keys are available. Called from
    /// `acceptPeerCapabilities` and from the `pqcSessionKey` didSet so whichever arrives last
    /// triggers the install. A re-key round re-publishes the keys of the new round (see
    /// `ensureVideoSealer`).
    @discardableResult
    private func ensureVideoSealerInternal() -> VideoCallSealer? {
        let sealer = ensureVideoSealer()
        // WIRE_SPEC §8.7 — a successful pick/rekey above may have just
        // completed the "receiver cryptor attached AND keyed" pair
        // (key/caps arriving AFTER the receiver attach). One-shot inside.
        notifyInboundVideoReadyIfNeeded()
        return sealer
    }

    /// Idempotently pick the video pipeline based on the peer's
    /// negotiated capabilities. Mirrors Android
    /// `CallController.ensureVideoSealer()` (commit 3db2cd81):
    ///
    /// - If ``videoSealer`` is already `.native` → re-publish the CURRENT round's directional
    ///   keys (a re-key); nothing else changes.
    /// - If ``videoSealer`` is otherwise set → no-op (one pick per call).
    /// - If `peerNegotiated()` is `nil` (peer not heard from yet) →
    ///   leaves `videoSealer` unset; caller should defer.
    /// - If `useSFrame=true` (peer advertised `sframe-v1`) AND the directional frame keys of
    ///   the current round exist → installs the native RTCFrameCryptor and stores `.native`.
    /// - Otherwise → fail-closed `.legacy` (the F-02 gate below).
    ///
    /// The frame keys are the two DIRECTIONAL keys of `OneToOneFrameKeys` (transcript v6, owner
    /// decision O1) — the same pair audio uses (video has no key of its own).
    @discardableResult
    public func ensureVideoSealer() -> VideoCallSealer? {
        // REKEY: once the native cryptor is active, re-publish the keys on session-key
        // rotation (the native KeyProvider replaces the keys at the new ring slot in place —
        // no cryptor rebuild). Do NOT no-op like the other cases below.
        if case .native = videoSealer {
            if let keys = currentFrameKeys(kind: .video), let c = peerConnection?.nativeVideoCryptor {
                let epoch = pqcSessionKeyEpoch
                let slot = epoch % 16
                if c.installKeys(send: keys.send, recv: keys.recv, slot: slot) {
                    // WIRE_SPEC §8.7 v1.2 — epoch 0 (re-publishing this
                    // call's first key, e.g. a duplicate didSet firing
                    // without an actual rekey) switches immediately,
                    // matching the original combined-setKey behavior.
                    // Epoch > 0 (a real rekey) defers the switch until the
                    // peer's call_media_ready for this exact epoch or a 2s
                    // timeout — see armRekeySwitch's doc.
                    if epoch > 0 {
                        armRekeySwitch(media: "video", epoch: epoch)
                    } else {
                        c.switchSender(slot: slot)
                    }
                }
                // W-CRYPTORQUEUE (this task) — this rekey branch runs from
                // BOTH the MainActor (`pqcSessionKey` didSet) and the WebRTC
                // signalling thread (`didReceiveRemoteVideoReceiver` ->
                // `ensureVideoSealerInternal`), and `attachSender`'s native
                // init can block its caller on a marshal to that same
                // signalling thread — see `cryptorAttachQueue`'s own doc.
                // `attachVideoSenderCryptor()` is idempotent, so deferring it
                // here changes nothing about correctness, only which thread
                // can ever be the one that waits.
                if let pc = peerConnection {
                    cryptorAttachQueue.async { [weak self] in
                        guard let self, self.peerConnection === pc else { return }
                        let started = Self.nowMs()
                        let attached = pc.attachVideoSenderCryptor()
                        self.log?("cryattach media=video reason=rekey ok=\(attached ? 1 : 0) ms=\(Self.nowMs() - started)")
                    }
                }
                print("video keys rekey=1")
            }
            return videoSealer
        }
        if let existing = videoSealer { return existing }
        let negotiated = peerNegotiated()

        // F-02 — the three-way decision now lives in [VideoE2eeGate], shared verbatim
        // with Android and Desktop. It was an inline `if` on each platform and two of
        // the three drifted into a silent plaintext degrade; the drift WAS the finding.
        //
        // The key check stays below (the all-zero placeholder has to be rejected
        // too), so `hasSessionKey` is passed conservatively as "the peer agreed" — the
        // gate's job here is to separate DEFER from FAIL_CLOSED, which is the
        // distinction that was missing.
        switch VideoE2eeGate.decide(
            hasSessionKey: true,
            peerHeardFrom: negotiated != nil,
            useSFrame: negotiated?.useSFrame ?? false
        ) {
        case .`defer`:
            return nil
        case .failClosed:
            if let n = negotiated {
                peerConnection?.failClosedVideo(reason: "peer did not advertise sframe-v1")
                videoSealer = .legacy
                print("[WebRtcCallController] video pipeline → FAIL-CLOSED (peerCaps=\(n.agreedTags), useSFrame=false)")
                return videoSealer
            }
            return nil
        case .install:
            break
        }
        guard let negotiated else { return nil }

        // When the peer advertised `sframe-v1` we install the NATIVE
        // RTCFrameCryptor (cross-platform-compatible, H265-safe). Until the
        // frame keys are available we DEFER (return nil) so a later key arrival via the
        // `pqcSessionKey` didSet retries — never latch `.legacy` while waiting.
        if negotiated.useSFrame {
            // Fail closed: need real 32-byte keys; reject the all-zero
            // placeholder (Android PeerConnectionHolder.kt:346-353).
            guard let keys = currentFrameKeys(kind: .video),
                  keys.send.contains(where: { $0 != 0 }), keys.recv.contains(where: { $0 != 0 }) else {
                return nil  // defer until real keys arrive
            }

            // AES-256 kill-switch gate (v4SFrameAes256Enabled). When this build
            // requires AES-256 but the peer didn't advertise sframe-aes256-v1,
            // peer can't do our frame cipher: F-02 fail-closed.
            if CallCapabilities.v4SFrameAes256Enabled && !negotiated.useSFrameAes256 {
                // F-02 (2026-07-26) — this used to DEGRADE to DTLS-SRTP and keep
                // sending. The comment even said so: "video still flows, without
                // frame-level E2EE ... unlike Android, which disables the video
                // track outright". That asymmetry was the whole attack: strip one
                // plaintext capability string from the relayed caps and iOS is the
                // leg that keeps emitting readable video.
                print("[WebRtcCallController] sframe-aes256-v1 not advertised by peer (agreed=\(negotiated.agreedTags)); video FAIL-CLOSED")
                peerConnection?.failClosedVideo(reason: "peer did not advertise sframe-aes256-v1")
                videoSealer = .legacy
                return videoSealer
            }

            // Native libwebrtc RTCFrameCryptor on the RTP sender (and the
            // receiver, attached from the didReceiveRemoteVideoReceiver
            // delegate). Encrypts AFTER packetization → codec-agnostic / H265-
            // safe, byte-compatible with Android's native FrameCryptor.
            let cryptor = peerConnection?.ensureNativeVideoCryptor()
            // WIRE_SPEC §8.7 v1.2 — this branch only ever runs ONCE per
            // call (the early-return guard above latches `videoSealer`
            // after the first pick), so this is structurally the FIRST key
            // video ever sees this call, regardless of the literal
            // `pqcSessionKeyEpoch` value — the ORIGINAL, ungated
            // install+switch behavior stays here unchanged. Only the
            // REKEY branch above (`if case .native = videoSealer`) gates
            // the switch on peer readiness.
            let initialSlot = pqcSessionKeyEpoch % 16
            if let c = cryptor, c.installKeys(send: keys.send, recv: keys.recv, slot: initialSlot) {
                c.switchSender(slot: initialSlot)
            }
            // W-VIDEOSENDHEALTH (2026-08-27) — attachVideoSenderCryptor()'s
            // Bool result used to be discarded here, and videoSealer is set
            // to .native unconditionally right below regardless of whether
            // the attach actually succeeded — the early-return guard above
            // (`if let existing = videoSealer { return existing }`) then
            // means this install branch never runs again for the rest of
            // the call, so the ONLY other retry was an incidental future
            // rekey (not guaranteed to ever happen). isVideoSendConfirmedHealthy
            // now honestly reflects real attach state either way, but a
            // bounded retry here gets native RTP video actually working
            // again instead of leaving the call stuck on WS-relay for its
            // whole duration.
            retryVideoSenderCryptorAttachIfNeeded(retriesRemaining: 5)
            videoSealer = .native
            let aes256Active = CallCapabilities.v4SFrameAes256Enabled && negotiated.useSFrameAes256
            print("[WebRtcCallController] video pipeline → NATIVE RTCFrameCryptor directional-keys aes256=\(aes256Active) (peerCaps=\(negotiated.agreedTags))")
            print("video keys rekey=0")
            return videoSealer
        }

        // Unreachable: the gate above already returned for every non-`useSFrame`
        // case. Kept as an assertion rather than deleted, because "the peer declined
        // and we fell through to here" is precisely the state that must never send.
        peerConnection?.failClosedVideo(reason: "unreachable fallthrough — refusing video")
        videoSealer = .legacy
        print("[WebRtcCallController] video pipeline → FAIL-CLOSED (unreachable fallthrough, peerCaps=\(negotiated.agreedTags))")
        return videoSealer
    }

    /// W-VIDEOSENDHEALTH (2026-08-27) — bounded retry for a transient
    /// `attachVideoSenderCryptor()` failure (RTCFrameCryptor init race,
    /// same class already fixed for native-audio-srtp today). Safe to call
    /// unconditionally: `attachSender` is idempotent (no-ops once already
    /// attached), so a retry after a success just confirms the same state.
    ///
    /// W-CRYPTORQUEUE (this task) — dispatches onto `cryptorAttachQueue`
    /// instead of calling `attachVideoSenderCryptor()` on whichever thread
    /// reached `ensureVideoSealer`'s FIRST-install branch (its only call
    /// site) — see that queue's own doc for why.
    private func retryVideoSenderCryptorAttachIfNeeded(retriesRemaining: Int) {
        guard let pc = peerConnection else { return }
        cryptorAttachQueue.async { [weak self] in
            guard let self, self.peerConnection === pc else { return }
            self.attachVideoSenderCryptorOnQueue(pc: pc, retriesRemaining: retriesRemaining)
        }
    }

    /// W-CRYPTORQUEUE (this task) — always runs on `cryptorAttachQueue`; see
    /// `retryVideoSenderCryptorAttachIfNeeded`, its only entry point.
    private func attachVideoSenderCryptorOnQueue(pc: QAudionPeerConnection, retriesRemaining: Int) {
        guard let cryptor = pc.nativeVideoCryptor else { return }
        // See VideoSenderCryptorAttachDecision's own doc (verified against
        // `isVideoSendConfirmedHealthy`, which already treats "no sender" as
        // healthy=false with no other side effect): `.skipNoSender` covers
        // the audio-only call, which never adds a local video track, so
        // `attachVideoSenderCryptor()` would just fail every one of the 5
        // retries below — pure log noise, never a real transient failure.
        switch VideoSenderCryptorAttachDecision.evaluate(senderIsAttached: cryptor.senderIsAttached,
                                                         hasLocalVideoSender: pc.videoSender != nil) {
        case .alreadyAttached, .skipNoSender:
            return
        case .attempt:
            break
        }
        let started = Self.nowMs()
        let attached = pc.attachVideoSenderCryptor()
        let elapsedMs = Self.nowMs() - started
        if attached {
            print("[WebRtcCallController] W-VIDEOSENDHEALTH: video sender cryptor attach succeeded")
            log?("cryattach media=video ok=1 ms=\(elapsedMs)")
        } else if retriesRemaining > 0 {
            print("[WebRtcCallController] W-VIDEOSENDHEALTH: video sender cryptor attach failed, retrying (\(retriesRemaining) left)")
            log?("cryattach media=video ok=0 retry=\(retriesRemaining) ms=\(elapsedMs)")
            cryptorAttachQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.peerConnection === pc else { return }
                self.attachVideoSenderCryptorOnQueue(pc: pc, retriesRemaining: retriesRemaining - 1)
            }
        } else {
            print("[WebRtcCallController] W-VIDEOSENDHEALTH: video sender cryptor attach exhausted retries — staying on WS-relay this call")
            log?("cryattach media=video ok=0 exhausted=1 ms=\(elapsedMs)")
        }
    }

    // MARK: - Camera capture

    /// Start the front-facing camera, targeting 1280×720@30fps, and wire
    /// its frames into the supplied RTCVideoSource. Gracefully picks the
    /// closest available format when 720p is not listed. iOS-only — the
    /// guard compiles away on macOS / Swift package unit-test targets.
    /// No-op when `useExternalVideoSource == true` (AppState's
    /// VideoCallPipeline owns the camera on that path).
    private func startCameraCapture(for source: RTCVideoSource) {
        #if os(iOS)
        if useExternalVideoSource {
            // VideoCallPipeline owns the camera. Create a pixel-buffer
            // capturer backed by this source so AppState can push frames
            // from the pipeline's AVCaptureSession into the WebRTC track.
            webrtcPixelBufferCapturer = WebRTCPixelBufferCapturer(delegate: source)
            return
        }
        #endif
        #if os(iOS)
        let devices: [AVCaptureDevice] = RTCCameraVideoCapturer.captureDevices()
        guard let camera: AVCaptureDevice = devices.first(where: { $0.position == .front }) ?? devices.first else {
            print("[WebRTC] startCameraCapture: no camera device found")
            return
        }
        let formats: [AVCaptureDevice.Format] = RTCCameraVideoCapturer.supportedFormats(for: camera)
        let targetW: Int32 = 1280
        let targetH: Int32 = 720
        let bestFormat: AVCaptureDevice.Format? = formats.min { a, b in
            let da: CMVideoDimensions = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db: CMVideoDimensions = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            let diffA: Int32 = abs(da.width - targetW) + abs(da.height - targetH)
            let diffB: Int32 = abs(db.width - targetW) + abs(db.height - targetH)
            return diffA < diffB
        }
        guard let selectedFormat: AVCaptureDevice.Format = bestFormat else {
            print("[WebRTC] startCameraCapture: no supported format")
            return
        }
        let fps: Int = selectedFormat.videoSupportedFrameRateRanges
            .compactMap { Int($0.maxFrameRate) }
            .filter { $0 <= 30 }
            .max() ?? 30
        let capturer: RTCCameraVideoCapturer = RTCCameraVideoCapturer(delegate: source)
        localVideoCapturer = capturer
        capturer.startCapture(with: camera, format: selectedFormat, fps: fps) { [weak self] error in
            if let err = error {
                let desc: String = err.localizedDescription
                let line: String = "[WebRTC] camera capture failed: " + desc
                print(line)
                self?.localVideoCapturer = nil
            } else {
                // W466 — confirm the camera actually started so the
                // telemetry distinguishes "no video frames captured"
                // from "captured but not rendered/sent".
                print("[WebRTC] camera capture started ok — front camera streaming")
            }
        }
        #endif
    }

    private func stopCameraCapture() {
        #if os(iOS)
        localVideoCapturer?.stopCapture()
        localVideoCapturer = nil
        webrtcPixelBufferCapturer = nil
        #endif
    }

    // MARK: - Internal

    private func fetchIceServers() async -> [RTCIceServer] {
        // W411: when the user has explicitly configured a custom TURN
        // server in TransportSettings (and the mode can use it: not p2p),
        // that server is the whole list: no pool server, no latency probe,
        // no bridge. It carries the user name and password the user wrote
        // (libwebrtc rejects the whole configuration for a TURN server
        // without them), so the relay list of the BCrypto server is not
        // requested and its temporary credentials never go to that server.
        // The list comes from the same TransportPlan the transport check in
        // Settings builds, so the check measures this list.
        if transportPlan.customTurn != nil {
            return assembleIceServers(pool: [], bridgeIceUrl: nil)
        }
        guard let provider = relayProvider else { return [] }
        guard let bundle = await provider.currentOrRefresh() else { return [] }
        return await relayIceServers(from: bundle, reuseRunningBridge: false).servers
    }

    /// The ICE servers of this call for a given pool order and bridge answer,
    /// from the one `TransportPlan` of the Settings choice (the plan decides
    /// which pool URLs survive and whether the bridge entry is listed).
    private func assembleIceServers(pool: [RelayServer], bridgeIceUrl: String?) -> [RTCIceServer] {
        let plan = TransportPlan.make(
            mode: transportMode, customTurnUrl: customTurnUrl, bridgeAvailable: bridgeIceUrl != nil)
        return QAudionPeerConnectionFactory.iceServers(
            from: plan.servers(pool: pool, bridgeIceUrl: bridgeIceUrl))
    }

    /// N6 review fix — the ICE-restart half of the relay re-evaluation
    /// `restartIce` performs before its offer/request. Differs from call
    /// SETUP's `fetchIceServers()` in exactly the ways a restart on a
    /// degraded network needs:
    ///  - CACHED credentials only (`cachedOrNil`, a non-suspending actor
    ///    read). `currentOrRefresh()` can go to the network (bundle within
    ///    5 min of its TTL) with a 15 s request timeout — on a network that
    ///    is mid-handover that would hold the restart offer hostage for up to
    ///    15 s, longer than the 10 s single-flight gate, letting a second
    ///    restart overlap this one. A missing/expired cache instead kicks a
    ///    background refresh for the NEXT attempt and leaves the live list.
    ///  - A running WSS-TURN bridge is reused, never replaced (see
    ///    `wssTurnBridgeIceUrl`).
    ///  - A custom TURN address (W411) is already exactly what the
    ///    PeerConnection holds: nothing to refresh.
    ///  - The list goes through the same `TransportPlan` as call setup, so a
    ///    restart in p2p mode never adds a TURN server or the bridge, and a
    ///    restart in relay mode keeps the bridge route.
    /// Worst case is therefore the probe's own `RelayOrderingConstants
    /// .overallBudgetSec` (~1.2 s, only when some relay does not answer —
    /// i.e. exactly when re-deciding the relay set/bridge matters); on a
    /// healthy network it is one STUN round trip to the slowest relay.
    private func refreshIceServersForRestart(on liveConnection: QAudionPeerConnection) async {
        if transportPlan.customTurn != nil { return }
        guard let provider = relayProvider else { return }
        guard let bundle = await provider.cachedOrNil() else {
            Task.detached(priority: .utility) { _ = await provider.currentOrRefresh() }
            log?("restart_ice relay=0 cached=0")
            return
        }
        let result = await relayIceServers(from: bundle, reuseRunningBridge: true)
        guard !intentionalShutdown, peerConnection === liveConnection, !result.servers.isEmpty else { return }
        let applied = liveConnection.updateIceServers(result.servers)
        log?("restart_ice relay=\(applied ? 1 : 0) count=\(result.servers.count) bridge=\(result.bridged ? 1 : 0) reuse=\(result.reusedBridge ? 1 : 0)")
    }

    /// The relay half of `fetchIceServers()` (latency ordering + the
    /// W-RELAYGATE-gated WSS-TURN bridge), shared by call setup and the N6
    /// ICE-restart refresh. `reuseRunningBridge: true` (restart only) keeps
    /// an already-running bridge instead of dialing a second one.
    private func relayIceServers(from bundle: RelayCredentialsProvider.RelayBundle,
                                 reuseRunningBridge: Bool) async
        -> (servers: [RTCIceServer], bridged: Bool, reusedBridge: Bool) {
        // W-RELAYGEO (2026-08-26, audit item 5) — order the relay list by
        // a lightweight client-measured RTT probe before handing it to
        // libwebrtc, so the nearest-measured relay(s) start ICE gathering
        // first. Bounded to ~1.2s worst case (`RelayOrderingConstants
        // .overallBudgetSec`) and never throws — a probe round that times
        // out, or a bundle with nothing probeable, degrades to the
        // server's original order exactly like before this change (see
        // `RelayOrdering.order`'s empty-map short-circuit). Does not
        // change which relay ICE ultimately SELECTS, only which candidates
        // it tries first.
        //
        // Settings > Trasporto: what goes into the list, and whether the
        // WSS-TURN bridge is wanted, is decided by `TransportPlan` (the same
        // function the transport check in Settings uses). `wantPlan` asks
        // what the chosen mode wants if a bridge could start; the real
        // answer (bridge started or not) is given to the plan again at the
        // end, in `assembleIceServers`.
        //
        // relay mode skips the RTT probe: its route is the bridge alone, the
        // order of the pool matters only for the fallback, and relay mode is
        // for networks where UDP is blocked, where the probe would burn its
        // whole budget on every call and every restart for nothing.
        let wantPlan = TransportPlan.make(mode: transportMode, customTurnUrl: customTurnUrl, bridgeAvailable: true)
        var relayRttByUrl: [String: Double] = [:]
        if wantPlan.bridgeRole != .always {
            relayRttByUrl = await RelayLatencyProbe().measureAll(bundle.servers)
        }
        let orderedRelays = RelayOrdering.order(bundle.servers, rttMsByFirstUrl: relayRttByUrl)

        // WSS-TURN bridge — last-resort bypass for corporate firewalls
        // that block UDP 3478, TCP 3478, and TURNS 5349. The server
        // exposes a WebSocket TURN proxy at /api/v1/turn-ws; we relay
        // raw TURN frames between a loopback UDP socket and that WSS
        // endpoint, presenting libwebrtc with a standard
        // turn:127.0.0.1:<port>?transport=udp entry.
        // Mirrors Android WssTurnBridge.kt and Desktop WssTurnBridge.ts.
        //
        // W-RELAYGATE (2026-08-26, P2 audit item 3) — in auto mode this used
        // to allocate and insert the bridge UNCONDITIONALLY on every call
        // that had TURN credentials, ahead of the plain STUN/TURN entries.
        // That is backwards for a "last-resort bypass": the bridge was never
        // actually gated behind any evidence the direct UDP path needed
        // bypassing.
        //
        // `relayRttByUrl` above is exactly that evidence, already paid for:
        // it is the real UDP STUN Binding round trip (`StunClient
        // .measureRttMs`, RFC 5389) to every relay's `turn:`/`stun:` URL,
        // run for latency ORDERING. A non-empty result means at least one
        // relay in OUR OWN fleet answered a raw UDP packet on its STUN/TURN
        // port — i.e. outbound UDP to this exact service class is not
        // blocked on this network, so the corporate-firewall scenario the
        // bridge exists for is, on this call's own measured evidence, not
        // what's happening. An EMPTY result — every probe in the round timed
        // out or the round itself hit its own overall budget
        // (`RelayLatencyProbe.measureAll`'s doc) — is the
        // "connectivity-check failure signal" the bridge should actually be
        // gated behind: no positive evidence direct UDP works, so fail
        // toward allocating the bypass exactly like before this change.
        // This adds no new network round trip and never makes call setup
        // slower than the ordering probe already made it.
        //
        // The gate lives in `TransportPlan.wantsBridge(udpReachable:)`:
        // auto asks for the bridge only when the probe came back empty,
        // relay always asks for it (it is that mode's only route), p2p and
        // turn never do.
        var bridgeIceUrl: String?
        var reusedBridge = false
        if wantPlan.wantsBridge(udpReachable: !relayRttByUrl.isEmpty),
           let wssUrlStr = bundle.wssTurnUrl,
           let wssUrl = URL(string: wssUrlStr),
           // Skip if bundle has no TURN entry with credentials — libwebrtc
           // needs real credentials inside the TURN ALLOCATE request.
           let bridgeCreds = TransportPlan.poolTurnCredentials(in: bundle.servers) {
            // N6 review fix — a restart on a network that still shows no
            // UDP evidence keeps the bridge it already has: same loopback
            // port, same WSS slot, and the relay pair the current ICE
            // generation may still be using stays alive (make-before-break).
            if reuseRunningBridge, wssTurnBridge != nil, let runningIceUrl = wssTurnBridgeIceUrl {
                bridgeIceUrl = runningIceUrl
                reusedBridge = true
            } else if !intentionalShutdown {
                // Bug-C discipline — never dial a bridge for a call that was torn
                // down while the probe above was in flight.
                //
                // W-AUXPIN (2026-09-02, B11) — reuse callingApi's already
                // cert-pinned REST session for this bridge's WSS-TURN handshake
                // instead of URLSession.shared (no pin). nil for any CallingApi
                // that doesn't override pinnedUrlSession() (test stubs) —
                // WssTurnBridge then falls back to `.shared` exactly as before.
                let bridge = WssTurnBridge(
                    wssUrl: wssUrl,
                    username: bridgeCreds.username,
                    credential: bridgeCreds.credential,
                    accessToken: accessToken,
                    pinnedSession: callingApi.pinnedUrlSession()
                )
                // W-SIGSWALLOW — a WSS-TURN bridge that fails to start is
                // logged, not swallowed: the call then goes on without its
                // last-resort relay path.
                let bridgeResult: WssTurnBridge.BridgeResult?
                do {
                    bridgeResult = try await bridge.start()
                } catch {
                    print("[WebRtcCallController] wssturn bridge start fail err=\(error)")
                    bridgeResult = nil
                }
                if let result = bridgeResult {
                    // Bug-C discipline — a teardown that landed during the start
                    // must not be left holding a live bridge nobody will stop.
                    guard !intentionalShutdown else {
                        bridge.stop()
                        return (assembleIceServers(pool: orderedRelays, bridgeIceUrl: nil), false, false)
                    }
                    wssTurnBridge?.stop()
                    wssTurnBridge = bridge
                    wssTurnBridgeIceUrl = result.iceUrl
                    bridgeIceUrl = result.iceUrl
                }
            }
        }

        // relay mode: with the bridge up the list is the bridge alone; without
        // it (no WSS URL from the server, no TURN credentials, or the start
        // failed) the plan falls back to the TURN servers of the pool, and the
        // policy stays `.relay`, so the call never goes direct. "Started" is
        // what `WssTurnBridge.start()` reports: the loopback UDP socket is
        // bound. The WebSocket handshake is asynchronous and self-heals by
        // reconnecting (W-WSSTURNHEAL), so a WSS endpoint that never answers
        // is NOT a fallback case; the Settings text for relay says "cannot be
        // started" for that reason, and the transport check shows the
        // missing relay candidate.
        let servers = assembleIceServers(pool: orderedRelays, bridgeIceUrl: bridgeIceUrl)
        return (servers, bridgeIceUrl != nil, reusedBridge)
    }

    public enum ControllerError: Error, Equatable {
        case wrongState(String)
        case noPeerConnection
        /// W536 — upgradeToVideo invoked but the PC already carries a
        /// local video track (a crossing acceptUpgradeOffer or an
        /// initial-video call). Treat as "already done", not a real
        /// failure; AppState surfaces it as a no-op.
        case alreadyHasVideo
        /// W536 — addLocalVideoTrack returned nil at upgrade time
        /// (PC tear-down race, factory failure, etc.).
        case videoAddFailed
    }

    // MARK: - QAudionPeerConnection.Delegate

    public func peerConnection(_ pc: QAudionPeerConnection,
                               didDiscoverLocalIceCandidate candidate: String,
                               sdpMid: String?,
                               sdpMLineIndex: Int32) {
        guard let rid = recipientId else { return }
        let mid: String? = sdpMid
        let mlineIdx: Int32 = sdpMLineIndex
        Task {
            do {
                try await callingApi.sendIceCandidate(
                    recipientId: rid,
                    candidate: candidate,
                    sdpMid: mid,
                    sdpMLineIndex: mlineIdx
                )
            } catch {
                // W-SIGSWALLOW (2026-09-01) — was `try?`. Never log the
                // candidate itself (SDP/ICE lines are dropped by the shipper
                // and carry addresses); the mid is enough to correlate.
                print("[WebRtcCallController] sigsend fail kind=call_ice mid=\(mid ?? "-") err=\(error)")
            }
        }
    }

    /// W-TURNSUSPECT (playbook §IOS-E4) — ICE gathering for this call
    /// finished with ZERO relay-type local candidates. `RelayCredentialsProvider`
    /// already forces a refresh after an explicit TURN auth failure; this is
    /// the complementary trigger for the failure mode that never surfaces one
    /// — a TURN allocation that silently returns nothing (expired secret,
    /// revoked realm) looks identical to "no relay servers were configured"
    /// from here, so any zero-count with a live provider is worth refreshing
    /// for. Never awaited / never blocks call setup: this call has already
    /// gathered what it's going to gather, so the refresh can only help the
    /// NEXT call on this provider.
    public func peerConnection(_ pc: QAudionPeerConnection,
                               didCompleteIceGatheringWithRelayCandidates count: Int) {
        guard count == 0, let provider = relayProvider else { return }
        // Verified against scripts/ship-ios-logs.py's redact_body (iOS
        // log-line rule): "turnsuspect count=0 refresh=1" survives the
        // structured-shape gate (the bracketed class-name prefix itself
        // gets blob-redacted, everything after it stays greppable
        // verbatim); the longer key names originally here
        // ("relay_candidates=0 forcing_refresh=1") pushed the free/
        // structural-word ratio over the gate's threshold and dropped the
        // whole line — re-verified 2026-08-25.
        print("[WebRtcCallController] turnsuspect count=0 refresh=1")
        Task {
            do {
                _ = try await provider.credentials(forceRefresh: true)
            } catch {
                // W-SIGSWALLOW (2026-09-01) — was `try?`: a failed TURN
                // credential refresh after a zero-relay gather is the very
                // evidence the next call's "no relay" needs.
                print("[WebRtcCallController] turnsuspect refresh fail err=\(error)")
            }
        }
    }

    // MARK: - Faster switch timing (flag `calls.ice_fastswitch`)

    /// Remember when the OS reported an interface change. Nothing is cancelled or started here:
    /// the restart may still be refused by the debounce or the gate.
    private func noteFastSwitchTrigger() {
        let t = Self.nowMs()
        fastSwitchLock.withLock { fastSwitchPendingTriggerMs = t }
    }

    /// The interface-change restart was ACCEPTED: adopt the stamped trigger time, replace the
    /// previous trigger's watchers, and (flag on only) watch for the first audio packet that
    /// arrives afterwards. With the flag off nothing is polled. Logged with `fast=1`/`fast=0`.
    private func adoptFastSwitchTrigger(fast: Bool, trigLabel: String? = nil) {
        fastSwitchLock.lock()
        fastSwitchTrigLabel = trigLabel
        fastSwitchTriggerMs = fastSwitchPendingTriggerMs ?? Self.nowMs()
        fastSwitchPendingTriggerMs = nil
        fastSwitchFast = fast
        fastSwitchSentLogged = false
        fastSwitchRxTask?.cancel()
        fastSwitchRxTask = nil
        fastSwitchFallbackTask?.cancel()
        fastSwitchFallbackTask = nil
        fastSwitchLock.unlock()
        if fast { startFastSwitchRxWatch() }
    }

    /// The restart offer left the device: log trigger -> sent once per trigger.
    private func noteFastSwitchSent() {
        fastSwitchLock.lock()
        let t = fastSwitchTriggerMs
        let fast = fastSwitchFast
        let label = fastSwitchTrigLabel
        let already = fastSwitchSentLogged
        if t != nil { fastSwitchSentLogged = true }
        fastSwitchLock.unlock()
        guard let t, !already else { return }
        let trig = label.map { " trig=\($0)" } ?? ""
        log?("restart_ice fast=\(fast ? 1 : 0)\(trig) trig_sent_ms=\(max(0, Self.nowMs() - t))")
    }

    /// A fast restart was sent: if no audio arrives on the new pair within
    /// `probeFallbackAfterSec`, repeat the restart ONCE on the normal path (UDP re-probe and
    /// bridge decision), exactly as with the flag off. One per trigger; a new trigger replaces it.
    private func startFastSwitchProbeFallback() {
        let peerRestartsAtSend = restartIceDebounceLock.withLock { remoteRestartOffersApplied }
        let task = Task { [weak self] in
            guard let self else { return }
            let baseline = await self.readAudioRxPackets()
            try? await Task.sleep(nanoseconds: UInt64(FastSwitchDecisions.probeFallbackAfterSec * 1_000_000_000))
            if Task.isCancelled || self.intentionalShutdown { return }
            let now = await self.readAudioRxPackets()
            let peerApplied = self.restartIceDebounceLock.withLock { self.remoteRestartOffersApplied } != peerRestartsAtSend
            guard FastSwitchDecisions.needsProbeFallback(fast: true, baselinePackets: baseline, packetsNow: now,
                                                         peerRestartApplied: peerApplied) else { return }
            self.log?("restart_ice fast=1 fallback=1 probe=1")
            await self.restartIce(reason: FastSwitchDecisions.fallbackReason, forceProbe: true)
        }
        fastSwitchLock.lock()
        fastSwitchFallbackTask?.cancel()
        fastSwitchFallbackTask = task
        fastSwitchLock.unlock()
    }

    private func cancelFastSwitchTiming() {
        fastSwitchLock.lock()
        fastSwitchRxTask?.cancel()
        fastSwitchRxTask = nil
        fastSwitchFallbackTask?.cancel()
        fastSwitchFallbackTask = nil
        fastSwitchTriggerMs = nil
        fastSwitchLock.unlock()
    }

    /// Poll the audio inbound packet count every 250 ms for up to 20 s after the trigger; the
    /// first increase over the count at the trigger is the first packet received on the new
    /// pair. A call with no inbound RTP row (sealed DataChannel audio) logs nothing.
    private func startFastSwitchRxWatch() {
        let task = Task { [weak self] in
            guard let self else { return }
            guard let baseline = await self.readAudioRxPackets() else { return }
            for _ in 0..<80 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled || self.intentionalShutdown { return }
                guard let now = await self.readAudioRxPackets() else { continue }
                if now > baseline {
                    let (t, fast, label) = self.fastSwitchLock.withLock {
                        (self.fastSwitchTriggerMs, self.fastSwitchFast, self.fastSwitchTrigLabel)
                    }
                    let trig = label.map { " trig=\($0)" } ?? ""
                    if let t { self.log?("restart_ice fast=\(fast ? 1 : 0)\(trig) trig_rx_ms=\(max(0, Self.nowMs() - t))") }
                    return
                }
            }
        }
        fastSwitchLock.lock()
        fastSwitchRxTask = task
        fastSwitchLock.unlock()
    }

    private func readAudioRxPackets() async -> Int64? {
        guard let pc = peerConnection?.peerConnection else { return nil }
        return await withCheckedContinuation { (cont: CheckedContinuation<Int64?, Never>) in
            statsGate.statistics(of: pc) { report in
                var best: Int64 = -1
                for (_, st) in report.statistics where st.type == "inbound-rtp" && (st.values["kind"] as? String) == "audio" {
                    best = max(best, (st.values["packetsReceived"] as? NSNumber)?.int64Value ?? -1)
                }
                cont.resume(returning: best >= 0 ? best : nil)
            }
        }
    }

    /// W-ROUTETIEREVENT (2026-08-26, P2 audit item 4) — react to a real
    /// libwebrtc "selected candidate pair changed" event instead of waiting
    /// for the next 3s `pollVideoStatsOnce` tick. `resolveAndApplyRouteTier`
    /// already de-duplicates internally (`_routeTierDwell.observe`, plus its
    /// own `pc.statistics` re-derivation of the actually-committed pair), so
    /// calling it early/often here is safe — worst case it repeats work the
    /// poll would have done anyway a little sooner. The 3s poll itself is
    /// UNCHANGED and keeps running for the whole call: this is additive
    /// belt-and-braces, not a replacement, matching how
    /// `didChangeIceConnectionState` below already triggers the same
    /// resolution once on connect.
    public func peerConnection(_ pc: QAudionPeerConnection,
                               didChangeSelectedCandidatePairChangeReason reason: String) {
        resolveAndApplyRouteTier()
    }

    public func peerConnection(_ pc: QAudionPeerConnection,
                               didChangeIceConnectionState s: RTCIceConnectionState) {
        // W-SILENTPATHDEATH — snapshot for the recovery watchdog's
        // "still bad after the self-repair window?" re-check. Written
        // here (the single ICE-state delegate callback) so the watchdog
        // never has to touch WebRTC objects off whatever thread this
        // fires on.
        lastIceConnectionState = s
        if s == .connected || s == .completed { hasEverConnectedIce = true }
        // W-DTLSWAIT -- the handshake-wait line counts its milliseconds from the first checking/connected.
        if s == .checking || s == .connected || s == .completed {
            dtlsWaitLock.lock()
            dtlsWaitProbe.noteIceActive(nowMs: Self.nowMs())
            dtlsWaitLock.unlock()
        }
        // W419 — log every ICE state transition. Crucial for diagnosing
        // "audio drops after 30s" bugs: typically ICE goes connected →
        // disconnected → failed when network is unstable, or stays
        // .checking forever if relays are blocked. Without this log we
        // had NO visibility into why audio stopped flowing.
        let stateName: String
        switch s {
        case .new:          stateName = "new"
        case .checking:     stateName = "checking"
        case .connected:    stateName = "connected"
        case .completed:    stateName = "completed"
        case .failed:       stateName = "failed"
        case .disconnected: stateName = "disconnected"
        case .closed:       stateName = "closed"
        case .count:        stateName = "count"
        @unknown default:   stateName = "unknown(\(s.rawValue))"
        }
        print("[WebRTC] ICE state → \(stateName)")
        // Numeric, not `stateName`: the redactor drops any line carrying a
        // run of 12+ base64-alphabet characters, and "disconnected" alone
        // is exactly 12 lowercase letters — the same trap the dcmux "why="
        // codes were already shortened to dodge. `s.rawValue` is what
        // survives to Loki; decode it against RTCIceConnectionState.
        log?("ice state=\(s.rawValue)")
        switch s {
        case .connected, .completed:
            state = .connected
            // The video statistics poll runs only for a call that has video: on an audio-only call there is
            // nothing to read, and the report is not free. A video upgrade starts it from its own path, and
            // `pollMediaRttOnce` starts it if video bytes ever flow without one.
            if VideoStatsPolicy.wanted(
                hasLocalVideoTrack: peerConnection?.hasLocalVideoTrack() ?? false, videoTxBytes: -1, videoRxBytes: -1) {
                startVideoStatsTelemetry()
            }
            resolveAndApplyRouteTier()
            // D6 — (re-)arm the P2P-probe watcher on every CONNECTED/COMPLETED
            // entry, same trigger point as startVideoStatsTelemetry() above.
            // startP2pProbeWatch() is itself the single-shot gate (via
            // p2pProbeAttempted) and no-ops instantly once this call has
            // already spent its one probe.
            startP2pProbeWatch()
            // W-SILENTPATHDEATH — ICE genuinely recovered: stand the
            // recovery watchdog down. Mirrors Android's loop `continue`ing
            // past `self.first { !isBad(it) }`.
            disarmIceRecoveryWatchdog()
            // W-SRTPFALLBACK — same recovery instant, independent gate.
            disarmSrtpFallbackIfRecovered()
            // W-VIDEOSENDGATE — start (or leave running) the good-ICE
            // streak `isVideoSendConfirmedHealthy` debounces against.
            if iceGoodSinceMs == nil { iceGoodSinceMs = Self.nowMs() }
            // N7 (network-resilience-max, this task) — the "end, with
            // recovery ms" half of the ICE-restart telemetry the assessment
            // flagged as missing. Only logged when this really WAS a
            // recovery from a bad streak (`iceBadStateEnteredAtMs != nil`) —
            // a plain first-ever `.connected` on a healthy call logs
            // nothing here (the existing `ice state=\(s.rawValue)` line
            // above already covers that).
            if let badSince = iceBadStateEnteredAtMs {
                let recoveryMs = Self.nowMs() - badSince
                // Review fix — `ice recovered=1`, not `ice_recovery ...`:
                // verified against `scripts/ship-ios-logs.py`, the compound
                // leading word is blobbed to `[REDACTED:blob]` in shipping,
                // leaving the event nameless; this shape ships intact.
                log?("ice recovered=1 recovery_ms=\(recoveryMs)")
                iceBadStateEnteredAtMs = nil
            }
        case .failed, .disconnected:
            if s == .failed { state = .failed("ICE failed") }
            else { state = .disconnected; stopVideoStatsTelemetry() }
            // D6 — unlike `iceBadStateEnteredAtMs` below (cleared on
            // recovery), this stamp is never cleared: `P2pProbeDecisions`
            // needs to know how long ago the LAST rocky patch was, even
            // after ICE has since reconnected. Mirrors Android's
            // `lastIceBadAtMs`, set on every FAILED/DISCONNECTED transition.
            lastIceBadAtMs = Self.nowMs()
            // W-SILENTPATHDEATH — arm (or leave running) the recovery
            // watchdog. `.closed` is deliberately excluded — that is a
            // terminal, intentional teardown (closeSynchronously already
            // cancels the watchdog directly), not a recoverable path
            // death.
            armIceRecoveryWatchdogIfNeeded()
            // W-SRTPFALLBACK — same bad-ICE instant, independent debounce.
            armSrtpFallbackIfNeeded()
            // W-VIDEOSENDGATE — ungated: the video WS-relay send leg must
            // resume on the very next frame, not after any debounce.
            iceGoodSinceMs = nil
            // N7 — first bad transition of this streak only (mirrors the
            // `iceGoodSinceMs == nil` guard above, inverted): a second
            // `.disconnected`/`.failed` flip-flop within the SAME streak
            // must not push the clock forward and understate recovery time.
            if iceBadStateEnteredAtMs == nil { iceBadStateEnteredAtMs = Self.nowMs() }
        case .closed:
            state = .disconnected
            stopVideoStatsTelemetry()
            disarmIceRecoveryWatchdog()
            srtpFallbackTask?.cancel()
            srtpFallbackTask = nil
            iceGoodSinceMs = nil
            // N7 — a terminal teardown is not a "recovery"; never log one
            // for a call that just hung up while ICE happened to be bad.
            iceBadStateEnteredAtMs = nil
        default:
            break
        }
        onIceConnectionState?(s)
    }

    /// Aggregate ICE+DTLS state — distinct from the ICE-only handler above.
    /// ICE can report `.connected` while DTLS fails independently (bad cert,
    /// version mismatch, etc.), and only THIS callback observes that half.
    /// Same asymmetric-observer gap already found + fixed this session on
    /// Android (missing onConnectionChange). Transition to `.failed` on
    /// `.failed` here too, independent of the ICE path, so a DTLS-only
    /// failure is not silently unobserved.
    ///
    /// I6 (webrtc-plan.md v2 §3.1/§3.3, 2026-09-29) — a DTLS failure while
    /// ICE stayed healthy (`.connected`/`.completed`) is no longer treated
    /// the same as a genuinely dead transport. Requiring PQC unconditionally
    /// on every call (`QaudionRuntimeTuning.setRequireDtlsPqc`, called once
    /// M150 ships — see that file) means a peer that cannot meet it WILL
    /// fail DTLS with perfectly healthy ICE candidates; an ICE restart
    /// cannot fix a cipher/version mismatch, so this app now recognizes that
    /// specific shape and falls over to the sealed WS relay instead of
    /// ending the call — exactly the "peer needs to upgrade the app,
    /// meanwhile keep the call up on the relay" policy §3.1 describes,
    /// short of the hard `FORCE_P2P` mode this app does not yet expose.
    /// Three things happen here, on THIS instant, not deferred to any
    /// watchdog:
    ///   1. `armSrtpFallbackIfNeeded()` — same call the ICE `.failed`/
    ///      `.disconnected` branch below already makes; a no-op unless this
    ///      call actually negotiated native audio SRTP.
    ///   2. `iceGoodSinceMs = nil` — the same "video send is no longer
    ///      confirmed healthy" signal the ICE-bad branch sets, so
    ///      `isVideoSendConfirmedHealthy()` stops reporting healthy and the
    ///      video WS-relay leg picks the frame back up on its own gate. ICE
    ///      itself never changed state, so nothing else keyed off
    ///      `lastIceConnectionState`/`iceGoodSinceMs` would otherwise notice
    ///      this edge at all.
    ///   3. A DISTINCT failure reason string, `"DTLS failed, ICE healthy"`
    ///      — not `"DTLS/connection failed"` — so `AppState`'s
    ///      `onStateChange` handler (both the caller- and callee-side
    ///      wiring) can route this edge through
    ///      `handleIceTermination(dtlsFailedIceHealthy: true)` instead of
    ///      the historically-terminal generic reason. See
    ///      `IceTerminationPolicy`'s `dtlsFailedWithHealthyIce` input for the
    ///      actual degrade-vs-end decision (pure, tested independently).
    ///
    /// Deliberately does NOT call `armIceRecoveryWatchdogIfNeeded()` (this
    /// handler never did) and does NOT touch `lastIceConnectionState` or
    /// `iceBadStateEnteredAtMs` — ICE is fine, there is nothing to restart,
    /// and N7's recovery-duration telemetry must not see a "recovery" that
    /// never actually left the ICE-good state.
    public func peerConnection(_ pc: QAudionPeerConnection,
                               didChangeConnectionState s: RTCPeerConnectionState) {
        let stateName: String
        switch s {
        case .new:          stateName = "new"
        case .connecting:   stateName = "connecting"
        case .connected:    stateName = "connected"
        case .disconnected: stateName = "disconnected"
        case .failed:       stateName = "failed"
        case .closed:       stateName = "closed"
        @unknown default:   stateName = "unknown(\(s.rawValue))"
        }
        print("[WebRTC] PeerConnection (ICE+DTLS) state → \(stateName)")
        // Numeric for the same redactor reason as the ICE branch above.
        log?("dtls state=\(s.rawValue)")
        if s == .failed {
            let iceHealthy = lastIceConnectionState == .connected || lastIceConnectionState == .completed
            if iceHealthy {
                log?("dtls failed_ice_healthy=1")
                armSrtpFallbackIfNeeded()
                iceGoodSinceMs = nil
                state = .failed("DTLS failed, ICE healthy")
            } else {
                state = .failed("DTLS/connection failed")
            }
        }
    }

    // MARK: - Video diagnostics telemetry

    /// Poll RTCPeerConnection statistics every 3 s and ship outbound +
    /// inbound video frame counts / codec to the telemetry sink. The iOS
    /// caller is the SENDER in the "iPad calls Android" scenario, so
    /// `out_frames_enc` answers "did the iPad actually encode+send video?"
    /// — the missing half of the Android-side `video.stats`.
    private func startVideoStatsTelemetry() {
        guard videoTelemetry != nil, videoStatsTimer == nil else { return }
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.pollVideoStatsOnce()
        }
        RunLoop.main.add(timer, forMode: .common)
        videoStatsTimer = timer
    }

    private func stopVideoStatsTelemetry() {
        videoStatsTimer?.invalidate()
        videoStatsTimer = nil
    }

    /// W-SHIELDWIRE — read the live, succeeded `candidate-pair` stat and
    /// resolve its `candidateType` ("relay"/"srflx"/"prflx"/"host") through
    /// the matching local/remote-candidate stats objects, then report the
    /// local type via `onActiveCandidatePairType` (UI shield badge).
    ///
    /// W-ROUTECLAMP (2026-08-25) — ALSO classifies the pair as
    /// `RouteTier.direct`/`.relay` (Android `PeerConnectionHolder
    /// .classifyFromStats`: relay if EITHER end's candidateType is
    /// "relay") and, on a REAL tier transition (including the first
    /// resolution of the call, not just later demotions — mirrors
    /// Android's W-ROUTECLAMP fix which explicitly stopped applying the
    /// policy "only once on the first Direct classification"), clamps the
    /// outgoing video sender's bitrate ceiling
    /// (`applyComposedVideoSenderClamp`) and fires
    /// `onLocalVideoCapBpsChanged` so AppState reports the new ceiling to
    /// the peer as our own W-BWCAP `VBWCAP:<bps>`.
    ///
    /// CALL SITES (mirrors Android's event callback + belt-and-braces
    /// poll, `PeerConnectionHolder.onSelectedCandidatePairChanged` +
    /// `startPairPolling`): once per ICE connect/reconnect from
    /// `didChangeIceConnectionState` (cheap — the common "settled on the
    /// first pair" case), on every real libwebrtc pair-selection event via
    /// `didChangeSelectedCandidatePairChangeReason` (see below — closes the
    /// gap this kdoc used to flag), AND every 3s from `pollVideoStatsOnce`
    /// for the WHOLE call as a belt-and-braces fallback (kept running,
    /// unshortened, unlike Android's 30s-post-connect-then-event-only cap —
    /// see the CPU-backpressure note below for why the poll cannot simply be
    /// narrowed to route-tier's own needs).
    ///
    /// VERIFICATION GAP — CLOSED (2026-08-26, P2 audit item 4). This kdoc
    /// used to say the equivalent of Android's `PeerConnection.Observer
    /// .onSelectedCandidatePairChanged` "could NOT be grep-verified" because
    /// no local xcframework header existed on this box to check against. It
    /// does now, verified for real rather than guessed: the pinned
    /// webrtc-sdk/webrtc `m144_release` tag's
    /// `sdk/objc/api/peerconnection/RTCPeerConnection.h` (fetched and
    /// grepped, not assumed) declares exactly the speculated selector,
    /// `@optional`, on `RTCPeerConnectionDelegate`:
    ///   `peerConnection:didChangeLocalCandidate:remoteCandidate:
    ///    lastReceivedMs:changeReason:`
    /// Wired in `QAudionPeerConnection` via an explicit `@objc(selector)`
    /// (see that method's own kdoc for why — the "wrong guess is silently
    /// never called" risk this comment used to warn about is sidestepped by
    /// pinning the literal selector string instead of trusting Swift's
    /// automatic Objective-C name import to guess it), forwarded here as
    /// `didChangeSelectedCandidatePairChangeReason`.
    ///
    /// The 3s poll stays, for a signal this event does NOT cover: outbound
    /// RTP `qualityLimitationReason` (the CPU-backpressure input to
    /// `evaluateBackpressure`) has no equivalent push event anywhere in the
    /// fetched `RTCPeerConnectionDelegate` header — only the stats API
    /// exposes it — so that half of this poll has no event-driven
    /// replacement and stays on the timer.
    ///
    /// RE-VERIFIED — the prior
    /// conclusion right above was checked ONLY against
    /// `RTCPeerConnectionDelegate`. This pass re-fetched and grepped the
    /// pinned `webrtc-sdk/webrtc` `m144_release` tag's ENTIRE ObjC SDK
    /// surface a CPU/encoder-load push event could plausibly live on, not
    /// just that one protocol:
    ///   - `sdk/objc/api/peerconnection/RTCPeerConnection.h` — the complete
    ///     `RTCPeerConnectionDelegate` protocol (both the `@required` block
    ///     and the `@optional` block) has exactly 14 methods: signaling
    ///     state, add/remove stream, renegotiation-needed, ICE connection/
    ///     gathering state, ICE candidate generate/remove, data channel
    ///     open, standardized ICE state, overall connection state,
    ///     start-receiving-on-transceiver, add/remove receiver, the
    ///     candidate-pair-changed one already wired above, and ICE-gather
    ///     failure. None carry an encoder-load/quality-limitation payload.
    ///   - `sdk/objc/api/peerconnection/RTCRtpSender.h` +
    ///     `RTCRtpSender+Native.h` — the sender is a plain property bag
    ///     (`parameters`, `track`, `streamIds`, `dtmfSender`) plus one
    ///     native-only method (`setFrameEncryptor:`). No delegate protocol,
    ///     no observer registration API of any kind.
    ///   - `sdk/objc/api/peerconnection/RTCPeerConnection+Stats.mm` — the
    ///     ACTUAL implementation backing every stats entry point
    ///     (`statisticsForSender:`, `statisticsForReceiver:`,
    ///     `statisticsWithCompletionHandler:`, `statsForTrack:...`) shows
    ///     they all route through `nativePeerConnection->GetStats(...)`
    ///     with a `StatsCollectorCallbackAdapter`/`StatsObserverAdapter`
    ///     whose `OnStatsDelivered`/`OnComplete` fires its Obj-C completion
    ///     handler EXACTLY ONCE per `GetStats()` call, then nils the
    ///     handler out (`completion_handler_ = nil`). There is no
    ///     persistent-subscription variant anywhere in this file — every
    ///     stats read, including `qualityLimitationReason`, is a one-shot
    ///     pull, confirmed from the adapter code itself rather than
    ///     inferred from the header alone.
    ///   - `sdk/objc/base/RTCVideoEncoder.h` — the protocol a CUSTOM
    ///     encoder implementation conforms TO (`setCallback:`,
    ///     `startEncodeWithSettings:...`, `encode:...`, `setBitrate:...`,
    ///     `scalingSettings`) — the app-facing direction is backwards from
    ///     what would be needed (this app doesn't implement a custom
    ///     encoder; it uses the SDK's built-in hardware H264/H265 path),
    ///     and even the QP-scaling hook here (`scalingSettings`) is a
    ///     THRESHOLD the app can SET, not an event the app RECEIVES.
    /// CONCLUSION UNCHANGED from `0aa6865`'s own: no event-driven
    /// replacement for the CPU-backpressure poll half exists in this SDK
    /// surface. This is not "not yet found" — it is "checked the surfaces
    /// where such a hook would have to live, and it is not there." The 3s
    /// poll (`evaluateBackpressure`, fed from `pollVideoStatsOnce`) stays
    /// exactly as-is; a tighter poll interval was considered and
    /// deliberately NOT applied — that would be re-labeling polling as
    /// "event-driven," not actually closing the gap.
    private func resolveAndApplyRouteTier() {
        guard let pc = peerConnection?.peerConnection else { return }
        statsGate.statistics(of: pc) { [weak self] report in
            guard let self else { return }
            // The tier follows the pair the transport selected (nominated as the fallback), not
            // the first succeeded pair in dictionary order: after a network change an old relay
            // pair can stay succeeded beside the new direct one.
            var selectedPairId: String?
            var pairSnapshots: [IcePairSnapshot] = []
            for (_, st) in report.statistics where st.type == "transport" {
                if selectedPairId == nil { selectedPairId = st.values["selectedCandidatePairId"] as? String }
            }
            for (pairId, st) in report.statistics where st.type == "candidate-pair" {
                var lt = ""
                var rt = ""
                if let lid = st.values["localCandidateId"] as? String,
                   let ls = report.statistics[lid] { lt = (ls.values["candidateType"] as? String) ?? "" }
                if let rid = st.values["remoteCandidateId"] as? String,
                   let rs = report.statistics[rid] { rt = (rs.values["candidateType"] as? String) ?? "" }
                pairSnapshots.append(IcePairSnapshot(
                    id: pairId,
                    state: (st.values["state"] as? String) ?? "",
                    nominated: (st.values["nominated"] as? NSNumber)?.boolValue ?? false,
                    localType: lt,
                    remoteType: rt))
            }
            guard let chosen = SelectedPairResolver.select(selectedPairId: selectedPairId, pairs: pairSnapshots),
                  let pair = report.statistics[chosen.id] else {
                // Ambiguous or missing: never keep an older "direct" that could suppress the
                // relay probe. Fail toward probing.
                self.setLatestSelectedPairTier(.unknown)
                return
            }
            var localType = ""
            if let localId = pair.values["localCandidateId"] as? String,
               let localStat = report.statistics[localId] {
                localType = (localStat.values["candidateType"] as? String) ?? ""
                if !localType.isEmpty { self.onActiveCandidatePairType?(localType) }
            }
            var remoteType = ""
            if let remoteId = pair.values["remoteCandidateId"] as? String,
               let remoteStat = report.statistics[remoteId] {
                remoteType = (remoteStat.values["candidateType"] as? String) ?? ""
                // W-VPNCALLGATE — `address` is the current W3C webrtc-stats
                // field name for a candidate's IP; `ip` is the deprecated
                // alias some older/ObjC-bridged stats dictionaries still use.
                // Same "no local xcframework header to confirm the exact
                // field this vendored build exposes" gap as the rest of this
                // method — try both rather than assert one, so a real
                // mismatch degrades to "gate never engages" (safe: call
                // media just stays tunneled, same as before this feature)
                // instead of crashing or silently reading garbage.
                let remoteHost = (remoteStat.values["address"] as? String)
                    ?? (remoteStat.values["ip"] as? String)
                if remoteHost != self._lastReportedRemoteHost {
                    self._lastReportedRemoteHost = remoteHost
                    self.onActiveCandidatePairRemoteHost?(remoteHost)
                }
            }
            let tier = RouteTier.classify(localType: localType, remoteType: remoteType)
            self.setLatestSelectedPairTier(tier)
            guard tier != .unknown else { return }
            // W-ROUTETIERDWELL — only a COMMITTED change (dwell-confirmed,
            // or the call's first-ever resolution) re-applies the sender
            // clamp / fires the ceiling-changed callback; a poll that
            // merely extends or resets an in-flight dwell returns `false`
            // and changes nothing observable yet.
            guard self._routeTierDwell.observe(tier) else { return }
            let committed = self._routeTierDwell.committed
            // D6 — stamp/clear the "since relay" anchor on every commit, not
            // just the first one: a call that goes relay -> direct -> relay
            // again (a mid-call route flap) must re-arm the 8s window from
            // the SECOND entry, not the first. Mirrors Android's
            // `resolveSelectedPairKind` stamp exactly.
            self.relayPairSinceMs = committed == .relay ? Self.nowMs() : nil
            print("[WebRtcCallController] W-ROUTECLAMP: route tier -> \(committed) (local=\(localType) remote=\(remoteType))")
            // Numeric tail for the redactor, same reason as the ICE/DTLS
            // state lines above (relay=1/direct=0, never the word itself).
            self.log?("route tier=\(committed == .relay ? 1 : 0)")
            self.applyComposedVideoSenderClamp()
            if let ceiling = committed.senderMaxBitrateBps {
                self.onLocalVideoCapBpsChanged?(ceiling)
            }
            self.onRouteTierChanged?(tier)
        }
    }

    /// Compose ALL FOUR clamp layers into one effective sender ceiling and
    /// apply it: route tier (W-ROUTECLAMP) x CPU-backpressure step factor
    /// (W-BACKPRESSURE), floored at `VideoConstants.minVideoBitrateBps`,
    /// then intersected with the peer's reported VBWCAP (W-BWCAP) via
    /// `VideoBandwidthCap.clamp`, then intersected with the locally-measured
    /// GoogCC BWE ceiling via
    /// `_bweSenderCeiling.ceilingBps` — re-floored afterward since
    /// intersecting four independent signals can in principle land below
    /// the same floor `localMax` was already clamped to above. Mirrors
    /// Android's documented `cap = min(local, remote-requested, relay)`
    /// composition (`AdaptiveQualityRuntime.localCapBps` doc), now with a
    /// real local-BWE term. No-op before the route tier has resolved at
    /// least once.
    private func applyComposedVideoSenderClamp() {
        guard let routeCeiling = _routeTierDwell.committed.senderMaxBitrateBps else { return }
        let backpressureFactor = pow(backpressureStepFactor, Double(_backpressureSteps))
        let localMax = max(VideoConstants.minVideoBitrateBps,
                           Int(Double(routeCeiling) * backpressureFactor))
        let peerClamped = VideoBandwidthCap.clamp(localMax)
        let finalMax = max(VideoConstants.minVideoBitrateBps,
                           min(peerClamped, _bweSenderCeiling.ceilingBps))
        applyVideoSenderMaxBitrate(finalMax)
    }

    /// Clamp the outgoing video RTP sender's per-encoding bitrate ceiling.
    /// Standard WebRTC W3C-mirroring API (`RTCRtpSender.parameters` — get,
    /// mutate `encodings[0].maxBitrateBps`, set back) — core WebRTC ObjC
    /// SDK surface unrelated to the AES256/PLI FrameCryptor patch, present
    /// in every WebRTC iOS build. No-op when there is no video sender yet
    /// (audio-only call, or video not yet negotiated) or no encoding
    /// entry (pre-negotiation transceiver).
    private func applyVideoSenderMaxBitrate(_ maxBps: Int) {
        guard let sender = peerConnection?.videoSender else { return }
        let params = sender.parameters
        let encodings = params.encodings
        guard !encodings.isEmpty else { return }
        encodings[0].maxBitrateBps = NSNumber(value: maxBps)
        sender.parameters = params
        print("[WebRtcCallController] W-ROUTECLAMP/W-BWCAP/W-BACKPRESSURE: video sender maxBitrateBps=\(maxBps)")
        log?("video maxbps=\(maxBps)")
    }

    /// W-BACKPRESSURE (2026-08-25) — `qualityLimitationReason == "cpu"`
    /// sustained for `backpressureSustainPolls` consecutive 3s polls
    /// steps the bitrate ceiling DOWN one notch (x0.7, same AIMD decrease
    /// factor as this app's legacy-pipeline `AbrController
    /// .abrDecreaseFactor`); `backpressureRecoverPolls` consecutive
    /// healthy polls step it back UP one notch. Re-applies the composed
    /// clamp on every step. No-op before the route tier has resolved
    /// (nothing to step down FROM yet).
    private func evaluateBackpressure(qualityLimitationReason: String) {
        guard _routeTierDwell.committed != .unknown else { return }
        if qualityLimitationReason == "cpu" {
            _healthyPolls = 0
            _cpuLimitedPolls += 1
            guard _cpuLimitedPolls >= backpressureSustainPolls,
                  _backpressureSteps < backpressureMaxSteps else { return }
            _cpuLimitedPolls = 0
            _backpressureSteps += 1
            print("[WebRtcCallController] W-BACKPRESSURE: CPU-limited -> step DOWN to level \(_backpressureSteps)")
            log?("backpressure step=\(_backpressureSteps) dir=0")
            applyComposedVideoSenderClamp()
            onCpuBackpressureStepsChanged?(_backpressureSteps)
        } else {
            _cpuLimitedPolls = 0
            guard _backpressureSteps > 0 else { return }
            _healthyPolls += 1
            guard _healthyPolls >= backpressureRecoverPolls else { return }
            _healthyPolls = 0
            _backpressureSteps -= 1
            print("[WebRtcCallController] W-BACKPRESSURE: recovered -> step UP to level \(_backpressureSteps)")
            log?("backpressure step=\(_backpressureSteps) dir=1")
            applyComposedVideoSenderClamp()
            onCpuBackpressureStepsChanged?(_backpressureSteps)
        }
    }

    private func pollVideoStatsOnce() {
        guard let pc = peerConnection?.peerConnection, let sink = videoTelemetry else { return }
        statsGate.statistics(of: pc) { report in
            var outFramesEnc = -1, outBytes = -1, outW = -1, outH = -1
            var outKeyFramesEnc = -1
            var outEncoderImpl = "", outQualityLimit = ""
            var inFramesDec = -1, inFramesRec = -1, inBytes = -1, inW = -1, inH = -1
            // VIDEO-DIAG (2026-07-12) — receiver freeze/render/drop counters from
            // the same inbound-rtp stats object (WebRTC-Stats §RTCInboundRtpStreamStats):
            // real evidence of playback stutter distinct from decode/receive counts.
            var inFreezeCount = -1, inFramesRendered = -1, inFramesDropped = -1
            var inTotalFreezesDur = -1.0
            var inCodecId = "", outCodecId = ""
            // W-VIDTELFPS (2026-07-24) — see the read sites below. `-1` sentinel
            // keeps the "never fabricate a value we did not measure" contract:
            // a stats report without framesPerSecond ships -1, which the reader
            // renders as "X" rather than as a fake 0 fps.
            var outFps = -1, inFps = -1
            for (_, s) in report.statistics {
                guard let kind = s.values["kind"] as? String, kind == "video" else { continue }
                if s.type == "outbound-rtp" {
                    outFramesEnc = (s.values["framesEncoded"] as? NSNumber)?.intValue ?? outFramesEnc
                    outBytes = (s.values["bytesSent"] as? NSNumber)?.intValue ?? outBytes
                    outW = (s.values["frameWidth"] as? NSNumber)?.intValue ?? outW
                    // BUG3 DIAG (2026-07-11) — frameHeight was previously only
                    // captured on the INBOUND side (asymmetric); this is the
                    // sender-side counterpart, plus the fields that tell us
                    // whether the H265 hardware encoder is actually running
                    // (encoderImplementation), throttling (qualityLimitationReason),
                    // and whether real IDRs are going out (keyFramesEncoded) —
                    // none of which this codebase read anywhere before.
                    outH = (s.values["frameHeight"] as? NSNumber)?.intValue ?? outH
                    outKeyFramesEnc = (s.values["keyFramesEncoded"] as? NSNumber)?.intValue ?? outKeyFramesEnc
                    outEncoderImpl = (s.values["encoderImplementation"] as? String) ?? outEncoderImpl
                    outQualityLimit = (s.values["qualityLimitationReason"] as? String) ?? outQualityLimit
                    outCodecId = (s.values["codecId"] as? String) ?? outCodecId
                    // W-VIDTELFPS (2026-07-24, call db4e5b20) — framesPerSecond was
                    // never read, so iOS shipped NO fps at all and the tuning card
                    // rendered "X" for both tx and rx fps while Android showed 30/30.
                    // WebRTC-Stats exposes it on BOTH rtp directions; the poll simply
                    // ignored it. Real client gap (distinct from the reader-side
                    // attribution/alias gaps fixed in tune-report.py W-VIDTELATTR).
                    outFps = (s.values["framesPerSecond"] as? NSNumber)?.intValue ?? outFps
                } else if s.type == "inbound-rtp" {
                    inFramesDec = (s.values["framesDecoded"] as? NSNumber)?.intValue ?? inFramesDec
                    inFramesRec = (s.values["framesReceived"] as? NSNumber)?.intValue ?? inFramesRec
                    inBytes = (s.values["bytesReceived"] as? NSNumber)?.intValue ?? inBytes
                    inW = (s.values["frameWidth"] as? NSNumber)?.intValue ?? inW
                    inH = (s.values["frameHeight"] as? NSNumber)?.intValue ?? inH
                    inFreezeCount = (s.values["freezeCount"] as? NSNumber)?.intValue ?? inFreezeCount
                    inTotalFreezesDur = (s.values["totalFreezesDuration"] as? NSNumber)?.doubleValue ?? inTotalFreezesDur
                    inFramesRendered = (s.values["framesRendered"] as? NSNumber)?.intValue ?? inFramesRendered
                    inFramesDropped = (s.values["framesDropped"] as? NSNumber)?.intValue ?? inFramesDropped
                    inCodecId = (s.values["codecId"] as? String) ?? inCodecId
                    // W-VIDTELFPS — receiver-side counterpart, same rationale.
                    inFps = (s.values["framesPerSecond"] as? NSNumber)?.intValue ?? inFps
                }
            }
            // —
            // OBSERVABILITY FIRST per the suggested approach
            // ("read GoogCC's own exposed stats into the existing 3s
            // pollVideoStatsOnce loop as observability first, then adapt
            // the WS-relay path's AbrController rule engine for the native
            // SRTP path too"). This reads the SAME `candidate-pair
            // .availableOutgoingBitrate` field (bits/sec) that already
            // ships in the standard, non-Google-prefixed webrtc-stats
            // surface — libwebrtc's GoogCC congestion controller is the
            // ONLY writer of this field; it is unmodified upstream BWE
            // output, not a Q-Audion invention. Distinct lookup from the
            // `outbound-rtp`/`inbound-rtp` loop above: a `candidate-pair`
            // stats row carries no `kind` field, so the `kind == "video"`
            // guard above would silently skip it — mirrors the identical
            // succeeded-pair search `resolveAndApplyRouteTier` already
            // does for route-tier classification, kept separate here
            // rather than threaded through that method so this stays a
            // pure read with zero effect on route-tier/backpressure
            // behavior.
            //
            // PHASE 2 — W-BWECOMPOSE (2026-08-27).
            // This used to be read-only ("no app-level congestion
            // response is wired to it yet"). It now is: right below,
            // `_bweSenderCeiling.observe` folds this same sample into the
            // pure `BweSenderCeiling` decision helper (see its own kdoc for
            // the AIMD-mirroring shape and the composition into
            // `applyComposedVideoSenderClamp`), on a `true` return
            // (ceiling actually changed) re-applying the composed sender
            // clamp. The real-libwebrtc GoogCC computation this value comes
            // from is still untouched — this only ever narrows what the
            // RTP sender's `maxBitrateBps` is set to, one more min() term
            // alongside route-tier/backpressure/VBWCAP.
            var bweAvailableOutgoingBps = -1.0
            if let activePair = report.statistics.values.first(where: { s in
                    s.type == "candidate-pair" &&
                        ((s.values["state"] as? String) == "succeeded" ||
                            (s.values["nominated"] as? NSNumber)?.boolValue == true)
                }) {
                bweAvailableOutgoingBps = (activePair.values["availableOutgoingBitrate"] as? NSNumber)?.doubleValue
                    ?? bweAvailableOutgoingBps
            }
            if self._bweSenderCeiling.observe(rawAvailableOutgoingBps: bweAvailableOutgoingBps) {
                self.applyComposedVideoSenderClamp()
            }
            // Resolve codec mimeType + the ACTIVE sdpFmtpLine from the
            // referenced codec stats object — the fmtp Chromium/libwebrtc
            // actually negotiated (profile-id/tier-flag/level-id for H265),
            // independent of and complementary to raw-SDP-text inspection at
            // offer-creation time (see createOffer below).
            func mime(_ id: String) -> String {
                guard !id.isEmpty, let c = report.statistics[id] else { return "?" }
                return (c.values["mimeType"] as? String) ?? "?"
            }
            func fmtp(_ id: String) -> String {
                guard !id.isEmpty, let c = report.statistics[id] else { return "?" }
                return (c.values["sdpFmtpLine"] as? String) ?? "?"
            }
            // W-VIDTELATTR (2026-07-24, call db4e5b20) — carry the call_id. Android's
            // video.stats has always had one; iOS's had NONE anywhere in the record,
            // so the server-side tuning card could not find these events by call at
            // all (its primary lookup greps the jsonl for the call id) and fell back
            // to a session_id pass that then discarded them. Net effect: 23 real iOS
            // video.stats records per call were invisible and the card printed
            // "! video rx/tx: ios blind" — reading as "iOS never touched the camera"
            // when iOS had in fact encoded 948 frames. Matches how `video.stall`
            // already ships its call_id (inside attrs), so it is greppable exactly
            // like every other per-call video event. Emitted only when non-empty:
            // never fabricate an id we do not have.
            var statsAttrs: [String: Any] = [
                "out_frames_enc": outFramesEnc,
                "out_key_frames_enc": outKeyFramesEnc,
                "out_bytes": outBytes,
                "out_frame_w": outW,
                "out_frame_h": outH,
                "out_encoder_impl": outEncoderImpl.isEmpty ? "?" : outEncoderImpl,
                "out_quality_limit": outQualityLimit.isEmpty ? "?" : outQualityLimit,
                "out_codec": mime(outCodecId),
                "out_fmtp": fmtp(outCodecId),
                "in_frames_rec": inFramesRec,
                "in_frames_dec": inFramesDec,
                "in_bytes": inBytes,
                "in_frame_w": inW,
                "in_frame_h": inH,
                "in_freeze_count": inFreezeCount,
                "in_total_freezes_dur": inTotalFreezesDur,
                "in_frames_rendered": inFramesRendered,
                "in_frames_dropped": inFramesDropped,
                "in_codec": mime(inCodecId),
                "in_fmtp": fmtp(inCodecId),
                // W-VIDTELFPS — real measured fps on both directions (was never read).
                "out_fps": outFps,
                "in_fps": inFps,
                // — GoogCC's own live send-bandwidth estimate,
                // read-only (see the extraction site above for why this is
                // a separate lookup from the rtp rows above it). -1 = no
                // succeeded pair yet / field absent, never a fabricated 0.
                "bwe_available_outgoing_bps": bweAvailableOutgoingBps,
            ]
            let cid = self.pqcCallId
            if !cid.isEmpty { statsAttrs["call_id"] = cid }
            sink("video.stats", statsAttrs)
            // WIRE_SPEC §8.7 (INT-4a) — receiver decode-stall detection. Runs
            // on the stats callback thread; the controller is @unchecked
            // Sendable and these fields are touched ONLY here + on close (the
            // 3s single-timer serializes them).
            self.evaluateVideoStall(framesDecoded: inFramesDec, bytesReceived: inBytes)
            // W-BACKPRESSURE (2026-08-25) — CPU-limited encoder step-down,
            // fed by the SAME outbound-rtp `qualityLimitationReason` this
            // poll already reads for `out_quality_limit` above.
            self.evaluateBackpressure(qualityLimitationReason: outQualityLimit)
            // W-ROUTECLAMP (2026-08-25) — belt-and-braces poll for the
            // WHOLE call (not just post-connect): catches a silent
            // Direct<->Relay route demotion under continual ICE gathering
            // that `didChangeIceConnectionState` alone would miss. See
            // `resolveAndApplyRouteTier`'s doc for why this is a second,
            // separate `pc.statistics` round-trip rather than reusing
            // `report` directly (avoids a cross-closure typed-parameter
            // guess this box cannot grep-verify).
            self.resolveAndApplyRouteTier()
        }
    }

    /// WIRE_SPEC §8.7 (INT-4a) — decide whether the inbound video decode has
    /// stalled and, if so, fire `onVideoStallDetected` so AppState can nudge
    /// the sender via `video_keyframe_request`. Pure state machine over the
    /// monotonic `framesDecoded` / `bytesReceived` counters:
    ///   - no inbound video yet (framesDecoded < 0): reset, do nothing.
    ///   - framesDecoded advanced since last poll: healthy, reset.
    ///   - framesDecoded flat BUT bytesReceived advanced (frames arriving,
    ///     none decoding → missing keyframe): count a stalled poll; at the
    ///     threshold, fire once and re-arm (so a persistent stall re-nudges
    ///     every threshold window, the API-layer 1/s limiter absorbing bursts).
    ///   - framesDecoded flat AND bytesReceived flat (no media at all): NOT a
    ///     decode stall (nothing to recover) → reset, don't nudge.
    private func evaluateVideoStall(framesDecoded: Int, bytesReceived: Int) {
        // No inbound video RTP present (no inbound-rtp video stat) → nothing
        // to recover. The -1 sentinel means the stat was absent this poll.
        guard framesDecoded >= 0 else {
            _lastFramesDecoded = -1
            _lastBytesReceived = -1
            _videoStallPolls = 0
            return
        }
        let framesAdvanced = _lastFramesDecoded >= 0 && framesDecoded > _lastFramesDecoded
        let bytesAdvanced = _lastBytesReceived >= 0 && bytesReceived > _lastBytesReceived
        defer {
            _lastFramesDecoded = framesDecoded
            _lastBytesReceived = bytesReceived
        }
        // First observation (no prior sample) → establish the baseline only.
        guard _lastFramesDecoded >= 0 else {
            _videoStallPolls = 0
            return
        }
        if framesAdvanced {
            _videoStallPolls = 0
            return
        }
        // Frames flat. Only a STALL if bytes are still arriving (frames land
        // but don't decode → decoder waiting on a keyframe). No bytes = idle.
        guard bytesAdvanced else {
            _videoStallPolls = 0
            return
        }
        _videoStallPolls += 1
        if _videoStallPolls >= videoStallPollThreshold {
            _videoStallPolls = 0  // re-arm for the next window
            print("[WebRtcCallController] INT-4a — inbound video decode STALLED (framesDecoded flat, bytes still arriving) → requesting keyframe")
            onVideoStallDetected?()
        }
    }

    public func peerConnection(_ pc: QAudionPeerConnection,
                               didChangeSignalingState s: RTCSignalingState) {
        // W419 — log signaling state transitions for end-to-end visibility
        // into the SDP exchange flow.
        let stateName: String
        switch s {
        case .stable:               stateName = "stable"
        case .haveLocalOffer:       stateName = "haveLocalOffer"
        case .haveLocalPrAnswer:    stateName = "haveLocalPrAnswer"
        case .haveRemoteOffer:      stateName = "haveRemoteOffer"
        case .haveRemotePrAnswer:   stateName = "haveRemotePrAnswer"
        case .closed:               stateName = "closed"
        @unknown default:           stateName = "unknown(\(s.rawValue))"
        }
        print("[WebRTC] signaling state → \(stateName)")
    }

    public func peerConnection(_ pc: QAudionPeerConnection,
                               didReceiveRemoteAudioTrack track: RTCAudioTrack) {
        // W466 — confirm the remote audio track arrived. If this never
        // logs, the peer never published audio (or SDP m-line missing).
        //
        // IOS-C4b (2026-08-26) — when both peers negotiated
        // CallCapabilities.audioSrtpV1, `pc.usingNativeAudioSrtp` is already
        // `true` (set inside `QAudionPeerConnection`'s own `didAdd
        // rtpReceiver`, BEFORE this delegate callback runs) and the track is
        // ALREADY the real call audio — this is the ONE case where W574d's
        // disable must NOT run, or the native audio-srtp path would play
        // silence despite negotiating correctly.
        guard !pc.usingNativeAudioSrtp else {
            print("[WebRTC] remote AUDIO track received — audio-srtp negotiated, playback stays ENABLED (native path)")
            onRemoteAudioTrack?(track)
            return
        }
        // W574d — DISABLE playback of the remote SRTP audio. Voice rides
        // the sealed relay path only; the Android peer keeps its SRTP mic
        // track enabled, and before this gate its voice played out of the
        // loudspeaker DURING RING (the responder's answer is created at
        // call_incoming time, so ICE+DTLS complete pre-answer — there is
        // no CallKit/session gate on WebRTC playout). Disabling the track
        // also stops the post-answer double-audio (SRTP + relay).
        track.isEnabled = false
        print("[WebRTC] remote AUDIO track received — playback disabled (sealed relay carries voice)")
        onRemoteAudioTrack?(track)
    }

    /// IOS-C4b (2026-08-26) — attach the native AUDIO FrameCryptor + the
    /// PCM-tap-parity RX renderer to the inbound SRTP audio receiver. Runs
    /// on the WebRTC signalling thread. Mirrors
    /// `didReceiveRemoteVideoReceiver` immediately above and Android's
    /// `PeerConnectionHolder.onTrack` AUDIO_SRTP_V1 branch
    /// (`pendingReceiverForAudioCryptor` + `flushPendingAudioCryptors`).
    public func peerConnection(_ pc: QAudionPeerConnection,
                               didReceiveNativeAudioSrtpReceiver receiver: RTCRtpReceiver) {
        // W-AUDIOAEADREKEY (2026-09-02) — B3: wire the cryptor's
        // decrypt-fail state callback to the controller's own closure,
        // mirroring the video receiver wiring immediately above.
        // Idempotent (re-assigns the same closure) across every
        // `didReceiveNativeAudioSrtpReceiver` call, including a mid-call
        // rebind — the closure lives on the OUTER `NativeAudioFrameCryptor`
        // holder, not the transient `RTCFrameCryptor` `attachReceiver`/
        // `rebindReceiver` recreate underneath it.
        let cryptor = pc.ensureNativeAudioCryptor()
        cryptor.onDecryptFailure = { [weak self] in
            print("[WebRtcCallController] W-AUDIOAEADREKEY: audio receiver cryptor decrypt-fail")
            self?.onAudioDecryptFailureDetected?()
        }
        let attached = pc.attachAudioReceiverCryptor(receiver) { [weak self] pcm in
            // PCM-TAP PARITY — see NativeAudioPcmTap's own doc. Feeds the
            // SAME Guardian/VoiceAnalysis
            // consumers the sealed-DataChannel decode
            // path already feeds; `processIncomingAudio` never runs on an
            // audio-srtp call (the peer sends real RTP, not sealed frames),
            // so without this wiring those consumers would silently see
            // zero frames for the call's whole life.
            self?.onNativeAudioSrtpRxPcm?(pcm)
        }
        print("[WebRtcCallController] IOS-C4b: native audio receiver cryptor attached=\(attached)")
        // W-SRTPRXDIAG (2026-08-30) — remote-visible twin of the print
        // above. `rxc` is redactor-verified; "rxcryptor" is silently
        // dropped by ship-ios-logs.py, which is exactly how the silent
        // iOS<->iOS call on 1049 ended up with NO remote evidence of
        // whether the receiver cryptor ever attached.
        log?("audiosrtp rxc=\(attached ? 1 : 0)")
        // Publish the session key now if it's already held (idempotent —
        // same "opportunistic install" pattern as the video receiver
        // handler right above); the pqcSessionKey didSet / acceptPeerCapabilities
        // paths (re)publish on arrival/rotation.
        installAudioSrtpIfPossible()
    }

    public func peerConnection(_ pc: QAudionPeerConnection,
                               didReceiveRemoteVideoTrack track: RTCVideoTrack) {
        // W466 — confirm the remote video track arrived.
        print("[WebRTC] remote VIDEO track received — enabled=\(track.isEnabled)")
        // R-4 (sovereign-only): a sovereign user only accepts video under
        // sovereign-grade keys; phone-level video keys do not qualify, so
        // when the policy is on we REJECT incoming video outright rather
        // than rendering it. Disable the track (stops decode/render) and
        // do NOT forward it to the UI callback. Mirrors Android rejecting
        // incoming video under sovereign-only.
        if shouldRejectIncomingVideo() {
            track.isEnabled = false
            print("[WebRTC] remote VIDEO track REJECTED — sovereign-only policy active (R-4)")
            return
        }
        // Remote diagnostics: the inbound video track arrived on the iOS side.
        videoTelemetry?("video.remote_track", [
            "track_id": track.trackId,
            "enabled": track.isEnabled,
            "use_sframe": peerNegotiated()?.useSFrame ?? false,
        ])
        onRemoteVideoTrack?(track)
    }

    /// Attach the native RTCFrameCryptor to the inbound video receiver (decrypts
    /// peer video). Runs on the WebRTC signalling thread (correct place to build
    /// RTCFrameCryptor). Mirrors Android enableVideoFrameCryptorOnReceiver.
    public func peerConnection(_ pc: QAudionPeerConnection,
                               didReceiveRemoteVideoReceiver receiver: RTCRtpReceiver) {
        // R-4: never attach a receiver cryptor when rejecting incoming video
        // (the track is already disabled in didReceiveRemoteVideoTrack).
        if shouldRejectIncomingVideo() { return }
        // Create the cryptor holder now even if the PQC key hasn't arrived — the
        // KeyProvider discards frames until setKey runs, so attaching the
        // receiver early avoids the receiver-before-key deadlock.
        let cryptor = pc.ensureNativeVideoCryptor()
        // W-KFFAST (2026-08-25) — wire the cryptor's decrypt-fail state
        // callback to the controller's own closure. Idempotent (re-assigns
        // the same closure) across every `didReceiveRemoteVideoReceiver`
        // call, including relatch/rebind — the closure lives on the
        // OUTER `NativeVideoFrameCryptor` holder, not the transient
        // `RTCFrameCryptor` instance `attachReceiver`/`rebindReceiver`
        // recreate underneath it, so it survives a mid-call rebind
        // without needing to be re-set there.
        cryptor.onDecryptFailure = { [weak self] in
            print("[WebRtcCallController] W-KFFAST: receiver cryptor decrypt-fail — requesting peer keyframe")
            self?.onDecryptFailureDetected?()
        }
        // Publish the frame keys if we already hold a session key (idempotent); the
        // pqcSessionKey didSet path (re)publishes it on arrival/rotation.
        _ = ensureVideoSealerInternal()
        let attached = pc.attachVideoReceiverCryptor(receiver)
        print("[WebRtcCallController] native video receiver cryptor attached=\(attached)")
        print("video rx att=\(attached ? 1 : 0)")
        // WIRE_SPEC §8.7 — the attach may have just completed the
        // "receiver cryptor attached AND keyed" pair (receiver arriving
        // AFTER key+caps). One-shot inside.
        notifyInboundVideoReadyIfNeeded()
    }
}
#endif
