import SwiftUI

struct MainWindowView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Core 3-Pane Layout
            HStack(spacing: 0) {
                if library.isSidebarVisible {
                    SidebarView(library: library, downloads: downloads)
                        .overlay(alignment: .trailing) {
                            PaneResizeHandle(
                                edge: .trailing,
                                width: $library.sidebarWidth,
                                minWidth: 190,
                                maxWidth: 380,
                                defaultWidth: 240
                            ) {
                                library.persistPaneWidths()
                            }
                        }
                        .transition(.move(edge: .leading))
                }

                if library.selection == .downloads {
                    DownloadCenterView(downloads: downloads, library: library)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        topToolbar
                            .zIndex(5)
                        AssetGridContainer(library: library)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if library.isInspectorVisible {
                        InspectorView(library: library)
                            .overlay(alignment: .leading) {
                                PaneResizeHandle(
                                    edge: .leading,
                                    width: $library.inspectorWidth,
                                    minWidth: 240,
                                    maxWidth: 440,
                                    defaultWidth: 296
                                ) {
                                    library.persistPaneWidths()
                                }
                            }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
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
                .padding(.leading, 82)
                .frame(height: 48)
                .ignoresSafeArea(.container, edges: .top)
                .zIndex(10)
            }

            // Full-Window Lightbox Darkroom Focus Mode
            if let activeLightbox = library.lightboxAsset {
                LightboxView(asset: activeLightbox, library: library)
                    .transition(.opacity)
                    .zIndex(20)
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
        .animation(.easeOut(duration: 0.15), value: library.lightboxAssetID != nil)
        .animation(.spring(response: 0.28, dampingFraction: 0.84), value: library.activeToast)
        .preferredColorScheme(.dark)
        .background(WindowChromeConfigurator(topBarHeight: 48))
        .background(KeyboardNavigationMonitor(library: library))
        .background {
            Group {
                Button("") { library.requestSearchFocus() }
                    .keyboardShortcut("f", modifiers: .control)
                Button("") { library.requestSearchFocus() }
                    .keyboardShortcut("k", modifiers: .command)
            }
            .hidden()
        }
        .onAppear {
            let store = library
            downloads.onDownloadCompleted = { [weak store] in
                Task { @MainActor in
                    await store?.refreshAll()
                    store?.showToast("Download saved to library", icon: "arrow.down.circle.fill")
                }
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 12) {
            // Clear traffic lights + pinned sidebar toggle when sidebar is collapsed
            if !library.isSidebarVisible {
                Spacer().frame(width: 102)
            }

            // Breadcrumb + count chip (aligned dead-center with traffic lights)
            HStack(spacing: 7) {
                Text(library.breadcrumbTitle.parent)
                    .font(StudioTheme.ui(13))
                    .foregroundStyle(StudioTheme.textSecondary)
                Text("/")
                    .font(StudioTheme.ui(13))
                    .foregroundStyle(StudioTheme.textMuted)
                Text(library.breadcrumbTitle.current)
                    .font(StudioTheme.ui(13.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)

                Text("\(library.filteredAssets.count)")
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(StudioTheme.bgSurface, in: Capsule())
            }

            Spacer(minLength: 12)

            // Right Controls: Snapping Scale Slider + Layout + Sort + Info Inspector
            HStack(spacing: 8) {
                scaleSlider
                viewModeIconButton
                sortMenuButton

                Button {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                    library.isInspectorVisible.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13.5))
                        .foregroundStyle(library.isInspectorVisible ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 30, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(library.isInspectorVisible ? StudioTheme.bgChip : StudioTheme.bgSurface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                )
                        )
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
        Slider(value: $library.gridSizeStep, in: 1...7, step: 1)
            .controlSize(.mini)
            .tint(StudioTheme.textSecondary)
            .frame(width: 88)
            .help("Thumbnail Size · \(library.gridColumnCount) columns (⌘- / ⌘=)")
    }

    private var sortMenuButton: some View {
        Menu {
            ForEach(AssetSortOrder.allCases) { option in
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.88)) {
                        library.sortOrder = option
                    }
                } label: {
                    HStack {
                        Text(option.menuLabel)
                        if library.sortOrder == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(library.sortOrder == .dateNewest ? StudioTheme.textSecondary : StudioTheme.textPrimary)
                .frame(width: 30, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .studioTooltip(
            "Sort · \(library.sortOrder.shortLabel)",
            shortcut: "Click",
            alignment: .trailing
        )
    }

    private var viewModeIconButton: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                library.viewMode = library.viewMode == .masonry ? .uniform : .masonry
            }
        } label: {
            Image(systemName: library.viewMode == .masonry ? "rectangle.3.group" : "square.grid.2x2")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 30, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .studioTooltip(
            library.viewMode == .masonry ? "Uniform Layout" : "Masonry Layout",
            shortcut: "⌘⇧G",
            alignment: .trailing
        )
    }
}

private struct PaneResizeHandle: View {
    enum Edge { case leading, trailing }

    let edge: Edge
    @Binding var width: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let defaultWidth: CGFloat
    let onEnd: () -> Void

    @ViewState private var isHovering: Bool = false
    @ViewState private var dragStartWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(isHovering || dragStartWidth != nil ? StudioTheme.borderStrong : Color.clear)
            .frame(width: isHovering || dragStartWidth != nil ? 2 : 1)
            .frame(width: 6, alignment: edge == .trailing ? .trailing : .leading)
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartWidth == nil {
                            dragStartWidth = width
                        }
                        let base = dragStartWidth ?? width
                        let delta = edge == .trailing ? value.translation.width : -value.translation.width
                        width = min(max(base + delta, minWidth), maxWidth)
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        onEnd()
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.16)) {
                    width = defaultWidth
                }
                onEnd()
            }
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
        context.coordinator.startMonitoring()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.library = library
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var library: LibraryStore
        private var keyMonitor: Any?
        private var mouseMonitor: Any?

        init(library: LibraryStore) {
            self.library = library
        }

        func startMonitoring() {
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    let consumed = MainActor.assumeIsolated {
                        self?.handleKeyDown(event) ?? false
                    }
                    return consumed ? nil : event
                }
            }
            if mouseMonitor == nil {
                mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                    MainActor.assumeIsolated {
                        guard let self,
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
            // Never hijack keystrokes while typing in Search or Download Center text fields
            if NSApp.keyWindow?.firstResponder is NSTextView {
                return false
            }
            guard library.selection != .downloads else { return false }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isInLightbox = library.lightboxAssetID != nil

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

            // Space — Quick Look toggle (open Lightbox from grid, close from Lightbox for non-video)
            if event.keyCode == 49 {
                if isInLightbox {
                    if library.lightboxAsset?.mediaType != .video {
                        library.lightboxAssetID = nil
                        return true
                    }
                    return false
                } else {
                    if let selected = library.selectedAsset {
                        library.lightboxAssetID = selected.id
                    } else if let first = library.filteredAssets.first {
                        library.selectedAssetID = first.id
                        library.lightboxAssetID = first.id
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
                if let selected = library.selectedAsset {
                    library.lightboxAssetID = selected.id
                } else if let first = library.filteredAssets.first {
                    library.selectedAssetID = first.id
                    library.lightboxAssetID = first.id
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
