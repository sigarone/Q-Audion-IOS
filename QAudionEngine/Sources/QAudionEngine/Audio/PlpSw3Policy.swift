import Foundation

/// Loss-protection policy for the encoder's expected-loss knob (`OpusCodec.setPacketLossPct`) on the custom wire,
/// the same rule as the native path and as Android's `PlpPolicySw3`:
///
///  - no redundancy (hint `hintOff` = 0, in-band FEC does not fire) while the measured loss is low;
///  - hint `hintOn` = 3 once the estimate reaches `onPct` (4 percent). The hint only asks libopus for in-band FEC; how
///    many packets really carry LBRR depends on the coded mode and the signal (a bench measurement found no LBRR in
///    hybrid frames at 32 kbit/s, 60 ms; a synthetic-signal measurement finds some), so no claim is made that hybrid
///    gets FEC at hint 3. The study found hybrid nearly indifferent to the policy;
///  - back to 0 only once the estimate is below `offPct` (2 percent); between the two the state holds.
///
/// A standing floor of 10 percent (what `PlpPolicy` keeps) costs about 1.1 PESQ-WB on a clean channel, and 99.4
/// percent of the real 15 s call windows are clean. The offline study (libopus 1.6.1, 60 ms CBR 32 kbit/s, no DTX)
/// measured the clean score at 4.44 with this rule against 3.36 with the floor, and the rule best or tied in the
/// bursty mix and at 10 to 20 percent loss.
///
/// Estimate: instant attack, slow release. `est = r` when the report is above it, else `max(r, 0.85 * est)`; one step
/// per peer report (4 s). The first report starts from 0, which is the same as initialising it. A non-finite report
/// is ignored. One value per call, fed from one place; not thread safe.
///
/// The choice between this and `PlpPolicy` is the remote kill switch `calls.plp_sw3` (compiled default on).
public struct PlpSw3Policy: Equatable {
    public static let onPct = 4.0
    public static let offPct = 2.0
    public static let releasePerReport = 0.85
    public static let hintOn = 3
    public static let hintOff = 0

    public private(set) var estimatePct = 0.0
    private var on = false

    public init() {}

    /// The hint to apply right now: `hintOn` or `hintOff`.
    public var hintPct: Int { on ? Self.hintOn : Self.hintOff }

    /// Feeds one peer loss report (percent, 0...100; out of range values are clamped) and returns the hint to apply.
    @discardableResult
    public mutating func onReport(_ observedLossPct: Double) -> Int {
        guard observedLossPct.isFinite else { return hintPct }
        let r = min(max(observedLossPct, 0), 100)
        estimatePct = r > estimatePct ? r : max(r, estimatePct * Self.releasePerReport)
        if estimatePct >= Self.onPct {
            on = true
        } else if estimatePct < Self.offPct {
            on = false
        }
        return hintPct
    }
}
