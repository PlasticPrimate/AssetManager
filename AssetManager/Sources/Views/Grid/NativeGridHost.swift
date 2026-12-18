import AppKit
import SwiftUI

/// Feature toggle for the native recycled GPU `NSScrollView` + ASTC `IOSurface` grid.
/// Default ON so the owner gets the Apple Photos–style grid immediately; flipping
/// `defaults write com.atelier.AssetManager AssetManager.useNativeGrid.v1 -bool false`
/// reverts cleanly to the legacy SwiftUI `GridScroller` for A/B comparison.
enum NativeGridFeature {
    static let defaultsKey = "AssetManager.useNativeGrid.v1"

    nonisolated static var isEnabled: Bool {
        if UserDefaults.standard.object(forKey: defaultsKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: defaultsKey)
    }
}

/// SwiftUI `NSViewRepresentable` wrapper around `NativeGridContainerNSView` with exact state observation
/// parity to `GridScroller` (reads only low-frequency structural/selection tokens, never per-pixel hover/scroll).
struct NativeGridScroller: NSViewRepresentable {
    let library: LibraryStore
    let columns: Int
    @Binding var crossWindowDropAction: ResolvedDropAction?

    func makeNSView(context: Context) -> NativeGridContainerNSView {
        let view = NativeGridContainerNSView()
        view.onCrossWindowDropAction = { action in
            if crossWindowDropAction != action {
                crossWindowDropAction = action
            }
        }
        view.syncFromSwiftUI(library: library, columns: columns)
        return view
    }

    func updateNSView(_ nsView: NativeGridContainerNSView, context: Context) {
        // Subscribe explicitly to low-frequency layout/selection/visibility tokens so SwiftUI calls
        // `updateNSView` whenever items, mode, selection, drag-hidden set, or folder changes — while
        // never subscribing to per-pixel scroll or hover state.
        let _ = library.listVersion
        let _ = library.viewMode
        let _ = library.selectedAssetIDs
        let _ = library.currentViewKey
        let _ = library.gridRevealToken
        let _ = library.keyboardNavTrigger
        let _ = library.lightboxAssetID
        let _ = library.mosaicRolesVersion
        let _ = library.columnMemoryVersion
        let _ = library.isWindowLiveResizing
        let _ = library.drag.hiddenIDs
        let _ = library.drag.glideHidden
        let _ = library.drag.draggingID
        let _ = library.drag.sourceFrame
        let _ = library.drag.companionSourceFrames.count
        let _ = library.drag.liftedCompanions.count

        nsView.onCrossWindowDropAction = { action in
            if crossWindowDropAction != action {
                crossWindowDropAction = action
            }
        }
        nsView.syncFromSwiftUI(library: library, columns: columns)
    }

    static func dismantleNSView(_ nsView: NativeGridContainerNSView, coordinator: ()) {
        nsView.teardown()
    }
}
