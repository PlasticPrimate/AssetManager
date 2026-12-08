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

@MainActor
private final class ChromeTrackingView: NSView {
    var topBarHeight: CGFloat = 48
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeObservers()
        guard let window else { return }

        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true

        layoutTrafficLights()

        let nc = NotificationCenter.default
        let resizeObs = nc.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.layoutTrafficLights() }
        }
        let fsObs = nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.layoutTrafficLights() }
        }
        let keyObs = nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.layoutTrafficLights() }
        }
        observers = [resizeObs, fsObs, keyObs]
    }

    func layoutTrafficLights() {
        guard let window,
              let close = window.standardWindowButton(.closeButton),
              let mini = window.standardWindowButton(.miniaturizeButton),
              let zoom = window.standardWindowButton(.zoomButton),
              let titlebar = close.superview else {
            return
        }

        // Expand titlebar container height to match our topBarHeight if needed
        if let container = titlebar.superview {
            var cFrame = container.frame
            if cFrame.height < topBarHeight {
                let delta = topBarHeight - cFrame.height
                cFrame.origin.y -= delta
                cFrame.size.height = topBarHeight
                container.frame = cFrame
            }
        }

        let buttons = [close, mini, zoom]
        let btnH = close.frame.height
        let centerY: CGFloat
        if titlebar.isFlipped {
            centerY = (topBarHeight - btnH) / 2.0
        } else {
            centerY = titlebar.bounds.height - (topBarHeight + btnH) / 2.0
        }

        let startX: CGFloat = 16
        let stepX: CGFloat = 20
        for (idx, btn) in buttons.enumerated() {
            btn.setFrameOrigin(NSPoint(x: startX + CGFloat(idx) * stepX, y: round(centerY)))
        }
    }

    private func removeObservers() {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }
}
