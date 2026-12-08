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

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        guard let window else { return }

        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true

        let nc = NotificationCenter.default
        // `queue: nil` runs these straight away, inside the change, not later.
        for name in [NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            observers.append(nc.addObserver(forName: name, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.layoutTrafficLights() }
            })
        }
        layoutTrafficLights()
    }

    func layoutTrafficLights() {
        guard !isAdjusting,
              let window,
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
        // (Not in full screen, where macOS slides the title bar in and out itself.)
        if let container, let frameView = container.superview,
           !window.styleMask.contains(.fullScreen),
           container.frame.height != topBarHeight {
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
