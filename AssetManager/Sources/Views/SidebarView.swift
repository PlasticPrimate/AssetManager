import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager

    @ViewState private var sidebarScrollPosition = ScrollPosition()
    @ViewState private var didRestoreSidebarScroll: Bool = false

    private var libraryExpandedBinding: Binding<Bool> {
        Binding(
            get: { library.isSidebarLibraryExpanded },
            set: { newValue in
                library.isSidebarLibraryExpanded = newValue
                library.persistSidebarExpansion()
            }
        )
    }

    private var sourcesExpandedBinding: Binding<Bool> {
        Binding(
            get: { library.isSidebarSourcesExpanded },
            set: { newValue in
                library.isSidebarSourcesExpanded = newValue
                library.persistSidebarExpansion()
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Clear the 48pt top chrome (traffic lights + pinned sidebar toggle icon)
            Spacer().frame(height: 48)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    // SEARCH TAB (observation-isolated + debounced so typing never rebuilds the sidebar tree)
                    SidebarSearchBar(library: library)

                    // LIBRARY (collapsible with icon + new folder button)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            collapsibleSectionHeader(
                                title: "LIBRARY",
                                icon: "square.stack",
                                isExpanded: libraryExpandedBinding
                            )
                            Spacer(minLength: 4)
                            SidebarHeaderAddButton(help: "New Library Folder (⌘⇧N)") {
                                library.libraryFolderEditor = LibraryFolderEditorRequest(
                                    mode: .create(parentID: nil, initialAssetPath: nil)
                                )
                            }
                        }
                        .padding(.trailing, 4)
                        .contextMenu {
                            Button("New Folder…") {
                                library.libraryFolderEditor = LibraryFolderEditorRequest(
                                    mode: .create(parentID: nil, initialAssetPath: nil)
                                )
                            }
                            let hidden = library.hiddenBuiltInKinds
                            if !hidden.isEmpty {
                                Divider()
                                ForEach(hidden, id: \.self) { kind in
                                    Button("Show \(library.builtInTitle(for: kind))") {
                                        library.setBuiltIn(kind, hidden: false)
                                    }
                                }
                            }
                            if library.hasCustomLibraryBuiltIns {
                                Divider()
                                Button("Reset Built-in Items") {
                                    library.resetBuiltInLibraryItems()
                                }
                            }
                        }

                        if library.isSidebarLibraryExpanded {
                            let rows = visibleLibraryRows()
                            let showChevronSlot = library.hasAnyNestedLibraryFolders
                            VStack(alignment: .leading, spacing: 1) {
                                ForEach(rows) { row in
                                    LibrarySidebarRowView(
                                        row: row,
                                        showChevronSlot: showChevronSlot,
                                        library: library
                                    )
                                }
                            }
                        }
                    }

                    // SOURCES (collapsible with icon + add folder button)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            collapsibleSectionHeader(
                                title: "SOURCES",
                                icon: "externaldrive",
                                isExpanded: sourcesExpandedBinding
                            )
                            Spacer(minLength: 4)
                            SidebarHeaderAddButton(help: "Add Local Folder or ZimaOS SMB Share") {
                                library.addStorageRootViaPanel()
                            }
                        }
                        .padding(.trailing, 4)

                        if library.isSidebarSourcesExpanded {
                            if library.devices.isEmpty {
                                SidebarAddFolderButton {
                                    library.addStorageRootViaPanel()
                                }
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(library.devices) { device in
                                        deviceTreeSection(device)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
            .scrollPosition($sidebarScrollPosition)
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y
            } action: { _, newOffset in
                if didRestoreSidebarScroll {
                    library.sidebarScrollOffsetY = max(0, newOffset)
                }
            }
            .onAppear {
                let targetY = library.sidebarScrollOffsetY
                if targetY > 1 {
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        sidebarScrollPosition.scrollTo(y: targetY)
                    }
                    DispatchQueue.main.async {
                        var t2 = Transaction()
                        t2.disablesAnimations = true
                        withTransaction(t2) {
                            sidebarScrollPosition.scrollTo(y: targetY)
                        }
                        didRestoreSidebarScroll = true
                    }
                } else {
                    didRestoreSidebarScroll = true
                }
            }

            Spacer(minLength: 8)

            // Bottom-left bare icons (Trash, Downloads, Settings), 45pt centre to centre
            HStack(spacing: SidebarFooterIcon.spacing) {
                SidebarTrashButton(library: library)

                SidebarDownloadsButton(library: library, downloads: downloads)

                SidebarSettingsButton(library: library)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity)
        .background(StudioTheme.bgSidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(width: 1)
        }
    }

    // MARK: - Collapsible Section Header

    private func collapsibleSectionHeader(title: String, icon: String, isExpanded: Binding<Bool>) -> some View {
        SidebarSectionHeaderButton(title: title, icon: icon, isExpanded: isExpanded)
    }

    // MARK: - Library Virtual Folders & Built-in Items

    fileprivate struct VisibleLibraryRow: Identifiable {
        enum Kind {
            case builtIn(BuiltInLibraryKind)
            case folder(LibraryFolder)
        }
        let id: String
        let kind: Kind
        let depth: Int
        let hasChildren: Bool
    }

    private func visibleLibraryRows() -> [VisibleLibraryRow] {
        var rows: [VisibleLibraryRow] = []
        var visited = Set<UUID>()

        func appendFolder(_ folder: LibraryFolder, depth: Int) {
            guard visited.insert(folder.id).inserted else { return }
            let children = library.childLibraryFolders(of: folder.id)
            rows.append(VisibleLibraryRow(
                id: LibrarySidebarItemID.folder(folder.id).persistenceKey,
                kind: .folder(folder),
                depth: depth,
                hasChildren: !children.isEmpty
            ))
            if !children.isEmpty && library.isLibraryFolderExpanded(folder.id) {
                for child in children {
                    appendFolder(child, depth: depth + 1)
                }
            }
        }

        for item in library.topLevelLibraryItems {
            switch item {
            case .builtIn(let kind):
                rows.append(VisibleLibraryRow(
                    id: item.persistenceKey,
                    kind: .builtIn(kind),
                    depth: 0,
                    hasChildren: false
                ))
            case .folder(let id):
                if let folder = library.libraryFolder(withID: id) {
                    appendFolder(folder, depth: 0)
                }
            }
        }
        return rows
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
                library: library,
                selectionTarget: .device(device.id),
                title: device.name,
                icon: device.kind.systemImage,
                count: library.assetCount(forDevice: device.id),
                isProminent: true,
                indent: 0,
                hasChildren: !device.roots.isEmpty,
                isExpanded: isExpanded,
                statusColor: statusColor,
                onToggleExpand: {
                    withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                        library.toggleDeviceExpanded(device.id)
                    }
                }
            )
            .contextMenu {
                if let openNew = library.openInNewWindow {
                    Button("Open in New Window") {
                        openNew(WindowLaunchRequest(selection: .device(device.id)))
                    }
                    Divider()
                }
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
                        library: library,
                        selectionTarget: .root(root.id),
                        title: library.displayName(for: root),
                        icon: "folder",
                        count: library.assetCount(for: root.id),
                        isProminent: false,
                        indent: 12,
                        hasChildren: !subfolders.isEmpty,
                        isExpanded: rootExpanded,
                        statusColor: !library.isRootAccessible(root) ? StudioTheme.accentOffline : nil,
                        onToggleExpand: {
                            withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                                library.toggleFolderExpanded(root.path)
                            }
                        }
                    )
                    .contextMenu {
                        if let openNew = library.openInNewWindow {
                            Button("Open in New Window") {
                                openNew(WindowLaunchRequest(selection: .root(root.id)))
                            }
                            Divider()
                        }
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.open(root.url)
                        }
                        Button("Refresh Folder") {
                            Task { await library.refresh(roots: [root]) }
                        }
                        Button("Relocate Folder…") {
                            library.relocateStorageRootViaPanel(root)
                        }
                        Divider()
                        Button("Remove from Sidebar", role: .destructive) {
                            library.removeStorageRoot(root)
                        }
                    }

                    if rootExpanded && !subfolders.isEmpty {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(visibleFolders(from: subfolders, depth: 2)) { row in
                                let folder = row.folder
                                let folderHasChildren = !folder.children.isEmpty
                                let folderExpanded = library.isFolderExpanded(folder.url.path)

                                SidebarTreeRow(
                                    library: library,
                                    selectionTarget: .folder(folder.url, rootID: root.id),
                                    title: folder.name,
                                    icon: "folder",
                                    count: library.assetCount(forFolder: folder.url, fallback: folder.itemCount),
                                    isProminent: false,
                                    indent: CGFloat(min(row.depth, 6)) * 12,
                                    hasChildren: folderHasChildren,
                                    isExpanded: folderExpanded,
                                    statusColor: nil,
                                    onToggleExpand: {
                                        withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                                            library.toggleFolderExpanded(folder.url.path)
                                        }
                                    }
                                )
                                .contextMenu {
                                    if let openNew = library.openInNewWindow {
                                        Button("Open in New Window") {
                                            openNew(WindowLaunchRequest(selection: .folder(folder.url, rootID: root.id)))
                                        }
                                        Divider()
                                    }
                                    Button("Reveal in Finder") {
                                        NSWorkspace.shared.open(folder.url)
                                    }
                                    Button("Refresh Folder") {
                                        Task { await library.refresh(folderPath: folder.url.path, in: root) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct SidebarTreeRow: View {
    let library: LibraryStore
    let selectionTarget: SidebarSelection
    let title: String
    let icon: String
    let count: Int
    let isProminent: Bool
    let indent: CGFloat
    let hasChildren: Bool
    let isExpanded: Bool
    let statusColor: Color?
    let onToggleExpand: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let isSelected = library.selection == selectionTarget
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
                .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
            } else {
                Color.clear
                    .frame(width: 16, height: 26)
            }

            Button {
                if NSEvent.modifierFlags.contains(.command), let openNew = library.openInNewWindow {
                    openNew(WindowLaunchRequest(selection: selectionTarget))
                } else {
                    library.selection = selectionTarget
                }
            } label: {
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
                            .fixedSize()
                    }

                    Spacer(minLength: 4)

                    if count > 0 {
                        Text(count.formatted())
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }
                .padding(.vertical, 5)
                .padding(.leading, 2)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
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

private struct LibrarySidebarRowView: View {
    let row: SidebarView.VisibleLibraryRow
    let showChevronSlot: Bool
    @Bindable var library: LibraryStore

    @ViewState private var isHovered: Bool = false
    @ViewState private var dropPlacement: LibraryStore.LibraryDropPlacement? = nil
    @ViewState private var springLoadTask: Task<Void, Never>? = nil
    @ViewState private var receiptHighlightOpacity: Double = 0
    @ViewState private var receiptIconScale: CGFloat = 1.0
    @ViewState private var receiptCountFlashed: Bool = false
    @ViewState private var receiptTask: Task<Void, Never>? = nil

    private var title: String {
        switch row.kind {
        case .builtIn(let kind): return library.builtInTitle(for: kind)
        case .folder(let folder): return folder.name
        }
    }

    private var icon: String {
        switch row.kind {
        case .builtIn(let kind): return kind.systemImage
        case .folder: return "folder"
        }
    }

    private var count: Int? {
        switch row.kind {
        case .builtIn(.allAssets): return library.activeAssetsCount
        case .builtIn(.recent): return nil
        case .builtIn(.favorites): return library.liveFavoriteCount
        case .folder(let folder): return library.assetCount(forLibraryFolder: folder.id)
        }
    }

    private var isSelected: Bool {
        switch row.kind {
        case .builtIn(let kind): return library.selection == kind.selection
        case .folder(let folder): return library.selection == .libraryFolder(folder.id)
        }
    }

    private var isExpanded: Bool {
        if case .folder(let folder) = row.kind {
            return library.isLibraryFolderExpanded(folder.id)
        }
        return false
    }

    private var acceptsAssetDrop: Bool {
        switch row.kind {
        case .folder: return true
        case .builtIn(.favorites): return true
        case .builtIn: return false
        }
    }

    private var allowsNestDrop: Bool {
        if case .folder = row.kind { return true }
        return false
    }

    private var indent: CGFloat {
        CGFloat(min(row.depth, 6)) * 12
    }

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let isHighlighted = isSelected || dropPlacement == .into || receiptHighlightOpacity > 0.01
        HStack(spacing: 0) {
            if indent > 0 {
                Spacer().frame(width: indent)
            }

            if showChevronSlot {
                if row.hasChildren, case .folder(let folder) = row.kind {
                    Button {
                        withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                            library.toggleLibraryFolderExpanded(folder.id)
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(isHovered || isSelected ? StudioTheme.textSecondary : StudioTheme.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 16, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
                } else {
                    Color.clear
                        .frame(width: 16, height: 26)
                }
            }

            Button {
                let target: SidebarSelection
                switch row.kind {
                case .builtIn(let kind): target = kind.selection
                case .folder(let folder): target = .libraryFolder(folder.id)
                }
                if NSEvent.modifierFlags.contains(.command), let openNew = library.openInNewWindow {
                    openNew(WindowLaunchRequest(selection: target))
                } else {
                    library.selection = target
                }
            } label: {
                HStack(spacing: showChevronSlot ? 7 : 8) {
                    Image(systemName: icon)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(isHighlighted ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .scaleEffect(receiptIconScale)
                        .frame(width: 16, alignment: .center)

                    Text(title)
                        .font(StudioTheme.ui(12.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isHighlighted ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Group {
                        if let count, count > 0 {
                            Text(count.formatted())
                                .font(StudioTheme.mono(10.5))
                                .foregroundStyle(receiptCountFlashed ? StudioTheme.textPrimary : StudioTheme.textMuted)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)
                                .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(count)))
                                .transition(.opacity)
                        }
                    }
                    .animation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.24), value: count ?? 0)
                }
                .padding(.vertical, showChevronSlot ? 5 : 6)
                .padding(.leading, showChevronSlot ? 2 : 8)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
        }
        .padding(.leading, showChevronSlot ? 4 : 0)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(
                        dropPlacement == .into
                            ? StudioTheme.bgChip
                            : (isSelected
                                ? StudioTheme.bgSurfaceHover
                                : (isHovered ? StudioTheme.bgSurfaceHover.opacity(0.45) : Color.clear))
                    )
                if receiptHighlightOpacity > 0.001 {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgChip.opacity(receiptHighlightOpacity))
                }
            }
        )
        .overlay {
            ZStack {
                if dropPlacement == .into {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(StudioTheme.accentFocus.opacity(0.70), lineWidth: 1.5)
                }
                if receiptHighlightOpacity > 0.001 {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(StudioTheme.accentFocus.opacity(0.70 * receiptHighlightOpacity), lineWidth: 1.5)
                }
            }
        }
        .animation(GridMotion.dragHighlight, value: dropPlacement)
        .overlay(alignment: .top) {
            if dropPlacement == .before {
                Rectangle()
                    .fill(StudioTheme.accentFocus)
                    .frame(height: 2)
                    .padding(.leading, (showChevronSlot ? 20 : 8) + indent)
                    .padding(.trailing, 6)
            }
        }
        .overlay(alignment: .bottom) {
            if dropPlacement == .after {
                Rectangle()
                    .fill(StudioTheme.accentFocus)
                    .frame(height: 2)
                    .padding(.leading, (showChevronSlot ? 20 : 8) + indent)
                    .padding(.trailing, 6)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .onDisappear {
            springLoadTask?.cancel()
            springLoadTask = nil
            receiptTask?.cancel()
            receiptTask = nil
        }
        .onDrag {
            library.draggingLibraryItemKey = row.id
            let provider = NSItemProvider()
            let payload = Data(row.id.utf8)
            provider.registerDataRepresentation(
                forTypeIdentifier: UTType.librarySidebarItem.identifier,
                visibility: .ownProcess
            ) { completion in
                completion(payload, nil)
                return nil
            }
            return provider
        }
        .onDrop(
            of: [.assetManagerID, .librarySidebarItem],
            delegate: LibraryRowDropDelegate(
                targetKey: row.id,
                targetKind: row.kind,
                hasChildren: row.hasChildren,
                acceptsAssetDrop: acceptsAssetDrop,
                allowsNestDrop: allowsNestDrop,
                library: library,
                dropPlacement: $dropPlacement,
                springLoadTask: $springLoadTask,
                onAssetDropAccepted: { kind in
                    triggerReceipt(kind)
                }
            )
        )
        .contextMenu {
            rowContextMenu
        }
    }

    private func triggerReceipt(_ kind: DropReceiptKind) {
        receiptTask?.cancel()
        receiptTask = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // Seamless handoff from `dropPlacement == .into` to the receipt highlight on the same frame.
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            receiptHighlightOpacity = 1.0
            dropPlacement = nil
            if kind == .added {
                receiptCountFlashed = true
            }
        }

        if kind == .alreadyPresent {
            withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.16)) {
                receiptHighlightOpacity = 0
            }
            return
        }

        receiptTask = Task { @MainActor in
            if reduceMotion {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    receiptHighlightOpacity = 0
                }
                try? await Task.sleep(for: .milliseconds(480))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.24)) {
                    receiptCountFlashed = false
                }
            } else {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.12)) {
                    receiptIconScale = 1.16
                }
                withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.22)) {
                    receiptHighlightOpacity = 0
                }
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.22)) {
                    receiptIconScale = 1.0
                }
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.24)) {
                    receiptCountFlashed = false
                }
            }
        }
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        switch row.kind {
        case .builtIn(let kind):
            if let openNew = library.openInNewWindow {
                Button("Open in New Window") {
                    openNew(WindowLaunchRequest(selection: kind.selection))
                }
                Divider()
            }
            Button("Rename…") {
                library.libraryFolderEditor = LibraryFolderEditorRequest(mode: .renameBuiltIn(kind))
            }
            let itemID = LibrarySidebarItemID.builtIn(kind)
            if library.canNudgeLibraryItem(itemID, direction: -1) {
                Button("Move Up") {
                    withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                        library.nudgeLibraryItem(itemID, direction: -1)
                    }
                }
            }
            if library.canNudgeLibraryItem(itemID, direction: 1) {
                Button("Move Down") {
                    withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                        library.nudgeLibraryItem(itemID, direction: 1)
                    }
                }
            }
            if kind.canHide {
                Divider()
                Button("Hide from Library") {
                    library.setBuiltIn(kind, hidden: true)
                }
            }
            let hidden = library.hiddenBuiltInKinds
            if !hidden.isEmpty || library.hasCustomLibraryBuiltIns {
                Divider()
                if !hidden.isEmpty {
                    Menu("Show Hidden") {
                        ForEach(hidden, id: \.self) { hiddenKind in
                            Button(library.builtInTitle(for: hiddenKind)) {
                                library.setBuiltIn(hiddenKind, hidden: false)
                            }
                        }
                    }
                }
                if library.hasCustomLibraryBuiltIns {
                    Button("Reset Built-in Items") {
                        library.resetBuiltInLibraryItems()
                    }
                }
            }

        case .folder(let folder):
            if let openNew = library.openInNewWindow {
                Button("Open in New Window") {
                    openNew(WindowLaunchRequest(selection: .libraryFolder(folder.id)))
                }
                Divider()
            }
            Button("New Subfolder…") {
                library.libraryFolderEditor = LibraryFolderEditorRequest(
                    mode: .create(parentID: folder.id, initialAssetPath: nil)
                )
            }
            Button("Rename…") {
                library.libraryFolderEditor = LibraryFolderEditorRequest(mode: .renameFolder(folder.id))
            }
            let itemID = LibrarySidebarItemID.folder(folder.id)
            if library.canNudgeLibraryItem(itemID, direction: -1) {
                Button("Move Up") {
                    withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                        library.nudgeLibraryItem(itemID, direction: -1)
                    }
                }
            }
            if library.canNudgeLibraryItem(itemID, direction: 1) {
                Button("Move Down") {
                    withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                        library.nudgeLibraryItem(itemID, direction: 1)
                    }
                }
            }
            if folder.parentID != nil {
                Button("Move to Top Level") {
                    withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                        library.moveLibraryFolderToTopLevel(folder.id)
                    }
                }
            }
            Divider()
            Button("Delete Folder", role: .destructive) {
                library.deleteLibraryFolder(folder.id)
            }
        }
    }
}

