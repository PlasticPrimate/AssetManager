import AppKit
import SwiftUI

/// Single AppKit interaction view covering the whole grid (replaces 150–250 per-card NSViews,
/// tracking areas, and context menus with ONE NSView hit-testing against the cached layout frames).
struct GridInteractionOverlay: NSViewRepresentable {
    let library: LibraryStore
    var contentInset: CGSize = .zero

    func makeNSView(context: Context) -> GridInteractionNSView {
        let view = GridInteractionNSView()
        view.library = library
        view.contentInset = contentInset
        library.registerGridFrameProvider(view)
        return view
    }

    func updateNSView(_ nsView: GridInteractionNSView, context: Context) {
        nsView.library = library
        nsView.contentInset = contentInset
        library.registerGridFrameProvider(nsView)
    }

    static func dismantleNSView(_ nsView: GridInteractionNSView, coordinator: ()) {
        nsView.teardown()
    }

    final class GridInteractionNSView: NSView, NSDraggingSource, GridCardFrameProviding {
        var library: LibraryStore?
        var contentInset: CGSize = .zero

        private var trackingArea: NSTrackingArea?
        private var pressedCard: (item: AssetItem, frame: CGRect)?
        private var deferredCollapseToCardID: String?
        private var mouseDownPoint: NSPoint?
        private var startScreenPoint: NSPoint = .zero
        private var didStartDrag = false
        private var showingExternalPreview = false
        private var compactSnapshot: NSImage?
        private var compactSize: NSSize = NSSize(width: 112, height: 112)
        private var compactCanvasSize: NSSize = NSSize(width: 112, height: 112)
        private var liveWidthCache: (width: CGFloat, listVersion: Int, mode: GridViewMode, cols: Int, colMemVer: Int, rolesVer: Int, frames: [CGRect])?

        // Marquee (rubber-band) selection rendered directly on a GPU CALayer (zero SwiftUI rebuilds per pixel).
        private let marqueeLayer: CALayer = {
            let layer = CALayer()
            layer.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            layer.borderColor = NSColor.white.withAlphaComponent(0.48).cgColor
            layer.borderWidth = 1.0
            layer.cornerRadius = 3
            layer.isHidden = true
            layer.zPosition = 500
            layer.actions = [
                "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                "hidden": NSNull(), "opacity": NSNull()
            ]
            return layer
        }()
        private var marqueeStartPoint: CGPoint?
        private var marqueeBaseSelection: Set<String> = []
        private var marqueeMode: MarqueeSelectionMode = .replace
        private var marqueeActive = false
        private nonisolated(unsafe) var marqueeScrollTimer: Timer?
        private var marqueeLastWindowPoint: NSPoint = .zero

        deinit {
            stopMarqueeAutoScroll()
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil {
                teardown()
            }
        }

        func teardown() {
            finishMarquee()
            liveWidthCache = nil
        }

        private func ensureMarqueeLayer() {
            if !wantsLayer { wantsLayer = true }
            if marqueeLayer.superlayer !== layer {
                layer?.addSublayer(marqueeLayer)
            }
        }

        private func updateMarquee(to localPoint: CGPoint) {
            guard let library, let start = marqueeStartPoint else { return }
            let clamped = CGPoint(
                x: min(max(0, localPoint.x), bounds.width),
                y: min(max(0, localPoint.y), bounds.height)
            )
            let rect = CGRect(
                x: min(start.x, clamped.x),
                y: min(start.y, clamped.y),
                width: abs(clamped.x - start.x),
                height: abs(clamped.y - start.y)
            )
            ensureMarqueeLayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            marqueeLayer.isHidden = false
            marqueeLayer.frame = rect
            CATransaction.commit()

            let items = library.filteredAssets
            let frames = currentFrames()
            let count = min(items.count, frames.count)
            guard count > 0 else { return }
            let mode = library.viewMode
            let cols = library.renderedGridColumns
            let cached = library.drag.cachedLayout
            let masonryPlan: AssetGalleryLayout.MasonryResizePlan? = (mode == .masonry
                && cached?.key.listVersion == library.listVersion
                && cached?.key.mode == .masonry
                && cached?.key.columns == cols
                && cached?.key.columnMemoryVersion == library.columnMemoryVersion)
                ? cached?.masonryPlan
                : nil
            let cardRect = rect.offsetBy(dx: -contentInset.width, dy: -contentInset.height)
            let candidates = AssetGalleryLayout.indicesInBand(
                frames: frames,
                mode: mode,
                columns: cols,
                spacing: 14,
                masonryPlan: masonryPlan,
                low: cardRect.minY,
                high: cardRect.maxY
            )
            var intersected = Set<String>()
            intersected.reserveCapacity(candidates.count)
            var leadID: String?
            for i in candidates where i < count {
                if frames[i].intersects(cardRect) {
                    let id = items[i].id
                    intersected.insert(id)
                    leadID = id
                }
            }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                library.applyMarqueeSelection(
                    intersectedIDs: intersected,
                    baseIDs: marqueeBaseSelection,
                    mode: marqueeMode,
                    leadID: leadID
                )
            }
        }

