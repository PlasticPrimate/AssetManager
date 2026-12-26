import AppKit
import AVKit
import SwiftUI

struct LightboxView: View {
    let asset: AssetItem
    @Bindable var library: LibraryStore

    @ViewState var previewImage: NSImage?
    @ViewState var fullImage: NSImage?
    @ViewState var loadedAssetID: String?
    @ViewState var showDelayedSpinner: Bool = false
    @ViewState var player: AVPlayer?
    @ViewState var videoUnsupported: Bool = false
    @ViewState var zoomScale: Double = 1.0
    @ViewState var isSlidingZoom: Bool = false
    @ViewState var isChromeless: Bool = false
    @ViewState var isEditBarVisible: Bool = false
    @ViewState var isCropping: Bool = false
    @ViewState var lastToolMode: Int = 0
    @ViewState var wasToolBarShown: Bool = false
    @ViewState var brightness: Double = 0.0
    @ViewState var contrast: Double = 1.0
    @ViewState var saturation: Double = 1.0
    @ViewState var rotationDegrees: Double = 0.0
    @ViewState var cropRect: CGRect = CropGeometry.full
    @ViewState var cropAspectPreset: CropAspectPreset = .free
    @ViewState var cropAspectPortrait: Bool = false
    @ViewState var isSavingCrop: Bool = false
    @ViewState var isStageReady: Bool = false
    @ViewState var isOpeningChromeReady: Bool = false
    @ViewState var isTopBarContentVisible: Bool = false
    @ViewState var preloadTask: Task<Void, Never>?
    @ViewState var pdfController = PDFReaderController()
    @ViewState var lastReportedPDFZoom: Double?
    @ViewState var svgBackground: SVGViewerBackground = .stored
    @ViewState var narrowLightboxWidth: CGFloat? = nil

    private nonisolated static let paneClampThreshold: CGFloat = 1060

