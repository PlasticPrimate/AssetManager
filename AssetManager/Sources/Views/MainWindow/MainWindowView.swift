import SwiftUI

/// Non-observed holder for toolbar button frames so window resizing never rebuilds `MainWindowView`.
private final class ToolbarButtonFrames {
    var sort: CGRect = .zero
    var layout: CGRect = .zero
}

/// Scopes macOS full-screen and live-resize notifications to the main app window (ignoring AVPlayerView full-screen).
private struct WindowLifecycleModifier: ViewModifier {
    let library: LibraryStore

    private static func isMainAppWindow(_ window: NSWindow?) -> Bool {
        guard let window, !(window is NSPanel), window.sheetParent == nil else { return false }
        let className = NSStringFromClass(type(of: window))
        return !className.contains("AVFullScreen") && !className.contains("AVPlayer")
    }

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { note in
                if Self.isMainAppWindow(note.object as? NSWindow) { library.isWindowFullScreen = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { note in
                if Self.isMainAppWindow(note.object as? NSWindow) { library.isWindowFullScreen = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { note in
                if Self.isMainAppWindow(note.object as? NSWindow) { library.beginWindowLiveResize() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { _ in
                if library.isWindowLiveResizing { library.endWindowLiveResize() }
            }
    }
}

struct MainWindowView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager
    /// Sort and Layout buttons' positions (global), read only when a menu opens (never invalidates body on resize).
    @ViewState private var buttonFrames = ToolbarButtonFrames()

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Core 3-Pane Layout
            HStack(spacing: 0) {
                if library.isSidebarVisible {
                    SidebarPaneHost(library: library, downloads: downloads)
                        .zIndex(2)
                        .transition(.move(edge: .leading))
                }

                MainWorkspaceContent(library: library, downloads: downloads, buttonFrames: buttonFrames)
            }
            .background(StudioTheme.bgCanvas)
            .ignoresSafeArea(.container, edges: .top)

            // Pre-warmed, observation-isolated GPU backdrop, Lightbox, and flying HeroZoom overlays.
            // Keeping these in dedicated containers prevents MainWindowView.body from re-evaluating on
            // heroZoom transitions and eliminates AppKit NSView allocation/teardown on open & close.
            HeroBackdropOverlay(library: library)
                .zIndex(19.5)

            LightboxOverlayContainer(library: library)
                .zIndex(20)

            // Single pixel-locked sidebar toggle shared across Grid and PDF Lightbox so entering/leaving
            // a PDF never flashes or double-blinks the icon (observation-isolated from MainWindowView.body).
            MainSidebarToggleButton(library: library)
                .zIndex(21)

            // Carried tile while dragging to reorder (drawn above every pane, never clipped by the grid)
            LiftedTileLayer(controller: library.drag)
                .zIndex(22)

            // Sort and Layout menus + persistent click-outside dismissal layer (observation-isolated)
            MainToolbarMenusOverlay(library: library, buttonFrames: buttonFrames)
                .zIndex(23)

            HeroFlightOverlay(library: library)
                .zIndex(25)

            // Quiet Bottom-Center Studio Dark Confirmation / Undo Toast (observation-isolated)
            MainToastOverlay(library: library)
                .zIndex(30)
        }
        .animation(.easeOut(duration: 0.18), value: library.isSidebarVisible)
        .preferredColorScheme(.dark)
        .background(WindowChromeConfigurator(topBarHeight: 48))
        .modifier(WindowLifecycleModifier(library: library))
        .background(KeyboardNavigationMonitor(library: library))
        .background {
            Group {
                Button("") { library.requestSearchFocus() }
                    .keyboardShortcut("k", modifiers: .command)
            }
            .hidden()
        }
        .sheet(item: $library.renamingAsset) { asset in
            RenameAssetSheet(asset: asset, library: library)
        }
        .sheet(item: $library.renamingDevice) { device in
            RenameDeviceSheet(device: device, library: library)
        }
        .sheet(item: $library.libraryFolderEditor) { request in
            LibraryFolderEditorSheet(request: request, library: library)
        }
        .onAppear {
            let store = library
            downloads.onDownloadCompleted = { [weak store] folder in
                Task { @MainActor in
                    await store?.refresh(containing: folder)
                    store?.showToast("Download saved to library", icon: "arrow.down.circle.fill")
                }
            }
        }
    }

    /// Menu motion: strong ease-out, 200ms, same path in and out.
    static let sortMenuAnimation = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.2)

    /// Grows from 95% out of the button's corner while fading in. With Reduce Motion: fade only.
    static var sortMenuTransition: AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.95, anchor: .topTrailing))
    }
}

