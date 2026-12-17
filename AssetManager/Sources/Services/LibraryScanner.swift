import AVFoundation
import Foundation
import ImageIO
import PDFKit

/// Background file-system scanner for local folders, external drives, and ZimaOS SMB shares.
enum LibraryScanner {
    struct Result: Sendable {
        let assets: [AssetItem]
        let subfolders: [UUID: [FolderNode]]
        let resolvedDevices: [UUID: ResolvedStorageDevice]
        let reachability: [UUID: Bool]
    }

    struct SubtreeScanOutcome: Sendable {
        let accessible: Bool
        let folderPath: String
        let assets: [AssetItem]
        let subfolders: [FolderNode]
        let folderExists: Bool

        init(
            accessible: Bool,
            folderPath: String,
            assets: [AssetItem],
            subfolders: [FolderNode],
            folderExists: Bool = true
        ) {
            self.accessible = accessible
            self.folderPath = folderPath
            self.assets = assets
            self.subfolders = subfolders
            self.folderExists = folderExists
        }
    }

    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "apng", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "avif",
        "jxl", "exr", "hdr", "ico", "icns",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "raw", "orf", "rw2", "pef", "srw", "crw",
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
        let aggregator = reporter.map { MultiRootProgressAggregator(rootIDs: roots.map(\.id), downstream: $0) }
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
                            aggregator: aggregator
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

    /// Aggregates concurrent multi-root scan progress so the loading screen transitions monotonically
    /// `.finding -> .reading` at most once (instead of flickering when drives finish finding at different times).
    private final class MultiRootProgressAggregator: @unchecked Sendable {
        private struct RootState {
            var found: Int = 0
            var readDone: Int = 0
            var readTotal: Int = 0
            var finishedFinding: Bool = false
        }
        private let lock = NSLock()
        private var states: [UUID: RootState]
        private let downstream: ScanReporter

        init(rootIDs: [UUID], downstream: ScanReporter) {
            var map: [UUID: RootState] = [:]
            map.reserveCapacity(rootIDs.count)
            for id in rootIDs { map[id] = RootState() }
            self.states = map
            self.downstream = downstream
        }

        func reportFinding(rootID: UUID, found: Int) {
            lock.lock()
            states[rootID]?.found = found
            let progress = snapshotLocked()
            lock.unlock()
            downstream.report(progress)
        }

        func markFindingFinished(rootID: UUID, total: Int) {
            lock.lock()
            if var s = states[rootID] {
                s.finishedFinding = true
                s.found = total
                s.readTotal = total
                states[rootID] = s
            }
            let progress = snapshotLocked()
            lock.unlock()
            downstream.report(progress)
        }

        func reportReading(rootID: UUID, done: Int, total: Int) {
            lock.lock()
            if var s = states[rootID] {
                s.finishedFinding = true
                s.readDone = done
                s.readTotal = total
                states[rootID] = s
            }
            let progress = snapshotLocked()
            lock.unlock()
            downstream.report(progress)
        }

        private func snapshotLocked() -> ScanProgress {
            var anyFinding = false
            var totalFound = 0
            var totalReadDone = 0
            var totalReadCount = 0
            for s in states.values {
                if !s.finishedFinding { anyFinding = true }
                totalFound += s.found
                totalReadDone += s.readDone
                totalReadCount += s.readTotal
            }
            if anyFinding {
                return ScanProgress(phase: .finding, done: totalFound, total: 0)
            }
            return ScanProgress(phase: .reading, done: totalReadDone, total: totalReadCount)
        }
    }

    private struct SingleRootOutcome: Sendable {
        let rootID: UUID
        let assets: [AssetItem]
        let subfolders: [FolderNode]
        let resolvedDevice: ResolvedStorageDevice?
        let accessible: Bool
    }

