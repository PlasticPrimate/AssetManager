import AppKit
import Foundation
import SwiftUI

extension LibraryStore {
    // MARK: - Devices & Collapsible Folder Tree

    func effectiveDeviceID(for root: StorageRoot) -> String {
        if let id = root.deviceID, !id.isEmpty {
            return id
        }
        return StorageDeviceResolver.resolve(path: root.path, fallbackKind: root.kind).id
    }

    func displayName(for root: StorageRoot) -> String {
        if root.kind == .local && root.name == "Pictures (Local)" {
            return "Pictures"
        }
        return root.name
    }

    func defaultDeviceName(for deviceID: String, roots deviceRoots: [StorageRoot], kind: StorageKind) -> String {
        if deviceID == StorageDeviceResolver.localDeviceID || kind == .local {
            return StorageDeviceResolver.localComputerName()
        }
        if let stored = deviceRoots.compactMap(\.deviceName).first(where: { !$0.isEmpty }) {
            return stored
        }
        if let first = deviceRoots.first {
            return StorageDeviceResolver.resolve(path: first.path, fallbackKind: first.kind).name
        }
        return "Device"
    }

    func deviceDisplayName(for deviceID: String, roots deviceRoots: [StorageRoot], kind: StorageKind) -> String {
        if let custom = customDeviceNames[deviceID], !custom.isEmpty {
            return custom
        }
        return defaultDeviceName(for: deviceID, roots: deviceRoots, kind: kind)
    }

    func hasCustomDeviceName(_ deviceID: String) -> Bool {
        if let custom = customDeviceNames[deviceID], !custom.isEmpty {
            return true
        }
        return false
    }

    func renameDevice(_ device: StorageDevice, to rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultName = defaultDeviceName(for: device.id, roots: device.roots, kind: device.kind)
        if trimmed.isEmpty || trimmed == defaultName {
            customDeviceNames.removeValue(forKey: device.id)
            persistDeviceNames()
            showToast("Reset device name to \(defaultName)", icon: "arrow.uturn.backward")
        } else {
            customDeviceNames[device.id] = trimmed
            persistDeviceNames()
            showToast("Renamed device to \(trimmed)", icon: "pencil")
        }
    }

    func deviceSortRank(_ kind: StorageKind) -> Int {
        switch kind {
        case .smb: return 0
        case .local: return 1
        case .external: return 2
        }
    }

    func isRootAccessible(_ root: StorageRoot) -> Bool {
        rootReachability[root.id] ?? true
    }

