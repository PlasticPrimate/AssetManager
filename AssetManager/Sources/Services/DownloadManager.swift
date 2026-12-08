import Foundation
import Observation

@MainActor
@Observable
final class DownloadManager {
    var jobs: [DownloadJob] = []
    var focusURLInputTrigger: Int = 0

    // Standalone tool management (zero Homebrew required on MacBook Air)
    var isInstallingTools: Bool = false
    var toolInstallStatus: String?
    var toolInstallError: String?
    var toolAvailabilityVersion: Int = 0

    private var activeProcesses: [UUID: Process] = [:]
    private var ytDlpStreamStage: [UUID: Int] = [:] // 0 = first stream (video), 1 = second stream (audio)
    private let stagingRoot: URL
    let managedBinDir: URL

    /// Called with the folder the files were saved to.
    var onDownloadCompleted: ((URL) -> Void)?

    init() {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        stagingRoot = caches.appendingPathComponent("com.atelier.AssetManager/Staging", isDirectory: true)
        try? fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        managedBinDir = appSupport.appendingPathComponent("AssetManager/bin", isDirectory: true)
        try? fm.createDirectory(at: managedBinDir, withIntermediateDirectories: true)
    }

    var activeJobCount: Int {
        jobs.filter { $0.status == .downloading || $0.status == .movingToDestination || $0.status == .queued }.count
    }

    var overallProgress: Double {
        let active = jobs.filter { $0.status == .downloading || $0.status == .movingToDestination }
        guard !active.isEmpty else { return 0 }
        return active.map(\.progress).reduce(0, +) / Double(active.count)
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
        } catch {
            toolInstallError = error.localizedDescription
            toolInstallStatus = nil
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
        Self.clearQuarantine(at: destination.path)
    }

