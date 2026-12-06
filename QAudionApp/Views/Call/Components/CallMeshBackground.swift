import SwiftUI
import UIKit

/// Slow dual radial-gradient background used by every call screen.
///
/// Two soft radial gradients sit on the scheme's background colour and drift horizontally towards each other and
/// back, one full cycle every 60 s:
///   - blob 1: radius 0.70 of the longer side, centre from 20% to 50% of the width at 30% of the height;
///   - blob 2: radius 0.65 of the longer side, centre from 80% to 50% of the width at 75% of the height.
///
/// The gradients are two layers that are rendered once; the drift is a position animation that the system's
/// compositor runs, so the app does no drawing while the screen is up. While the call screen pauses its decorative
/// animations (`CallDisplayLoadModel.animationsPaused`) the drift stands still where it is.
struct CallMeshBackground: View {
    @Environment(\.qaudionScheme) private var scheme
    @ObservedObject private var display = CallDisplayLoadModel.shared

    var body: some View {
        CallMeshLayers(background: UIColor(scheme.background), paused: display.animationsPaused)
            .ignoresSafeArea()
    }
}

private struct CallMeshLayers: UIViewRepresentable {
    let background: UIColor
    let paused: Bool

    func makeUIView(context: Context) -> CallMeshLayerView {
        let view = CallMeshLayerView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = background
        view.setPaused(paused)
        return view
    }

    func updateUIView(_ view: CallMeshLayerView, context: Context) {
        view.backgroundColor = background
        view.setPaused(paused)
    }
}

final class CallMeshLayerView: UIView {
    /// Seconds of one way of the drift (the cycle is there and back).
    static let halfCycleSeconds: CFTimeInterval = 30
    private static let driftKey = "drift"

    private struct Blob {
        let layer = CAGradientLayer()
        let radiusFactor: CGFloat
        let fromX: CGFloat
        let toX: CGFloat
        let y: CGFloat
    }

    private let blobs: [Blob]
    private var laidOutSize: CGSize = .zero
    private var paused = false
    private var foregroundObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        blobs = [
            Blob(radiusFactor: 0.70, fromX: 0.2, toX: 0.5, y: 0.30),
            Blob(radiusFactor: 0.65, fromX: 0.8, toX: 0.5, y: 0.75),
        ]
        super.init(frame: frame)
        let colors: [UIColor] = [
            UIColor(red: 0x22 / 255.0, green: 0xA0 / 255.0, blue: 0xFF / 255.0, alpha: 0.13),
            UIColor(red: 0x6E / 255.0, green: 0xD8 / 255.0, blue: 0xFF / 255.0, alpha: 0.12),
        ]
        for (blob, color) in zip(blobs, colors) {
            blob.layer.type = .radial
            blob.layer.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
            blob.layer.startPoint = CGPoint(x: 0.5, y: 0.5)
            blob.layer.endPoint = CGPoint(x: 1, y: 1)
            layer.addSublayer(blob.layer)
        }
        clipsToBounds = true
        // The system removes running animations when the app leaves the foreground: put the drift back on return.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartDrift() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        restartDrift()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { restartDrift() }
    }

    /// Stops the drift where it is, or lets it go on from there.
    func setPaused(_ value: Bool) {
        guard value != paused else { return }
        paused = value
        for blob in blobs {
            if value {
                let stoppedAt = blob.layer.convertTime(CACurrentMediaTime(), from: nil)
                blob.layer.speed = 0
                blob.layer.timeOffset = stoppedAt
            } else {
                let stoppedAt = blob.layer.timeOffset
                blob.layer.speed = 1
                blob.layer.timeOffset = 0
                blob.layer.beginTime = 0
                blob.layer.beginTime = blob.layer.convertTime(CACurrentMediaTime(), from: nil) - stoppedAt
            }
        }
    }

    private func restartDrift() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let longer = max(size.width, size.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for blob in blobs {
            let radius = longer * blob.radiusFactor
            let from = CGPoint(x: size.width * blob.fromX, y: size.height * blob.y)
            let to = CGPoint(x: size.width * blob.toX, y: size.height * blob.y)
            blob.layer.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
            blob.layer.position = from
            blob.layer.removeAnimation(forKey: Self.driftKey)
            let drift = CABasicAnimation(keyPath: "position")
            drift.fromValue = NSValue(cgPoint: from)
            drift.toValue = NSValue(cgPoint: to)
            drift.duration = Self.halfCycleSeconds
            drift.autoreverses = true
            drift.repeatCount = .infinity
            drift.timingFunction = CAMediaTimingFunction(name: .linear)
            drift.isRemovedOnCompletion = false
            blob.layer.add(drift, forKey: Self.driftKey)
        }
        CATransaction.commit()
    }
}

#Preview {
    CallMeshBackground()
        .qAudionTheme(dark: true)
}
