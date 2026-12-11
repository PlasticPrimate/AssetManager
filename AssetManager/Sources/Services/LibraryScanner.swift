import AVFoundation
import Foundation
import ImageIO

/// Background file-system scanner for local folders, external drives, and ZimaOS SMB shares.
enum LibraryScanner {
    struct Result: Sendable {
        let assets: [AssetItem]
        let subfolders: [UUID: [FolderNode]]
        let resolvedDevices: [UUID: ResolvedStorageDevice]
        let reachability: [UUID: Bool]
    }

    private static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "avif",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "raw",
        "mp4", "mov", "m4v", "mkv", "webm",
        "psd", "psb", "ai", "svg", "pdf", "fig", "sketch", "blend", "usdz"
    ]

    static func scanRoots(
        _ roots: [StorageRoot],
        existingAssets: [AssetItem],
        existingSubfolders: [UUID: [FolderNode]],
        reporter: ScanReporter? = nil
    ) async -> Result {
        // Defensive deduplication: never trap even if legacy state held duplicate paths.
        let existingByPath = Dictionary(
            existingAssets.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var collectedAssets: [AssetItem] = []
        var seenPaths = Set<String>()
        // Scan separate drives concurrently (local SSDs never wait behind NAS shares), while
        // serializing roots that share the same non-local device/host so SMB is never flooded.
        var buckets: [[StorageRoot]] = []
        var bucketIndexByKey: [String: Int] = [:]
        for root in roots {
            let key: String = root.kind == .local
                ? "local:\(root.id.uuidString)"
                : (root.deviceID ?? "remote:\(root.kind.rawValue)")
            if let idx = bucketIndexByKey[key] {
                buckets[idx].append(root)
            } else {
                bucketIndexByKey[key] = buckets.count
                buckets.append([root])
            }
        }

        let existingByRoot = Dictionary(grouping: existingAssets, by: \.rootID)
        let outcomesByRoot: [UUID: SingleRootOutcome] = await withTaskGroup(
            of: [SingleRootOutcome].self,
            returning: [UUID: SingleRootOutcome].self
        ) { group in
            for bucket in buckets {
                group.addTask {
                    var bucketResults: [SingleRootOutcome] = []
                    bucketResults.reserveCapacity(bucket.count)
                    for root in bucket {
                        let outcome = await scanSingleRoot(
                            root: root,
                            existingForRoot: existingByRoot[root.id] ?? [],
                            existingByPath: existingByPath,
                            existingSubfolders: existingSubfolders[root.id] ?? [],
                            reporter: reporter
                        )
                        bucketResults.append(outcome)
                    }
                    return bucketResults
                }
            }
            var map: [UUID: SingleRootOutcome] = [:]
            map.reserveCapacity(roots.count)
            for await list in group {
                for item in list {
                    map[item.rootID] = item
                }
            }
            return map
        }

        var foldersMap: [UUID: [FolderNode]] = [:]
        var resolvedDevices: [UUID: ResolvedStorageDevice] = [:]
        var reachability: [UUID: Bool] = [:]
        for root in roots {
            guard let outcome = outcomesByRoot[root.id] else { continue }
            reachability[root.id] = outcome.accessible
            foldersMap[root.id] = outcome.subfolders
            if let dev = outcome.resolvedDevice {
                resolvedDevices[root.id] = dev
            }
            for item in outcome.assets {
                if seenPaths.insert(item.id).inserted {
                    collectedAssets.append(item)
                }
            }
        }

        return Result(
            assets: collectedAssets,
            subfolders: foldersMap,
            resolvedDevices: resolvedDevices,
            reachability: reachability
        )
    }

    private struct SingleRootOutcome: Sendable {
        let rootID: UUID
        let assets: [AssetItem]
        let subfolders: [FolderNode]
        let resolvedDevice: ResolvedStorageDevice?
        let accessible: Bool
    }

    private static func scanSingleRoot(
        root: StorageRoot,
        existingForRoot: [AssetItem],
        existingByPath: [String: AssetItem],
        existingSubfolders: [FolderNode],
        reporter: ScanReporter?
    ) async -> SingleRootOutcome {
        let fm = FileManager.default
        // Preserve cached assets if an SMB share or external drive is temporarily unmounted/offline.
        let accessible = root.isAccessible
        guard accessible else {
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: nil, accessible: false
            )
        }

        let resolvedDevice = StorageDeviceResolver.resolve(path: root.path, fallbackKind: root.kind)

        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .isPackageKey,
            .isRegularFileKey,
            .isAliasFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .addedToDirectoryDateKey
        ]
        let keySet = Set(keys)
        let resolvedRootURL = root.url.resolvingSymlinksInPath()
        let rootPath = StorageDeviceResolver.normalizePath(resolvedRootURL.path)
        let privateRootPrefix = rootPath.hasPrefix("/private/") ? nil : ("/private" + rootPath)
        @inline(__always) func canonicalDirPath(_ url: URL, isSymlink: Bool) -> String {
            if isSymlink {
                return StorageDeviceResolver.normalizePath(url.resolvingSymlinksInPath().path)
            }
            var p = StorageDeviceResolver.normalizePath(url.path)
            if let priv = privateRootPrefix, p == priv || p.hasPrefix(priv + "/") {
                p.removeFirst("/private".count)
            }
            return p
        }

        guard fm.isReadableFile(atPath: resolvedRootURL.path) else {
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: resolvedDevice, accessible: false
            )
        }

        var rootEnumerationDisconnected = false
        guard let enumerator = fm.enumerator(
            at: resolvedRootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { errURL, _ in
                let errPath = StorageDeviceResolver.normalizePath(errURL.resolvingSymlinksInPath().path)
                if errPath == rootPath || !root.isAccessible {
                    rootEnumerationDisconnected = true
                    return false
                }
                return true
            }
        ) else {
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: resolvedDevice, accessible: false
            )
        }

        var childDirsByParent: [String: [URL]] = [:]
        var candidateFiles: [(url: URL, ext: String, size: Int64, modDate: Date, addDate: Date)] = []
        var existingJSONPaths = Set<String>()

        while let fileURL = enumerator.nextObject() as? URL {
            if Task.isCancelled { break }
            let rv = try? fileURL.resourceValues(forKeys: keySet)
            let name = fileURL.lastPathComponent
            if rv?.isDirectory == true {
                if rv?.isPackage == true || name.hasPrefix(".") {
                    enumerator.skipDescendants()
                    continue
                }
                // `resolvedRootURL` is already canonical; only invoke `resolvingSymlinksInPath()`
                // if this directory itself is a symlink (avoids 1,000+ extra SMB round-trips).
                let isSymlink = (rv?.isSymbolicLink == true)
                let canonicalPath = canonicalDirPath(fileURL, isSymlink: isSymlink)
                let canonicalURL = URL(fileURLWithPath: canonicalPath, isDirectory: true)
                let parentPath = StorageDeviceResolver.normalizePath(canonicalURL.deletingLastPathComponent().path)
                childDirsByParent[parentPath, default: []].append(canonicalURL)
                continue
            }

            // Skip dotfiles (including AppleDouble `._*` sidecars exposed on Samba SMB shares) and Finder aliases.
            if name.hasPrefix(".") || rv?.isAliasFile == true { continue }

            let ext = fileURL.pathExtension.lowercased()
            if ext == "json" {
                existingJSONPaths.insert(fileURL.path)
                continue
            }
            guard supportedExtensions.contains(ext) else { continue }
            guard rv?.isRegularFile == true else { continue }

            let size = Int64(rv?.fileSize ?? 0)
            let modDate = rv?.contentModificationDate ?? .distantPast
            let addDate = rv?.addedToDirectoryDate ?? modDate
            candidateFiles.append((fileURL, ext, size, modDate, addDate))
            reporter?.report(ScanProgress(phase: .finding, done: candidateFiles.count, total: 0))
        }

        // If the NAS dropped mid-enumeration or the scan was cancelled, never overwrite cached catalog rows.
        if Task.isCancelled || rootEnumerationDisconnected || !root.isAccessible {
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: resolvedDevice, accessible: false
            )
        }

        var rootAssets: [AssetItem] = []
        rootAssets.reserveCapacity(candidateFiles.count)
        var localSeen = Set<String>()
        localSeen.reserveCapacity(candidateFiles.count)

        struct PendingProbe: Sendable {
            let url: URL
            let path: String
            let ext: String
            let size: Int64
            let modDate: Date
            let addDate: Date
        }
        var toProbe: [PendingProbe] = []
        var readDone = 0

        for entry in candidateFiles {
            let path = entry.url.path
            guard localSeen.insert(path).inserted else { continue }

            // Fast incremental reuse: skip CGImageSource, AVAsset, and sidecar reads if unchanged.
            if let cached = existingByPath[path],
               cached.rootID == root.id,
               cached.fileSize == entry.size,
               abs(cached.dateModified.timeIntervalSince(entry.modDate)) < 1.0,
               (cached.mediaType != .video || cached.pixelWidth != nil || cached.metadataProbed == true) {
                rootAssets.append(cached)
                readDone += 1
                reporter?.report(ScanProgress(phase: .reading, done: readDone, total: candidateFiles.count))
                continue
            }

            toProbe.append(PendingProbe(
                url: entry.url,
                path: path,
                ext: entry.ext,
                size: entry.size,
                modDate: entry.modDate,
                addDate: entry.addDate
            ))
        }

        if !toProbe.isEmpty {
            let jsonPaths = existingJSONPaths
            let rootID = root.id
            let totalCount = candidateFiles.count
            let probedItems = await withTaskGroup(of: AssetItem.self, returning: [AssetItem].self) { group in
                var results: [AssetItem] = []
                results.reserveCapacity(toProbe.count)
                var next = 0
                let concurrency = min(6, toProbe.count)

                func enqueue(_ entry: PendingProbe) {
                    group.addTask {
                        let mediaType = AssetMediaType.detect(from: entry.url)
                        var w: Int?
                        var h: Int?
                        var duration: Double?
                        var probed: Bool? = nil
                        if mediaType == .image, let dims = readImageDimensions(url: entry.url) {
                            w = dims.width
                            h = dims.height
                        } else if mediaType == .video {
                            probed = true
                            if let meta = await readVideoMetadata(url: entry.url) {
                                w = meta.width
                                h = meta.height
                                duration = meta.duration
                            }
                        }
                        let sidecar = readSourceSidecar(for: entry.url, knownJSONPaths: jsonPaths)
                        return AssetItem(
                            url: entry.url,
                            rootID: rootID,
                            filename: entry.url.lastPathComponent,
                            fileExtension: entry.ext,
                            mediaType: mediaType,
                            fileSize: entry.size,
                            dateModified: entry.modDate,
                            dateAdded: entry.addDate,
                            pixelWidth: w,
                            pixelHeight: h,
                            durationSeconds: duration,
                            sourceURL: sidecar?.url,
                            sourceTool: sidecar?.tool,
                            metadataProbed: probed,
                            cachedPath: entry.path
                        )
                    }
                }

                for _ in 0..<concurrency {
                    enqueue(toProbe[next]); next += 1
                }
                for await item in group {
                    results.append(item)
                    readDone += 1
                    reporter?.report(ScanProgress(phase: .reading, done: readDone, total: totalCount))
                    if next < toProbe.count {
                        enqueue(toProbe[next]); next += 1
                    }
                }
                return results
            }
            rootAssets.append(contentsOf: probedItems)
        }

        var directCountByFolder: [String: Int] = [:]
        for item in rootAssets {
            let p = item.id
            if let slash = p.lastIndex(of: "/"), slash > p.startIndex {
                let parentPath = String(p[..<slash])
                directCountByFolder[parentPath, default: 0] += 1
            }
        }

        var visited: Set<String> = [rootPath]
        let tree = buildFolderTree(
            parentPath: rootPath,
            rootID: root.id,
            childDirsByParent: childDirsByParent,
            directCountByFolder: directCountByFolder,
            visited: &visited
        )

        return SingleRootOutcome(
            rootID: root.id,
            assets: rootAssets,
            subfolders: tree,
            resolvedDevice: resolvedDevice,
            accessible: true
        )
    }

    private static func buildFolderTree(
        parentPath: String,
        rootID: UUID,
        childDirsByParent: [String: [URL]],
        directCountByFolder: [String: Int],
        visited: inout Set<String>
    ) -> [FolderNode] {
        guard let childURLs = childDirsByParent[parentPath], !childURLs.isEmpty else { return [] }
        var nodes: [FolderNode] = []
        nodes.reserveCapacity(childURLs.count)

        for url in childURLs {
            let dirPath = StorageDeviceResolver.normalizePath(url.path)
            guard visited.insert(dirPath).inserted else { continue }
            let children = buildFolderTree(
                parentPath: dirPath,
                rootID: rootID,
                childDirsByParent: childDirsByParent,
                directCountByFolder: directCountByFolder,
                visited: &visited
            )
            let nestedCount = children.reduce(0) { $0 + $1.itemCount }
            let totalCount = (directCountByFolder[dirPath] ?? 0) + nestedCount
            nodes.append(FolderNode(
                name: url.lastPathComponent,
                url: url,
                rootID: rootID,
                itemCount: totalCount,
                children: children
            ))
        }

        nodes.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return nodes
    }

    private static func readVideoMetadata(url: URL) async -> (width: Int, height: Int, duration: Double?)? {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first else {
            return nil
        }
        guard let naturalSize = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else {
            return nil
        }
        let transformed = naturalSize.applying(transform)
        let w = Int(abs(transformed.width).rounded())
        let h = Int(abs(transformed.height).rounded())
        guard w > 0, h > 0 else { return nil }
        let durSeconds: Double?
        if let dur = try? await asset.load(.duration), dur.isNumeric, dur.seconds.isFinite, dur.seconds > 0 {
            durSeconds = dur.seconds
        } else {
            durSeconds = nil
        }
        return (w, h, durSeconds)
    }

    private static func readImageDimensions(url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        if orientation >= 5 && orientation <= 8 {
            return (ph, pw)
        }
        return (pw, ph)
    }

    private static func readSourceSidecar(for fileURL: URL, knownJSONPaths: Set<String>) -> (url: String, tool: String)? {
        let ytInfoPath = fileURL.deletingPathExtension().appendingPathExtension("info.json").path
        if knownJSONPaths.contains(ytInfoPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: ytInfoPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let webURL = (json["webpage_url"] as? String) ?? (json["original_url"] as? String) {
            return (webURL, "yt-dlp")
        }
        let gdlInfoPath = fileURL.path + ".json"
        if knownJSONPaths.contains(gdlInfoPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: gdlInfoPath)),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let webURL = (json["url"] as? String) ?? (json["post_url"] as? String) {
            return (webURL, "gallery-dl")
        }
        return nil
    }
}

/// Passes scan progress from the scanning thread to the screen, at most about 20 times a second.
final class ScanReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastSent: TimeInterval = 0
    private var lastPhase: ScanProgress.Phase?
    private let send: @Sendable (ScanProgress) -> Void

    init(send: @escaping @Sendable (ScanProgress) -> Void) {
        self.send = send
    }

    func report(_ progress: ScanProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        // Always pass on a change of phase; otherwise at most every 50ms.
        let due = progress.phase != lastPhase || now - lastSent >= 0.05
        if due {
            lastSent = now
            lastPhase = progress.phase
        }
        lock.unlock()
        if due { send(progress) }
    }
}
