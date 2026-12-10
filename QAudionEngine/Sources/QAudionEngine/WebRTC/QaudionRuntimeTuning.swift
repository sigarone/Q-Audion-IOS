import Foundation
#if canImport(WebRTC)
import WebRTC

/// I4 (webrtc-plan.md v2 §3.3, M150 migration, 2026-09-29) — M150-DEPENDENT.
/// Every selector below is the P8 (`rtc_base/qaudion_tuning.{h,cc}`)
/// runtime-tuning API, which exists only in the M150 build this app links
/// (`Package.swift`'s WebRTC binaryTarget, I1); the earlier M144 build
/// (df1011beabae) does not have it and this file does not compile against it.
///
/// This is the ONE file that calls a P8 selector (task instruction: "keep
/// ALL native P8 calls in ONE adapter file per platform so a later rename is
/// a one-file change") — every other file reaches the native API only
/// through the wrappers here, never `RTCPeerConnectionFactory.setQaudion...`
/// directly.
///
/// Selectors verified by READING the actual declarations, not guessed:
/// `sdk/objc/api/peerconnection/RTCPeerConnectionFactory.h` in
/// `E:/DEVKIT/workspace/webrtc-aes256-build` (branch `m150-hardening`,
/// `m150/patches/P8-qaudion-runtime-api.patch`) — the exact names and
/// argument types this task's own instructions require using. Every one is
/// a CLASS method (`+`), so every wrapper below is a `static func`; the ObjC
/// clang importer turns a no-arg `+ (void)foo;`/`+ (NSString *)foo;` into a
/// Swift `class func foo()` / `class func foo() -> String`, NOT a computed
/// property (there is no `@property` in the ObjC declaration) — verified
/// against the actual declaration shape, not the usual Swift-import
/// convention for a property-like getter.
///
/// P8 itself (per the patch's own "Safety" note) is a process-wide,
/// lock-free API: every setter here is safe to call before, at, or during
/// any call, from any thread, and every native setter range-checks/clamps
/// its own input, so nothing this adapter passes it can reach an
/// `RTC_CHECK` or a bad libopus CTL.
public enum QaudionRuntimeTuning {

    /// `+[RTCPeerConnectionFactory setQaudionOpusEncoderComplexity:]`. `-1`
    /// (this app never passes it) means "use the build default" natively;
    /// every call site here passes a real 0...10 value from
    /// `AdaptiveOpusComplexityPolicy`.
    public static func setEncoderComplexity(_ complexity: Int) {
        RTCPeerConnectionFactory.setQaudionOpusEncoderComplexity(complexity)
    }

    /// `+[RTCPeerConnectionFactory setQaudionOpusDecoderComplexity:]`. Only
    /// 5 (deep PLC), 6 (OSCE LACE) and 7 (OSCE NoLACE, also
    /// `kQaudionDefaultDecoderComplexity`) change libopus behavior at this
    /// pinned build — see `AdaptiveOpusDecoderComplexityPolicy` for this
    /// app's own thermal/device-adaptive 7/6/5 policy (owner decision,
    /// 2026-09-29 — supersedes the plan's original "decoder always 5", which
    /// only ever applied to the CUSTOM path; see that policy's own doc for
    /// why the two paths now differ).
    public static func setDecoderComplexity(_ complexity: Int) {
        RTCPeerConnectionFactory.setQaudionOpusDecoderComplexity(complexity)
    }

    /// `+[RTCPeerConnectionFactory setQaudionOpusMinPacketLossPercent:]` —
    /// native P8 FEC floor, clamped 0...20 natively. This app always passes
    /// the plan's aligned constant (10, §3.1); a future remote override
    /// (`calls.opus_min_loss_pct`) changes only the value handed to this
    /// call, never this file.
    public static func setMinPacketLossPercent(_ percent: Int) {
        RTCPeerConnectionFactory.setQaudionOpusMinPacketLossPercent(percent)
    }

    /// `+[RTCPeerConnectionFactory setQaudionOpusEncoderMaxPlaybackRate:]` - an upper bound, in Hz, on the audio
    /// band the native Opus encoder codes (`EncoderBandHint`): 8000 narrowband, 16000 wideband, `-1` for no limit.
    /// It only lowers what the SDP negotiated and leaves bitrate, packet size and CBR alone.
    ///
    /// Reached through the Objective-C runtime instead of a direct call, because the WebRTC binary this app pins
    /// may predate the selector: a build without it answers `false` and nothing happens. Once the pinned binary
    /// carries it, this can become `RTCPeerConnectionFactory.setQaudionOpusEncoderMaxPlaybackRate(hz)`.
    /// The selector takes an `NSInteger`, which is `Int` on every 64-bit target this app builds for.
    @discardableResult
    public static func setEncoderMaxPlaybackRate(_ hz: Int) -> Bool {
        let selector: Selector = NSSelectorFromString("setQaudionOpusEncoderMaxPlaybackRate:")
        let factoryClass: AnyClass = RTCPeerConnectionFactory.self
        guard let method = class_getClassMethod(factoryClass, selector) else { return false }
        typealias Setter = @convention(c) (AnyObject, Selector, Int) -> Void
        let implementation: IMP = method_getImplementation(method)
        let setter: Setter = unsafeBitCast(implementation, to: Setter.self)
        setter(factoryClass as AnyObject, selector, hz)
        return true
    }