    /// Scans only `folderURL` and its descendants within `root` using the exact same incremental
    /// metadata reuse, dotfile/alias/package filtering, JSON sidecar detection, and `FolderNode`
    /// tree construction as a full root scan. Never drops cached assets if the folder or root becomes
    /// unreachable or cancelled mid-scan (`accessible == false`).
    static func scanSubtree(
        folderURL: URL,
        root: StorageRoot,
        existingAssets: [AssetItem],
        existingSubfolders: [FolderNode]
    ) async -> SubtreeScanOutcome {
        let fm = FileManager.default
        let resolvedRootURL = root.url.resolvingSymlinksInPath()
        let resolvedRootPath = StorageDeviceResolver.normalizePath(resolvedRootURL.path)
        let resolvedFolderURL = folderURL.resolvingSymlinksInPath()
        let folderPath = StorageDeviceResolver.normalizePath(resolvedFolderURL.path)

        guard root.isAccessible, fm.isReadableFile(atPath: resolvedRootURL.path) else {
            return SubtreeScanOutcome(
                accessible: false,
                folderPath: folderPath,
                assets: [],
                subfolders: existingSubfolders,
                folderExists: true
            )
        }

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: folderPath, isDirectory: &isDir) && isDir.boolValue
        if !exists {
            // Re-verify root health so a sudden NAS drop is never mistaken for a deleted subfolder.
            guard root.isAccessible, fm.isReadableFile(atPath: resolvedRootURL.path) else {
                return SubtreeScanOutcome(
                    accessible: false,
                    folderPath: folderPath,
                    assets: [],
                    subfolders: existingSubfolders,
                    folderExists: true
                )
            }
            return SubtreeScanOutcome(
                accessible: true,
                folderPath: folderPath,
                assets: [],
                subfolders: [],
                folderExists: false
            )
        }

        guard fm.isReadableFile(atPath: folderPath) else {
            return SubtreeScanOutcome(
                accessible: false,
                folderPath: folderPath,
                assets: [],
                subfolders: existingSubfolders,
                folderExists: true
            )
        }

        let existingByPath = Dictionary(
            existingAssets.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        guard let scanned = await enumerateAndProbeDirectory(
            targetURL: resolvedFolderURL,
            targetPath: folderPath,
            root: root,
            resolvedRootPath: resolvedRootPath,
            existingByPath: existingByPath,
            aggregator: nil
        ) else {
            return SubtreeScanOutcome(
                accessible: false,
                folderPath: folderPath,
                assets: [],
                subfolders: existingSubfolders,
                folderExists: true
            )
        }

        return SubtreeScanOutcome(
            accessible: true,
            folderPath: folderPath,
            assets: scanned.assets,
            subfolders: scanned.subfolders,
            folderExists: true
        )
    }

    /// Splices the rebuilt child `FolderNode` tree for `folderPath` back into a root's
    /// `existingSubfolders`, updating ancestor `itemCount` values, inserting brand-new folders in
    /// sorted order, or removing deleted folders cleanly.
    static func spliceSubfolders(
        existingSubfolders: [FolderNode],
        rootPath: String,
        rootID: UUID,
        folderPath: String,
        updatedChildren: [FolderNode],
        updatedItemCount: Int,
        folderExists: Bool = true
    ) -> [FolderNode] {
        let normRoot = StorageDeviceResolver.normalizePath(rootPath)
        let normFolder = StorageDeviceResolver.normalizePath(folderPath)
        if normFolder == normRoot {
            return folderExists ? updatedChildren : []
        }

        // Pass 1: locate an existing matching node in the tree and update (or remove) it in place.
        func replaceExisting(in nodes: [FolderNode]) -> (nodes: [FolderNode], found: Bool, delta: Int) {
            var next: [FolderNode] = []
            next.reserveCapacity(nodes.count)
            var found = false
            var delta = 0

            for var node in nodes {
                let nodePath = StorageDeviceResolver.normalizePath(node.id)
                if !found && nodePath == normFolder {
                    found = true
                    if folderExists {
                        delta = updatedItemCount - node.itemCount
                        node.itemCount = updatedItemCount
                        node.children = updatedChildren
                        next.append(node)
                    } else {
                        delta = -node.itemCount
                    }
                } else if !found && StorageDeviceResolver.isPath(normFolder, inside: nodePath) {
                    let sub = replaceExisting(in: node.children)
                    if sub.found {
                        found = true
                        delta = sub.delta
                        node.children = sub.nodes
                        node.itemCount = max(0, node.itemCount + sub.delta)
                    }
                    next.append(node)
                } else {
                    next.append(node)
                }
            }
            return (next, found, delta)
        }

        let pass1 = replaceExisting(in: existingSubfolders)
        if pass1.found {
            return pass1.nodes
        }

        // Not present in existing tree: nothing to remove if it doesn't exist.
        guard folderExists else { return existingSubfolders }

        // Pass 2: brand-new folder (or nested chain) — insert missing nodes in sorted order.
        let effectiveRoot: String
        if StorageDeviceResolver.isPath(normFolder, inside: normRoot) {
            effectiveRoot = normRoot
        } else if !normRoot.hasPrefix("/private/"),
                  StorageDeviceResolver.isPath(normFolder, inside: "/private" + normRoot) {
            effectiveRoot = "/private" + normRoot
        } else {
            return existingSubfolders
        }

        let prefixCount = effectiveRoot == "/" ? 1 : effectiveRoot.count + 1
        let relative = String(normFolder.dropFirst(prefixCount))
        let components = relative.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return existingSubfolders }

