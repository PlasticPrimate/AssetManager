import AppKit
import Foundation
import SwiftUI

private struct FreshMergeResult: Sendable {
    let acceptedRootIDs: Set<UUID>
    let freshAssets: [AssetItem]
    let merged: [AssetItem]
    let assetsChanged: Bool
    let upserted: [AssetItem]
    let addedItems: [AssetItem]
    let removedItems: [AssetItem]
    let removedPaths: [String]
}

private struct SubtreeMergeResult: Sendable {
    let merged: [AssetItem]
    let assetsChanged: Bool
    let upserted: [AssetItem]
    let addedItems: [AssetItem]
    let removedItems: [AssetItem]
    let removedPaths: [String]
    let splicedSubfolders: [FolderNode]
    let subfoldersChanged: Bool
}

extension LibraryStore {

    func refreshAll() async {
        await remapRemountedVolumesAsync()
        await refresh(roots: roots)
    }

    /// Re-checks only the subfolder (or drive, if at root level) that holds `url` (after a download or
    /// a saved crop). Folders outside every added drive aren't in the library, so nothing is scanned.
    func refresh(containing url: URL) async {
        let standardized = url.standardizedFileURL
        let path = StorageDeviceResolver.normalizePath(standardized.path)
        guard let root = roots.first(where: {
            let rootPath = StorageDeviceResolver.normalizePath($0.path)
            return path == rootPath || StorageDeviceResolver.isPath(path, inside: rootPath)
        }) else { return }
        let rootPath = StorageDeviceResolver.normalizePath(root.path)
        if path == rootPath {
            await refresh(roots: [root])
            return
        }
        let folderPath: String
        if standardized.hasDirectoryPath {
            folderPath = path
        } else {
            let isDirectory = await Task.detached(priority: .userInitiated) {
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            }.value
            folderPath = isDirectory
                ? path
                : StorageDeviceResolver.normalizePath(standardized.deletingLastPathComponent().path)
        }
        if folderPath != rootPath && StorageDeviceResolver.isPath(folderPath, inside: rootPath) {
            await refresh(folderPath: folderPath, in: root)
        } else {
            await refresh(roots: [root])
        }
    }

