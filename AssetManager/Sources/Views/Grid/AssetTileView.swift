import SwiftUI

/// Where a newly built card sits relative to the viewport when created, so visible cards get immediate
/// local decoding, ahead cards prefetch at low priority, and cards behind the scroll direction never cut in line.
enum TileLoadZone: Sendable {
    case visible
    case ahead
    case behind
}

/// Featherweight pure-SwiftUI grid card: zero per-card AppKit NSViews, zero per-card tracking areas,
/// zero per-card context menus, and zero per-card scroll-visibility observers. All pointer, hover,
/// drag, and context-menu handling is consolidated into the single `GridInteractionOverlay` above the grid.
struct AssetTileView: View, Equatable {
    let item: AssetItem
    let library: LibraryStore
    /// Mosaic: this card's size (0 small, 1 medium, 2 big), shown with − and + in its name bar on hover.
    var mosaicRole: Int? = nil
    /// Grid preview size this card needs to look sharp (see ThumbnailCache.gridTier).
    let previewTier: Int
    /// Passed in by `GridContent` so selecting/hovering only re-renders the 2 affected tiles.
    let isSelected: Bool
    var isHovered: Bool = false
    var hoveredStep: Int? = nil
    /// Passed in by `GridContent` so picking up/dropping a card or starting a glide only re-renders
    /// the affected tile(s) instead of invalidating all 80–200 mounted tiles.
    let isHidden: Bool
    /// Driven by `GridContent`'s coarse window (never per-frame `.onScrollVisibilityChange`).
    let isInViewport: Bool
    /// Only used when a brand-new card is initialized (excluded from `==` so scrolling never rebuilds existing cards).
    let initialZone: TileLoadZone

    @ViewState private var thumbnail: NSImage?
    /// Current decoded tier held in `thumbnail` (0 = none, 80 = micro, 560 = small, 1600 = large).
    @ViewState private var loadedTier: Int = 0
    /// Set only if an off-screen card had no cached 560px SSD file yet, so crossing into the viewport triggers generation.
    @ViewState private var needsOnScreenGenerate = false

    nonisolated static func == (lhs: AssetTileView, rhs: AssetTileView) -> Bool {
        lhs.item == rhs.item
            && lhs.mosaicRole == rhs.mosaicRole
            && lhs.previewTier == rhs.previewTier
            && lhs.isSelected == rhs.isSelected
            && lhs.isHovered == rhs.isHovered
            && lhs.hoveredStep == rhs.hoveredStep
            && lhs.isHidden == rhs.isHidden
            && lhs.isInViewport == rhs.isInViewport
    }

    init(item: AssetItem, library: LibraryStore, mosaicRole: Int? = nil,
         previewTier: Int, isSelected: Bool, isHovered: Bool = false, hoveredStep: Int? = nil,
         isHidden: Bool = false, isInViewport: Bool, initialZone: TileLoadZone = .visible) {
        self.item = item
        self.library = library
        self.mosaicRole = mosaicRole
        self.previewTier = previewTier
        self.isSelected = isSelected
        self.isHovered = isHovered
        self.hoveredStep = hoveredStep
        self.isHidden = isHidden
        self.isInViewport = isInViewport
        self.initialZone = initialZone
        // Pure 0ms RAM-only lookup on frame 1 (1,600 -> 560 -> already-decoded 80px micro) for newly
        // mounted tiles: NEVER runs ImageIO JPEG decoding on the main scroll thread.
        if !library.drag.mountedTileIDs.contains(item.id),
           let best = ThumbnailCache.shared.cachedBestGridThumbnail(
               for: item, upTo: previewTier, decodeMicroOnMiss: false
           ) {
            _thumbnail = SwiftUI.State(initialValue: best.image)
            _loadedTier = SwiftUI.State(initialValue: best.tier)
        } else {
            _thumbnail = SwiftUI.State(initialValue: nil)
            _loadedTier = SwiftUI.State(initialValue: 0)
        }
    }

    /// Value-type task key (zero String allocations per scroll pass). At 4–8 columns (`previewTier == 560`)
    /// `requestedTier` stays constant across viewport entry/exit so scrolling never cancels an in-flight load.
    private struct TileLoadKey: Equatable {
        let id: String
        let fileSize: Int64
        let mtimeSec: Int
        let requestedTier: Int
        let generateOnScreen: Bool
    }

