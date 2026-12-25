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
    @ViewState private var videoQuality: VideoQuality = .best
    @ViewState private var itemLimitText: String = ""
    @ViewState private var politeRateLimit: Bool = true
    @ViewState private var showOptions: Bool = false
    @ViewState private var isFormatMenuOpen: Bool = false
    @ViewState private var isQualityMenuOpen: Bool = false
    @ViewState private var isChoosingDestination: Bool = false
    @ViewState private var formatMenuFrame = StudioDropdownFrameBox()
    @ViewState private var qualityMenuFrame = StudioDropdownFrameBox()
    private enum FocusField: Hashable {
        case url
        case limit
    }

    @ViewState private var filter: DownloadFilter = .active
    @ViewState private var expandedLogJobID: UUID?
    @FocusState private var focusedField: FocusField?

    private var parsedItemLimit: Int? {
        let digits = itemLimitText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(digits), value > 0 else { return nil }
        return value
    }

    private var isQualityDisabled: Bool {
        selectedEngine == .galleryDl || videoFormat.isAudioOnly
    }

    private static let cardFill = Color(hex: 0x101013)
    private static let cardBorder = Color(hex: 0x1F1F26)
    private static let rowBorder = Color(hex: 0x1C1C22)
    private static let controlFill = Color(hex: 0x16161B)
    private static let controlBorder = Color(hex: 0x282832)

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
        !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isChoosingDestination
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                headerBar
                    .zIndex(5)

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
                    .frame(maxWidth: StudioTheme.pageMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { oldY, newY in
                    if abs(newY - oldY) > 1 && (isFormatMenuOpen || isQualityMenuOpen) {
                        isFormatMenuOpen = false
                        isQualityMenuOpen = false
                    }
                }
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { unfocusInputs() }
                }
            }
            .background(StudioTheme.bgDarkroom)

            StudioDropdownOverlay(
                isOpen: isFormatMenuOpen,
                alignment: .leading,
                menuWidth: 224,
                frameBox: formatMenuFrame,
                onDismiss: { isFormatMenuOpen = false }
            ) {
                ForEach(VideoFormat.allCases) { fmt in
                    StudioDropdownRow(
                        title: fmt.shortLabel,
                        subtitle: formatSubtitle(for: fmt),
                        isSelected: videoFormat == fmt
                    ) {
                        withAnimation(StudioDropdownMotion.animation) {
                            videoFormat = fmt
                            isFormatMenuOpen = false
                            if fmt.isAudioOnly {
                                isQualityMenuOpen = false
                            }
                        }
                    }
                }
            }
            .zIndex(20)

            StudioDropdownOverlay(
                isOpen: isQualityMenuOpen,
                alignment: .leading,
                menuWidth: 184,
                frameBox: qualityMenuFrame,
                onDismiss: { isQualityMenuOpen = false }
            ) {
                ForEach(VideoQuality.allCases) { quality in
                    StudioDropdownRow(
                        title: quality.shortLabel,
                        subtitle: quality.subtitle,
                        isSelected: videoQuality == quality
                    ) {
                        withAnimation(StudioDropdownMotion.animation) {
                            videoQuality = quality
                            isQualityMenuOpen = false
                        }
                    }
                }
            }
            .zIndex(20)
        }
        .onAppear {
            if activeJobs.isEmpty && !doneJobs.isEmpty {
                filter = .done
            } else {
                filter = .active
            }
            library.dismissActiveDropdown = {
                if isFormatMenuOpen || isQualityMenuOpen {
                    withAnimation(StudioDropdownMotion.animation) {
                        isFormatMenuOpen = false
                        isQualityMenuOpen = false
                    }
                    return true
                }
                if focusedField != nil {
                    unfocusInputs()
                    return true
                }
                return false
            }
            focusedField = .url
        }
        .onDisappear {
            library.dismissActiveDropdown = nil
        }
        .onChange(of: library.focusDownloadURLTrigger) { _, _ in
            focusedField = .url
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

            StudioToolbarIconButton(isActive: false) {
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
                        .focused($focusedField, equals: .url)
                        .onSubmit { submitDownload() }

                    // Condensed Download button
                    DownloadPrimaryActionButton(canSubmit: canSubmit) {
                        submitDownload()
                    }
                }
                .padding(.leading, StudioTheme.cardRowInset)
                .padding(.trailing, 8)
                .padding(.vertical, 8)

                Rectangle()
                    .fill(Self.rowBorder)
                    .frame(height: 1)

                // Quiet Options disclosure footer (technical controls stay hidden until clicked)
                VStack(alignment: .leading, spacing: 0) {
                    OptionsDisclosureRow(isExpanded: showOptions) {
                        unfocusInputs()
                        withAnimation(StudioMotion.easeOut(duration: 0.16)) {
                            showOptions.toggle()
                        }
                    }

                    if showOptions {
                        optionsBody
                            .transition(.opacity)
                    }
                }
            }
            .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                    .stroke(focusedField == .url ? StudioTheme.borderStrong : Self.cardBorder, lineWidth: 1)
            )
        }
    }

    private var optionsBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(Self.rowBorder)
                .frame(height: 1)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    engineSegmentedControl
                    formatDropdownTrigger
                    qualityDropdownTrigger

                    Rectangle()
                        .fill(Self.cardBorder)
                        .frame(width: 1, height: 14)
                        .padding(.horizontal, 2)

                    limitFieldControl

                    Spacer(minLength: 8)

                    avoidSiteBlocksToggle
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        engineSegmentedControl
                        formatDropdownTrigger
                        qualityDropdownTrigger
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        limitFieldControl
                        Spacer(minLength: 8)
                        avoidSiteBlocksToggle
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    engineSegmentedControl
                    HStack(spacing: 8) {
                        formatDropdownTrigger
                        qualityDropdownTrigger
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 8) {
                        limitFieldControl
                        Spacer(minLength: 8)
                        avoidSiteBlocksToggle
                    }
                }
            }
            .padding(.horizontal, StudioTheme.cardRowInset)
            .padding(.vertical, 12)
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { unfocusInputs() }
            }
        }
    }

    private var engineSegmentedControl: some View {
        // Optional manual engine override (neither selected = automatic detection)
        HStack(spacing: 2) {
            ForEach([DownloadEngine.ytDlp, DownloadEngine.galleryDl]) { eng in
                let active = selectedEngine == eng
                EngineSegmentButton(
                    label: eng.label,
                    isActive: active,
                    helpText: active ? "Click again to return to automatic engine selection" : "Force \(eng.label) for this download"
                ) {
                    unfocusInputs()
                    selectedEngine = active ? .auto : eng
                    if selectedEngine == .galleryDl && (isFormatMenuOpen || isQualityMenuOpen) {
                        withAnimation(StudioDropdownMotion.animation) {
                            isFormatMenuOpen = false
                            isQualityMenuOpen = false
                        }
                    }
                }
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(StudioTheme.bgDarkroom)
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(Self.controlBorder, lineWidth: 1)
                )
        )
    }

    private var formatDropdownTrigger: some View {
        StudioDropdownTrigger(
            label: videoFormat.shortLabel,
            isOpen: isFormatMenuOpen,
            width: 76,
            height: StudioTheme.controlHeight,
            useMono: true,
            isDisabled: selectedEngine == .galleryDl,
            frameBox: formatMenuFrame
        ) {
            unfocusInputs()
            isQualityMenuOpen = false
            isFormatMenuOpen.toggle()
        }
        .help(selectedEngine == .galleryDl ? "Format applies to yt-dlp video/audio downloads only" : "Output format for yt-dlp downloads")
    }

    private var qualityDropdownTrigger: some View {
        StudioDropdownTrigger(
            label: videoQuality.shortLabel,
            isOpen: isQualityMenuOpen,
            width: 82,
            height: StudioTheme.controlHeight,
            useMono: true,
            isDisabled: isQualityDisabled,
            frameBox: qualityMenuFrame
        ) {
            unfocusInputs()
            isFormatMenuOpen = false
            isQualityMenuOpen.toggle()
        }
        .help(isQualityDisabled ? "Quality cap applies to yt-dlp video downloads only" : "Maximum video resolution for yt-dlp downloads")
    }

    private var limitFieldControl: some View {
        HStack(spacing: 8) {
            Text("Limit")
                .font(StudioTheme.ui(11.5))
                .foregroundStyle(StudioTheme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            TextField("All", text: $itemLimitText)
                .textFieldStyle(.plain)
                .font(StudioTheme.mono(11))
                .foregroundStyle(StudioTheme.textPrimary)
                .multilineTextAlignment(.center)
                .focused($focusedField, equals: .limit)
                .onSubmit { unfocusInputs() }
                .frame(width: 50, height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(Color(hex: 0x141418))
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(focusedField == .limit ? StudioTheme.borderStrong : Self.controlBorder, lineWidth: 1)
                        )
                )
                .onChange(of: itemLimitText) { _, newValue in
                    let filtered = String(newValue.filter(\.isNumber).prefix(6))
                    if filtered != newValue {
                        itemLimitText = filtered
                    }
                }
        }
        .help("Optional max number of items to grab from a gallery or playlist (leave blank for all)")
    }

    private var avoidSiteBlocksToggle: some View {
        optionToggle(
            "Avoid site blocks",
            help: "Paces requests and automatically backs off on rate limits (recommended for Flickr, Instagram & large albums).",
            isOn: $politeRateLimit
        )
    }

    // MARK: - Tool Installer Banner (Shown Only When Missing Tools)

    private var toolInstallerBanner: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                toolStatusPills

                if let err = downloads.toolInstallError {
                    Text(err)
                        .font(StudioTheme.mono(10.5))
                        .foregroundStyle(StudioTheme.accentError)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                toolInstallerAction
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    toolStatusPills
                    Spacer(minLength: 0)
                }

                if let err = downloads.toolInstallError {
                    Text(err)
                        .font(StudioTheme.mono(10.5))
                        .foregroundStyle(StudioTheme.accentError)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    toolInstallerAction
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, StudioTheme.cardRowInset)
        .padding(.vertical, 12)
        .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                .stroke(Self.cardBorder, lineWidth: 1)
        )
    }

    private var toolStatusPills: some View {
        HStack(spacing: 8) {
            toolStatusPill("yt-dlp", installed: downloads.ytDlpPath != nil)
            toolStatusPill("gallery-dl", installed: downloads.galleryDlPath != nil)
            toolStatusPill("ffmpeg", installed: downloads.ffmpegPath != nil)
        }
    }

    @ViewBuilder
    private var toolInstallerAction: some View {
        if downloads.isInstallingTools {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(downloads.toolInstallStatus ?? "Installing…")
                    .font(StudioTheme.mono(11))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(1)
            }
        } else {
            InstallToolsButton {
                Task { await downloads.installStandaloneTools() }
            }
        }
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
                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            ForEach(DownloadFilter.allCases) { tab in
                                QueueFilterTabButton(
                                    title: tab.rawValue,
                                    count: count(for: tab),
                                    isSelected: filter == tab
                                ) {
                                    withAnimation(StudioMotion.easeOut(duration: 0.14)) {
                                        filter = tab
                                    }
                                }
                            }
                        }

                        if !doneJobs.isEmpty {
                            Rectangle()
                                .fill(Self.controlBorder)
                                .frame(width: 1, height: 12)

                            ClearFinishedButton {
                                withAnimation(StudioMotion.easeOut(duration: 0.16)) {
                                    downloads.clearCompleted()
                                }
                            }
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
                .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                        .stroke(Self.cardBorder, lineWidth: 1)
                )
            }
        }
    }

    private func transferRow(_ job: DownloadJob, isLast: Bool) -> some View {
        let isActive = job.status == .downloading || job.status == .movingToDestination || job.status == .queued
        let clampedProgress = min(1.0, max(0.0, job.progress.isFinite ? job.progress : 0))

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                // Quiet 6px status dot (matches Sidebar sources)
                Circle()
                    .fill(statusDotColor(for: job.status))
                    .frame(width: 6, height: 6)

                // Title + single-line metadata
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.title)
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(job.title)

                    HStack(spacing: 4) {
                        Text("→ \(job.destinationFolder.lastPathComponent)")
                            .font(StudioTheme.mono(11))
                            .foregroundStyle(StudioTheme.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(-1)

                        if !job.detailText.isEmpty {
                            Text("·")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textMuted)
                            Text(job.detailText)
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(job.status == .failed ? StudioTheme.accentError : StudioTheme.textMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(job.detailText)
                        }
                    }
                }

                Spacer(minLength: 12)

                // Tabular progress percentage when active
                if let total = job.totalFiles, total > 0, job.status == .downloading {
                    Text("\(job.filesDownloaded)/\(total) · \(Int(clampedProgress * 100))%")
                        .font(StudioTheme.mono(11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                        .fixedSize()
                } else if job.status == .downloading && clampedProgress > 0 {
                    Text("\(Int(clampedProgress * 100))%")
                        .font(StudioTheme.mono(11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                        .fixedSize()
                }

                // Contextual actions
                HStack(spacing: 8) {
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

                    RowIconButton(
                        systemName: "terminal",
                        iconSize: 11,
                        iconWeight: .regular,
                        isActive: expandedLogJobID == job.id,
                        helpText: "Toggle live logs"
                    ) {
                        withAnimation(StudioMotion.easeOut(duration: 0.14)) {
                            expandedLogJobID = (expandedLogJobID == job.id) ? nil : job.id
                        }
                    }

                    if job.status == .downloading || job.status == .queued {
                        RowIconButton(
                            systemName: "xmark",
                            iconSize: 10.5,
                            iconWeight: .semibold,
                            isActive: false,
                            helpText: "Cancel download"
                        ) {
                            downloads.cancelJob(job.id)
                        }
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
        .padding(.horizontal, StudioTheme.cardRowInset)
        .padding(.vertical, 16)
        .overlay(alignment: .bottom) {
            ZStack(alignment: .leading) {
                if !isLast {
                    Rectangle()
                        .fill(Self.rowBorder)
                        .frame(height: 1)
                }

                if isActive {
                    if clampedProgress > 0 {
                        Rectangle()
                            .fill(StudioTheme.accentDownload)
                            .frame(height: 2)
                            .scaleEffect(x: max(0.015, clampedProgress), y: 1, anchor: .leading)
                            .animation(StudioMotion.shouldReduceMotion ? nil : .linear(duration: 0.18), value: clampedProgress)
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
        .padding(.vertical, 32)
        .background(Self.cardFill, in: RoundedRectangle(cornerRadius: StudioTheme.radiusMenu))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                .stroke(Self.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Helpers

    private func rowActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        RowActionButton(title: title, action: action)
    }

    private func optionToggle(_ label: String, help: String, isOn: Binding<Bool>) -> some View {
        OptionToggleButton(label: label, helpText: help, isOn: isOn) {
            unfocusInputs()
        }
    }

    private func toolStatusPill(_ name: String, installed: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(installed ? StudioTheme.accentOnline : StudioTheme.accentOffline)
                .frame(width: 6, height: 6)
            Text(name)
                .font(StudioTheme.mono(10.5, weight: .medium))
                .foregroundStyle(installed ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(StudioTheme.pillRegular)
        .background(StudioTheme.bgDarkroom, in: RoundedRectangle(cornerRadius: 6))
    }

    private func formatSubtitle(for fmt: VideoFormat) -> String {
        switch fmt {
        case .mp4:  return "Best compatibility"
        case .mkv:  return "Highest quality"
        case .webm: return "Native YouTube"
        case .mp3:  return "Audio only"
        case .wav:  return "Lossless audio"
        }
    }

    private func statusDotColor(for status: DownloadJobStatus) -> Color {
        switch status {
        case .completed: return StudioTheme.accentOnline
        case .failed: return StudioTheme.accentError
        case .cancelled: return StudioTheme.textMuted
        default: return StudioTheme.accentDownload
        }
    }

    private func unfocusInputs() {
        focusedField = nil
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    private func submitDownload() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isChoosingDestination else { return }

        let engine = selectedEngine
        let polite = politeRateLimit
        let format = videoFormat
        let quality = videoQuality
        let limit = parsedItemLimit
        let initialDirectory = DownloadManager.defaultDestination(fallback: library.defaultDownloadFolder)
        isChoosingDestination = true

        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.title = "Save Download To"
            panel.prompt = "Download"
            panel.directoryURL = initialDirectory
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true

            let completion: (NSApplication.ModalResponse) -> Void = { response in
                DispatchQueue.main.async {
                    isChoosingDestination = false
                    guard response == .OK, let chosenURL = panel.url else { return }
                    DownloadManager.rememberLastDestination(chosenURL)
                    downloads.enqueue(
                        rawURLs: trimmed,
                        engine: engine,
                        destination: chosenURL,
                        stageLocally: true,
                        saveMetadata: true,
                        politeRateLimit: polite,
                        videoFormat: format,
                        videoQuality: quality,
                        itemLimit: limit
                    )
                    filter = .active
                    urlInput = ""
                }
            }

            if let window = NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }
}

// MARK: - Interactive Controls (Hover + Press Feedback)

private struct DownloadPrimaryActionButton: View {
    let canSubmit: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    private static let controlFill = Color(hex: 0x16161B)
    private static let controlBorder = Color(hex: 0x282832)

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(canSubmit ? StudioTheme.bgDarkroom : StudioTheme.textMuted)
                .frame(width: StudioTheme.controlHeight, height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(canSubmit ? StudioTheme.textPrimary : Self.controlFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(canSubmit ? Color.clear : Self.controlBorder, lineWidth: 1)
                        )
                )
                .opacity(canSubmit && isHovered ? 0.88 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(!canSubmit)
        .onHover { isHovered = $0 }
        .help("Download (↵)")
    }
}

private struct OptionsDisclosureRow: View {
    let isExpanded: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text("Options")
                    .font(StudioTheme.ui(12))
                Spacer()
            }
            .foregroundStyle((isExpanded || isHovered) ? StudioTheme.textPrimary : StudioTheme.textSecondary)
            .padding(.horizontal, StudioTheme.cardRowInset)
            .padding(.vertical, 8)
            .background(isHovered ? Color(hex: 0x16161B) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle(pressedScale: 0.99))
        .onHover { isHovered = $0 }
    }
}

private struct EngineSegmentButton: View {
    let label: String
    let isActive: Bool
    let helpText: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(StudioTheme.mono(10.5, weight: .medium))
                .foregroundStyle(isActive ? StudioTheme.textPrimary : (isHovered ? StudioTheme.textSecondary : StudioTheme.textMuted))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: StudioTheme.controlHeight - 4) // sits inside 2pt padding → 30pt total
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isActive ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(isActive ? StudioTheme.borderStrong : Color.clear, lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

private struct OptionToggleButton: View {
    let label: String
    let helpText: String
    @Binding var isOn: Bool
    let onBeforeToggle: () -> Void
    @ViewState private var isHovered = false

    private static let controlBorder = Color(hex: 0x282832)

    var body: some View {
        Button {
            onBeforeToggle()
            isOn.toggle()
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isOn ? StudioTheme.textPrimary : StudioTheme.bgDarkroom)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(isOn ? StudioTheme.textPrimary : (isHovered ? StudioTheme.borderStrong : Self.controlBorder), lineWidth: 1)
                        )
                        .frame(width: 14, height: 14)
                    if isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(StudioTheme.bgDarkroom)
                    }
                }
                Text(label)
                    .font(StudioTheme.ui(12))
                    .foregroundStyle((isOn || isHovered) ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

private struct InstallToolsButton: View {
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("Install Standalone Tools")
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.bgDarkroom)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl))
                .opacity(isHovered ? 0.88 : 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct QueueFilterTabButton: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(StudioTheme.ui(12, weight: isSelected ? .medium : .regular))
                    .foregroundStyle((isSelected || isHovered) ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                if count > 0 {
                    Text("\(count)")
                        .font(StudioTheme.mono(10.5))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? StudioTheme.textSecondary : StudioTheme.textMuted)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(StudioTheme.pillRegular)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isSelected ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct ClearFinishedButton: View {
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("Clear finished")
                .font(StudioTheme.ui(12))
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .padding(StudioTheme.pillRegular)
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

private struct RowActionButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    private static let controlFill = Color(hex: 0x16161B)
    private static let controlBorder = Color(hex: 0x282832)

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered ? Color(hex: 0x1D1D24) : Self.controlFill)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(isHovered ? StudioTheme.borderStrong : Self.controlBorder, lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct RowIconButton: View {
    let systemName: String
    let iconSize: CGFloat
    let iconWeight: Font.Weight
    let isActive: Bool
    let helpText: String
    let action: () -> Void
    @ViewState private var isHovered = false

    private static let controlFill = Color(hex: 0x16161B)
    private static let controlBorder = Color(hex: 0x282832)

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle((isActive || isHovered) ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: StudioTheme.controlHeight, height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isActive ? StudioTheme.bgChip : (isHovered ? Color(hex: 0x1D1D24) : Self.controlFill))
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke((isActive || isHovered) ? StudioTheme.borderStrong : Self.controlBorder, lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}