    private func downloadAndExtractZipBinary(from remoteURL: URL, binaryName: String, into binDir: URL) async throws {
        let (tempZip, response) = try await URLSession.shared.download(from: remoteURL)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "ToolInstaller", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(http.statusCode) downloading \(binaryName)"
            ])
        }
        let fm = FileManager.default
        let extractDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: extractDir) }

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-xk", tempZip.path, extractDir.path]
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

    private static func clearQuarantine(at path: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        proc.arguments = ["-d", "com.apple.quarantine", path]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
    }

    func detectEngine(for urlString: String) -> DownloadEngine {
        let lower = urlString.lowercased()
        let videoHosts = ["youtube.com", "youtu.be", "vimeo.com", "twitch.tv", "tiktok.com", "dailymotion.com", "loom.com"]
        if videoHosts.contains(where: { lower.contains($0) }) {
            return .ytDlp
        }
        return .galleryDl
    }

    func enqueue(
        rawURLs: String,
        engine: DownloadEngine,
        destination: URL,
        stageLocally: Bool,
        saveMetadata: Bool,
        politeRateLimit: Bool = true,
        videoFormat: VideoFormat = .mp4
    ) {
        let lines = rawURLs
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for urlStr in lines {
            let resolved = engine == .auto ? detectEngine(for: urlStr) : engine
            let job = DownloadJob(
                sourceURL: urlStr,
                requestedEngine: engine,
                resolvedEngine: resolved,
                destinationFolder: destination,
                stageLocally: stageLocally,
                saveMetadata: saveMetadata,
                politeRateLimit: politeRateLimit,
                videoFormat: videoFormat
            )
            jobs.insert(job, at: 0)
            startJob(job.id)
        }
    }

    func retryJob(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        ytDlpStreamStage[id] = 0
        jobs[idx].status = .queued
        jobs[idx].progress = 0
        jobs[idx].filesDownloaded = 0
        jobs[idx].totalFiles = nil
        jobs[idx].detailText = "Retrying..."
        jobs[idx].logs = ""
        startJob(id)
    }

    func cancelJob(_ id: UUID) {
        if let proc = activeProcesses[id] {
            proc.terminate()
            activeProcesses.removeValue(forKey: id)
        }
        if let idx = jobs.firstIndex(where: { $0.id == id }) {
            jobs[idx].status = .cancelled
            jobs[idx].detailText = "Cancelled"
        }
    }

    func clearCompleted() {
        jobs.removeAll { $0.status == .completed || $0.status == .cancelled }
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

        let workDir: URL
        if job.stageLocally {
            workDir = stagingRoot.appendingPathComponent(job.id.uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } else {
            workDir = job.destinationFolder
        }

        var args: [String] = []
        if job.resolvedEngine == .ytDlp {
            args.append(contentsOf: ["--newline", "--progress", "-P", workDir.path, "-o", "%(title)s.%(ext)s"])
            args.append(contentsOf: job.videoFormat.ytDlpArgs)
            if let ffmpeg = ffmpegPath {
                args.append(contentsOf: ["--ffmpeg-location", URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path])
            }
            if job.politeRateLimit {
                args.append(contentsOf: ["--retries", "5", "--sleep-requests", "1"])
            }
            if job.saveMetadata {
                args.append("--write-info-json")
            }
            args.append(job.sourceURL)
        } else {
            args.append(contentsOf: ["-d", workDir.path])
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
            args.append(job.sourceURL)
        }

        jobs[idx].status = .downloading
        jobs[idx].detailText = job.resolvedEngine == .galleryDl
            ? "Inspecting album metadata..."
            : "Starting \(job.resolvedEngine.label)..."

        if job.resolvedEngine == .galleryDl {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let meta = await Self.probeGalleryMetadata(executable: executable, url: job.sourceURL, binDir: self.managedBinDir.path)
                if let currentIdx = self.jobs.firstIndex(where: { $0.id == id }),
                   self.jobs[currentIdx].status == .downloading {
                    if let total = meta.totalCount, total > 0 {
                        self.jobs[currentIdx].totalFiles = total
                    }
                    if let title = meta.title, !title.isEmpty {
                        self.jobs[currentIdx].title = title
                    }
                    self.jobs[currentIdx].detailText = meta.totalCount.map { "0 / \($0) · Starting..." } ?? "Starting gallery-dl..."
                    self.launchProcess(id: id, executable: executable, args: args, workDir: workDir)
                }
            }
        } else {
            launchProcess(id: id, executable: executable, args: args, workDir: workDir)
        }
    }

    private func launchProcess(id: UUID, executable: String, args: [String], workDir: URL) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }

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
        activeProcesses[id] = process

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                self?.handleOutput(chunk, for: id)
            }
        }

        process.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            let exitCode = proc.terminationStatus
            Task { @MainActor [weak self] in
                await self?.handleCompletion(id: id, exitCode: exitCode, workDir: workDir)
            }
        }

        do {
            try process.run()
        } catch {
            jobs[idx].status = .failed
            jobs[idx].detailText = "Failed to launch: \(error.localizedDescription)"
            activeProcesses.removeValue(forKey: id)
        }
    }

    /// Runs a single-item gallery-dl metadata probe (`--range 1 --dump-json`) to read album title
    /// and total photo count (e.g. Flickr `album.count` / `count`) for a real determinate progress bar.
    private nonisolated static func probeGalleryMetadata(executable: String, url: String, binDir: String) async -> (totalCount: Int?, title: String?) {
        await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
            proc.arguments = ["--range", "1", "--dump-json", url]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binDir):/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env

            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = Pipe()

            do {
                try proc.run()
            } catch {
                return (nil, nil)
            }

            // Cap probe at 8 seconds so slow sites never stall a download
            let deadline = Date().addingTimeInterval(8)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if proc.isRunning {
                proc.terminate()
                return (nil, nil)
            }

            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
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

    private func handleOutput(_ chunk: String, for id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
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
                        ytDlpStreamStage[id] = 1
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
                        let stage = ytDlpStreamStage[id] ?? 0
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
                    jobs[idx].detailText = "\(jobs[idx].filesDownloaded) files · \(filename)"
                }
            } else if !line.hasPrefix("[download]") {
                jobs[idx].detailText = String(line.prefix(72))
            }
        }
    }

    private func handleCompletion(id: UUID, exitCode: Int32, workDir: URL) async {
        activeProcesses.removeValue(forKey: id)
        ytDlpStreamStage.removeValue(forKey: id)
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[idx].status == .cancelled { return }

        guard exitCode == 0 else {
            jobs[idx].status = .failed
            jobs[idx].detailText = "Exited with code \(exitCode) — check logs"
            return
        }

        let job = jobs[idx]
        if job.stageLocally {
            jobs[idx].status = .movingToDestination
            jobs[idx].progress = 0.95
            jobs[idx].detailText = "Moving staged files → \(job.destinationFolder.lastPathComponent)..."

            let dest = job.destinationFolder
            let moveError: String? = await Task.detached(priority: .userInitiated) {
                Self.moveContents(from: workDir, to: dest)
            }.value

            if let moveError {
                jobs[idx].status = .failed
                jobs[idx].detailText = "Move failed: \(moveError)"
                return
            }
        }

        jobs[idx].status = .completed
        jobs[idx].progress = 1.0
        jobs[idx].detailText = "Completed · \(job.destinationFolder.lastPathComponent)"
        onDownloadCompleted?(job.destinationFolder)
    }

    private nonisolated static func moveContents(from sourceDir: URL, to destDir: URL) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let items = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
            for src in items {
                var target = destDir.appendingPathComponent(src.lastPathComponent)
                if fm.fileExists(atPath: target.path) {
                    let stamp = Int(Date().timeIntervalSince1970)
                    let base = src.deletingPathExtension().lastPathComponent
                    let ext = src.pathExtension
                    let renamed = ext.isEmpty ? "\(base)_\(stamp)" : "\(base)_\(stamp).\(ext)"
                    target = destDir.appendingPathComponent(renamed)
                }
                // Cross-volume move (Local SSD -> ZimaOS SMB) uses copy + remove safely
                try fm.copyItem(at: src, to: target)
                try? fm.removeItem(at: src)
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