    private var showsSizeButtons: Bool {
        mosaicRole != nil && isHovered
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // Fills the tile without a GeometryReader, so moving/resizing doesn't re-measure every frame.
            Color.clear
                .overlay {
                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        StudioTheme.bgSurface
                            .overlay {
                                Image(systemName: item.mediaType == .video ? "film" : "photo")
                                    .font(.system(size: 18, weight: .light))
                                    .foregroundStyle(StudioTheme.textMuted.opacity(0.5))
                            }
                    }
                }
                .clipped()

            // Subtle Format / Duration Badge (top-right)
            if let badge = item.badgeText {
                CardFormatBadge(text: badge)
            }

            // Soft Bottom Gradient Hover / Selection Scrim
            if isHovered || isSelected {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        Text(library.displayName(for: item))
                            .font(StudioTheme.ui(11, weight: .medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.trailing, showsSizeButtons ? SizeStepMetrics.totalWidth : 0)
                    .padding(.top, 18)
                    .padding(.bottom, 8)
                    .background(
                        LinearGradient(
                            stops: [
                                .init(color: Color.black.opacity(0.0), location: 0.0),
                                .init(color: Color.black.opacity(0.56), location: 0.52),
                                .init(color: Color.black.opacity(0.84), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
        }
        // Move and resize the whole tile as one piece during reflows and column changes.
        .geometryGroup()
        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                .stroke(
                    isSelected ? StudioTheme.accentFocus : Color.white.opacity(isHovered ? 0.16 : 0.06),
                    lineWidth: isSelected ? 2 : 1
                )
        )
        .overlay(alignment: .bottomTrailing) {
            if showsSizeButtons, let role = mosaicRole {
                HStack(spacing: SizeStepMetrics.spacing) {
                    SizeStepButton(symbol: "minus", enabled: role > 0, hovered: hoveredStep == -1)
                    SizeStepButton(symbol: "plus", enabled: role < 2, hovered: hoveredStep == 1)
                }
                .padding(.trailing, SizeStepMetrics.trailing)
                .padding(.bottom, SizeStepMetrics.bottom)
            }
        }
        .opacity(isHidden ? 0 : 1)
        .animation(nil, value: isHidden)
        .allowsHitTesting(false)
        .onAppear {
            library.drag.mountedTileIDs.insert(item.id)
            if let thumbnail { library.drag.noteDisplayedImage(thumbnail, for: item.id) }
        }
        .onDisappear {
            library.drag.mountedTileIDs.remove(item.id)
            library.drag.clearDisplayedImage(for: item.id)
        }
        // Single consolidated preview loader (zero String-key allocations, zero main-thread ImageIO):
        // handles off-thread micro blur-up -> 560px base -> 1,600px sharpness upgrade & offscreen downgrade.
        .task(id: TileLoadKey(
            id: item.id,
            fileSize: item.fileSize,
            mtimeSec: Int(item.dateModified.timeIntervalSinceReferenceDate),
            requestedTier: isInViewport ? previewTier : ThumbnailCache.smallTier,
            generateOnScreen: isInViewport && needsOnScreenGenerate
        )) {
            let base = ThumbnailCache.smallTier
            let requestedTier = isInViewport ? previewTier : base

            // Downgrade zoomed-in 1,600px tiles back to 560px once scrolled off-screen to keep RAM lean.
            if !isInViewport,
               loadedTier > base,
               library.drag.draggingID != item.id && !library.drag.hiddenIDs.contains(item.id),
               let quick = ThumbnailCache.shared.cachedExactGridThumbnail(for: item, tier: base),
               quick !== thumbnail {
                thumbnail = quick
                loadedTier = base
                library.drag.noteDisplayedImage(quick, for: item.id)
                return
            }

            // Step 0: Instant RAM check, or ~0.15ms off-main micro-blob decode for rapid scrollbar jumps.
            if loadedTier < requestedTier,
               let best = ThumbnailCache.shared.cachedBestGridThumbnail(
                   for: item, upTo: requestedTier, decodeMicroOnMiss: false
               ),
               best.tier > loadedTier {
                thumbnail = best.image
                loadedTier = best.tier
                library.drag.noteDisplayedImage(best.image, for: item.id)
            }
            if loadedTier == 0,
               let micro = await ThumbnailCache.shared.decodeMicroOffMain(for: item),
               !Task.isCancelled, loadedTier == 0 {
                thumbnail = micro
                loadedTier = ThumbnailCache.microTier
                library.drag.noteDisplayedImage(micro, for: item.id)
            }

            // Step 1: Load 560px base preview off-main (local SSD only while off-screen; generate on-screen if uncached).
            // During violent scrollbar scrubbing, defer 560px SSD decodes briefly while the micro strip
            // already covers the card so transient 30ms screens never waste CPU or jam DiskDecodeQueue.
            if loadedTier < base {
                while loadedTier >= ThumbnailCache.microTier && library.drag.scrollSpeedGate.isScrubbingFast() {
                    try? await Task.sleep(for: .milliseconds(45))
                    guard !Task.isCancelled else { return }
                }
                if let img = await ThumbnailCache.shared.thumbnail(
                    for: item, maxPixelSize: CGFloat(base), generate: isInViewport,
                    highPriority: isInViewport || initialZone == .visible
                )?.nsImage,
                   !Task.isCancelled, loadedTier < base {
                    thumbnail = img
                    loadedTier = base
                    library.drag.noteDisplayedImage(img, for: item.id)
                } else if !isInViewport, !Task.isCancelled, loadedTier < base {
                    needsOnScreenGenerate = true
                }
            }

            // Step 2: Upgrade on-screen large cards (2–3 cols) to 1,600px: 0ms local SSD hit first,
            // debouncing only uncached NAS/original generation while actively scrolling fast.
            guard !Task.isCancelled, isInViewport, requestedTier > base, loadedTier < requestedTier else { return }
            if let ssdImg = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: CGFloat(requestedTier), generate: false, highPriority: true
            )?.nsImage, !Task.isCancelled, loadedTier < requestedTier {
                thumbnail = ssdImg
                loadedTier = requestedTier
                library.drag.noteDisplayedImage(ssdImg, for: item.id)
                return
            }
            guard !Task.isCancelled, loadedTier < requestedTier else { return }
            let delayMs = ThumbnailCache.largeUpgradeDelayMs(
                isScrollingActively: library.drag.isScrollingActively,
                isRecentSizeChange: library.drag.isRecentSizeChange
            )
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled else { return }
            }
            if let img = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: CGFloat(requestedTier), highPriority: true
            )?.nsImage, !Task.isCancelled, loadedTier < requestedTier {
                thumbnail = img
                loadedTier = requestedTier
                library.drag.noteDisplayedImage(img, for: item.id)
            }
        }
    }
}

