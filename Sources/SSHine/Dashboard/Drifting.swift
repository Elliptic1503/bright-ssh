import AppKit
import SwiftUI

/// Moves or fades its content with Core Animation. SwiftUI's own animations wake the app for every frame,
/// but here macOS moves the finished picture and the app can sleep until the next sample.
struct Drifting<Content: View>: NSViewRepresentable {
    let motion: DriftMotion
    @ViewBuilder let content: Content

    func makeNSView(context: Context) -> DriftingView<Content> { DriftingView(rootView: content) }

    func updateNSView(_ view: DriftingView<Content>, context: Context) {
        view.rootView = content
        view.motion = motion
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DriftingView<Content>, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

nonisolated enum DriftMotion: Equatable {
    case still
    /// Starts this far to the right and glides to its place, once for every new `id`.
    case arriving(from: CGFloat, duration: TimeInterval, id: Date)
    /// Moves this far to the left again and again. It's seamless if the content repeats at that distance.
    case looping(by: CGFloat, duration: TimeInterval)
    /// Fades from the old picture to the new one whenever the values change.
    case fading(for: [Double])
}

final class DriftingView<Content: View>: NSHostingView<Content> {
    var motion = DriftMotion.still {
        didSet { if motion != oldValue { move() } }
    }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = []
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// A layer forgets its animations when it leaves the window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        move()
    }

    /// Hovering and scrolling belong to what's around it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func move() {
        layer?.removeAnimation(forKey: "drift")
        guard window != nil else { return }
        if case .fading = motion {
            layoutSubtreeIfNeeded()
            let fade = CATransition()
            // Well within the time between two samples.
            fade.duration = 0.6
            layer?.add(fade, forKey: "drift")
            return
        }
        let animation = CABasicAnimation(keyPath: "transform.translation.x")
        switch motion {
        case .still, .fading: return
        case .arriving(let distance, let duration, _):
            // The new picture and its starting point have to appear in the same frame.
            layoutSubtreeIfNeeded()
            (animation.fromValue, animation.toValue, animation.duration) = (distance, 0, duration)
        case .looping(let distance, let duration):
            (animation.fromValue, animation.toValue, animation.duration) = (0, -distance, duration)
            animation.repeatCount = .infinity
        }
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        // Slow movement looks the same at 30 frames a second as at 120.
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        layer?.add(animation, forKey: "drift")
    }
}

/// Says where the pointer is, or nil when it has left. It doesn't depend on which view SwiftUI thinks is underneath.
struct PointerReader: NSViewRepresentable {
    let moved: (CGPoint?) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) { view.moved = moved }

    final class TrackingView: NSView {
        var moved: ((CGPoint?) -> Void)?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { report(event) }
        override func mouseMoved(with event: NSEvent) { report(event) }
        override func mouseExited(with event: NSEvent) { moved?(nil) }
        private func report(_ event: NSEvent) { moved?(convert(event.locationInWindow, from: nil)) }
    }
}
