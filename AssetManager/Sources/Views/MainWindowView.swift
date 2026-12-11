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
            if library.lightboxAsset == nil {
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
                .zIndex(10)
            }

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

            // Covers the card whose picture is zooming (HeroZoom.swift)
            if let hero = library.heroZoom {
                HeroCardGap(rect: hero.cardRect, clipRect: hero.cardClipRect)
                    .transition(.identity)
                    .zIndex(19)
            }

            // Full-Window Lightbox Darkroom Focus Mode
            if let activeLightbox = library.lightboxAsset {
                LightboxView(asset: activeLightbox, library: library)
                    .transition(.opacity)
                    .zIndex(20)
            }

            // The picture zooming between its card and the viewer (HeroZoom.swift)
            if let hero = library.heroZoom {
                HeroZoomLayer(zoom: hero) {
                    library.launchPendingHeroFlight(token: hero.token)
                }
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
            library.pendingHeroOpen != nil || library.heroZoom != nil ? HeroZoom.backdropFade : .easeOut(duration: 0.15),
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

private struct NativePaneDivider: NSViewRepresentable {
    let isLeadingPane: Bool
    let currentWidth: () -> CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let defaultWidth: CGFloat
    let onResize: (CGFloat) -> Void
    let onEnd: () -> Void

    func makeNSView(context: Context) -> DividerNSView {
        let view = DividerNSView()
        update(view)
        return view
    }

    func updateNSView(_ nsView: DividerNSView, context: Context) {
        update(nsView)
    }

    private func update(_ view: DividerNSView) {
        view.isLeadingPane = isLeadingPane
        view.currentWidth = currentWidth
        view.minWidth = minWidth
        view.maxWidth = maxWidth
        view.defaultWidth = defaultWidth
        view.onResize = onResize
        view.onEnd = onEnd
    }

    final class DividerNSView: NSView {
        var isLeadingPane: Bool = true
        var currentWidth: () -> CGFloat = { 240 }
        var minWidth: CGFloat = 190
        var maxWidth: CGFloat = 380
        var defaultWidth: CGFloat = 240
        var onResize: (CGFloat) -> Void = { _ in }
        var onEnd: () -> Void = {}

        private var isHovered = false {
            didSet { needsDisplay = true }
        }
        private var isDragging = false {
            didSet { needsDisplay = true }
        }
        private var trackingArea: NSTrackingArea?

        override var mouseDownCanMoveWindow: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let trackingArea { removeTrackingArea(trackingArea) }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseEntered(with event: NSEvent) {
            isHovered = true
        }

        override func mouseExited(with event: NSEvent) {
            isHovered = false
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if isHovered || isDragging {
                NSColor(white: 1.0, alpha: isDragging ? 0.28 : 0.16).setFill()
                let lineX = (bounds.width - 2) / 2
                NSRect(x: lineX, y: 0, width: 2, height: bounds.height).fill()
            }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                onResize(defaultWidth)
                onEnd()
                return
            }

            guard let window else { return }
            isDragging = true
            let startScreenX = NSEvent.mouseLocation.x
            let startWidth = currentWidth()
            NSCursor.resizeLeftRight.set()

            window.trackEvents(
                matching: [.leftMouseDragged, .leftMouseUp],
                timeout: NSEvent.foreverDuration,
                mode: .eventTracking
            ) { dragEvent, stop in
                guard let dragEvent else { return }
                if dragEvent.type == .leftMouseDragged {
                    let currentScreenX = NSEvent.mouseLocation.x
                    let delta = self.isLeadingPane
                        ? (currentScreenX - startScreenX)
                        : (startScreenX - currentScreenX)
                    let clamped = min(max(startWidth + delta, self.minWidth), self.maxWidth)
                    self.onResize(clamped)
                } else if dragEvent.type == .leftMouseUp {
                    self.isDragging = false
                    self.onEnd()
                    stop.pointee = true
                }
            }
        }
    }
}

private struct RenameAssetSheet: View {
    let asset: AssetItem
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draftName: String = ""
    @FocusState private var isFocused: Bool