@MainActor
private struct LibraryRowDropDelegate: DropDelegate {
    let targetKey: String
    let targetKind: SidebarView.VisibleLibraryRow.Kind
    let hasChildren: Bool
    let acceptsAssetDrop: Bool
    let allowsNestDrop: Bool
    let library: LibraryStore
    @Binding var dropPlacement: LibraryStore.LibraryDropPlacement?
    @Binding var springLoadTask: Task<Void, Never>?
    let onAssetDropAccepted: (DropReceiptKind) -> Void

    private var assetDestination: CrossWindowDropDestination? {
        switch targetKind {
        case .folder(let folder):
            return .libraryFolder(id: folder.id, name: folder.name)
        case .builtIn(.favorites):
            return .favorites(title: library.builtInTitle(for: .favorites))
        case .builtIn:
            return nil
        }
    }

    private func scheduleSpringLoadIfNeeded() {
        guard hasChildren,
              case .folder(let folder) = targetKind,
              !library.isLibraryFolderExpanded(folder.id),
              springLoadTask == nil else { return }
        let folderID = folder.id
        let store = library
        springLoadTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(GridMotion.springLoadDwellMilliseconds))
            guard !Task.isCancelled else { return }
            if !store.isLibraryFolderExpanded(folderID) {
                withAnimation(GridMotion.dragHighlight) {
                    store.toggleLibraryFolderExpanded(folderID)
                }
            }
        }
    }

    private func cancelSpringLoad() {
        springLoadTask?.cancel()
        springLoadTask = nil
    }

    func validateDrop(info: DropInfo) -> Bool {
        if info.hasItemsConforming(to: [.assetManagerID]) {
            guard acceptsAssetDrop, let dest = assetDestination else { return false }
            return library.core.dragCoordinator.resolve(destination: dest, in: library).isAllowed
        }
        if info.hasItemsConforming(to: [.librarySidebarItem]) {
            return library.draggingLibraryItemKey != nil
        }
        return false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if info.hasItemsConforming(to: [.assetManagerID]) {
            guard acceptsAssetDrop, let dest = assetDestination else {
                cancelSpringLoad()
                dropPlacement = nil
                return DropProposal(operation: .forbidden)
            }
            let coordinator = library.core.dragCoordinator
            let action = coordinator.resolve(destination: dest, in: library)
            guard action.isAllowed else {
                cancelSpringLoad()
                dropPlacement = nil
                return DropProposal(operation: .forbidden)
            }
            coordinator.noteHoveredWindow(library.sessionID)
            dropPlacement = .into
            scheduleSpringLoadIfNeeded()
            return DropProposal(operation: action.dropOperation)
        }

        if info.hasItemsConforming(to: [.librarySidebarItem]),
           let draggedKey = library.draggingLibraryItemKey {
            let candidate = placement(for: info.location, draggedKey: draggedKey)
            if let candidate,
               library.canMoveLibrarySidebarItem(key: draggedKey, targetKey: targetKey, placement: candidate) {
                dropPlacement = candidate
                if candidate == .into {
                    scheduleSpringLoadIfNeeded()
                } else {
                    cancelSpringLoad()
                }
                return DropProposal(operation: .move)
            }
            cancelSpringLoad()
            dropPlacement = nil
            return DropProposal(operation: .forbidden)
        }

        cancelSpringLoad()
        dropPlacement = nil
        return DropProposal(operation: .forbidden)
    }

    func dropExited(info: DropInfo) {
        cancelSpringLoad()
        dropPlacement = nil
        library.core.dragCoordinator.clearHoveredWindow(library.sessionID)
    }

    func performDrop(info: DropInfo) -> Bool {
        let currentPlacement = dropPlacement
        cancelSpringLoad()

        if info.hasItemsConforming(to: [.assetManagerID]),
           acceptsAssetDrop,
           let dest = assetDestination {
            let coordinator = library.core.dragCoordinator
            let action = coordinator.resolve(destination: dest, in: library)
            let ghost = coordinator.activeDrag.flatMap {
                SidebarDropReceiptBuilder.buildGhost(for: $0, in: library)
            }
            let ok = coordinator.performDrop(destination: dest, in: library)
            if ok {
                if let ghost {
                    library.drag.playDropAbsorb(ghost)
                }
                if let receiptKind = DropReceiptKind.classify(action) {
                    onAssetDropAccepted(receiptKind)
                } else {
                    dropPlacement = nil
                }
            } else {
                dropPlacement = nil
            }
            return ok
        }

        dropPlacement = nil
        if info.hasItemsConforming(to: [.librarySidebarItem]),
           let draggedKey = library.draggingLibraryItemKey {
            library.draggingLibraryItemKey = nil
            let resolved = currentPlacement ?? placement(for: info.location, draggedKey: draggedKey)
            guard let resolved,
                  library.canMoveLibrarySidebarItem(key: draggedKey, targetKey: targetKey, placement: resolved) else {
                return false
            }
            withAnimation(StudioMotion.easeOut(duration: 0.15)) {
                library.moveLibrarySidebarItem(key: draggedKey, targetKey: targetKey, placement: resolved)
            }
            return true
        }

        return false
    }

    private func placement(for location: CGPoint, draggedKey: String) -> LibraryStore.LibraryDropPlacement? {
        let canNest: Bool
        if allowsNestDrop, case .folder = LibrarySidebarItemID(persistenceKey: draggedKey) {
            canNest = true
        } else {
            canNest = false
        }

        if canNest {
            if location.y < 7 { return .before }
            if location.y > 21 { return .after }
            return .into
        }
        return location.y < 14 ? .before : .after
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

/// Observation-isolated, debounced search bar so typing never rebuilds the entire sidebar folder tree
/// or re-sorts 10k+ assets synchronously on every keystroke.
private struct SidebarSearchBar: View {
    let library: LibraryStore
    @FocusState private var isSearchFocused: Bool
    @ViewState private var isSearchActive: Bool = false
    @ViewState private var draftQuery: String = ""
    @ViewState private var debounceTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(isSearchActive || !draftQuery.isEmpty ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: 16, alignment: .center)

            if isSearchActive {
                TextField("Search", text: $draftQuery)
                    .textFieldStyle(.plain)
                    .font(StudioTheme.ui(12.5))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .focused($isSearchFocused)
                    .onChange(of: draftQuery) { _, newValue in
                        scheduleQueryApply(newValue)
                    }
                    .onChange(of: isSearchFocused) { _, focused in
                        if !focused {
                            flushDraftImmediately()
                            isSearchActive = false
                        }
                    }
                    .onExitCommand {
                        flushDraftImmediately()
                        deactivateSearch()
                    }
                    .onSubmit {
                        flushDraftImmediately()
                        deactivateSearch()
                    }
            } else {
                Text(draftQuery.isEmpty ? "Search" : draftQuery)
                    .font(StudioTheme.ui(12.5))
                    .foregroundStyle(draftQuery.isEmpty ? StudioTheme.textSecondary : StudioTheme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }

            if !draftQuery.isEmpty {
                SidebarSearchClearButton {
                    debounceTask?.cancel()
                    debounceTask = nil
                    draftQuery = ""
                    library.searchQuery = ""
                    deactivateSearch()
                }
            } else if !isSearchActive {
                Text("⌘F")
                    .font(StudioTheme.mono(10, weight: .medium))
                    .foregroundStyle(StudioTheme.textMuted)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(isSearchActive ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(isSearchActive ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                )
        )
        .background(
            OutsideClickMonitor(isActive: isSearchActive) {
                flushDraftImmediately()
                deactivateSearch()
            }
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if !isSearchActive {
                activateSearch()
            }
        }
        .onAppear {
            draftQuery = library.searchQuery
            if library.pendingSearchFocus {
                library.pendingSearchFocus = false
                activateSearch()
            }
        }
        .onChange(of: library.searchQuery) { _, externalValue in
            if externalValue != draftQuery && debounceTask == nil {
                draftQuery = externalValue
            }
        }
        .onChange(of: library.focusSearchTrigger) { _, _ in
            if library.pendingSearchFocus {
                library.pendingSearchFocus = false
                activateSearch()
            }
        }
        .onDisappear {
            debounceTask?.cancel()
            debounceTask = nil
        }
    }

    private func scheduleQueryApply(_ value: String) {
        debounceTask?.cancel()
        debounceTask = nil
        if !value.isEmpty && (library.selection == .downloads || library.selection == .settings) {
            library.selection = .allAssets
        }
        if value.isEmpty {
            if library.searchQuery != "" {
                library.searchQuery = ""
            }
            return
        }
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            debounceTask = nil
            if library.searchQuery != value {
                library.searchQuery = value
            }
        }
    }

    private func flushDraftImmediately() {
        debounceTask?.cancel()
        debounceTask = nil
        if library.searchQuery != draftQuery {
            library.searchQuery = draftQuery
        }
    }

    private func activateSearch() {
        if library.selection == .downloads || library.selection == .settings {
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
        (library.hostWindow ?? NSApp.keyWindow)?.makeFirstResponder(nil)
    }
}

/// Observation-isolated Downloads button so active download progress ticks never rebuild the sidebar tree.
private struct SidebarDownloadsButton: View {
    let library: LibraryStore
    let downloads: DownloadManager
    @ViewState private var isHovered = false

    var body: some View {
        let activeCount = downloads.activeJobCount
        let isActive = library.selection == .downloads
        Button {
            library.selection = .downloads
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "arrow.down.circle")
                    .modifier(SidebarFooterIcon(
                        isActive: isActive,
                        isHovered: isHovered,
                        tint: activeCount > 0 ? StudioTheme.accentDownload : nil
                    ))

                if activeCount > 0 {
                    SidebarFooterIcon.badge(StudioTheme.accentDownload)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Downloads")
        .help(activeCount > 0 ? "Downloads (\(activeCount) active) · ⌘D" : "Downloads (⌘D)")
    }
}

/// Observation-isolated Trash bubble (far left of bottom sidebar) that also accepts drag-and-drop
/// of single or multi-selected grid cards into AssetManager's safe in-app Soft Trash.
private struct SidebarTrashButton: View {
    let library: LibraryStore
    @ViewState private var isDropTargeted = false
    @ViewState private var isHovered = false
    @ViewState private var receiptHighlightOpacity: Double = 0
    @ViewState private var receiptIconScale: CGFloat = 1.0
    @ViewState private var dotScale: CGFloat = 1.0
    @ViewState private var dotOpacity: Double = 1.0
    @ViewState private var receiptTask: Task<Void, Never>? = nil

    var body: some View {
        let count = library.trashedCount
        let isActive = library.selection == .trash
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let targetScale: CGFloat = (isDropTargeted && !reduceMotion) ? 1.03 : 1.0
        Button {
            library.selection = .trash
        } label: {
            ZStack(alignment: .topTrailing) {
                // Always the outline glyph (thin like Downloads/Settings); the dot says it has items.
                Image(systemName: "trash")
                    .modifier(SidebarFooterIcon(
                        isActive: isActive,
                        isHovered: isHovered,
                        glyphSize: 16.5,
                        tint: receiptHighlightOpacity > 0.01 ? StudioTheme.accentError : nil,
                        isDropTargeted: isDropTargeted
                    ))
                    .overlay {
                        if receiptHighlightOpacity > 0.001 {
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .fill(StudioTheme.accentError.opacity(0.16 * receiptHighlightOpacity))
                                .overlay(
                                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                        .stroke(StudioTheme.accentError.opacity(receiptHighlightOpacity), lineWidth: 1.5)
                                )
                                .allowsHitTesting(false)
                        }
                    }
                    .scaleEffect(targetScale * receiptIconScale)
                    .animation(GridMotion.dragHighlight, value: isDropTargeted)

                if count > 0 {
                    SidebarFooterIcon.badge(StudioTheme.textSecondary)
                        .scaleEffect(dotScale)
                        .opacity(dotOpacity)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onDisappear {
            receiptTask?.cancel()
            receiptTask = nil
        }
        .accessibilityLabel("Trash")
        .help(count > 0 ? "Trash (\(count) \(count == 1 ? "item" : "items"))" : "Trash")
        .onDrop(
            of: [.assetManagerID],
            delegate: SidebarTrashDropDelegate(
                library: library,
                isDropTargeted: $isDropTargeted,
                onTrashDropAccepted: { wasEmpty in
                    triggerTrashReceipt(wasEmpty: wasEmpty)
                }
            )
        )
    }

    private func triggerTrashReceipt(wasEmpty: Bool) {
        receiptTask?.cancel()
        receiptTask = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            receiptHighlightOpacity = 1.0
            isDropTargeted = false
            if wasEmpty {
                dotOpacity = 0
                dotScale = reduceMotion ? 1.0 : 0.6
            }
        }

        receiptTask = Task { @MainActor in
            if reduceMotion {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    receiptHighlightOpacity = 0
                }
                if wasEmpty {
                    withAnimation(.easeOut(duration: 0.12)) {
                        dotOpacity = 1.0
                    }
                }
            } else {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.12)) {
                    receiptIconScale = 1.12
                }
                withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.22)) {
                    receiptHighlightOpacity = 0
                }
                if wasEmpty {
                    try? await Task.sleep(for: .milliseconds(40))
                    guard !Task.isCancelled else { return }
                    withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) {
                        dotOpacity = 1.0
                        dotScale = 1.0
                    }
                    try? await Task.sleep(for: .milliseconds(80))
                } else {
                    try? await Task.sleep(for: .milliseconds(120))
                }
                guard !Task.isCancelled else { return }
                withAnimation(.timingCurve(0.16, 1, 0.3, 1, duration: 0.22)) {
                    receiptIconScale = 1.0
                }
            }
        }
    }
}