    var devices: [StorageDevice] {
        _ = (roots, customDeviceNames, rootReachability)
        if cachedDevicesVersion == devicesVersion { return cachedDevices }
        var grouped: [String: [StorageRoot]] = [:]
        for root in roots {
            grouped[effectiveDeviceID(for: root), default: []].append(root)
        }
        let list: [StorageDevice] = grouped.map { devID, deviceRoots in
            let sortedRoots = deviceRoots.sorted {
                displayName(for: $0).localizedStandardCompare(displayName(for: $1)) == .orderedAscending
            }
            let kind: StorageKind
            if devID == StorageDeviceResolver.localDeviceID {
                kind = .local
            } else if deviceRoots.contains(where: { $0.kind == .smb }) {
                kind = .smb
            } else if deviceRoots.contains(where: { $0.kind == .external }) {
                kind = .external
            } else {
                kind = deviceRoots.first?.kind ?? .local
            }
            let name = deviceDisplayName(for: devID, roots: sortedRoots, kind: kind)
            let allOnline = sortedRoots.allSatisfy { isRootAccessible($0) }
            return StorageDevice(
                id: devID,
                name: name,
                kind: kind,
                roots: sortedRoots,
                allOnline: allOnline
            )
        }
        let sorted = list.sorted { a, b in
            let ra = deviceSortRank(a.kind)
            let rb = deviceSortRank(b.kind)
            if ra != rb { return ra < rb }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        cachedDevices = sorted
        cachedDevicesVersion = devicesVersion
        return sorted
    }

    func roots(forDevice deviceID: String) -> [StorageRoot] {
        roots.filter { effectiveDeviceID(for: $0) == deviceID }
    }

    func device(for root: StorageRoot) -> StorageDevice? {
        let id = effectiveDeviceID(for: root)
        return devices.first(where: { $0.id == id })
    }

    func assetCount(forDevice deviceID: String) -> Int {
        rebuildLookupsIfNeeded()
        return roots.reduce(0) { sum, root in
            effectiveDeviceID(for: root) == deviceID ? sum + (cachedCountByRoot[root.id] ?? 0) : sum
        }
    }

    func assetCount(forFolder url: URL, fallback: Int = 0) -> Int {
        rebuildLookupsIfNeeded()
        let key = StorageDeviceResolver.normalizePath(url.path)
        return cachedCountByFolder[key] ?? fallback
    }

    func isDeviceExpanded(_ deviceID: String) -> Bool {
        !collapsedDeviceIDs.contains(deviceID)
    }

    func toggleDeviceExpanded(_ deviceID: String) {
        if collapsedDeviceIDs.contains(deviceID) {
            collapsedDeviceIDs.remove(deviceID)
        } else {
            collapsedDeviceIDs.insert(deviceID)
        }
        persistSidebarExpansion()
    }

    func isFolderExpanded(_ path: String) -> Bool {
        expandedFolderPaths.contains(StorageDeviceResolver.normalizePath(path))
    }

    func toggleFolderExpanded(_ path: String) {
        let key = StorageDeviceResolver.normalizePath(path)
        if expandedFolderPaths.contains(key) {
            expandedFolderPaths.remove(key)
        } else {
            expandedFolderPaths.insert(key)
        }
        persistSidebarExpansion()
    }

    func persistDeviceNames() {
        persistUIState()
    }

    func persistSidebarExpansion() {
        persistUIState()
    }

    func persistUIState() {
        core.defaultSortOrder = sortOrder
        core.defaultSidebarWidth = sidebarWidth
        core.defaultInspectorWidth = inspectorWidth
        catalog.saveUIState(PersistedUIState(
            sortOrder: sortOrder.rawValue,
            sidebarWidth: Double(sidebarWidth),
            inspectorWidth: Double(inspectorWidth),
            customDeviceNames: customDeviceNames,
            collapsedDeviceIDs: Array(collapsedDeviceIDs),
            expandedFolderPaths: Array(expandedFolderPaths),
            expandedLibraryFolderIDs: expandedLibraryFolderIDs.map(\.uuidString),
            isSidebarLibraryExpanded: isSidebarLibraryExpanded,
            isSidebarSourcesExpanded: isSidebarSourcesExpanded
        ))
    }

    func applyResolvedDevices(_ resolvedByRootID: [UUID: ResolvedStorageDevice]) {
        guard !resolvedByRootID.isEmpty else { return }
        var changed = false
        var migratedIDs: [String: String] = [:]

        for idx in roots.indices {
            let root = roots[idx]
            guard let resolved = resolvedByRootID[root.id] else { continue }
            let previousID = root.deviceID
            if root.deviceID != resolved.id || root.deviceName != resolved.name || root.kind != resolved.kind || (resolved.volumeUUID != nil && root.volumeUUID != resolved.volumeUUID) {
                if let previousID, previousID.hasPrefix("smb-vol:"), resolved.id.hasPrefix("smb:") {
                    migratedIDs[previousID] = resolved.id
                }
                roots[idx].deviceID = resolved.id
                roots[idx].deviceName = resolved.name
                roots[idx].kind = resolved.kind
                if let volUUID = resolved.volumeUUID {
                    roots[idx].volumeUUID = volUUID
                }
                changed = true
            }
        }

        if !migratedIDs.isEmpty {
            var expansionChanged = false
            var namesChanged = false
            for (oldID, newID) in migratedIDs {
                core.forEachSession { session in
                    if case .device(let currentID) = session.selection, currentID == oldID {
                        session.selection = .device(newID)
                    }
                }
                if collapsedDeviceIDs.remove(oldID) != nil {
                    collapsedDeviceIDs.insert(newID)
                    expansionChanged = true
                }
                if let customName = customDeviceNames.removeValue(forKey: oldID) {
                    if customDeviceNames[newID] == nil {
                        customDeviceNames[newID] = customName
                    }
                    namesChanged = true
                }
            }
            if expansionChanged { persistSidebarExpansion() }
            if namesChanged { persistDeviceNames() }
        }

        if changed {
            invalidateFilteredData()
            persistRoots()
        }
    }

    func displayName(for item: AssetItem) -> String {
        customNamesByPath[item.id] ?? item.filename
    }

    func isVirtualName(for item: AssetItem) -> Bool {
        customNamesByPath[item.id] != nil
    }

    /// Returns true if two asset lists differ in count or in any asset's `id` order,
    /// short-circuiting on the first mismatch without allocating temporary `[String]` arrays.
    nonisolated static func assetOrderChanged(from before: [AssetItem], to after: [AssetItem]) -> Bool {
        guard before.count == after.count else { return true }
        for idx in before.indices {
            if before[idx].id != after[idx].id { return true }
        }
        return false
    }

    /// Sort menu click. Choosing the active Alphabetical or Date option again flips its direction.
    func chooseSort(_ kind: SortKind) {
        // Replay the grid's fade-in only if the order on screen actually changed (not when clicking the
        // active Custom option, or switching to Custom for the first time, which keeps the current order).
        let before = filteredAssets
        defer {
            if Self.assetOrderChanged(from: before, to: filteredAssets) {
                gridRevealToken += 1
            }
        }
        switch kind {
        case .alphabetical:
            if sortOrder.kind == .alphabetical {
                sortOrder = sortOrder == .nameAsc ? .nameDesc : .nameAsc
                return
            }
            sortOrder = .nameAsc
        case .date:
            if sortOrder.kind == .date {
                sortOrder = sortOrder == .dateNewest ? .dateOldest : .dateNewest
                return
            }
            sortOrder = .dateNewest
        case .color:
            if sortOrder.kind == .color {
                sortOrder = sortOrder == .colorAsc ? .colorDesc : .colorAsc
                return
            }
            sortOrder = .colorAsc
            warmColorSortKeys()
        case .fileSize:
            if sortOrder.kind == .fileSize {
                sortOrder = sortOrder == .sizeLargest ? .sizeSmallest : .sizeLargest
                return
            }
            sortOrder = .sizeLargest
        case .custom:
            if sortOrder == .custom { return }
            // Never arranged here: start from the full view's current order, so nothing jumps and
            // hidden search results aren't dropped.
            if (customOrderByView[currentViewKey] ?? []).isEmpty {
                let isFilteredBySearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let fullView = isFilteredBySearch
                    ? filterAndSort(allAssets, ignoreSearch: true)
                    : before
                customOrderByView[currentViewKey] = fullView.map(\.id)
                persistCustomOrder()
                markBoardChanged([.order])
            }
            sortOrder = .custom
        }
    }

    /// Saves a new order for the pictures on screen (from a drag). Pictures saved in this view's order
    /// but not on screen (e.g. filtered out by Search) keep their slots; on-screen ones take the new sequence.
    func applyOrder(_ newVisibleOrder: [String], columns: [String: Int]? = nil, columnCount: Int = 0) {
        let key = currentViewKey
        guard !newVisibleOrder.isEmpty else { return }
        let isFilteredBySearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let fullViewIDs = isFilteredBySearch
            ? filterAndSort(allAssets, ignoreSearch: true).map(\.id)
            : filteredAssets.map(\.id)

        if sortOrder != .custom {
            // Preserve any existing custom order when dragging during a search; otherwise seed from
            // the full view's current order so items outside the search filter aren't wiped out.
            if !isFilteredBySearch || (customOrderByView[key] ?? []).isEmpty {
                customOrderByView[key] = fullViewIDs
            }
            sortOrder = .custom
        }

        // Deduplicate order so a duplicate ID can never shift the visible slot iterator.
        let existingOrder = customOrderByView[key] ?? fullViewIDs
        var seen = Set<String>()
        seen.reserveCapacity(max(existingOrder.count, fullViewIDs.count))
        var order = existingOrder.filter { seen.insert($0).inserted }
        let missing = fullViewIDs.filter { !seen.contains($0) }
        if !missing.isEmpty { order = missing + order }

        let visible = Set(newVisibleOrder)
        var next = newVisibleOrder.makeIterator()
        order = order.map { visible.contains($0) ? (next.next() ?? $0) : $0 }
        customOrderByView[key] = order
        persistCustomOrder()
        if let columns {
            let memKey = "\(key)|\(columnCount)"
            if isFilteredBySearch, var existingCols = columnMemory[memKey] {
                for (id, col) in columns { existingCols[id] = col }
                columnMemory[memKey] = existingCols
            } else {
                columnMemory[memKey] = columns
            }
            persistColumnMemory()
        }
        markBoardChanged(columns == nil ? [.order] : [.order, .columns])
    }
}
