import Foundation
import Observation

@MainActor
@Observable
final class DownloadManager {
    var jobs: [DownloadJob] = []

    // Standalone tool management (zero Homebrew required on MacBook Air)
    var isInstallingTools: Bool = false
    var toolInstallStatus: String?
    var toolInstallError: String?
    var toolAvailabilityVersion: Int = 0
    var lastToolUpdateDate: Date?

    /// Optional browser session used for `--cookies-from-browser` in both `yt-dlp` and `gallery-dl`.
    var cookieBrowser: BrowserCookieSource = .off {
        didSet {
            UserDefaults.standard.set(cookieBrowser.rawValue, forKey: Self.cookieBrowserDefaultsKey)
        }
    }

    nonisolated static let cookieBrowserDefaultsKey = "AssetManager.downloadCookieBrowser"
    nonisolated static let lastToolUpdateDefaultsKey = "AssetManager.lastToolUpdateDate"
    private static let weeklyToolUpdateInterval: TimeInterval = 7 * 24 * 3600

    struct PendingMoveState {
        let workDir: URL
        let stagingArchive: URL
        let permanentArchive: URL
    }

    /// Maps each job ID to its currently active run's unique attempt ID so stale callbacks
    /// (probe tasks, stdout chunks, termination handlers) from a cancelled attempt can never
    /// interfere with an immediately retried attempt.
    var activeAttemptByJob: [UUID: UUID] = [:]
    private var activeProcesses: [UUID: Process] = [:] // keyed by attemptID
    private var ytDlpStreamStage: [UUID: Int] = [:] // keyed by attemptID (0 = video, 1 = audio)
    var pendingMoveByJob: [UUID: PendingMoveState] = [:]
    let stagingRoot: URL
    let managedBinDir: URL

    /// Called with the folder the files were saved to.
    var onDownloadCompleted: ((URL) -> Void)?

    init(
        stagingRoot customStagingRoot: URL? = nil,
        managedBinDir customBinDir: URL? = nil,
        startBackgroundTasks: Bool = true
    ) {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        stagingRoot = customStagingRoot ?? caches.appendingPathComponent("com.atelier.AssetManager/Staging", isDirectory: true)
        try? fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        managedBinDir = customBinDir ?? appSupport.appendingPathComponent("AssetManager/bin", isDirectory: true)
        try? fm.createDirectory(at: managedBinDir, withIntermediateDirectories: true)

        if startBackgroundTasks {
            if let savedBrowser = UserDefaults.standard.string(forKey: Self.cookieBrowserDefaultsKey),
               let parsed = BrowserCookieSource(rawValue: savedBrowser) {
                cookieBrowser = parsed
            }
            if let savedTime = UserDefaults.standard.object(forKey: Self.lastToolUpdateDefaultsKey) as? Double {
                lastToolUpdateDate = Date(timeIntervalSince1970: savedTime)
            }

            // Sweep abandoned staging directories left behind by crashes or force-quits (>24h old).
            let staging = stagingRoot
            Task.detached(priority: .background) {
                Self.cleanupStaleStaging(in: staging)
            }

            scheduleWeeklyToolUpdateIfNeeded()
        }
    }

    var activeJobCount: Int {
        jobs.filter { $0.status == .downloading || $0.status == .movingToDestination || $0.status == .queued }.count
    }

    var ytDlpPath: String? {
        _ = toolAvailabilityVersion
        return findBinary("yt-dlp") ?? findBinary("youtube-dl")
    }
    var galleryDlPath: String? {
        _ = toolAvailabilityVersion
        return findBinary("gallery-dl")
    }
    var ffmpegPath: String? {
        _ = toolAvailabilityVersion
        return findBinary("ffmpeg")
    }

    var allToolsInstalled: Bool {
        ytDlpPath != nil && galleryDlPath != nil && ffmpegPath != nil
    }

    /// Downloads official standalone macOS binaries into ~/Library/Application Support/AssetManager/bin
    /// so the MacBook Air needs zero Homebrew or Python setup.
    func installStandaloneTools() async {
        guard !isInstallingTools else { return }
        isInstallingTools = true
        toolInstallError = nil
        defer {
            isInstallingTools = false
            toolAvailabilityVersion += 1
        }

        let binDir = managedBinDir

        do {
            if ytDlpPath == nil {
                toolInstallStatus = "Downloading yt-dlp..."
                let url = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos")!
                try await downloadExecutable(from: url, to: binDir.appendingPathComponent("yt-dlp"))
            }

            if galleryDlPath == nil {
                toolInstallStatus = "Downloading gallery-dl..."
                let url = URL(string: "https://github.com/gdl-org/builds/releases/latest/download/gallery-dl_macos")!
                try await downloadExecutable(from: url, to: binDir.appendingPathComponent("gallery-dl"))
            }

            if ffmpegPath == nil {
                toolInstallStatus = "Downloading ffmpeg (Apple Silicon)..."
                let url = URL(string: "https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip")!
                try await downloadAndExtractZipBinary(from: url, binaryName: "ffmpeg", into: binDir)
            }

            toolInstallStatus = "All tools ready"
            recordToolUpdateNow()
        } catch {
            toolInstallError = error.localizedDescription
            toolInstallStatus = nil
        }
    }

