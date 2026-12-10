import Foundation

/// W-FLAGS -- remote feature-flag client (public, un-authed JSON poll).
///
/// Fetches a flat JSON dict of NON-SECRET booleans/strings from a public
/// static file (https://dash.bcrypto.com/flags.json), atomically swaps an
/// in-memory dict, persists it to UserDefaults, and exposes typed lookups
/// with a compiled fail-safe default. The remote file can ONLY relax or
/// restrict behaviour for keys the app already understands; an unknown or
/// absent key always resolves to the caller-supplied default.
///
/// **API design (CLAUDE.md section 16):** `start(...)` takes a PRIMITIVE
/// `flagsUrl` String only -- never AppState, never a closure dragging a
/// non-Sendable type into the signature. Same canonical shape as
/// `LiveLogStreamer.start(serverUrl:getToken:getUserId:)` and
/// `MetricKitDiagnostics.start()`. Section 13 honoured throughout: every
/// log argument is a single pre-bound `let line: String`, all formatting
/// lives in top-level static helpers, no inline `+` / interpolation /
/// `String(num)` inside any `Task { ... }` closure, `String(describing:)`
/// only. Pure ASCII. No new SPM dependency -- `URLSession` + `Foundation`.
///
/// **Trust model:** the flags host (dash.bcrypto.com) is NOT the pinned
/// voip host (voip.bcrypto.com). `PinnedURLSession` pins the voip cert
/// chain and would REJECT dash.bcrypto.com, so this deliberately uses a
/// PLAIN `URLSession` (default config -- system CA validation over HTTPS,
/// Let's Encrypt via Caddy). The payload is public and carries no secrets,
/// so no token and no cert pinning are required or wanted. This keeps the
/// flag fetch fully decoupled from the auth/voip backend (public read).
///
/// **SECURITY:** flags.json is served un-authed from a single static Caddy
/// route. It MUST contain ONLY non-secret booleans/strings -- never a key,
/// token, or any secret. This client treats it as untrusted public input:
/// it only reads keys the app already knows, and any value type other than
/// Bool/String for a requested key falls through to the compiled default.
///
/// **Fail-safe:** any network/parse failure leaves the last good cache in
/// place (or the compiled defaults on first run). Flags never block app
/// launch -- the refresh is fire-and-forget on a background `Task`, and the
/// periodic refresh runs on a `Timer` off the launch path.
///
/// **Known keys** (the ONLY keys the app reads from flags.json; any other
/// key in the remote file is ignored, and an absent key resolves to the
/// caller's compiled default). Per-user overlay targeting is itself
/// allowlisted (`overlayEligibleKeys`, W-5POINT6HARDEN) -- a key not on
/// that list can never resolve differently for one account than another,
/// even via the authenticated overlay:
///
///   | key                      | type | default               | effect                                   |
///   |--------------------------|------|-----------------------|------------------------------------------|
///   | `LOG_OTLP_EXPORT_ENABLED`| Bool | `true` | RUNTIME kill-switch for the log SHIPPER (`LiveLogWorker.tick`, driven by `LiveLogStreamer`), ANDed with the user's local consent (`LiveLogStreamer.isEnabled`, default OFF) -- it can only ever turn shipping OFF, never ON for a device without consent. `false` STOPS uploads on an already-shipped build within the ~15 min refresh window; `true`/absent allow them. **Gates SHIP only -- egress REDACTION (`RuntimeLogSink.redactStructured`) is unconditional and is NEVER gated on this or any flag.** |
///   | `ios_bypass_echo_duck`   | Bool | `true` | Remote kill-switch for the TX echo ducker (`BypassEchoDuck`, W-BYPASSDUCK) that runs only while VP-IO is bypassed AND the output is the loudspeaker (`CallsGate.bypassEchoDuckEnabled()`, read once per call at capture creation). `false` switches it off for the next call; `true`/absent leave it armed. Public flags only -- not overlay-eligible. |
///   | `ios_dc_wedge_fallback`  | Bool | `true` | W-DCWEDGE kill-switch of the DataChannel-wedge diversion: `true`/absent = while the sealed-audio DataChannel is wedged (send queue stuck over 1500 B for 1 s or 15 shed frames in a row, released only after 3 s drained + a frame received on it) the audio TX goes on the WS relay; `false` = the pre-W-DCWEDGE routing (frames over the back-pressure threshold are dropped, nothing is diverted, a shed hangup / NACK is lost as before). Read once per call, at its first encrypted TX frame (`CallService.refreshDcWedgeFlag`); it can only turn the diversion OFF, never enable anything new. |
///   | `calls.native_srtp_kill` | Bool | `false` | W-NATIVESRTPKILL -- remote kill switch for the native-SRTP audio path, checked at every per-call snapshot decision (`AppState.logNativeSrtpSnapshot`). `true` forces THAT call's snapshot to `false` WITHOUT touching the persisted local override slot (`CallCapabilities.savePersistedAudioSrtpOverride`, now written only by the crash-streak safety net -- there is no more user-facing toggle, W-SRTPALWAYSON 2026-09-29/30: native SRTP audio is the unconditional default on every build). `false`/absent leaves the snapshot at whatever the compiled default (always on) or the crash-streak safety net already decided. Same key name on Android (`FeatureFlags`), so one flag flip kills the feature on both platforms at once. Public flags only -- not overlay-eligible (a kill switch that could be scoped to one account is not a fleet-wide safety net). |
///   | `enigma_mode.enabled` | Bool | `true` (kill switch) | Enigma mode (visual effect only, a port of the Android feature): compiled default ON, resolved through `FeatureFlags.killSwitch`, so the file can only switch it OFF. On (absent or `true`): Settings > Privacy > "Modalita' Enigma" (Off / Leggera / Scenografica, stored default Off) is offered and the chat can morph a message into its real packet and back; `false` hides the entry and switches the effect off whatever the user stored. A `true` in the file can never turn on a build whose compiled default is off. It changes nothing about the messages (no byte on the wire, no nonce, no tag check). Read live from the PUBLIC flags file only (`EnigmaFeature.flagOn`); deliberately NOT in `overlayEligibleKeys`: a user-visible feature that differs by account is what Guideline 5.6 forbids. Same key name on Android. |
///   | `mesh_ble.enabled` | Bool | `true` (kill switch) | Bluetooth mesh (`MeshFeature.enabled`, resolved through `FeatureFlags.killSwitch`): compiled default ON, so the public file can only switch it OFF. On: the mesh entry point in the chat, the Settings toggle and the radio are available, but the radio still starts only after the user's one-time explicit consent (`MeshConsent` / `MeshStartGate`). `false` hides every entry point and stops a running radio at the next refresh. A `true` in the file can never turn on a build whose compiled default is off. Public flags only -- not overlay-eligible. Same key name on Android. |
///   | `location_share.enabled` | Bool | `true` (kill switch) | Location sharing in chat (`LocationShareCenter.isFeatureEnabled`, WIRE_SPEC 14, docs/LOCATION_SHARING.md): the "Posizione" entry of the composer, the live strip, the conversation-list chip and the Settings list appear only while it is `true`; `false` hides them and ends the live shares this device is running (the final frame and the stop go out first). Cards that were received still render. Compiled default ON, resolved through `FeatureFlags.killSwitch` (`LocationShareCenter.compiledDefault`): absent or non-Bool reads ON and the public file can only switch it OFF; it is never read from the per-account overlay, so it resolves the same for every account. It is a client gate only: the server relays `eph_relay` whatever the flag says. Same key name on Android and Desktop. |
///   | `peer_diag.enabled` | Bool | `true` (kill switch) | Answering a server diagnostics request (`PeerDiagFeature`, `PeerDiagResponder`), resolved through `FeatureFlags.killSwitch`: compiled ON, so the public file can only switch it OFF. `false` makes the responder ignore every request (no ack, no ring read, no upload) and stops a pending one before its next step. The diagnostics toggle in Settings stays the consent either way. Public flags only -- not overlay-eligible.
///   | `voice.diag_lines` | Bool | `false` | Whether the per-call lines of the contact-voice check (`QA-VOICE`, each with a call number and no contact) are written for this account (`VoiceCallWiring.setLogging`, read at every line). Overlay-eligible: it is a logging flag and changes nothing the user sees, and the id-free daily counters do not depend on it. |
///   | `pqc.mldsa_publish` | Bool | `true` (kill switch) | Whether this device adds its second signature key and certificate to the identity bundle it publishes (`MldsaPublishPolicy.flagKey`), resolved through `FeatureFlags.killSwitch`: compiled ON, so the public file can only switch it OFF. `false` makes the next publish go out without the extra fields (the device republishes once when the value changes). It changes nothing for calls. Public flags only -- not overlay-eligible. Same key name on Android. |
///   | `calls.plp_sw3` | Bool | `true` (kill switch) | The Opus loss-protection policy for calls (`CallsGate.plpSw3Enabled()`, read once per call and group call start, resolved through `FeatureFlags.killSwitch`): compiled ON, so the public file can only switch it OFF. On: no in-band redundancy while the measured loss is low, the loss hint raised to 3 from 4 percent (back off below 2 percent; how much in-band FEC that yields depends on the coded mode), on the native path and on the custom wire. `false` brings back the standing floor of 10 percent at the next call. It changes no bitrate, packet size or cipher. Public flags only -- not overlay-eligible. Same key name on Android. |
///   | `calls.ring_signaling_only` | -- | (not read) | REMOVED (v6 timer round, T2): the callee has ONE path, answer first (WIRE_SPEC 3.7.4 R-ANSWER-FIRST). A flags.json that still carries this key is ignored; no code reads it. |
///   | `calls.p2p_probe_kill` | Bool | `false` | D6 (2026-09-28, TURN-stuck-on-P2P fix, owner-requested) -- remote kill switch for the P2P-probe ICE restart (`QAudionWebRtcCallController.startP2pProbeWatch`/`P2pProbeDecisions`), which tries ONE ICE restart on an already-connected call still stuck on a TURN relay pair to see if a direct pair is now reachable. Wired via `p2pProbeKillSwitchProvider` (this engine target cannot import `FeatureFlags` directly) and re-read LIVE on every probe-gate tick, not latched at `call_incoming` -- the probe only ever fires minutes into a call, so a flag flip should take effect immediately. `absent`/`false` = probe active (default); `true` = never probe, on any call, until the flag flips back. Same key name on Android (`CallCapabilities.p2pProbeKillSwitchActive`), so one flag flip kills the feature on both platforms at once. Public flags only -- not overlay-eligible (same fleet-wide-safety-net reasoning as `calls.native_srtp_kill`). |
///   | `calls.ice_fastswitch` | Bool | `false` | Faster media switch on a network change during a 1:1 call. `true`: during an ACTIVE call a path edge reconnects the signalling socket at once (instead of waiting for the keepalive), an interface-change ICE restart reuses the ICE servers the connection already holds (no relay UDP re-probe) and primes gathering immediately; the 3 s restart debounce and the 10 s single-flight gate are unchanged. `false`/absent: unchanged behaviour. Read ONCE per call at wiring in `AppState` (`CallFlagProviders.snapshot`) and handed to `QAudionWebRtcCallController.iceFastSwitchProvider`; the engine copies it to `CallFastSwitchGate` for the signalling socket. Public flags only. |
///   | `calls.dtls_answer_passive_kill` | Bool | `false` | TRACK B (2026-09-29, "phone always DTLS server when answering", owner-requested) -- remote kill switch for forcing this phone's own answer to `a=setup:passive` (DTLS server) on the first negotiation of a call, when the remote offer carried `a=setup:actpass` -- see `forcePassiveRoleForFreshAnswer` in `QAudionPeerConnection.swift`. Wired via `dtlsAnswerPassiveKillSwitchProvider` (this engine target cannot import `FeatureFlags` directly), read ONCE per call at `QAudionPeerConnection.init`. `absent`/`false` = fix active (default); `true` = revert to libwebrtc's stock `active` answerer default. Same key name on Android (`CallCapabilities.dtlsAnswerPassiveKillSwitchActive`), so one flag flip kills the feature on both platforms at once. Public flags only -- not overlay-eligible (same fleet-wide-safety-net reasoning as `calls.native_srtp_kill`). |
///   | `guardian.force_inert` | Bool | `false` | A/B and kill switch of the Guardian check of the received speech. While no model is validated the check is already inert (no model loaded, no window, nothing published) for every account except those with `voice.diag_lines`; `true` makes it inert for every account, those too (`GuardianInertPolicy`, read once at the start of a call, through `VoiceBackgroundTaskBridge`). Public flags only. Same key name on Android. |
///   | `calls.bt_hfp_band_hint` | Bool | `false` | Optional ceiling on the audio band the native Opus encoder codes while the microphone is a Bluetooth hands-free link at 16 kHz or less (`EncoderBandHint`, `EncoderBandHintController`): 8000 Hz playback rate for an 8 kHz link, 16000 for a 16 kHz link. Off by default; `true` switches it on for a field comparison, from the next route evaluation of a running call. Read through `EncoderBandHintController.flagProvider` (set in `QAudionApp`; the engine cannot import `FeatureFlags`). Does nothing on a WebRTC build without the native setter. Same key name on Android. Public flags only. |
@MainActor
public final class FeatureFlags {

