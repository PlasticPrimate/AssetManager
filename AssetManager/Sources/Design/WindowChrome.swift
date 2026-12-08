import AppKit
import SwiftUI

/// Repositions the native macOS window traffic lights so they sit vertically centered
/// inside our 48pt unified Studio Dark top bar (matching Arc, Linear, and Figma).
struct WindowChromeConfigurator: NSViewRepresentable {
    let topBarHeight: CGFloat

    func makeNSView(context: Context) -> NSView {
        let view = ChromeTrackingView()
        view.topBarHeight = topBarHeight
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let v = nsView as? ChromeTrackingView {
            v.topBarHeight = topBarHeight
            v.layoutTrafficLights()
        }
    }
}

/// macOS puts the traffic lights back in their usual spot whenever it lays out the title bar, which
/// happens on every frame of a window resize. Correcting them afterwards (as this used to, a moment
/// later) let each frame be drawn with them in the wrong place first, so they jumped around.
///
/// Instead this listens for the buttons (and the title bar area holding them) being moved, and puts them
/// back at once, inside the same update, before anything is drawn.
@MainActor
private final class ChromeTrackingView: NSView {
    var topBarHeight: CGFloat = 48
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var watchedViews: [ObjectIdentifier] = []
    private var isAdjusting = false
    /// True while macOS animates into or out of full screen: it moves the title bar itself then, and
    /// correcting it mid-animation made the buttons jump, the content flash and the animation stutter.
    private var isInFullScreenTransition = false
    /// The title bar area's own height before we made it as tall as our top bar. It's given back while
    /// going into and staying in full screen, where macOS moves that area into its slide-down bar (a
    /// stretched one let the grid show through at the top of the screen).
    private var originalContainerHeight: CGFloat?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        guard let window else { return }

        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true

        let nc = NotificationCenter.default
        // Hands off from the start of a full screen transition until it has finished.
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification] {
            observers.append(nc.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.beginFullScreenTransition() }
            })
        }
        observers.append(nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.endFullScreenTransition(inFullScreen: true) }
        })
        observers.append(nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.endFullScreenTransition(inFullScreen: false) }
        })
        // `queue: nil` runs these straight away, inside the change, not later.
        for name in [NSWindow.didResizeNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(nc.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutTrafficLights() }
            })
        }
        layoutTrafficLights()
    }

    private var transitionTimeout: Task<Void, Never>?

    private var trafficLights: [NSButton] {
        guard let window else { return [] }
        return [.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
    }

    /// Going into or out of full screen: hide the traffic lights for the animation (macOS draws them in its
    /// usual spot during it, so showing them meant a visible jump at the end), and give the title bar
    /// area back its own height, so macOS gets it exactly as it expects.
    private func beginFullScreenTransition() {
        isInFullScreenTransition = true
        isAdjusting = true
        for button in trafficLights { button.alphaValue = 0 }
        if let original = originalContainerHeight,
           let container = trafficLights.first?.superview?.superview,
           let frameView = container.superview {
            var frame = container.frame
            frame.size.height = original
            frame.origin.y = frameView.isFlipped ? 0 : frameView.bounds.height - original
            container.frame = frame
        }
        isAdjusting = false

        // Safety net: if a transition fails, macOS sends no "did" message, so don't stay hands-off forever.
        transitionTimeout?.cancel()
        transitionTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.isInFullScreenTransition else { return }
            self.endFullScreenTransition(inFullScreen: self.window?.styleMask.contains(.fullScreen) == true)
        }
    }

    private func endFullScreenTransition(inFullScreen: Bool) {
        transitionTimeout?.cancel()
        isInFullScreenTransition = false
        if inFullScreen {
            // macOS shows them in its own slide-down bar, in its usual spot.
            for button in trafficLights { button.alphaValue = 1 }
            return
        }
        // Back in a window: put everything in place while hidden, then fade the buttons in.
        layoutTrafficLights()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            for button in trafficLights { button.animator().alphaValue = 1 }
        }
    }

    func layoutTrafficLights() {
        guard !isAdjusting,
              !isInFullScreenTransition,
              let window,
              // In full screen macOS shows the traffic lights in its own slide-down bar: leave them alone.
              !window.styleMask.contains(.fullScreen),
              let close = window.standardWindowButton(.closeButton),
              let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton),
              let titlebar = close.superview else {
            return
        }
        isAdjusting = true
        defer { isAdjusting = false }

        let container = titlebar.superview
        watchFrames(of: [close, mini, zoom, titlebar] + (container.map { [$0] } ?? []))

        // Make the title bar area as tall as our top bar, so the moved buttons stay inside it (clickable).
        if let container, let frameView = container.superview,
           container.frame.height != topBarHeight {
            if originalContainerHeight == nil { originalContainerHeight = container.frame.height }
            var frame = container.frame
            frame.size.height = topBarHeight
            frame.origin.y = frameView.isFlipped ? 0 : frameView.bounds.height - topBarHeight
            container.frame = frame
        }

        let btnH = close.frame.height
        let y = round(titlebar.isFlipped
            ? (topBarHeight - btnH) / 2
            : titlebar.bounds.height - (topBarHeight + btnH) / 2)
        let startX: CGFloat = 16
        let stepX: CGFloat = 20
        for (idx, btn) in [close, mini, zoom].enumerated() {
            let origin = NSPoint(x: startX + CGFloat(idx) * stepX, y: y)
            if btn.frame.origin != origin { btn.setFrameOrigin(origin) }
        }
    }

    /// Re-corrects the buttons the moment macOS moves them. (The buttons can be replaced, e.g. after
    /// full screen, so new ones are picked up here too.)
    private func watchFrames(of views: [NSView]) {
        let nc = NotificationCenter.default
        for view in views where !watchedViews.contains(ObjectIdentifier(view)) {
            watchedViews.append(ObjectIdentifier(view))
            view.postsFrameChangedNotifications = true
            observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutTrafficLights() }
            })
        }
    }

    private func removeObservers() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
        watchedViews.removeAll()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}