    /// Re-downloads the latest `yt-dlp` and `gallery-dl` binaries (and installs `ffmpeg` only if missing).
    func updateStandaloneTools() async {
        guard !isInstallingTools, activeJobCount == 0 else { return }
        isInstallingTools = true
        toolInstallError = nil
        defer {
            isInstallingTools = false
            toolAvailabilityVersion += 1
        }

        let binDir = managedBinDir

        do {
            toolInstallStatus = "Updating yt-dlp…"
            let ytURL = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos")!
            try await downloadExecutable(from: ytURL, to: binDir.appendingPathComponent("yt-dlp"))

            toolInstallStatus = "Updating gallery-dl…"
            let gdlURL = URL(string: "https://github.com/gdl-org/builds/releases/latest/download/gallery-dl_macos")!
            try await downloadExecutable(from: gdlURL, to: binDir.appendingPathComponent("gallery-dl"))

            if ffmpegPath == nil {
                toolInstallStatus = "Downloading ffmpeg…"
                let ffURL = URL(string: "https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip")!
                try await downloadAndExtractZipBinary(from: ffURL, binaryName: "ffmpeg", into: binDir)
            }

            recordToolUpdateNow()
            toolInstallStatus = "Tools up to date"
        } catch {
            toolInstallError = error.localizedDescription
            toolInstallStatus = nil
        }
    }