    public static let shared = FeatureFlags()

    /// Posted on the main actor after every successful fetch of the public file
    /// (the new values are already in place when it fires).
    public static let didRefreshNotification = Notification.Name("qaudion.featureflags.didRefresh")

    /// UserDefaults key holding the last successfully fetched dict.
    private static let cacheKey: String = "qaudion.featureflags.cache.v1"

    /// Refresh cadence. ~15 min: short enough that a flag flip lands within
    /// a session, long enough to be effectively free (one tiny GET).
    private static let refreshIntervalSeconds: TimeInterval = 15.0 * 60.0

    /// UserDefaults key for the per-user overlay (see `startAuthenticated`).
    private static let overlayCacheKey: String = "qaudion.featureflags.overlay.v1"

    private var flagsUrl: String?
    private var cache: [String: Any] = [:]
    /// Per-user / per-group flags from the AUTHENTICATED endpoint, layered
    /// over `cache`. Empty until a signed-in refresh succeeds.
    private var overlay: [String: Any] = [:]
    private var apiBaseUrl: String?
    private var tokenProvider: (@MainActor () -> String?)?
    private var overlayInflight: Bool = false
    private var timer: Timer?
    private var isStarted: Bool = false
    private var inflight: Bool = false

    private init() {
        self.cache = FeatureFlags.loadCache()
        self.overlay = FeatureFlags.loadOverlay()
    }