/// Observation-isolated hover chrome overlay over `AssetGalleryLayout`.
/// Moving the pointer across cards only re-evaluates this single lightweight view instead of rebuilding
/// `GridContent.body` and re-allocating 80–200 `BuiltTile`s on every card crossing.
struct GridHoverOverlay: View {
    let library: LibraryStore
    /// When hosted in a viewport-sized sibling view above `NativeGridNSScrollView` (so zero `NSHostingView`
    /// lives inside the scroll view's document hierarchy), card frames are translated by `pad - scrollOffsetY`.
    var viewportRelative: Bool = false
    private var dragController: GridDragController { library.drag }
    @Environment(\.displayScale) private var displayScale

    /// The hovered animated card to play (nil: none, or the viewer/menus cover the grid).
    private func playTarget(item: AssetItem, frame: CGRect) -> AnimatedHoverController.Target? {
        guard item.isAnimated, library.lightboxAssetID == nil, library.heroZoom == nil else { return nil }
        let pixels = AnimatedImage.fillPixelSize(
            card: frame.size,
            imagePixels: item.pixelSize == .zero ? frame.size : item.pixelSize,
            scale: displayScale > 0 ? displayScale : 2
        )
        return AnimatedHoverController.Target(id: item.id, url: item.url, pixelSize: pixels)
    }