    private func recordToolUpdateNow() {
        let now = Date()
        lastToolUpdateDate = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastToolUpdateDefaultsKey)
    }

    private func scheduleWeeklyToolUpdateIfNeeded() {
        let fm = FileManager.default
        let hasManagedTools = fm.isExecutableFile(atPath: managedBinDir.appendingPathComponent("yt-dlp").path)
            || fm.isExecutableFile(atPath: managedBinDir.appendingPathComponent("gallery-dl").path)
        guard hasManagedTools else { return }
        if let last = lastToolUpdateDate, Date().timeIntervalSince(last) < Self.weeklyToolUpdateInterval {
            return
        }
        Task { @MainActor [weak self] in
            // Wait briefly after launch so startup stays instantaneous and never contends with launch work.
            try? await Task.sleep(for: .seconds(15))
            guard let self, self.activeJobCount == 0, !self.isInstallingTools else { return }
            await self.updateStandaloneTools()
        }
    }

    private func downloadExecutable(from remoteURL: URL, to destination: URL) async throws {
        let (tempURL, response) = try await URLSession.shared.download(from: remoteURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "ToolInstaller", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(destination.lastPathComponent)"
            ])
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: tempURL, to: destination)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        let destPath = destination.path
        await Task.detached(priority: .userInitiated) {
            Self.clearQuarantine(at: destPath)
        }.value
    }

    private func downloadAndExtractZipBinary(from remoteURL: URL, binaryName: String, into binDir: URL) async throws {
        let (tempZip, response) = try await URLSession.shared.download(from: remoteURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "ToolInstaller", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(binaryName)"
            ])
        }
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let extractDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            defer {
                try? fm.removeItem(at: extractDir)
                try? fm.removeItem(at: tempZip)
            }

            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-xk", tempZip.path, extractDir.path]
            unzip.standardOutput = FileHandle.nullDevice
            unzip.standardError = FileHandle.nullDevice
            try unzip.run()
            unzip.waitUntilExit()

            guard let extractedBinary = Self.findExtractedBinary(named: binaryName, in: extractDir) else {
                throw NSError(domain: "ToolInstaller", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "\(binaryName) not found inside downloaded archive"
                ])
            }

            let destination = binDir.appendingPathComponent(binaryName)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: extractedBinary, to: destination)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            Self.clearQuarantine(at: destination.path)
        }.value
    }

    private nonisolated static func findExtractedBinary(named binaryName: String, in directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return nil
        }
        while let fileURL = enumerator.nextObject() as? URL {
            if fileURL.lastPathComponent == binaryName {
                return fileURL
            }
        }
        return nil
    }

    private nonisolated static func clearQuarantine(at path: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        proc.arguments = ["-d", "com.apple.quarantine", path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    private nonisolated static func cleanupStaleStaging(in root: URL) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for dir in items {
            let mod = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if mod < cutoff {
                try? fm.removeItem(at: dir)
            }
        }
    }

    func detectEngine(for urlString: String) -> DownloadEngine {
        let lower = urlString.lowercased()
        let videoHosts = ["youtube.com", "youtu.be", "vimeo.com", "twitch.tv", "tiktok.com", "dailymotion.com", "loom.com"]
        if videoHosts.contains(where: { lower.contains($0) }) {
            return .ytDlp
        }
        return .galleryDl
    }

    /// Validates that a user-pasted line is a safe `http`/`https` URL (never a CLI flag like `--exec=...`
    /// or `file://` path).
    nonisolated static func validateDownloadURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        return trimmed
    }

    nonisolated static let lastDestinationDefaultsKey = "AssetManager.lastDownloadDestinationPath"

    /// Returns the last folder the user downloaded to (if it still exists on disk),
    /// otherwise falls back to the provided folder or `~/Downloads`.
    nonisolated static func defaultDestination(
        fallback: URL?,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> URL {
        if let savedPath = userDefaults.string(forKey: lastDestinationDefaultsKey),
           !savedPath.isEmpty {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: savedPath, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: savedPath, isDirectory: true)
            }
        }
        if let fallback {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: fallback.path, isDirectory: &isDir), isDir.boolValue {
                return fallback
            }
        }
        return fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first!
    }

    nonisolated static func rememberLastDestination(
        _ url: URL,
        userDefaults: UserDefaults = .standard
    ) {
        userDefaults.set(url.path, forKey: lastDestinationDefaultsKey)
    }

    /// Deterministic per-destination archive path inside Application Support so re-downloading
    /// into the same folder skips already-downloaded items without placing dotfiles on the NAS.
    nonisolated static func archiveFileURL(for destination: URL, appSupportRoot: URL? = nil) -> URL {
        let base = appSupportRoot
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("AssetManager/archives", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let normalized = destination.standardizedFileURL.path
        var hash: UInt64 = 14695981039346656037 // FNV-1a 64-bit offset basis
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let hex = String(format: "%016llx", hash)
        return base.appendingPathComponent("\(hex).txt")
    }

    /// Returns true when a URL is a single-video link that happens to carry a `list=` query
    /// parameter (e.g. a YouTube watch link copied from a Mix), so `--no-playlist` prevents
    /// accidentally downloading dozens of unrelated videos. Explicit `/playlist` URLs return false.
    nonisolated static func shouldDisablePlaylist(for urlString: String) -> Bool {
        guard let comps = URLComponents(string: urlString),
              let items = comps.queryItems,
              items.contains(where: { $0.name.lowercased() == "list" && !($0.value ?? "").isEmpty }) else {
            return false
        }
        let path = comps.path.lowercased()
        if path == "/playlist" || path.hasPrefix("/playlist/") {
            return false
        }
        return true
    }

    /// Pure CLI argument builder for `yt-dlp` and `gallery-dl` (unit-tested offline).
    nonisolated static func buildArguments(
        for job: DownloadJob,
        safeURL: String,
        workDir: URL,
        ffmpegPath: String?,
        cookieBrowser: BrowserCookieSource,
        archiveFile: URL
    ) -> [String] {
        var args: [String] = []
        if job.resolvedEngine == .ytDlp {
            args.append(contentsOf: ["--newline", "--progress", "-P", workDir.path, "-o", "%(title)s.%(ext)s"])
            args.append(contentsOf: job.videoFormat.ytDlpArgs(quality: job.videoQuality))
            args.append(contentsOf: ["--download-archive", archiveFile.path])
            if Self.shouldDisablePlaylist(for: safeURL) {
                args.append("--no-playlist")
            }
            if let limit = job.itemLimit, limit > 0 {
                args.append(contentsOf: ["--playlist-end", "\(limit)"])
            }
            if let cookieArg = cookieBrowser.cliArgument {
                args.append(contentsOf: ["--cookies-from-browser", cookieArg])
            }
            if let ffmpeg = ffmpegPath {
                args.append(contentsOf: ["--ffmpeg-location", URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path])
            }
            if job.politeRateLimit {
                args.append(contentsOf: ["--retries", "5", "--sleep-requests", "1"])
            }
            if job.saveMetadata {
                args.append("--write-info-json")
            }
            args.append("--")
            args.append(safeURL)
        } else {
            args.append(contentsOf: ["-d", workDir.path])
            args.append(contentsOf: ["--download-archive", archiveFile.path])
            if let limit = job.itemLimit, limit > 0 {
                args.append(contentsOf: ["--range", "1-\(limit)"])
            }
            if let cookieArg = cookieBrowser.cliArgument {
                args.append(contentsOf: ["--cookies-from-browser", cookieArg])
            }
            if job.politeRateLimit {
                args.append(contentsOf: [
                    "--sleep", "1.0-2.5",
                    "--sleep-request", "1.5-3.0",
                    "--sleep-429", "60",
                    "--retries", "8"
                ])
            }
            if job.saveMetadata {
                args.append("--write-metadata")
            }
            args.append("--")
            args.append(safeURL)
        }
        return args
    }

    func enqueue(
        rawURLs: String,
        engine: DownloadEngine,
        destination: URL,
        stageLocally: Bool,
        saveMetadata: Bool,
        politeRateLimit: Bool = true,
        videoFormat: VideoFormat = .mp4,
        videoQuality: VideoQuality = .best,
        itemLimit: Int? = nil
    ) {
        let lines = rawURLs
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for rawLine in lines {
            guard let urlStr = Self.validateDownloadURL(rawLine) else {
                var rejected = DownloadJob(
                    sourceURL: rawLine,
                    resolvedEngine: engine == .auto ? .ytDlp : engine,
                    destinationFolder: destination,
                    stageLocally: stageLocally,
                    saveMetadata: saveMetadata,
                    politeRateLimit: politeRateLimit,
                    videoFormat: videoFormat,
                    videoQuality: videoQuality,
                    itemLimit: itemLimit
                )
                rejected.status = .failed
                rejected.detailText = "Invalid URL (only http:// and https:// links are allowed)"
                jobs.insert(rejected, at: 0)
                continue
            }
            let resolved = engine == .auto ? detectEngine(for: urlStr) : engine
            let job = DownloadJob(
                sourceURL: urlStr,
                resolvedEngine: resolved,
                destinationFolder: destination,
                stageLocally: stageLocally,
                saveMetadata: saveMetadata,
                politeRateLimit: politeRateLimit,
                videoFormat: videoFormat,
                videoQuality: videoQuality,
                itemLimit: itemLimit
            )
            jobs.insert(job, at: 0)
            startJob(job.id)
        }
    }

    /// Serializes reads/merges/writes to permanent download archive files so concurrent downloads
    /// targeting the same destination folder never overwrite each other's history entries.
    private nonisolated static let archiveLock = NSLock()

    /// Copies the destination's permanent archive to a per-attempt temporary archive so failed or
    /// cancelled staged downloads never pollute the permanent archive and cause retries to skip files.
    nonisolated static func prepareStagingArchive(permanentArchive: URL, stagingArchive: URL) {
        archiveLock.withLock {
            let fm = FileManager.default
            try? fm.removeItem(at: stagingArchive)
            if fm.fileExists(atPath: permanentArchive.path) {
                try? fm.copyItem(at: permanentArchive, to: stagingArchive)
            }
        }
    }

    /// Atomically merges new entries from a completed staged download's temporary archive into the
    /// destination's permanent archive ONLY after files have been safely delivered to the destination.
    nonisolated static func commitStagingArchive(from stagingArchive: URL, into permanentArchive: URL) {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: stagingArchive) }
        guard let stagedText = try? String(contentsOf: stagingArchive, encoding: .utf8) else { return }
        archiveLock.withLock {
            let existingText = (try? String(contentsOf: permanentArchive, encoding: .utf8)) ?? ""
            var seen = Set<String>()
            var merged: [String] = []
            for line in existingText.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                    merged.append(trimmed)
                }
            }
            var addedAny = false
            for line in stagedText.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                    merged.append(trimmed)
                    addedAny = true
                }
            }
            guard addedAny else { return }
            let payload = merged.joined(separator: "\n") + "\n"
            try? fm.createDirectory(at: permanentArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? payload.write(to: permanentArchive, atomically: true, encoding: .utf8)
        }
    }

    /// Unique staging directory and sibling temporary archive path for a single download attempt.
    nonisolated static func attemptPaths(in stagingRoot: URL, attemptID: UUID) -> (workDir: URL, stagingArchive: URL) {
        let workDir = stagingRoot.appendingPathComponent(attemptID.uuidString, isDirectory: true)
        let stagingArchive = stagingRoot.appendingPathComponent("\(attemptID.uuidString)_archive.txt")
        return (workDir, stagingArchive)
    }

    func retryJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }

        // If a previous attempt already finished downloading into staging and only failed while
        // moving files to the destination (e.g. NAS was offline), deliver those staged files directly
        // instead of deleting them or re-downloading.
        if let pending = pendingMoveByJob.removeValue(forKey: id),
           let items = try? FileManager.default.contentsOfDirectory(atPath: pending.workDir.path),
           !items.isEmpty {
            let attemptID = UUID()
            activeAttemptByJob[id] = attemptID
            Task { @MainActor [weak self] in
                await self?.deliverStagedFiles(
                    jobID: id,
                    attemptID: attemptID,
                    workDir: pending.workDir,
                    stagingArchive: pending.stagingArchive,
                    permanentArchive: pending.permanentArchive
                )
            }
            return
        }

        jobs[idx].status = .queued
        jobs[idx].progress = 0
        jobs[idx].filesDownloaded = 0
        jobs[idx].totalFiles = nil
        jobs[idx].detailText = "Retrying..."
        jobs[idx].logs = ""
        startJob(id)
    }

    func cancelJob(_ id: UUID) {
        let oldAttempt = activeAttemptByJob.removeValue(forKey: id)
        if let oldAttempt, let proc = activeProcesses.removeValue(forKey: oldAttempt) {
            proc.terminate()
        }
        if let oldAttempt {
            ytDlpStreamStage.removeValue(forKey: oldAttempt)
        }
        if let pending = pendingMoveByJob.removeValue(forKey: id) {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: pending.workDir)
                try? FileManager.default.removeItem(at: pending.stagingArchive)
            }
        }
        if let idx = jobs.firstIndex(where: { $0.id == id }) {
            let wasMoving = jobs[idx].status == .movingToDestination
            let staged = jobs[idx].stageLocally
            jobs[idx].status = .cancelled
            jobs[idx].detailText = "Cancelled"
            // Never delete this attempt's staging folder concurrently while `moveContents` is still copying
            // from it; `deliverStagedFiles` cleans up its own attempt folder as soon as the copy finishes.
            if staged && !wasMoving, let oldAttempt {
                let paths = Self.attemptPaths(in: stagingRoot, attemptID: oldAttempt)
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: paths.workDir)
                    try? FileManager.default.removeItem(at: paths.stagingArchive)
                }
            }
        }
    }

    func terminateAllActiveProcesses() {
        for (_, proc) in activeProcesses where proc.isRunning {
            proc.terminate()
        }
        activeProcesses.removeAll()
        activeAttemptByJob.removeAll()
    }

    func clearCompleted() {
        let removedIDs = Set(jobs.filter { $0.status == .completed || $0.status == .cancelled || $0.status == .failed }.map(\.id))
        for rid in removedIDs {
            if let pending = pendingMoveByJob.removeValue(forKey: rid) {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: pending.workDir)
                    try? FileManager.default.removeItem(at: pending.stagingArchive)
                }
            }
        }
        jobs.removeAll { removedIDs.contains($0.id) }
    }

    // MARK: - Process Execution

    private func startJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        let job = jobs[idx]

        let binaryPath: String?
        switch job.resolvedEngine {
        case .ytDlp, .auto:
            binaryPath = ytDlpPath
        case .galleryDl:
            binaryPath = galleryDlPath
        }

        guard let executable = binaryPath else {
            jobs[idx].status = .failed
            jobs[idx].detailText = "\(job.resolvedEngine.label) not installed. Click Install Tools in ⌘D."
            jobs[idx].logs = "Binary not found in \(managedBinDir.path).\nClick 'Install Tools' in the ⌘D sheet to download standalone macOS binaries.\n"
            return
        }

        guard let safeURL = Self.validateDownloadURL(job.sourceURL) else {
            jobs[idx].status = .failed
            jobs[idx].detailText = "Invalid URL (only http:// and https:// links are allowed)"
            return
        }

        let attemptID = UUID()
        activeAttemptByJob[id] = attemptID

        let permanentArchive = Self.archiveFileURL(for: job.destinationFolder)
        let workDir: URL
        let effectiveArchive: URL
        let stagingArchive: URL?
        if job.stageLocally {
            let paths = Self.attemptPaths(in: stagingRoot, attemptID: attemptID)
            workDir = paths.workDir
            stagingArchive = paths.stagingArchive
            effectiveArchive = paths.stagingArchive
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            Self.prepareStagingArchive(permanentArchive: permanentArchive, stagingArchive: paths.stagingArchive)
        } else {
            guard StorageDeviceResolver.isMountedVolumePath(job.destinationFolder.path) else {
                activeAttemptByJob.removeValue(forKey: id)
                jobs[idx].status = .failed
                jobs[idx].detailText = "Destination drive is offline or unmounted"
                return
            }
            workDir = job.destinationFolder
            effectiveArchive = permanentArchive
            stagingArchive = nil
        }

        let activeCookieBrowser = cookieBrowser
        let args = Self.buildArguments(
            for: job,
            safeURL: safeURL,
            workDir: workDir,
            ffmpegPath: ffmpegPath,
            cookieBrowser: activeCookieBrowser,
            archiveFile: effectiveArchive
        )

        jobs[idx].status = .downloading
        jobs[idx].detailText = job.resolvedEngine == .galleryDl
            ? "Inspecting album metadata..."
            : "Starting \(job.resolvedEngine.label)..."

        if job.resolvedEngine == .galleryDl {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let meta = await Self.probeGalleryMetadata(
                    executable: executable,
                    url: job.sourceURL,
                    binDir: self.managedBinDir.path,
                    cookieBrowser: activeCookieBrowser
                )
                guard self.activeAttemptByJob[id] == attemptID,
                      let currentIdx = self.jobs.firstIndex(where: { $0.id == id }),
                      self.jobs[currentIdx].status == .downloading else {
                    if let sa = stagingArchive {
                        Task.detached(priority: .utility) {
                            try? FileManager.default.removeItem(at: workDir)
                            try? FileManager.default.removeItem(at: sa)
                        }
                    }
                    return
                }
                if let total = meta.totalCount, total > 0 {
                    let effectiveTotal = job.itemLimit.map { min(total, $0) } ?? total
                    self.jobs[currentIdx].totalFiles = effectiveTotal
                }
                if let title = meta.title, !title.isEmpty {
                    self.jobs[currentIdx].title = title
                }
                self.jobs[currentIdx].detailText = self.jobs[currentIdx].totalFiles.map { "0 / \($0) · Starting..." } ?? "Starting gallery-dl..."
                self.launchProcess(
                    id: id,
                    attemptID: attemptID,
                    executable: executable,
                    args: args,
                    workDir: workDir,
                    stagingArchive: stagingArchive,
                    permanentArchive: permanentArchive
                )
            }
        } else {
            launchProcess(
                id: id,
                attemptID: attemptID,
                executable: executable,
                args: args,
                workDir: workDir,
                stagingArchive: stagingArchive,
                permanentArchive: permanentArchive
            )
        }
    }

    private func launchProcess(
        id: UUID,
        attemptID: UUID,
        executable: String,
        args: [String],
        workDir: URL,
        stagingArchive: URL?,
        permanentArchive: URL
    ) {
        guard activeAttemptByJob[id] == attemptID,
              let idx = jobs.firstIndex(where: { $0.id == id }) else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args

        // Ensure our managed standalone bin dir (+ Homebrew fallback) is in PATH
        // and disable Python stdout buffering so gallery-dl streams live progress immediately.
        var env = ProcessInfo.processInfo.environment
        let extraPaths = "\(managedBinDir.path):/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["PYTHONUNBUFFERED"] = "1"
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        activeProcesses[attemptID] = process

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // Stop EOF busy-spin on GCD's I/O thread.
                handle.readabilityHandler = nil
                return
            }
            let chunk = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.handleOutput(chunk, for: id, attemptID: attemptID)
            }
        }

        process.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let exitCode = proc.terminationStatus
            Task { @MainActor [weak self] in
                await self?.handleCompletion(
                    id: id,
                    attemptID: attemptID,
                    exitCode: exitCode,
                    workDir: workDir,
                    stagingArchive: stagingArchive,
                    permanentArchive: permanentArchive
                )
            }
        }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            jobs[idx].status = .failed
            jobs[idx].detailText = "Failed to launch: \(error.localizedDescription)"
            activeProcesses.removeValue(forKey: attemptID)
            if activeAttemptByJob[id] == attemptID {
                activeAttemptByJob.removeValue(forKey: id)
            }
            if let sa = stagingArchive {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: workDir)
                    try? FileManager.default.removeItem(at: sa)
                }
            }
        }
    }

    /// Runs a single-item gallery-dl metadata probe (`--range 1 --dump-json`) to read album title
    /// and total photo count (e.g. Flickr `album.count` / `count`) for a real determinate progress bar.
    private nonisolated static func probeGalleryMetadata(
        executable: String,
        url: String,
        binDir: String,
        cookieBrowser: BrowserCookieSource = .off
    ) async -> (totalCount: Int?, title: String?) {
        guard let safeURL = validateDownloadURL(url) else { return (nil, nil) }
        return await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            var probeArgs = ["--range", "1", "--dump-json"]
            if let cookieArg = cookieBrowser.cliArgument {
                probeArgs.append(contentsOf: ["--cookies-from-browser", cookieArg])
            }
            probeArgs.append(contentsOf: ["--", safeURL])
            proc.arguments = probeArgs
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binDir):/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env

            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
            } catch {
                return (nil, nil)
            }

            // Drain stdout concurrently on a background thread so >64 KB gallery metadata never deadlocks the pipe.
            let readerTask = Task.detached(priority: .userInitiated) {
                outPipe.fileHandleForReading.readDataToEndOfFile()
            }

            // Cap probe at 8 seconds so slow sites never stall a download.
            let deadline = Date().addingTimeInterval(8)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if proc.isRunning {
                proc.terminate()
                return (nil, nil)
            }

            let data = await readerTask.value
            guard !data.isEmpty,
                  let root = try? JSONSerialization.jsonObject(with: data) else {
                return (nil, nil)
            }

            var totalCount: Int?
            var title: String?

            func walk(_ obj: Any) {
                if let dict = obj as? [String: Any] {
                    // Check Flickr album / photoset metadata first
                    if let album = dict["album"] as? [String: Any] {
                        if title == nil, let t = album["title"] as? String, !t.isEmpty { title = t }
                        if totalCount == nil, let c = Self.extractInt(album["count"]) ?? Self.extractInt(album["photos"]) {
                            totalCount = c
                        }
                    }
                    if totalCount == nil {
                        for key in ["count", "total", "photos", "num_posts", "item_count", "length"] {
                            if let val = Self.extractInt(dict[key]), val > 1 {
                                totalCount = val
                                break
                            }
                        }
                    }
                    if title == nil {
                        for key in ["album_name", "gallery_title", "title"] {
                            if let t = dict[key] as? String, !t.isEmpty {
                                title = t
                                break
                            }
                        }
                    }
                    for value in dict.values {
                        walk(value)
                    }
                } else if let arr = obj as? [Any] {
                    for item in arr {
                        walk(item)
                    }
                }
            }

            walk(root)
            return (totalCount, title)
        }.value
    }

    private nonisolated static func extractInt(_ value: Any?) -> Int? {
        if let n = value as? Int { return n }
        if let s = value as? String { return Int(s) }
        return nil
    }

    private func handleOutput(_ chunk: String, for id: UUID, attemptID: UUID) {
        guard activeAttemptByJob[id] == attemptID,
              let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].logs.append(chunk)

        let lines = chunk.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return }

        for line in lines {
            if jobs[idx].resolvedEngine == .ytDlp {
                // Capture real video title & detect when yt-dlp starts a second stream (audio)
                if line.hasPrefix("[download] Destination:") {
                    let path = line.replacingOccurrences(of: "[download] Destination:", with: "").trimmingCharacters(in: .whitespaces)
                    let filename = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                    if !filename.isEmpty && jobs[idx].title.contains("/") {
                        jobs[idx].title = filename
                    }
                    if jobs[idx].progress > 0.5 {
                        ytDlpStreamStage[attemptID] = 1
                    }
                    continue
                }

                if line.hasPrefix("[Merger]") || line.hasPrefix("[ExtractAudio]") {
                    jobs[idx].progress = max(jobs[idx].progress, 0.96)
                    jobs[idx].detailText = "Merging video & audio..."
                    continue
                }

                // Only parse genuine [download] percentage lines (ignore info.json / subtitle / fragment resets)
                if line.hasPrefix("[download]"),
                   let range = line.range(of: #"(\d+(?:\.\d+)?)%"#, options: .regularExpression) {
                    let numStr = line[range].replacingOccurrences(of: "%", with: "")
                    if let pct = Double(numStr) {
                        let raw = min(max(pct / 100.0, 0), 1)
                        let stage = ytDlpStreamStage[attemptID] ?? 0
                        // Map video stream to 0%..84%, audio stream to 84%..95% so bar moves smoothly forward
                        let mapped = stage == 0 ? (raw * 0.84) : (0.84 + raw * 0.11)
                        jobs[idx].progress = max(jobs[idx].progress, mapped)
                    }
                    jobs[idx].detailText = line.replacingOccurrences(of: "[download]", with: "").trimmingCharacters(in: .whitespaces)
                    continue
                }
            }

            if line.localizedCaseInsensitiveContains("429") || line.localizedCaseInsensitiveContains("waiting") {
                jobs[idx].detailText = String(line.prefix(72))
            } else if jobs[idx].resolvedEngine == .galleryDl, line.contains("/") {
                jobs[idx].filesDownloaded += 1
                let filename = URL(fileURLWithPath: line.replacingOccurrences(of: "# ", with: "")).lastPathComponent
                if let total = jobs[idx].totalFiles, total > 0 {
                    let pct = min(1.0, Double(jobs[idx].filesDownloaded) / Double(total))
                    jobs[idx].progress = pct
                    jobs[idx].detailText = "\(jobs[idx].filesDownloaded) / \(total) · \(Int(pct * 100))% · \(filename)"
                } else {
                    let n = jobs[idx].filesDownloaded
                    jobs[idx].detailText = "\(n) \(n == 1 ? "file" : "files") · \(filename)"
                }
            } else if !line.hasPrefix("[download]") {
                jobs[idx].detailText = String(line.prefix(72))
            }
        }
    }

    func handleCompletion(
        id: UUID,
        attemptID: UUID,
        exitCode: Int32,
        workDir: URL,
        stagingArchive: URL?,
        permanentArchive: URL
    ) async {
        activeProcesses.removeValue(forKey: attemptID)
        ytDlpStreamStage.removeValue(forKey: attemptID)

        let cleanupOwnAttempt = {
            if let sa = stagingArchive {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: workDir)
                    try? FileManager.default.removeItem(at: sa)
                }
            }
        }

        // Stale completion from a cancelled or superseded attempt: clean up ONLY its own temp files
        // and never touch the newer retry's state or staging directory.
        guard activeAttemptByJob[id] == attemptID,
              let initialIdx = jobs.firstIndex(where: { $0.id == id }),
              jobs[initialIdx].status != .cancelled else {
            cleanupOwnAttempt()
            return
        }

        let job = jobs[initialIdx]
        guard exitCode == 0 else {
            activeAttemptByJob.removeValue(forKey: id)
            jobs[initialIdx].status = .failed
            jobs[initialIdx].detailText = "Exited with code \(exitCode) — check logs"
            // Permanent archive was never modified, so retrying cleanly re-downloads everything.
            cleanupOwnAttempt()
            return
        }

        if job.stageLocally, let stagingArchive {
            await deliverStagedFiles(
                jobID: id,
                attemptID: attemptID,
                workDir: workDir,
                stagingArchive: stagingArchive,
                permanentArchive: permanentArchive
            )
            return
        }

        activeAttemptByJob.removeValue(forKey: id)
        guard let currentIdx = jobs.firstIndex(where: { $0.id == id }),
              jobs[currentIdx].status != .cancelled else { return }
        jobs[currentIdx].status = .completed
        jobs[currentIdx].progress = 1.0
        jobs[currentIdx].detailText = "Completed · \(job.destinationFolder.lastPathComponent)"
        onDownloadCompleted?(job.destinationFolder)
    }

    private func deliverStagedFiles(
        jobID id: UUID,
        attemptID: UUID,
        workDir: URL,
        stagingArchive: URL,
        permanentArchive: URL
    ) async {
        guard activeAttemptByJob[id] == attemptID,
              let initialIdx = jobs.firstIndex(where: { $0.id == id }) else { return }
        let dest = jobs[initialIdx].destinationFolder
        jobs[initialIdx].status = .movingToDestination
        jobs[initialIdx].progress = 0.95
        jobs[initialIdx].detailText = "Moving staged files → \(dest.lastPathComponent)..."

        let moveError: String? = await Task.detached(priority: .userInitiated) {
            let err = Self.moveContents(from: workDir, to: dest)
            if err == nil {
                Self.commitStagingArchive(from: stagingArchive, into: permanentArchive)
            }
            return err
        }.value

        // Re-lookup by permanent ID & verify this attempt wasn't cancelled/superseded during the copy.
        guard activeAttemptByJob[id] == attemptID,
              let currentIdx = jobs.firstIndex(where: { $0.id == id }),
              jobs[currentIdx].status != .cancelled else {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: workDir)
                try? FileManager.default.removeItem(at: stagingArchive)
            }
            return
        }

        activeAttemptByJob.removeValue(forKey: id)

        if let moveError {
            // Keep staged files + temp archive intact so clicking Retry delivers them without losing
            // files or polluting the permanent download history.
            pendingMoveByJob[id] = PendingMoveState(
                workDir: workDir,
                stagingArchive: stagingArchive,
                permanentArchive: permanentArchive
            )
            jobs[currentIdx].status = .failed
            jobs[currentIdx].detailText = "Move failed: \(moveError)"
            return
        }

        jobs[currentIdx].status = .completed
        jobs[currentIdx].progress = 1.0
        jobs[currentIdx].detailText = "Completed · \(dest.lastPathComponent)"
        onDownloadCompleted?(dest)
    }

    nonisolated static func uniqueDestinationURL(for filename: String, in destDir: URL) -> URL {
        let fm = FileManager.default
        let initial = destDir.appendingPathComponent(filename)
        if !fm.fileExists(atPath: initial.path) { return initial }
        let base = initial.deletingPathExtension().lastPathComponent
        let ext = initial.pathExtension
        var counter = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base)_\(counter)" : "\(base)_\(counter).\(ext)"
            let candidate = destDir.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }

    nonisolated static func moveContents(from sourceDir: URL, to destDir: URL) -> String? {
        let fm = FileManager.default
        guard StorageDeviceResolver.isMountedVolumePath(destDir.path) else {
            return "Destination drive is offline or unmounted (refused to create local folder under /Volumes)"
        }
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
            for src in items {
                var attempts = 0
                while true {
                    let target = uniqueDestinationURL(for: src.lastPathComponent, in: destDir)
                    do {
                        // Cross-volume move (Local SSD -> ZimaOS SMB) uses copy + remove safely.
                        try fm.copyItem(at: src, to: target)
                        try? fm.removeItem(at: src)
                        break
                    } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileWriteFileExistsError && attempts < 10 {
                        attempts += 1
                        continue
                    }
                }
            }
            try? fm.removeItem(at: sourceDir)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func findBinary(_ name: String) -> String? {
        var candidates: [String] = [
            managedBinDir.appendingPathComponent(name).path
        ]
        if let bundleHelpers = Bundle.main.resourceURL?.appendingPathComponent("bin/\(name)").path {
            candidates.append(bundleHelpers)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)"
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
