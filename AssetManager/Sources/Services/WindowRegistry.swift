import AppKit
import Observation
import SwiftUI

/// Tracks every open AssetManager library window and routes menu commands strictly to the active
/// library window — never leaking commands when an AppKit panel, sheet, or modal is key, and never
/// dropping to `nil` when an AppKit `PDFView`, `NSScrollView`, or `NSTextView` holds first responder.
@MainActor
@Observable
final class WindowRegistry {
    private struct Entry {
        weak var window: NSWindow?
        weak var session: LibraryStore?
    }

    @ObservationIgnored private var entriesByID: [ObjectIdentifier: Entry] = [:]
    /// Observed by menu `.commands` so enable/disable states update live as the user switches windows.
    private(set) var activeWindowID: ObjectIdentifier?
    private(set) var registryVersion: Int = 0

    var openWindowCount: Int {
        _ = registryVersion
        return entriesByID.values.reduce(0) { count, entry in
            (entry.window != nil && entry.session != nil) ? count + 1 : count
        }
    }

    var allSessions: [LibraryStore] {
        _ = registryVersion
        return entriesByID.values.compactMap { entry in
            entry.window != nil ? entry.session : nil
        }
    }

    /// Resolves which window session should receive a menu command.
    /// Returns `nil` whenever a non-library window (panel, sheet, alert, updater) is key.
    var activeSession: LibraryStore? {
        _ = activeWindowID
        _ = registryVersion
        return resolveTargetSession(
            keyWindow: NSApp?.keyWindow,
            mainWindow: NSApp?.mainWindow
        )
    }

    func resolveTargetSession(keyWindow: NSWindow?, mainWindow: NSWindow?) -> LibraryStore? {
        if let key = keyWindow {
            guard Self.isLibraryWindow(key) else { return nil }
            let keyID = ObjectIdentifier(key)
            if let entry = entriesByID[keyID], entry.window != nil, let session = entry.session {
                return key.attachedSheet == nil ? session : nil
            }
            return nil
        }
        if let main = mainWindow, Self.isLibraryWindow(main) {
            let mainID = ObjectIdentifier(main)
            if let entry = entriesByID[mainID], entry.window != nil, let session = entry.session {
                return main.attachedSheet == nil ? session : nil
            }
        }
        if let activeWindowID,
           let entry = entriesByID[activeWindowID],
           let window = entry.window,
           window.attachedSheet == nil,
           let session = entry.session {
            return session
        }
        return nil
    }

    func session(for window: NSWindow) -> LibraryStore? {
        entriesByID[ObjectIdentifier(window)]?.session
    }

    func register(window: NSWindow, session: LibraryStore) {
        compactDeadEntries()
        let id = ObjectIdentifier(window)
        entriesByID[id] = Entry(window: window, session: session)
        session.hostWindow = window
        if window.isKeyWindow || activeWindowID == nil {
            activeWindowID = id
            session.core.preferredToastSession = session
        }
        registryVersion &+= 1
    }

    func windowDidBecomeKey(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard let entry = entriesByID[id], let session = entry.session else { return }
        if activeWindowID != id {
            activeWindowID = id
        }
        session.core.preferredToastSession = session
    }

    func windowDidResignKey(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard let session = entriesByID[id]?.session else { return }
        // Background windows never keep playing hover-triggered animations.
        session.hoverController.hoverChanged(to: nil)
    }

    func windowWillClose(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        if let session = entriesByID.removeValue(forKey: id)?.session {
            session.hostWindow = nil
            session.closeSession()
        }
        compactDeadEntries()
        if activeWindowID == id {
            activeWindowID = entriesByID.first(where: { $0.value.window != nil && $0.value.session != nil })?.key
        }
        registryVersion &+= 1
    }

    func unregister(window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard let entry = entriesByID.removeValue(forKey: id) else { return }
        if entry.session?.hostWindow === window {
            entry.session?.hostWindow = nil
        }
        compactDeadEntries()
        if activeWindowID == id {
            activeWindowID = entriesByID.first(where: { $0.value.window != nil && $0.value.session != nil })?.key
        }
        registryVersion &+= 1
    }

    static func isLibraryWindow(_ window: NSWindow?) -> Bool {
        guard let window, !(window is NSPanel), window.sheetParent == nil else { return false }
        let className = NSStringFromClass(type(of: window))
        return !className.contains("AVFullScreen") && !className.contains("AVPlayer")
    }

    private func compactDeadEntries() {
        entriesByID = entriesByID.filter { $0.value.window != nil && $0.value.session != nil }
    }
}

/// Bridges an `NSWindow` to its owning `LibraryStore` and `WindowRegistry`, scoping every window
/// notification (`key`, `resignKey`, `close`, `fullScreen`, `liveResize`) strictly to `object: window`.
struct WindowHostBridge: NSViewRepresentable {
    let library: LibraryStore
    let registry: WindowRegistry

    func makeNSView(context: Context) -> BridgeNSView {
        let view = BridgeNSView()
        view.configure(library: library, registry: registry)
        return view
    }

    func updateNSView(_ nsView: BridgeNSView, context: Context) {
        nsView.configure(library: library, registry: registry)
    }

    static func dismantleNSView(_ nsView: BridgeNSView, coordinator: ()) {
        nsView.detachFromWindow()
    }

    final class BridgeNSView: NSView {
        private weak var library: LibraryStore?
        private weak var registry: WindowRegistry?
        private weak var observedWindow: NSWindow?
        private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(library: LibraryStore, registry: WindowRegistry) {
            let changed = (self.library !== library || self.registry !== registry)
            self.library = library
            self.registry = registry
            if let win = window, (observedWindow !== win || changed) {
                attach(to: win)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let win = window {
                attach(to: win)
            } else {
                detachFromWindow()
            }
        }

        private func attach(to window: NSWindow) {
            detachFromWindow()
            guard WindowRegistry.isLibraryWindow(window),
                  let library, let registry else { return }

            observedWindow = window
            registry.register(window: window, session: library)
            library.isWindowFullScreen = window.styleMask.contains(.fullScreen)

            let nc = NotificationCenter.default
            observers = [
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak registry, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let registry, let window else { return }
                        registry.windowDidBecomeKey(window)
                    }
                },
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak registry, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let registry, let window else { return }
                        registry.windowDidResignKey(window)
                    }
                },
                nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak registry, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let registry, let window else { return }
                        registry.windowWillClose(window)
                    }
                },
                nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak library] _ in
                    MainActor.assumeIsolated {
                        library?.isWindowFullScreen = true
                    }
                },
                nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak library] _ in
                    MainActor.assumeIsolated {
                        library?.isWindowFullScreen = false
                    }
                },
                nc.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { [weak library] _ in
                    MainActor.assumeIsolated {
                        library?.beginWindowLiveResize()
                    }
                },
                nc.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { [weak library] _ in
                    MainActor.assumeIsolated {
                        if library?.isWindowLiveResizing == true {
                            library?.endWindowLiveResize()
                        }
                    }
                }
            ]
        }

        func detachFromWindow() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            observers.removeAll()
            if let win = observedWindow {
                registry?.unregister(window: win)
                observedWindow = nil
            }
        }

        deinit {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
        }
    }
}
