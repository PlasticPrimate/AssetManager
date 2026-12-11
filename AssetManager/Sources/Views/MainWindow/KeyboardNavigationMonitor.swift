import AppKit
import SwiftUI

struct KeyboardNavigationMonitor: NSViewRepresentable {
    let library: LibraryStore

    func makeCoordinator() -> Coordinator {
        Coordinator(library: library)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.hostView = view
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.library = library
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var library: LibraryStore
        weak var hostView: NSView?
        private var keyMonitor: Any?
        private var mouseMonitor: Any?

        init(library: LibraryStore) {
            self.library = library
        }

        private func isMainWindowActive(for event: NSEvent) -> Bool {
            guard let hostWindow = hostView?.window,
                  event.window === hostWindow,
                  hostWindow.attachedSheet == nil,
                  NSApp.modalWindow == nil else {
                return false
            }
            return true
        }

        func startMonitoring() {
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    let consumed = MainActor.assumeIsolated {
                        guard let self, self.isMainWindowActive(for: event) else { return false }
                        return self.handleKeyDown(event)
                    }
                    return consumed ? nil : event
                }
            }
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                    MainActor.assumeIsolated {
                        guard let self,
                              self.isMainWindowActive(for: event),
                              self.library.lightboxAssetID == nil,
                              self.library.activeUtilityPane == nil,
                              !self.library.isSortMenuOpen,
                              !self.library.isLayoutMenuOpen,
                              self.library.selectedAssetID != nil else { return }

                        // Preserve selection when clicking upper-right controls (slider, grid mode, inspector)
                        // or anywhere inside the open Inspector panel
                        if let contentView = event.window?.contentView {
                            let bounds = contentView.bounds
                            let pt = event.locationInWindow
                            let inUpperRightControls = pt.y >= bounds.height - 56 && pt.x >= bounds.width - 310
                            let inInspectorPanel = self.library.isInspectorVisible && pt.x >= bounds.width - self.library.inspectorWidth
                            if inUpperRightControls || inInspectorPanel {
                                return
                            }
                        }

                        // Run right after SwiftUI processes any tile tap on this mouseUp
                        DispatchQueue.main.async {
                            guard self.library.lightboxAssetID == nil,
                                  self.library.activeUtilityPane == nil,
                                  !self.library.isSortMenuOpen,
                                  !self.library.isLayoutMenuOpen,
                                  self.library.selectedAssetID != nil else { return }
                            let elapsed = ProcessInfo.processInfo.systemUptime - self.library.lastSelectionPreservingTap
                            if elapsed > 0.08 {
                                var t = Transaction()
                                t.disablesAnimations = true
                                withTransaction(t) {
                                    self.library.selectedAssetID = nil
                                }
                            }
                        }
                    }
                    return event
                }
            }
        }

        func stopMonitoring() {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
            if let mouseMonitor {
                NSEvent.removeMonitor(mouseMonitor)
                self.mouseMonitor = nil
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> Bool {
            if library.activeUtilityPane != nil {
                if event.keyCode == 53 {
                    library.returnFromUtilityView()
                    return true
                }
                return false
            }
            if library.isSortMenuOpen || library.isLayoutMenuOpen, event.keyCode == 53 {
                withAnimation(MainWindowView.sortMenuAnimation) {
                    library.isSortMenuOpen = false
                    library.isLayoutMenuOpen = false
                }
                return true
            }
            // Never hijack keystrokes while typing in Search or Download Center text fields
            if NSApp.keyWindow?.firstResponder is NSTextView {
                return false
            }
            guard library.selection != .downloads && library.selection != .settings else { return false }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isInLightbox = library.lightboxAsset != nil

            // ⌘C — Copy selected asset's path
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
                if let asset = library.lightboxAsset ?? library.selectedAsset {
                    library.copyPath(asset)
                    return true
                }
                return false
            }

            // Remaining shortcuts are unmodified keys only
            guard mods.isEmpty || mods == .numericPad || mods == [.numericPad, .function] || mods == .function else {
                return false
            }

            // F — Toggle Favorite on active asset
            if mods.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "f" {
                if let asset = library.lightboxAsset ?? library.selectedAsset {
                    library.toggleFavorite(asset)
                    return true
                }
                return false
            }

            // I — Toggle Inspector
            if mods.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "i" {
                library.isInspectorVisible.toggle()
                return true
            }

            // Space — Quick Look toggle (open Lightbox from grid, close from Lightbox for non-video/non-crop)
            if event.keyCode == 49 {
                if isInLightbox {
                    if library.lightboxAsset?.mediaType != .video && !library.isLightboxCropping {
                        library.closeLightbox()
                        return true
                    }
                    return false
                } else if library.pendingOpenWaitTask != nil {
                    library.pendingOpenWaitTask?.cancel()
                    library.pendingOpenWaitTask = nil
                    return true
                } else {
                    if let item = library.selectedAsset ?? library.filteredAssets.first {
                        library.openLightboxZooming(item, cardImage: nil)
                    }
                    return true
                }
            }

            // Grid-only navigation (Lightbox handles its own ← / →)
            guard !isInLightbox else { return false }

            switch event.keyCode {
            case 123: // Left Arrow
                library.stepGridSelection(.left)
                return true
            case 124: // Right Arrow
                library.stepGridSelection(.right)
                return true
            case 126: // Up Arrow
                library.stepGridSelection(.up)
                return true
            case 125: // Down Arrow
                library.stepGridSelection(.down)
                return true
            case 53: // Escape — cancel pending local open wait or clear grid selection
                if library.pendingOpenWaitTask != nil {
                    library.pendingOpenWaitTask?.cancel()
                    library.pendingOpenWaitTask = nil
                    return true
                }
                if library.selectedAssetID != nil {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        library.selectedAssetID = nil
                    }
                    return true
                }
                return false
            case 36, 76: // Return / Enter
                if let item = library.selectedAsset ?? library.filteredAssets.first {
                    library.openLightboxZooming(item, cardImage: nil)
                }
                return true
            default:
                return false
            }
        }
    }
}
