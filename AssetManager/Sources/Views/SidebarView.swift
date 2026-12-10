import SwiftUI

struct SidebarView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager
    @FocusState private var isSearchFocused: Bool

    @ViewState private var isSearchActive: Bool = false
    @ViewState private var isLibraryExpanded: Bool = true
    @ViewState private var isSourcesExpanded: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Clear the 48pt top chrome (traffic lights + pinned sidebar toggle icon)
            Spacer().frame(height: 48)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    // SEARCH TAB (above Library)
                    searchRow

                    // LIBRARY (collapsible with icon)
                    VStack(alignment: .leading, spacing: 2) {
                        collapsibleSectionHeader(
                            title: "LIBRARY",
                            icon: "square.stack",
                            isExpanded: $isLibraryExpanded
                        )

                        if isLibraryExpanded {
                            sidebarRow(
                                title: "All Assets",
                                icon: "square.grid.2x2",
                                count: library.allAssets.count,
                                isSelected: library.selection == .allAssets
                            ) {
                                library.selection = .allAssets
                            }
                            sidebarRow(
                                title: "Recent",
                                icon: "clock",
                                count: nil,
                                isSelected: library.selection == .recent
                            ) {
                                library.selection = .recent
                            }
                            sidebarRow(
                                title: "Favorites",
                                icon: "star",
                                count: library.favoritePaths.count,
                                isSelected: library.selection == .favorites
                            ) {
                                library.selection = .favorites
                            }
                        }
                    }

                    // SOURCES (collapsible with icon + add folder button)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            collapsibleSectionHeader(
                                title: "SOURCES",
                                icon: "externaldrive",
                                isExpanded: $isSourcesExpanded
                            )
                            Spacer(minLength: 4)
                            Button {
                                library.addStorageRootViaPanel()
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(StudioTheme.textSecondary)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Add Local Folder or ZimaOS SMB Share")
                        }
                        .padding(.trailing, 4)

                        if isSourcesExpanded {
                            if library.devices.isEmpty {
                                Button {
                                    library.addStorageRootViaPanel()
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "folder.badge.plus")
                                        Text("Add Local or SMB Folder")
                                    }
                                    .font(StudioTheme.ui(12))
                                    .foregroundStyle(StudioTheme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                }
                                .buttonStyle(.plain)
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(library.devices) { device in
                                        deviceTreeSection(device)
                                    }
                                }
                            }
                        }
                    }

                    // ATELIER ROADMAP HOOK
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ATELIER · SOON")
                            .font(StudioTheme.eyebrow(10))
                            .tracking(0.9)
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 2)
                        Text("Smart Tags & Atelier Bridge")
                            .font(StudioTheme.ui(11.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }

            Spacer(minLength: 8)

            // Bottom-Pinned Download Status Pill (opens Full-Page Download Center)
            DownloadStatusPill(
                downloads: downloads,
                isActive: library.selection == .downloads
            ) {
                library.selection = .downloads
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .frame(width: library.sidebarWidth)
        .background(StudioTheme.bgSidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(width: 1)
        }
        .onAppear {
            if library.pendingSearchFocus {
                library.pendingSearchFocus = false
                activateSearch()
            }
        }
        .onChange(of: library.focusSearchTrigger) { _, _ in
            if library.pendingSearchFocus {
                library.pendingSearchFocus = false
                activateSearch()
            }
        }
    }

    private func activateSearch() {
        if library.selection == .downloads {
            library.selection = .allAssets
        }
        isSearchActive = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            isSearchFocused = true
        }
    }

    private func deactivateSearch() {
        isSearchFocused = false
        isSearchActive = false
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    // MARK: - Sidebar Search Tab

    private var searchRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(isSearchActive || !library.searchQuery.isEmpty ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: 16, alignment: .center)

            if isSearchActive {
                TextField("Search", text: $library.searchQuery)
                    .textFieldStyle(.plain)
                    .font(StudioTheme.ui(12.5))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .focused($isSearchFocused)
                    .onChange(of: library.searchQuery) { _, newValue in
                        if !newValue.isEmpty && library.selection == .downloads {
                            library.selection = .allAssets
                        }
                    }
                    .onChange(of: isSearchFocused) { _, focused in
                        if !focused {
                            isSearchActive = false
                        }
                    }
                    .onExitCommand {
                        deactivateSearch()
                    }
                    .onSubmit {
                        deactivateSearch()
                    }
            } else {
                Text(library.searchQuery.isEmpty ? "Search" : library.searchQuery)
                    .font(StudioTheme.ui(12.5))
                    .foregroundStyle(library.searchQuery.isEmpty ? StudioTheme.textSecondary : StudioTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            if !library.searchQuery.isEmpty {
                Button {
                    library.searchQuery = ""
                    deactivateSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(StudioTheme.textMuted)
                }
                .buttonStyle(.plain)
            } else if !isSearchActive {
                Text("⌘F")
                    .font(StudioTheme.mono(9.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textMuted)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSearchActive ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(isSearchActive ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                )
        )
        .background(
            OutsideClickMonitor(isActive: isSearchActive) {
                deactivateSearch()
            }
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if !isSearchActive {
                activateSearch()
            }
        }
    }

    // MARK: - Collapsible Section Header

    private func collapsibleSectionHeader(title: String, icon: String, isExpanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                isExpanded.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textMuted)
                    .frame(width: 14, alignment: .center)

                Text(title)
                    .font(StudioTheme.eyebrow(10))
                    .tracking(0.9)
                    .foregroundStyle(StudioTheme.textMuted)

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(StudioTheme.textMuted.opacity(0.75))
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Device & Nested Folder Tree

    private struct VisibleFolderRow: Identifiable {
        let id: String
        let folder: FolderNode
        let depth: Int
    }

    private func visibleFolders(from nodes: [FolderNode], depth: Int) -> [VisibleFolderRow] {
        var rows: [VisibleFolderRow] = []
        for node in nodes {
            rows.append(VisibleFolderRow(id: node.id, folder: node, depth: depth))
            if !node.children.isEmpty && library.isFolderExpanded(node.url.path) {
                rows.append(contentsOf: visibleFolders(from: node.children, depth: depth + 1))
            }
        }
        return rows
    }

    private func deviceTreeSection(_ device: StorageDevice) -> some View {
        let isExpanded = library.isDeviceExpanded(device.id)
        let statusColor: Color? = device.kind == .local
            ? nil
            : (device.allOnline ? StudioTheme.accentOnline : StudioTheme.accentOffline)

        return VStack(alignment: .leading, spacing: 1) {
            SidebarTreeRow(
                title: device.name,
                icon: device.kind.systemImage,
                count: library.assetCount(forDevice: device.id),
                isSelected: library.selection == .device(device.id),
                isProminent: true,
                indent: 0,
                hasChildren: !device.roots.isEmpty,
                isExpanded: isExpanded,
                statusColor: statusColor,
                onToggleExpand: {
                    withAnimation(.easeOut(duration: 0.15)) {
                        library.toggleDeviceExpanded(device.id)
                    }
                },
                onSelect: {
                    library.selection = .device(device.id)
                }
            )
            .contextMenu {
                Button("Rename Device…") {
                    library.renamingDevice = device
                }
                Button("Refresh Device") {
                    Task { await library.refresh(roots: device.roots) }
                }
                Divider()
                Button("Add Folder…") {
                    library.addStorageRootViaPanel()
                }
            }

            if isExpanded {
                ForEach(device.roots) { root in
                    let subfolders = library.subfoldersByRoot[root.id] ?? []
                    let rootExpanded = library.isFolderExpanded(root.path)

                    SidebarTreeRow(
                        title: library.displayName(for: root),
                        icon: "folder",
                        count: library.assetCount(for: root.id),
                        isSelected: library.selection == .root(root.id),
                        isProminent: false,
                        indent: 12,
                        hasChildren: !subfolders.isEmpty,
                        isExpanded: rootExpanded,
                        statusColor: (root.kind != .local && !root.isAccessible) ? StudioTheme.accentOffline : nil,
                        onToggleExpand: {
                            withAnimation(.easeOut(duration: 0.15)) {
                                library.toggleFolderExpanded(root.path)
                            }
                        },
                        onSelect: {
                            library.selection = .root(root.id)
                        }
                    )
                    .contextMenu {
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.open(root.url)
                        }
                        Button("Refresh Folder") {
                            Task { await library.refresh(roots: [root]) }
                        }
                        Divider()
                        Button("Remove from Sidebar", role: .destructive) {
                            library.removeStorageRoot(root)
                        }
                    }

                    if rootExpanded && !subfolders.isEmpty {
                        ForEach(visibleFolders(from: subfolders, depth: 2)) { row in
                            let folder = row.folder
                            let folderHasChildren = !folder.children.isEmpty
                            let folderExpanded = library.isFolderExpanded(folder.url.path)

                            SidebarTreeRow(
                                title: folder.name,
                                icon: "folder",
                                count: library.assetCount(forFolder: folder.url, fallback: folder.itemCount),
                                isSelected: library.selection == .folder(folder.url, rootID: root.id),
                                isProminent: false,
                                indent: CGFloat(min(row.depth, 6)) * 12,
                                hasChildren: folderHasChildren,
                                isExpanded: folderExpanded,
                                statusColor: nil,
                                onToggleExpand: {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        library.toggleFolderExpanded(folder.url.path)
                                    }
                                },
                                onSelect: {
                                    library.selection = .folder(folder.url, rootID: root.id)
                                }
                            )
                            .contextMenu {
                                Button("Reveal in Finder") {
                                    NSWorkspace.shared.open(folder.url)
                                }
                                Button("Refresh Folder") {
                                    Task { await library.refresh(roots: [root]) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func sidebarRow(
        title: String,
        icon: String,
        count: Int?,
        isSelected: Bool,
        indent: CGFloat = 0,
        statusColor: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(StudioTheme.ui(12.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .lineLimit(1)

                if let statusColor {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                }

                Spacer(minLength: 4)

                if let count, count > 0 {
                    Text("\(count)")
                        .font(StudioTheme.mono(10.5))
                        .foregroundStyle(StudioTheme.textMuted)
                }
            }
            .padding(.vertical, 6)
            .padding(.leading, 8 + indent)
            .padding(.trailing, 8)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isSelected ? StudioTheme.bgSurfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SidebarTreeRow: View {
    let title: String
    let icon: String
    let count: Int
    let isSelected: Bool
    let isProminent: Bool
    let indent: CGFloat
    let hasChildren: Bool
    let isExpanded: Bool
    let statusColor: Color?
    let onToggleExpand: () -> Void
    let onSelect: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        HStack(spacing: 0) {
            if indent > 0 {
                Spacer().frame(width: indent)
            }

            if hasChildren {
                Button(action: onToggleExpand) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isHovered || isSelected ? StudioTheme.textSecondary : StudioTheme.textMuted)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 16, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Color.clear
                    .frame(width: 16, height: 26)
            }

            Button(action: onSelect) {
                HStack(spacing: 7) {
                    Image(systemName: icon)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 16, alignment: .center)

                    Text(title)
                        .font(StudioTheme.ui(12.5, weight: (isSelected || isProminent) ? .medium : .regular))
                        .foregroundStyle(isSelected ? StudioTheme.textPrimary : (isProminent ? StudioTheme.textPrimary.opacity(0.88) : StudioTheme.textSecondary))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let statusColor {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                    }

                    Spacer(minLength: 4)

                    if count > 0 {
                        Text("\(count)")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                }
                .padding(.vertical, 5)
                .padding(.leading, 2)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 4)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(
                    isSelected
                        ? StudioTheme.bgSurfaceHover
                        : (isHovered ? StudioTheme.bgSurfaceHover.opacity(0.45) : Color.clear)
                )
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

struct OutsideClickMonitor: NSViewRepresentable {
    let isActive: Bool
    let onOutsideClick: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOutsideClick: onOutsideClick)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.updateMonitoring(isActive: isActive)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.view = nsView
        context.coordinator.onOutsideClick = onOutsideClick
        context.coordinator.updateMonitoring(isActive: isActive)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        weak var view: NSView?
        var onOutsideClick: () -> Void
        private var monitor: Any?

        init(onOutsideClick: @escaping () -> Void) {
            self.onOutsideClick = onOutsideClick
        }

        func updateMonitoring(isActive: Bool) {
            if isActive {
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self,
                          let view = self.view,
                          let eventWindow = event.window,
                          eventWindow == view.window else {
                        return
                    }
                    let localPoint = view.convert(event.locationInWindow, from: nil)
                    if !view.bounds.contains(localPoint) {
                        self.onOutsideClick()
                    }
                }
                return event
            }
        }

        func stopMonitoring() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

struct DownloadStatusPill: View {
    @Bindable var downloads: DownloadManager
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(downloads.activeJobCount > 0 ? StudioTheme.accentDownload : StudioTheme.textSecondary)

                    Text(downloads.activeJobCount > 0
                         ? "\(downloads.activeJobCount) Downloading"
                         : "Downloads")
                        .font(StudioTheme.ui(12, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)

                    Spacer()

                    if downloads.activeJobCount > 0 {
                        Text(downloads.overallProgress > 0
                             ? "\(Int(downloads.overallProgress * 100))%"
                             : "Active")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textSecondary)
                    } else {
                        Text("⌘D")
                            .font(StudioTheme.mono(10))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                }

                if downloads.activeJobCount > 0 {
                    if downloads.overallProgress > 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(StudioTheme.bgChip)
                                    .frame(height: 3)
                                Capsule()
                                    .fill(StudioTheme.accentDownload)
                                    .frame(width: max(10, geo.size.width * downloads.overallProgress), height: 3)
                            }
                        }
                        .frame(height: 3)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.mini)
                            .tint(StudioTheme.accentDownload)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isActive ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isActive ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
}