        private func startMarqueeAutoScrollIfNeeded() {
            guard marqueeScrollTimer == nil else { return }
            marqueeScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickMarqueeAutoScroll()
                }
            }
        }

        nonisolated private func stopMarqueeAutoScroll() {
            marqueeScrollTimer?.invalidate()
            marqueeScrollTimer = nil
        }

        private func tickMarqueeAutoScroll() {
            guard marqueeActive, let library, let window, NSApp.isActive else {
                finishMarquee()
                return
            }
            let vp = library.drag.gridViewport
            guard vp.height > 80 else { return }
            let winH = window.contentView?.bounds.height ?? window.frame.height
            let globalY = winH - marqueeLastWindowPoint.y
            let zone: CGFloat = 52
            var delta: CGFloat = 0
            if globalY < vp.minY + zone {
                let ratio = min(1, max(0, (vp.minY + zone - globalY) / zone))
                delta = -(6 + 18 * ratio * ratio)
            } else if globalY > vp.maxY - zone {
                let ratio = min(1, max(0, (globalY - (vp.maxY - zone)) / zone))
                delta = 6 + 18 * ratio * ratio
            }
            guard abs(delta) > 0.1 else { return }
            let targetY = min(max(0, library.drag.scrollOffsetY + delta), library.drag.maxScrollOffsetY)
            if abs(targetY - library.drag.scrollOffsetY) > 0.25 {
                library.drag.scrollToY?(targetY)
                let pt = convert(marqueeLastWindowPoint, from: nil)
                updateMarquee(to: pt)
            }
        }

        private func finishMarquee() {
            stopMarqueeAutoScroll()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            marqueeLayer.isHidden = true
            marqueeLayer.frame = .zero
            CATransaction.commit()
            marqueeStartPoint = nil
            marqueeBaseSelection = []
            marqueeActive = false
        }

        /// Inside the window the system drag image is invisible: the app draws the lifted tile itself.
        private static let clearImage = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }

        // `nonisolated` is required under Swift 6: when dragging many items, AppKit's
        // `beginDraggingSession(with:event:source:)` converts draggingFrames concurrently via
        // `dispatch_apply` on background worker threads, which calls `-[NSView isFlipped]` off-main.
        nonisolated override var isFlipped: Bool { true }
        nonisolated override var mouseDownCanMoveWindow: Bool { false }

        override func hitTest(_ point: NSPoint) -> NSView? {
            if library?.isGridInteractionBlocked == true { return nil }
            return super.hitTest(point)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard trackingArea == nil else { return }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        /// Returns current card frames in this view's flipped coordinate space (O(1) reuse when settled).
        private func currentFrames() -> [CGRect] {
            guard let library else { return [] }
            let items = library.filteredAssets
            guard !items.isEmpty else { return [] }
            let innerW = bounds.width - contentInset.width * 2
            let w = innerW > 10 ? innerW : library.gridLayoutWidth
            let mode = library.viewMode
            let cols = library.renderedGridColumns
            let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0
            let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
            if let cached = library.drag.cachedLayout,
               cached.key.listVersion == library.listVersion,
               cached.key.mode == mode,
               cached.key.columns == cols,
               cached.key.columnMemoryVersion == colMemVer,
               cached.key.mosaicRolesVersion == rolesVer,
               abs(cached.key.width - w) < 0.5,
               cached.result.frames.count == items.count {
                return cached.result.frames
            }
            if let live = liveWidthCache,
               abs(live.width - w) < 0.5,
               live.listVersion == library.listVersion,
               live.mode == mode,
               live.cols == cols,
               live.colMemVer == colMemVer,
               live.rolesVer == rolesVer,
               live.frames.count == items.count {
                return live.frames
            }
            if let shared = library.drag.liveResizeBox.lookup(
                listVersion: library.listVersion, mode: mode, columns: cols,
                columnMemoryVersion: colMemVer, mosaicRolesVersion: rolesVer,
                width: w, count: items.count
            ) {
                liveWidthCache = (w, library.listVersion, mode, cols, colMemVer, rolesVer, shared.frames)
                return shared.frames
            }
            let inputs = library.drag.layoutInputs(for: items, listVersion: library.listVersion)
            let mosaicKey: Int? = mode == .mosaic
                ? GridDragController.mosaicCacheKey(
                    listVersion: library.listVersion, columns: cols, mosaicRolesVersion: library.mosaicRolesVersion
                )
                : nil
            let frames = AssetGalleryLayout.computeFrames(
                containerWidth: w,
                columns: cols,
                spacing: 14,
                mode: mode,
                aspectRatios: inputs.ratios,
                pixelSizes: mode.wholePictures ? inputs.ensuredPixelSizes(for: items) : [],
                sizeSeeds: mode == .mosaic ? inputs.ensuredSeeds(for: items) : [],
                sizeRoles: mode == .mosaic ? library.mosaicRoleOverrides(for: items) : [],
                columnHints: mode == .masonry ? library.columnHints(for: items, columns: cols) : [],
                fastMosaicCacheKey: mosaicKey,
                precomputedTrueRatios: mode.wholePictures ? inputs.ensuredTrueRatios(for: items) : nil,
                count: items.count
            ).frames
            liveWidthCache = (w, library.listVersion, mode, cols, colMemVer, rolesVer, frames)
            return frames
        }

        var gridViewportInWindow: CGRect? {
            guard let vp = library?.drag.gridViewport, vp.width > 50, vp.height > 50 else { return nil }
            return vp
        }

        func cardFrameInGrid(for id: String) -> CGRect? {
            guard let library else { return nil }
            let items = library.filteredAssets
            let idx: Int?
            if let cached = library.drag.cachedLayout, cached.key.listVersion == library.listVersion {
                idx = cached.indexByID[id]
            } else {
                idx = items.firstIndex(where: { $0.id == id })
            }
            guard let idx else { return nil }
            let frames = currentFrames()
            return idx < frames.count ? frames[idx].offsetBy(dx: contentInset.width, dy: contentInset.height) : nil
        }

        private var lastHitIndex: Int?

        private func hitTestCard(at pt: CGPoint) -> (index: Int, item: AssetItem, frame: CGRect, mosaicRole: Int?)? {
            guard let library else { return nil }
            let items = library.filteredAssets
            let frames = currentFrames()
            let count = min(items.count, frames.count)
            guard count > 0 else { return nil }
            let mode = library.viewMode
            let cols = library.renderedGridColumns
            let cached = library.drag.cachedLayout
            let masonryPlan: AssetGalleryLayout.MasonryResizePlan? = (mode == .masonry
                && cached?.key.listVersion == library.listVersion
                && cached?.key.mode == .masonry
                && cached?.key.columns == cols
                && cached?.key.columnMemoryVersion == library.columnMemoryVersion)
                ? cached?.masonryPlan
                : nil
            let cardPt = CGPoint(x: pt.x - contentInset.width, y: pt.y - contentInset.height)
            guard let i = AssetGalleryLayout.hitTestFrame(
                at: cardPt,
                frames: frames,
                mode: mode,
                columns: cols,
                spacing: 14,
                masonryPlan: masonryPlan,
                hintIndex: lastHitIndex
            ), i < count else {
                lastHitIndex = nil
                return nil
            }
            lastHitIndex = i
            let role: Int?
            if mode == .mosaic,
               let cached,
               cached.key.listVersion == library.listVersion,
               cached.key.mode == .mosaic,
               cached.key.mosaicRolesVersion == library.mosaicRolesVersion,
               i < cached.tileRoles.count {
                role = cached.tileRoles[i]
            } else {
                role = nil
            }
            return (i, items[i], frames[i].offsetBy(dx: contentInset.width, dy: contentInset.height), role)
        }

        override func mouseMoved(with event: NSEvent) {
            guard let library else { return }
            if library.isGridInteractionBlocked {
                if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
                if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
                return
            }
            if let frozen = library.hoverFrozenAt {
                if NSEvent.mouseLocation == frozen {
                    if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
                    if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
                    return
                }
                library.hoverFrozenAt = nil
            }
            guard library.drag.draggingID == nil else { return }
            let pt = convert(event.locationInWindow, from: nil)
            if let hit = hitTestCard(at: pt) {
                if library.drag.hoveredID != hit.item.id {
                    library.drag.hoveredID = hit.item.id
                }
                let step: Int? = hit.mosaicRole != nil
                    ? SizeStepMetrics.step(
                        at: CGPoint(x: pt.x - hit.frame.minX, y: pt.y - hit.frame.minY),
                        cardSize: hit.frame.size
                    )
                    : nil
                if library.drag.hoveredStep != step {
                    library.drag.hoveredStep = step
                }
            } else {
                if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
                if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
            }
        }

        override func mouseExited(with event: NSEvent) {
            guard let library else { return }
            if library.drag.hoveredID != nil { library.drag.hoveredID = nil }
            if library.drag.hoveredStep != nil { library.drag.hoveredStep = nil }
        }

        override func mouseDown(with event: NSEvent) {
            guard let library, !library.isGridInteractionBlocked else { return }
            if event.modifierFlags.contains(.control) {
                super.mouseDown(with: event)
                return
            }
            let pt = convert(event.locationInWindow, from: nil)
            guard let hit = hitTestCard(at: pt) else {
                pressedCard = nil
                deferredCollapseToCardID = nil
                mouseDownPoint = nil
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                marqueeStartPoint = pt
                marqueeLastWindowPoint = event.locationInWindow
                marqueeBaseSelection = library.selectedAssetIDs
                if mods.contains(.shift) {
                    marqueeMode = .add
                } else if mods.contains(.command) {
                    marqueeMode = .toggle
                } else {
                    marqueeMode = .replace
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        library.clearSelection()
                    }
                }
                marqueeActive = false
                library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                return
            }

            if let role = hit.mosaicRole, library.drag.draggingID == nil {
                let localInCard = CGPoint(x: pt.x - hit.frame.minX, y: pt.y - hit.frame.minY)
                if let step = SizeStepMetrics.step(at: localInCard, cardSize: hit.frame.size) {
                    let next = role + step
                    if (0...2).contains(next) {
                        library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                        let change = { library.setMosaicRole(hit.item, to: next) }
                        if let follow = library.drag.followPicture {
                            follow(hit.item.id, change)
                        } else {
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) { change() }
                        }
                    }
                    pressedCard = nil
                    deferredCollapseToCardID = nil
                    mouseDownPoint = nil
                    return
                }
            }

            finishMarquee()
            pressedCard = (hit.item, hit.frame)
            mouseDownPoint = event.locationInWindow
            didStartDrag = false
            deferredCollapseToCardID = nil

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                if mods.contains(.shift) {
                    library.selectAssetRange(to: hit.item.id)
                } else if mods.contains(.command) {
                    library.toggleAssetSelection(hit.item.id)
                } else if library.selectedAssetIDs.count > 1 && library.selectedAssetIDs.contains(hit.item.id) {
                    // Finder/Eagle rule: keep multi-selection intact on mouseDown so the user can drag
                    // the whole group; collapse to single-select on mouseUp if no drag occurred.
                    deferredCollapseToCardID = hit.item.id
                } else {
                    library.selectSingleAsset(hit.item.id)
                }
            }
            if event.clickCount >= 2, !mods.contains(.shift), !mods.contains(.command),
               library.lightboxAssetID == nil, library.pendingOpenWaitTask == nil {
                deferredCollapseToCardID = nil
                library.selectSingleAsset(hit.item.id)
                let cardImage = library.drag.bestZoomImage(for: hit.item)
                library.openLightboxZooming(hit.item, cardImage: cardImage)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let library, !library.isGridInteractionBlocked else { return }

            // Marquee (rubber-band) drag started on empty canvas
            if let start = marqueeStartPoint {
                marqueeLastWindowPoint = event.locationInWindow
                let pt = convert(event.locationInWindow, from: nil)
                if !marqueeActive {
                    guard hypot(pt.x - start.x, pt.y - start.y) >= 4 else { return }
                    marqueeActive = true
                    library.drag.hoveredID = nil
                    library.drag.hoveredStep = nil
                    startMarqueeAutoScrollIfNeeded()
                }
                updateMarquee(to: pt)
                return
            }

            guard !didStartDrag, let startPt = mouseDownPoint,
                  let pressed = pressedCard, let window else { return }
            let dx = event.locationInWindow.x - startPt.x
            let dy = event.locationInWindow.y - startPt.y
            guard hypot(dx, dy) >= 5 else { return }

            didStartDrag = true
            deferredCollapseToCardID = nil
            showingExternalPreview = false
            startScreenPoint = window.convertPoint(toScreen: startPt)

            let item = pressed.item
            let frame = pressed.frame
            let carriedItems: [AssetItem] = (library.selectedAssetIDs.count > 1 && library.selectedAssetIDs.contains(item.id))
                ? library.selectedAssets
                : [item]
            let rawThumb = library.drag.dragImage(for: item)
            compactSize = GridDragController.compactPreviewSize(tileWidth: frame.width, aspectRatio: item.aspectRatio)
            let companionThumbs: [NSImage?] = carriedItems
                .filter { $0.id != item.id }
                .prefix(2)
                .map { library.drag.dragImage(for: $0) }
            let renderedStack = Self.renderDragStackSnapshot(
                leadImage: rawThumb,
                companionImages: companionThumbs,
                totalCount: carriedItems.count,
                cardSize: compactSize,
                cornerRadius: 6
            )
            compactSnapshot = renderedStack.image
            compactCanvasSize = renderedStack.canvasSize

            let localStart = convert(startPt, from: nil)
            let grab = CGPoint(x: localStart.x - frame.minX, y: localStart.y - frame.minY)
            let carriedIDs = carriedItems.map(\.id)
            library.drag.beginDrag(
                itemID: item.id,
                draggedIDs: carriedIDs,
                library: library,
                image: rawThumb,
                grab: grab
            )
            library.core.dragCoordinator.beginDrag(
                orderedAssetIDs: carriedIDs,
                leadAssetID: item.id,
                sourceSession: library
            )
            library.drag.dragDelta = CGSize(width: dx, height: -dy)
            if library.drag.isOutsideWindow { library.drag.isOutsideWindow = false }

            // Place the pressed lead item first so index 0 carries the composite stack image while
            // trailing items stay transparent and preserve every original `.fileURL` for Finder/apps.
            let orderedForPasteboard: [AssetItem] = [item] + carriedItems.filter { $0.id != item.id }
            let local = convert(event.locationInWindow, from: nil)
            let draggingItems: [NSDraggingItem] = orderedForPasteboard.map { carried in
                let pbItem = NSPasteboardItem()
                pbItem.setString(carried.url.absoluteString, forType: .fileURL)
                pbItem.setString(carried.id, forType: .assetManagerID)
                let di = NSDraggingItem(pasteboardWriter: pbItem)
                di.setDraggingFrame(NSRect(x: local.x, y: local.y, width: 1, height: 1), contents: Self.clearImage)
                return di
            }

            let session = beginDraggingSession(with: draggingItems, event: event, source: self)
            session.draggingFormation = .none
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        override func mouseUp(with event: NSEvent) {
            if marqueeStartPoint != nil {
                if marqueeActive, let library {
                    library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
                }
                finishMarquee()
                return
            }
            if let collapseID = deferredCollapseToCardID, !didStartDrag, let library {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    library.selectSingleAsset(collapseID)
                }
            }
            if pressedCard != nil, let library {
                library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            }
            pressedCard = nil
            deferredCollapseToCardID = nil
            mouseDownPoint = nil
            didStartDrag = false
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let library, !library.isGridInteractionBlocked else { return nil }
            let pt = convert(event.locationInWindow, from: nil)
            guard let hit = hitTestCard(at: pt) else { return nil }
            let item = hit.item

            // Batch context menu when right-clicking any item inside a multi-selection.
            if library.selectedAssetIDs.count > 1 && library.selectedAssetIDs.contains(item.id) {
                let items = library.selectedAssets
                guard items.count > 1 else { return nil }
                let paths = items.map(\.id)
                let count = items.count
                let menu = NSMenu()
                if library.selection == .trash {
                    menu.addItem(GridActionMenuItem(title: "Restore \(count) Items") {
                        library.restoreFromTrash(items)
                    })
                    menu.addItem(.separator())
                    menu.addItem(GridActionMenuItem(title: "Reveal \(count) Items in Finder") {
                        library.revealInFinder(items)
                    })
                    menu.addItem(GridActionMenuItem(title: "Copy \(count) File Paths") {
                        library.copyPaths(items)
                    })
                    return menu
                }
                let allFav = items.allSatisfy { library.isFavorite($0) }
                menu.addItem(GridActionMenuItem(title: allFav ? "Remove \(count) Items from Favorites" : "Add \(count) Items to Favorites") {
                    library.toggleFavorites(items)
                })

                let folderMenu = NSMenu()
                let folders = library.flattenedLibraryFolders()
                if !folders.isEmpty {
                    for entry in folders {
                        let prefix = entry.depth > 0 ? String(repeating: "  ", count: entry.depth) + "↳ " : ""
                        let subItem = GridActionMenuItem(title: prefix + entry.folder.name) {
                            library.addAssets(paths, toLibraryFolder: entry.folder.id)
                        }
                        folderMenu.addItem(subItem)
                    }
                } else {
                    let empty = NSMenuItem(title: "No Folders Yet", action: nil, keyEquivalent: "")
                    empty.isEnabled = false
                    folderMenu.addItem(empty)
                }
                let addToFolderItem = NSMenuItem(title: "Add \(count) Items to Folder", action: nil, keyEquivalent: "")
                addToFolderItem.submenu = folderMenu
                menu.addItem(addToFolderItem)

                if case .libraryFolder(let activeFolderID) = library.selection,
                   let activeFolder = library.libraryFolder(withID: activeFolderID) {
                    menu.addItem(GridActionMenuItem(title: "Remove \(count) Items from \(activeFolder.name)") {
                        library.removeAssets(paths, fromLibraryFolder: activeFolderID)
                    })
                }

                menu.addItem(.separator())
                menu.addItem(GridActionMenuItem(title: "Reveal \(count) Items in Finder") {
                    library.revealInFinder(items)
                })
                menu.addItem(GridActionMenuItem(title: "Copy \(count) File Paths") {
                    library.copyPaths(items)
                })
                menu.addItem(.separator())
                menu.addItem(GridActionMenuItem(title: "Move \(count) Items to Trash") {
                    library.moveToTrash(items)
                })
                return menu
            }

            if library.selectedAssetID != item.id || library.selectedAssetIDs.count > 1 {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) {
                    library.selectSingleAsset(item.id)
                }
            }

            let menu = NSMenu()
            if library.selection == .trash {
                menu.addItem(GridActionMenuItem(title: "Open Lightbox") {
                    let cardImage = library.drag.bestZoomImage(for: item)
                    library.openLightboxZooming(item, cardImage: cardImage)
                })
                if let openNew = library.openInNewWindow {
                    menu.addItem(GridActionMenuItem(title: "Open in New Window") {
                        openNew(WindowLaunchRequest(selection: library.selection, openAssetID: item.id))
                    })
                }
                menu.addItem(GridActionMenuItem(title: "Restore from Trash") {
                    library.restoreFromTrash([item])
                })
                menu.addItem(.separator())
                menu.addItem(GridActionMenuItem(title: "Reveal in Finder") {
                    library.revealInFinder(item)
                })
                menu.addItem(GridActionMenuItem(title: "Copy File Path") {
                    library.copyPath(item)
                })
                return menu
            }
            menu.addItem(GridActionMenuItem(title: "Open Lightbox") {
                let cardImage = library.drag.bestZoomImage(for: item)
                library.openLightboxZooming(item, cardImage: cardImage)
            })
            if let openNew = library.openInNewWindow {
                menu.addItem(GridActionMenuItem(title: "Open in New Window") {
                    openNew(WindowLaunchRequest(selection: library.selection, openAssetID: item.id))
                })
            }
            if library.viewMode == .mosaic, library.hasChosenMosaicRole(item) {
                menu.addItem(GridActionMenuItem(title: "Automatic Size") {
                    let change = { library.resetMosaicRole(item) }
                    if let follow = library.drag.followPicture { follow(item.id, change) } else { change() }
                })
            }
            menu.addItem(GridActionMenuItem(title: "Rename...") {
                library.renamingAsset = item
            })
            menu.addItem(GridActionMenuItem(title: library.isFavorite(item) ? "Remove Favorite" : "Add to Favorites") {
                library.toggleFavorite(item)
            })

            let folderMenu = NSMenu()
            let folders = library.flattenedLibraryFolders()
            if !folders.isEmpty {
                for entry in folders {
                    let inFolder = library.folderContainsAssetDirectly(entry.folder.id, assetPath: item.id)
                    let prefix = entry.depth > 0 ? String(repeating: "  ", count: entry.depth) + "↳ " : ""
                    let subItem = GridActionMenuItem(title: prefix + entry.folder.name) {
                        library.toggleAsset(item.id, inLibraryFolder: entry.folder.id)
                    }
                    subItem.state = inFolder ? .on : .off
                    folderMenu.addItem(subItem)
                }
                folderMenu.addItem(.separator())
            }
            folderMenu.addItem(GridActionMenuItem(title: "New Folder with Asset…") {
                library.libraryFolderEditor = LibraryFolderEditorRequest(
                    mode: .create(parentID: nil, initialAssetPath: item.id)
                )
            })
            let addToFolderItem = NSMenuItem(title: "Add to Folder", action: nil, keyEquivalent: "")
            addToFolderItem.submenu = folderMenu
            menu.addItem(addToFolderItem)

            if case .libraryFolder(let activeFolderID) = library.selection,
               let activeFolder = library.libraryFolder(withID: activeFolderID),
               library.folderContainsAsset(activeFolderID, assetPath: item.id) {
                menu.addItem(GridActionMenuItem(title: "Remove from \(activeFolder.name)") {
                    library.removeAsset(item.id, fromLibraryFolder: activeFolderID)
                })
            }

            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: "Reveal in Finder") {
                library.revealInFinder(item)
            })
            menu.addItem(GridActionMenuItem(title: "Copy File Path") {
                library.copyPath(item)
            })
            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: "Move to Trash") {
                library.moveToTrash([item])
            })
            return menu
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let ownWindowNumber = window?.windowNumber ?? -1
            let topWindowNumber = NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0)
            let inOwnBounds = window?.frame.contains(screenPoint) ?? false
            // Account for overlapping windows: if another window is on top under the pointer,
            // treat the pointer as outside this source window so the composite stack hands off cleanly.
            let isOutsideWindow = !inOwnBounds || (topWindowNumber > 0 && topWindowNumber != ownWindowNumber)
            if let library {
                library.drag.dragDelta = CGSize(
                    width: screenPoint.x - startScreenPoint.x,
                    height: -(screenPoint.y - startScreenPoint.y)
                )
                if library.drag.isOutsideWindow != isOutsideWindow {
                    library.drag.isOutsideWindow = isOutsideWindow
                    if isOutsideWindow {
                        library.drag.clearTarget()
                        library.drag.stopEdgeScrolling()
                    } else {
                        library.drag.resumeEdgeScrollingIfNeeded()
                    }
                }
            }

            guard isOutsideWindow != showingExternalPreview else { return }
            showingExternalPreview = isOutsideWindow

            let exitSidebarProgress: CGFloat = {
                guard isOutsideWindow, let library, let window else { return 0 }
                let winPt = window.convertPoint(fromScreen: screenPoint)
                let pointerX = winPt.x
                let sidebarEdgeX: CGFloat = (library.isSidebarVisible && library.drag.gridViewport != .zero)
                    ? (library.drag.gridViewport.minX - library.drag.windowLayerOrigin.x)
                    : 0
                if library.isSidebarVisible, sidebarEdgeX > 1, pointerX <= sidebarEdgeX {
                    return 1
                }
                return library.drag.liveSidebarProgress
            }()
            let isMulti = (library?.drag.draggedAssetIDs.count ?? 1) > 1

            session.enumerateDraggingItems(
                options: [],
                for: nil,
                classes: [NSPasteboardItem.self],
                searchOptions: [:]
            ) { draggingItem, idx, _ in
                if isOutsideWindow, idx == 0, let compact = self.compactSnapshot {
                    let frame = SidebarDragGeometry.externalDraggingFrame(
                        screenPoint: screenPoint,
                        sidebarProgress: exitSidebarProgress,
                        compactSize: self.compactSize,
                        compactCanvasSize: self.compactCanvasSize,
                        isMulti: isMulti
                    )
                    draggingItem.setDraggingFrame(frame, contents: compact)
                } else {
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x, y: screenPoint.y, width: 1, height: 1),
                        contents: Self.clearImage
                    )
                }
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            switch context {
            case .withinApplication:
                return [.move, .copy]
            case .outsideApplication:
                return .copy
            @unknown default:
                return .copy
            }
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            showingExternalPreview = false
            compactSnapshot = nil
            pressedCard = nil
            mouseDownPoint = nil
            didStartDrag = false
            library?.core.dragCoordinator.finishDrag(accepted: false)
            library?.drag.dragSessionEnded(operation: operation)
        }

        /// Renders one composite cross-window/external drag preview:
        /// - Single item: crisp rounded card matching the shrunk lifted tile.
        /// - Multi-item: 2–3 card fanned deck + accent count pill badge so trailing `NSDraggingItem`s
        ///   can stay transparent while preserving every `.fileURL` for Finder and external apps.
        private static func renderDragStackSnapshot(
            leadImage: NSImage?,
            companionImages: [NSImage?],
            totalCount: Int,
            cardSize: NSSize,
            cornerRadius: CGFloat
        ) -> (image: NSImage, canvasSize: NSSize) {
            let safeW = max(24, cardSize.width)
            let safeH = max(24, cardSize.height)
            let isMulti = totalCount > 1
            let pad = DragStackFanSpec.snapshotPadding(isMulti: isMulti)
            let padX = pad.width
            let padY = pad.height
            let canvasSize = NSSize(width: safeW + padX * 2, height: safeH + padY * 2)

            let rendered = NSImage(size: canvasSize)
            rendered.lockFocus()
            defer { rendered.unlockFocus() }

            func drawCard(_ image: NSImage?, center: NSPoint, angleDegrees: CGFloat, darkenAlpha: CGFloat, borderAlpha: CGFloat) {
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by: center.x, yBy: center.y)
                if angleDegrees != 0 {
                    transform.rotate(byDegrees: angleDegrees)
                }
                transform.concat()

                let rect = NSRect(x: -safeW * 0.5, y: -safeH * 0.5, width: safeW, height: safeH)
                let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
                path.addClip()

                NSColor(red: 0.094, green: 0.094, blue: 0.11, alpha: 1.0).setFill()
                rect.fill()

                if let image, image.size.width > 0, image.size.height > 0 {
                    let scale = max(safeW / image.size.width, safeH / image.size.height)
                    let drawW = image.size.width * scale
                    let drawH = image.size.height * scale
                    let drawRect = NSRect(
                        x: -drawW * 0.5,
                        y: -drawH * 0.5,
                        width: drawW,
                        height: drawH
                    )
                    image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                }
                if darkenAlpha > 0 {
                    NSColor.black.withAlphaComponent(darkenAlpha).setFill()
                    rect.fill()
                }
                NSColor(white: 1.0, alpha: borderAlpha).setStroke()
                path.lineWidth = 1.5
                path.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }

            let center = NSPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if isMulti {
                let fanSpecs = DragStackFanSpec.cards
                for idx in stride(from: min(companionImages.count, fanSpecs.count) - 1, through: 0, by: -1) {
                    let spec = fanSpecs[idx]
                    drawCard(
                        companionImages[idx],
                        center: NSPoint(x: center.x + spec.dx, y: center.y + spec.dyAppKit),
                        angleDegrees: reduceMotion ? 0 : CGFloat(spec.angleDegrees),
                        darkenAlpha: spec.darkenAlpha,
                        borderAlpha: 0.18
                    )
                }
            }

            drawCard(leadImage, center: center, angleDegrees: 0, darkenAlpha: 0, borderAlpha: 0.35)

            if isMulti {
                let text = "\(totalCount)" as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor.black
                ]
                let textSize = text.size(withAttributes: attrs)
                let pillW = max(20, ceil(textSize.width) + 12)
                let pillH: CGFloat = 18
                let leadMaxX = center.x + safeW * 0.5
                let leadMaxY = center.y + safeH * 0.5
                let pillRect = NSRect(
                    x: leadMaxX - pillW - 5,
                    y: leadMaxY - pillH - 5,
                    width: pillW,
                    height: pillH
                )
                let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillH * 0.5, yRadius: pillH * 0.5)
                DragStackFanSpec.badgeFillNSColor.setFill()
                pillPath.fill()
                NSColor.black.withAlphaComponent(0.18).setStroke()
                pillPath.lineWidth = 0.75
                pillPath.stroke()
                text.draw(
                    at: NSPoint(
                        x: pillRect.midX - textSize.width * 0.5,
                        y: pillRect.midY - textSize.height * 0.5
                    ),
                    withAttributes: attrs
                )
            }

            return (rendered, canvasSize)
        }
    }
}