    init(asset: AssetItem, library: LibraryStore) {
        self.asset = asset
        self.library = library
        // Synchronously adopt RAM-hot viewer image so Frame 1 of open never triggers redundant
        // `@ViewState` invalidations while HeroZoom is launching.
        if asset.mediaType == .image {
            if let hot = ThumbnailCache.shared.syncFullImage(for: asset) {
                _fullImage = SwiftUI.State(initialValue: hot)
                _loadedAssetID = SwiftUI.State(initialValue: asset.id)
            } else if let ramThumb = ThumbnailCache.shared.syncPreviewImage(for: asset) {
                _previewImage = SwiftUI.State(initialValue: ramThumb)
                _loadedAssetID = SwiftUI.State(initialValue: asset.id)
            }
        } else if asset.isPDF {
            let ctrl = PDFReaderController()
            // Start the PDF sidebar already open on Frame 0 for multi-page PDFs so `stage` immediately
            // has its final width and HeroZoom lands on the exact Page 1 rect (zero post-open jump).
            if (asset.pageCount ?? 0) > 1 {
                ctrl.isSidebarVisible = true
            }
            _pdfController = SwiftUI.State(initialValue: ctrl)
            if let cover = ThumbnailCache.shared.syncPreviewImage(for: asset)
                ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset) {
                _previewImage = SwiftUI.State(initialValue: cover)
                _loadedAssetID = SwiftUI.State(initialValue: asset.id)
            }
        }
    }

    var isHeroFlying: Bool {
        library.heroHiddenID == asset.id || library.pendingHeroOpen?.assetID == asset.id
    }

    /// True while `ZoomableImageScrollView` is deferred until the open spring is ~99.5% settled:
    /// keeps the exact stage geometry mounted so `beginHeroOpen` targets 0.0px alignment without
    /// dropping frames during the visible glide.
    var deferStageMount: Bool {
        !isStageReady && (library.heroZoom?.isOpening == true || library.pendingHeroOpen != nil)
    }

    var deferHeavyOpenChrome: Bool {
        !isOpeningChromeReady && (library.heroZoom?.isOpening == true || library.pendingHeroOpen != nil)
    }

    var isHeroOpening: Bool {
        library.heroZoom?.isOpening == true || library.pendingHeroOpen != nil
    }

    private static let homeDirPath = FileManager.default.homeDirectoryForCurrentUser.path

    var displayPath: (folder: String, file: String) {
        let parent = asset.url.deletingLastPathComponent().path
            .replacingOccurrences(of: Self.homeDirPath, with: "~")
        return (parent, library.displayName(for: asset))
    }

    private static var filmstripChromeTransition: AnyTransition {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .opacity }
        return .opacity.combined(with: .offset(y: 28))
    }

    private var isClosingViewer: Bool {
        library.lightboxAssetID == nil
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 0) {
                if asset.isPDF && !isChromeless && pdfController.isSidebarVisible {
                    PDFSidebarView(
                        controller: pdfController,
                        library: library,
                        deferThumbRender: isHeroOpening
                    )
                    .opacity(isClosingViewer ? 0 : (isTopBarContentVisible ? 1 : 0))
                    .animation(
                        HeroZoom.ChromeTiming.topBarDissolve(showing: !isClosingViewer),
                        value: isClosingViewer
                    )
                    .zIndex(6)
                    .transition(StudioMotion.shouldReduceMotion ? .opacity : .move(edge: .leading))
                }

                VStack(spacing: 0) {
                    if !isChromeless {
                        topBar
                            .zIndex(5)
                            .transition(.opacity)
                    }

                // Single continuous darkroom background shared by the stage and transparent filmstrip
                // (never duplicated behind topBar or inside stageGeo, so exiting never splits into uneven opacity bands).
                VStack(spacing: 0) {
                    // Main Stage + Optional Inspector
                    HStack(spacing: 0) {
                        GeometryReader { stageGeo in
                            ZStack {
                                Color.clear

                                if !deferStageMount {
                                    mediaStage(in: stageGeo.size)
                                        // Hidden while the zoom flies in or out; the flying copy stands in for it.
                                        // Never animate this opacity or insertion so handoff never dips dark.
                                        .opacity(isHeroFlying ? 0 : 1)
                                        .transition(.identity)
                                        .animation(nil, value: isHeroFlying)
                                        .animation(nil, value: deferStageMount)
                                }

                                // Subtle Left / Right Navigation Chevrons (photos/videos only — PDFs are a self-contained reader)
                                if !asset.isPDF && !isChromeless && !isCropping {
                                    let hideChevrons = isClosingViewer || deferHeavyOpenChrome
                                    HStack {
                                        navButton("chevron.left") {
                                            library.endHeroZoomNow()
                                            library.stepLightbox(by: -1)
                                        }
                                        Spacer()
                                        navButton("chevron.right") {
                                            library.endHeroZoomNow()
                                            library.stepLightbox(by: 1)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .opacity(hideChevrons ? 0 : 1)
                                    .animation(
                                        isClosingViewer
                                            ? .easeOut(duration: HeroZoom.ChromeTiming.navChevronCloseDuration)
                                            : HeroZoom.ChromeTiming.openFlightAnimation,
                                        value: hideChevrons
                                    )
                                    .transition(.opacity)
                                }
                            }
                            .frame(width: stageGeo.size.width, height: stageGeo.size.height)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stage in
                                if let prev = library.lightboxStageFrame,
                                   library.heroZoom?.isAnimated == true,
                                   abs(prev.width - stage.width) > 1 || abs(prev.height - stage.height) > 1 || abs(prev.minX - stage.minX) > 1 {
                                    library.endHeroZoomNow()
                                }
                                library.lightboxStageFrame = stage
                                library.beginHeroOpen(stage: stage)
                            }
                            .onChange(of: library.pendingHeroOpen?.id) { _, _ in
                                if let stage = library.lightboxStageFrame {
                                    library.beginHeroOpen(stage: stage)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if !isChromeless && library.isInspectorVisible {
                            let pdfSidebarWidth: CGFloat = (asset.isPDF && pdfController.isSidebarVisible)
                                ? min(280, max(210, library.sidebarWidth))
                                : 0
                            InspectorPaneHost(
                                library: library,
                                narrowWindowWidth: narrowLightboxWidth,
                                leadingSidebarWidth: pdfSidebarWidth
                            )
                            .zIndex(2)
                            .transition(StudioMotion.shouldReduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                        }
                    }
                    .animation(StudioMotion.easeOut(duration: 0.16), value: library.isInspectorVisible)

                    // Centered, Preloaded Bottom Filmstrip (hidden on PDFs so the reader gets full vertical height;
                    // PDFs use the left Pages / Contents / Files sidebar instead).
                    // Mounted invisibly at Frame 0 so ScrollViewReader pre-centers cleanly, then glides up
                    // on the exact same critically damped spring as HeroZoom so image and filmstrip land together.
                    if !isChromeless && !asset.isPDF {
                        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                        let hideFilmstrip = isClosingViewer || deferHeavyOpenChrome
                        let filmstripOffsetY: CGFloat = reduceMotion
                            ? 0
                            : (isClosingViewer
                                ? HeroZoom.ChromeTiming.filmstripCloseOffset
                                : (deferHeavyOpenChrome ? HeroZoom.ChromeTiming.filmstripOpenOffset : 0))
                        let showsBottomToolBar = (isCropping || isEditBarVisible) && asset.mediaType == .image && !asset.isSVG
                        let filmstripHandoffAnimation: Animation = reduceMotion
                            ? .easeOut(duration: 0.10)
                            : (showsBottomToolBar
                                ? .timingCurve(0.23, 1, 0.32, 1, duration: 0.08)
                                : .timingCurve(0.23, 1, 0.32, 1, duration: 0.14).delay(0.04))
                        ZStack {
                            Color.clear
                            filmstripView
                                // Stable view identity: always composite the 68pt strip directly so HeroZoom
                                // landing and Crop/Edit toggles never tear down and recreate the ScrollView.
                                .compositingGroup()
                                .opacity(showsBottomToolBar ? 0 : 1)
                                .animation(filmstripHandoffAnimation, value: showsBottomToolBar)
                                .offset(y: filmstripOffsetY)
                                .opacity(hideFilmstrip ? 0 : 1)
                                .animation(
                                    isClosingViewer
                                        ? HeroZoom.ChromeTiming.filmstripCloseAnimation
                                        : HeroZoom.ChromeTiming.openFlightAnimation,
                                    value: hideFilmstrip
                                )
                                .allowsHitTesting(!showsBottomToolBar && !hideFilmstrip)

                            if asset.mediaType == .image && !asset.isSVG {
                                let activeToolMode: Int? = isCropping ? 1 : (isEditBarVisible ? 0 : nil)
                                let displayedToolMode = activeToolMode ?? lastToolMode
                                let editActive = displayedToolMode == 0
                                let cropActive = displayedToolMode == 1
                                let swapWidthAnimation: Animation? = (wasToolBarShown && !reduceMotion)
                                    ? .timingCurve(0.77, 0, 0.175, 1, duration: 0.2)
                                    : nil
                                let innerFadeOut: Animation? = wasToolBarShown
                                    ? (reduceMotion ? .easeOut(duration: 0.10) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.08))
                                    : nil
                                let innerFadeIn: Animation? = wasToolBarShown
                                    ? (reduceMotion ? .easeOut(duration: 0.10) : .timingCurve(0.23, 1, 0.32, 1, duration: 0.14).delay(0.04))
                                    : nil
                                let barHandoffAnimation: Animation = reduceMotion
                                    ? .easeOut(duration: 0.10)
                                    : (showsBottomToolBar
                                        ? .timingCurve(0.23, 1, 0.32, 1, duration: 0.14).delay(0.04)
                                        : .timingCurve(0.23, 1, 0.32, 1, duration: 0.08))

                                LightboxToolSwapLayout(activeIndex: displayedToolMode) {
                                    quickEditBar
                                        .opacity(editActive ? 1 : 0)
                                        .animation(editActive ? innerFadeIn : innerFadeOut, value: displayedToolMode)
                                        .allowsHitTesting(showsBottomToolBar && editActive)
                                        .disabled(!(showsBottomToolBar && editActive))
                                        .accessibilityHidden(!showsBottomToolBar || !editActive)

                                    cropBar
                                        .opacity(cropActive ? 1 : 0)
                                        .animation(cropActive ? innerFadeIn : innerFadeOut, value: displayedToolMode)
                                        .allowsHitTesting(showsBottomToolBar && cropActive)
                                        .disabled(!(showsBottomToolBar && cropActive))
                                        .accessibilityHidden(!showsBottomToolBar || !cropActive)
                                }
                                .modifier(LightboxToolBarContainerModifier())
                                .animation(swapWidthAnimation, value: displayedToolMode)
                                .padding(.horizontal, 12)
                                .opacity(showsBottomToolBar ? 1 : 0)
                                .animation(barHandoffAnimation, value: showsBottomToolBar)
                                .allowsHitTesting(showsBottomToolBar)
                                .disabled(!showsBottomToolBar)
                                .accessibilityHidden(!showsBottomToolBar)
                            }
                        }
                        .frame(height: 68)
                        .clipped()
                        .transition(Self.filmstripChromeTransition)
                    }
                }
                    .background(isHeroOpening ? Color.clear : StudioTheme.bgDarkroom)
                    .animation(nil, value: isHeroOpening)
                }
            }
            .background(asset.isPDF && !isHeroOpening ? StudioTheme.bgCanvas : Color.clear)
            .animation(nil, value: isHeroOpening)

            if asset.isPDF && !isChromeless {
                LightboxPDFViewModeOverlay(controller: pdfController)
                    .zIndex(25)
            }

            // Quiet X button in the exact top-right slot where Info sat during Total Full Screen
            if isChromeless {
                StudioToolbarIconButton(isActive: false) {
                    setChromeless(false)
                } icon: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .medium))
                }
                .studioTooltip("Exit Full Screen", shortcut: "Esc", alignment: .trailing)
                .padding(.top, 11)
                .padding(.trailing, 16)
                .zIndex(5)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat?.self) { geo in
            let w = geo.size.width
            return w < Self.paneClampThreshold ? w : nil
        } action: { newWidth in
            narrowLightboxWidth = newWidth
        }
        .task {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                isTopBarContentVisible = true
            } else {
                withAnimation(HeroZoom.ChromeTiming.topBarDissolve(showing: true, reduceMotion: false)) {
                    isTopBarContentVisible = true
                }
            }
            guard isHeroOpening else {
                isStageReady = true
                isOpeningChromeReady = true
                return
            }
            // If HeroZoom already launched before `.task` started, launch the filmstrip & chevrons now.
            if library.heroZoom?.isAnimated == true && !isOpeningChromeReady {
                isOpeningChromeReady = true
            }
            // Wait until the spring flight is ~99.5% settled before mounting heavy
            // ZoomableImageScrollView alone (with animations disabled so handoff never dips dark
            // and never drops a frame while the image is still visibly gliding).
            try? await Task.sleep(for: .milliseconds(HeroZoom.ChromeTiming.stageMountDelayMs))
            guard !Task.isCancelled else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) {
                isStageReady = true
            }
            if !isOpeningChromeReady {
                isOpeningChromeReady = true
            }
        }
        .onChange(of: library.heroZoom?.isAnimated == true) { _, isAnimated in
            // Fallback path when waiting for `beginHeroOpen`: launch filmstrip on lift-off commit.
            if isAnimated && !isOpeningChromeReady {
                isOpeningChromeReady = true
            }
        }
        .onChange(of: isChromeless, initial: true) { _, value in
            library.lightboxIsChromeless = value
        }
        .onChange(of: pdfController.isSidebarVisible, initial: true) { _, visible in
            if asset.isPDF {
                library.isPDFSidebarVisible = visible
            }
        }
        .onChange(of: abs(zoomScale - 1) > 0.01 || isCropping || rotationDegrees.truncatingRemainder(dividingBy: 360) != 0,
                  initial: true) { _, value in
            library.lightboxBlocksZoomBack = value
        }
        .onChange(of: isCropping, initial: true) { _, value in
            library.isLightboxCropping = value
            if value { lastToolMode = 1 }
            wasToolBarShown = (value || isEditBarVisible) && asset.mediaType == .image && !asset.isSVG
        }
        .onChange(of: isEditBarVisible, initial: true) { _, value in
            if value { lastToolMode = 0 }
            wasToolBarShown = (isCropping || value) && asset.mediaType == .image && !asset.isSVG
        }
        .task(id: asset.id) {
            preloadTask?.cancel()
            preloadTask = nil
            let targetID = asset.id
            if zoomScale != 1.0 { zoomScale = 1.0 }
            if isCropping { isCropping = false }
            if asset.isSVG, isEditBarVisible { isEditBarVisible = false } // no raster Quick Edit for vectors
            if isSavingCrop { isSavingCrop = false }
            if cropRect != CropGeometry.full { cropRect = CropGeometry.full }
            if cropAspectPreset != .free { cropAspectPreset = .free }
            if cropAspectPortrait { cropAspectPortrait = false }
            if brightness != 0.0 { brightness = 0.0 }
            if contrast != 1.0 { contrast = 1.0 }
            if saturation != 1.0 { saturation = 1.0 }
            if rotationDegrees != 0.0 { rotationDegrees = 0.0 }
            if showDelayedSpinner { showDelayedSpinner = false }
            if player != nil {
                player?.pause()
                player = nil
            }

            // Only show a spinner if we truly have no image after 300ms (Doherty Threshold)
            let spinnerTask = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled {
                    showDelayedSpinner = true
                }
            }
            defer { spinnerTask.cancel() }

            if asset.isPDF {
                fullImage = nil
                let ramCover = ThumbnailCache.shared.syncPreviewImage(for: asset)
                    ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
                if previewImage !== ramCover { previewImage = ramCover }
                loadedAssetID = targetID
                if let ramCover {
                    library.activeLightboxImage = (assetID: targetID, image: ramCover)
                } else {
                    library.activeLightboxImage = nil
                }
                if isEditBarVisible { isEditBarVisible = false }
                lastReportedPDFZoom = nil
                pdfController.onRelativeZoomChanged = { rel in
                    let clamped = min(12.0, max(0.5, rel))
                    lastReportedPDFZoom = clamped
                    if abs(zoomScale - clamped) > 0.001 {
                        zoomScale = clamped
                    }
                }
                registerActivePDFHooks()
                pdfController.load(
                    url: asset.url,
                    assetID: targetID,
                    dateModified: asset.dateModified,
                    expectedPageCount: asset.pageCount,
                    animateSidebarOpen: !isHeroOpening && !library.isSidebarVisible
                )
            } else {
                pdfController.onRelativeZoomChanged = nil
                pdfController.reset()
                clearActivePDFHooks()

                if asset.mediaType == .video {
                    fullImage = nil
                    videoUnsupported = false
                    previewImage = ThumbnailCache.shared.syncPreviewImage(for: asset)
                    loadedAssetID = targetID

                    let avAsset = AVURLAsset(url: asset.url)
                    let playable = (try? await avAsset.load(.isPlayable)) ?? false
                    guard !Task.isCancelled, library.lightboxAssetID == targetID else { return }

                    if playable {
                        let item = AVPlayerItem(asset: avAsset)
                        let avPlayer = AVPlayer(playerItem: item)
                        player = avPlayer
                        avPlayer.play()
                    } else {
                        videoUnsupported = true
                        if previewImage == nil {
                            previewImage = await ThumbnailCache.shared.thumbnail(for: asset, maxPixelSize: CGFloat(ThumbnailCache.largeTier), lane: .viewer)?.nsImage
                        }
                    }
                } else if asset.mediaType == .image {
                    // 1. Synchronous 0ms hit if already preloaded in RAM (avoid redundant @ViewState writes if init adopted it)
                    if let hot = ThumbnailCache.shared.syncFullImage(for: asset) {
                        if previewImage != nil { previewImage = nil }
                        if fullImage !== hot { fullImage = hot }
                        if loadedAssetID != targetID { loadedAssetID = targetID }
                        library.activeLightboxImage = (assetID: targetID, image: hot)
                    } else {
                        // 2. Synchronous RAM preview first, then local disk cache fallback
                        let ramThumb = ThumbnailCache.shared.syncPreviewImage(for: asset)
                        if let ramThumb {
                            if fullImage != nil { fullImage = nil }
                            if previewImage !== ramThumb { previewImage = ramThumb }
                            if loadedAssetID != targetID { loadedAssetID = targetID }
                            library.activeLightboxImage = (assetID: targetID, image: ramThumb)
                        } else {
                            let diskThumb = await ThumbnailCache.shared.cachedPreview(for: asset)?.nsImage
                            guard !Task.isCancelled else { return }
                            fullImage = nil
                            previewImage = diskThumb
                            loadedAssetID = targetID
                            if let diskThumb {
                                library.activeLightboxImage = (assetID: targetID, image: diskThumb)
                            }
                        }

                        // 2b. If we're currently showing a 560px grid preview, check local SSD for an already-saved
                        // crisp 1,600px preview in parallel (~8ms) so the photo sharpens instantly while the NAS
                        // streams the 3,200px original.
                        let needsLargePreviewUpgrade = ThumbnailCache.shared.cachedExactGridThumbnail(
                            for: asset, tier: ThumbnailCache.largeTier
                        ) == nil
                        let largeSSDTask: Task<Void, Never>? = needsLargePreviewUpgrade ? Task { @MainActor in
                            guard let crisp = await ThumbnailCache.shared.thumbnail(
                                for: asset, maxPixelSize: CGFloat(ThumbnailCache.largeTier),
                                lane: .viewer, generate: false, highPriority: true
                            )?.nsImage, !Task.isCancelled, loadedAssetID == targetID, fullImage == nil else { return }
                            var t = Transaction()
                            t.disablesAnimations = true
                            withTransaction(t) {
                                previewImage = crisp
                            }
                            library.activeLightboxImage = (assetID: targetID, image: crisp)
                            library.upgradeHeroZoomImage(for: targetID, image: crisp)
                        } : nil
                        defer { largeSSDTask?.cancel() }

                        // 3. Eagerly decode 3,200px full-res off main thread and swap immediately without animation
                        // (decoupled from HeroZoom so full-res display can never stall behind zoom state).
                        let decoded = await ThumbnailCache.shared.fullImage(for: asset)?.nsImage
                        largeSSDTask?.cancel()
                        guard !Task.isCancelled else { return }
                        if let decoded {
                            var t = Transaction()
                            t.disablesAnimations = true
                            withTransaction(t) {
                                fullImage = decoded
                            }
                            library.activeLightboxImage = (assetID: targetID, image: decoded)
                            library.upgradeHeroZoomImage(for: targetID, image: decoded)
                        } else if previewImage == nil {
                            let fallback = await ThumbnailCache.shared.thumbnail(for: asset, maxPixelSize: CGFloat(ThumbnailCache.largeTier), lane: .viewer)?.nsImage
                            fullImage = fallback
                            if let fallback {
                                library.activeLightboxImage = (assetID: targetID, image: fallback)
                            }
                        }
                    }
                } else {
                    if let ramThumb = ThumbnailCache.shared.syncPreviewImage(for: asset) {
                        previewImage = ramThumb
                    } else {
                        previewImage = await ThumbnailCache.shared.cachedPreview(for: asset)?.nsImage
                    }
                    fullImage = nil
                    loadedAssetID = targetID
                    let rendered = await ThumbnailCache.shared.thumbnail(for: asset, maxPixelSize: CGFloat(ThumbnailCache.largeTier), lane: .viewer)?.nsImage
                    guard !Task.isCancelled else { return }
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        fullImage = rendered
                    }
                    if let rendered {
                        library.activeLightboxImage = (assetID: targetID, image: rendered)
                    }
                }
            }

            // Cancel spinner immediately once the active asset finishes loading (before the post-flight
            // neighbor preload sleep) so `showDelayedSpinner` never fires mid-glide at +300ms.
            spinnerTask.cancel()

            // Self-contained PDF reader: hides the filmstrip and uses Left/Right for PDF pages, not
            // adjacent folder files, so skip folder-neighbor and filmstrip preloading completely.
            if asset.isPDF { return }

            // Never compete with the spring open flight on either local or NAS folders:
            // wait until the flight has landed before warming neighbors.
            if library.heroZoom != nil || library.pendingHeroOpen != nil {
                try? await Task.sleep(for: .milliseconds(HeroZoom.ChromeTiming.neighborPreloadDelayMs))
                guard !Task.isCancelled else { return }
            }
            preloadNeighbors()
        }
        .onChange(of: zoomScale) { _, newScale in
            guard asset.isPDF else { return }
            if let reported = lastReportedPDFZoom, abs(reported - newScale) < 0.001 {
                lastReportedPDFZoom = nil
                return
            }
            lastReportedPDFZoom = nil
            if isSlidingZoom {
                pdfController.updateLiveZoomDrag(relativeScale: newScale)
            } else {
                pdfController.setRelativeZoom(newScale)
            }
        }
        .onDisappear {
            // Only clear stage frame if no replacement Lightbox is already active (prevents rapid close->open race).
            if library.lightboxAssetID == nil {
                library.lightboxStageFrame = nil
                library.activeLightboxImage = nil
                library.isLightboxCropping = false
            }
            if library.lightboxAssetID == nil || library.lightboxAsset?.isPDF != true {
                clearActivePDFHooks()
            }
            pdfController.onRelativeZoomChanged = nil
            pdfController.reset()
            preloadTask?.cancel()
            preloadTask = nil
            player?.pause()
            player = nil
        }
        .onChange(of: library.lightboxZoomTrigger) { _, _ in
            guard asset.mediaType != .video, !isCropping else { return }
            adjustZoom(stepIn: library.pendingLightboxZoomDelta > 0)
        }
        .background {
            // Reliable window-wide shortcuts for Lightbox (both normal and Total Full Screen)
            Group {
                Button("") {
                    if asset.isPDF && pdfController.isPageJumpEditing {
                        pdfController.setPageJumpEditing(false)
                    } else if asset.isPDF && pdfController.isSearchVisible {
                        pdfController.closeSearch()
                    } else if asset.isPDF && pdfController.isViewModeMenuOpen {
                        pdfController.isViewModeMenuOpen = false
                    } else if isCropping {
                        guard !isSavingCrop else { return }
                        withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                            isCropping = false
                        }
                        cropRect = CropGeometry.full
                        cropAspectPreset = .free
                        cropAspectPortrait = false
                    } else if isEditBarVisible {
                        withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                            isEditBarVisible = false
                        }
                    } else if isChromeless {
                        setChromeless(false)
                    } else {
                        library.closeLightbox()
                    }
                }
                .keyboardShortcut(.escape, modifiers: [])

                if isCropping {
                    Button("") {
                        guard isCropping, !isSavingCrop else { return }
                        saveCroppedCopy()
                    }
                    .keyboardShortcut(.return, modifiers: [])
                }

                if !asset.isPDF {
                    Button("") {
                        guard !isCropping else { return }
                        library.endHeroZoomNow()
                        library.stepLightbox(by: -1)
                    }
                    .keyboardShortcut(.leftArrow, modifiers: [])

                    Button("") {
                        guard !isCropping else { return }
                        library.endHeroZoomNow()
                        library.stepLightbox(by: 1)
                    }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                }

                Button("") {
                    guard asset.mediaType != .video, !isCropping else { return }
                    adjustZoom(stepIn: true)
                }
                .keyboardShortcut("=", modifiers: .control)

                Button("") {
                    guard asset.mediaType != .video, !isCropping else { return }
                    adjustZoom(stepIn: true)
                }
                .keyboardShortcut("+", modifiers: .control)

                Button("") {
                    guard asset.mediaType != .video, !isCropping else { return }
                    adjustZoom(stepIn: false)
                }
                .keyboardShortcut("-", modifiers: .control)

                Button("") {
                    guard asset.mediaType != .video, !isCropping else { return }
                    withAnimation(.easeOut(duration: 0.18)) {
                        zoomScale = 1.0
                    }
                }
                .keyboardShortcut("0", modifiers: .control)
            }
            .hidden()
        }
    }

    private func registerActivePDFHooks() {
        let controller = pdfController
        library.activePDFCopySelectedText = {
            controller.copySelectedText()
        }
        library.activePDFOpenSearch = {
            if isChromeless {
                setChromeless(false)
            }
            controller.openSearch()
        }
        library.activePDFDismissSearch = {
            if controller.isPageJumpEditing {
                controller.setPageJumpEditing(false)
                return true
            }
            if controller.isSearchVisible {
                controller.closeSearch()
                return true
            }
            if controller.isViewModeMenuOpen {
                controller.isViewModeMenuOpen = false
                return true
            }
            return false
        }
        library.activePDFHasInputFocus = {
            controller.isPDFInputFocused()
        }
        library.activePDFToggleSidebar = {
            controller.toggleSidebar()
        }
        library.activePDFStepPage = { delta in
            controller.stepPage(by: delta)
        }
        let currentAsset = asset
        let lib = library
        library.activePDFCloseSnapshot = {
            let cover = (lib.activeLightboxImage?.assetID == currentAsset.id ? lib.activeLightboxImage?.image : nil)
                ?? ThumbnailCache.shared.syncPreviewImage(for: currentAsset)
                ?? lib.drag.displayedImages[currentAsset.id]
                ?? ThumbnailCache.shared.cachedMicroThumbnail(for: currentAsset)
            let pageSize: CGSize? = {
                if let w = currentAsset.pixelWidth, let h = currentAsset.pixelHeight, w > 0, h > 0 {
                    return CGSize(width: CGFloat(w), height: CGFloat(h))
                }
                return nil
            }()
            return controller.heroCloseSnapshot(
                fallbackCover: cover,
                stageFrame: lib.lightboxStageFrame,
                pageSizeFallback: pageSize
            )
        }
    }

    private func clearActivePDFHooks() {
        library.activePDFCopySelectedText = nil
        library.activePDFOpenSearch = nil
        library.activePDFDismissSearch = nil
        library.activePDFHasInputFocus = nil
        library.activePDFToggleSidebar = nil
        library.activePDFStepPage = nil
        library.activePDFCloseSnapshot = nil
    }

    func setChromeless(_ active: Bool) {
        library.endHeroZoomNow()
        if active {
            pdfController.isViewModeMenuOpen = false
            pdfController.isPageJumpEditing = false
            if pdfController.isSearchVisible {
                pdfController.closeSearch()
            }
        }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            isChromeless = active
        }
    }

    /// Multiplicative zoom so every key press feels perceptually identical from 50% to 1200%.
    func adjustZoom(stepIn: Bool) {
        let factor = stepIn ? 1.18 : (1.0 / 1.18)
        let next = min(12.0, max(0.5, zoomScale * factor))
        let snapped = abs(next - 1.0) < 0.05 ? 1.0 : next
        if asset.isPDF {
            zoomScale = snapped
        } else {
            withAnimation(.easeOut(duration: 0.16)) {
                zoomScale = snapped
            }
        }
    }

    /// Logarithmic slider binding so dragging feels uniform and snag-free across 50%–100%–400%–1200%.
    /// Gentle 100% snapping runs only on drag release (matching trackpad pinch) so passing 100% never catches.
    var logZoomBinding: Binding<Double> {
        Binding(
            get: { log2(max(0.5, min(12.0, zoomScale))) },
            set: { newLog in
                let raw = pow(2.0, newLog)
                zoomScale = min(12.0, max(0.5, raw))
            }
        )
    }

    // MARK: - Top Bar (Matches Home Screen 46pt Unified Chrome)

    var topBar: some View {
        HStack(spacing: 12) {
            // Match MainTopToolbarView: when the PDF sidebar is open, < Back + title start right past
            // the sidebar edge; when closed, leave room for traffic lights + pinned sidebar toggle.
            if asset.isPDF {
                if !pdfController.isSidebarVisible {
                    Spacer().frame(width: max(0, library.topBarLeadingClearance - 8))
                }
            } else if !library.isWindowFullScreen {
                Spacer().frame(width: 68)
            }

            StudioToolbarIconButton(isActive: false, width: 28, height: 26) {
                library.closeLightbox()
            } icon: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .studioTooltip("Back to Library", shortcut: "Esc", alignment: .leading)

            // File Path Breadcrumb
            let path = displayPath
            // Same gap around "/" as the main top-bar trail (no hover cushion here, so the bare text gap).
            HStack(spacing: BreadcrumbCrumb.textGap) {
                Text(path.folder)
                    .font(StudioTheme.mono(11.5))
                    .foregroundStyle(StudioTheme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .layoutPriority(-1)
                Text("/")
                    .font(StudioTheme.mono(11.5))
                    .foregroundStyle(StudioTheme.textMuted)
                Text(path.file)
                    .font(StudioTheme.ui(13, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            .layoutPriority(-1)

            Spacer(minLength: 16)

            // Right Controls: Identical bare icons & spacing to the canvas top bar
            HStack(spacing: 8) {
                if asset.mediaType == .image || asset.isPDF {
                    HStack(spacing: 7) {
                        if isSlidingZoom || abs(zoomScale - 1.0) > 0.015 {
                            LightboxZoomResetButton(zoomScale: zoomScale) {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    zoomScale = 1.0
                                }
                            }
                            .transition(.opacity)
                        }

                        MarkFreeZoomSlider(
                            value: logZoomBinding,
                            range: -1.0...log2(12.0),
                            onEditingChanged: { editing in
                                if asset.isPDF {
                                    if editing {
                                        pdfController.beginLiveZoomDrag()
                                    } else {
                                        let finalScale = abs(zoomScale - 1.0) < 0.03 ? 1.0 : zoomScale
                                        pdfController.finishLiveZoomDrag(finalRelativeScale: finalScale)
                                    }
                                }
                                withAnimation(.easeOut(duration: 0.12)) {
                                    isSlidingZoom = editing
                                    if !editing, abs(zoomScale - 1.0) < 0.03 {
                                        zoomScale = 1.0
                                    }
                                }
                            },
                            onDoubleClick: {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    zoomScale = 1.0
                                }
                            }
                        )
                        .controlSize(.mini) // same size class as the grid's slider (SwiftUI passes this down)
                        .frame(width: 88)
                        .help("Zoom (\(Int((zoomScale * 100).rounded()))%) — Double-click to reset to 100%")
                    }
                    .padding(.trailing, 8)
                    .animation(.easeOut(duration: 0.12), value: isSlidingZoom || abs(zoomScale - 1.0) > 0.015)
                }

                if asset.isPDF {
                    LightboxPDFTopControls(controller: pdfController)
                } else if asset.isSVG {
                    // Vector SVGs: background behind the drawing instead of raster Edit/Crop.
                    toolbarIconButton(
                        svgBackground.symbolName,
                        isActive: false,
                        tooltip: "Background: \(svgBackground.title) (click for \(svgBackground.next.title))"
                    ) {
                        svgBackground = svgBackground.next
                        SVGViewerBackground.stored = svgBackground
                    }
                } else if asset.mediaType == .image {
                    toolbarIconButton(
                        "slider.horizontal.3",
                        isActive: isEditBarVisible,
                        tooltip: "Quick Edit & Adjustments"
                    ) {
                        withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                            if isCropping {
                                isCropping = false
                                cropRect = CropGeometry.full
                                cropAspectPreset = .free
                                cropAspectPortrait = false
                            }
                            isEditBarVisible.toggle()
                        }
                    }

                    toolbarIconButton(
                        "crop",
                        isActive: isCropping,
                        tooltip: "Crop Image"
                    ) {
                        withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                            if isEditBarVisible {
                                isEditBarVisible = false
                            }
                            isCropping.toggle()
                            if isCropping {
                                zoomScale = 1.0
                                cropRect = CropGeometry.full
                                cropAspectPreset = .free
                                cropAspectPortrait = false
                            }
                        }
                    }
                }

                toolbarIconButton(
                    "info.circle",
                    isActive: library.isInspectorVisible,
                    tooltip: library.isInspectorVisible ? "Hide Inspector" : "Show Inspector",
                    shortcut: "I"
                ) {
                    withAnimation(StudioMotion.easeOut(duration: 0.16)) {
                        library.isInspectorVisible.toggle()
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        // Staggered dissolve: clears out fast on close (0.07s) and fades in after library bar clears (0.06s delay).
        .opacity(isClosingViewer ? 0 : (isTopBarContentVisible ? 1 : 0))
        .animation(
            HeroZoom.ChromeTiming.topBarDissolve(showing: !isClosingViewer),
            value: isClosingViewer
        )
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    // MARK: - Quick Edit Bar (Matches Docked Studio Dark Crop Bar Visually)

    var quickEditBar: some View {
        let isModified = abs(brightness) > 0.001
            || abs(contrast - 1.0) > 0.001
            || abs(saturation - 1.0) > 0.001
            || Int(rotationDegrees.rounded()) % 360 != 0

        return ViewThatFits(in: .horizontal) {
            quickEditBarContent(
                isModified: isModified,
                sliderGroupSpacing: 12,
                sliderLabelSpacing: 8,
                outerSpacing: 8,
                actionSpacing: 8,
                openEditorTitle: "Open in Editor"
            )
            quickEditBarContent(
                isModified: isModified,
                sliderGroupSpacing: 8,
                sliderLabelSpacing: 4,
                outerSpacing: 6,
                actionSpacing: 6,
                openEditorTitle: "Editor"
            )
        }
    }

    private func quickEditBarContent(
        isModified: Bool,
        sliderGroupSpacing: CGFloat,
        sliderLabelSpacing: CGFloat,
        outerSpacing: CGFloat,
        actionSpacing: CGFloat,
        openEditorTitle: String
    ) -> some View {
        HStack(spacing: outerSpacing) {
            HStack(spacing: sliderGroupSpacing) {
                adjustSlider("Brightness", value: $brightness, defaultValue: 0.0, range: -0.4...0.4, sliderWidth: 72, labelSpacing: sliderLabelSpacing)
                adjustSlider("Contrast", value: $contrast, defaultValue: 1.0, range: 0.5...1.6, sliderWidth: 72, labelSpacing: sliderLabelSpacing)
                adjustSlider("Saturation", value: $saturation, defaultValue: 1.0, range: 0.0...2.0, sliderWidth: 72, labelSpacing: sliderLabelSpacing)

                CropBarIconButton(
                    systemName: "rotate.right",
                    isActive: Int(rotationDegrees.rounded()) % 360 != 0,
                    isDisabled: false,
                    help: "Rotate 90° Clockwise"
                ) {
                    withAnimation(.easeOut(duration: 0.16)) {
                        rotationDegrees = (rotationDegrees + 90).truncatingRemainder(dividingBy: 360)
                    }
                }
            }
            .padding(.leading, 4)

            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(width: 1, height: 14)

            HStack(spacing: actionSpacing) {
                CropBarTextButton(title: "Reset", isDisabled: !isModified) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        brightness = 0.0
                        contrast = 1.0
                        saturation = 1.0
                        rotationDegrees = 0.0
                    }
                }

                CropBarTextButton(title: "Done", isDisabled: false) {
                    withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                        isEditBarVisible = false
                    }
                }

                CropBarPrimaryButton(title: openEditorTitle, isDisabled: false) {
                    NSWorkspace.shared.open(asset.url)
                }
            }
        }
    }

    func adjustSlider(
        _ label: String,
        value: Binding<Double>,
        defaultValue: Double,
        range: ClosedRange<Double>,
        sliderWidth: CGFloat = 72,
        labelSpacing: CGFloat = 8
    ) -> some View {
        let isChanged = abs(value.wrappedValue - defaultValue) > 0.001
        return HStack(spacing: labelSpacing) {
            Text(label)
                .font(StudioTheme.ui(11.5, weight: isChanged ? .medium : .regular))
                .foregroundStyle(isChanged ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .onTapGesture(count: 2) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        value.wrappedValue = defaultValue
                    }
                }
            Slider(value: value, in: range)
                .controlSize(.mini)
                .tint(StudioTheme.textSecondary)
                .frame(width: sliderWidth)
        }
    }

    // MARK: - Full-Vertical-Fit Media Stage

    @ViewBuilder
    func mediaStage(in size: CGSize) -> some View {
        // Same margins as HeroZoom.fittedRect, so the zoom lands exactly on the picture.
        let padV: CGFloat = isChromeless ? 0 : 10
        let padH: CGFloat = isChromeless ? 0 : 56
        let availW = max(100, size.width - padH * 2)
        let availH = max(100, size.height - padV * 2)

        if asset.isPDF {
            let pdfCover = (loadedAssetID == asset.id ? previewImage : nil)
                ?? ThumbnailCache.shared.syncPreviewImage(for: asset)
                ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
            let pdfFallbackSize: CGSize? = {
                if let w = asset.pixelWidth, let h = asset.pixelHeight, w > 0, h > 0 {
                    return CGSize(width: CGFloat(w), height: CGFloat(h))
                }
                return nil
            }()
            LightboxPDFStageView(
                controller: pdfController,
                zoomScale: zoomScale,
                isChromeless: isChromeless,
                coverImage: pdfCover,
                fallbackPageSize: pdfFallbackSize,
                showDelayedSpinner: showDelayedSpinner,
                onStepPage: { delta in
                    pdfController.stepPage(by: delta)
                },
                onEscape: {
                    if pdfController.isPageJumpEditing {
                        pdfController.setPageJumpEditing(false)
                    } else if pdfController.isSearchVisible {
                        pdfController.closeSearch()
                    } else if pdfController.isViewModeMenuOpen {
                        pdfController.isViewModeMenuOpen = false
                    } else if isChromeless {
                        setChromeless(false)
                    } else {
                        library.closeLightbox()
                    }
                }
            )
            .frame(width: size.width, height: size.height)
        } else {
            switch asset.mediaType {
        case .video:
            if let player {
                StudioVideoPlayerView(player: player)
                    .frame(width: availW, height: availH)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if videoUnsupported {
                VStack(spacing: 12) {
                    if let thumb = (loadedAssetID == asset.id ? previewImage : nil) ?? ThumbnailCache.shared.syncPreviewImage(for: asset) {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: min(availW, 640), maxHeight: min(availH - 90, 380))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    }
                    Text("This \(asset.fileExtension.uppercased()) codec isn't natively playable in QuickTime.")
                        .font(StudioTheme.ui(13))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    LightboxPrimaryActionButton(title: "Open in Default Player") {
                        NSWorkspace.shared.open(asset.url)
                    }
                }
            } else if showDelayedSpinner {
                ProgressView()
                    .controlSize(.small)
                    .tint(StudioTheme.textSecondary)
            } else {
                Color.clear
            }

        case .image, .design, .other:
            // Synchronous Frame-0 RAM lookup eliminates any blank frame or spinner flash;
            // skip cache hashing on zoom/Quick Edit re-renders once `fullImage` is already held in state.
            let stateFull = loadedAssetID == asset.id ? fullImage : nil
            let activeFull = stateFull ?? ThumbnailCache.shared.syncFullImage(for: asset)
            let displayImage: NSImage? = {
                if let activeFull { return activeFull }
                if loadedAssetID == asset.id, let previewImage { return previewImage }
                return ThumbnailCache.shared.syncPreviewImage(for: asset)
                    ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
            }()

            if let displayImage {
                // Exact same aspect + pixel-rounded fitted size as HeroZoom.fittedRect (accounting for
                // 90°/270° rotation so rotated photos stay fitted inside the stage without clipping).
                let aspect = HeroZoom.aspectRatio(for: asset, fallbackImage: displayImage)
                let quarterTurn = Int(rotationDegrees.rounded()) % 180 != 0
                let visualAspect = quarterTurn ? (1.0 / max(0.05, aspect)) : aspect
                let fitted = HeroZoom.fittedRect(
                    in: CGRect(origin: .zero, size: size),
                    aspect: visualAspect,
                    chromeless: isChromeless
                )
                let fitWidth = fitted.width
                let fitHeight = fitted.height

                if !isChromeless, isCropping {
                    cropStageView(
                        displayImage: displayImage,
                        stageSize: size,
                        availWidth: availW,
                        availHeight: availH,
                        baseAspect: aspect
                    )
                } else {
                    ZoomableImageScrollView(
                        image: displayImage,
                        zoomScale: $zoomScale,
                        contentSize: CGSize(width: fitWidth, height: fitHeight),
                        assetID: asset.id,
                        isChromeless: isChromeless,
                        brightness: brightness,
                        contrast: contrast,
                        saturation: saturation,
                        rotationDegrees: rotationDegrees,
                        vectorURL: asset.isSVG ? asset.url : nil,
                        vectorBackground: svgBackground,
                        animatedURL: asset.mayBeAnimated ? asset.url : nil,
                        onToggleChromeless: {
                            setChromeless(!isChromeless)
                        }
                    )
                    .frame(width: size.width, height: size.height)
                }
            } else if showDelayedSpinner {
                ProgressView()
                    .controlSize(.small)
                    .tint(StudioTheme.textSecondary)
            } else {
                Color.clear
            }
            }
        }
    }

    func imageContent(_ nsImage: NSImage, width: CGFloat, height: CGFloat) -> some View {
        Image(nsImage: nsImage)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: width, height: height)
            .id(asset.id)
            .animation(nil, value: asset.id)
            .brightness(brightness)
            .contrast(contrast)
            .saturation(saturation)
            .rotationEffect(.degrees(rotationDegrees))
            .onTapGesture {
                guard !isCropping else { return }
                setChromeless(!isChromeless)
            }
    }
}

