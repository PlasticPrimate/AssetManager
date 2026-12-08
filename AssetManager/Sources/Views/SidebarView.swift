import SwiftUI

struct SidebarView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top Window Header (aligned with macOS traffic lights)
            HStack {
                Spacer()
                Text("VAULT")
                    .font(StudioTheme.eyebrow(10))
                    .tracking(1.6)
                    .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.top, 14)
            .padding(.bottom, 16)
            .padding(.horizontal, 16)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    // LIBRARY
                    VStack(alignment: .leading, spacing: 2) {
                        sectionHeader("LIBRARY")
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

                    // STORAGE (Local + ZimaOS SMB)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            sectionHeader("STORAGE")
                            Spacer()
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

                        if library.roots.isEmpty {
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
                            ForEach(library.roots) { root in
                                VStack(alignment: .leading, spacing: 1) {
                                    sidebarRow(
                                        title: root.name,
                                        icon: root.kind.systemImage,
                                        count: library.assetCount(for: root.id),
                                        isSelected: library.selection == .root(root.id),
                                        statusColor: root.kind == .smb
                                            ? (root.isAccessible ? StudioTheme.accentOnline : StudioTheme.accentOffline)
                                            : nil
                                    ) {
                                        library.selection = .root(root.id)
                                    }
                                    .contextMenu {
                                        Button("Reveal in Finder") {
                                            NSWorkspace.shared.open(root.url)
                                        }
                                        Button("Refresh Folder") {
                                            Task { await library.refreshAll() }
                                        }
                                        Divider()
                                        Button("Remove from Sidebar", role: .destructive) {
                                            library.removeStorageRoot(root)
                                        }
                                    }

                                    // Nested subfolders
                                    if let subfolders = library.subfoldersByRoot[root.id], !subfolders.isEmpty {
                                        ForEach(subfolders) { folder in
                                            sidebarRow(
                                                title: folder.name,
                                                icon: "folder",
                                                count: folder.itemCount,
                                                isSelected: library.selection == .folder(folder.url, rootID: root.id),
                                                indent: 14
                                            ) {
                                                library.selection = .folder(folder.url, rootID: root.id)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // ATELIER ROADMAP HOOK
                    VStack(alignment: .leading, spacing: 4) {
                        sectionHeader("ATELIER · SOON")
                        Text("Smart Tags & Atelier Bridge")
                            .font(StudioTheme.ui(11.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                    }
                }
                .padding(.horizontal, 12)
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
        .frame(width: 240)
        .background(StudioTheme.bgSidebar)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(width: 1)
        }
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(StudioTheme.eyebrow(10))
            .tracking(0.9)
            .foregroundStyle(StudioTheme.textMuted)
            .padding(.horizontal, 8)
            .padding(.bottom, 4)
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

struct DownloadStatusPill: View {
    @Bindable var downloads: DownloadManager
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(downloads.activeJobCount > 0 ? StudioTheme.accentDownload : StudioTheme.textMuted)
                        .frame(width: 6, height: 6)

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
