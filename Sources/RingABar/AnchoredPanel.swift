import AppKit
import QuartzCore

/// Keeps the top edge fixed as SwiftUI changes the height of the current page.
@MainActor
final class AnchoredPanel: NSPanel {
    static let width: CGFloat = 330
    static let initialSummaryHeight: CGFloat = 360
    private(set) var heightLimit: CGFloat = 580
    private var top: CGFloat = 0
    private var left: CGFloat = 0
    private var attachmentX: CGFloat = 0
    private let surface = PanelSurfaceView()
    private enum Presentation { case opening, closing }
    private var presentation: Presentation?
    private var presentationRevision: UInt64 = 0
    private var openingDeadline: CFTimeInterval?
    var viewportHeight: CGFloat { surface.layoutSize?.height ?? frame.height }
    private var targetFrame: NSRect?
    private var resizeRevision: UInt64 = 0
    static let contentResizeStateDidChange = Notification.Name("TrioRing.panelContentResizeStateDidChange")
    private(set) var isResizingContent = false {
        didSet {
            guard oldValue != isResizingContent else { return }
            NotificationCenter.default.post(name: Self.contentResizeStateDidChange, object: self)
        }
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        // The WindowServer show transition can briefly reuse the frame from
        // the last time the panel was visible, even after a hidden resize.
        animationBehavior = .none
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        autorecalculatesKeyViewLoop = true
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        setAccessibilityIdentifier("RingABar.panel")
        title = "TrioRing"
    }

    override var canBecomeKey: Bool { true }

    func host(_ view: NSView) {
        let frame = NSRect(x: 0, y: 0, width: Self.width, height: Self.initialSummaryHeight)
        let cornerRadius: CGFloat = 22
        let container = surface
        container.frame = frame
        container.autoresizesSubviews = false
        // Keep the borderless window's composited corners round.
        container.wantsLayer = true
        container.layer?.cornerRadius = cornerRadius
        container.layer?.masksToBounds = true
        let glass = NSGlassEffectView(frame: frame)
        // Regular glass blurs what is behind it so strongly that over a white window the panel
        // looks solid white. StatusPanel adds the backing that keeps its text readable.
        glass.style = .clear
        glass.cornerRadius = cornerRadius
        view.frame = glass.bounds
        view.autoresizingMask = [.width, .height]
        glass.contentView = view
        container.addSubview(glass)
        contentView = container
        initialFirstResponder = view
    }

    func anchor(under button: NSStatusBarButton, click: NSPoint?) {
        guard let window = button.window else { return }
        let rect = window.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = click.flatMap { point in NSScreen.screens.first { $0.frame.contains(point) } }
            ?? window.screen ?? NSScreen.main
        guard let screen else { return }
        let visible = screen.visibleFrame
        let center = screen.frame.contains(NSPoint(x: rect.midX, y: rect.midY)) ? rect.midX : click?.x ?? visible.midX
        anchor(in: visible, center: center)
    }

    func anchor(in visible: NSRect, center: CGFloat) {
        attachmentX = center
        top = visible.maxY - 3
        left = min(max(center - Self.width / 2, visible.minX + 4), visible.maxX - Self.width - 4)
        heightLimit = max(120, top - visible.minY - 6)
    }