    // MARK: - Lifecycle (CLAUDE.md section 16 -- primitive-only signature)

    /// Start the client. Idempotent. Primitive-only signature per
    /// CLAUDE.md section 16 (no AppState, no closures). Kicks one
    /// background refresh immediately, then schedules a periodic one.
    public func start(flagsUrl: String) {
        if isStarted { return }
        isStarted = true
        self.flagsUrl = flagsUrl
        let target: String = flagsUrl
        let line: String = "FeatureFlags started url=" + target
        RTLog.info("featureflags", line)
        refresh()
        scheduleTimer()
    }

    /// Start the AUTHENTICATED overlay poll.
    ///
    /// The public file this class was built around is served un-authed from a
    /// static route, so it is by construction the same for everybody. Fine for
    /// a global default, useless for anything targeted: a flag turned on for
    /// one user, or for a team, cannot appear in a document anyone can read.
    /// Android has read the authenticated /api/v1/flags — which applies
    /// per-user and per-group overrides — since it existed, so an operator
    /// enabling a feature for one person watched it work on Android and do
    /// nothing on every iPhone.
    ///
    /// Layered, not replaced: the public file stays the base (it works before
    /// login and on a cold start with no token) and this overlays whatever the
    /// server resolves for THIS user on top. A key absent from the overlay
    /// falls through to the public value, then to the compiled default.
    ///
    /// Primitive + closure signature, matching
    /// LiveLogStreamer.start(serverUrl:getToken:getUserId:) — never AppState.
    public func startAuthenticated(apiBaseUrl: String, getToken: @escaping @MainActor () -> String?) {
        self.apiBaseUrl = apiBaseUrl
        self.tokenProvider = getToken
        let line: String = "FeatureFlags authenticated overlay armed base=" + apiBaseUrl
        RTLog.info("featureflags", line)
        refreshOverlay()
    }