@MainActor
private struct SidebarTrashDropDelegate: DropDelegate {
    let library: LibraryStore
    @Binding var isDropTargeted: Bool
    let onTrashDropAccepted: (Bool) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.assetManagerID]) else { return false }
        return library.core.dragCoordinator.resolve(destination: .trash, in: library).isAllowed
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard info.hasItemsConforming(to: [.assetManagerID]) else {
            isDropTargeted = false
            return DropProposal(operation: .forbidden)
        }
        let coordinator = library.core.dragCoordinator
        let action = coordinator.resolve(destination: .trash, in: library)
        guard action.isAllowed else {
            isDropTargeted = false
            return DropProposal(operation: .forbidden)
        }
        coordinator.noteHoveredWindow(library.sessionID)
        isDropTargeted = true
        return DropProposal(operation: action.dropOperation)
    }

    func dropExited(info: DropInfo) {
        isDropTargeted = false
        library.core.dragCoordinator.clearHoveredWindow(library.sessionID)
    }

    func performDrop(info: DropInfo) -> Bool {
        let coordinator = library.core.dragCoordinator
        let wasEmpty = (library.trashedCount == 0)
        let ghost = coordinator.activeDrag.flatMap {
            SidebarDropReceiptBuilder.buildGhost(for: $0, in: library)
        }
        let ok = coordinator.performDrop(destination: .trash, in: library)
        if ok {
            if let ghost {
                library.drag.playDropAbsorb(ghost)
            }
            onTrashDropAccepted(wasEmpty)
        } else {
            isDropTargeted = false
        }
        return ok
    }
}

