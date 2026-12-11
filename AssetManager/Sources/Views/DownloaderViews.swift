import AppKit
import SwiftUI

enum DownloadFilter: String, CaseIterable, Identifiable {
    case active = "Active"
    case done = "Done"

    var id: String { rawValue }
}

/// T3 Code–inspired Studio Dark Downloads workspace (deep near-black canvas, crisp sans section
/// headings, ultra-quiet 10pt hairline cards, condensed download button, hidden-until-clicked
/// Options, and an Active/Done queue with Clear Finished right inside the queue header).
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

    private static let cardFill = Color(hex: 0x101013)
    private static let cardBorder = Color(hex: 0x1F1F26)
    private static let rowBorder = Color(hex: 0x1C1C22)
    private static let controlFill = Color(hex: 0x16161B)
    private static let controlBorder = Color(hex: 0x282832)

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
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .background(StudioTheme.bgDarkroom)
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

    // MARK: - Top Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            if !library.isSidebarVisible {
                Spacer().frame(width: library.topBarLeadingClearance)
            }

            Text("Downloads")
                .font(StudioTheme.ui(13.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Spacer()

            Button {
                library.returnFromUtilityView()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Back to library")
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgDarkroom)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Self.rowBorder).frame(height: 1)
        }
    }

    // MARK: - New Download Card

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New download")
                .font(StudioTheme.ui(14, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)

            VStack(spacing: 0) {
                // Primary URL row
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
                                .font(StudioTheme.ui(12, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 29)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Self.controlFill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(Self.controlBorder, lineWidth: 1)
                                )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Choose destination folder (Local or ZimaOS SMB)")

                    // Condensed Download button
                    Button {
                        submitDownload()
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(canSubmit ? StudioTheme.bgDarkroom : StudioTheme.textMuted)
                            .frame(width: 30, height: 29)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(canSubmit ? StudioTheme.textPrimary : Self.controlFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(canSubmit ? Color.clear : Self.controlBorder, lineWidth: 1)
                                    )
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmit)
                    .help("Download (↵)")
                }
                .padding(.leading, 16)
                .padding(.trailing, 10)
                .padding(.vertical, 10)

                Rectangle()
                    .fill(Self.rowBorder)
                    .frame(height: 1)

                // Quiet Options disclosure footer (technical controls stay hidden until clicked)
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            showOptions.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(showOptions ? 90 : 0))
                            Text("Options")
                                .font(StudioTheme.ui(12))
                            Spacer()
                        }
                        .foregroundStyle(showOptions ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showOptions {
                        optionsBody
                            .transition(.opacity)
                    }
                }
            }
            .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .stroke(isURLFocused ? StudioTheme.borderStrong : Self.cardBorder, lineWidth: 1)
            )
        }
    }

    private var optionsBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Rectangle()
                .fill(Self.rowBorder)
                .frame(height: 1)

            HStack(spacing: 12) {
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
                                    RoundedRectangle(cornerRadius: 5)
                                        .fill(active ? StudioTheme.bgChip : Color.clear)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5)
                                                .stroke(active ? StudioTheme.borderStrong : Color.clear, lineWidth: 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(StudioTheme.bgDarkroom)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(Self.controlBorder, lineWidth: 1)
                        )
                )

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
                        HStack(spacing: 6) {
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
                            RoundedRectangle(cornerRadius: 7)
                                .fill(Self.controlFill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(Self.controlBorder, lineWidth: 1)
                                )
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                Spacer()
            }
            .padding(.horizontal, 16)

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
            .padding(.horizontal, 16)
            .padding(.bottom, 13)
        }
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
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.bgDarkroom)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                .stroke(Self.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Queue Section (Active / Done + Clear Finished inside Queue)

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Text("Queue")
                    .font(StudioTheme.ui(14, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)

                Spacer()

                if !downloads.jobs.isEmpty {
                    HStack(spacing: 10) {
                        HStack(spacing: 4) {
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
                                            .font(StudioTheme.ui(12, weight: isSelected ? .medium : .regular))
                                            .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                                        if c > 0 {
                                            Text("\(c)")
                                                .font(StudioTheme.mono(10.5))
                                                .foregroundStyle(isSelected ? StudioTheme.textSecondary : StudioTheme.textMuted)
                                        }
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(isSelected ? Color(hex: 0x1B1B22) : Color.clear)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !doneJobs.isEmpty {
                            Rectangle()
                                .fill(Self.controlBorder)
                                .frame(width: 1, height: 12)

                            Button("Clear finished") {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    downloads.clearCompleted()
                                }
                            }
                            .buttonStyle(.plain)
                            .font(StudioTheme.ui(12))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .contentShape(Rectangle())
                        }
                    }
                }
            }

            if filteredJobs.isEmpty {
                emptyQueueCard
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(filteredJobs.enumerated()), id: \.element.id) { idx, job in
                        transferRow(job, isLast: idx == filteredJobs.count - 1)
                    }
                }
                .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                        .stroke(Self.cardBorder, lineWidth: 1)
                )
            }
        }
    }

    private func transferRow(_ job: DownloadJob, isLast: Bool) -> some View {
        let isActive = job.status == .downloading || job.status == .movingToDestination || job.status == .queued

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                // Quiet 6px status dot (matches Sidebar sources)
                Circle()
                    .fill(statusDotColor(for: job.status))
                    .frame(width: 6, height: 6)

                // Title + single-line metadata
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.title)
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Text("→ \(job.destinationFolder.lastPathComponent)")
                            .font(StudioTheme.mono(11))
                            .foregroundStyle(StudioTheme.textMuted)
                            .lineLimit(1)

                        if !job.detailText.isEmpty {
                            Text("·")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textMuted)
                            Text(job.detailText)
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(job.status == .failed ? StudioTheme.accentError : StudioTheme.textMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: 10)

                // Tabular progress percentage when active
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
                        rowActionButton("Reveal") {
                            NSWorkspace.shared.open(job.destinationFolder)
                        }
                    }

                    if job.status == .failed || job.status == .cancelled {
                        rowActionButton("Retry") {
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
                            .frame(width: 28, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(expandedLogJobID == job.id ? StudioTheme.bgChip : Self.controlFill)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(Self.controlBorder, lineWidth: 1)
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
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 7)
                                        .fill(Self.controlFill)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 7)
                                                .stroke(Self.controlBorder, lineWidth: 1)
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
                        RoundedRectangle(cornerRadius: 7)
                            .fill(StudioTheme.bgDarkroom)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(Self.rowBorder, lineWidth: 1)
                            )
                    )
                    .onChange(of: job.logs.count) { _, _ in
                        proxy.scrollTo("log-bottom", anchor: .bottom)
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) {
            ZStack(alignment: .leading) {
                if !isLast {
                    Rectangle()
                        .fill(Self.rowBorder)
                        .frame(height: 1)
                }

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

    private var emptyQueueCard: some View {
        VStack(spacing: 4) {
            Text(downloads.jobs.isEmpty ? "No downloads yet" : "No \(filter.rawValue.lowercased()) downloads")
                .font(StudioTheme.ui(13, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
            Text("Completed assets automatically appear in your library.")
                .font(StudioTheme.ui(12))
                .foregroundStyle(StudioTheme.textMuted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                .stroke(Self.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Helpers

    private func rowActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Self.controlFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(Self.controlBorder, lineWidth: 1)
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
                        .fill(isOn.wrappedValue ? StudioTheme.accentOnline.opacity(0.14) : StudioTheme.bgDarkroom)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(isOn.wrappedValue ? StudioTheme.accentOnline.opacity(0.45) : Self.controlBorder, lineWidth: 1)
                        )
                        .frame(width: 14, height: 14)
                    if isOn.wrappedValue {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(StudioTheme.accentOnline)
                    }
                }
                Text(label)
                    .font(StudioTheme.ui(12))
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
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(StudioTheme.bgDarkroom, in: RoundedRectangle(cornerRadius: 6))
    }

    private func statusDotColor(for status: DownloadJobStatus) -> Color {
        switch status {
        case .completed: return StudioTheme.accentOnline
        case .failed: return StudioTheme.accentError
        case .cancelled: return StudioTheme.textMuted
        default: return StudioTheme.accentDownload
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
