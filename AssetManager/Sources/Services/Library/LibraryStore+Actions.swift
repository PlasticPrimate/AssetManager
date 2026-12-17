import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
    func toggleFavorite(_ item: AssetItem) {
        let path = item.id
        let favTitle = builtInTitle(for: .favorites)
        if favoritePaths.contains(path) {
            favoritePaths.remove(path)
            catalog.removeFavorites([path])
            markBoardFavoritesChanged(forPaths: [path])
            showToast("Removed from \(favTitle)", icon: "star", undoLabel: "Undo") { [weak self] in
                guard let self else { return }
                self.favoritePaths.insert(path)
                self.catalog.addFavorites([path])
                self.markBoardFavoritesChanged(forPaths: [path])
                self.showToast("Restored to \(favTitle)", icon: "star.fill")
            }
        } else {
            favoritePaths.insert(path)
            catalog.addFavorites([path])
            markBoardFavoritesChanged(forPaths: [path])
            showToast("Added to \(favTitle)", icon: "star.fill")
        }
    }

    func isFavorite(_ item: AssetItem) -> Bool {
        favoritePaths.contains(item.id)
    }

    func addStorageRootViaPanel() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let panel = NSOpenPanel()
            panel.title = "Choose Local or ZimaOS SMB Folder"
            panel.message = "Select a local folder or a mounted ZimaOS SMB share under /Volumes."
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true

            let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                Task { @MainActor [weak self] in
                    self?.addStorageRoot(url: url)
                }
            }

            if let window = self.hostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    func addStorageRoot(url: URL, customName: String? = nil) {
        let normalized = StorageDeviceResolver.normalizePath(url.standardizedFileURL.path)

        // 1. Exact duplicate -> jump to it.
        if let existing = roots.first(where: { StorageDeviceResolver.normalizePath($0.path) == normalized }) {
            let devID = effectiveDeviceID(for: existing)
            if collapsedDeviceIDs.remove(devID) != nil {
                persistSidebarExpansion()
            }
            selection = .root(existing.id)
            return
        }

        // 2. Subfolder of an existing root -> keep the parent as the sole owner and navigate straight to it.
        if let parentRoot = roots.first(where: { StorageDeviceResolver.isPath(normalized, inside: $0.path) }) {
            let devID = effectiveDeviceID(for: parentRoot)
            if collapsedDeviceIDs.remove(devID) != nil {
                persistSidebarExpansion()
            }
            expandedFolderPaths.insert(StorageDeviceResolver.normalizePath(parentRoot.path))
            persistSidebarExpansion()
            selection = .folder(URL(fileURLWithPath: normalized, isDirectory: true), rootID: parentRoot.id)
            showToast("Already inside \(displayName(for: parentRoot))", icon: "folder")
            return
        }

        // 3. Parent of one or more existing roots -> absorb child roots cleanly so no file has two owners.
        let childRoots = roots.filter { StorageDeviceResolver.isPath($0.path, inside: normalized) }
        let name = customName ?? url.lastPathComponent
        let root = StorageRoot(name: name, path: normalized)

        if !childRoots.isEmpty {
            let childIDs = Set(childRoots.map(\.id))
            roots.removeAll { childIDs.contains($0.id) }
            for cid in childIDs {
                subfoldersByRoot.removeValue(forKey: cid)
                scanGenerationByRoot[cid, default: 0] += 1
            }
            // Reassign cached assets from absorbed child roots to the new parent until rescan completes.
            allAssets = allAssets.map { item in
                guard childIDs.contains(item.rootID) else { return item }
                return AssetItem(
                    url: item.url,
                    rootID: root.id,
                    filename: item.filename,
                    fileExtension: item.fileExtension,
                    mediaType: item.mediaType,
                    fileSize: item.fileSize,
                    dateModified: item.dateModified,
                    dateAdded: item.dateAdded,
                    pixelWidth: item.pixelWidth,
                    pixelHeight: item.pixelHeight,
                    durationSeconds: item.durationSeconds,
                    pageCount: item.pageCount,
                    frameCount: item.frameCount,
                    sourceURL: item.sourceURL,
                    sourceTool: item.sourceTool,
                    metadataProbed: item.metadataProbed,
                    cachedPath: item.id
                )
            }
            for cid in childIDs {
                catalog.reassignRoot(from: cid, to: root.id)
            }
            catalog.saveSubfolders(subfoldersByRoot)
        }

        roots.append(root)
        let devID = effectiveDeviceID(for: root)
        if collapsedDeviceIDs.remove(devID) != nil {
            persistSidebarExpansion()
        }
        persistRoots()
        if !childRoots.isEmpty {
            showToast("Combined into \(displayName(for: root))", icon: "folder.badge.plus")
        }
        // Counts as scanning straight away, so a brand-new empty view shows the loading screen, not "No assets".
        activeScans += 1
        selection = .root(root.id)
        Task {
            await refresh(roots: [root])
            activeScans -= 1
        }
    }

    func relocateStorageRootViaPanel(_ root: StorageRoot) {
        let panel = NSOpenPanel()
        panel.title = "Relocate “\(displayName(for: root))”"
        panel.message = "Choose the folder's new location. Favorites, Library folders, and custom order will carry over."
        panel.prompt = "Relocate Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        let parent = URL(fileURLWithPath: root.path).deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parent.path) {
            panel.directoryURL = parent
        }
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                if self.relocateStorageRoot(root, to: url) {
                    if let updated = self.roots.first(where: { $0.id == root.id }) {
                        await self.refresh(roots: [updated])
                    }
                }
            }
        }
    }

    @discardableResult
    func relocateStorageRoot(_ root: StorageRoot, to url: URL) -> Bool {
        let newPath = StorageDeviceResolver.normalizePath(url.standardizedFileURL.path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: newPath, isDirectory: &isDir), isDir.boolValue else {
            showToast("Selected path is not a folder", icon: "exclamationmark.triangle")
            return false
        }
        guard let idx = roots.firstIndex(where: { $0.id == root.id }) else { return false }
        let oldPath = StorageDeviceResolver.normalizePath(roots[idx].path)
        if newPath == oldPath {
            rootReachability[root.id] = true
            if roots[idx].kind != .smb {
                roots[idx].bookmarkData = StorageRoot.makeBookmark(for: newPath)
                persistRoots()
            }
            return true
        }
        if roots.contains(where: { $0.id != root.id && StorageDeviceResolver.normalizePath($0.path) == newPath }) {
            showToast("That folder is already in your Sources", icon: "folder")
            return false
        }

        let resolved = StorageDeviceResolver.resolve(path: newPath, fallbackKind: roots[idx].kind)
        let oldLast = URL(fileURLWithPath: oldPath).lastPathComponent
        let newLast = URL(fileURLWithPath: newPath).lastPathComponent
        if roots[idx].name == oldLast && !newLast.isEmpty {
            roots[idx].name = newLast
        }
        roots[idx].path = newPath
        roots[idx].kind = resolved.kind
        roots[idx].deviceID = resolved.id
        roots[idx].deviceName = resolved.name
        roots[idx].volumeUUID = resolved.volumeUUID
        roots[idx].bookmarkData = resolved.kind != .smb ? StorageRoot.makeBookmark(for: newPath) : nil
        rootReachability[root.id] = true
        scanGenerationByRoot[root.id, default: 0] += 1

        applyVolumeRemaps([(oldPath, newPath)])
        showToast("Relocated “\(displayName(for: roots[idx]))”", icon: "folder.badge.gearshape")
        return true
    }

    func removeStorageRoot(_ root: StorageRoot) {
        let previousIndex = roots.firstIndex(where: { $0.id == root.id }) ?? roots.count
        let removedSubfolders = subfoldersByRoot[root.id]
        let removedAssets = allAssets.filter { $0.rootID == root.id }
        let removedDeviceID = effectiveDeviceID(for: root)
        let previousSelection = selection
        let remainingOnSameDevice = roots.filter { $0.id != root.id && effectiveDeviceID(for: $0) == removedDeviceID }
        let shouldResetSelection: Bool
        switch selection {
        case .root(let id) where id == root.id:
            shouldResetSelection = true
        case .folder(_, let rootID) where rootID == root.id:
            shouldResetSelection = true
        case .device(let devID) where devID == removedDeviceID && remainingOnSameDevice.isEmpty:
            shouldResetSelection = true
        default:
            shouldResetSelection = false
        }

        let removedIDs = Set(removedAssets.map(\.id))
        scanGenerationByRoot[root.id, default: 0] += 1
        roots.removeAll { $0.id == root.id }
        subfoldersByRoot.removeValue(forKey: root.id)
        allAssets.removeAll { $0.rootID == root.id }
        core.forEachSession { session in
            let remainingSel = session.selectedAssetIDs.subtracting(removedIDs)
            if remainingSel.isEmpty {
                session.clearSelection()
            } else if remainingSel != session.selectedAssetIDs {
                session.isUpdatingSelectionSet = true
                session.selectedAssetIDs = remainingSel
                if let primary = session.selectedAssetID, removedIDs.contains(primary) {
                    session.selectedAssetID = remainingSel.first
                }
                if let anchor = session.selectionAnchorID, removedIDs.contains(anchor) {
                    session.selectionAnchorID = session.selectedAssetID
                }
                session.isUpdatingSelectionSet = false
            }
            if let lb = session.lightboxAssetID, removedIDs.contains(lb) {
                session.endHeroZoomNow()
                session.lightboxAssetID = nil
            }
            let resetSession: Bool
            switch session.selection {
            case .root(let id) where id == root.id:
                resetSession = true
            case .folder(_, let rootID) where rootID == root.id:
                resetSession = true
            case .device(let devID) where devID == removedDeviceID && remainingOnSameDevice.isEmpty:
                resetSession = true
            default:
                resetSession = false
            }
            if resetSession {
                session.selection = .allAssets
            }
        }
        persistRoots()
        catalog.saveAssets([], forRootIDs: [root.id], subfolders: subfoldersByRoot)
        if previewPrepTask != nil { prepareSmallCopies() }

        let rootLabel = displayName(for: root)
        showToast("Removed \(rootLabel)", icon: "folder.badge.minus", undoLabel: "Undo") { [weak self] in
            guard let self else { return }
            let norm = StorageDeviceResolver.normalizePath(root.path)
            let overlaps = self.roots.contains {
                let p = StorageDeviceResolver.normalizePath($0.path)
                return p == norm || StorageDeviceResolver.isPath(norm, inside: p) || StorageDeviceResolver.isPath(p, inside: norm)
            }
            guard !overlaps else { return }
            let insertAt = min(previousIndex, self.roots.count)
            self.roots.insert(root, at: insertAt)
            if let removedSubfolders {
                self.subfoldersByRoot[root.id] = removedSubfolders
            }
            let existingPaths = Set(self.allAssets.map(\.id))
            let dedupedRestored = removedAssets.filter { !existingPaths.contains($0.id) }
            self.allAssets = (self.allAssets + dedupedRestored).sorted { $0.dateModified > $1.dateModified }
            if shouldResetSelection {
                self.selection = previousSelection
            }
            self.persistRoots()
            self.catalog.saveAssets(dedupedRestored, forRootIDs: [root.id], subfolders: self.subfoldersByRoot)
            self.showToast("Restored \(rootLabel)", icon: "folder")
        }
    }

    func revealInFinder(_ item: AssetItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func copyPath(_ item: AssetItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.url.path, forType: .string)
        showToast("Copied path", icon: "doc.on.doc")
    }

    func stepGridSelection(_ direction: GridNavDirection, extending: Bool = false) {
        let list = filteredAssets
        guard !list.isEmpty else { return }

        guard let currentID = selectedAssetID else {
            selectedAssetID = list[0].id
            keyboardNavTrigger += 1
            return
        }
        let idx: Int
        if let cached = drag.cachedLayout, cached.key.listVersion == listVersion,
           let fastIdx = cached.indexByID[currentID], list.indices.contains(fastIdx),
           list[fastIdx].id == currentID {
            idx = fastIdx
        } else if let inputs = drag.cachedInputs, inputs.listVersion == listVersion,
                  let fastIdx = inputs.indexByID[currentID], list.indices.contains(fastIdx),
                  list[fastIdx].id == currentID {
            idx = fastIdx
        } else if let found = list.firstIndex(where: { $0.id == currentID }) {
            idx = found
        } else {
            selectedAssetID = list[0].id
            keyboardNavTrigger += 1
            return
        }

        func commit(_ target: Int) {
            guard target != idx else { return }
            hoverFrozenAt = NSEvent.mouseLocation
            if extending {
                selectAssetRange(to: list[target].id)
            } else {
                selectSingleAsset(list[target].id)
            }
            keyboardNavTrigger += 1
        }

        // Uniform O(1) math — never scans or allocates frames.
        if viewMode == .uniform {
            let cols = max(1, renderedGridColumns)
            let target: Int
            switch direction {
            case .right: target = min(idx + 1, list.count - 1)
            case .left: target = max(idx - 1, 0)
            case .down: target = (idx + cols < list.count) ? (idx + cols) : idx
            case .up: target = (idx - cols >= 0) ? (idx - cols) : idx
            }
            commit(target)
            return
        }

        // Justified & Mosaic left/right follow reading order in O(1) without touching frames.
        if viewMode.wholePictures {
            switch direction {
            case .right:
                commit(min(idx + 1, list.count - 1))
                return
            case .left:
                commit(max(idx - 1, 0))
                return
            case .up, .down:
                break
            }
        }

        // Reuse cached grid layout when current width/layout matches so arrow-key navigation in big folders is instant.
        let resolvedLayout: GridDragController.CachedGridLayout
        if let cached = drag.cachedLayout,
           cached.key.listVersion == listVersion,
           cached.key.mode == viewMode,
           cached.key.columns == renderedGridColumns,
           abs(cached.key.width - gridLayoutWidth) < 0.5,
           cached.key.columnMemoryVersion == (viewMode == .masonry ? columnMemoryVersion : 0),
           cached.key.mosaicRolesVersion == (viewMode == .mosaic ? mosaicRolesVersion : 0),
           cached.result.frames.count == list.count {
            resolvedLayout = cached
        } else {
            resolvedLayout = drag.resolveLayout(
                items: list,
                mode: viewMode,
                columns: renderedGridColumns,
                width: gridLayoutWidth,
                library: self,
                makeActive: false
            )
        }
        let frames = resolvedLayout.result.frames
        let totalHeight = resolvedLayout.result.totalHeight
        guard idx < frames.count else { return }

        let current = frames[idx]

        // Justified and Mosaic tiles have no columns: up/down search only a local Y band via `indicesInBand`
        // (widening only if no overlapping neighbor lies in the immediate band).
        if viewMode.wholePictures {
            let bandStep = max(current.height * 4, 800)
            var target = idx
            switch direction {
            case .down:
                let maxYLimit = max(totalHeight, current.maxY)
                if current.maxY + 1 < maxYLimit {
                    var span = bandStep
                    while true {
                        let high = min(maxYLimit, current.maxY + span)
                        let candidates = AssetGalleryLayout.indicesInBand(
                            frames: frames,
                            mode: viewMode,
                            columns: renderedGridColumns,
                            low: current.maxY - 2,
                            high: high
                        )
                        var bestIdx = idx
                        var bestY = CGFloat.greatestFiniteMagnitude
                        for i in candidates {
                            let f = frames[i]
                            if f.minY >= current.maxY - 1 && f.minX <= current.midX && f.maxX >= current.midX && f.minY < bestY {
                                bestY = f.minY
                                bestIdx = i
                            }
                        }
                        if bestIdx != idx || high >= maxYLimit {
                            target = bestIdx
                            break
                        }
                        span *= 4
                    }
                }
            case .up:
                if current.minY > 1 {
                    var span = bandStep
                    while true {
                        let low = max(0, current.minY - span)
                        let candidates = AssetGalleryLayout.indicesInBand(
                            frames: frames,
                            mode: viewMode,
                            columns: renderedGridColumns,
                            low: low,
                            high: current.minY + 2
                        )
                        var bestIdx = idx
                        var bestY = -CGFloat.greatestFiniteMagnitude
                        for i in candidates {
                            let f = frames[i]
                            if f.maxY <= current.minY + 1 && f.minX <= current.midX && f.maxX >= current.midX && f.maxY > bestY {
                                bestY = f.maxY
                                bestIdx = i
                            }
                        }
                        if bestIdx != idx || low <= 0 {
                            target = bestIdx
                            break
                        }
                        span *= 4
                    }
                }
            case .left, .right:
                break
            }
            commit(target)
            return
        }

        // Masonry O(1)/O(log N) navigation via `MasonryResizePlan` per-column sorted index arrays.
        if let plan = resolvedLayout.masonryPlan, plan.slots.count == frames.count {
            let slot = plan.slots[idx]
            let colIndices = plan.columnIndices
            let target: Int

            func nearestByMidY(in colList: [Int], targetMidY: CGFloat) -> Int {
                var lo = 0, hi = colList.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if frames[colList[mid]].midY < targetMidY { lo = mid + 1 } else { hi = mid }
                }
                if lo == 0 { return colList[0] }
                if lo >= colList.count { return colList[colList.count - 1] }
                let prevIdx = colList[lo - 1]
                let currIdx = colList[lo]
                let dPrev = abs(frames[prevIdx].midY - targetMidY)
                let dCurr = abs(frames[currIdx].midY - targetMidY)
                if dPrev < dCurr { return prevIdx }
                if dCurr < dPrev { return currIdx }
                return min(prevIdx, currIdx)
            }

            switch direction {
            case .down:
                let colList = colIndices[slot.col]
                let nextPos = slot.countAbove + 1
                target = nextPos < colList.count ? colList[nextPos] : idx

            case .up:
                let colList = colIndices[slot.col]
                let prevPos = slot.countAbove - 1
                target = prevPos >= 0 ? colList[prevPos] : idx

            case .right:
                if let nextCol = ((slot.col + 1)..<colIndices.count).first(where: { !colIndices[$0].isEmpty }) {
                    target = nearestByMidY(in: colIndices[nextCol], targetMidY: current.midY)
                } else if let firstCol = colIndices.indices.first(where: { !colIndices[$0].isEmpty }) {
                    let colList = colIndices[firstCol]
                    var lo = 0, hi = colList.count
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if frames[colList[mid]].midY <= current.midY { lo = mid + 1 } else { hi = mid }
                    }
                    target = lo < colList.count ? colList[lo] : idx
                } else {
                    target = idx
                }

            case .left:
                if let prevCol = (0..<slot.col).reversed().first(where: { !colIndices[$0].isEmpty }) {
                    target = nearestByMidY(in: colIndices[prevCol], targetMidY: current.midY)
                } else if let lastCol = colIndices.indices.reversed().first(where: { !colIndices[$0].isEmpty }) {
                    let colList = colIndices[lastCol]
                    var lo = 0, hi = colList.count
                    while lo < hi {
                        let mid = (lo + hi) >> 1
                        if frames[colList[mid]].midY < current.midY { lo = mid + 1 } else { hi = mid }
                    }
                    target = lo > 0 ? colList[lo - 1] : idx
                } else {
                    target = idx
                }
            }
            commit(target)
            return
        }

        // Band-scoped fallback if MasonryResizePlan is unavailable.
        let bandPad = max(current.height * 4, 800)
        let maxYLimit = max(totalHeight, current.maxY)
        let localCandidates = AssetGalleryLayout.indicesInBand(
            frames: frames,
            mode: viewMode,
            columns: renderedGridColumns,
            masonryPlan: resolvedLayout.masonryPlan,
            low: max(0, current.minY - bandPad),
            high: min(maxYLimit, current.maxY + bandPad)
        )
        let searchSets: [[Int]] = localCandidates.count < frames.count
            ? [localCandidates, Array(frames.indices)]
            : [localCandidates]

        var target = idx
        for candidates in searchSets {
            switch direction {
            case .down:
                var bestIdx = idx
                var bestY = CGFloat.greatestFiniteMagnitude
                for i in candidates {
                    let f = frames[i]
                    if abs(f.minX - current.minX) < 1 && f.minY > current.minY + 1 && f.minY < bestY {
                        bestY = f.minY
                        bestIdx = i
                    }
                }
                target = bestIdx

            case .up:
                var bestIdx = idx
                var bestY = -CGFloat.greatestFiniteMagnitude
                for i in candidates {
                    let f = frames[i]
                    if abs(f.minX - current.minX) < 1 && f.minY < current.minY - 1 && f.minY > bestY {
                        bestY = f.minY
                        bestIdx = i
                    }
                }
                target = bestIdx

            case .right:
                var nearestColX = CGFloat.greatestFiniteMagnitude
                var leftmostX = CGFloat.greatestFiniteMagnitude
                for i in candidates {
                    let f = frames[i]
                    if f.minX < leftmostX { leftmostX = f.minX }
                    if f.minX > current.minX + 1 && f.minX < nearestColX { nearestColX = f.minX }
                }
                if nearestColX < CGFloat.greatestFiniteMagnitude {
                    var bestIdx = idx
                    var bestDist = CGFloat.greatestFiniteMagnitude
                    for i in candidates {
                        let f = frames[i]
                        if abs(f.minX - nearestColX) < 1 {
                            let d = abs(f.midY - current.midY)
                            if d < bestDist { bestDist = d; bestIdx = i }
                        }
                    }
                    target = bestIdx
                } else if leftmostX < CGFloat.greatestFiniteMagnitude {
                    var bestIdx = idx
                    var bestMidY = CGFloat.greatestFiniteMagnitude
                    for i in candidates {
                        let f = frames[i]
                        if abs(f.minX - leftmostX) < 1 && f.midY > current.midY && f.midY < bestMidY {
                            bestMidY = f.midY
                            bestIdx = i
                        }
                    }
                    target = bestIdx
                }

            case .left:
                var nearestColX = -CGFloat.greatestFiniteMagnitude
                var rightmostX = -CGFloat.greatestFiniteMagnitude
                for i in candidates {
                    let f = frames[i]
                    if f.minX > rightmostX { rightmostX = f.minX }
                    if f.minX < current.minX - 1 && f.minX > nearestColX { nearestColX = f.minX }
                }
                if nearestColX > -CGFloat.greatestFiniteMagnitude {
                    var bestIdx = idx
                    var bestDist = CGFloat.greatestFiniteMagnitude
                    for i in candidates {
                        let f = frames[i]
                        if abs(f.minX - nearestColX) < 1 {
                            let d = abs(f.midY - current.midY)
                            if d < bestDist { bestDist = d; bestIdx = i }
                        }
                    }
                    target = bestIdx
                } else if rightmostX > -CGFloat.greatestFiniteMagnitude {
                    var bestIdx = idx
                    var bestMidY = -CGFloat.greatestFiniteMagnitude
                    for i in candidates {
                        let f = frames[i]
                        if abs(f.minX - rightmostX) < 1 && f.midY < current.midY && f.midY > bestMidY {
                            bestMidY = f.midY
                            bestIdx = i
                        }
                    }
                    target = bestIdx
                }
            }
            if target != idx { break }
        }

        commit(target)
    }

    func stepLightbox(by offset: Int) {
        endHeroZoomNow()
        let list = filteredAssets
        guard let currentID = lightboxAssetID else { return }
        let currentIdx: Int?
        if let cached = drag.cachedLayout,
           cached.key.listVersion == listVersion,
           let fastIdx = cached.indexByID[currentID],
           list.indices.contains(fastIdx),
           list[fastIdx].id == currentID {
            currentIdx = fastIdx
        } else if let inputs = drag.cachedInputs,
                  inputs.listVersion == listVersion,
                  let fastIdx = inputs.indexByID[currentID],
                  list.indices.contains(fastIdx),
                  list[fastIdx].id == currentID {
            currentIdx = fastIdx
        } else {
            currentIdx = list.firstIndex(where: { $0.id == currentID })
        }
        if let idx = currentIdx {
            let next = idx + offset
            guard list.indices.contains(next) else { return }
            lightboxStepDirection = offset > 0 ? 1 : (offset < 0 ? -1 : 0)
            lightboxAssetID = list[next].id
            selectedAssetID = list[next].id
        } else if let fallback = offset >= 0 ? list.first : list.last {
            // Viewed asset was filtered out (e.g., unfavorited inside Favorites): step cleanly to the next available item.
            lightboxStepDirection = 0
            lightboxAssetID = fallback.id
            selectedAssetID = fallback.id
        } else {
            lightboxStepDirection = 0
            lightboxAssetID = nil
        }
    }
}