/// Settings button in the sidebar footer (bare icon, same look as Trash and Downloads).
private struct SidebarSettingsButton: View {
    let library: LibraryStore
    @ViewState private var isHovered = false

    var body: some View {
        Button {
            library.selection = .settings
        } label: {
            Image(systemName: "gearshape")
                .modifier(SidebarFooterIcon(isActive: library.selection == .settings, isHovered: isHovered))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Settings")
        .help("Settings (⌘,)")
    }
}

private struct SidebarSectionHeaderButton: View {
    let title: String
    let icon: String
    @Binding var isExpanded: Bool
    @ViewState private var isHovered = false

    var body: some View {
        Button {
            withAnimation(StudioMotion.easeOut(duration: 0.16)) {
                isExpanded.toggle()
            }
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textMuted)
                    .frame(width: 16, alignment: .center)

                Text(title)
                    .font(StudioTheme.eyebrow(12.5))
                    .tracking(0.9)
                    .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textMuted)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textMuted.opacity(0.75))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct SidebarHeaderAddButton: View {
    let help: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct SidebarAddFolderButton: View {
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "folder.badge.plus")
                Text("Add Local or SMB Folder")
            }
            .font(StudioTheme.ui(12))
            .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct SidebarSearchClearButton: View {
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textMuted)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .padding(.vertical, -2)
        .padding(.horizontal, -3)
        .onHover { isHovered = $0 }
        .accessibilityLabel("Clear Search")
    }
}