    func fit(height: CGFloat, animated: Bool = false) {
        guard height.isFinite, height > 0 else { return }
        let fitted = min(heightLimit, max(1, ceil(height)))
        let nextFrame = NSRect(x: left.rounded(), y: top - fitted, width: Self.width, height: fitted)
        if let presentation {
            guard targetFrame != nextFrame else { return }
            targetFrame = nextFrame
            if presentation == .opening, let deadline = openingDeadline {
                // Device rows can arrive during the first reveal. Aim at the measured
                // height within this reveal instead of stacking a second resize after it.
                presentationRevision &+= 1
                surface.layoutSize = nextFrame.size
                animateOpening(to: nextFrame, revision: presentationRevision,
                               duration: max(0, deadline - CACurrentMediaTime()))
            }
            return
        }
        let shouldAnimate = animated && isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // A readiness change can report the same target again. Do not restart
        // an in-flight resize, or continuous readings would keep it trailing.
        if shouldAnimate, targetFrame == nextFrame { return }
        targetFrame = nextFrame
        let hasFrameChange = abs(frame.height - nextFrame.height) >= 0.5
            || abs(frame.minY - nextFrame.minY) >= 0.5
            || abs(frame.minX - nextFrame.minX) >= 0.5
        if shouldAnimate && !hasFrameChange {
            isResizingContent = false
            return
        }
        resizeRevision &+= 1
        let revision = resizeRevision
        isResizingContent = shouldAnimate && hasFrameChange
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = shouldAnimate ? PanelMotion.duration : 0
            context.timingFunction = CAMediaTimingFunction(
                controlPoints: Float(PanelMotion.controlPoint1.x), Float(PanelMotion.controlPoint1.y),
                Float(PanelMotion.controlPoint2.x), Float(PanelMotion.controlPoint2.y))
            // AppKit interpolates origin and height together, keeping the top
            // edge anchored. Autoresizing updates the hosted viewport per frame.
            animator().setFrame(nextFrame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.resizeRevision == revision else { return }
                self.isResizingContent = false
            }
        })
    }

    func presentFromStatusItem(reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        guard let fullFrame = targetFrame else { return }
        presentationRevision &+= 1
        let revision = presentationRevision
        openingDeadline = nil
        let reversing = presentation == .closing
        presentation = nil
        ignoresMouseEvents = false
        if reduceMotion {
            surface.layoutSize = nil
            setFrame(fullFrame, display: false)
            alphaValue = 1
            makeKeyAndOrderFront(nil)
            return
        }

        presentation = .opening
        surface.layoutSize = fullFrame.size
        if !reversing {
            setFrame(PanelMotion.compactFrame(for: fullFrame, attachmentX: attachmentX), display: false)
            alphaValue = 0.16
        }
        makeKeyAndOrderFront(nil)
        // Let AppKit commit the first small window and SwiftUI measure the live summary
        // before starting the clock. First-show layout must not consume the opening frames.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.presentationRevision == revision, let measured = self.targetFrame else { return }
            self.surface.layoutSize = measured.size
            self.openingDeadline = CACurrentMediaTime() + PanelMotion.appearDuration
            self.animateOpening(to: measured, revision: revision, duration: PanelMotion.appearDuration)
        }
    }

    private func animateOpening(to fullFrame: NSRect, revision: UInt64, duration: TimeInterval) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.30, 0.28, 0.32, 1.04)
            animator().setFrame(fullFrame, display: true)
            animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.presentationRevision == revision else { return }
                self.presentation = nil
                self.openingDeadline = nil
                self.surface.layoutSize = nil
            }
        })
    }

    func dismissToStatusItem(animated: Bool, completion: @escaping @MainActor () -> Void) {
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let fullFrame = targetFrame else {
            orderOut(nil)
            completion()
            return
        }
        presentationRevision &+= 1
        let revision = presentationRevision
        // A disclosure may be half-resized. Freeze its current viewport, not its future height.
        if presentation == nil { surface.layoutSize = frame.size }
        presentation = .closing
        ignoresMouseEvents = true
        resignKey()
        let compact = PanelMotion.compactFrame(for: fullFrame, attachmentX: attachmentX)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = PanelMotion.dismissDuration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.36, 0, 0.45, 1)
            animator().setFrame(compact, display: true)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.presentationRevision == revision else { return }
                self.orderOut(nil)
                completion()
            }
        })
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        presentationRevision &+= 1
        presentation = nil
        surface.layoutSize = nil
        ignoresMouseEvents = false
        // Cancel a resize before hiding; it must not resize a later presentation.
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            animator().setFrame(frame, display: false)
            animator().alphaValue = 1
        }
        alphaValue = 1
        targetFrame = nil
        resizeRevision &+= 1
        isResizingContent = false
    }
}

/// The WindowServer scales the glass window about its attachment. Keep its content in
/// full-size logical coordinates so rows, scroll offsets and hit testing stay together.
@MainActor
private final class PanelSurfaceView: NSView {
    var layoutSize: NSSize? { didSet { updateViewport() } }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateViewport()
    }

    private func updateViewport() {
        let size = layoutSize ?? frame.size
        guard size.width > 0, size.height > 0 else { return }
        if bounds.size != size { setBoundsSize(size) }
        if let glass = subviews.first, glass.frame != bounds { glass.frame = bounds }
    }
}
