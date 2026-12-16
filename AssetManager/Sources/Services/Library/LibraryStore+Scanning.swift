import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
    func refreshAll() async {
        await remapRemountedVolumesAsync()
        await refresh(roots: roots)
    }

    /// Re-checks the drive that holds `url` (after a download or a saved crop). Folders outside every
    /// added drive aren't in the library, so nothing is scanned.
    func refresh(containing url: URL) async {
        let path = StorageDeviceResolver.normalizePath(url.standardizedFileURL.path)
        guard let root = roots.first(where: {
            let rootPath = StorageDeviceResolver.normalizePath($0.path)
            return path == rootPath || StorageDeviceResolver.isPath(path, inside: rootPath)
        }) else { return }
        await refresh(roots: [root])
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
        let wasEmpty = filteredAssets.isEmpty

        let reporter = ScanReporter { [weak self] progress in
            Task { @MainActor in
                guard let self, self.scanToken == token else { return }
                self.scanProgress = progress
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
            let previewMerged = computeFreshMerge(
                scannedAssets: scanned.assets,
                expectedGenerations: expectedGenerations
            ).merged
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

        // Compute the final merge *after* all awaits against current live state, accepting only roots
        // whose scan generation is still the newest.
        let result = computeFreshMerge(
            scannedAssets: scanned.assets,
            expectedGenerations: expectedGenerations
        )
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
            let previousAssets = allAssets
            let assetsChanged = previousAssets != result.merged
            didAssetsChange = assetsChanged
            var subfoldersChanged = false
            for id in result.acceptedRootIDs {
                let nextFolders = scanned.subfolders[id] ?? []
                if subfoldersByRoot[id] != nextFolders {
                    subfoldersByRoot[id] = nextFolders
                    subfoldersChanged = true
                }
            }
            if assetsChanged {
                allAssets = result.merged
                // Compute targeted delta (removed paths + added/changed items) instead of DELETE/INSERT of all rows.
                var prevByPath: [String: AssetItem] = [:]
                for item in previousAssets where result.acceptedRootIDs.contains(item.rootID) {
                    prevByPath[item.id] = item
                }
                var upserted: [AssetItem] = []
                var addedItems: [AssetItem] = []
                var freshPaths = Set<String>()
                freshPaths.reserveCapacity(result.freshAssets.count)
                for item in result.freshAssets {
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
                if !removedItems.isEmpty && !addedItems.isEmpty {
                    reconcileMovedAssets(removed: removedItems, added: addedItems, liveAssets: result.merged)
                }
                catalog.syncRootAssetsDelta(
                    removedPaths: removedPaths,
                    upserted: upserted,
                    subfolders: subfoldersChanged ? subfoldersByRoot : nil
                )
            } else if subfoldersChanged {
                catalog.saveSubfolders(subfoldersByRoot)
            }
            let onlineAcceptedRootIDs = Set(result.acceptedRootIDs.filter { scanned.reachability[$0] == true })
            if !onlineAcceptedRootIDs.isEmpty {
                let presentPaths = Set(result.freshAssets.map(\.id))
                pruneMissingTrashedPaths(onlineRootIDs: onlineAcceptedRootIDs, presentPaths: presentPaths)
            }
        }
        if scanToken == token { scanProgress = nil }
        if wasEmpty, !filteredAssets.isEmpty { gridRevealToken += 1 }
        if didAssetsChange || anyRootBecameReachable || !didCompleteSmallCopyPrep {
            didCompleteSmallCopyPrep = false
            prepareSmallCopies()
        }
        if didAssetsChange || anyRootBecameReachable || microWarmTask == nil {
            warmMicroThumbnails()
        }
    }

    func computeFreshMerge(
        scannedAssets: [AssetItem],
        expectedGenerations: [UUID: Int]
    ) -> (acceptedRootIDs: Set<UUID>, freshAssets: [AssetItem], merged: [AssetItem]) {
        let liveRootIDs = Set(roots.map(\.id))
        let acceptedRootIDs = Set(expectedGenerations.compactMap { id, gen -> UUID? in
            guard liveRootIDs.contains(id), scanGenerationByRoot[id] == gen else { return nil }
            return id
        })
        let kept = allAssets.filter { liveRootIDs.contains($0.rootID) && !acceptedRootIDs.contains($0.rootID) }
        var seen = Set(kept.map(\.id))
        let fresh = scannedAssets.filter { acceptedRootIDs.contains($0.rootID) && seen.insert($0.id).inserted }
        let merged = (kept + fresh).sorted { $0.dateModified > $1.dateModified }
        return (acceptedRootIDs, fresh, merged)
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
        // Build the deduplicated priority list off the main thread (O(1) COW snapshot on `@MainActor`).
        microWarmTask = Task.detached(priority: .userInitiated) { [weak self] in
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
            await MainActor.run { [weak self] in
                self?.warmColorSortKeys()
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
        colorWarmTask = Task.detached(priority: .utility) { [weak self] in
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
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.colorKeyByPath.merge(extracted) { _, new in new }
                self.catalog.saveAssetColors(extracted)
                if self.sortOrder.kind == .color {
                    self.invalidateFilteredData()
                }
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
        previewPrepTask = Task { [weak self] in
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
            guard let self, !Task.isCancelled else { return }
            guard !missing.isEmpty else {
                self.previewPrep = nil
                if allRootsReachable {
                    self.didCompleteSmallCopyPrep = true
                }
                return
            }
            self.previewPrep = PreviewPrepProgress(done: 0, total: missing.count)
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
                        self.previewPrep = PreviewPrepProgress(done: done, total: missing.count)
                    }
                    if next < missing.count {
                        let item = missing[next]; next += 1
                        group.addTask { await ThumbnailCache.shared.prepareSavedCopy(for: item, size: size) }
                    }
                }
            }
            if !Task.isCancelled {
                self.previewPrep = nil
                if allRootsReachable && !hadFailure {
                    self.didCompleteSmallCopyPrep = true
                }
            }
        }
    }
}