    /// Fire-and-forget refresh of the per-user overlay. No token, no call.
    public func refreshOverlay() {
        if overlayInflight { return }
        guard let base = apiBaseUrl, let token = tokenProvider?(), !token.isEmpty else { return }
        var urlString: String = base
        if urlString.hasSuffix("/") { urlString.removeLast() }
        urlString += "/api/v1/flags"
        guard let url = URL(string: urlString) else { return }
        overlayInflight = true
        Task {
            await self.fetchOverlay(url: url, token: token)
        }
    }

    private func fetchOverlay(url: URL, token: String) async {
        let session: URLSession = PinnedURLSession.auxiliary(for: self.apiBaseUrl ?? url.absoluteString)
        var request: URLRequest = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = URLRequest.CachePolicy.reloadIgnoringLocalCacheData
        request.timeoutInterval = 15.0
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        do {
            let pair = try await session.data(for: request)
            let data: Data = pair.0
            let response: URLResponse = pair.1
            if !FeatureFlags.isHttpOk(response) {
                self.overlayInflight = false
                let code: String = FeatureFlags.httpStatusString(response)
                let line: String = "overlay non-200 status=" + code
                RTLog.warn("featureflags", line)
                return
            }
            let parsed: [String: Any] = FeatureFlags.parseOverlayResponse(data)
            // An empty overlay is a legitimate answer — this user has no
            // override — so it is applied rather than treated as a failure.
            // Only a transport or parse error keeps the previous one.
            self.overlay = parsed
            FeatureFlags.saveOverlay(parsed)
            self.overlayInflight = false
            let summary: String = FeatureFlags.summarize(parsed)
            let line: String = "overlay fetched: " + summary
            RTLog.info("featureflags", line)
        } catch {
            self.overlayInflight = false
            let reason: String = FeatureFlags.errorString(error)
            let line: String = "overlay failed -- keeping last reason=" + reason
            RTLog.warn("featureflags", line)
        }
    }

