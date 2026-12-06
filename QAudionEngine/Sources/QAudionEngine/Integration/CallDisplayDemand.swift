import Foundation

/// What of the call is on screen right now, as the views report it. Display-only work reads it and skips itself
/// while nobody can see its result. Thread safe; the views write from the main thread, the audio analysis reads from
/// its own queue.
///
/// A view reports itself when it appears and when it disappears; several views can show the same thing (the call
/// screen and its security sheet both show the voice gauges), so each kind is a count. `screenCovered` is the
/// proximity sensor: while the phone is at the ear the screen is off and nothing is visible, whatever the counts say.
public final class CallDisplayDemand: @unchecked Sendable {
    public static let shared = CallDisplayDemand()

    public enum Surface: Int, CaseIterable, Sendable {
        /// A screen of the call (audio or video) is on screen.
        case callScreen
        /// The voice gauges are on screen.
        case voiceGauges
    }

    private let lock = NSLock()
    private var counts = [Int](repeating: 0, count: Surface.allCases.count)
    private var covered = false

    public init() {}

    /// A view that shows `surface` appeared.
    public func appeared(_ surface: Surface) {
        lock.lock()
        counts[surface.rawValue] += 1
        lock.unlock()
    }

    /// A view that shows `surface` disappeared. Never goes below zero.
    public func disappeared(_ surface: Surface) {
        lock.lock()
        counts[surface.rawValue] = max(0, counts[surface.rawValue] - 1)
        lock.unlock()
    }

    /// True while the screen is off because the phone is held at the ear.
    public var screenCovered: Bool {
        get { lock.lock(); defer { lock.unlock() }; return covered }
        set { lock.lock(); covered = newValue; lock.unlock() }
    }

    /// True while at least one view shows `surface` and the screen is not covered.
    public func isVisible(_ surface: Surface) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !covered && counts[surface.rawValue] > 0
    }

    public var callScreenVisible: Bool { isVisible(.callScreen) }
    public var voiceGaugesVisible: Bool { isVisible(.voiceGauges) }

    /// The call ended: nothing of it is on screen. (A view that is still up reports again when it next appears.)
    public func reset() {
        lock.lock()
        counts = [Int](repeating: 0, count: Surface.allCases.count)
        lock.unlock()
    }
}

/// The rate of the decorative animations and of the spectrum of the call screen under load.
///
/// While the device reports a serious or critical thermal state, or Low Power Mode is on, the animations that
/// carry no information are paused and the spectrum is computed and drawn `reducedSpectrumHz` times a second
/// instead of `fullSpectrumHz`. Nothing is hidden: every element stays on screen with its current values.
public enum CallDisplayLoad: Equatable, Sendable {
    case normal
    case reduced

    public static let fullSpectrumHz: Double = 15
    public static let reducedSpectrumHz: Double = 5

    /// `thermalState`: 0 nominal, 1 fair, 2 serious, 3 critical.
    public static func of(thermalState: Int, lowPowerMode: Bool) -> CallDisplayLoad {
        (thermalState >= 2 || lowPowerMode) ? .reduced : .normal
    }

    public var pausesDecorativeAnimations: Bool { self == .reduced }

    public var spectrumHz: Double { self == .reduced ? Self.reducedSpectrumHz : Self.fullSpectrumHz }

    /// Minimum distance between two spectrum frames, in nanoseconds.
    public var spectrumIntervalNs: UInt64 { UInt64((1_000_000_000 / spectrumHz).rounded()) }
}
