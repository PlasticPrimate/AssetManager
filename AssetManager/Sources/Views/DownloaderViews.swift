import AppKit
import SwiftUI

enum DownloadFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case active = "Active"
    case completed = "Completed"
    case failed = "Failed"

    var id: String { rawValue }
}

/// Full-page, minimalist Studio Dark Download Center (Linear / Transmit / Downie inspired).
/// Eliminates redundant popovers and modals: one calm workspace for URL intake, live progress, and logs.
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
    @ViewState private var filter: DownloadFilter = .all
    @ViewState private var expandedLogJobID: UUID?
    @FocusState private var isURLFocused: Bool

    private var detectedEngine: DownloadEngine {
        selectedEngine == .auto ? downloads.detectEngine(for: urlInput) : selectedEngine
    }

    private var resolvedDestination: URL {
        destinationURL
            ?? library.defaultDownloadFolder
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    private var filteredJobs: [DownloadJob] {
        switch filter {
        case .all:
            return downloads.jobs
        case .active:
            return downloads.jobs.filter {
                $0.status == .downloading || $0.status == .movingToDestination || $0.status == .queued
            }
        case .completed:
            return downloads.jobs.filter { $0.status == .completed }
        case .failed:
            return downloads.jobs.filter { $0.status == .failed || $0.status == .cancelled }
        }
    }

    private func count(for f: DownloadFilter) -> Int {
        switch f {
        case .all: return downloads.jobs.count
        case .active: return downloads.activeJobCount
        case .completed: return downloads.jobs.filter { $0.status == .completed }.count
        case .failed: return downloads.jobs.filter { $0.status == .failed || $0.status == .cancelled }.count
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 24) {
                    composerSection

                    if !downloads.allToolsInstalled || downloads.isInstallingTools || downloads.toolInstallError != nil {
                        toolInstallerBanner
                    }

                    queueSection
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(StudioTheme.bgCanvas)
        .onAppear {
            if destinationURL == nil {
                destinationURL = library.defaultDownloadFolder
            }
            isURLFocused = true
        }
        .onChange(of: downloads.focusURLInputTrigger) { _, _ in
            isURLFocused = true
        }
    }

    // MARK: - Top Minimal Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            Image(systemName: "arrow.down.circle")
                .font(.system(size: 14.5, weight: .regular))
                .foregroundStyle(downloads.activeJobCount > 0 ? StudioTheme.accentDownload : StudioTheme.textSecondary)

            Text("Downloads")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            if downloads.activeJobCount > 0 {
                HStack(spacing: 6) {
                    Circle()
                        .fill(StudioTheme.accentDownload)
                        .frame(width: 6, height: 6)
                    Text("\(downloads.activeJobCount) active")
                        .font(StudioTheme.mono(11))
                        .foregroundStyle(StudioTheme.textSecondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(StudioTheme.bgSurface, in: Capsule())
            }

            Spacer()

            if count(for: .completed) > 0 || count(for: .failed) > 0 {
                Button("Clear Finished") {
                    downloads.clearCompleted()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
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

    // MARK: - Unified URL Composer (Single Place for Intake — Zero Modal Redundancy)

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Primary Input Strip
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.system(size: 13))
                    .foregroundStyle(StudioTheme.textMuted)

                TextField("Paste URL — Flickr, YouTube, Vimeo, Are.na, Cosmos, Instagram...", text: $urlInput)
                    .textFieldStyle(.plain)
                    .font(StudioTheme.mono(12.5))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .focused($isURLFocused)
                    .onSubmit { submitDownload() }

                if !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(detectedEngine.label)
                        .font(StudioTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(StudioTheme.accentDownload)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(StudioTheme.accentDownload.opacity(0.14))
                                .overlay(
                                    Capsule().stroke(StudioTheme.accentDownload.opacity(0.32), lineWidth: 1)
                                )
                        )
                }

                // Destination Folder Selector
                Button {
                    pickDestinationFolder()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(resolvedDestination.path.hasPrefix("/Volumes/") ? StudioTheme.accentOnline : StudioTheme.textSecondary)
                            .frame(width: 6, height: 6)
                        Text(resolvedDestination.lastPathComponent)
                            .font(StudioTheme.ui(12, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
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
                .help("Choose destination folder (Local or ZimaOS SMB)")

                // Primary Submit CTA
                Button {
                    submitDownload()
                } label: {
                    HStack(spacing: 5) {
                        Text("Download")
                            .font(StudioTheme.ui(12, weight: .medium))
                        Text("↵")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  ? StudioTheme.textSecondary.opacity(0.6)
                                  : StudioTheme.textPrimary)
                    )
                }
                .buttonStyle(.plain)
                .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(StudioTheme.bgSidebar)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(isURLFocused ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                    )
            )

            // Quiet Options Strip
            HStack(spacing: 16) {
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
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(active ? StudioTheme.bgChip : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(StudioTheme.bgSidebar)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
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
                        HStack(spacing: 4) {
                            Text(videoFormat.shortLabel)
                                .font(StudioTheme.mono(10.5, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(StudioTheme.bgSidebar)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                )
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Output format for video / audio downloads (yt-dlp)")
                }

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
    }

    // MARK: - Tool Installer Banner (Shown Only When Missing Tools)

    private var toolInstallerBanner: some View {
        HStack(spacing: 12) {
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
                    Text(downloads.toolInstallStatus ?? "Installing...")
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
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(StudioTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                )
        )
    }

    // MARK: - Filter Bar & Border-Centric Transfer Queue

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Minimal Filter Tabs
            HStack(spacing: 4) {
                ForEach(DownloadFilter.allCases) { tab in
                    let active = filter == tab
                    let c = count(for: tab)
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            filter = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(tab.rawValue)
                                .font(StudioTheme.ui(12, weight: active ? .medium : .regular))
                                .foregroundStyle(active ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                            if c > 0 {
                                Text("\(c)")
                                    .font(StudioTheme.mono(10))
                                    .foregroundStyle(active ? StudioTheme.textSecondary : StudioTheme.textMuted)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(active ? StudioTheme.bgSurface : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.bottom, 12)
            .overlay(alignment: .bottom) {
                Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
            }

            if filteredJobs.isEmpty {
                emptyQueueView
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(filteredJobs) { job in
                        transferRow(job)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
                            }
                    }
                }
            }
        }
    }

    private func transferRow(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                // Left minimal glyph tile
                ZStack {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                        .frame(width: 34, height: 34)
                    statusIcon(for: job.status)
                }

                // Title + Progress Stack
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(job.title)
                            .font(StudioTheme.ui(13, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(job.resolvedEngine.label)
                            .font(StudioTheme.mono(10, weight: .medium))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(StudioTheme.bgSurface, in: RoundedRectangle(cornerRadius: 4))

                        Text("→ \(job.destinationFolder.lastPathComponent)")
                            .font(StudioTheme.mono(10.5))
                            .foregroundStyle(StudioTheme.textMuted)
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        // Right-aligned tabular progress summary
                        if let total = job.totalFiles, total > 0, job.status == .downloading {
                            Text("\(job.filesDownloaded) / \(total) · \(Int(job.progress * 100))%")
                                .font(StudioTheme.mono(11, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                        } else if job.status == .downloading && job.progress > 0 {
                            Text("\(Int(job.progress * 100))%")
                                .font(StudioTheme.mono(11, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                        }
                    }

                    // Progress Bar (Determinate when percentage/total known, smooth linear indeterminate otherwise)
                    if job.status == .downloading || job.status == .movingToDestination {
                        if job.progress > 0 {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(StudioTheme.bgChip).frame(height: 3)
                                    Capsule()
                                        .fill(StudioTheme.accentDownload)
                                        .frame(width: max(8, geo.size.width * job.progress), height: 3)
                                        .animation(.easeOut(duration: 0.2), value: job.progress)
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

                    // Subtle single-line telemetry
                    Text(job.detailText)
                        .font(StudioTheme.mono(11))
                        .foregroundStyle(job.status == .failed ? StudioTheme.accentError : StudioTheme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                // Right Contextual Actions (Zero Clutter)
                HStack(spacing: 6) {
                    if job.status == .completed {
                        rowActionButton("Folder", icon: "folder") {
                            NSWorkspace.shared.open(job.destinationFolder)
                        }
                    }

                    if job.status == .failed || job.status == .cancelled {
                        rowActionButton("Retry", icon: "arrow.clockwise") {
                            downloads.retryJob(job.id)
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
                            .frame(width: 28, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(expandedLogJobID == job.id ? StudioTheme.bgChip : StudioTheme.bgSurface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                    )
                            )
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
                                .frame(width: 28, height: 26)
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
                        .help("Cancel download")
                    }
                }
            }

            // Expandable Auto-Scrolling Monospace Log Drawer
            if expandedLogJobID == job.id {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(job.logs.isEmpty ? "Waiting for output..." : job.logs)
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
                        RoundedRectangle(cornerRadius: 7)
                            .fill(StudioTheme.bgDarkroom)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    )
                    .onChange(of: job.logs.count) { _, _ in
                        proxy.scrollTo("log-bottom", anchor: .bottom)
                    }
                }
                .padding(.leading, 48)
            }
        }
        .padding(.vertical, 14)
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
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.to.line.compact")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(StudioTheme.textMuted)
            Text(filter == .all ? "No downloads yet" : "No \(filter.rawValue.lowercased()) downloads")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
            Text("Paste any gallery or video URL above. Completed assets automatically appear in your library.")
                .font(StudioTheme.ui(12))
                .foregroundStyle(StudioTheme.textMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                .foregroundStyle(StudioTheme.borderHairline)
        )
        .padding(.top, 16)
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
                RoundedRectangle(cornerRadius: 6)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                    )
            )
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
                        .fill(isOn.wrappedValue ? StudioTheme.accentOnline.opacity(0.14) : StudioTheme.bgSidebar)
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
        .background(StudioTheme.bgCanvas, in: RoundedRectangle(cornerRadius: 5))
    }

    @ViewBuilder
    private func statusIcon(for status: DownloadJobStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(StudioTheme.accentOnline)
        case .failed:
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(StudioTheme.accentError)
        case .cancelled:
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(StudioTheme.textMuted)
        default:
            Image(systemName: "arrow.down")
                .font(.system(size: 12, weight: .semibold))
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
        urlInput = ""
    }
}