/// Observation-isolated center workspace so switching sidebar sections or toggling the Inspector
/// never invalidates `MainWindowView.body`, window chrome, keyboard monitors, or top-level overlays.
private struct MainWorkspaceContent: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager
    let buttonFrames: ToolbarButtonFrames

    var body: some View {
        if library.selection == .downloads {
            DownloadCenterView(downloads: downloads, library: library)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if library.selection == .settings {
            SettingsView(cacheSettings: CacheSettingsStore.shared, downloads: downloads, library: library)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // The top bar spans the grid AND the Inspector, so opening the Inspector never
            // moves the top bar's controls (the Inspector button stays under the cursor).
            VStack(spacing: 0) {
                MainTopToolbarView(library: library, buttonFrames: buttonFrames)
                    .zIndex(5)
                HStack(spacing: 0) {
                    AssetGridContainer(library: library)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if library.isInspectorVisible {
                        MainWorkspaceInspectorSlot(library: library)
                            .zIndex(2)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.16), value: library.isInspectorVisible)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Reserves the exact inspector width once Lightbox is settled opaque so the grid behind Lightbox never
/// resizes or reflows, while unmounting the duplicate `InspectorView` and its `.task`.
/// Keeps `InspectorPaneHost` mounted while HeroZoom is opening/closing so the backdrop fade never exposes a hole.
private struct MainWorkspaceInspectorSlot: View {
    let library: LibraryStore

    var body: some View {
        let hideBehindLightbox = library.lightboxAssetID != nil
            && library.heroZoom == nil
            && library.pendingHeroOpen == nil
        if !hideBehindLightbox {
            InspectorPaneHost(library: library)
        } else {
            Color.clear.frame(width: library.inspectorWidth)
        }
    }
}

/// Thin width-owning host so dragging the sidebar divider at 60–120fps never invalidates `SidebarView.body`.
private struct SidebarPaneHost: View {
    let library: LibraryStore
    let downloads: DownloadManager

    var body: some View {
        SidebarView(library: library, downloads: downloads)
            .frame(width: library.sidebarWidth)
            .overlay(alignment: .trailing) {
                NativePaneDivider(
                    isLeadingPane: true,
                    currentWidth: { library.sidebarWidth },
                    minWidth: 190,
                    maxWidth: 380,
                    defaultWidth: 240,
                    onResize: { library.sidebarWidth = $0 },
                    onEnd: { library.persistPaneWidths() }
                )
                .frame(width: 8)
                .offset(x: 4)
            }
    }
}

/// Thin width-owning host so dragging the inspector divider at 60–120fps never invalidates `InspectorView.body`.
/// Shared by both the grid workspace and the Lightbox so the Inspector always keeps the user's saved width.
struct InspectorPaneHost: View {
    let library: LibraryStore

    var body: some View {
        InspectorView(library: library)
            .frame(width: library.inspectorWidth)
            .overlay(alignment: .leading) {
                NativePaneDivider(
                    isLeadingPane: false,
                    currentWidth: { library.inspectorWidth },
                    minWidth: 240,
                    maxWidth: 440,
                    defaultWidth: 296,
                    onResize: { library.inspectorWidth = $0 },
                    onEnd: { library.persistPaneWidths() }
                )
                .frame(width: 8)
                .offset(x: -4)
            }
    }
}

/// Observation-isolated top toolbar so search keystrokes, slider ticks, menu clicks, and count updates
/// never invalidate `MainWindowView.body`.
private struct MainTopToolbarView: View {
    @Bindable var library: LibraryStore
    let buttonFrames: ToolbarButtonFrames

    var body: some View {
        let isLightboxClosed = library.lightboxAssetID == nil
        HStack(spacing: 12) {
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            HStack(spacing: BreadcrumbCrumb.itemSpacing) {
                let segments = library.breadcrumbSegments
                ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                    if idx > 0 {
                        Text("/")
                            .font(StudioTheme.ui(13))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    let isLast = idx == segments.count - 1
                    BreadcrumbCrumb(
                        title: segment.title,
                        isCurrent: isLast,
                        action: isLast ? nil : segment.selection.map { target in { library.selection = target } }
                    )
                }

                Text("\(library.filteredAssets.count)")
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.textMuted)
                    .padding(StudioTheme.pillSmall)
                    .background(StudioTheme.bgSurface, in: Capsule())
            }
            // Pull back by the first name's cushion so its text sits on the bar's 16pt margin.
            .padding(.leading, -BreadcrumbCrumb.hoverInset)
            .lineLimit(1)
            .layoutPriority(-1)

            Spacer(minLength: 12)

            if library.selection == .trash && library.trashedCount > 0 {
                TrashTopBarActions(library: library)
            }

            HStack(spacing: 8) {
                MainToolbarSizeSlider(library: library)

                StudioToolbarIconButton(isActive: library.isLayoutMenuOpen) {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    withAnimation(MainWindowView.sortMenuAnimation) {
                        library.isSortMenuOpen = false
                        library.isLayoutMenuOpen.toggle()
                    }
                } icon: {
                    LayoutGlyph(mode: library.viewMode)
                }
                .onGeometryChange(for: CGRect.self) { geo in
                    geo.frame(in: .global)
                } action: { frame in
                    buttonFrames.layout = frame
                }

                StudioToolbarIconButton(isActive: library.isSortMenuOpen) {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    withAnimation(MainWindowView.sortMenuAnimation) {
                        library.isLayoutMenuOpen = false
                        library.isSortMenuOpen.toggle()
                    }
                } icon: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .onGeometryChange(for: CGRect.self) { geo in
                    geo.frame(in: .global)
                } action: { frame in
                    buttonFrames.sort = frame
                }

                StudioToolbarIconButton(isActive: library.isInspectorVisible) {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    library.isInspectorVisible.toggle()
                } icon: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13.5))
                }
                .studioTooltip(
                    library.isInspectorVisible ? "Hide Inspector" : "Show Inspector",
                    shortcut: "I",
                    alignment: .trailing
                )
            }
        }
        // Staggered dissolve so library breadcrumbs/controls never overlap viewer filename/controls mid-fade.
        .opacity(isLightboxClosed ? 1 : 0)
        .animation(
            HeroZoom.ChromeTiming.topBarDissolve(showing: isLightboxClosed),
            value: !isLightboxClosed
        )
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }
}