    /// Scans only a single subfolder (`folderPath`) and its descendants inside `root`, merging and
    /// diffing off the main thread and persisting only the targeted delta for that subtree.
    func refresh(folderPath: String, in root: StorageRoot) async {
        let normFolderPath = StorageDeviceResolver.normalizePath(folderPath)
        let normRootPath = StorageDeviceResolver.normalizePath(root.path)
        if normFolderPath == normRootPath {
            await refresh(roots: [root])
            return
        }
        guard roots.contains(where: { $0.id == root.id }) else { return }

        activeScans += 1
        defer { activeScans -= 1 }

        let expectedGen = (scanGenerationByRoot[root.id] ?? 0) + 1
        scanGenerationByRoot[root.id] = expectedGen

        let rootID = root.id
        let existingRootAssets = allAssets.filter { $0.rootID == rootID }
        let existingRootSubfolders = subfoldersByRoot[rootID] ?? []
        let folderURL = URL(fileURLWithPath: normFolderPath, isDirectory: true)

        let outcome = await Task.detached(priority: .userInitiated) {
            await LibraryScanner.scanSubtree(
                folderURL: folderURL,
                root: root,
                existingAssets: existingRootAssets,
                existingSubfolders: existingRootSubfolders
            )
        }.value

        guard roots.contains(where: { $0.id == rootID }),
              scanGenerationByRoot[rootID] == expectedGen else { return }
        guard outcome.accessible else { return }

        var becameReachable = false
        if rootReachability[rootID] != true {
            rootReachability[rootID] = true
            becameReachable = true
        }

        // Merge, diff, and splice subfolders off the main thread. Retry once if `allAssets`
        // mutated concurrently during the brief detached merge so live edits are never lost.
        var mergeResult: SubtreeMergeResult?
        for attempt in 0..<2 {
            let capturedAssets = allAssets
            let capturedSubfolders = subfoldersByRoot[rootID] ?? []
            let capturedVersion = assetsVersion
            let computed = await Task.detached(priority: .userInitiated) {
                Self.computeSubtreeMerge(
                    outcome: outcome,
                    requestedFolderPath: normFolderPath,
                    root: root,
                    previousAssets: capturedAssets,
                    previousSubfolders: capturedSubfolders
                )
            }.value
            guard roots.contains(where: { $0.id == rootID }),
                  scanGenerationByRoot[rootID] == expectedGen else { return }
            if assetsVersion == capturedVersion {
                mergeResult = computed
                break
            }
            if attempt == 1 {
                mergeResult = Self.computeSubtreeMerge(
                    outcome: outcome,
                    requestedFolderPath: normFolderPath,
                    root: root,
                    previousAssets: allAssets,
                    previousSubfolders: subfoldersByRoot[rootID] ?? []
                )
            }
        }
        guard let merge = mergeResult else { return }

        if merge.subfoldersChanged {
            subfoldersByRoot[rootID] = merge.splicedSubfolders
        }
        if merge.assetsChanged {
            allAssets = merge.merged
            if !merge.removedItems.isEmpty && !merge.addedItems.isEmpty {
                reconcileMovedAssets(removed: merge.removedItems, added: merge.addedItems, liveAssets: merge.merged)
            }
            catalog.syncRootAssetsDelta(
                removedPaths: merge.removedPaths,
                upserted: merge.upserted,
                subfolders: merge.subfoldersChanged ? subfoldersByRoot : nil
            )
        } else if merge.subfoldersChanged {
            catalog.saveSubfolders(subfoldersByRoot)
        }

        if !trashedPaths.isEmpty {
            let scannedFolder = outcome.folderPath
            let hasTrashedInSubtree = trashedPaths.contains {
                StorageDeviceResolver.isPath($0, inside: scannedFolder)
                    || (normFolderPath != scannedFolder && StorageDeviceResolver.isPath($0, inside: normFolderPath))
            }
            if hasTrashedInSubtree {
                let presentPaths = Set(allAssets.lazy.filter { $0.rootID == rootID }.map(\.id))
                pruneMissingTrashedPaths(onlineRootIDs: [rootID], presentPaths: presentPaths)
            }
        }

        if merge.assetsChanged || becameReachable {
            didCompleteSmallCopyPrep = false
            prepareSmallCopies()
            warmMicroThumbnails()
        }
    }

