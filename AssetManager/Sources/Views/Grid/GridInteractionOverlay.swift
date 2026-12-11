import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Single AppKit interaction view covering the whole grid (replaces 150–250 per-card NSViews,
/// tracking areas, and context menus with ONE NSView hit-testing against the cached layout frames).
struct GridInteractionOverlay: NSViewRepresentable {
    let library: LibraryStore

    func makeNSView(context: Context) -> GridInteractionNSView {
        let view = GridInteractionNSView()
        view.library = library
        TileFrames.registerGrid(view)
        return view
    }

    func updateNSView(_ nsView: GridInteractionNSView, context: Context) {
        nsView.library = library
        TileFrames.registerGrid(nsView)
    }

    final class GridInteractionNSView: NSView, NSDraggingSource, GridCardFrameProviding {
        var library: LibraryStore?

        private var trackingArea: NSTrackingArea?
        private var pressedCard: (item: AssetItem, frame: CGRect)?
        private var mouseDownPoint: NSPoint?
        private var startScreenPoint: NSPoint = .zero
        private var didStartDrag = false
        private var showingExternalPreview = false
        private var compactSnapshot: NSImage?
        private var compactSize: NSSize = NSSize(width: 112, height: 112)
        private var liveWidthCache: (width: CGFloat, listVersion: Int, mode: GridViewMode, cols: Int, colMemVer: Int, rolesVer: Int, frames: [CGRect])?

        /// Inside the window the system drag image is invisible: the app draws the lifted tile itself.
        private static let clearImage = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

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
            let w = bounds.width > 10 ? bounds.width : library.gridLayoutWidth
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
            return idx < frames.count ? frames[idx] : nil
        }

        private func hitTestCard(at pt: CGPoint) -> (index: Int, item: AssetItem, frame: CGRect, mosaicRole: Int?)? {
            guard let library else { return nil }
            let items = library.filteredAssets
            let frames = currentFrames()
            let count = min(items.count, frames.count)
            for i in 0..<count {
                let f = frames[i]
                if pt.y >= f.minY && pt.y <= f.maxY && pt.x >= f.minX && pt.x <= f.maxX {
                    let role: Int?
                    if library.viewMode == .mosaic,
                       let cached = library.drag.cachedLayout,
                       cached.key.listVersion == library.listVersion,
                       cached.key.mode == .mosaic,
                       cached.key.mosaicRolesVersion == library.mosaicRolesVersion,
                       i < cached.tileRoles.count {
                        role = cached.tileRoles[i]
                    } else {
                        role = nil
                    }
                    return (i, items[i], f, role)
                }
            }
            return nil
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
                mouseDownPoint = nil
                super.mouseDown(with: event)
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
                    mouseDownPoint = nil
                    return
                }
            }

            pressedCard = (hit.item, hit.frame)
            mouseDownPoint = event.locationInWindow
            didStartDrag = false

            library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                library.selectedAssetID = hit.item.id
            }
            if event.clickCount >= 2, library.lightboxAssetID == nil, library.pendingOpenWaitTask == nil {
                let cardImage = ThumbnailCache.shared.syncPreviewImage(for: hit.item)
                    ?? ThumbnailCache.shared.cachedMicroThumbnail(for: hit.item)
                library.openLightboxZooming(hit.item, cardImage: cardImage)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let library, !library.isGridInteractionBlocked, let startPt = mouseDownPoint,
                  let pressed = pressedCard, let window else { return }
            let dx = event.locationInWindow.x - startPt.x
            let dy = event.locationInWindow.y - startPt.y
            guard hypot(dx, dy) >= 5 else { return }

            didStartDrag = true
            showingExternalPreview = false
            startScreenPoint = window.convertPoint(toScreen: startPt)

            let item = pressed.item
            let frame = pressed.frame
            let rawThumb = ThumbnailCache.shared.syncPreviewImage(for: item)
                ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)
            compactSize = GridDragController.compactPreviewSize(tileWidth: frame.width, aspectRatio: item.aspectRatio)
            compactSnapshot = Self.renderTileSnapshot(
                image: rawThumb,
                size: compactSize,
                cornerRadius: 6
            )

            let localStart = convert(startPt, from: nil)
            let grab = CGPoint(x: localStart.x - frame.minX, y: localStart.y - frame.minY)
            library.drag.beginDrag(itemID: item.id, library: library, image: rawThumb, grab: grab)
            library.drag.dragDelta = CGSize(width: dx, height: -dy)
            if library.drag.isOutsideWindow { library.drag.isOutsideWindow = false }

            let pbItem = NSPasteboardItem()
            pbItem.setString(item.url.absoluteString, forType: .fileURL)
            pbItem.setString(item.id, forType: .assetManagerID)

            let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
            let local = convert(event.locationInWindow, from: nil)
            draggingItem.setDraggingFrame(NSRect(x: local.x, y: local.y, width: 1, height: 1), contents: Self.clearImage)

            let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
            session.draggingFormation = .none
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        override func mouseUp(with event: NSEvent) {
            if pressedCard != nil, let library {
                library.lastSelectionPreservingTap = ProcessInfo.processInfo.systemUptime
            }
            pressedCard = nil
            mouseDownPoint = nil
            didStartDrag = false
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let library, !library.isGridInteractionBlocked else { return nil }
            let pt = convert(event.locationInWindow, from: nil)
            guard let hit = hitTestCard(at: pt) else { return nil }
            let item = hit.item

            let menu = NSMenu()
            menu.addItem(GridActionMenuItem(title: "Open Lightbox") {
                let cardImage = ThumbnailCache.shared.syncPreviewImage(for: item)
                    ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)
                library.openLightboxZooming(item, cardImage: cardImage)
            })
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
                library.trashItem(item)
            })
            return menu
        }

        func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
            let isOutsideWindow = !(window?.frame.contains(screenPoint) ?? false)
            if let library {
                library.drag.dragDelta = CGSize(
                    width: screenPoint.x - startScreenPoint.x,
                    height: -(screenPoint.y - startScreenPoint.y)
                )
                if library.drag.isOutsideWindow != isOutsideWindow {
                    library.drag.isOutsideWindow = isOutsideWindow
                }
            }

            guard isOutsideWindow != showingExternalPreview else { return }
            showingExternalPreview = isOutsideWindow

            session.enumerateDraggingItems(
                options: [],
                for: nil,
                classes: [NSPasteboardItem.self],
                searchOptions: [:]
            ) { draggingItem, _, _ in
                if isOutsideWindow, let compact = self.compactSnapshot {
                    let w = self.compactSize.width
                    let h = self.compactSize.height
                    draggingItem.setDraggingFrame(
                        NSRect(x: screenPoint.x - w * 0.5, y: screenPoint.y - h * 0.5, width: w, height: h),
                        contents: compact
                    )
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
            library?.drag.dragSessionEnded(operation: operation)
        }

        /// Renders a crisp aspect-fill rounded tile snapshot at exact 1:1 size for the drag session.
        private static func renderTileSnapshot(image: NSImage?, size: NSSize, cornerRadius: CGFloat) -> NSImage {
            let safeW = max(24, size.width)
            let safeH = max(24, size.height)
            let targetSize = NSSize(width: safeW, height: safeH)
            let rendered = NSImage(size: targetSize)
            rendered.lockFocus()
            defer { rendered.unlockFocus() }

            let rect = NSRect(origin: .zero, size: targetSize)
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            path.addClip()

            NSColor(red: 0.094, green: 0.094, blue: 0.11, alpha: 1.0).setFill()
            rect.fill()

            if let image, image.size.width > 0, image.size.height > 0 {
                let scale = max(safeW / image.size.width, safeH / image.size.height)
                let drawW = image.size.width * scale
                let drawH = image.size.height * scale
                let drawRect = NSRect(
                    x: (safeW - drawW) / 2,
                    y: (safeH - drawH) / 2,
                    width: drawW,
                    height: drawH
                )
                image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            NSColor(white: 1.0, alpha: 0.35).setStroke()
            path.lineWidth = 2
            path.stroke()
            return rendered
        }
    }
}