private struct MainToolbarSizeSlider: View {
    @Bindable var library: LibraryStore

    var body: some View {
        Slider(value: $library.gridSizeStep, in: 1...7, step: 1) { editing in
            library.isSizeSliderDragging = editing
        }
        .controlSize(.mini)
        .tint(StudioTheme.textSecondary)
        .frame(width: 88)
        .padding(.trailing, 8)
        .help("Thumbnail Size · \(library.gridColumnCount) columns (⌘- / ⌘=)")
    }
}

private struct MainSidebarToggleButton: View {
    let library: LibraryStore

    var body: some View {
        let isInPDF = library.lightboxAssetID != nil && library.lightboxAsset?.isPDF == true
        let isVisible = library.isSidebarToggleVisible
        let pdfSidebarOpen = library.isPDFSidebarVisible ?? ((library.lightboxAsset?.pageCount ?? 0) > 1)
        let activeSidebarOpen = isInPDF ? pdfSidebarOpen : library.isSidebarVisible

        StudioToolbarIconButton(
            isActive: false,
            width: 28,
            height: 26,
            idleColor: activeSidebarOpen ? StudioTheme.textSecondary : StudioTheme.textPrimary
        ) {
            if isInPDF {
                library.activePDFToggleSidebar?()
            } else {
                withAnimation(.easeOut(duration: 0.18)) {
                    library.isSidebarVisible.toggle()
                }
            }
        } icon: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 13))
        }
        .studioTooltip(
            activeSidebarOpen ? "Hide Sidebar" : "Show Sidebar",
            shortcut: "⌘\\",
            alignment: .leading
        )
        .padding(.leading, library.sidebarButtonLeading)
        .frame(height: 48)
        .ignoresSafeArea(.container, edges: .top)
        .opacity(isVisible ? 1 : 0)
        .allowsHitTesting(isVisible)
        .animation(
            HeroZoom.ChromeTiming.topBarDissolve(showing: isVisible),
            value: isVisible
        )
    }
}