    /// Scans only `targets`, keeping every other drive's pictures as they are, then makes small copies
    /// ahead of time for any new pictures. Per-root generation tokens prevent an older scan from ever
    /// replacing a newer scan's results, and the final merge happens *after* preview preparation so edits
    /// made during the wait are never wiped out.
    func refresh(roots targets: [StorageRoot]) async {
        guard !targets.isEmpty else { return }
        activeScans += 1
        defer { activeScans -= 1 }
        scanToken += 1
        let token = scanToken
        scanProgress = ScanProgress(phase: .finding, done: 0, total: 0)

        var expectedGenerations: [UUID: Int] = [:]
        for root in targets {
            let gen = (scanGenerationByRoot[root.id] ?? 0) + 1
            scanGenerationByRoot[root.id] = gen
            expectedGenerations[root.id] = gen
        }

        let targetIDs = Set(targets.map(\.id))
        let existingAssets = allAssets.filter { targetIDs.contains($0.rootID) }
        let existingSubfolders = subfoldersByRoot.filter { targetIDs.contains($0.key) }
        let emptySessionIDs = Set(core.activeSessions.filter { $0.filteredAssets.isEmpty }.map(\.sessionID))
        let wasEmpty = filteredAssets.isEmpty

        let sharedCore = core
        let reporter = ScanReporter { [weak sharedCore] progress in
            Task { @MainActor [weak sharedCore] in
                guard let sharedCore, sharedCore.scanToken == token else { return }
                sharedCore.scanProgress = progress
            }
        }
        let scanned = await Task.detached(priority: .userInitiated) {
            await LibraryScanner.scanRoots(
                targets,
                existingAssets: existingAssets,
                existingSubfolders: existingSubfolders,
                reporter: reporter
            )
        }.value

        // If the user is waiting on the loading screen (empty view), prepare missing small previews
        // before revealing the grid (keeping the first 24 hot in RAM and saving the rest to SSD).
        if wasEmpty {
            let previewLiveRootIDs = Set(roots.map(\.id))
            let previewAccepted = acceptedRootIDs(for: expectedGenerations, liveRootIDs: previewLiveRootIDs)
            let previewBaseAssets = allAssets
            let previewMerged = await Task.detached(priority: .userInitiated) {
                Self.computeFreshMergeAndDelta(
                    scannedAssets: scanned.assets,
                    previousAssets: previewBaseAssets,
                    liveRootIDs: previewLiveRootIDs,
                    acceptedRootIDs: previewAccepted,
                    includeDelta: false
                ).merged
            }.value
            let ordered = filterAndSort(previewMerged)
            let firstScreenIDs = Set(ordered.prefix(24).map(\.id))
            let size = ThumbnailCache.smallTier
            let missing = await Task.detached(priority: .userInitiated) {
                let existingFiles = ThumbnailCache.shared.savedDiskFilenames()
                return ordered.filter { !ThumbnailCache.shared.hasSavedCopy(for: $0, size: size, in: existingFiles) }
            }.value

            if !missing.isEmpty {
                if scanToken == token {
                    scanProgress = ScanProgress(phase: .preparing, done: 0, total: missing.count)
                }
                var done = 0
                await withTaskGroup(of: Void.self) { group in
                    var next = 0
                    for _ in 0..<min(3, missing.count) {
                        let item = missing[next]; next += 1
                        let keepInRAM = firstScreenIDs.contains(item.id)
                        group.addTask {
                            if keepInRAM {
                                _ = await ThumbnailCache.shared.thumbnail(
                                    for: item,
                                    maxPixelSize: CGFloat(size),
                                    lane: .grid
                                )
                            } else {
                                await ThumbnailCache.shared.prepareSavedCopy(
                                    for: item,
                                    size: size,
                                    lane: .grid
                                )
                            }
                        }
                    }
                    while await group.next() != nil {
                        done += 1
                        if self.scanToken == token && (done % 3 == 0 || done == missing.count) {
                            self.scanProgress = ScanProgress(phase: .preparing, done: done, total: missing.count)
                        }
                        if next < missing.count {
                            let item = missing[next]; next += 1
                            let keepInRAM = firstScreenIDs.contains(item.id)
                            group.addTask {
                                if keepInRAM {
                                    _ = await ThumbnailCache.shared.thumbnail(
                                        for: item,
                                        maxPixelSize: CGFloat(size),
                                        lane: .grid
                                    )
                                } else {
                                    await ThumbnailCache.shared.prepareSavedCopy(
                                        for: item,
                                        size: size,
                                        lane: .grid
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // Compute the final merge, sort, equality check, and delta off the main thread *after* all awaits
        // against current live state, accepting only roots whose scan generation is still the newest.
        var finalResult: FreshMergeResult?
        for attempt in 0..<2 {
            let liveRootIDs = Set(roots.map(\.id))
            let accepted = acceptedRootIDs(for: expectedGenerations, liveRootIDs: liveRootIDs)
            if accepted.isEmpty {
                finalResult = FreshMergeResult(
                    acceptedRootIDs: [],
                    freshAssets: [],
                    merged: allAssets,
                    assetsChanged: false,
                    upserted: [],
                    addedItems: [],
                    removedItems: [],
                    removedPaths: []
                )
                break
            }
            let capturedAssets = allAssets
            let capturedVersion = assetsVersion
            let computed = await Task.detached(priority: .userInitiated) {
                Self.computeFreshMergeAndDelta(
                    scannedAssets: scanned.assets,
                    previousAssets: capturedAssets,
                    liveRootIDs: liveRootIDs,
                    acceptedRootIDs: accepted,
                    includeDelta: true
                )
            }.value
            let latestLiveRootIDs = Set(roots.map(\.id))
            let latestAccepted = acceptedRootIDs(for: expectedGenerations, liveRootIDs: latestLiveRootIDs)
            if assetsVersion == capturedVersion && latestAccepted == accepted {
                finalResult = computed
                break
            }
            if attempt == 1 {
                finalResult = Self.computeFreshMergeAndDelta(
                    scannedAssets: scanned.assets,
                    previousAssets: allAssets,
                    liveRootIDs: latestLiveRootIDs,
                    acceptedRootIDs: latestAccepted,
                    includeDelta: true
                )
            }
        }
        guard let result = finalResult else {
            if scanToken == token { scanProgress = nil }
            return
        }

        var anyRootBecameReachable = false
        for (id, online) in scanned.reachability where result.acceptedRootIDs.contains(id) {
            if rootReachability[id] != true && online {
                anyRootBecameReachable = true
            }
            if rootReachability[id] != online {
                rootReachability[id] = online
            }
        }
        let freshDevices = scanned.resolvedDevices.filter { result.acceptedRootIDs.contains($0.key) }
        applyResolvedDevices(freshDevices)

        var didAssetsChange = false
        if !result.acceptedRootIDs.isEmpty {
            didAssetsChange = result.assetsChanged
            var subfoldersChanged = false
            for id in result.acceptedRootIDs {
                let nextFolders = scanned.subfolders[id] ?? []
                if subfoldersByRoot[id] != nextFolders {
                    subfoldersByRoot[id] = nextFolders
                    subfoldersChanged = true
                }
            }
            if result.assetsChanged {
                allAssets = result.merged
                if !result.removedItems.isEmpty && !result.addedItems.isEmpty {
                    reconcileMovedAssets(removed: result.removedItems, added: result.addedItems, liveAssets: result.merged)
                }
                catalog.syncRootAssetsDelta(
                    removedPaths: result.removedPaths,
                    upserted: result.upserted,
                    subfolders: subfoldersChanged ? subfoldersByRoot : nil
                )
            } else if subfoldersChanged {
                catalog.saveSubfolders(subfoldersByRoot)
            }
            if !trashedPaths.isEmpty {
                let onlineAcceptedRootIDs = Set(result.acceptedRootIDs.filter { scanned.reachability[$0] == true })
                if !onlineAcceptedRootIDs.isEmpty {
                    let presentPaths = Set(result.freshAssets.map(\.id))
                    pruneMissingTrashedPaths(onlineRootIDs: onlineAcceptedRootIDs, presentPaths: presentPaths)
                }
            }
        }
        if scanToken == token { scanProgress = nil }
        core.forEachSession { session in
            if emptySessionIDs.contains(session.sessionID), !session.filteredAssets.isEmpty {
                session.gridRevealToken += 1
            }
        }
        if didAssetsChange || anyRootBecameReachable || !didCompleteSmallCopyPrep {
            didCompleteSmallCopyPrep = false
            prepareSmallCopies()
        }
        if didAssetsChange || anyRootBecameReachable || microWarmTask == nil {
            warmMicroThumbnails()
        }
    }

    private func acceptedRootIDs(
        for expectedGenerations: [UUID: Int],
        liveRootIDs: Set<UUID>
    ) -> Set<UUID> {
        Set(expectedGenerations.compactMap { id, gen -> UUID? in
            guard liveRootIDs.contains(id), scanGenerationByRoot[id] == gen else { return nil }
            return id
        })
    }

    nonisolated private static func computeFreshMergeAndDelta(
        scannedAssets: [AssetItem],
        previousAssets: [AssetItem],
        liveRootIDs: Set<UUID>,
        acceptedRootIDs: Set<UUID>,
        includeDelta: Bool
    ) -> FreshMergeResult {
        let kept = previousAssets.filter { liveRootIDs.contains($0.rootID) && !acceptedRootIDs.contains($0.rootID) }
        var seen = Set(kept.map(\.id))
        let fresh = scannedAssets.filter { acceptedRootIDs.contains($0.rootID) && seen.insert($0.id).inserted }
        let merged = (kept + fresh).sorted { $0.dateModified > $1.dateModified }
        guard includeDelta else {
            return FreshMergeResult(
                acceptedRootIDs: acceptedRootIDs,
                freshAssets: fresh,
                merged: merged,
                assetsChanged: false,
                upserted: [],
                addedItems: [],
                removedItems: [],
                removedPaths: []
            )
        }
        let assetsChanged = previousAssets != merged
        guard assetsChanged else {
            return FreshMergeResult(
                acceptedRootIDs: acceptedRootIDs,
                freshAssets: fresh,
                merged: merged,
                assetsChanged: false,
                upserted: [],
                addedItems: [],
                removedItems: [],
                removedPaths: []
            )
        }
        var prevByPath: [String: AssetItem] = [:]
        for item in previousAssets where acceptedRootIDs.contains(item.rootID) {
            prevByPath[item.id] = item
        }
        var upserted: [AssetItem] = []
        var addedItems: [AssetItem] = []
        var freshPaths = Set<String>()
        freshPaths.reserveCapacity(fresh.count)
        for item in fresh {
            freshPaths.insert(item.id)
            let prev = prevByPath[item.id]
            if prev == nil {
                addedItems.append(item)
            }
            if prev != item {
                upserted.append(item)
            }
        }
        let removedItems = prevByPath.values.filter { !freshPaths.contains($0.id) }
        let removedPaths = removedItems.map(\.id)
        return FreshMergeResult(
            acceptedRootIDs: acceptedRootIDs,
            freshAssets: fresh,
            merged: merged,
            assetsChanged: true,
            upserted: upserted,
            addedItems: addedItems,
            removedItems: removedItems,
            removedPaths: removedPaths
        )
    }

    nonisolated private static func computeSubtreeMerge(
        outcome: LibraryScanner.SubtreeScanOutcome,
        requestedFolderPath: String,
        root: StorageRoot,
        previousAssets: [AssetItem],
        previousSubfolders: [FolderNode]
    ) -> SubtreeMergeResult {
        let rootID = root.id
        let scannedFolder = outcome.folderPath
        let checkRequested = requestedFolderPath != scannedFolder
        @inline(__always) func inSubtree(_ path: String) -> Bool {
            StorageDeviceResolver.isPath(path, inside: scannedFolder)
                || (checkRequested && StorageDeviceResolver.isPath(path, inside: requestedFolderPath))
        }

        var keptAssets: [AssetItem] = []
        keptAssets.reserveCapacity(previousAssets.count)
        var prevSubtreeByPath: [String: AssetItem] = [:]
        for item in previousAssets {
            if item.rootID == rootID && inSubtree(item.id) {
                prevSubtreeByPath[item.id] = item
            } else {
                keptAssets.append(item)
            }
        }

        var freshSubtree: [AssetItem] = []
        freshSubtree.reserveCapacity(outcome.assets.count)
        var freshPaths = Set<String>()
        freshPaths.reserveCapacity(outcome.assets.count)
        var upserted: [AssetItem] = []
        var addedItems: [AssetItem] = []
        for item in outcome.assets {
            guard freshPaths.insert(item.id).inserted else { continue }
            freshSubtree.append(item)
            let prev = prevSubtreeByPath[item.id]
            if prev == nil {
                addedItems.append(item)
            }
            if prev != item {
                upserted.append(item)
            }
        }
        let removedItems = prevSubtreeByPath.values.filter { !freshPaths.contains($0.id) }
        let removedPaths = removedItems.map(\.id)

        let resolvedRootPath = StorageDeviceResolver.normalizePath(root.url.resolvingSymlinksInPath().path)
        let splicedSubfolders = LibraryScanner.spliceSubfolders(
            existingSubfolders: previousSubfolders,
            rootPath: resolvedRootPath,
            rootID: rootID,
            folderPath: scannedFolder,
            updatedChildren: outcome.subfolders,
            updatedItemCount: freshSubtree.count,
            folderExists: outcome.folderExists
        )
        let subfoldersChanged = splicedSubfolders != previousSubfolders

        // Fast path: when nothing inside the subtree was added, removed, or modified, skip sorting 50k items.
        if removedItems.isEmpty && upserted.isEmpty {
            return SubtreeMergeResult(
                merged: previousAssets,
                assetsChanged: false,
                upserted: [],
                addedItems: [],
                removedItems: [],
                removedPaths: [],
                splicedSubfolders: splicedSubfolders,
                subfoldersChanged: subfoldersChanged
            )
        }

        // Guard against rare symlink collisions with assets kept outside this subtree.
        var keptPaths = Set<String>()
        keptPaths.reserveCapacity(keptAssets.count)
        for item in keptAssets { keptPaths.insert(item.id) }
        let dedupedFresh = freshSubtree.filter { !keptPaths.contains($0.id) }
        let merged = (keptAssets + dedupedFresh).sorted { $0.dateModified > $1.dateModified }
        let assetsChanged = previousAssets != merged
        return SubtreeMergeResult(
            merged: merged,
            assetsChanged: assetsChanged,
            upserted: upserted.filter { !keptPaths.contains($0.id) },
            addedItems: addedItems.filter { !keptPaths.contains($0.id) },
            removedItems: removedItems,
            removedPaths: removedPaths,
            splicedSubfolders: splicedSubfolders,
            subfoldersChanged: subfoldersChanged
        )
    }

    func computeFreshMerge(
        scannedAssets: [AssetItem],
        expectedGenerations: [UUID: Int]
    ) -> (acceptedRootIDs: Set<UUID>, freshAssets: [AssetItem], merged: [AssetItem]) {
        let liveRootIDs = Set(roots.map(\.id))
        let accepted = acceptedRootIDs(for: expectedGenerations, liveRootIDs: liveRootIDs)
        let res = Self.computeFreshMergeAndDelta(
            scannedAssets: scannedAssets,
            previousAssets: allAssets,
            liveRootIDs: liveRootIDs,
            acceptedRootIDs: accepted,
            includeDelta: false
        )
        return (res.acceptedRootIDs, res.freshAssets, res.merged)
    }

    /// Makes the small copy of every picture that doesn't have one saved yet, in the background, so
    /// browsing is instant afterwards (what Photos and Lightroom do on import). Runs again after each scan;
    /// pictures that already have a copy are skipped, so each copy is only ever made once.
    /// Warms ~112px micro-thumbnails into RAM for the entire library (current view first), reading
    /// solely from local SSD caches so rapid scrollbar drags never hit a wall of placeholders.
    func warmMicroThumbnails() {
        microWarmTask?.cancel()
        let visibleSnapshot = filteredAssets
        let allSnapshot = allAssets
        guard !allSnapshot.isEmpty || !visibleSnapshot.isEmpty else { return }
        let sharedCore = core
        // Build the deduplicated priority list off the main thread (O(1) COW snapshot on `@MainActor`).
        microWarmTask = Task.detached(priority: .userInitiated) { [weak sharedCore] in
            var seen = Set<String>()
            seen.reserveCapacity(allSnapshot.count)
            var ordered: [AssetItem] = []
            ordered.reserveCapacity(allSnapshot.count)
            for item in visibleSnapshot where seen.insert(item.id).inserted {
                ordered.append(item)
            }
            for item in allSnapshot where seen.insert(item.id).inserted {
                ordered.append(item)
            }
            guard !Task.isCancelled, !ordered.isEmpty else { return }
            await ThumbnailCache.shared.warmMicroThumbnails(for: ordered)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak sharedCore] in
                guard let sharedCore,
                      let driver = sharedCore.preferredToastSession ?? sharedCore.activeSessions.first else { return }
                driver.warmColorSortKeys()
            }
        }
    }

    /// Computes missing perceptual OKLCH color sort keys from local micro-thumbnails/previews
    /// (zero NAS reads) and persists them to `catalog.sqlite`.
    func warmColorSortKeys() {
        colorWarmTask?.cancel()
        let visibleSnapshot = filteredAssets
        let allSnapshot = allAssets
        let existingColors = colorKeyByPath
        guard !allSnapshot.isEmpty || !visibleSnapshot.isEmpty else { return }
        // Fast exit when every asset already has a persisted color key (skipping task spawn & dedupe).
        if existingColors.count >= allSnapshot.count,
           allSnapshot.allSatisfy({ existingColors[$0.id] != nil }) {
            return
        }
        let sharedCore = core
        colorWarmTask = Task.detached(priority: .utility) { [weak sharedCore] in
            var seen = Set<String>()
            var missing: [AssetItem] = []
            for item in visibleSnapshot where existingColors[item.id] == nil && seen.insert(item.id).inserted {
                missing.append(item)
            }
            for item in allSnapshot where existingColors[item.id] == nil && seen.insert(item.id).inserted {
                missing.append(item)
            }
            guard !Task.isCancelled, !missing.isEmpty else { return }
            let extracted = await ThumbnailCache.shared.extractColorKeys(for: missing)
            guard !Task.isCancelled, !extracted.isEmpty else { return }
            await MainActor.run { [weak sharedCore] in
                guard let sharedCore else { return }
                sharedCore.colorKeyByPath.merge(extracted) { _, new in new }
                sharedCore.catalog.saveAssetColors(extracted)
                sharedCore.invalidateFilteredColorSort()
            }
        }
    }

    func prepareSmallCopies() {
        previewPrepTask?.cancel()
        let reachable = Set(roots.filter { isRootAccessible($0) }.map(\.id))
        let allRootsReachable = !roots.isEmpty && reachable.count == roots.count
        let visibleSnapshot = filteredAssets
        let allSnapshot = allAssets
        let size = ThumbnailCache.smallTier
        let sharedCore = core
        previewPrepTask = Task { @MainActor [weak sharedCore] in
            let missing = await Task.detached(priority: .utility) {
                var seen = Set<String>()
                seen.reserveCapacity(allSnapshot.count)
                var prepItems: [AssetItem] = []
                prepItems.reserveCapacity(allSnapshot.count)
                for item in visibleSnapshot where reachable.contains(item.rootID) && seen.insert(item.id).inserted {
                    prepItems.append(item)
                }
                for item in allSnapshot where reachable.contains(item.rootID) && seen.insert(item.id).inserted {
                    prepItems.append(item)
                }
                let existingFiles = ThumbnailCache.shared.savedDiskFilenames()
                return prepItems.filter { !ThumbnailCache.shared.hasSavedCopy(for: $0, size: size, in: existingFiles) }
            }.value
            guard let sharedCore, !Task.isCancelled else { return }
            guard !missing.isEmpty else {
                sharedCore.previewPrep = nil
                if allRootsReachable {
                    sharedCore.didCompleteSmallCopyPrep = true
                }
                return
            }
            sharedCore.previewPrep = PreviewPrepProgress(done: 0, total: missing.count)
            var done = 0
            var hadFailure = false
            await withTaskGroup(of: Bool.self) { group in
                var next = 0
                for _ in 0..<min(4, missing.count) {
                    let item = missing[next]; next += 1
                    group.addTask { await ThumbnailCache.shared.prepareSavedCopy(for: item, size: size) }
                }
                while let ok = await group.next() {
                    if !ok { hadFailure = true }
                    if Task.isCancelled { group.cancelAll(); break }
                    done += 1
                    if done % 5 == 0 || done == missing.count {
                        sharedCore.previewPrep = PreviewPrepProgress(done: done, total: missing.count)
                    }
                    if next < missing.count {
                        let item = missing[next]; next += 1
                        group.addTask { await ThumbnailCache.shared.prepareSavedCopy(for: item, size: size) }
                    }
                }
            }
            if !Task.isCancelled {
                sharedCore.previewPrep = nil
                if allRootsReachable && !hadFailure {
                    sharedCore.didCompleteSmallCopyPrep = true
                }
            }
        }
    }
}
