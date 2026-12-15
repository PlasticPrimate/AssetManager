import AppKit
import SwiftUI

/// T3 Code–inspired Studio Dark Settings workspace (keeps the main Library/Sources sidebar intact;
/// deep near-black canvas, crisp sans section headings, ultra-quiet 10pt hairline row groups).
struct SettingsView: View {
    @Bindable var cacheSettings: CacheSettingsStore
    @Bindable var downloads: DownloadManager
    @Bindable var library: LibraryStore

    @ViewState private var isClearing = false
    @ViewState private var isMovingFolder = false
    @ViewState private var isRestoring = false
    @ViewState private var isCacheMenuOpen = false
    @ViewState private var cacheMenuFrame = StudioDropdownFrameBox()
    @ViewState private var isCookieMenuOpen = false
    @ViewState private var cookieMenuFrame = StudioDropdownFrameBox()
    @ViewState private var errorMessage: String?

    private static let cardFill = Color(hex: 0x101013)
    private static let cardBorder = Color(hex: 0x1F1F26)
    private static let rowBorder = Color(hex: 0x1C1C22)

    private var hasNonDefaultSettings: Bool {
        cacheSettings.limit != .gb1
            || cacheSettings.customBasePath != nil
            || downloads.cookieBrowser != .off
            || !library.nasReadOnly
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                headerBar
                    .zIndex(5)

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 28) {
                        previewCacheSection
                        downloadsSection
                        trashSection

                        if let errorMessage {
                            Text(errorMessage)
                                .font(StudioTheme.ui(12))
                                .foregroundStyle(StudioTheme.accentError)
                        }
                    }
                    .padding(.horizontal, 36)
                    .padding(.vertical, 28)
                    .frame(maxWidth: StudioTheme.pageMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .background(StudioTheme.bgDarkroom)

            StudioDropdownOverlay(
                isOpen: isCacheMenuOpen,
                alignment: .trailing,
                menuWidth: 164,
                frameBox: cacheMenuFrame,
                onDismiss: { isCacheMenuOpen = false }
            ) {
                ForEach(ViewerCacheLimit.allCases) { option in
                    StudioDropdownRow(
                        title: option.label,
                        isSelected: cacheSettings.limit == option
                    ) {
                        withAnimation(StudioDropdownMotion.animation) {
                            cacheSettings.limit = option
                            isCacheMenuOpen = false
                        }
                    }
                }
            }
            .zIndex(20)

            StudioDropdownOverlay(
                isOpen: isCookieMenuOpen,
                alignment: .trailing,
                menuWidth: 164,
                frameBox: cookieMenuFrame,
                onDismiss: { isCookieMenuOpen = false }
            ) {
                ForEach(BrowserCookieSource.allCases) { browser in
                    StudioDropdownRow(
                        title: browser.label,
                        isSelected: downloads.cookieBrowser == browser
                    ) {
                        withAnimation(StudioDropdownMotion.animation) {
                            downloads.cookieBrowser = browser
                            isCookieMenuOpen = false
                        }
                    }
                }
            }
            .zIndex(20)
        }
        .onAppear {
            library.dismissActiveDropdown = {
                if isCacheMenuOpen || isCookieMenuOpen {
                    withAnimation(StudioDropdownMotion.animation) {
                        isCacheMenuOpen = false
                        isCookieMenuOpen = false
                    }
                    return true
                }
                return false
            }
        }
        .onDisappear {
            library.dismissActiveDropdown = nil
        }
        .task {
            await cacheSettings.refreshStats()
        }
    }

    // MARK: - Top Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            HStack(spacing: 7) {
                Text("Settings")
                    .font(StudioTheme.ui(13.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
            }

            Spacer()

            if hasNonDefaultSettings {
                Button {
                    restoreDefaults()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .medium))
                        Text(isRestoring ? "Restoring…" : "Restore defaults")
                            .font(StudioTheme.ui(12))
                    }
                    .foregroundStyle(StudioTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRestoring || isMovingFolder)
            }

            StudioToolbarIconButton(isActive: false, width: 28, height: 26) {
                library.returnFromUtilityView()
            } icon: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
            }
            .studioTooltip("Back to Library", shortcut: "Esc", alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgDarkroom)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Self.rowBorder)
                .frame(height: 1)
        }
    }

    // MARK: - Preview Cache

    private var previewCacheSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preview cache")
                .font(StudioTheme.ui(14, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            VStack(spacing: 0) {
                // Row 1: Cache size + live usage meter in one compact block
                VStack(alignment: .leading, spacing: 11) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Cache size")
                                .font(StudioTheme.ui(13, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                            Text("Local 1,600 px viewer copies. Oldest unused clear automatically.")
                                .font(StudioTheme.ui(12))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 12)

                        HStack(spacing: 8) {
                            StudioDropdownTrigger(
                                label: cacheSettings.limit.label,
                                isOpen: isCacheMenuOpen,
                                width: 108,
                                height: 30,
                                frameBox: cacheMenuFrame
                            ) {
                                isCookieMenuOpen = false
                                isCacheMenuOpen.toggle()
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
                            .buttonStyle(T3SettingsButtonStyle())
                            .disabled(isClearing || cacheSettings.stats.viewerCount == 0)
                        }
                    }

                    usageMeterBar

                    HStack(spacing: 12) {
                        HStack(spacing: 4) {
                            Text(formatBytes(cacheSettings.stats.viewerBytes))
                                .font(StudioTheme.mono(11, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                            if cacheSettings.limit.byteLimit > 0 {
                                Text("/ \(cacheSettings.limit.label)")
                                    .font(StudioTheme.mono(11))
                                    .foregroundStyle(StudioTheme.textMuted)
                            }
                            Text("· \(cacheSettings.stats.viewerCount) \(cacheSettings.stats.viewerCount == 1 ? "photo" : "photos")")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        Spacer()

                        if let pct = usagePercentageText {
                            Text(pct)
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                    }
                }
                .padding(.horizontal, StudioTheme.cardRowInset)
                .padding(.vertical, 15)

                rowDivider

                // Row 2: Cache location
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Location")
                            .font(StudioTheme.ui(13, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text(displayPath(cacheSettings.viewerCacheDirectory.path))
                            .font(StudioTheme.mono(11))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 16)

                    HStack(spacing: 8) {
                        Button("Reveal") {
                            NSWorkspace.shared.activateFileViewerSelecting([cacheSettings.viewerCacheDirectory])
                        }
                        .buttonStyle(T3SettingsButtonStyle())

                        Button(isMovingFolder ? "Moving…" : "Change…") {
                            chooseCacheFolder()
                        }
                        .buttonStyle(T3SettingsButtonStyle())
                        .disabled(isMovingFolder)
                    }
                }
                .padding(.horizontal, StudioTheme.cardRowInset)
                .padding(.vertical, 15)
            }
            .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .stroke(Self.cardBorder, lineWidth: 1)
            )
        }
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
                    .fill(Color(hex: 0x1D1D24))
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

    // MARK: - Downloads

    private var downloadsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Downloads")
                .font(StudioTheme.ui(14, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            VStack(spacing: 0) {
                // Row 1: Browser login cookies
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Browser login")
                            .font(StudioTheme.ui(13, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("Borrow your browser session for Instagram, X, private Are.na channels, and logged-in galleries.")
                            .font(StudioTheme.ui(12))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 16)

                    StudioDropdownTrigger(
                        label: downloads.cookieBrowser.label,
                        isOpen: isCookieMenuOpen,
                        width: 132,
                        height: 32,
                        frameBox: cookieMenuFrame
                    ) {
                        isCacheMenuOpen = false
                        isCookieMenuOpen.toggle()
                    }
                }
                .padding(.horizontal, StudioTheme.cardRowInset)
                .padding(.vertical, 15)

                rowDivider

                // Row 2: Downloader tools updater
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Downloader tools")
                            .font(StudioTheme.ui(13, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text(toolsStatusLine)
                            .font(StudioTheme.ui(12))
                            .foregroundStyle(downloads.toolInstallError != nil ? StudioTheme.accentError : StudioTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 16)

                    Button(downloads.isInstallingTools ? "Updating…" : "Update tools") {
                        Task {
                            await downloads.updateStandaloneTools()
                            if downloads.toolInstallError == nil {
                                library.showToast("Downloader tools updated", icon: "checkmark.circle")
                            }
                        }
                    }
                    .buttonStyle(T3SettingsButtonStyle())
                    .disabled(downloads.isInstallingTools || downloads.activeJobCount > 0)
                }
                .padding(.horizontal, StudioTheme.cardRowInset)
                .padding(.vertical, 15)
            }
            .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .stroke(Self.cardBorder, lineWidth: 1)
            )
        }
    }

    // MARK: - Trash

    private var trashSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trash")
                .font(StudioTheme.ui(14, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("NAS read-only")
                            .font(StudioTheme.ui(13, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("Prevents Empty Trash from deleting original files on your NAS.")
                            .font(StudioTheme.ui(12))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 16)

                    Toggle("", isOn: $library.nasReadOnly)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                }
                .padding(.horizontal, StudioTheme.cardRowInset)
                .padding(.vertical, 15)
            }
            .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .stroke(Self.cardBorder, lineWidth: 1)
            )
        }
    }

    private var toolsStatusLine: String {
        if let err = downloads.toolInstallError {
            return err
        }
        if downloads.isInstallingTools, let status = downloads.toolInstallStatus {
            return status
        }
        if let updated = downloads.lastToolUpdateDate {
            let formatted = updated.formatted(date: .abbreviated, time: .omitted)
            return "yt-dlp and gallery-dl update automatically every week. Last updated \(formatted)."
        }
        return "yt-dlp and gallery-dl update automatically every week."
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Self.rowBorder)
            .frame(height: 1)
    }

    private func restoreDefaults() {
        isRestoring = true
        errorMessage = nil
        cacheSettings.limit = .gb1
        downloads.cookieBrowser = .off
        library.nasReadOnly = true
        Task {
            if cacheSettings.customBasePath != nil {
                await cacheSettings.resetToDefaultDirectory()
            }
            isRestoring = false
            library.showToast("Settings restored to defaults", icon: "arrow.counterclockwise")
        }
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

private struct T3SettingsButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(StudioTheme.ui(12, weight: .medium))
            .foregroundStyle(isEnabled ? StudioTheme.textPrimary : StudioTheme.textMuted)
            .padding(.horizontal, 11)
            .frame(height: StudioTheme.controlHeight)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(configuration.isPressed ? Color(hex: 0x202028) : Color(hex: 0x16161B))
            )
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .stroke(Color(hex: 0x282832), lineWidth: 1)
            )
            .opacity(isEnabled ? 1 : 0.55)
            .contentShape(Rectangle())
    }
}