private struct MainToolbarMenusOverlay: View {
    let library: LibraryStore
    let buttonFrames: ToolbarButtonFrames

    var body: some View {
        let menuOpen = library.isSortMenuOpen || library.isLayoutMenuOpen
        ZStack(alignment: .topLeading) {
            Color.black.opacity(menuOpen ? 0.001 : 0)
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture(coordinateSpace: .global) { location in
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    if library.isLayoutMenuOpen, buttonFrames.sort.contains(location) {
                        withAnimation(MainWindowView.sortMenuAnimation) {
                            library.isLayoutMenuOpen = false
                            library.isSortMenuOpen = true
                        }
                    } else if library.isSortMenuOpen, buttonFrames.layout.contains(location) {
                        withAnimation(MainWindowView.sortMenuAnimation) {
                            library.isSortMenuOpen = false
                            library.isLayoutMenuOpen = true
                        }
                    } else {
                        withAnimation(MainWindowView.sortMenuAnimation) {
                            library.isSortMenuOpen = false
                            library.isLayoutMenuOpen = false
                        }
                    }
                }
                // Always present, only catching clicks while a menu is open (v0.5.149).
                .allowsHitTesting(menuOpen)

            toolbarMenuHolder(isOpen: library.isSortMenuOpen, buttonFrame: { buttonFrames.sort }) {
                SortMenuView(library: library)
            }
            toolbarMenuHolder(isOpen: library.isLayoutMenuOpen, buttonFrame: { buttonFrames.layout }) {
                LayoutMenuView(library: library)
            }
        }
    }