        func insertPath(
            into nodes: [FolderNode],
            basePath: String,
            components: ArraySlice<String>
        ) -> (nodes: [FolderNode], delta: Int) {
            guard let head = components.first else { return (nodes, 0) }
            let targetPath = basePath == "/" ? "/\(head)" : "\(basePath)/\(head)"
            let remaining = components.dropFirst()
            var next = nodes

            if remaining.isEmpty {
                let newNode = FolderNode(
                    name: head,
                    url: URL(fileURLWithPath: targetPath, isDirectory: true),
                    rootID: rootID,
                    itemCount: updatedItemCount,
                    children: updatedChildren
                )
                next.append(newNode)
                next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return (next, updatedItemCount)
            }

            if let idx = next.firstIndex(where: { StorageDeviceResolver.normalizePath($0.id) == targetPath }) {
                let sub = insertPath(into: next[idx].children, basePath: targetPath, components: remaining)
                next[idx].children = sub.nodes
                next[idx].itemCount = max(0, next[idx].itemCount + sub.delta)
                return (next, sub.delta)
            } else {
                let sub = insertPath(into: [], basePath: targetPath, components: remaining)
                let intermediate = FolderNode(
                    name: head,
                    url: URL(fileURLWithPath: targetPath, isDirectory: true),
                    rootID: rootID,
                    itemCount: sub.delta,
                    children: sub.nodes
                )
                next.append(intermediate)
                next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                return (next, sub.delta)
            }
        }

