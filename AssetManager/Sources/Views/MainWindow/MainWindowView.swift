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
                    SidebarView(library: library, downloads: downloads)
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
                        topToolbar
                            .zIndex(5)
                        HStack(spacing: 0) {
                            AssetGridContainer(library: library)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                            if library.isInspectorVisible {
                                InspectorView(library: library)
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

            // Single pixel-locked sidebar toggle button (never moves or flashes when toggling)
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
            .opacity(library.lightboxAsset == nil ? 1 : 0)
            .allowsHitTesting(library.lightboxAsset == nil)
            .animation(
                library.lightboxAsset != nil
                    ? .easeOut(duration: 0.07)
                    : .easeOut(duration: 0.13).delay(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.06),
                value: library.lightboxAsset != nil
            )
            .zIndex(10)

            // Carried tile while dragging to reorder (drawn above every pane, never clipped by the grid)
            LiftedTileLayer(controller: library.drag)
                .zIndex(15)

            // Sort and Layout menus (app-styled), with an invisible layer that closes them on any click outside
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                // A click on the other menu's button switches straight to that menu. This layer sits over
                // the toolbar, so before, the first click only closed the open menu and a second was
                // needed (menus stay open after a pick, so it happened often).
                .onTapGesture(coordinateSpace: .global) { location in
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    if library.isLayoutMenuOpen, buttonFrames.sort.contains(location) {
                        withAnimation(Self.sortMenuAnimation) {
                            library.isLayoutMenuOpen = false
                            library.isSortMenuOpen = true
                        }
                    } else if library.isSortMenuOpen, buttonFrames.layout.contains(location) {
                        withAnimation(Self.sortMenuAnimation) {
                            library.isSortMenuOpen = false
                            library.isLayoutMenuOpen = true
                        }
                    } else {
                        closeToolbarMenus()
                    }
                }
                // Always present, only catching clicks while a menu is open. When it was added and removed
                // with each menu, the next click after closing one often didn't register (the button needed
                // two clicks, v0.5.148): removing the view that just took a click loses the next one (fixed v0.5.149).
                .allowsHitTesting(library.isSortMenuOpen || library.isLayoutMenuOpen)
                .zIndex(17)

            // The holders stay put; only the menu itself appears/leaves, so it grows out of its
            // button (its own top-right corner) rather than out of the window corner.
            toolbarMenuHolder(isOpen: library.isSortMenuOpen, buttonFrame: { buttonFrames.sort }) {
                SortMenuView(library: library)
            }
            .zIndex(18)
            toolbarMenuHolder(isOpen: library.isLayoutMenuOpen, buttonFrame: { buttonFrames.layout }) {
                LayoutMenuView(library: library)
            }
            .zIndex(18)

            // Covers the card whose picture is zooming + GPU-synced darkroom backdrop (HeroZoom.swift)
            if let hero = library.heroZoom {
                HeroCardGap(rect: hero.cardRect, clipRect: hero.cardClipRect)
                    .transition(.identity)
                    .zIndex(19)
                HeroBackdropLayer(zoom: hero)
                    .id(hero.flightID)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.identity)
                    .zIndex(19.5)
            }

            // Full-Window Lightbox Darkroom Focus Mode
            if let activeLightbox = library.lightboxAsset {
                LightboxView(asset: activeLightbox, library: library)
                    .transition(.opacity)
                    .zIndex(20)
            }

            // The picture zooming between its card and the viewer (HeroZoom.swift)
            if let hero = library.heroZoom {
                HeroZoomLayer(
                    zoom: hero,
                    upgradedImage: library.heroZoomImage,
                    onComplete: { library.completeHeroFlight(token: $0) }
                )
                .id(hero.flightID)
                .transition(.identity)
                .zIndex(25)
            }

            // Quiet Bottom-Center Studio Dark Confirmation / Undo Toast
            if let toast = library.activeToast {
                VStack {
                    Spacer()
                    StudioToastPill(
                        toast: toast,
                        onUndo: { library.triggerToastUndo() },
                        onDismiss: { library.dismissToast() }
                    )
                    .padding(.bottom, library.lightboxAsset == nil ? 22 : 84)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(30)
            }
        }
        .animation(.easeOut(duration: 0.18), value: library.isSidebarVisible)
        .animation(.easeOut(duration: 0.16), value: library.isInspectorVisible)
        .animation(
            library.lightboxAssetID != nil
                ? (library.pendingHeroOpen != nil || library.heroZoom != nil ? HeroZoom.backdropFade : .easeOut(duration: 0.15))
                : (library.heroZoom != nil ? HeroZoom.backdropCloseFade : .easeOut(duration: 0.15)),
            value: library.lightboxAssetID != nil
        )
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: library.activeToast)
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

    private var topToolbar: some View {
        HStack(spacing: 12) {
            // Clear traffic lights + pinned sidebar toggle when sidebar is collapsed
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            // Breadcrumb + count chip (aligned dead-center with traffic lights)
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
            // In a narrow window a long folder name shortens with "…" instead of pushing the window wider.
            .lineLimit(1)
            .layoutPriority(-1)

            Spacer(minLength: 12)

            // Right Controls: Snapping Scale Slider + Layout + Sort + Info Inspector
            HStack(spacing: 8) {
                scaleSlider
                layoutMenuButton
                sortMenuButton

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
        .opacity(library.lightboxAsset == nil ? 1 : 0)
        .animation(
            library.lightboxAsset != nil
                ? .easeOut(duration: 0.07)
                : .easeOut(duration: 0.13).delay(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.06),
            value: library.lightboxAsset != nil
        )
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    private var scaleSlider: some View {
        Slider(value: $library.gridSizeStep, in: 1...7, step: 1) { editing in
            library.isSizeSliderDragging = editing
        }
            .controlSize(.mini)
            .tint(StudioTheme.textSecondary)
            .frame(width: 88)
            .padding(.trailing, 8)
            .help("Thumbnail Size · \(library.gridColumnCount) columns (⌘- / ⌘=)")
    }

    private var sortMenuButton: some View {
        Button {
            library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            withAnimation(Self.sortMenuAnimation) {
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
    }

    private func closeToolbarMenus() {
        withAnimation(Self.sortMenuAnimation) {
            library.isSortMenuOpen = false
            library.isLayoutMenuOpen = false
        }
    }

    /// Places a toolbar menu under its button's right edge without evaluating a GeometryReader while closed.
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
                            .transition(Self.sortMenuTransition)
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

    /// Menu motion: strong ease-out, 200ms, same path in and out.
    static let sortMenuAnimation = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.2)

    /// Grows from 95% out of the button's corner while fading in. With Reduce Motion: fade only.
    static var sortMenuTransition: AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        return .opacity.combined(with: .scale(scale: 0.95, anchor: .topTrailing))
    }

    /// Opens the Layout menu. Its icon shows the current layout and morphs when it changes.
    private var layoutMenuButton: some View {
        Button {
            library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            withAnimation(Self.sortMenuAnimation) {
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
    }
}
