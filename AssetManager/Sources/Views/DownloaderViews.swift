import AppKit
import SwiftUI

/// Spotlight-style ⌘D URL Intake Modal matching Figma Screen 04.
struct URLIntakeModal: View {
    @Bindable var downloads: DownloadManager
    @Bindable var library: LibraryStore

    @State private var urlInput: String = ""
    @State private var selectedEngine: DownloadEngine = .auto
    @State private var destinationURL: URL?
    @State private var stageLocally: Bool = true
    @State private var saveMetadata: Bool = true
    @State private var politeRateLimit: Bool = true
    @FocusState private var isURLFocused: Bool

    private var detectedEngine: DownloadEngine {
        selectedEngine == .auto ? downloads.detectEngine(for: urlInput) : selectedEngine
    }

    private var resolvedDestination: URL {
        destinationURL
            ?? library.defaultDownloadFolder
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.58)
                .ignoresSafeArea()
                .onTapGesture {
                    downloads.isIntakeModalPresented = false
                }

            VStack(alignment: .leading, spacing: 18) {
                // Header
                HStack {
                    Text("Download from URL")
                        .font(StudioTheme.ui(14, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                    Spacer()
                    Text("ESC to close")
                        .font(StudioTheme.mono(10.5))
                        .foregroundStyle(StudioTheme.textMuted)
                }

                // URL Input + Auto-detect Pill
                HStack(spacing: 10) {
                    Image(systemName: "link")
                        .font(.system(size: 13))
                        .foregroundStyle(StudioTheme.textSecondary)

                    TextField("Paste URL (YouTube, Vimeo, Are.na, Cosmos, Instagram...)", text: $urlInput)
                        .textFieldStyle(.plain)
                        .font(StudioTheme.mono(12.5))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .focused($isURLFocused)
                        .onSubmit { submitDownload() }

                    if !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Auto: \(detectedEngine.label)")
                            .font(StudioTheme.mono(10.5, weight: .medium))
                            .foregroundStyle(StudioTheme.accentDownload)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(StudioTheme.accentDownload.opacity(0.14))
                                    .overlay(
                                        Capsule().stroke(StudioTheme.accentDownload.opacity(0.35), lineWidth: 1)
                                    )
                            )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(StudioTheme.bgCanvas)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(StudioTheme.borderStrong, lineWidth: 1)
                        )
                )

                // Engine & Destination Row
                HStack(alignment: .top, spacing: 12) {
                    // Engine Selector
                    VStack(alignment: .leading, spacing: 6) {
                        Text("ENGINE")
                            .font(StudioTheme.eyebrow(10))
                            .tracking(0.8)
                            .foregroundStyle(StudioTheme.textMuted)

                        HStack(spacing: 2) {
                            ForEach(DownloadEngine.allCases) { eng in
                                let active = selectedEngine == eng
                                Button {
                                    selectedEngine = eng
                                } label: {
                                    Text(eng.label)
                                        .font(StudioTheme.mono(11.5, weight: active ? .medium : .regular))
                                        .foregroundStyle(active ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5)
                                                .fill(active ? StudioTheme.bgChip : Color.clear)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(StudioTheme.bgCanvas)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7)
                                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                )
                        )
                    }

                    // Destination Folder Picker
                    VStack(alignment: .leading, spacing: 6) {
                        Text("DESTINATION FOLDER")
                            .font(StudioTheme.eyebrow(10))
                            .tracking(0.8)
                            .foregroundStyle(StudioTheme.textMuted)

                        Button {
                            pickDestinationFolder()
                        } label: {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(resolvedDestination.path.hasPrefix("/Volumes/") ? StudioTheme.accentOnline : StudioTheme.textSecondary)
                                    .frame(width: 6, height: 6)
                                Text(resolvedDestination.lastPathComponent)
                                    .font(StudioTheme.ui(12, weight: .medium))
                                    .foregroundStyle(StudioTheme.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text(resolvedDestination.path.hasPrefix("/Volumes/") ? "SMB" : "Local")
                                    .font(StudioTheme.mono(10))
                                    .foregroundStyle(StudioTheme.textMuted)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 7)
                                    .fill(StudioTheme.bgCanvas)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7)
                                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                }

                // Options Strip
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 16) {
                        optionToggle("Stage locally → Move to SMB on finish", isOn: $stageLocally)
                        optionToggle("Save source metadata (.info.json)", isOn: $saveMetadata)
                    }
                    optionToggle("Rate-limit pacing & 429 backoff (recommended for Flickr / albums)", isOn: $politeRateLimit)
                }

                // Standalone Tool Status & One-Click Installer (No Homebrew needed)
                if !downloads.allToolsInstalled || downloads.isInstallingTools || downloads.toolInstallError != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            toolStatusPill("yt-dlp", installed: downloads.ytDlpPath != nil)
                            toolStatusPill("gallery-dl", installed: downloads.galleryDlPath != nil)
                            toolStatusPill("ffmpeg", installed: downloads.ffmpegPath != nil)

                            Spacer()

