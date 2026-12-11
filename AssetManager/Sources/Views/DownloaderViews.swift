import AppKit
import SwiftUI

enum DownloadFilter: String, CaseIterable, Identifiable {
    case active = "Active"
    case done = "Done"

    var id: String { rawValue }
}

/// Minimalist Studio Dark Downloads workspace matching the Grid & Settings hairline grammar:
/// section headings match sidebar `LIBRARY`/`SOURCES`, options stay hidden until toggled,
/// and the queue splits cleanly into `Active` and `Done` with `Clear Finished` inside the queue.
struct DownloadCenterView: View {
    @Bindable var downloads: DownloadManager
    @Bindable var library: LibraryStore

    @ViewState private var urlInput: String = ""
    @ViewState private var selectedEngine: DownloadEngine = .auto
    @ViewState private var videoFormat: VideoFormat = .mp4
    @ViewState private var destinationURL: URL?
    @ViewState private var stageLocally: Bool = true
    @ViewState private var saveMetadata: Bool = true
    @ViewState private var politeRateLimit: Bool = true
    @ViewState private var showOptions: Bool = false
    @ViewState private var filter: DownloadFilter = .active
    @ViewState private var expandedLogJobID: UUID?
    @FocusState private var isURLFocused: Bool

    private var resolvedDestination: URL {
        destinationURL
            ?? library.defaultDownloadFolder
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    private var activeJobs: [DownloadJob] {
        downloads.jobs.filter {
            $0.status == .downloading || $0.status == .movingToDestination || $0.status == .queued
        }
    }

    private var doneJobs: [DownloadJob] {
        downloads.jobs.filter {
            $0.status == .completed || $0.status == .failed || $0.status == .cancelled
        }
    }

    private var filteredJobs: [DownloadJob] {
        switch filter {
        case .active: return activeJobs
        case .done: return doneJobs
        }
    }

    private func count(for tab: DownloadFilter) -> Int {
        switch tab {
        case .active: return activeJobs.count
        case .done: return doneJobs.count
        }
    }

    private var canSubmit: Bool {
        !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 28) {
                    composerSection

                    if !downloads.allToolsInstalled || downloads.isInstallingTools || downloads.toolInstallError != nil {
                        toolInstallerBanner
                    }

                    queueSection
                }
                .padding(.horizontal, 36)
                .padding(.vertical, 28)
                .frame(maxWidth: 840, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(StudioTheme.bgCanvas)
        .onAppear {
            if destinationURL == nil {
                destinationURL = library.defaultDownloadFolder
            }
            if activeJobs.isEmpty && !doneJobs.isEmpty {
                filter = .done
            } else {
                filter = .active
            }
            isURLFocused = true
        }
        .onChange(of: downloads.focusURLInputTrigger) { _, _ in
            isURLFocused = true
        }
    }

    // MARK: - Unified 48pt Top Bar (matches Grid & Settings pixel-for-pixel)

    private var headerBar: some View {
        HStack(spacing: 12) {
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            Text("Downloads")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            if downloads.activeJobCount > 0 {
                HStack(spacing: 6) {
                    Circle()
                        .fill(StudioTheme.accentDownload)
                        .frame(width: 6, height: 6)
                    Text("\(downloads.activeJobCount) active")
                        .font(StudioTheme.mono(10.5))
                        .foregroundStyle(StudioTheme.accentDownload)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(StudioTheme.accentDownload.opacity(0.1))
                        .overlay(
                            Capsule()
                                .stroke(StudioTheme.accentDownload.opacity(0.28), lineWidth: 1)
                        )
                )
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    // MARK: - Clean URL Intake + Hidden-Until-Clicked Options

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            StudioSectionHeader("NEW DOWNLOAD", icon: "arrow.down.to.line", showDivider: false)

            // Single-line intake bar
            HStack(spacing: 8) {
                TextField("Paste a link — Are.na, Cosmos, YouTube, Flickr…", text: $urlInput)
                    .textFieldStyle(.plain)
                    .font(StudioTheme.mono(12))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .focused($isURLFocused)
                    .onSubmit { submitDownload() }

                // Destination folder selector
                Button {
                    pickDestinationFolder()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(resolvedDestination.path.hasPrefix("/Volumes/") ? StudioTheme.accentOnline : StudioTheme.textSecondary)
                            .frame(width: 6, height: 6)
                        Text(resolvedDestination.lastPathComponent)
                            .font(StudioTheme.ui(11.5, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .fill(StudioTheme.bgSurface)
                            .overlay(
                                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Choose destination folder (Local or ZimaOS SMB)")

                // Condensed Download CTA
                Button {
                    submitDownload()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(canSubmit ? StudioTheme.bgCanvas : StudioTheme.textMuted)
                        .frame(width: 30, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .fill(canSubmit ? StudioTheme.textPrimary : StudioTheme.bgSurface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                        .stroke(canSubmit ? Color.clear : StudioTheme.borderHairline, lineWidth: 1)
                                )
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .help("Download (↵)")
            }
            .padding(.leading, 12)
            .padding(.trailing, 7)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(StudioTheme.bgSidebar)
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .stroke(isURLFocused ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                    )
            )

            // Quiet collapsible Options trigger (all technical controls hidden until clicked)
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showOptions.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .rotationEffect(.degrees(showOptions ? 90 : 0))
                        Text("Options")
                            .font(StudioTheme.mono(10.5))
                    }
                    .foregroundStyle(showOptions ? StudioTheme.textPrimary : StudioTheme.textMuted)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showOptions {
                    optionsPanel
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var optionsPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                // Engine Switcher
                HStack(spacing: 2) {
                    ForEach(DownloadEngine.allCases) { eng in
                        let active = selectedEngine == eng
                        Button {
                            selectedEngine = eng
                        } label: {
                            Text(eng.label)
                                .font(StudioTheme.mono(10.5, weight: active ? .medium : .regular))
                                .foregroundStyle(active ? StudioTheme.textPrimary : StudioTheme.textMuted)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(active ? StudioTheme.bgChip : Color.clear)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 4)
                                                .stroke(active ? StudioTheme.borderStrong : Color.clear, lineWidth: 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgCanvas)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                )

                // Video / Audio Format Picker (shown when Auto or yt-dlp is active)
                if selectedEngine != .galleryDl {
                    Menu {
                        ForEach(VideoFormat.allCases) { fmt in
                            Button {
                                videoFormat = fmt
                            } label: {
                                HStack {
                                    Text(fmt.menuLabel)
                                    if videoFormat == fmt {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(videoFormat.shortLabel)
                                .font(StudioTheme.mono(10.5, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .fill(StudioTheme.bgCanvas)
                                .overlay(
                                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                )
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Output format for video / audio downloads")
                }

                Spacer()
            }

            HStack(spacing: 18) {
                optionToggle(
                    "Safe SMB Transfer",
                    help: "Downloads locally first, then moves to ZimaOS on completion to avoid broken network writes.",
                    isOn: $stageLocally
                )
                optionToggle(
                    "Keep Source Info",
                    help: "Saves original URL and uploader metadata (.info.json) alongside downloaded files.",
                    isOn: $saveMetadata
                )
                optionToggle(
                    "Gentle Speed",
                    help: "Paces requests and automatically backs off on rate limits (recommended for Flickr & large albums).",
                    isOn: $politeRateLimit
                )
                Spacer()
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(StudioTheme.bgSidebar)
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                )
        )
    }

    // MARK: - Tool Installer Banner (Shown Only When Missing Tools)

    private var toolInstallerBanner: some View {
        HStack(spacing: 10) {
            toolStatusPill("yt-dlp", installed: downloads.ytDlpPath != nil)
            toolStatusPill("gallery-dl", installed: downloads.galleryDlPath != nil)
            toolStatusPill("ffmpeg", installed: downloads.ffmpegPath != nil)

            if let err = downloads.toolInstallError {
                Text(err)
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.accentError)
                    .lineLimit(1)
            }

            Spacer()

            if downloads.isInstallingTools {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(downloads.toolInstallStatus ?? "Installing…")
                        .font(StudioTheme.mono(11))
                        .foregroundStyle(StudioTheme.textSecondary)
                }
            } else {
                Button("Install Standalone Tools") {
                    Task { await downloads.installStandaloneTools() }
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(11.5, weight: .medium))
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(StudioTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                )
        )
    }

    // MARK: - Queue Section (Active / Done + Clear Finished)

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            StudioSectionHeader("QUEUE", icon: "list.bullet") {
                if !downloads.jobs.isEmpty {
                    HStack(spacing: 12) {
                        HStack(spacing: 2) {
                            ForEach(DownloadFilter.allCases) { tab in
                                let isSelected = filter == tab
                                let c = count(for: tab)
                                Button {
                                    withAnimation(.easeOut(duration: 0.14)) {
                                        filter = tab
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(tab.rawValue)
                                            .font(StudioTheme.ui(11.5, weight: isSelected ? .medium : .regular))
                                            .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                                        if c > 0 {
                                            Text("\(c)")
                                                .font(StudioTheme.mono(10))
                                                .foregroundStyle(isSelected ? StudioTheme.textSecondary : StudioTheme.textMuted)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                            .fill(isSelected ? StudioTheme.bgSurface : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !doneJobs.isEmpty {
                            Rectangle()
                                .fill(StudioTheme.borderHairline)
                                .frame(width: 1, height: 12)

                            Button("Clear Finished") {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    downloads.clearCompleted()
                                }
                            }
                            .buttonStyle(.plain)
                            .font(StudioTheme.ui(11.5, weight: .medium))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .contentShape(Rectangle())
                        }
                    }
                }
            }

            if filteredJobs.isEmpty {
                emptyQueueView
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(filteredJobs) { job in
                        transferRow(job)
                    }
                }
            }
        }
    }

    private func transferRow(_ job: DownloadJob) -> some View {
        let isActive = job.status == .downloading || job.status == .movingToDestination || job.status == .queued

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                // Minimal glyph tile
                ZStack {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(StudioTheme.bgSidebar)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                        .frame(width: 28, height: 28)
                    statusIcon(for: job.status)
                }

                // Title + Quiet single-line metadata
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.title)
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 8) {
                        Text("→ \(job.destinationFolder.lastPathComponent)")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .lineLimit(1)

                        if !job.detailText.isEmpty {
                            Text(job.detailText)
                                .font(StudioTheme.mono(10.5))
                                .foregroundStyle(job.status == .failed ? StudioTheme.accentError : StudioTheme.textMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: 10)

                // Tabular percentage when active
                if let total = job.totalFiles, total > 0, job.status == .downloading {
                    Text("\(job.filesDownloaded)/\(total) · \(Int(job.progress * 100))%")
                        .font(StudioTheme.mono(11, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                } else if job.status == .downloading && job.progress > 0 {
                    Text("\(Int(job.progress * 100))%")
                        .font(StudioTheme.mono(11, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                }

                // Contextual actions
                HStack(spacing: 6) {
                    if job.status == .completed {
                        rowActionButton("Reveal", icon: "folder") {
                            NSWorkspace.shared.open(job.destinationFolder)
                        }
                    }

                    if job.status == .failed || job.status == .cancelled {
                        rowActionButton("Retry", icon: "arrow.clockwise") {
                            downloads.retryJob(job.id)
                            filter = .active
                        }
                    }

                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            expandedLogJobID = (expandedLogJobID == job.id) ? nil : job.id
                        }
                    } label: {
                        Image(systemName: "terminal")
                            .font(.system(size: 11))
                            .foregroundStyle(expandedLogJobID == job.id ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                    .fill(expandedLogJobID == job.id ? StudioTheme.bgChip : StudioTheme.bgSidebar)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                    )
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Toggle live logs")

                    if job.status == .downloading || job.status == .queued {
                        Button {
                            downloads.cancelJob(job.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .frame(width: 26, height: 26)
                                .background(
                                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                        .fill(StudioTheme.bgSidebar)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                        )
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Cancel download")
                    }
                }
            }

            // Expandable auto-scrolling monospace log drawer
            if expandedLogJobID == job.id {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(job.logs.isEmpty ? "Waiting for output…" : job.logs)
                                .font(StudioTheme.mono(10.5))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                            Color.clear.frame(height: 1).id("log-bottom")
                        }
                    }
                    .frame(height: 140)
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .fill(StudioTheme.bgDarkroom)
                            .overlay(
                                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    )
                    .onChange(of: job.logs.count) { _, _ in
                        proxy.scrollTo("log-bottom", anchor: .bottom)
                    }
                }
                .padding(.leading, 40)
            }
        }
        .padding(.vertical, 13)
        .overlay(alignment: .bottom) {
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(StudioTheme.borderHairline.opacity(0.75))
                    .frame(height: 1)

                if isActive {
                    if job.progress > 0 {
                        GeometryReader { geo in
                            Rectangle()
                                .fill(StudioTheme.accentDownload)
                                .frame(width: max(8, geo.size.width * job.progress), height: 2)
                                .animation(.easeOut(duration: 0.2), value: job.progress)
                        }
                        .frame(height: 2)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.mini)
                            .tint(StudioTheme.accentDownload)
                    }
                }
            }
        }
        .contextMenu {
            Button("Copy Source URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(job.sourceURL, forType: .string)
            }
            Button("Copy Raw Logs") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(job.logs, forType: .string)
            }
            Button("Reveal Destination in Finder") {
                NSWorkspace.shared.open(job.destinationFolder)
            }
        }
    }

    private var emptyQueueView: some View {
        VStack(spacing: 6) {
            Text(downloads.jobs.isEmpty ? "No downloads yet" : "No \(filter.rawValue.lowercased()) downloads")
                .font(StudioTheme.ui(12.5, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
            Text("Completed assets automatically appear in your library.")
                .font(StudioTheme.ui(11.5))
                .foregroundStyle(StudioTheme.textMuted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    // MARK: - Helpers

    private func rowActionButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5))
                Text(title)
                    .font(StudioTheme.ui(11.5, weight: .medium))
            }
            .foregroundStyle(StudioTheme.textPrimary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func optionToggle(_ label: String, help: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isOn.wrappedValue ? StudioTheme.accentOnline.opacity(0.14) : StudioTheme.bgCanvas)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(isOn.wrappedValue ? StudioTheme.accentOnline.opacity(0.45) : StudioTheme.borderHairline, lineWidth: 1)
                        )
                        .frame(width: 14, height: 14)
                    if isOn.wrappedValue {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(StudioTheme.accentOnline)
                    }
                }
                Text(label)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func toolStatusPill(_ name: String, installed: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(installed ? StudioTheme.accentOnline : StudioTheme.accentOffline)
                .frame(width: 6, height: 6)
            Text(name)
                .font(StudioTheme.mono(10.5, weight: .medium))
                .foregroundStyle(installed ? StudioTheme.textPrimary : StudioTheme.textSecondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(StudioTheme.bgCanvas, in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl))
    }

    @ViewBuilder
    private func statusIcon(for status: DownloadJobStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(StudioTheme.accentOnline)
        case .failed:
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(StudioTheme.accentError)
        case .cancelled:
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(StudioTheme.textMuted)
        default:
            Image(systemName: "arrow.down")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(StudioTheme.accentDownload)
        }
    }

    private func pickDestinationFolder() {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.title = "Choose Download Destination"
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true

            let completion: (NSApplication.ModalResponse) -> Void = { response in
                if response == .OK, let url = panel.url {
                    DispatchQueue.main.async {
                        destinationURL = url
                    }
                }
            }

            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    private func submitDownload() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        downloads.enqueue(
            rawURLs: trimmed,
            engine: selectedEngine,
            destination: resolvedDestination,
            stageLocally: stageLocally,
            saveMetadata: saveMetadata,
            politeRateLimit: politeRateLimit,
            videoFormat: videoFormat
        )
        filter = .active
        urlInput = ""
    }
}
