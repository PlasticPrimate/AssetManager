import AppKit
import SwiftUI

/// Full-page Studio Dark Settings workspace (reached from Settings under Downloads or ⌘,).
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
                VStack(alignment: .leading, spacing: 24) {
                    viewerCacheSection
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(StudioTheme.bgCanvas)
        .task {
            await cacheSettings.refreshStats()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Text("Settings")
                .font(StudioTheme.ui(13.5, weight: .semibold))
                .foregroundStyle(StudioTheme.textPrimary)

            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.leading, library.isSidebarVisible ? 0 : 94)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(height: 1)
        }
    }

    private var viewerCacheSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Viewer Preview Cache")
                    .font(StudioTheme.ui(14, weight: .semibold))
                    .foregroundStyle(StudioTheme.textPrimary)

                Text("When you open a photo from your NAS, AssetManager saves a compact 1,600 px copy locally so future opens stay instant. Oldest unused copies are automatically removed once this limit is reached.")
                    .font(StudioTheme.ui(12))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                // Row 1: Storage Limit
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Maximum Cache Size")
                            .font(StudioTheme.ui(12.5, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("Applies only to opened 1,600 px viewer previews; never touches originals.")
                            .font(StudioTheme.ui(11.5))
                            .foregroundStyle(StudioTheme.textSecondary)
                    }

                    Spacer()

                    Picker("", selection: $cacheSettings.limit) {
                        ForEach(ViewerCacheLimit.allCases) { option in
                            Text(option.label).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 124)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                rowDivider

                // Row 2: Storage Location
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Cache Folder Location")
                            .font(StudioTheme.ui(12.5, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text(displayPath(cacheSettings.viewerCacheDirectory.path))
                            .font(StudioTheme.mono(11))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([cacheSettings.viewerCacheDirectory])
                        }
                        .buttonStyle(SettingsSecondaryButtonStyle())

                        if cacheSettings.customBasePath != nil {
                            Button("Default") {
                                isMovingFolder = true
                                errorMessage = nil
                                Task {
                                    await cacheSettings.resetToDefaultDirectory()
                                    isMovingFolder = false
                                }
                            }
                            .buttonStyle(SettingsSecondaryButtonStyle())
                            .disabled(isMovingFolder)
                        }

                        Button(isMovingFolder ? "Moving…" : "Choose Folder…") {
                            chooseCacheFolder()
                        }
                        .buttonStyle(SettingsSecondaryButtonStyle())
                        .disabled(isMovingFolder)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                rowDivider

                // Row 3: Current Usage & Clear
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Current Storage Used")
                            .font(StudioTheme.ui(12.5, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)

                        HStack(spacing: 14) {
                            Text("Viewer cache: \(formatBytes(cacheSettings.stats.viewerBytes)) (\(cacheSettings.stats.viewerCount) photos)")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textSecondary)

                            Text("Grid thumbnails: \(formatBytes(cacheSettings.stats.gridBytes))")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                    }

                    Spacer()

                    Button(isClearing ? "Clearing…" : "Clear Viewer Cache") {
                        isClearing = true
                        errorMessage = nil
                        Task {
                            await cacheSettings.clearViewerCache()
                            isClearing = false
                            library.showToast("Viewer cache cleared", icon: "trash")
                        }
                    }
                    .buttonStyle(SettingsSecondaryButtonStyle())
                    .disabled(isClearing || cacheSettings.stats.viewerCount == 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .background(StudioTheme.bgSurface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
            )

            if let errorMessage {
                Text(errorMessage)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(Color.red.opacity(0.9))
            }
        }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(StudioTheme.borderHairline)
            .frame(height: 1)
            .padding(.horizontal, 16)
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

private struct SettingsSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(StudioTheme.ui(11.5, weight: .medium))
            .foregroundStyle(StudioTheme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? StudioTheme.bgSurfaceHover : StudioTheme.bgChip)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
    }
}

/// Bottom-pinned Settings pill matching `DownloadStatusPill` right above it.
struct SettingsSidebarPill: View {
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "gearshape")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(isActive ? StudioTheme.textPrimary : StudioTheme.textSecondary)

                Text("Settings")
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)

                Spacer()

                Text("⌘,")
                    .font(StudioTheme.mono(10))
                    .foregroundStyle(StudioTheme.textMuted)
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
