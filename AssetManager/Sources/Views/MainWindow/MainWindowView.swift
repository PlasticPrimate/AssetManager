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
                                InspectorPaneHost(library: library)
                                    .zIndex(2)
                                    .transition(.move(edge: .trailing).combined(with: .opacity))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(StudioTheme.bgCanvas)
            .ignoresSafeArea(.container, edges: .top)

            // Single pixel-locked sidebar toggle button (observation-isolated from MainWindowView.body)
            MainSidebarToggleButton(library: library)
                .zIndex(10)

            // Carried tile while dragging to reorder (drawn above every pane, never clipped by the grid)
            LiftedTileLayer(controller: library.drag)
                .zIndex(15)

            // Sort and Layout menus + persistent click-outside dismissal layer (observation-isolated)
            MainToolbarMenusOverlay(library: library, buttonFrames: buttonFrames)
                .zIndex(17)

            // Pre-warmed, observation-isolated GPU backdrop, Lightbox, and flying HeroZoom overlays.
            // Keeping these in dedicated containers prevents MainWindowView.body from re-evaluating on
            // heroZoom transitions and eliminates AppKit NSView allocation/teardown on open & close.
            HeroBackdropOverlay(library: library)
                .zIndex(19.5)

            LightboxOverlayContainer(library: library)
                .zIndex(20)

            HeroFlightOverlay(library: library)
                .zIndex(25)

            // Quiet Bottom-Center Studio Dark Confirmation / Undo Toast (observation-isolated)
            MainToastOverlay(library: library)
                .zIndex(30)
        }
        .animation(.easeOut(duration: 0.18), value: library.isSidebarVisible)
        .animation(.easeOut(duration: 0.16), value: library.isInspectorVisible)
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
private struct InspectorPaneHost: View {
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

            HStack(spacing: 7) {
                let segments = library.breadcrumbSegments
                ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                    if idx > 0 {
                        Text("/")
                            .font(StudioTheme.ui(13))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    let isLast = idx == segments.count - 1
                    if let target = segment.selection, !isLast {
                        Button {
                            library.selection = target
                        } label: {
                            Text(segment.title)
                                .font(StudioTheme.ui(13))
                                .foregroundStyle(StudioTheme.textSecondary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(segment.title)
                            .font(isLast ? StudioTheme.ui(13.5, weight: .medium) : StudioTheme.ui(13))
                            .foregroundStyle(isLast ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    }
                }

                Text("\(library.filteredAssets.count)")
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(StudioTheme.bgSurface, in: Capsule())
            }
            .lineLimit(1)
            .layoutPriority(-1)

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Slider(value: $library.gridSizeStep, in: 1...7, step: 1) { editing in
                    library.isSizeSliderDragging = editing
                }
                .controlSize(.mini)
                .tint(StudioTheme.textSecondary)
                .frame(width: 88)
                .padding(.trailing, 8)
                .help("Thumbnail Size · \(library.gridColumnCount) columns (⌘- / ⌘=)")

                Button {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    withAnimation(MainWindowView.sortMenuAnimation) {
                        library.isSortMenuOpen = false
                        library.isLayoutMenuOpen.toggle()
                    }
                } label: {
                    LayoutGlyph(mode: library.viewMode)
                        .foregroundStyle(library.isLayoutMenuOpen ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 30, height: 26)
                        .background(ToolbarActiveBox(isActive: library.isLayoutMenuOpen))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onGeometryChange(for: CGRect.self) { geo in
                    geo.frame(in: .global)
                } action: { frame in
                    buttonFrames.layout = frame
                }

                Button {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    withAnimation(MainWindowView.sortMenuAnimation) {
                        library.isLayoutMenuOpen = false
                        library.isSortMenuOpen.toggle()
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(library.isSortMenuOpen ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 30, height: 26)
                        .background(ToolbarActiveBox(isActive: library.isSortMenuOpen))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onGeometryChange(for: CGRect.self) { geo in
                    geo.frame(in: .global)
                } action: { frame in
                    buttonFrames.sort = frame
                }

                Button {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    library.isInspectorVisible.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13.5))
                        .foregroundStyle(library.isInspectorVisible ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 30, height: 26)
                        .background(ToolbarActiveBox(isActive: library.isInspectorVisible))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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

private struct MainSidebarToggleButton: View {
    let library: LibraryStore

    var body: some View {
        let isLightboxClosed = library.lightboxAssetID == nil
        Button {
            withAnimation(.easeOut(duration: 0.18)) {
                library.isSidebarVisible.toggle()
            }
        } label: {
            Image(systemName: "sidebar.left")
                .font(.system(size: 13))
                .foregroundStyle(library.isSidebarVisible ? StudioTheme.textSecondary : StudioTheme.textPrimary)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .studioTooltip(
            library.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar",
            shortcut: "⌘\\",
            alignment: .leading
        )
        .padding(.leading, library.sidebarButtonLeading)
        .frame(height: 48)
        .ignoresSafeArea(.container, edges: .top)
        .opacity(isLightboxClosed ? 1 : 0)
        .allowsHitTesting(isLightboxClosed)
        .animation(
            HeroZoom.ChromeTiming.topBarDissolve(showing: isLightboxClosed),
            value: !isLightboxClosed
        )
    }
}

private struct MainToolbarMenusOverlay: View {
    let library: LibraryStore
    let buttonFrames: ToolbarButtonFrames

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.001)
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
                .allowsHitTesting(library.isSortMenuOpen || library.isLayoutMenuOpen)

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
                    .padding(.top, max(0, frame.maxY - origin.y + 6))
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
                    .padding(.bottom, library.lightboxAssetID == nil ? 22 : 84)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: library.activeToast)
    }
}
