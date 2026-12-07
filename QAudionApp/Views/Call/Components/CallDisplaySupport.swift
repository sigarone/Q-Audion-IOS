import Combine
import SwiftUI
import UIKit
import QAudionEngine

/// The latest spectrum of the received voice, for the bars of the call screen.
///
/// A plain holder, not an observable object: the bars are drawn by a timeline that reads the holder at each of its
/// frames, so a new spectrum (fifteen a second) reaches the screen without invalidating any view. Written on the
/// main thread; the lock makes a read from a drawing pass on another thread safe.
final class CallSpectrumFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [Float]?

    var bands: [Float]? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// What the call screen follows to lower its own work: the load the device reports (thermal state, Low Power
/// Mode) and whether the screen is off at the ear. Published on the main thread, and mirrored into
/// `CallDisplayDemand` for the display-only audio analysis.
@MainActor
final class CallDisplayLoadModel: ObservableObject {
    static let shared = CallDisplayLoadModel()

    @Published private(set) var load: CallDisplayLoad = .normal
    @Published private(set) var screenCovered = false

    /// True while the animations that carry no information stand still.
    var animationsPaused: Bool { load.pausesDecorativeAnimations || screenCovered }

    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            ProcessInfo.thermalStateDidChangeNotification,
            .NSProcessInfoPowerStateDidChange,
            UIDevice.proximityStateDidChangeNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    /// Reads the three values again. Cheap, and safe to call at any time on the main thread.
    func refresh() {
        let info = ProcessInfo.processInfo
        let newLoad = CallDisplayLoad.of(thermalState: info.thermalState.rawValue, lowPowerMode: info.isLowPowerModeEnabled)
        // The proximity state is only meaningful while its monitoring is on (the call turns it on).
        let device = UIDevice.current
        let covered = device.isProximityMonitoringEnabled && device.proximityState
        if newLoad != load { load = newLoad }
        if covered != screenCovered { screenCovered = covered }
        CallDisplayDemand.shared.screenCovered = covered
    }
}

private struct CallSurfaceReport: ViewModifier {
    let surface: CallDisplayDemand.Surface

    func body(content: Content) -> some View {
        content
            .onAppear {
                CallDisplayDemand.shared.appeared(surface)
                CallDisplayLoadModel.shared.refresh()
            }
            .onDisappear { CallDisplayDemand.shared.disappeared(surface) }
    }
}

extension View {
    /// Reports to `CallDisplayDemand` that this view shows `surface` for as long as it is on screen.
    func reportsCallSurface(_ surface: CallDisplayDemand.Surface) -> some View {
        modifier(CallSurfaceReport(surface: surface))
    }
}

/// The frame schedule of the spectrum bars: thirty frames a second, five while the animations are paused (under
/// load, or with Reduce Motion, where the bars only follow the data).
enum CallSpectrumSchedule {
    static let normalInterval: TimeInterval = 1.0 / 30.0
    static let pausedInterval: TimeInterval = 1.0 / CallDisplayLoad.reducedSpectrumHz

    /// The fall of a bar over `elapsed` seconds. The bars were tuned as a factor of 0.78 per frame at sixty frames
    /// a second; expressed over time, the same fall is seen at any frame rate. `elapsed` is clamped to a quarter of
    /// a second, so a pause does not empty the bars in one frame.
    static func keep(over elapsed: TimeInterval, perFrame: Double = 0.78) -> Float {
        let frames = min(max(elapsed, 0), 0.25) * 60
        return Float(pow(perFrame, frames))
    }
}