    #if DEBUG
    /// Test-only: empty the in-memory public map and overlay, so a lookup
    /// resolves to the compiled default whatever the network or the cache did.
    /// Does not touch the persisted copies.
    func resetForTests() {
        cache = [:]
        overlay = [:]
    }
    #endif

    /// Drop the per-user overlay — call on sign-out, or the next account on
    /// this device inherits the previous one's flags.
    public func clearOverlay() {
        overlay = [:]
        UserDefaults.standard.removeObject(forKey: FeatureFlags.overlayCacheKey)
    }

    /// Fully tear down the periodic refresh. Safe to call when not started.
    public func stop() {
        timer?.invalidate()
        timer = nil
        isStarted = false
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval: TimeInterval = FeatureFlags.refreshIntervalSeconds
        let t: Timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { @MainActor in
                FeatureFlags.shared.refresh()
                FeatureFlags.shared.refreshOverlay()
            }
        }
        RunLoop.main.add(t, forMode: RunLoop.Mode.common)
        timer = t
    }

    // MARK: - Fetch (plain URLSession -- NOT PinnedURLSession; see header)

    /// Fire-and-forget refresh. Safe to call repeatedly; never throws,
    /// never blocks. On success it atomically overwrites the in-memory +
    /// persisted cache; on any failure it leaves the existing cache
    /// untouched (fail-safe to last-known, else compiled defaults).
    public func refresh() {
        if inflight { return }
        guard let urlString = flagsUrl,
              let url = URL(string: urlString) else { return }
        inflight = true
        Task {
            await self.fetch(url: url)
        }
    }

    private func fetch(url: URL) async {
        let session: URLSession = URLSession(configuration: URLSessionConfiguration.default)
        var request: URLRequest = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = URLRequest.CachePolicy.reloadIgnoringLocalCacheData
        request.timeoutInterval = 15.0
        do {
            let pair = try await session.data(for: request)
            let data: Data = pair.0
            let response: URLResponse = pair.1
            let ok: Bool = FeatureFlags.isHttpOk(response)
            if !ok {
                self.inflight = false
                let code: String = FeatureFlags.httpStatusString(response)
                let line: String = "fetch non-200 status=" + code
                RTLog.warn("featureflags", line)
                return
            }
            let parsed: [String: Any] = FeatureFlags.parse(data)
            if parsed.isEmpty {
                self.inflight = false
                let line: String = "fetch parsed empty -- keeping last cache"
                RTLog.warn("featureflags", line)
                return
            }
            // Atomic swap: replace the whole dict, then persist.
            self.cache = parsed
            FeatureFlags.saveCache(parsed)
            self.inflight = false
            let summary: String = FeatureFlags.summarize(parsed)
            let line: String = "fetched: " + summary
            RTLog.info("featureflags", line)
            // W-MESHFLAGVIS (2026-08-13) — the line above carries real flag
            // KEY NAMES (`LOG_OTLP_EXPORT_ENABLED` alone is a 23-char run of
            // letters), long enough to trip the shipper's fail-closed
            // redactor and vanish whole — "the public fetch succeeded" and
            // "it silently failed" then look identical off-device. This one
            // is numeric-only on purpose so it survives regardless.
            let countLine: String = "flags cache_set n=" + String(describing: parsed.count)
            RTLog.info("featureflags", countLine)
            // A kill switch has to act on what is already running, not only on
            // the next launch: the Bluetooth radio listens for this.
            NotificationCenter.default.post(name: FeatureFlags.didRefreshNotification, object: nil)
        } catch {
            self.inflight = false
            let reason: String = FeatureFlags.errorString(error)
            let line: String = "fetch failed -- keeping last cache reason=" + reason
            RTLog.warn("featureflags", line)
        }
    }

    // MARK: - Overlay allowlist (W-5POINT6HARDEN, 2026-09-18)

    /// Keys the per-user AUTHENTICATED overlay is permitted to answer for.
    /// The public flags.json resolves to one value for every install (one
    /// file, one value, for everyone). The authenticated
    /// overlay is per-user/per-group BY DESIGN (see `startAuthenticated`'s
    /// doc), so any key resolved through it could in principle be set
    /// differently for one account than another. Default-deny: a key not
    /// in this set NEVER reads the overlay, no matter what the server
    /// sends -- only a key explicitly reviewed and added here can be
    /// account-targeted. `LOG_OTLP_EXPORT_ENABLED` can only ever turn
    /// telemetry SHIPPING off (never on, and it changes no rendered UI), so
    /// per-account targeting of it changes no visible behavior. `voice.diag_lines`
    /// is the other member: it only decides whether the per-call lines of the
    /// contact-voice check (`QA-VOICE`, each with a call number) are written for
    /// that account; it is a logging flag too, it changes nothing the user sees,
    /// and it is off for every account that does not have it.
    ///
    /// `location_share.enabled` is NOT a member: location sharing ships ON and its flag is a kill switch read from the public file
    /// only (`killSwitch`), so a visible feature never differs by account.
    private static let overlayEligibleKeys: Set<String> = ["LOG_OTLP_EXPORT_ENABLED", "voice.diag_lines"]

    // MARK: - Typed lookups (compiled default always wins on absence)

    /// Resolve a Bool flag. Returns `def` when the key is absent or the
    /// stored value is not a Bool. The compiled default is the fail-safe.
    public static func bool(_ key: String, _ def: Bool) -> Bool {
        // Overlay first, but only for an allowlisted key -- see
        // `overlayEligibleKeys`. Every other key ignores the overlay
        // entirely and reads the SAME public cache every install does.
        if overlayEligibleKeys.contains(key), let b = FeatureFlags.shared.overlay[key] as? Bool {
            return b
        }
        let value = FeatureFlags.shared.cache[key]
        guard let b = value as? Bool else { return def }
        return b
    }

    /// Resolve a String flag. Returns `def` when the key is absent or the
    /// stored value is not a String. The compiled default is the fail-safe.
    public static func string(_ key: String, _ def: String) -> String {
        if overlayEligibleKeys.contains(key), let s = FeatureFlags.shared.overlay[key] as? String {
            return s
        }
        let value = FeatureFlags.shared.cache[key]
        guard let s = value as? String else { return def }
        return s
    }

    // MARK: - Kill switches (compiled default is the ceiling)

    /// Resolve a feature that ships ON and that the public flags file may only
    /// switch OFF. The compiled default is the ceiling: a flag file can take a
    /// feature away from every install, but it can never give an install a
    /// feature that this build was compiled without. What the build was
    /// reviewed with is therefore always the most the build can do.
    ///
    /// Reads the PUBLIC file only, never the per-account overlay, so a kill
    /// switch resolves to the same value for every account (a visible feature
    /// that differs by account is what Guideline 5.6 forbids), then applies
    /// `resolveKillSwitch`.
    public static func killSwitch(_ key: String, compiledDefault: Bool) -> Bool {
        let remote: Bool? = FeatureFlags.shared.cache[key] as? Bool
        return resolveKillSwitch(compiledDefault: compiledDefault, remote: remote)
    }

    /// The rule itself, over plain values so it can be tested without the
    /// singleton: compiled OFF is OFF whatever the file says; compiled ON is
    /// ON unless the file says `false` for the key. An absent or non-Bool value
    /// (`remote == nil`) leaves the compiled default in force.
    nonisolated static func resolveKillSwitch(compiledDefault: Bool, remote: Bool?) -> Bool {
        guard compiledDefault else { return false }
        return remote ?? true
    }

    // MARK: - Persistence

    private static func loadCache() -> [String: Any] {
        guard let raw = UserDefaults.standard.data(forKey: cacheKey) else { return [:] }
        return parse(raw)
    }

    private static func loadOverlay() -> [String: Any] {
        guard let raw = UserDefaults.standard.data(forKey: overlayCacheKey) else { return [:] }
        return parse(raw)
    }

    private static func saveOverlay(_ dict: [String: Any]) {
        let normalized: [String: Any] = filterScalar(dict)
        guard JSONSerialization.isValidJSONObject(normalized) else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: normalized,
                                                     options: []) else { return }
        UserDefaults.standard.set(data, forKey: overlayCacheKey)
    }

    private static func saveCache(_ dict: [String: Any]) {
        let normalized: [String: Any] = filterScalar(dict)
        guard JSONSerialization.isValidJSONObject(normalized) else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: normalized,
                                                     options: []) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey)
    }

    // MARK: - Parsing helpers (top-level -- section 13 keeps closures clean)

    /// Decode a JSON object into a flat dict, keeping ONLY Bool and String
    /// scalar values. Anything else (numbers, nested objects, arrays, null)
    /// is dropped, so a malformed or hostile payload can never inject a
    /// non-scalar that later traps a lookup. Never throws -- returns `[:]`
    /// on any decode failure so the caller keeps its last-known cache.
    private static func parse(_ data: Data) -> [String: Any] {
        let obj = try? JSONSerialization.jsonObject(with: data, options: [])
        guard let dict = obj as? [String: Any] else { return [:] }
        return filterScalar(dict)
    }

    /// Decode the body of the authenticated flags endpoint. The flag map is the
    /// top-level "flags" object (the other top-level members are not flags);
    /// only its Bool / String scalars are kept. A missing or non-object "flags"
    /// gives an empty overlay. The persisted overlay stores this already
    /// unwrapped flat map, which `loadOverlay` reads back with `parse`.
    static func parseOverlayResponse(_ data: Data) -> [String: Any] {
        let obj = try? JSONSerialization.jsonObject(with: data, options: [])
        guard let top = obj as? [String: Any],
              let flags = top["flags"] as? [String: Any] else { return [:] }
        return filterScalar(flags)
    }

    /// Keep only Bool / String entries. NSNumber bridging note: JSON `true`
    /// decodes to an NSNumber that bridges to Bool, and JSON numbers also
    /// bridge to NSNumber -- so test the precise Objective-C type to avoid
    /// treating `1` as `true`. A value is a flag Bool only when its CFType
    /// is the boolean type; otherwise a numeric is dropped (not a flag).
    private static func filterScalar(_ dict: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in dict {
            if let s = value as? String {
                out[key] = s
                continue
            }
            if let n = value as? NSNumber {
                if isBoolNumber(n) {
                    out[key] = n.boolValue
                }
                continue
            }
            if let b = value as? Bool {
                out[key] = b
            }
        }
        return out
    }

    /// True only when the NSNumber actually wraps a CFBoolean (JSON true/
    /// false), not an integer/double. Prevents `"k": 1` from masquerading
    /// as a Bool flag.
    private static func isBoolNumber(_ n: NSNumber) -> Bool {
        let boolTypeId = CFBooleanGetTypeID()
        let valueTypeId = CFGetTypeID(n)
        return valueTypeId == boolTypeId
    }

    // MARK: - HTTP + formatting helpers (single-overload, type-checker-safe)

    private static func isHttpOk(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        let code: Int = http.statusCode
        return code >= 200 && code < 300
    }

    private static func httpStatusString(_ response: URLResponse) -> String {
        guard let http = response as? HTTPURLResponse else { return "none" }
        return String(describing: http.statusCode)
    }

    private static func errorString(_ error: Error) -> String {
        let ns = error as NSError
        return String(describing: ns.code)
    }

    /// Build a short, redaction-safe, single-line summary of the parsed
    /// flags for the W417 trail. Keys are app-controlled identifiers and
    /// values are short scalars, all well under the 24-char secret-scrubber
    /// threshold. Sorted for stable diffing across fetches.
    private static func summarize(_ dict: [String: Any]) -> String {
        let count: String = String(describing: dict.count)
        let keys: [String] = dict.keys.sorted()
        var parts: [String] = []
        parts.reserveCapacity(keys.count)
        for key in keys {
            let valueStr: String = scalarString(dict[key])
            let entry: String = key + "=" + valueStr
            parts.append(entry)
        }
        let joined: String = parts.joined(separator: " ")
        return "n=" + count + " " + joined
    }

    private static func scalarString(_ value: Any?) -> String {
        if let b = value as? Bool { return String(describing: b) }
        if let s = value as? String { return s }
        return "?"
    }
}