    var body: some View {
        let hoveredID = dragController.hoveredID
        let hoveredStep = dragController.hoveredStep
        let draggingID = dragController.draggingID
        let _ = viewportRelative ? dragController.hoverViewportVersion : 0
        let selectedIDs = library.selectedAssetIDs
        let mode = library.viewMode
        let renderedColumns = library.renderedGridColumns
        let settledWidth = library.previewLayoutWidth
        let isLiveResizing = library.isWindowLiveResizing
        // Subscribe to Mosaic roles & Masonry column memory so clicking +/− or tidying columns
        // immediately moves/updates hover chrome to match the new layout frame and enabled state.
        let _ = mode == .mosaic ? library.mosaicRoles.count : (mode == .masonry ? library.columnMemory.count : 0)
        let rolesVer = mode == .mosaic ? library.mosaicRolesVersion : 0
        let colMemVer = mode == .masonry ? library.columnMemoryVersion : 0

        var hoverPlay: AnimatedHoverController.Target? = nil
        return Group {
            if let hoveredID,
               draggingID == nil,
               !isLiveResizing,
               !dragController.hiddenIDs.contains(hoveredID),
               !dragController.glideHidden.contains(hoveredID),
               let cached = dragController.cachedLayout,
               cached.key.listVersion == library.listVersion,
               cached.key.mode == mode,
               cached.key.columns == renderedColumns,
               cached.key.mosaicRolesVersion == rolesVer,
               cached.key.columnMemoryVersion == colMemVer,
               abs(cached.key.width - settledWidth) <= 0.5,
               abs(cached.key.width - library.gridLayoutWidth) <= 0.5,
               let idx = cached.indexByID[hoveredID],
               idx < cached.result.frames.count {
                let items = library.filteredAssets
                if idx < items.count {
                    let rawFrame = cached.result.frames[idx]
                    let frame = viewportRelative
                        ? rawFrame.offsetBy(
                            dx: NativeGridDocumentView.padX,
                            dy: NativeGridDocumentView.padY - dragController.scrollOffsetY
                        )
                        : rawFrame
                    let item = items[idx]
                    let isSelected = selectedIDs.contains(hoveredID)
                    let mosaicRole: Int? = (mode == .mosaic && idx < cached.tileRoles.count)
                        ? cached.tileRoles[idx]
                        : nil
                    let target = playTarget(item: item, frame: frame)
                    let _ = { hoverPlay = target }()

                    if let target {
                        // Hovered animated card: its live frames sit over the still card (one card at a time),
                        // with the selection ring and name bar redrawn on top when it's selected.
                        GridAnimatedFrameView(
                            controller: library.hoverController,
                            id: target.id,
                            badge: item.badgeText,
                            name: isSelected ? library.displayName(for: item) : nil,
                            isSelected: isSelected,
                            nameTrailing: mosaicRole != nil ? SizeStepMetrics.totalWidth : 0
                        )
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                    }

                    if !isSelected {
                        ZStack(alignment: .bottomLeading) {
                            VStack {
                                Spacer()
                                HStack(spacing: 8) {
                                    Text(library.displayName(for: item))
                                        .font(StudioTheme.ui(11, weight: .medium))
                                        .foregroundStyle(StudioTheme.textPrimary)
                                        .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.trailing, mosaicRole != nil ? SizeStepMetrics.totalWidth : 0)
                                .padding(.top, 18)
                                .padding(.bottom, 8)
                                .background(
                                    LinearGradient(
                                        stops: [
                                            .init(color: Color.black.opacity(0.0), location: 0.0),
                                            .init(color: Color.black.opacity(0.56), location: 0.52),
                                            .init(color: Color.black.opacity(0.84), location: 1.0)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                            }
                        }
                        .frame(width: frame.width, height: frame.height)
                        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                                .stroke(Color.white.opacity(0.16), lineWidth: 1)
                        )
                        .overlay(alignment: .bottomTrailing) {
                            if let role = mosaicRole {
                                HStack(spacing: SizeStepMetrics.spacing) {
                                    SizeStepButton(symbol: "minus", enabled: role > 0, hovered: hoveredStep == -1)
                                    SizeStepButton(symbol: "plus", enabled: role < 2, hovered: hoveredStep == 1)
                                }
                                .padding(.trailing, SizeStepMetrics.trailing)
                                .padding(.bottom, SizeStepMetrics.bottom)
                            }
                        }
                        .offset(x: frame.minX, y: frame.minY)
                    } else if let role = mosaicRole {
                        Color.clear
                            .frame(width: frame.width, height: frame.height)
                            .overlay(alignment: .bottomTrailing) {
                                HStack(spacing: SizeStepMetrics.spacing) {
                                    SizeStepButton(symbol: "minus", enabled: role > 0, hovered: hoveredStep == -1)
                                    SizeStepButton(symbol: "plus", enabled: role < 2, hovered: hoveredStep == 1)
                                }
                                .padding(.leading, 18)
                                .padding(.trailing, SizeStepMetrics.trailing)
                                .padding(.top, 4)
                                .padding(.bottom, SizeStepMetrics.bottom)
                                .background(
                                    LinearGradient(
                                        stops: [
                                            .init(color: Color.black.opacity(0.0), location: 0.0),
                                            .init(color: Color.black.opacity(0.78), location: 0.34),
                                            .init(color: Color.black.opacity(0.88), location: 1.0)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                            }
                            .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard).inset(by: 1))
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            let drag = dragController
            library.hoverController.isScrolling = { [weak drag] in drag?.isScrollingActively ?? false }
        }
        .onDisappear {
            library.hoverController.hoverChanged(to: nil)
        }
        .onChange(of: hoverPlay, initial: true) { _, newTarget in
            library.hoverController.hoverChanged(to: newTarget)
        }
    }
}

/// The small format/duration badge in a card's top-right corner (also drawn over a playing animation).
struct CardFormatBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(StudioTheme.mono(10, weight: .medium))
            .foregroundStyle(StudioTheme.textPrimary)
            .padding(StudioTheme.pillSmall)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.black.opacity(0.72))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
                    )
            )
            .padding(8)
    }
}

/// Live frames of the one playing hovered card. Only this small view watches the frame clock, so
/// playback never re-evaluates `GridHoverOverlay` or `GridContent`. Draws nothing until the first
/// frame is decoded (the still card shows through) and again once playback stops.
struct GridAnimatedFrameView: View {
    let controller: AnimatedHoverController
    let id: String
    let badge: String?
    /// Set only for a selected card, whose own name bar and ring would otherwise be covered.
    let name: String?
    let isSelected: Bool
    let nameTrailing: CGFloat