/// Shared look for the sidebar footer icons: thin ~18pt glyphs with no bubble, 45pt centre to centre
/// (owner's reference, v0.5.292). Like the top-right toolbar, a box appears only while its page is open.
private struct SidebarFooterIcon: ViewModifier {
    static let size: CGFloat = 32
    static let spacing: CGFloat = 13   // 32 + 13 = 45pt centre to centre

    let isActive: Bool
    let isHovered: Bool
    var glyphSize: CGFloat = 17.5
    var tint: Color? = nil
    var isDropTargeted = false

    func body(content: Content) -> some View {
        content
            .font(.system(size: glyphSize, weight: .regular))
            .foregroundStyle(
                isDropTargeted
                    ? StudioTheme.accentError
                    : (tint ?? ((isActive || isHovered) ? StudioTheme.textPrimary : StudioTheme.textSecondary))
            )
            .frame(width: Self.size, height: Self.size)
            .background {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.accentError.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(StudioTheme.accentError, lineWidth: 1.5)
                        )
                } else {
                    ToolbarActiveBox(isActive: isActive, isHovered: isHovered)
                }
            }
            .contentShape(Rectangle())
    }

    /// Small status dot at the icon's top-right (Trash has items, Downloads running).
    static func badge(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .offset(x: -3, y: 3)
    }
}