@MainActor
struct GridReorderDropDelegate: DropDelegate {
    let controller: GridDragController
    let library: LibraryStore

    private var isSameWindowDrag: Bool {
        if let active = library.core.dragCoordinator.activeDrag {
            return active.sourceSessionID == library.sessionID
        }
        return controller.draggingID != nil
    }

    func validateDrop(info: DropInfo) -> Bool {
        // Cross-window drags bubble up to `AssetGridContainer`'s full-viewport cross-window target.
        isSameWindowDrag
    }

    func dropEntered(info: DropInfo) {
        guard isSameWindowDrag, !controller.isMultiDrag else { return }
        library.core.dragCoordinator.noteHoveredWindow(library.sessionID)
        controller.updateDrop(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard isSameWindowDrag, controller.draggingID != nil else {
            return DropProposal(operation: .forbidden)
        }
        if controller.isMultiDrag {
            // Multi-drag targets sidebar folders, other windows, or external apps; dropping back
            // on the source grid cancels cleanly and fans the group back without reordering.
            return DropProposal(operation: .move)
        }
        controller.updateDrop(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        controller.clearTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        guard isSameWindowDrag, !controller.isMultiDrag else { return false }
        // No target (dropped back on its own slot): the drag session ends as failed and the tile flies home.
        guard let drop = controller.commitDrop() else { return false }
        library.core.dragCoordinator.finishDrag(accepted: false)
        withAnimation(GridDragController.reorderMotion) {
            library.applyOrder(drop.newOrder, columns: drop.columns, columnCount: drop.columnCount)
        }
        return true
    }
}


/// Window-level layer that draws the carried tile, Atelier style: full size, lifted with a 1.5° tilt,
/// 4% scale and a soft shadow, glued to the pointer. On drop it glides into its slot and straightens out.
/// Only this view reads the per-mouse-move state, so the grid never re-renders while dragging.
struct LiftedTileLayer: View {
    let controller: GridDragController
    var isSidebarVisible: Bool = true

    var body: some View {
        GeometryReader { geo in
            if controller.draggingID != nil, controller.liftSize != .zero {
                let layerOrigin = geo.frame(in: .global).origin
                let _ = { controller.windowLayerOrigin = layerOrigin }()
                LiftedTile(
                    controller: controller,
                    layerOrigin: layerOrigin,
                    layerSize: geo.size,
                    isSidebarVisible: isSidebarVisible
                )
                .id(controller.draggingID)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

private struct LiftedCompanionCard: View, Animatable {
    let image: NSImage?
    let homeRect: CGRect
    let targetRect: CGRect
    let targetRotation: Double
    let cornerRadius: CGFloat
    let darkenAlpha: Double
    let borderAlpha: Double
    let stackOpacity: Double
    let shadowStrength: CGFloat
    let tucksUnderDeck: Bool
    var gatherProgress: CGFloat

    nonisolated var animatableData: CGFloat {
        get { gatherProgress }
        set { gatherProgress = newValue }
    }

    var body: some View {
        let t = gatherProgress
        let clamped = min(1, max(0, t))
        let tuckOpacity: Double = tucksUnderDeck
            ? Double(min(1, max(0, (0.95 - clamped) / 0.30)))
            : 1.0
        let x = homeRect.minX + (targetRect.minX - homeRect.minX) * t
        let y = homeRect.minY + (targetRect.minY - homeRect.minY) * t
        let w = max(1, homeRect.width + (targetRect.width - homeRect.width) * t)
        let h = max(1, homeRect.height + (targetRect.height - homeRect.height) * t)
        let rot = targetRotation * Double(t)

        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                StudioTheme.bgSurface
            }
        }
        .frame(width: w, height: h)
        .overlay(Color.black.opacity(darkenAlpha * Double(clamped)))
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(Color.white.opacity(borderAlpha * Double(clamped)), lineWidth: 1)
        )
        .shadow(
            color: .black.opacity(tucksUnderDeck ? 0 : 0.32 * Double(clamped) * Double(shadowStrength)),
            radius: tucksUnderDeck ? 0 : 14 * clamped,
            y: tucksUnderDeck ? 0 : 8 * clamped
        )
        .rotationEffect(.degrees(rot))
        .opacity(tuckOpacity * stackOpacity)
        .offset(x: x, y: y)
    }
}

private struct LiftedTile: View {
    let controller: GridDragController
    let layerOrigin: CGPoint
    let layerSize: CGSize
    let isSidebarVisible: Bool
    @ViewState private var pickupProgress: CGFloat = 0
    @ViewState private var gatherProgress: CGFloat = 0
    @ViewState private var gatherSettled = false
    @ViewState private var gatherSettleTask: Task<Void, Never>?
    @ViewState private var sidebarEngaged = false
    @ViewState private var sidebarProgress: CGFloat = 0
    @ViewState private var settleProgress: CGFloat = 0

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let settling = controller.settleTarget != nil
        // Pointer position inside this layer (always live, never animated, so mouse tracking has 0ms lag).
        let pointer = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x + controller.dragDelta.width - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y + controller.dragDelta.height - layerOrigin.y
        )
        let start = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y - layerOrigin.y
        )
        let sidebarEdgeX: CGFloat = (isSidebarVisible && controller.gridViewport != .zero)
            ? (controller.gridViewport.minX - layerOrigin.x)
            : 0
        let targetSidebarEngaged = SidebarDragGeometry.nextSidebarEngaged(
            currentlyEngaged: sidebarEngaged,
            pointerX: pointer.x,
            sidebarEdgeX: sidebarEdgeX,
            isSidebarVisible: isSidebarVisible && !settling
        )

        LiftedTileBody(
            controller: controller,
            layerOrigin: layerOrigin,
            layerSize: layerSize,
            pointer: pointer,
            start: start,
            settling: settling,
            gatherProgress: gatherProgress,
            gatherSettled: gatherSettled,
            reduceMotion: reduceMotion,
            pickupProgress: pickupProgress,
            sidebarProgress: sidebarProgress,
            settleProgress: settleProgress
        )
        .onAppear {
            if reduceMotion {
                pickupProgress = 1
                gatherProgress = 1
                gatherSettled = true
            } else {
                if let anim = GridMotion.dragPickup {
                    withAnimation(anim) { pickupProgress = 1 }
                } else {
                    pickupProgress = 1
                }
                withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) { gatherProgress = 1 }
                gatherSettleTask?.cancel()
                gatherSettleTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(420))
                    guard !Task.isCancelled, controller.settleTarget == nil else { return }
                    gatherSettled = true
                }
            }
        }
        .onDisappear {
            gatherSettleTask?.cancel()
            gatherSettleTask = nil
        }
        .onChange(of: targetSidebarEngaged) { _, engaged in
            guard !settling else { return }
            sidebarEngaged = engaged
            if reduceMotion {
                sidebarProgress = engaged ? 1 : 0
            } else if let anim = GridMotion.sidebarShrink {
                withAnimation(anim) {
                    sidebarProgress = engaged ? 1 : 0
                }
            } else {
                sidebarProgress = engaged ? 1 : 0
            }
        }
        .onChange(of: settling) { _, isSettling in
            guard isSettling else { return }
            gatherSettleTask?.cancel()
            gatherSettleTask = nil
            gatherSettled = false
            sidebarEngaged = false
            let token = controller.settleToken
            if reduceMotion {
                settleProgress = 1
                gatherProgress = 0
                controller.finishSettleIfCurrent(token: token)
            } else {
                withAnimation(GridMotion.dragSettle, completionCriteria: .removed) {
                    settleProgress = 1
                    gatherProgress = 0
                } completion: {
                    controller.finishSettleIfCurrent(token: token)
                }
            }
        }
    }
}