    private var isSMB: Bool {
        asset.url.path.hasPrefix("/Volumes/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Asset")
                .font(StudioTheme.ui(14, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(isSMB
                 ? "Saved locally in AssetManager — your ZimaOS file stays untouched."
                 : "Renames the file directly on disk (extension preserved).")
                .font(StudioTheme.ui(12))
                .foregroundStyle(StudioTheme.textSecondary)

            TextField("Name", text: $draftName)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(13))
                .foregroundStyle(StudioTheme.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )
                .onSubmit {
                    if !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        commitRename()
                    }
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Button("Save") {
                    commitRename()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            let current = library.displayName(for: asset)
            let ext = asset.url.pathExtension
            if !ext.isEmpty && current.lowercased().hasSuffix(".\(ext.lowercased())") {
                draftName = String(current.dropLast(ext.count + 1))
            } else {
                draftName = current
            }
            DispatchQueue.main.async {
                isFocused = true
            }
        }
    }

    private func commitRename() {
        library.renameAsset(asset, to: draftName)
        dismiss()
    }
}

private struct RenameDeviceSheet: View {
    let device: StorageDevice
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draftName: String = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Device")
                .font(StudioTheme.ui(14, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)

            Text("Changes how this device is shown in Sources without touching any files.")
                .font(StudioTheme.ui(12))
                .foregroundStyle(StudioTheme.textSecondary)

            TextField("Device name", text: $draftName)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(13))
                .foregroundStyle(StudioTheme.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )
                .onSubmit {
                    if !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        commitRename()
                    }
                }

            HStack {
                if library.hasCustomDeviceName(device.id) {
                    Button("Reset") {
                        library.renameDevice(device, to: "")
                        dismiss()
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Button("Save") {
                    commitRename()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            draftName = device.name
            DispatchQueue.main.async {
                isFocused = true
            }
        }
    }

    private func commitRename() {
        library.renameDevice(device, to: draftName)
        dismiss()
    }
}

private struct LibraryFolderEditorSheet: View {
    let request: LibraryFolderEditorRequest
    @Bindable var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draftName: String = ""
    @FocusState private var isFocused: Bool

    private var sheetTitle: String {
        switch request.mode {
        case .create(let parentID, _):
            return parentID == nil ? "New Library Folder" : "New Subfolder"
        case .renameFolder:
            return "Rename Folder"
        case .renameBuiltIn(let kind):
            return "Rename \(kind.defaultTitle)"
        }
    }

    private var sheetSubtitle: String {
        switch request.mode {
        case .create(let parentID, let initialAssetPath):
            if let parentID, let parent = library.libraryFolder(withID: parentID) {
                return "Creates a virtual folder inside \(parent.name). Your original files stay untouched."
            }
            if initialAssetPath != nil {
                return "Creates a virtual folder and adds this asset to it. Your original files stay untouched."
            }
            return "Virtual folders organize assets without moving or duplicating files on your Mac or NAS."
        case .renameFolder:
            return "Renames this virtual Library folder without touching any files on disk."
        case .renameBuiltIn:
            return "Changes how this item appears in Library."
        }
    }

    private var primaryButtonTitle: String {
        if case .create = request.mode { return "Create" }
        return "Save"
    }

    private var showResetButton: Bool {
        if case .renameBuiltIn(let kind) = request.mode {
            return library.hasCustomBuiltInName(kind)
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(sheetTitle)
                .font(StudioTheme.ui(14, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(sheetSubtitle)
                .font(StudioTheme.ui(12))
                .foregroundStyle(StudioTheme.textSecondary)

            TextField("Folder name", text: $draftName)
                .textFieldStyle(.plain)
                .font(StudioTheme.ui(13))
                .foregroundStyle(StudioTheme.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )
                .onSubmit {
                    commit()
                }

            HStack {
                if showResetButton, case .renameBuiltIn(let kind) = request.mode {
                    Button("Reset") {
                        library.renameBuiltInLibraryItem(kind, to: "")
                        dismiss()
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                }

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Button(primaryButtonTitle) {
                    commit()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(StudioTheme.bgSidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            switch request.mode {
            case .create:
                draftName = ""
            case .renameFolder(let id):
                draftName = library.libraryFolder(withID: id)?.name ?? ""
            case .renameBuiltIn(let kind):
                draftName = library.builtInTitle(for: kind)
            }
            DispatchQueue.main.async {
                isFocused = true
            }
        }
    }

    private func commit() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch request.mode {
        case .create(let parentID, let initialAssetPath):
            library.createLibraryFolder(name: trimmed, parentID: parentID, initialAssetPath: initialAssetPath)
        case .renameFolder(let id):
            library.renameLibraryFolder(id, to: trimmed)
        case .renameBuiltIn(let kind):
            library.renameBuiltInLibraryItem(kind, to: trimmed)
        }
        dismiss()
    }
}

private struct StudioTooltipModifier: ViewModifier {
    let title: String
    let shortcut: String
    let alignment: HorizontalAlignment

    @ViewState private var isVisible: Bool = false
    @ViewState private var hoverTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .simultaneousGesture(TapGesture().onEnded {
                hoverTask?.cancel()
                hoverTask = nil
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { isVisible = false }
            })
            .onHover { hovering in
                hoverTask?.cancel()
                if hovering {
                    hoverTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.12)) {
                            isVisible = true
                        }
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.08)) {
                        isVisible = false
                    }
                }
            }
            .overlay(alignment: alignment == .leading ? .bottomLeading : .bottomTrailing) {
                if isVisible {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(StudioTheme.ui(11, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text(shortcut)
                            .font(StudioTheme.mono(10, weight: .medium))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(StudioTheme.bgChip, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .fixedSize()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(StudioTheme.bgSurface.opacity(0.98))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(StudioTheme.borderStrong, lineWidth: 1)
                            )
                            .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
                    )
                    .offset(y: 34)
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .offset(y: -3)))
                }
            }
    }
}

private extension View {
    func studioTooltip(_ title: String, shortcut: String, alignment: HorizontalAlignment = .trailing) -> some View {
        modifier(StudioTooltipModifier(title: title, shortcut: shortcut, alignment: alignment))
    }
}

private struct KeyboardNavigationMonitor: NSViewRepresentable {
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
            guard library.selection != .downloads else { return false }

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
            case 53: // Escape — clear grid selection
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

private struct StudioToastPill: View {
    let toast: ToastNotice
    let onUndo: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let icon = toast.icon {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(toast.isError ? StudioTheme.accentOffline : StudioTheme.textSecondary)
            }