        return insertPath(into: existingSubfolders, basePath: effectiveRoot, components: components[...]).nodes
    }

    private static func scanSingleRoot(
        root: StorageRoot,
        existingForRoot: [AssetItem],
        existingByPath: [String: AssetItem],
        existingSubfolders: [FolderNode],
        aggregator: MultiRootProgressAggregator?
    ) async -> SingleRootOutcome {
        let fm = FileManager.default
        // Preserve cached assets if an SMB share or external drive is temporarily unmounted/offline.
        let accessible = root.isAccessible
        guard accessible else {
            aggregator?.markFindingFinished(rootID: root.id, total: 0)
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: nil, accessible: false
            )
        }

        let resolvedDevice = StorageDeviceResolver.resolve(path: root.path, fallbackKind: root.kind)
        let resolvedRootURL = root.url.resolvingSymlinksInPath()
        let rootPath = StorageDeviceResolver.normalizePath(resolvedRootURL.path)

        guard fm.isReadableFile(atPath: resolvedRootURL.path) else {
            aggregator?.markFindingFinished(rootID: root.id, total: 0)
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: resolvedDevice, accessible: false
            )
        }

        guard let scanned = await enumerateAndProbeDirectory(
            targetURL: resolvedRootURL,
            targetPath: rootPath,
            root: root,
            resolvedRootPath: rootPath,
            existingByPath: existingByPath,
            aggregator: aggregator
        ) else {
            aggregator?.markFindingFinished(rootID: root.id, total: 0)
            return SingleRootOutcome(
                rootID: root.id, assets: existingForRoot, subfolders: existingSubfolders,
                resolvedDevice: resolvedDevice, accessible: false
            )
        }

        return SingleRootOutcome(
            rootID: root.id,
            assets: scanned.assets,
            subfolders: scanned.subfolders,
            resolvedDevice: resolvedDevice,
            accessible: true
        )
    }

    private static func enumerateAndProbeDirectory(
        targetURL: URL,
        targetPath: String,
        root: StorageRoot,
        resolvedRootPath: String,
        existingByPath: [String: AssetItem],
        aggregator: MultiRootProgressAggregator?
    ) async -> (assets: [AssetItem], subfolders: [FolderNode])? {
        let fm = FileManager.default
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
        let privateTargetPrefix = targetPath.hasPrefix("/private/") ? nil : ("/private" + targetPath)
        @inline(__always) func canonicalDirPath(_ url: URL, isSymlink: Bool) -> String {
            if isSymlink {
                return StorageDeviceResolver.normalizePath(url.resolvingSymlinksInPath().path)
            }
            var p = StorageDeviceResolver.normalizePath(url.path)
            if let priv = privateTargetPrefix, p == priv || p.hasPrefix(priv + "/") {
                p.removeFirst("/private".count)
            }
            return p
        }

        var enumerationDisconnected = false
        guard let enumerator = fm.enumerator(
            at: targetURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { errURL, _ in
                let errPath = StorageDeviceResolver.normalizePath(errURL.resolvingSymlinksInPath().path)
                if errPath == targetPath || errPath == resolvedRootPath || !root.isAccessible {
                    enumerationDisconnected = true
                    return false
                }
                return true
            }
        ) else {
            return nil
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
                // `targetURL` is already canonical; only invoke `resolvingSymlinksInPath()`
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
            if (candidateFiles.count & 63) == 0 {
                aggregator?.reportFinding(rootID: root.id, found: candidateFiles.count)
            }
        }

        // If the NAS dropped mid-enumeration or the scan was cancelled, never overwrite cached catalog rows.
        if Task.isCancelled || enumerationDisconnected || !root.isAccessible {
            return nil
        }
        aggregator?.markFindingFinished(rootID: root.id, total: candidateFiles.count)

        var scannedAssets: [AssetItem] = []
        scannedAssets.reserveCapacity(candidateFiles.count)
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
        var cachedReused = 0

        for entry in candidateFiles {
            let path = entry.url.path
            guard localSeen.insert(path).inserted else { continue }

            // Fast incremental reuse: skip CGImageSource, AVAsset, and sidecar reads if unchanged.
            if let cached = existingByPath[path],
               cached.rootID == root.id,
               cached.fileSize == entry.size,
               abs(cached.dateModified.timeIntervalSince(entry.modDate)) < 1.0,
               (cached.mediaType != .video || cached.pixelWidth != nil || cached.metadataProbed == true),
               (!cached.isPDF || cached.pixelWidth != nil || cached.metadataProbed == true),
               // Pre-v0.5.310 catalogs stored SVGs as `.design` with no size: re-probe them once.
               (!cached.isSVG || (cached.mediaType == .image && cached.metadataProbed == true)),
               // Catalogs from before animation support have no frame count: re-probe GIF/WebP once for animation.
               !Self.needsAnimationProbe(cached) {
                scannedAssets.append(cached)
                readDone += 1
                cachedReused += 1
                if (readDone & 63) == 0 {
                    aggregator?.reportReading(rootID: root.id, done: readDone, total: candidateFiles.count)
                }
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
        if cachedReused > 0 && (readDone & 63) != 0 {
            aggregator?.reportReading(rootID: root.id, done: readDone, total: candidateFiles.count)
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
                        var pageCount: Int?
                        var frameCount: Int?
                        var probed: Bool? = nil
                        if entry.ext == "svg" {
                            probed = true
                            if let dims = SVGRenderer.dimensions(url: entry.url) {
                                w = dims.width
                                h = dims.height
                            }
                        } else if mediaType == .image, AnimatedImage.candidateExtensions.contains(entry.ext) {
                            probed = true
                            if let anim = readAnimatableImageMetadata(url: entry.url) {
                                w = anim.width
                                h = anim.height
                                frameCount = anim.frameCount
                                if anim.frameCount > 1 { duration = anim.duration }
                            }
                        } else if mediaType == .image, let dims = readImageDimensions(url: entry.url) {
                            w = dims.width
                            h = dims.height
                        } else if mediaType == .video {
                            probed = true
                            if let meta = await readVideoMetadata(url: entry.url) {
                                w = meta.width
                                h = meta.height
                                duration = meta.duration
                            }
                        } else if entry.ext == "pdf" || entry.ext == "ai" {
                            probed = true
                            if let pdfMeta = readPDFMetadata(url: entry.url) {
                                w = pdfMeta.width
                                h = pdfMeta.height
                                pageCount = pdfMeta.pageCount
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
                            pageCount: pageCount,
                            frameCount: frameCount,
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
                    aggregator?.reportReading(rootID: root.id, done: readDone, total: totalCount)
                    if next < toProbe.count {
                        enqueue(toProbe[next]); next += 1
                    }
                }
                return results
            }
            scannedAssets.append(contentsOf: probedItems)
        }

        var directCountByFolder: [String: Int] = [:]
        for item in scannedAssets {
            let p = item.id
            if let slash = p.lastIndex(of: "/"), slash > p.startIndex {
                let parentPath = String(p[..<slash])
                directCountByFolder[parentPath, default: 0] += 1
            }
        }

        var visited: Set<String> = [targetPath]
        let tree = buildFolderTree(
            parentPath: targetPath,
            rootID: root.id,
            childDirsByParent: childDirsByParent,
            directCountByFolder: directCountByFolder,
            visited: &visited
        )

        return (scannedAssets, tree)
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

    private static func readPDFMetadata(url: URL) -> (width: Int, height: Int, pageCount: Int)? {
        guard let doc = PDFDocument(url: url), !doc.isLocked else { return nil }
        let pages = doc.pageCount
        guard pages > 0, let firstPage = doc.page(at: 0) else { return nil }
        let box = firstPage.bounds(for: .cropBox)
        let rot = abs(firstPage.rotation) % 180
        let rawW = abs(rot == 90 ? box.height : box.width)
        let rawH = abs(rot == 90 ? box.width : box.height)
        guard rawW.isFinite, rawH.isFinite,
              rawW > 0, rawH > 0,
              rawW < 1_000_000, rawH < 1_000_000 else { return nil }
        let w = Int(rawW.rounded())
        let h = Int(rawH.rounded())
        guard w > 0, h > 0 else { return nil }
        return (w, h, pages)
    }

    /// GIF/WebP entries from catalogs made before animation support (no frame count yet).
    /// Skips files already marked `metadataProbed == true` so unreadable/corrupt files don't re-probe every scan.
    nonisolated static func needsAnimationProbe(_ item: AssetItem) -> Bool {
        item.mediaType == .image && item.frameCount == nil && item.metadataProbed != true
            && AnimatedImage.reprobeExtensions.contains(item.fileExtension.lowercased())
    }

    /// Size plus frame count and loop length from one ImageIO source (no pixels decoded).
    nonisolated static func readAnimatableImageMetadata(url: URL) -> (width: Int, height: Int, frameCount: Int, duration: Double)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let info = AnimatedImage.probe(source: src)
        let (w, h) = orientation >= 5 && orientation <= 8 ? (ph, pw) : (pw, ph)
        return (w, h, info?.frameCount ?? 1, info?.totalDuration ?? 0)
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