/// Inner animatable body that explicitly interpolates all three card-level animations
/// (`pickupProgress`, `sidebarProgress`, `settleProgress`) while keeping `pointer` un-animated
/// for zero-lag 1:1 mouse tracking and guaranteeing position, size, tilt, scale, shadow, and
/// selection ring always converge on the exact same landing frame.
private struct LiftedTileBody: View, Animatable {
    let controller: GridDragController
    let layerOrigin: CGPoint
    let layerSize: CGSize
    let pointer: CGPoint
    let start: CGPoint
    let settling: Bool
    let gatherProgress: CGFloat
    let gatherSettled: Bool
    let reduceMotion: Bool
    var pickupProgress: CGFloat
    var sidebarProgress: CGFloat
    var settleProgress: CGFloat

    nonisolated var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(pickupProgress, AnimatablePair(sidebarProgress, settleProgress)) }
        set {
            pickupProgress = newValue.first
            sidebarProgress = newValue.second.first
            settleProgress = newValue.second.second
        }
    }

    var body: some View {
        let clampedSettle: CGFloat = min(1, max(0, settleProgress))
        let state: DragVisualState = {
            if settling, let target = controller.settleTarget {
                let startState = controller.settleStartState ?? {
                    let layout = SidebarDragGeometry.resolve(
                        pointer: pointer,
                        start: start,
                        layerSize: layerSize,
                        liftSize: controller.liftSize,
                        compactSize: controller.compactSize,
                        grabAnchor: controller.liftGrabAnchor,
                        sidebarProgress: min(1, max(0, sidebarProgress))
                    )
                    return SidebarDragGeometry.visualState(
                        layout: layout,
                        layerOrigin: layerOrigin,
                        pickupProgress: pickupProgress,
                        reduceMotion: reduceMotion
                    )
                }()
                return DragSettleGeometry.interpolate(from: startState, to: target, progress: clampedSettle)
            } else {
                let layout = SidebarDragGeometry.resolve(
                    pointer: pointer,
                    start: start,
                    layerSize: layerSize,
                    liftSize: controller.liftSize,
                    compactSize: controller.compactSize,
                    grabAnchor: controller.liftGrabAnchor,
                    sidebarProgress: min(1, max(0, sidebarProgress))
                )
                let live = SidebarDragGeometry.visualState(
                    layout: layout,
                    layerOrigin: layerOrigin,
                    pickupProgress: pickupProgress,
                    reduceMotion: reduceMotion
                )
                controller.liveSidebarProgress = live.sidebarProgress
                controller.liveVisualState = live
                return live
            }
        }()

        let s = state.sidebarProgress
        let p = state.fileProgress
        let effectStrength = state.effectStrength
        let size = state.rect.size
        let localLeadOrigin = CGPoint(x: state.rect.minX - layerOrigin.x, y: state.rect.minY - layerOrigin.y)
        let companions = controller.liftedCompanions
        let leadStackOrigin = settling
            ? CGPoint(
                x: (controller.settleStartOrigin?.x ?? state.rect.minX) - layerOrigin.x,
                y: (controller.settleStartOrigin?.y ?? state.rect.minY) - layerOrigin.y
            )
            : localLeadOrigin
        let badgeT = min(1, max(0, gatherProgress))
        let cornerRadius = state.cornerRadius
        let selectionRingOpacity: Double = (settling && controller.leadWasSelected)
            ? Double(min(1, max(0, (clampedSettle - 0.35) / 0.65)))
            : 0

        let skipTucked = gatherSettled && gatherProgress >= 0.999 && !settling
        let renderedCompanions = companions.enumerated().reversed().filter { !(skipTucked && $0.element.tucksUnderDeck) }
        let fanSpecs = DragStackFanSpec.cards

        ZStack(alignment: .topLeading) {
            ForEach(renderedCompanions, id: \.element.id) { idx, comp in
                let homeRect = CGRect(
                    x: controller.layoutOrigin.x + comp.homeLayoutFrame.minX - layerOrigin.x,
                    y: controller.layoutOrigin.y + comp.homeLayoutFrame.minY - layerOrigin.y,
                    width: comp.homeLayoutFrame.width,
                    height: comp.homeLayoutFrame.height
                )
                let baseOffsetX = comp.stackOffset.width * (1 - p)
                let baseOffsetY = comp.stackOffset.height * (1 - p)
                let fanSpec: DragStackFanSpec? = idx < fanSpecs.count ? fanSpecs[idx] : nil
                let tokenOffsetX = (fanSpec?.dx ?? 0) * state.tokenScale
                let tokenOffsetY = -(fanSpec?.dyAppKit ?? 0) * state.tokenScale
                let offsetX = baseOffsetX + (tokenOffsetX - baseOffsetX) * s
                let offsetY = baseOffsetY + (tokenOffsetY - baseOffsetY) * s
                let targetRect = CGRect(
                    x: leadStackOrigin.x + offsetX,
                    y: leadStackOrigin.y + offsetY,
                    width: size.width,
                    height: size.height
                )
                let baseRot = reduceMotion ? 0 : comp.stackRotation * Double(1 - p)
                let tokenRot = reduceMotion ? 0 : -(fanSpec?.angleDegrees ?? 0)
                let rot = baseRot + (tokenRot - baseRot) * Double(s)
                let baseDarken = 0.08 * Double(min(idx, 3) + 1)
                let tokenDarken = Double(fanSpec?.darkenAlpha ?? 0.22)
                let darken = baseDarken + (tokenDarken - baseDarken) * Double(s)
                let compBorderAlpha = 0.10 + (0.18 - 0.10) * Double(s)
                let compStackOpacity = idx < fanSpecs.count ? 1.0 : Double(1 - s)
                LiftedCompanionCard(
                    image: comp.image,
                    homeRect: homeRect,
                    targetRect: targetRect,
                    targetRotation: rot,
                    cornerRadius: cornerRadius,
                    darkenAlpha: darken,
                    borderAlpha: compBorderAlpha,
                    stackOpacity: compStackOpacity,
                    shadowStrength: effectStrength,
                    tucksUnderDeck: comp.tucksUnderDeck,
                    gatherProgress: gatherProgress
                )
            }

            Group {
                if let image = controller.liftImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    StudioTheme.bgSurface
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(Color.white.opacity(state.borderAlpha), lineWidth: state.borderWidth)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(StudioTheme.accentFocus.opacity(selectionRingOpacity), lineWidth: 2)
            )
            .overlay(alignment: .topTrailing) {
                if controller.draggedAssetIDs.count > 1 {
                    let badgeScale = (0.65 + 0.35 * badgeT) * (1 - 0.15 * s)
                    let insetPad: CGFloat = 8 * (1 - s)
                    let badgeOpacity = Double(badgeT) * Double(1 - p * 0.5 * (1 - s))
                    Text("\(controller.draggedAssetIDs.count)")
                        .font(StudioTheme.ui(11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.black)
                        .padding(StudioTheme.pillSmall)
                        .background(StudioTheme.accentFocus, in: Capsule())
                        .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                        .padding(insetPad)
                        .scaleEffect(badgeScale)
                        .offset(x: 6 * s, y: -6 * s)
                        .opacity(badgeOpacity)
                }
            }
            .shadow(color: .black.opacity(state.shadowAlpha), radius: state.shadowRadius, y: state.shadowY)
            .rotationEffect(.degrees(state.rotationDegrees))
            .scaleEffect(state.liftScale, anchor: state.liftAnchor)
            .offset(x: localLeadOrigin.x, y: localLeadOrigin.y)
            .transaction { $0.animation = nil }
        }
        // Outside the window macOS shows the file preview; by then this copy is the same size and spot.
        .opacity(controller.isOutsideWindow ? 0 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .mask(alignment: .topLeading) {
            if let clip = controller.settleClip {
                Rectangle()
                    .frame(width: clip.width, height: clip.height)
                    .offset(x: clip.minX - layerOrigin.x, y: clip.minY - layerOrigin.y)
            } else {
                Rectangle()
            }
        }
    }
}


/// Single whole-grid entrance animation when opening a folder or changing sort (replaces 80–150
/// per-card `@State` + `.onAppear` staggered animations). Fast-start ease-out (0.18s) with a subtle
/// 4pt rise and non-zero initial opacity so the folder feels immediate with zero blank frame.
struct GridRevealModifier: ViewModifier {
    let token: Int
    @ViewState private var revealedToken: Int

    init(token: Int) {
        self.token = token
        _revealedToken = SwiftUI.State(initialValue: token)
    }

    func body(content: Content) -> some View {
        let shown = revealedToken == token
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        content
            .opacity(shown ? 1 : (reduce ? 0.65 : 0.28))
            .offset(y: shown || reduce ? 0 : 4)
            .onChange(of: token) { _, newToken in
                let anim: Animation = reduce
                    ? .easeOut(duration: 0.12)
                    : .timingCurve(0.22, 1, 0.36, 1, duration: 0.18)
                withAnimation(anim) {
                    revealedToken = newToken
                }
            }
    }
}

/// Menu item with a direct `@MainActor` closure action (built on demand only when right-clicking a card).
@MainActor
private final class GridActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, action handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func invoke() {
        handler()
    }
}