            Text(toast.message)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)

            if let undoLabel = toast.undoLabel {
                Rectangle()
                    .fill(StudioTheme.borderStrong)
                    .frame(width: 1, height: 12)

                Button(undoLabel) {
                    onUndo()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            Capsule()
                .fill(StudioTheme.bgSurface.opacity(0.96))
                .overlay(
                    Capsule()
                        .stroke(StudioTheme.borderStrong, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 14, y: 6)
        )
        .onTapGesture {
            if toast.undoLabel == nil {
                onDismiss()
            }
        }
    }
}


/// Box behind a toolbar icon, shown only while that control is active.
private struct ToolbarActiveBox: View {
    let isActive: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(StudioTheme.bgChip)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
            )
            .opacity(isActive ? 1 : 0)
    }
}

/// App-styled Sort menu: Alphabetical, Date, Custom. Choosing the active option again flips its direction.
private struct SortMenuView: View {
    @Bindable var library: LibraryStore

    var body: some View {
        VStack(spacing: 2) {
            ForEach(SortKind.allCases, id: \.self) { kind in
                SortMenuRow(
                    kind: kind,
                    isActive: library.sortOrder.kind == kind,
                    isReversed: library.sortOrder.isReversed
                ) {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    // The menu stays open after a pick; click outside or press Esc to close it.
                    // No animation here: the grid plays its own fade-in for the new order.
                    library.chooseSort(kind)
                }
            }
        }
        .modifier(ToolbarMenuPanel())
    }
}

/// App-styled Layout menu: Uniform, Masonry, Justified, Mosaic. Looks and moves exactly like the Sort menu.
private struct LayoutMenuView: View {
    @Bindable var library: LibraryStore