/// Measures the active Lightbox bottom tool bar (0 = Edit, 1 = Crop) while placing both
/// control sets centered at their own ideal sizes so the fading-out controls never squish
/// during a direct Edit ↔ Crop width morph.
private struct LightboxToolSwapLayout: Layout {
    let activeIndex: Int

    struct Cache {
        var measureProposal: ProposedViewSize = .unspecified
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        cache.measureProposal = proposal
        guard subviews.indices.contains(activeIndex) else { return .zero }
        return subviews[activeIndex].sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        for subview in subviews {
            let ideal = subview.sizeThatFits(cache.measureProposal)
            subview.place(
                at: center,
                anchor: .center,
                proposal: ProposedViewSize(ideal)
            )
        }
    }
}

private struct LightboxZoomResetButton: View {
    let zoomScale: Double
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("\(Int((zoomScale * 100).rounded()))%")
                .font(StudioTheme.mono(10.5))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textMuted)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(isHovered ? StudioTheme.bgSurfaceHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .help("Reset to 100% (⌃0)")
        .onHover { isHovered = $0 }
    }
}

private struct LightboxPrimaryActionButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(12, weight: .medium))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 12)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    StudioTheme.textPrimary.opacity(isHovered ? 0.88 : 1.0),
                    in: RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}
