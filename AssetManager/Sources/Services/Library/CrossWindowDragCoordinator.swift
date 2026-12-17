import AppKit
import Foundation
import Observation
import SwiftUI

/// Immutable snapshot of an in-progress in-app asset drag captured once at pickup.
@MainActor
final class ActiveAssetDragPayload {
    let dragSessionID: UUID
    let orderedAssetIDs: [String]
    let leadAssetID: String
    let sourceSessionID: UUID
    let sourceSelection: SidebarSelection
    let sourceViewKey: String
    weak var sourceDragController: GridDragController?
    weak var sourceSession: LibraryStore?

    var count: Int { orderedAssetIDs.count }

    init(
        dragSessionID: UUID = UUID(),
        orderedAssetIDs: [String],
        leadAssetID: String,
        sourceSessionID: UUID,
        sourceSelection: SidebarSelection,
        sourceViewKey: String,
        sourceDragController: GridDragController?,
        sourceSession: LibraryStore?
    ) {
        self.dragSessionID = dragSessionID
        self.orderedAssetIDs = orderedAssetIDs
        self.leadAssetID = leadAssetID
        self.sourceSessionID = sourceSessionID
        self.sourceSelection = sourceSelection
        self.sourceViewKey = sourceViewKey
        self.sourceDragController = sourceDragController
        self.sourceSession = sourceSession
    }
}

/// Every internal destination that can be evaluated during a drag.
enum CrossWindowDropDestination: Equatable {
    case libraryFolder(id: UUID, name: String)
    case favorites(title: String)
    case trash
    case gridCanvas(targetSessionID: UUID, targetSelection: SidebarSelection, targetSearchActive: Bool)
    case sourceFolder(url: URL, rootID: UUID, name: String)
}

/// Centralized resolution result driving SwiftUI `DropProposal`, destination pill text, and drop execution.
struct ResolvedDropAction: Equatable {
    enum Kind: Equatable {
        case addToLibraryFolder(folderID: UUID, folderName: String, newCount: Int)
        case addToFavorites(title: String, newCount: Int)
        case moveToTrash(newCount: Int)
        case reorderSourceGrid
        case forbidden(reason: String?)
    }

    let kind: Kind
    let dropOperation: DropOperation
    let pillLabel: String?
    let pillIcon: String?

    var isAllowed: Bool {
        if case .forbidden = kind { return false }
        return true
    }

    static func forbidden(_ reason: String? = nil) -> ResolvedDropAction {
        ResolvedDropAction(kind: .forbidden(reason: reason), dropOperation: .forbidden, pillLabel: nil, pillIcon: nil)
    }
}

/// Single app-wide coordinator (owned by `LibraryCore`) managing active in-app asset drags across
/// folders and windows. Validates all internal drops against live catalog state, clears source
/// reorder indicators & edge scrolling when hovering another window, and guarantees each drag
/// finishes exactly once.
@MainActor
@Observable
final class ActiveDragCoordinator {
    private(set) var activeDrag: ActiveAssetDragPayload?
    /// Set when the pointer hovers a drop target in a window other than the source window.
    private(set) var hoveredExternalWindowID: UUID?

    @discardableResult
    func beginDrag(
        orderedAssetIDs: [String],
        leadAssetID: String,
        sourceSession: LibraryStore
    ) -> ActiveAssetDragPayload {
        // End any stale drag payload cleanly before starting a new one.
        if activeDrag != nil {
            finishDrag(accepted: false)
        }
        let ids = orderedAssetIDs.isEmpty ? [leadAssetID] : orderedAssetIDs
        let payload = ActiveAssetDragPayload(
            orderedAssetIDs: ids,
            leadAssetID: leadAssetID,
            sourceSessionID: sourceSession.sessionID,
            sourceSelection: sourceSession.selection,
            sourceViewKey: sourceSession.currentViewKey,
            sourceDragController: sourceSession.drag,
            sourceSession: sourceSession
        )
        activeDrag = payload
        hoveredExternalWindowID = nil
        return payload
    }