    var body: some View {
        VStack(spacing: 2) {
            ForEach(GridViewMode.allCases) { mode in
                ToolbarMenuRow(title: mode.label, isActive: library.viewMode == mode) {
                    LayoutGlyph(mode: mode)
                } trailing: {
                    EmptyView()
                } action: {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    // The menu stays open after a pick, like Sort; the grid glides into the new layout.
                    withAnimation(GridMotion.layoutChange) {
                        library.viewMode = mode
                    }
                }
            }
        }
        .modifier(ToolbarMenuPanel())
    }
}

/// The panel both toolbar menus sit in.
private struct ToolbarMenuPanel: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(5)
            .frame(width: 188)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(StudioTheme.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
            )
    }
}

private struct SortMenuRow: View {
    let kind: SortKind
    let isActive: Bool
    let isReversed: Bool
    let action: () -> Void

    var body: some View {
        ToolbarMenuRow(title: kind.title, isActive: isActive) {
            Image(systemName: kind.icon)
                .font(.system(size: 12.5, weight: .medium))
        } trailing: {
            if isActive && kind != .custom {
                // First click ↓ (A→Z, newest first); second click ↑ (Z→A, oldest first).
                Image(systemName: isReversed ? "arrow.up" : "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .contentTransition(.symbolEffect(.replace))
            }
        } action: { action() }
    }
}

/// One row in a toolbar menu: icon, title, and an optional mark on the right.
private struct ToolbarMenuRow<Icon: View, Trailing: View>: View {
    let title: String
    let isActive: Bool
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let trailing: () -> Trailing
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                icon()
                    .frame(width: 18)
                    .foregroundStyle(isActive ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Text(title)
                    .font(StudioTheme.ui(12.5, weight: isActive ? .medium : .regular))
                    .foregroundStyle(isActive ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// The Layout icon, drawn as four outlined tiles so it can morph from one layout to the next.
/// Masonry: three plain columns. Justified: three plain rows (the owner's pick, so the direction reads at a
/// glance). Mosaic: big, wide and tall, interlocking. Uniform: 2×2 squares.
struct LayoutGlyph: View {
    let mode: GridViewMode

    private var tiles: [CGRect] {
        switch mode {
        case .masonry:
            // Three columns; the right one is drawn twice so there are always four tiles to morph.
            return [CGRect(x: 0, y: 0, width: 4.4, height: 14), CGRect(x: 5.8, y: 0, width: 4.4, height: 14),
                    CGRect(x: 11.6, y: 0, width: 4.4, height: 14), CGRect(x: 11.6, y: 0, width: 4.4, height: 14)]
        case .mosaic:
            // The wide tile is drawn twice, so Uniform's two bottom squares merge into it.
            return [CGRect(x: 0, y: 0, width: 9.2, height: 8.6), CGRect(x: 0, y: 10, width: 9.2, height: 4),
                    CGRect(x: 0, y: 10, width: 9.2, height: 4), CGRect(x: 10.6, y: 0, width: 4, height: 14)]
        case .justified:
            // Three rows; the bottom one is drawn twice.
            return [CGRect(x: 0, y: 0, width: 16, height: 3.73), CGRect(x: 0, y: 5.13, width: 16, height: 3.73),
                    CGRect(x: 0, y: 10.27, width: 16, height: 3.73), CGRect(x: 0, y: 10.27, width: 16, height: 3.73)]
        case .uniform:
            return [CGRect(x: 0, y: 0, width: 6.6, height: 6.3), CGRect(x: 0, y: 7.7, width: 6.6, height: 6.3),
                    CGRect(x: 8, y: 0, width: 6.6, height: 6.3), CGRect(x: 8, y: 7.7, width: 6.6, height: 6.3)]
        }
    }

    /// Uniform and Mosaic are 14.6 wide; centre them in the 16-wide box the lanes use.
    private var inset: CGFloat { mode == .masonry || mode == .justified ? 0 : 0.7 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(0..<4, id: \.self) { i in
                let t = tiles[i]
                RoundedRectangle(cornerRadius: 1.6)
                    .strokeBorder(lineWidth: 1.25)
                    .frame(width: t.width, height: t.height)
                    .offset(x: t.minX + inset, y: t.minY)
            }
        }
        .frame(width: 16, height: 14, alignment: .topLeading)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: mode)
    }
}
