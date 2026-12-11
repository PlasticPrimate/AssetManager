import AppKit
import SwiftUI

/// Flat hairline Studio Dark Settings workspace (Option A: Linear / Are.na editorial grammar,
/// section headers matching sidebar `LIBRARY` / `SOURCES`, zero heavy nested cards).
struct SettingsView: View {
    @Bindable var cacheSettings: CacheSettingsStore
    @Bindable var library: LibraryStore

    @ViewState private var isClearing = false
    @ViewState private var isMovingFolder = false
    @ViewState private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 32) {
                    previewCacheSection
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 28)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(StudioTheme.bgCanvas)
        .task {
            await cacheSettings.refreshStats()
        }
    }

    // MARK: - Unified 48pt Top Bar (matches Grid & Downloads pixel-for-pixel)

    private var headerBar: some View {
        HStack(spacing: 12) {
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            Text("Settings")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(height: 1)
        }
    }

    // MARK: - Preview Cache Section

    private var previewCacheSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            StudioSectionHeader("PREVIEW CACHE", icon: "internaldrive") {
                Text("Local SSD · Never touches NAS originals")
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.textMuted)
            }

            // Row 1: Maximum Cache Size (Studio Dark segmented control)
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Maximum cache size")
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Text("Oldest unused 1,600 px viewer copies clear automatically past this limit.")
                        .font(StudioTheme.ui(11.5))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 16)

                cacheLimitSegmentedControl
            }
            .padding(.vertical, 16)

            rowDivider

            // Row 2: Cache Location
            HStack(alignment: .center, spacing: 20) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Cache location")
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Text(displayPath(cacheSettings.viewerCacheDirectory.path))
                        .font(StudioTheme.mono(11))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 16)

                HStack(spacing: 6) {
                    Button("Reveal") {
                        NSWorkspace.shared.activateFileViewerSelecting([cacheSettings.viewerCacheDirectory])
                    }
                    .buttonStyle(SettingsQuietButtonStyle())

                    if cacheSettings.customBasePath != nil {
                        Button("Default") {
                            isMovingFolder = true
                            errorMessage = nil
                            Task {
                                await cacheSettings.resetToDefaultDirectory()
                                isMovingFolder = false
                            }
                        }
                        .buttonStyle(SettingsQuietButtonStyle())
                        .disabled(isMovingFolder)
                    }

                    Button(isMovingFolder ? "Moving…" : "Change…") {
                        chooseCacheFolder()
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(isMovingFolder)
                }
            }
            .padding(.vertical, 16)

            rowDivider

            // Row 3: Storage Used + Hairline Meter
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Storage used")
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)

                    Spacer()

                    HStack(spacing: 4) {
                        Text(formatBytes(cacheSettings.stats.viewerBytes))
                            .font(StudioTheme.mono(11, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        if cacheSettings.limit.byteLimit > 0 {
                            Text("/ \(cacheSettings.limit.label)")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                    }

                    Button(isClearing ? "Clearing…" : "Clear") {
                        isClearing = true
                        errorMessage = nil
                        Task {
                            await cacheSettings.clearViewerCache()
                            isClearing = false
                            library.showToast("Viewer cache cleared", icon: "trash")
                        }
                    }
                    .buttonStyle(SettingsQuietButtonStyle())
                    .disabled(isClearing || cacheSettings.stats.viewerCount == 0)
                }

                // Thin 4pt hairline usage meter
                usageMeterBar

                // Tabular breakdown legend
                HStack(spacing: 16) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(StudioTheme.accentFocus)
                            .frame(width: 6, height: 6)
                        Text("Viewer previews · \(formatBytes(cacheSettings.stats.viewerBytes)) (\(cacheSettings.stats.viewerCount) \(cacheSettings.stats.viewerCount == 1 ? "photo" : "photos"))")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textSecondary)
                    }

                    HStack(spacing: 6) {
                        Circle()
                            .fill(StudioTheme.borderStrong)
                            .frame(width: 6, height: 6)
                        Text("Grid thumbnails · \(formatBytes(cacheSettings.stats.gridBytes))")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                    }

                    Spacer()

                    if let pct = usagePercentageText {
                        Text(pct)
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                }
            }
            .padding(.vertical, 16)

            if let errorMessage {
                Text(errorMessage)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.accentError)
                    .padding(.top, 4)
            }
        }
    }

    private var cacheLimitSegmentedControl: some View {
        HStack(spacing: 2) {
            ForEach(ViewerCacheLimit.allCases) { option in
                let isSelected = cacheSettings.limit == option
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        cacheSettings.limit = option
                    }
                } label: {
                    Text(option.label)
                        .font(StudioTheme.mono(10.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(isSelected ? StudioTheme.bgChip : Color.clear)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(isSelected ? StudioTheme.borderStrong : Color.clear, lineWidth: 1)
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(StudioTheme.bgSidebar)
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                )
        )
    }

    private var usageRatio: CGFloat {
        let limit = cacheSettings.limit.byteLimit
        guard limit > 0 else { return cacheSettings.stats.viewerBytes > 0 ? 1 : 0 }
        return min(1, max(0, CGFloat(cacheSettings.stats.viewerBytes) / CGFloat(limit)))
    }

    private var usagePercentageText: String? {
        let limit = cacheSettings.limit.byteLimit
        guard limit > 0 else { return nil }
        let pct = Int((Double(cacheSettings.stats.viewerBytes) / Double(limit) * 100).rounded())
        return "\(min(100, max(0, pct)))%"
    }

    private var usageMeterBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(StudioTheme.bgSurface)
                    .frame(height: 4)

                if cacheSettings.stats.viewerBytes > 0 {
                    Capsule()
                        .fill(usageRatio > 0.9 ? StudioTheme.accentOffline : StudioTheme.accentFocus)
                        .frame(width: max(4, geo.size.width * usageRatio), height: 4)
                        .animation(.easeOut(duration: 0.2), value: usageRatio)
                }
            }
        }
        .frame(height: 4)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(StudioTheme.borderHairline.opacity(0.75))
            .frame(height: 1)
    }

    private func chooseCacheFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose Cache Folder"
        panel.message = "Select where AssetManager should store local 1,600 px viewer previews."
        panel.directoryURL = cacheSettings.effectiveBaseDirectory
        guard panel.runModal() == .OK, let chosen = panel.url else { return }

        isMovingFolder = true
        errorMessage = nil
        Task {
            let err = await cacheSettings.setCustomDirectory(chosen)
            isMovingFolder = false
            if let err {
                errorMessage = err
            } else {
                library.showToast("Cache folder updated", icon: "folder")
            }
        }
    }

    private func displayPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct SettingsQuietButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(StudioTheme.ui(11.5, weight: .medium))
            .foregroundStyle(isEnabled ? StudioTheme.textPrimary : StudioTheme.textMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(configuration.isPressed ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
            )
            .opacity(isEnabled ? 1 : 0.6)
            .contentShape(Rectangle())
    }
}