    func noteHoveredWindow(_ targetSessionID: UUID) {
        guard let payload = activeDrag else { return }
        if targetSessionID != payload.sourceSessionID {
            if hoveredExternalWindowID != targetSessionID {
                hoveredExternalWindowID = targetSessionID
            }
            payload.sourceDragController?.clearTarget()
            payload.sourceDragController?.stopEdgeScrolling()
        } else {
            if hoveredExternalWindowID != nil {
                hoveredExternalWindowID = nil
            }
            payload.sourceDragController?.resumeEdgeScrollingIfNeeded()
        }
    }

    func clearHoveredWindow(_ targetSessionID: UUID) {
        if hoveredExternalWindowID == targetSessionID {
            hoveredExternalWindowID = nil
        }
    }

    /// Evaluates the exact action for dropping the active drag onto `destination` in `targetLibrary`.
    func resolve(destination: CrossWindowDropDestination, in targetLibrary: LibraryStore) -> ResolvedDropAction {
        guard let payload = activeDrag else { return .forbidden() }
        targetLibrary.rebuildLookupsIfNeeded()

        let liveIDs = payload.orderedAssetIDs.filter { targetLibrary.cachedByID[$0] != nil }
        guard !liveIDs.isEmpty else { return .forbidden() }

        let activeNonTrashedIDs = liveIDs.filter { !targetLibrary.trashedPaths.contains($0) }

        switch destination {
        case .gridCanvas(let targetSessionID, let targetSelection, let targetSearchActive):
            if targetSessionID == payload.sourceSessionID {
                if payload.count == 1 {
                    return ResolvedDropAction(
                        kind: .reorderSourceGrid,
                        dropOperation: .move,
                        pillLabel: nil,
                        pillIcon: nil
                    )
                }
                return .forbidden()
            }
            // Cross-window grid drop: treat the destination window's active view as a drop target.
            guard !targetSearchActive else { return .forbidden() }
            switch targetSelection {
            case .libraryFolder(let folderID):
                guard let folder = targetLibrary.libraryFolder(withID: folderID) else { return .forbidden() }
                return resolveLibraryFolderDrop(
                    folderID: folderID,
                    folderName: folder.name,
                    activeNonTrashedIDs: activeNonTrashedIDs,
                    in: targetLibrary
                )
            case .favorites:
                return resolveFavoritesDrop(
                    title: targetLibrary.builtInTitle(for: .favorites),
                    activeNonTrashedIDs: activeNonTrashedIDs,
                    in: targetLibrary
                )
            case .trash:
                return resolveTrashDrop(
                    sourceSelection: payload.sourceSelection,
                    activeNonTrashedIDs: activeNonTrashedIDs
                )
            case .allAssets, .recent, .device, .downloads, .settings, .root, .folder:
                return .forbidden()
            }

        case .libraryFolder(let folderID, let name):
            return resolveLibraryFolderDrop(
                folderID: folderID,
                folderName: name,
                activeNonTrashedIDs: activeNonTrashedIDs,
                in: targetLibrary
            )

        case .favorites(let title):
            return resolveFavoritesDrop(
                title: title,
                activeNonTrashedIDs: activeNonTrashedIDs,
                in: targetLibrary
            )

        case .trash:
            return resolveTrashDrop(
                sourceSelection: payload.sourceSelection,
                activeNonTrashedIDs: activeNonTrashedIDs
            )

        case .sourceFolder:
            // Physical disk/NAS file moves and copies are gated behind Phase 2 owner approval.
            return .forbidden()
        }
    }