    var body: some View {
        if controller.playingID == id, let frame = controller.frame {
            ZStack(alignment: .topTrailing) {
                // Opaque grid colour under each frame: see-through areas would otherwise show the still
                // card underneath (a ghost of the first frame), so cover it with what a transparent still shows.
                StudioTheme.bgCanvas
                    .overlay {
                        Image(decorative: frame, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                if let badge {
                    CardFormatBadge(text: badge)
                }
                if let name {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Text(name)
                                .font(StudioTheme.ui(11, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .padding(.trailing, nameTrailing)
                        .padding(.top, 18)
                        .padding(.bottom, 8)
                        .background(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.black.opacity(0.0), location: 0.0),
                                    .init(color: Color.black.opacity(0.56), location: 0.52),
                                    .init(color: Color.black.opacity(0.84), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                        .stroke(StudioTheme.accentFocus, lineWidth: 2)
                }
            }
        }
    }
}

/// Single overlay over AssetGalleryLayout drawing the empty slot the carried tile was picked up from.
/// No target highlight: the landing spot is computed silently and only used for the drop glide.
struct GridDragOverlay: View {
    let controller: GridDragController

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let src = controller.sourceFrame {
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .strokeBorder(StudioTheme.borderStrong, lineWidth: 1)
                    .frame(width: src.width, height: src.height)
                    .offset(x: src.minX, y: src.minY)
            }
            ForEach(Array(controller.companionSourceFrames.enumerated()), id: \.offset) { _, frame in
                RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                    .strokeBorder(StudioTheme.borderStrong, lineWidth: 1)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
            }

        }
        .allowsHitTesting(false)
    }
}

/// Native AppKit drag source & click handler:
/// - Single click: instant 0ms selection
/// - Double click: opens Lightbox
/// - Control-click: passes through to context menu
/// - Drag inside window: 1:1 full-size tile snapshot at exact tile bounds
/// - Drag outside window (Finder, Desktop, Figma, Slack, etc.): swaps to compact thumbnail preview with `.copy` ONLY
/// Where the Mosaic − and + buttons sit in a card's name bar (bottom-right). Shared by the drawing and
/// the card's click handling, so a click lands on exactly the button you see.
enum SizeStepMetrics {
    static let size: CGFloat = 20
    static let spacing: CGFloat = 3
    static let trailing: CGFloat = 5
    static let bottom: CGFloat = 4
    static var totalWidth: CGFloat { size * 2 + spacing + trailing }

    /// -1 for −, 1 for +, nil elsewhere. `point` is measured from the card's top-left. The hit area is a
    /// little larger than the drawn circle.
    static func step(at point: CGPoint, cardSize: CGSize) -> Int? {
        let slop: CGFloat = 2
        let top = cardSize.height - bottom - size - slop
        guard point.y >= top, point.y <= cardSize.height else { return nil }
        let plusLeft = cardSize.width - trailing - size
        let minusLeft = plusLeft - spacing - size
        if point.x >= plusLeft - slop, point.x <= cardSize.width { return 1 }
        if point.x >= minusLeft - slop, point.x < plusLeft - slop { return -1 }
        return nil
    }
}

/// One of the Mosaic − and + buttons: a small circle in the name bar.
struct SizeStepButton: View {
    let symbol: String
    let enabled: Bool
    let hovered: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(enabled ? StudioTheme.textPrimary : StudioTheme.textMuted.opacity(0.45))
            .frame(width: SizeStepMetrics.size, height: SizeStepMetrics.size)
            .background(Circle().fill(Color.white.opacity(enabled && hovered ? 0.26 : 0.12)))
            .animation(.easeOut(duration: 0.1), value: hovered)
    }
}
