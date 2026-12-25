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
                              !self.library.isSortMenuOpen,
                              !self.library.isLayoutMenuOpen,
                              !self.library.selectedAssetIDs.isEmpty else { return }

                        // Preserve selection when clicking upper-right controls (slider, grid mode, inspector)
                        // or anywhere inside the open Inspector panel
                        if let contentView = event.window?.contentView {
                            let bounds = contentView.bounds
                            let pt = event.locationInWindow
                            let inUpperRightControls = pt.y >= bounds.height - 56 && pt.x >= bounds.width - 310
                            let inspectorShown = self.library.isInspectorVisible
                                && self.library.selection != .settings
                                && self.library.selection != .downloads
                            let displayedInspectorWidth = MainWindowView.clampedPaneWidths(
                                sidebar: self.library.sidebarWidth,
                                inspector: self.library.inspectorWidth,
                                sidebarVisible: self.library.isSidebarVisible,
                                inspectorVisible: inspectorShown,
                                windowWidth: bounds.width
                            ).inspector
                            let inInspectorPanel = inspectorShown && pt.x >= bounds.width - displayedInspectorWidth
                            if inUpperRightControls || inInspectorPanel {
                                return
                            }
                        }

                        // Run right after SwiftUI processes any tile tap on this mouseUp
                        DispatchQueue.main.async {
                            guard self.library.lightboxAssetID == nil,
                                  !self.library.isSortMenuOpen,
                                  !self.library.isLayoutMenuOpen,
                                  !self.library.selectedAssetIDs.isEmpty else { return }
                            let elapsed = ProcessInfo.processInfo.systemUptime - self.library.lastSelectionPreservingTap
                            if elapsed > 0.08 {
                                var t = Transaction()
                                t.disablesAnimations = true
                                withTransaction(t) {
                                    self.library.clearSelection()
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
            if event.keyCode == 53, let dismiss = library.dismissActiveDropdown, dismiss() {
                return true
            }
            if library.isSortMenuOpen || library.isLayoutMenuOpen, event.keyCode == 53 {
                withAnimation(MainWindowView.sortMenuAnimation) {
                    library.isSortMenuOpen = false
                    library.isLayoutMenuOpen = false
                }
                return true
            }
            // Let Esc dismiss in-PDF Page Jump / Find / View Mode even while a text field has focus.
            if event.keyCode == 53,
               library.lightboxAsset?.isPDF == true,
               library.activePDFDismissSearch?() == true {
                return true
            }
            // Never hijack keystrokes while typing in Search or Download Center text fields
            if hostView?.window?.firstResponder is NSTextView {
                return false
            }
            guard library.selection != .downloads && library.selection != .settings else { return false }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isInLightbox = library.lightboxAsset != nil
            if isInLightbox && (library.activePDFHasInputFocus?() == true) {
                if event.keyCode == 53, library.activePDFDismissSearch?() == true {
                    return true
                }
                return false
            }

            // ⌘A — Select all items in current grid view
            if !isInLightbox, mods == .command, event.charactersIgnoringModifiers?.lowercased() == "a" {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    library.selectAllFilteredAssets()
                }
                return true
            }

            // ⌘⌫ — Move selected asset(s) to AssetManager's in-app Soft Trash
            if !isInLightbox, library.selection != .trash, mods == .command, event.keyCode == 51 {
                let selected = library.selectedAssets
                if !selected.isEmpty {
                    library.moveToTrash(selected)
                    return true
                }
                return false
            }

            // ⌘C — Copy selected PDF text if any, otherwise copy selected asset path(s)
            if mods == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
                if let lb = library.lightboxAsset {
                    if lb.isPDF, library.activePDFCopySelectedText?() == true {
                        return true
                    }
                    library.copyPath(lb)
                    return true
                }
                let selected = library.selectedAssets
                if !selected.isEmpty {
                    library.copyPaths(selected)
                    return true
                }
                return false
            }

            // Shift + Arrow keys — Extend grid selection range from anchor
            let strippedShift = mods.subtracting([.shift, .numericPad, .function])
            if !isInLightbox, mods.contains(.shift), strippedShift.isEmpty {
                switch event.keyCode {
                case 123: library.stepGridSelection(.left, extending: true); return true
                case 124: library.stepGridSelection(.right, extending: true); return true
                case 126: library.stepGridSelection(.up, extending: true); return true
                case 125: library.stepGridSelection(.down, extending: true); return true
                default: break
                }
            }

            // Remaining shortcuts are unmodified keys only
            guard mods.isEmpty || mods == .numericPad || mods == [.numericPad, .function] || mods == .function else {
                return false
            }

            // F — Toggle Favorite on active asset(s)
            if mods.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "f" {
                if let lb = library.lightboxAsset {
                    library.toggleFavorite(lb)
                    return true
                }
                let selected = library.selectedAssets
                if !selected.isEmpty {
                    library.toggleFavorites(selected)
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
                    if library.lightboxAsset?.mediaType != .video
                        && !library.isLightboxCropping
                        && library.activePDFHasInputFocus?() != true {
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

            // Self-contained PDF reader: ← / → turn pages (or pass through to pan when zoomed wide),
            // never stepping out to another folder file (text fields already exited above).
            if isInLightbox && library.lightboxAsset?.isPDF == true {
                switch event.keyCode {
                case 123: // Left Arrow
                    return library.activePDFStepPage?(-1) ?? true
                case 124: // Right Arrow
                    return library.activePDFStepPage?(1) ?? true
                default:
                    return false
                }
            }

            // Grid-only navigation (non-PDF Lightbox handles its own ← / →)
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
                if !library.selectedAssetIDs.isEmpty {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        library.clearSelection()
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