    private func resolveLibraryFolderDrop(
        folderID: UUID,
        folderName: String,
        activeNonTrashedIDs: [String],
        in targetLibrary: LibraryStore
    ) -> ResolvedDropAction {
        guard !activeNonTrashedIDs.isEmpty,
              let folder = targetLibrary.libraryFolder(withID: folderID) else {
            return .forbidden()
        }
        let existing = Set(folder.assetPaths)
        let newCount = activeNonTrashedIDs.reduce(0) { $0 + (existing.contains($1) ? 0 : 1) }
        let label: String
        if newCount == 0 {
            label = "Already in \(folderName)"
        } else if newCount == 1 {
            label = "Add to \(folderName)"
        } else {
            label = "Add \(newCount) to \(folderName)"
        }
        return ResolvedDropAction(
            kind: .addToLibraryFolder(folderID: folderID, folderName: folderName, newCount: newCount),
            dropOperation: .copy,
            pillLabel: label,
            pillIcon: newCount == 0 ? "checkmark.circle" : "folder.badge.plus"
        )
    }

    private func resolveFavoritesDrop(
        title: String,
        activeNonTrashedIDs: [String],
        in targetLibrary: LibraryStore
    ) -> ResolvedDropAction {
        guard !activeNonTrashedIDs.isEmpty else { return .forbidden() }
        let newCount = activeNonTrashedIDs.reduce(0) { $0 + (targetLibrary.favoritePaths.contains($1) ? 0 : 1) }
        let label: String
        if newCount == 0 {
            label = "Already in \(title)"
        } else if newCount == 1 {
            label = "Add to \(title)"
        } else {
            label = "Add \(newCount) to \(title)"
        }
        return ResolvedDropAction(
            kind: .addToFavorites(title: title, newCount: newCount),
            dropOperation: .copy,
            pillLabel: label,
            pillIcon: "star.fill"
        )
    }

    private func resolveTrashDrop(
        sourceSelection: SidebarSelection,
        activeNonTrashedIDs: [String]
    ) -> ResolvedDropAction {
        guard sourceSelection != .trash, !activeNonTrashedIDs.isEmpty else { return .forbidden() }
        let count = activeNonTrashedIDs.count
        let label = count == 1 ? "Move to Trash" : "Move \(count) to Trash"
        return ResolvedDropAction(
            kind: .moveToTrash(newCount: count),
            dropOperation: .move,
            pillLabel: label,
            pillIcon: "trash"
        )
    }

    /// Executes an accepted internal drop and completes the drag session exactly once.
    @discardableResult
    func performDrop(destination: CrossWindowDropDestination, in targetLibrary: LibraryStore) -> Bool {
        let action = resolve(destination: destination, in: targetLibrary)
        guard action.isAllowed, let payload = activeDrag else { return false }

        targetLibrary.rebuildLookupsIfNeeded()
        let liveIDs = payload.orderedAssetIDs.filter {
            targetLibrary.cachedByID[$0] != nil && !targetLibrary.trashedPaths.contains($0)
        }
        guard !liveIDs.isEmpty else {
            finishDrag(accepted: false)
            return false
        }

        // Complete the drag exactly once BEFORE mutating state so source tiles restore immediately.
        finishDrag(accepted: true)

        switch action.kind {
        case .addToLibraryFolder(let folderID, _, let newCount):
            targetLibrary.addAssets(liveIDs, toLibraryFolder: folderID)
            if newCount > 0 {
                targetLibrary.noteDropArrival()
            }
            return true
        case .addToFavorites(_, let newCount):
            targetLibrary.addFavoritesByPaths(liveIDs)
            if newCount > 0 {
                targetLibrary.noteDropArrival()
            }
            return true
        case .moveToTrash:
            targetLibrary.moveToTrash(assetIDs: liveIDs)
            targetLibrary.noteDropArrival()
            return true
        case .reorderSourceGrid, .forbidden:
            return false
        }
    }

    /// Idempotent single-shot finish for cancellation, acceptance, window close, or app resign.
    func finishDrag(accepted: Bool) {
        guard let payload = activeDrag else {
            hoveredExternalWindowID = nil
            return
        }
        activeDrag = nil
        hoveredExternalWindowID = nil
        if accepted {
            payload.sourceDragController?.completeSidebarDrop()
        }
    }
}