@MainActor
struct GridReorderDropDelegate: DropDelegate {
    let controller: GridDragController
    let library: LibraryStore

    func dropEntered(info: DropInfo) {
        controller.updateDrop(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard controller.draggingID != nil else {
            return DropProposal(operation: .forbidden)
        }
        controller.updateDrop(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        controller.clearTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        // No target (dropped back on its own slot): the drag session ends as failed and the tile flies home.
        guard let drop = controller.commitDrop() else { return false }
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

    var body: some View {
        GeometryReader { geo in
            if controller.draggingID != nil, controller.liftSize != .zero {
                let layerOrigin = geo.frame(in: .global).origin
                LiftedTile(controller: controller, layerOrigin: layerOrigin, layerSize: geo.size)
                    .id(controller.draggingID)
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

private struct LiftedTile: View {
    let controller: GridDragController
    let layerOrigin: CGPoint
    let layerSize: CGSize
    @ViewState private var raised = false

    /// How far the picture has turned into the small Mac file (0 = full picture, 1 = exactly the file
    /// preview macOS shows outside). It follows the pointer's distance to the window's left, right and top
    /// edges (not the bottom, where the grid scrolls), so the swap at the edge is invisible.
    /// Each edge's shrink zone is up to 64pt (44pt at the top), but never reaches where the pointer was at
    /// pickup, so a card near the edge doesn't shrink the moment it's picked up.
    private func fileProgress(pointer: CGPoint, start: CGPoint) -> CGFloat {
        func zone(_ max: CGFloat, _ startDistance: CGFloat) -> CGFloat {
            Swift.max(12, Swift.min(max, startDistance - 6))
        }
        let left = 1 - pointer.x / zone(64, start.x)
        let right = 1 - (layerSize.width - pointer.x) / zone(64, layerSize.width - start.x)
        let top = 1 - pointer.y / zone(44, start.y)
        let t = min(1, max(0, max(left, right, top)))
        return t * t * (3 - 2 * t) // smooth start and finish
    }

    var body: some View {
        let settling = controller.settleTarget != nil
        // Pointer position inside this layer.
        let pointer = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x + controller.dragDelta.width - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y + controller.dragDelta.height - layerOrigin.y
        )
        let start = CGPoint(
            x: controller.liftStartOrigin.x + controller.grabPoint.x - layerOrigin.x,
            y: controller.liftStartOrigin.y + controller.grabPoint.y - layerOrigin.y
        )
        let p = settling ? 0 : fileProgress(pointer: pointer, start: start)
        let lift = controller.liftSize, file = controller.compactSize
        let size = controller.settleTarget?.size ?? CGSize(
            width: lift.width + (file.width - lift.width) * p,
            height: lift.height + (file.height - lift.height) * p
        )
        // The grabbed spot stays under the pointer, drifting to the centre as it becomes the file preview.
        let anchor = UnitPoint(
            x: controller.liftGrabAnchor.x + (0.5 - controller.liftGrabAnchor.x) * p,
            y: controller.liftGrabAnchor.y + (0.5 - controller.liftGrabAnchor.y) * p
        )
        let globalOrigin = controller.settleTarget?.origin ?? CGPoint(
            x: layerOrigin.x + pointer.x - anchor.x * size.width,
            y: layerOrigin.y + pointer.y - anchor.y * size.height
        )
        let lifted = raised && !settling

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
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            // Blends into the file preview's border (white 35%, 2pt) as it becomes the file.
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(Color.white.opacity(0.10 + 0.25 * p), lineWidth: 1 + p)
        )
        .shadow(color: .black.opacity(lifted ? 0.45 * (1 - p) : 0.0), radius: lifted ? 22 : 4, y: lifted ? 14 : 2)
        .rotationEffect(.degrees(lifted ? 1.5 * (1 - p) : 0))
        .scaleEffect(lifted ? 1 + 0.04 * (1 - p) : 1, anchor: anchor)
        // Outside the window macOS shows the file preview; by then this copy is the same size and spot.
        .opacity(controller.isOutsideWindow ? 0 : 1)
        .offset(x: globalOrigin.x - layerOrigin.x, y: globalOrigin.y - layerOrigin.y)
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
        .onAppear {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) { raised = true }
        }
    }
}


/// How a tile arrives when a folder opens or the sort changes: it fades in while rising 12pt,
/// row by row from the top (50ms apart, capped so lower rows don't wait). Soft ease-out, 500ms.
/// With Reduce Motion it only fades.
/// The tile itself is kept (its image stays loaded); only its look is reset and replayed.
struct TileEntrance: ViewModifier {
    let row: Int
    let token: Int
    /// When this fade-in started. A card built well after that (scrolled into view) just appears.
    let revealDate: Date
    @ViewState private var revealedToken: Int?

    init(row: Int, token: Int, revealDate: Date) {
        self.row = row
        self.token = token
        self.revealDate = revealDate
        // Cards scrolled into view well after a folder/sort transition start already revealed on frame 1,
        // avoiding an invisible first frame and a redundant state update in `.onAppear`.
        _revealedToken = SwiftUI.State(initialValue: Date().timeIntervalSince(revealDate) > 0.6 ? token : nil)
    }

    func body(content: Content) -> some View {
        let shown = revealedToken == token
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduce ? 0 : 5)
            .onAppear { reveal() }
            .onChange(of: token) { _, _ in reveal() }
    }

    private func reveal() {
        guard revealedToken != token else { return }
        if Date().timeIntervalSince(revealDate) > 0.6 {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { revealedToken = token }
            return
        }
        // A gentle ease in and out (no sudden start), a little over half a second, rows only 25ms apart so
        // the grid fades in as one piece rather than in waves; the rise is small (see body).
        withAnimation(.timingCurve(0.4, 0, 0.2, 1, duration: 0.55).delay(Double(min(row, 6)) * 0.025)) {
            revealedToken = token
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