    private func toolbarMenuHolder<Menu: View>(
        isOpen: Bool,
        buttonFrame: @escaping () -> CGRect,
        @ViewBuilder menu: @escaping () -> Menu
    ) -> some View {
        ZStack(alignment: .topTrailing) {
            if isOpen {
                GeometryReader { geo in
                    let origin = geo.frame(in: .global).origin
                    let frame = buttonFrame()
                    ZStack(alignment: .topTrailing) {
                        menu()
                            .transition(MainWindowView.sortMenuTransition)
                    }
                    .padding(.top, max(0, frame.maxY - origin.y + StudioTheme.menuGap))
                    .padding(.trailing, max(8, geo.size.width - (frame.maxX - origin.x)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .ignoresSafeArea()
        .allowsHitTesting(isOpen)
    }
}

private struct MainToastOverlay: View {
    let library: LibraryStore

    var body: some View {
        Group {
            if let toast = library.activeToast {
                VStack {
                    Spacer()
                    StudioToastPill(
                        toast: toast,
                        onUndo: { library.triggerToastUndo() },
                        onDismiss: { library.dismissToast() }
                    )
                    .padding(.bottom, library.lightboxAssetID == nil ? 24 : 84)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: library.activeToast)
    }
}

/// Quiet Studio Dark Trash controls shown in the top bar only when viewing non-empty Trash.
private struct TrashTopBarActions: View {
    let library: LibraryStore
    @ViewState private var isEmptying = false

    var body: some View {
        let selected = library.selectedAssetIDs.isEmpty ? [] : library.selectedAssets.filter { library.isTrashed($0) }
        let restoreLabel = selected.isEmpty ? "Restore All" : "Restore (\(selected.count))"

        let isBusy = isEmptying || library.isRestoringAllTrash

        HStack(spacing: 8) {
            TrashToolbarButton(title: restoreLabel, isDestructive: false, isDisabled: isBusy) {
                if selected.isEmpty {
                    library.restoreAllTrashAnimated()
                } else {
                    library.restoreFromTrash(selected)
                }
            }

            TrashToolbarButton(title: isEmptying ? "Emptying…" : "Empty Trash…", isDestructive: true, isDisabled: isBusy) {
                confirmAndEmptyTrash(library.trashedAssets)
            }
        }
        .padding(.trailing, 8)
    }

    private func confirmAndEmptyTrash(_ items: [AssetItem]) {
        guard !items.isEmpty, !isEmptying else { return }
        isEmptying = true
        Task {
            let preflight = await library.preflightEmptyTrash(items: items)
            let localCount = preflight.localItems.count
            let nasCount = preflight.nasItems.count
            let skippedNASCount = preflight.nasSkippedReadOnlyItems.count
            let refusedCount = preflight.refusedCount
            let missingCount = preflight.missingCount

            if localCount == 0 && nasCount == 0 {
                isEmptying = false
                let alert = NSAlert()
                if skippedNASCount > 0 {
                    alert.messageText = "NAS read-only is on"
                    alert.informativeText = "\(skippedNASCount) \(skippedNASCount == 1 ? "file is" : "files are") on a network drive. AssetManager won't delete network originals while NAS read-only is enabled in Settings."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "Reveal in Finder")
                    alert.addButton(withTitle: "Open Settings")
                    alert.addButton(withTitle: "Cancel")
                    let response = alert.runModal()
                    if response == .alertFirstButtonReturn {
                        library.revealInFinder(preflight.nasSkippedReadOnlyItems)
                    } else if response == .alertSecondButtonReturn {
                        library.selection = .settings
                    }
                } else {
                    alert.messageText = "Files couldn't be verified"
                    alert.informativeText = "\(refusedCount + missingCount) \(refusedCount + missingCount == 1 ? "file changed on disk or couldn't" : "files changed on disk or couldn't") be verified safely, so nothing was deleted."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                }
                return
            }

            let alert = NSAlert()
            alert.messageText = "Empty Trash?"
            var parts: [String] = []
            if localCount > 0 {
                parts.append("\(localCount) local \(localCount == 1 ? "file" : "files") will be moved to your Mac's Trash.")
            }
            if nasCount > 0 {
                parts.append("\(nasCount) \(nasCount == 1 ? "file" : "files") on a network drive will be permanently deleted. This cannot be undone.")
            }
            if skippedNASCount > 0 {
                parts.append("\(skippedNASCount) network \(skippedNASCount == 1 ? "file" : "files") will stay untouched because NAS read-only is on.")
            }
            if refusedCount > 0 {
                parts.append("\(refusedCount) \(refusedCount == 1 ? "file that changed or couldn't be verified" : "files that changed or couldn't be verified") will be skipped.")
            }
            if missingCount > 0 {
                parts.append("\(missingCount) missing \(missingCount == 1 ? "entry" : "entries") will stay in Trash.")
            }
            alert.informativeText = parts.joined(separator: " ")
            alert.alertStyle = nasCount > 0 ? .critical : .warning

            let confirmButton = alert.addButton(withTitle: "Empty Trash")
            if nasCount > 0 {
                confirmButton.hasDestructiveAction = true
            }
            alert.addButton(withTitle: "Cancel")

            guard alert.runModal() == .alertFirstButtonReturn else {
                isEmptying = false
                return
            }
            _ = await library.emptyTrash(confirmed: preflight)
            isEmptying = false
        }
    }
}

private struct TrashToolbarButton: View {
    let title: String
    let isDestructive: Bool
    let isDisabled: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(11.5, weight: .medium))
                .foregroundStyle(
                    isDisabled
                        ? StudioTheme.textMuted
                        : (isDestructive
                            ? (isHovered ? StudioTheme.accentError : StudioTheme.accentError.opacity(0.9))
                            : (isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary))
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered && !isDisabled ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(
                                    isHovered && !isDisabled
                                        ? (isDestructive ? StudioTheme.accentError.opacity(0.5) : StudioTheme.borderStrong)
                                        : StudioTheme.borderHairline,
                                    lineWidth: 1
                                )
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}