                            if downloads.isInstallingTools {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(downloads.toolInstallStatus ?? "Installing...")
                                        .font(StudioTheme.mono(10.5))
                                        .foregroundStyle(StudioTheme.textSecondary)
                                }
                            } else {
                                Button {
                                    Task { await downloads.installStandaloneTools() }
                                } label: {
                                    Text("Install Tools")
                                        .font(StudioTheme.ui(11.5, weight: .medium))
                                        .foregroundStyle(StudioTheme.bgCanvas)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 5))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if let err = downloads.toolInstallError {
                            Text(err)
                                .font(StudioTheme.mono(10))
                                .foregroundStyle(StudioTheme.accentError)
                        } else if !downloads.isInstallingTools {
                            Text("Downloads standalone macOS binaries into Application Support — no Homebrew required.")
                                .font(StudioTheme.ui(11))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(StudioTheme.bgCanvas)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    )
                }

                // Footer
                HStack {
                    Text("Auto-ingests into Library on completion")
                        .font(StudioTheme.ui(11.5))
                        .foregroundStyle(StudioTheme.textMuted)
                    Spacer()
                    Button {
                        submitDownload()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Add to Queue")
                                .font(StudioTheme.ui(12.5, weight: .medium))
                            Text("↵")
                                .font(StudioTheme.mono(11, weight: .medium))
                                .foregroundStyle(StudioTheme.textMuted)
                        }
                        .foregroundStyle(StudioTheme.bgCanvas)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      ? StudioTheme.textSecondary
                                      : StudioTheme.textPrimary)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 8)
                .overlay(alignment: .top) {
                    Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 22)
            .frame(width: 640)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusModal)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusModal)
                            .stroke(StudioTheme.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.55), radius: 44, y: 20)
            )
            .onAppear {
                destinationURL = library.defaultDownloadFolder
                if let clip = NSPasteboard.general.string(forType: .string),
                   clip.hasPrefix("http://") || clip.hasPrefix("https://") {
                    urlInput = clip
                }
                isURLFocused = true
            }
            .onExitCommand {
                downloads.isIntakeModalPresented = false
            }
        }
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
        .background(StudioTheme.bgSurface, in: RoundedRectangle(cornerRadius: 5))
    }

    private func optionToggle(_ label: String, isOn: Binding<Bool>) -> some View {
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
                        .frame(width: 15, height: 15)
                    if isOn.wrappedValue {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(StudioTheme.accentOnline)
                    }
                }
                Text(label)
                    .font(StudioTheme.ui(11.5))
                    .foregroundStyle(StudioTheme.textSecondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func pickDestinationFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Download Destination"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            destinationURL = url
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
            politeRateLimit: politeRateLimit
        )
        downloads.isIntakeModalPresented = false
        downloads.isQueuePopoverPresented = true
    }
}

/// Bottom-left anchored Active Download Queue Popover matching Figma Screen 04.
struct DownloadQueuePopover: View {
    @Bindable var downloads: DownloadManager
    @State private var expandedLogJobID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("DOWNLOAD QUEUE")
                    .font(StudioTheme.eyebrow(10.5))
                    .tracking(0.8)
                    .foregroundStyle(StudioTheme.textSecondary)
                Spacer()
                Text("\(downloads.activeJobCount) active · \(downloads.jobs.count) total")
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.textMuted)
            }

            if downloads.jobs.isEmpty {
                VStack(spacing: 6) {
                    Text("No active downloads")
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                    Text("Press ⌘D to download via yt-dlp or gallery-dl.")
                        .font(StudioTheme.ui(11.5))
                        .foregroundStyle(StudioTheme.textMuted)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 10) {
                        ForEach(downloads.jobs) { job in
                            jobCard(job)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }

            HStack {
                Button("Add URL (⌘D)") {
                    downloads.isQueuePopoverPresented = false
                    downloads.isIntakeModalPresented = true
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(11.5, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)

                Spacer()

                Button("Clear Done") {
                    downloads.clearCompleted()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(11.5, weight: .medium))
                .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 388)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(StudioTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(StudioTheme.borderStrong, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.45), radius: 32, y: 12)
        )
    }

    private func jobCard(_ job: DownloadJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                statusIcon(for: job.status)

                Text(job.title)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                Text(job.resolvedEngine.label)
                    .font(StudioTheme.mono(9.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(StudioTheme.bgChip, in: RoundedRectangle(cornerRadius: 4))

                Button {
                    expandedLogJobID = (expandedLogJobID == job.id) ? nil : job.id
                } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 10))
                        .foregroundStyle(expandedLogJobID == job.id ? StudioTheme.textPrimary : StudioTheme.textMuted)
                }
                .buttonStyle(.plain)
                .help("Toggle live logs")

                if job.status == .downloading || job.status == .queued {
                    Button {
                        downloads.cancelJob(job.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel download")
                }
            }

            HStack {
                Text(job.detailText)
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(job.status == .failed ? StudioTheme.accentError : StudioTheme.textMuted)
                    .lineLimit(2)

                if job.status == .failed {
                    Spacer(minLength: 6)
                    Button("Retry") {
                        downloads.retryJob(job.id)
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.mono(10, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(StudioTheme.bgChip, in: RoundedRectangle(cornerRadius: 4))
                }
            }

            if job.status == .downloading || job.status == .movingToDestination {
                if job.progress > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(StudioTheme.bgChip).frame(height: 3)
                            Capsule()
                                .fill(StudioTheme.accentDownload)
                                .frame(width: max(8, geo.size.width * job.progress), height: 3)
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

            if expandedLogJobID == job.id {
                ScrollView(.vertical) {
                    Text(job.logs.isEmpty ? "Waiting for output..." : job.logs)
                        .font(StudioTheme.mono(9.5))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 110)
                .padding(8)
                .background(StudioTheme.bgDarkroom, in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(StudioTheme.bgCanvas)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                )
        )
        .contextMenu {
            if job.status == .downloading {
                Button("Cancel Download", role: .destructive) {
                    downloads.cancelJob(job.id)
                }
            }
            Button("Copy Raw Logs") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(job.logs, forType: .string)
            }
        }
    }

    @ViewBuilder
    private func statusIcon(for status: DownloadJobStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(StudioTheme.accentOnline)
        case .failed:
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(StudioTheme.accentError)
        case .cancelled:
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(StudioTheme.textMuted)
        default:
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(StudioTheme.accentDownload)
        }
    }
}