    private static let lossPolicyLock = NSLock()
    private nonisolated(unsafe) static var lossPolicySw3WantedValue = true

    /// The remote kill switch `calls.plp_sw3` (compiled default on), as the app read it on the main actor at the last
    /// call or group start. The engine cannot import FeatureFlags and the native tuning runs off the main thread, so
    /// the app hands the value down; `applyLossPolicySw3()` writes it to the native side.
    public static var lossPolicySw3Wanted: Bool {
        get { lossPolicyLock.lock(); defer { lossPolicyLock.unlock() }; return lossPolicySw3WantedValue }
        set { lossPolicyLock.lock(); lossPolicySw3WantedValue = newValue; lossPolicyLock.unlock() }
    }

    /// `+[RTCPeerConnectionFactory setQaudionOpusLossPolicySw3:]` - the native Opus loss-protection policy (the loss
    /// hint is 0 on a clean call and 3 from 4 percent measured loss, back to 0 below 2 percent) against the standing
    /// floor of `setMinPacketLossPercent`. Written with `lossPolicySw3Wanted` at every 1:1 and group call start, true
    /// or false, so the rollback of the flag takes effect at the next call; the encoder picks a change up on its next
    /// frame. Process-wide, like the other native tuning.
    ///
    /// Reached through the Objective-C runtime: the WebRTC binary this app pins may predate the selector, and then
    /// nothing happens and this returns `false`. Logs one numeric line per call start (`plp sw3=<0|1> set=<0|1>`).
    @discardableResult
    public static func applyLossPolicySw3() -> Bool {
        let wanted = lossPolicySw3Wanted
        let factoryClass: AnyClass = RTCPeerConnectionFactory.self
        let selector: Selector = NSSelectorFromString("setQaudionOpusLossPolicySw3:")
        guard let method = class_getClassMethod(factoryClass, selector) else {
            NativeAudioSessionGate.log?("plp sw3=\(wanted ? 1 : 0) set=0")
            return false
        }
        typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
        let setter: Setter = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        setter(factoryClass as AnyObject, selector, wanted)
        NativeAudioSessionGate.log?("plp sw3=\(wanted ? 1 : 0) set=1")
        return true
    }

    /// Test seam: sees every value `setRequireDtlsPqc` is asked to apply, before the native call.
    nonisolated(unsafe) static var requireDtlsPqcObserver: ((Bool) -> Void)?

    private static let legacyRequireSelectorLogged = NSLock()
    private nonisolated(unsafe) static var legacyRequireSelectorLoggedOnce = false

    /// `+[RTCPeerConnectionFactory setQaudionRequireDtlsPqc:]` — sets whether the DTLS handshakes that
    /// complete from now on must negotiate the post-quantum group (X25519MLKEM768). The native side reads the
    /// value once per handshake, so a change reaches the next call without a restart, in both directions.
    /// Only the 1:1 path calls this (`QAudionPeerConnection.init`, once per call start, with the
    /// `calls.dtls_pqc_required` flag value, `true` or `false`). The group path never does: a group start
    /// must not clear the requirement of a 1:1 call that is running at the same time, and groups are
    /// post-quantum only through qjanus anyway.
    ///
    /// Looked up through the Objective-C runtime like `setEncoderMaxPlaybackRate`. A binary that only has the
    /// older no-argument selector (always "required") is used for `on == true`; for `false` there is nothing
    /// to call, so the requirement stays as that binary has it. The fallback is logged once.
    @discardableResult
    public static func setRequireDtlsPqc(_ on: Bool) -> Bool {
        requireDtlsPqcObserver?(on)
        let factoryClass: AnyClass = RTCPeerConnectionFactory.self
        let selector: Selector = NSSelectorFromString("setQaudionRequireDtlsPqc:")
        if let method = class_getClassMethod(factoryClass, selector) {
            typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
            let setter: Setter = unsafeBitCast(method_getImplementation(method), to: Setter.self)
            setter(factoryClass as AnyObject, selector, on)
            return true
        }
        guard on else { return false }
        let legacy: Selector = NSSelectorFromString("setQaudionRequireDtlsPqc")
        guard let method = class_getClassMethod(factoryClass, legacy) else { return false }
        typealias LegacySetter = @convention(c) (AnyObject, Selector) -> Void
        let setter: LegacySetter = unsafeBitCast(method_getImplementation(method), to: LegacySetter.self)
        setter(factoryClass as AnyObject, legacy)
        legacyRequireSelectorLogged.lock()
        let first = !legacyRequireSelectorLoggedOnce
        legacyRequireSelectorLoggedOnce = true
        legacyRequireSelectorLogged.unlock()
        if first { NativeAudioSessionGate.log?("pqcreq legacy selector in use") }
        return true
    }
}
#endif
