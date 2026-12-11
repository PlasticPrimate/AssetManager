import AppKit
import AVKit
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct LightboxView: View {
    let asset: AssetItem
    @Bindable var library: LibraryStore

    @ViewState private var previewImage: NSImage?
    @ViewState private var fullImage: NSImage?
    @ViewState private var loadedAssetID: String?
    @ViewState private var showDelayedSpinner: Bool = false
    @ViewState private var player: AVPlayer?
    @ViewState private var videoUnsupported: Bool = false
    @ViewState private var zoomScale: Double = 1.0
    @ViewState private var isSlidingZoom: Bool = false
    @ViewState private var isChromeless: Bool = false
    @ViewState private var isEditBarVisible: Bool = false
    @ViewState private var isCropping: Bool = false
    @ViewState private var brightness: Double = 0.0
    @ViewState private var contrast: Double = 1.0
    @ViewState private var saturation: Double = 1.0
    @ViewState private var rotationDegrees: Double = 0.0
    @ViewState private var cropInsetX: CGFloat = 0.1
    @ViewState private var cropInsetY: CGFloat = 0.1
    @ViewState private var dragStartCropInsets: (x: CGFloat, y: CGFloat)? = nil
    @ViewState private var isSavingCrop: Bool = false
    @ViewState private var preloadTask: Task<Void, Never>?

    private var isHeroFlying: Bool {
        library.heroHiddenID == asset.id || library.pendingHeroOpen?.assetID == asset.id
    }

    private var displayPath: (folder: String, file: String) {
        let parent = asset.url.deletingLastPathComponent().path
            .replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        return (parent, library.displayName(for: asset))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                if !isChromeless {
                    topBar
                        .transition(.opacity)
                }

                if !isChromeless && isEditBarVisible && asset.mediaType == .image {
                    quickEditBar
                        .transition(.opacity)
                }

                // Main Stage + Optional Inspector
                HStack(spacing: 0) {
                    GeometryReader { stageGeo in
                        ZStack {
                            StudioTheme.bgDarkroom

                            mediaStage(in: stageGeo.size)
                                // Hidden while the zoom flies in or out; the flying copy stands in for it.
                                .opacity(isHeroFlying ? 0 : 1)

                            // Subtle Left / Right Navigation Chevrons
                            if !isChromeless && !isCropping {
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
                                .padding(.horizontal, 18)
                                .transition(.opacity)
                            }
                        }
                        .frame(width: stageGeo.size.width, height: stageGeo.size.height)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stage in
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
                        InspectorView(library: library)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }

                // Centered, Preloaded Bottom Filmstrip
                if !isChromeless {
                    filmstripView
                        .transition(.opacity)
                }
            }

            // Quiet X button in the exact top-right slot where Info sat during Total Full Screen
            if isChromeless {
                Button {
                    setChromeless(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .frame(width: 30, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Exit Full Screen (Esc)")
                .padding(.top, 11)
                .padding(.trailing, 16)
                .zIndex(5)
            }
        }
        .background(StudioTheme.bgDarkroom)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: isChromeless, initial: true) { _, value in
            library.lightboxIsChromeless = value
        }
        .onChange(of: abs(zoomScale - 1) > 0.01 || isCropping || rotationDegrees.truncatingRemainder(dividingBy: 360) != 0,
                  initial: true) { _, value in
            library.lightboxBlocksZoomBack = value
        }
        .onChange(of: isCropping, initial: true) { _, value in
            library.isLightboxCropping = value
        }
        .task(id: asset.id) {
            preloadTask?.cancel()
            preloadTask = nil
            let targetID = asset.id
            zoomScale = 1.0
            isCropping = false
            isSavingCrop = false
            dragStartCropInsets = nil
            brightness = 0.0
            contrast = 1.0
            saturation = 1.0
            rotationDegrees = 0.0
            showDelayedSpinner = false
            player?.pause()
            player = nil

            // Only show a spinner if we truly have no image after 300ms (Doherty Threshold)
            let spinnerTask = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled {
                    showDelayedSpinner = true
                }
            }
            defer { spinnerTask.cancel() }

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
                // 1. Synchronous 0ms hit if already preloaded in RAM
                if let hot = ThumbnailCache.shared.syncFullImage(for: asset) {
                    previewImage = nil
                    fullImage = hot
                    loadedAssetID = targetID
                } else {
                    // 2. Synchronous RAM preview first, then local disk cache fallback
                    let ramThumb = ThumbnailCache.shared.syncPreviewImage(for: asset)
                    if let ramThumb {
                        fullImage = nil
                        previewImage = ramThumb
                        loadedAssetID = targetID
                    } else {
                        let diskThumb = await ThumbnailCache.shared.cachedPreview(for: asset)?.nsImage
                        guard !Task.isCancelled else { return }
                        fullImage = nil
                        previewImage = diskThumb
                        loadedAssetID = targetID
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
                    } else if previewImage == nil {
                        fullImage = await ThumbnailCache.shared.thumbnail(for: asset, maxPixelSize: CGFloat(ThumbnailCache.largeTier), lane: .viewer)?.nsImage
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
            }

            // Avoid competing with the 0.34s open glide before warming neighboring full-res images.
            if library.heroZoom != nil {
                try? await Task.sleep(for: .milliseconds(360))
                guard !Task.isCancelled else { return }
            }
            preloadNeighbors()
        }
        .onDisappear {
            // Only clear stage frame if no replacement Lightbox is already active (prevents rapid close->open race).
            if library.lightboxAssetID == nil {
                library.lightboxStageFrame = nil
                library.isLightboxCropping = false
            }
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
                    if isCropping {
                        guard !isSavingCrop else { return }
                        isCropping = false
                        dragStartCropInsets = nil
                    } else if isChromeless {
                        setChromeless(false)
                    } else {
                        library.closeLightbox()
                    }
                }
                .keyboardShortcut(.escape, modifiers: [])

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

    private func setChromeless(_ active: Bool) {
        library.endHeroZoomNow()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            isChromeless = active
        }
    }

    /// Multiplicative zoom so every key press feels perceptually identical from 50% to 1200%.
    private func adjustZoom(stepIn: Bool) {
        let factor = stepIn ? 1.18 : (1.0 / 1.18)
        let next = min(12.0, max(0.5, zoomScale * factor))
        let snapped = abs(next - 1.0) < 0.05 ? 1.0 : next
        withAnimation(.easeOut(duration: 0.16)) {
            zoomScale = snapped
        }
    }

    /// Logarithmic slider binding so dragging feels uniform across 50%–100%–400%–1200%.
    private var logZoomBinding: Binding<Double> {
        Binding(
            get: { log2(max(0.5, min(12.0, zoomScale))) },
            set: { newLog in
                let raw = pow(2.0, newLog)
                zoomScale = abs(raw - 1.0) < 0.03 ? 1.0 : min(12.0, max(0.5, raw))
            }
        )
    }

    // MARK: - Top Bar (Matches Home Screen 46pt Unified Chrome)

    private var topBar: some View {
        HStack(spacing: 12) {
            // Leave clean room for macOS traffic lights (not needed in full screen, where they're hidden)
            if !library.isWindowFullScreen {
                Spacer().frame(width: 68)
            }

            Button {
                library.closeLightbox()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Back to Library (Esc)")

            // File Path Breadcrumb
            HStack(spacing: 6) {
                Text(displayPath.folder)
                    .font(StudioTheme.mono(11.5))
                    .foregroundStyle(StudioTheme.textMuted)
                    .lineLimit(1)
                    .truncationMode(.head)
                Text("/")
                    .font(StudioTheme.mono(11.5))
                    .foregroundStyle(StudioTheme.textMuted)
                Text(displayPath.file)
                    .font(StudioTheme.ui(13, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 16)

            // Right Controls: Identical bare icons & spacing to the canvas top bar
            HStack(spacing: 8) {
                if asset.mediaType == .image {
                    HStack(spacing: 7) {
                        if isSlidingZoom || abs(zoomScale - 1.0) > 0.015 {
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    zoomScale = 1.0
                                }
                            } label: {
                                Text("\(Int((zoomScale * 100).rounded()))%")
                                    .font(StudioTheme.mono(10.5))
                                    .monospacedDigit()
                                    .foregroundStyle(StudioTheme.textMuted)
                            }
                            .buttonStyle(.plain)
                            .help("Reset to 100% (⌃0)")
                            .transition(.opacity)
                        }

                        MarkFreeZoomSlider(
                            value: logZoomBinding,
                            range: -1.0...log2(12.0),
                            onEditingChanged: { editing in
                                withAnimation(.easeOut(duration: 0.12)) {
                                    isSlidingZoom = editing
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

                    toolbarIconButton(
                        "slider.horizontal.3",
                        isActive: isEditBarVisible,
                        help: "Quick Edit & Adjustments"
                    ) {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isEditBarVisible.toggle()
                        }
                    }

                    toolbarIconButton(
                        "crop",
                        isActive: isCropping,
                        help: "Crop Image"
                    ) {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isCropping.toggle()
                            if isCropping {
                                zoomScale = 1.0
                                cropInsetX = 0.1
                                cropInsetY = 0.1
                            }
                        }
                    }
                }

                toolbarIconButton(
                    "info.circle",
                    isActive: library.isInspectorVisible,
                    help: "Toggle Inspector (I)"
                ) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        library.isInspectorVisible.toggle()
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    // MARK: - Quick Edit Bar (Non-destructive preview + Rotate / Open in Editor)

    private var quickEditBar: some View {
        HStack(spacing: 18) {
            adjustSlider("Brightness", value: $brightness, range: -0.4...0.4)
            adjustSlider("Contrast", value: $contrast, range: 0.5...1.6)
            adjustSlider("Saturation", value: $saturation, range: 0.0...2.0)

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    rotationDegrees = (rotationDegrees + 90).truncatingRemainder(dividingBy: 360)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rotate.right")
                        .font(.system(size: 11))
                    Text("Rotate")
                        .font(StudioTheme.ui(11.5, weight: .medium))
                }
                .foregroundStyle(StudioTheme.textPrimary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(StudioTheme.bgSurface, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)

            Spacer()

            Button("Reset") {
                withAnimation(.easeOut(duration: 0.14)) {
                    brightness = 0.0
                    contrast = 1.0
                    saturation = 1.0
                    rotationDegrees = 0.0
                }
            }
            .buttonStyle(.plain)
            .font(StudioTheme.ui(11.5))
            .foregroundStyle(StudioTheme.textSecondary)

            Button("Open in Default Editor") {
                NSWorkspace.shared.open(asset.url)
            }
            .buttonStyle(.plain)
            .font(StudioTheme.ui(11.5, weight: .medium))
            .foregroundStyle(StudioTheme.bgCanvas)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 5))
        }
        .padding(.horizontal, 20)
        .frame(height: 40)
        .background(StudioTheme.bgSidebar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    private func adjustSlider(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(StudioTheme.ui(11))
                .foregroundStyle(StudioTheme.textSecondary)
            Slider(value: value, in: range)
                .controlSize(.mini)
                .tint(StudioTheme.textSecondary)
                .frame(width: 78)
        }
    }

    // MARK: - Full-Vertical-Fit Media Stage

    @ViewBuilder
    private func mediaStage(in size: CGSize) -> some View {
        // Same margins as HeroZoom.fittedRect, so the zoom lands exactly on the picture.
        let padV: CGFloat = isChromeless ? 0 : 10
        let padH: CGFloat = isChromeless ? 0 : 56
        let availW = max(100, size.width - padH * 2)
        let availH = max(100, size.height - padV * 2)

        switch asset.mediaType {
        case .video:
            if let player {
                StudioVideoPlayerView(player: player)
                    .frame(width: availW, height: availH)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else if videoUnsupported {
                VStack(spacing: 14) {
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
                    Button("Open in Default Player") {
                        NSWorkspace.shared.open(asset.url)
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
            } else if showDelayedSpinner {
                ProgressView()
                    .controlSize(.small)
                    .tint(StudioTheme.textSecondary)
            } else {
                Color.clear
            }

        case .image, .design, .other:
            // Synchronous Frame-0 RAM lookup eliminates any blank frame or spinner flash
            let syncFull = ThumbnailCache.shared.syncFullImage(for: asset)
            let syncPreview = syncFull == nil
                ? (ThumbnailCache.shared.syncPreviewImage(for: asset) ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset))
                : nil
            let activeFull = (loadedAssetID == asset.id ? fullImage : nil) ?? syncFull
            let displayImage = activeFull ?? (loadedAssetID == asset.id ? previewImage : nil) ?? syncPreview

            if let displayImage {
                // Exact same aspect + pixel-rounded fitted size as HeroZoom.fittedRect so handoff is 0.0px seamless.
                let aspect = HeroZoom.aspectRatio(for: asset, fallbackImage: displayImage)
                let fitted = HeroZoom.fittedRect(
                    in: CGRect(origin: .zero, size: size),
                    aspect: aspect,
                    chromeless: isChromeless
                )
                let fitWidth = fitted.width
                let fitHeight = fitted.height

                if !isChromeless, isCropping {
                    let quarterTurn = Int(rotationDegrees.rounded()) % 180 != 0
                    let visualAspect = quarterTurn ? (1.0 / max(0.1, aspect)) : max(0.1, aspect)
                    let cropStageH = min(availH, availW / visualAspect)
                    let cropStageW = cropStageH * visualAspect
                    let drawW = quarterTurn ? cropStageH : cropStageW
                    let drawH = quarterTurn ? cropStageW : cropStageH
                    ZStack {
                        imageContent(displayImage, width: drawW, height: drawH)
                        cropOverlay(imageWidth: cropStageW, imageHeight: cropStageH)
                    }
                    .frame(width: size.width, height: size.height)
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

    private func imageContent(_ nsImage: NSImage, width: CGFloat, height: CGFloat) -> some View {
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

    // MARK: - Interactive Crop Overlay

    private func cropOverlay(imageWidth: CGFloat, imageHeight: CGFloat) -> some View {
        let cropW = imageWidth * (1.0 - cropInsetX * 2)
        let cropH = imageHeight * (1.0 - cropInsetY * 2)

        return ZStack {
            // Dimmed outside mask
            Color.black.opacity(0.45)
                .frame(width: imageWidth, height: imageHeight)
                .mask {
                    ZStack {
                        Rectangle()
                        Rectangle()
                            .frame(width: max(40, cropW), height: max(40, cropH))
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }

            // Crisp Crop Frame
            Rectangle()
                .stroke(Color.white, lineWidth: 1.5)
                .frame(width: max(40, cropW), height: max(40, cropH))
                .overlay {
                    // Rule of thirds hairlines
                    ZStack {
                        HStack {
                            Spacer()
                            Rectangle().fill(Color.white.opacity(0.28)).frame(width: 1)
                            Spacer()
                            Rectangle().fill(Color.white.opacity(0.28)).frame(width: 1)
                            Spacer()
                        }
                        VStack {
                            Spacer()
                            Rectangle().fill(Color.white.opacity(0.28)).frame(height: 1)
                            Spacer()
                            Rectangle().fill(Color.white.opacity(0.28)).frame(height: 1)
                            Spacer()
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(coordinateSpace: .named("cropStage"))
                        .onChanged { value in
                            let start = dragStartCropInsets ?? (cropInsetX, cropInsetY)
                            if dragStartCropInsets == nil { dragStartCropInsets = start }
                            let dx = value.translation.width / max(1, imageWidth)
                            let dy = value.translation.height / max(1, imageHeight)
                            cropInsetX = min(max(0.02, start.x - dx * 0.5), 0.42)
                            cropInsetY = min(max(0.02, start.y - dy * 0.5), 0.42)
                        }
                        .onEnded { _ in
                            dragStartCropInsets = nil
                        }
                )

            // Minimal Crop Actions (Cancel / Save)
            VStack {
                Spacer()
                HStack(spacing: 10) {
                    Button("Cancel") {
                        isCropping = false
                        dragStartCropInsets = nil
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .disabled(isSavingCrop)

                    Button(isSavingCrop ? "Saving…" : "Save") {
                        saveCroppedCopy()
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(12, weight: .medium))
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(StudioTheme.textPrimary, in: Capsule())
                    .disabled(isSavingCrop)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(StudioTheme.bgSurface.opacity(0.95))
                        .overlay(Capsule().stroke(StudioTheme.borderStrong, lineWidth: 1))
                )
                .padding(.bottom, 14)
            }
            .frame(width: imageWidth, height: imageHeight)
        }
        .coordinateSpace(name: "cropStage")
    }

    /// Exports a full-resolution cropped copy off the main thread, preserving rotation, Quick Edit
    /// adjustments, and PNG transparency, and never overwriting an existing file.
    private func saveCroppedCopy() {
        guard !isSavingCrop else { return }
        isSavingCrop = true
        let savedAssetID = asset.id
        let sourceURL = asset.url
        let insetX = cropInsetX
        let insetY = cropInsetY
        let rot = rotationDegrees
        let bright = brightness
        let contr = contrast
        let sat = saturation

        Task {
            let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                Self.exportCroppedOriginal(
                    from: sourceURL,
                    insetX: insetX,
                    insetY: insetY,
                    rotationDegrees: rot,
                    brightness: bright,
                    contrast: contr,
                    saturation: sat
                )
            }.value

            if asset.id == savedAssetID {
                isSavingCrop = false
            }
            switch outcome {
            case .success(let outURL):
                if asset.id == savedAssetID {
                    isCropping = false
                    dragStartCropInsets = nil
                }
                library.showToast("Saved \(outURL.lastPathComponent)", icon: "crop")
                await library.refresh(containing: outURL)
            case .failure(let error):
                library.showToast("Crop failed: \(error.localizedDescription)", icon: "exclamationmark.triangle", isError: true)
            }
        }
    }

    nonisolated static func exportCroppedOriginal(
        from sourceURL: URL,
        insetX: CGFloat,
        insetY: CGFloat,
        rotationDegrees: Double,
        brightness: Double,
        contrast: Double,
        saturation: Double
    ) -> Result<URL, Error> {
        guard var ciImage = CIImage(contentsOf: sourceURL, options: [.applyOrientationProperty: true]) else {
            return .failure(NSError(domain: "AssetManager.Crop", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Couldn't read original image"
            ]))
        }

        // Apply clockwise rotation matching SwiftUI's .rotationEffect(.degrees(rotationDegrees)).
        let turns = ((Int(rotationDegrees.rounded()) % 360) + 360) % 360
        if turns != 0 {
            let radians = -CGFloat(turns) * .pi / 180.0
            ciImage = ciImage.transformed(by: CGAffineTransform(rotationAngle: radians))
        }
        // Normalize extent origin to (0, 0).
        let baseExtent = ciImage.extent
        if baseExtent.origin != .zero {
            ciImage = ciImage.transformed(by: CGAffineTransform(translationX: -baseExtent.minX, y: -baseExtent.minY))
        }

        // Apply Quick Edit adjustments if changed.
        if abs(brightness) > 0.001 || abs(contrast - 1.0) > 0.001 || abs(saturation - 1.0) > 0.001,
           let filter = CIFilter(name: "CIColorControls") {
            filter.setValue(ciImage, forKey: kCIInputImageKey)
            filter.setValue(brightness, forKey: kCIInputBrightnessKey)
            filter.setValue(contrast, forKey: kCIInputContrastKey)
            filter.setValue(saturation, forKey: kCIInputSaturationKey)
            if let out = filter.outputImage {
                ciImage = out
            }
        }

        let extent = ciImage.extent
        let w = extent.width
        let h = extent.height
        let cropRect = CGRect(
            x: extent.minX + w * insetX,
            y: extent.minY + h * insetY,
            width: max(10, w * (1 - insetX * 2)),
            height: max(10, h * (1 - insetY * 2))
        ).integral.intersection(extent)

        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard !cropRect.isEmpty, let cg = context.createCGImage(ciImage, from: cropRect) else {
            return .failure(NSError(domain: "AssetManager.Crop", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Couldn't render cropped image"
            ]))
        }

        let keepAlpha = ThumbnailCache.hasMeaningfulAlpha(cg)
        let ext = keepAlpha ? "png" : "jpg"
        let uti = keepAlpha ? UTType.png.identifier : UTType.jpeg.identifier
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti as CFString, 1, nil) else {
            return .failure(NSError(domain: "AssetManager.Crop", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Couldn't encode cropped image"
            ]))
        }
        let props: CFDictionary? = keepAlpha ? nil : ([kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        CGImageDestinationAddImage(dest, cg, props)
        guard CGImageDestinationFinalize(dest) else {
            return .failure(NSError(domain: "AssetManager.Crop", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Couldn't finalize cropped image"
            ]))
        }

        let dir = sourceURL.deletingLastPathComponent()
        let base = sourceURL.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        let payload = data as Data
        var suffix = 1
        while suffix < 10_000 {
            let name = suffix == 1 ? "\(base)_cropped.\(ext)" : "\(base)_cropped_\(suffix).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) {
                suffix += 1
                continue
            }
            do {
                try payload.write(to: candidate, options: [.withoutOverwriting])
                return .success(candidate)
            } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileWriteFileExistsError {
                suffix += 1
                continue
            } catch {
                return .failure(error)
            }
        }
        return .failure(NSError(domain: "AssetManager.Crop", code: 5, userInfo: [
            NSLocalizedDescriptionKey: "Couldn't allocate a unique crop filename"
        ]))
    }

    // MARK: - Centered, Windowed Bottom Filmstrip

    /// Safely computes the ±40 neighbor window around `activeID`, never trusting a stale cached index
    /// (preventing `start...end` fatal traps when `filteredAssets` shrinks while Lightbox is open).
    nonisolated static func filmstripSlice(
        items: [AssetItem],
        activeID: String,
        cachedIndex: Int?,
        radius: Int = 40
    ) -> [AssetItem] {
        guard !items.isEmpty else { return [] }
        let activeIdx: Int
        if let idx = cachedIndex, items.indices.contains(idx), items[idx].id == activeID {
            activeIdx = idx
        } else if let idx = items.firstIndex(where: { $0.id == activeID }) {
            activeIdx = idx
        } else {
            activeIdx = 0
        }
        let clamped = min(max(0, activeIdx), items.count - 1)
        let start = max(0, clamped - radius)
        let end = min(items.count - 1, clamped + radius)
        guard start <= end else { return [] }
        return Array(items[start...end])
    }

    private var filmstripView: some View {
        let items = library.filteredAssets
        let cachedIdx: Int? = (library.drag.cachedLayout?.key.listVersion == library.listVersion)
            ? library.drag.cachedLayout?.indexByID[asset.id]
            : nil
        let visibleSlice = Self.filmstripSlice(items: items, activeID: asset.id, cachedIndex: cachedIdx)

        return GeometryReader { stripGeo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(visibleSlice) { item in
                            FilmstripThumb(
                                item: item,
                                isActive: item.id == asset.id
                            ) {
                                guard !isSavingCrop else { return }
                                library.endHeroZoomNow()
                                library.lightboxAssetID = item.id
                                library.selectedAssetID = item.id
                            }
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, max(24, (stripGeo.size.width - 72) / 2))
                    .frame(height: 68, alignment: .center)
                }
                .onAppear {
                    proxy.scrollTo(asset.id, anchor: .center)
                }
                .onChange(of: asset.id) { _, newID in
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 68)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .top) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    private func preloadNeighbors() {
        preloadTask?.cancel()
        let items = library.filteredAssets
        guard let idx = items.firstIndex(where: { $0.id == asset.id }) else { return }

        // Priority order for full-res Lightbox preloading: next, prev, next+1, prev-1
        let neighborOffsets = [1, -1, 2, -2]
        let fullNeighbors = neighborOffsets.compactMap { offset -> AssetItem? in
            let target = idx + offset
            guard items.indices.contains(target) else { return nil }
            return items[target]
        }

        let thumbStart = max(0, idx - 12)
        let thumbEnd = min(items.count - 1, idx + 12)
        let thumbSlice = Array(items[thumbStart...thumbEnd])
        let smallSize = CGFloat(ThumbnailCache.smallTier)

        // Tracked & cancellable: flipping rapidly cancels old neighbor preloads immediately.
        preloadTask = Task(priority: .utility) {
            for item in thumbSlice {
                if Task.isCancelled { return }
                if ThumbnailCache.shared.syncPreviewImage(for: item) == nil {
                    _ = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: smallSize, lane: .grid)
                }
            }
            for item in fullNeighbors where item.mediaType == .image {
                if Task.isCancelled { return }
                _ = await ThumbnailCache.shared.fullImage(for: item, lane: .grid)
            }
        }
    }

    // MARK: - Helpers

    private func toolbarIconButton(_ systemName: String, isActive: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5))
                .foregroundStyle(isActive ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: 30, height: 26)
                .background {
                    if isActive {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(StudioTheme.bgChip)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func navButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .frame(width: 36, height: 36)
                .background(
                    Circle()
                        .fill(StudioTheme.bgSurface.opacity(0.88))
                        .overlay(
                            Circle().stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

/// Pure GPU layer-backed AppKit `NSScrollView` + `NSImageView` (matching macOS Preview):
/// - Zero SwiftUI `NSHostingView` re-layout or texture re-upload on pinch start (0ms latency)
/// - 120Hz cursor-centered trackpad pinch magnification + native inertia panning
/// - Syncs slider only on pinch end (or throttled when top bar is visible) so SwiftUI never fights pinch
struct ZoomableImageScrollView: NSViewRepresentable {
    let image: NSImage
    @Binding var zoomScale: Double
    let contentSize: CGSize
    let assetID: String
    let isChromeless: Bool
    let brightness: Double
    let contrast: Double
    let saturation: Double
    let rotationDegrees: Double
    let onToggleChromeless: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(zoomScale: $zoomScale, onToggleChromeless: onToggleChromeless)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = ResponsiveZoomScrollView()
        let clipView = CenteringClipView()
        clipView.drawsBackground = false
        scrollView.contentView = clipView

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.5
        scrollView.maxMagnification = 12.0
        scrollView.magnification = CGFloat(zoomScale)
        scrollView.wantsLayer = true

        let imageView = ClickableImageView()
        imageView.wantsLayer = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.image = image
        imageView.frame = NSRect(origin: .zero, size: contentSize)
        imageView.onSingleClick = {
            context.coordinator.onToggleChromeless()
        }
        scrollView.documentView = imageView

        context.coordinator.scrollView = scrollView
        context.coordinator.imageView = imageView
        context.coordinator.lastAssetID = assetID
        context.coordinator.isChromeless = isChromeless
        context.coordinator.startObserving(scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.zoomScale = $zoomScale
        context.coordinator.isChromeless = isChromeless
        context.coordinator.onToggleChromeless = onToggleChromeless

        if let imageView = context.coordinator.imageView {
            if imageView.image !== image {
                imageView.image = image
            }
            let targetSize = NSSize(width: max(1, contentSize.width), height: max(1, contentSize.height))
            Self.applyLayout(to: imageView, targetSize: targetSize, rotationDegrees: rotationDegrees)
            if !context.coordinator.isLiveMagnifying, scrollView.magnification <= 1.001 {
                let constrained = scrollView.contentView.constrainBoundsRect(scrollView.contentView.bounds)
                if abs(scrollView.contentView.bounds.origin.x - constrained.origin.x) > 0.25
                    || abs(scrollView.contentView.bounds.origin.y - constrained.origin.y) > 0.25 {
                    scrollView.contentView.scroll(to: constrained.origin)
                }
            }

            // Apply Core Image filters only when actively adjusting Quick Edit sliders (no blur-up jolt at handoff).
            var filters: [CIFilter] = []
            if abs(brightness) > 0.001 || abs(contrast - 1.0) > 0.001 || abs(saturation - 1.0) > 0.001,
               let color = CIFilter(name: "CIColorControls") {
                color.setValue(brightness, forKey: kCIInputBrightnessKey)
                color.setValue(contrast, forKey: kCIInputContrastKey)
                color.setValue(saturation, forKey: kCIInputSaturationKey)
                filters.append(color)
            }
            if filters.isEmpty {
                if !(imageView.contentFilters.isEmpty) {
                    imageView.contentFilters = []
                }
            } else {
                imageView.contentFilters = filters
            }
        }

        // Photo changed: snap magnification back to 1.0 without animation
        if context.coordinator.lastAssetID != assetID {
            context.coordinator.lastAssetID = assetID
            scrollView.magnification = 1.0
            let constrained = scrollView.contentView.constrainBoundsRect(scrollView.contentView.bounds)
            scrollView.contentView.scroll(to: constrained.origin)
            return
        }

        // Only push SwiftUI zoomScale -> NSScrollView when not actively pinching on trackpad
        if !context.coordinator.isLiveMagnifying {
            let desired = CGFloat(zoomScale)
            if abs(scrollView.magnification - desired) > 0.005 {
                let doc = scrollView.documentView
                let center = NSPoint(
                    x: (doc?.bounds.midX ?? contentSize.width / 2),
                    y: (doc?.bounds.midY ?? contentSize.height / 2)
                )
                scrollView.setMagnification(desired, centeredAt: center)
            }
        }
    }

    /// Resets `frameCenterRotation` and `frame.origin` before resizing so rotating a photo 90°/270°
    /// and stepping to the next photo never permanently corrupts `imageView.frame.origin`.
    @MainActor
    static func applyLayout(to imageView: NSImageView, targetSize: NSSize, rotationDegrees: Double) {
        let targetRot = CGFloat(-rotationDegrees)
        let rotChanged = abs(imageView.frameCenterRotation - targetRot) > 0.01
        let sizeChanged = abs(imageView.bounds.width - targetSize.width) > 0.25
            || abs(imageView.bounds.height - targetSize.height) > 0.25
        let originDrifted = abs(targetRot) < 0.01
            && (abs(imageView.frame.origin.x) > 0.25 || abs(imageView.frame.origin.y) > 0.25)
        guard rotChanged || sizeChanged || originDrifted else { return }
        imageView.frameCenterRotation = 0
        imageView.frame = NSRect(origin: .zero, size: targetSize)
        if abs(targetRot) > 0.01 {
            imageView.frameCenterRotation = targetRot
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator {
        var zoomScale: Binding<Double>
        var onToggleChromeless: () -> Void
        var isChromeless: Bool = false
        weak var scrollView: NSScrollView?
        var imageView: ClickableImageView?
        var lastAssetID: String = ""
        var isLiveMagnifying: Bool = false
        private var lastSliderSync: TimeInterval = 0
        private var observers: [NSObjectProtocol] = []

        init(zoomScale: Binding<Double>, onToggleChromeless: @escaping () -> Void) {
            self.zoomScale = zoomScale
            self.onToggleChromeless = onToggleChromeless
        }

        func startObserving(_ scrollView: NSScrollView) {
            let nc = NotificationCenter.default
            observers.append(
                nc.addObserver(forName: NSScrollView.willStartLiveMagnifyNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isLiveMagnifying = true
                    }
                }
            )
            observers.append(
                nc.addObserver(forName: NSScrollView.didEndLiveMagnifyNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let sv = self.scrollView else { return }
                        self.isLiveMagnifying = false
                        var mag = Double(sv.magnification)
                        if abs(mag - 1.0) < 0.05 {
                            mag = 1.0
                            let center = NSPoint(
                                x: sv.documentView?.bounds.midX ?? 0,
                                y: sv.documentView?.bounds.midY ?? 0
                            )
                            sv.animator().setMagnification(1.0, centeredAt: center)
                        }
                        self.zoomScale.wrappedValue = mag
                    }
                }
            )
            // Throttle slider sync during live pinch (and skip completely in Total Full Screen where slider is hidden)
            observers.append(
                nc.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.isLiveMagnifying, !self.isChromeless, let sv = self.scrollView else { return }
                        let now = ProcessInfo.processInfo.systemUptime
                        guard now - self.lastSliderSync >= 0.06 else { return }
                        self.lastSliderSync = now
                        let current = Double(sv.magnification)
                        if abs(self.zoomScale.wrappedValue - current) > 0.015 {
                            self.zoomScale.wrappedValue = current
                        }
                    }
                }
            )
            scrollView.contentView.postsBoundsChangedNotifications = true
        }

        func stopObserving() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            observers.removeAll()
        }
    }
}

private final class ResponsiveZoomScrollView: NSScrollView {
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }
}

final class ClickableImageView: NSImageView {
    var onSingleClick: () -> Void = {}
    private var downPoint: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        downPoint = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = downPoint else { return }
        downPoint = nil
        let dx = event.locationInWindow.x - start.x
        let dy = event.locationInWindow.y - start.y
        if hypot(dx, dy) < 4 {
            onSingleClick()
        }
    }
}

/// Keeps the document view centered inside the scroll view whenever it is smaller than the viewport.
private final class CenteringClipView: NSClipView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let constrained = constrainBoundsRect(bounds)
        if bounds.origin != constrained.origin {
            scroll(to: constrained.origin)
        }
    }

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let docView = documentView else { return rect }
        let docFrame = docView.frame
        if rect.width > docFrame.width {
            rect.origin.x = ((docFrame.minX + (docFrame.width - rect.width) / 2.0) * 2).rounded() / 2
        }
        if rect.height > docFrame.height {
            rect.origin.y = ((docFrame.minY + (docFrame.height - rect.height) / 2.0) * 2).rounded() / 2
        }
        return rect
    }
}

private struct StudioVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.showsSharingServiceButton = false
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

private struct FilmstripThumb: View {
    let item: AssetItem
    let isActive: Bool
    let action: () -> Void

    @ViewState private var thumb: NSImage?

    var body: some View {
        let displayThumb = thumb
            ?? ThumbnailCache.shared.syncPreviewImage(for: item)
            ?? ThumbnailCache.shared.cachedMicroThumbnail(for: item)

        Button(action: action) {
            Color.clear
                .frame(width: isActive ? 68 : 50, height: isActive ? 48 : 38)
                .overlay {
                    if let displayThumb {
                        Image(nsImage: displayThumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .allowsHitTesting(false)
                    } else {
                        StudioTheme.bgSurface
                    }
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(isActive ? StudioTheme.accentFocus : Color.white.opacity(0.08), lineWidth: isActive ? 2 : 1)
                )
                .opacity(isActive ? 1.0 : 0.62)
                .frame(height: 68)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: item.id) {
            if let hot = ThumbnailCache.shared.syncPreviewImage(for: item) {
                thumb = hot
                return
            }
            let smallSize = CGFloat(ThumbnailCache.smallTier)
            thumb = await ThumbnailCache.shared.thumbnail(
                for: item, maxPixelSize: smallSize, lane: .grid, highPriority: isActive
            )?.nsImage
        }
    }
}


/// The zoom slider, drawn exactly like the grid's size slider but without its size marks.
///
/// macOS gives a slider with size marks a narrower, upright knob than one without. So this is set up
/// with marks, like the grid's slider (same knob), and simply doesn't draw them. It still slides smoothly
/// (it doesn't snap to the marks).
private struct MarkFreeZoomSlider: NSViewRepresentable {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var onEditingChanged: (Bool) -> Void
    var onDoubleClick: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> ZoomNSSlider {
        let slider = ZoomNSSlider()
        slider.cell = MarkFreeSliderCell()
        slider.controlSize = .mini
        slider.isContinuous = true
        slider.numberOfTickMarks = 7          // same as the grid's slider, so the knob matches
        slider.allowsTickMarkValuesOnly = false
        slider.trackFillColor = NSColor(StudioTheme.textSecondary)
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.coordinator = context.coordinator
        return slider
    }

    func updateNSView(_ slider: ZoomNSSlider, context: Context) {
        context.coordinator.parent = self
        if slider.controlSize != .mini { slider.controlSize = .mini }
        if abs(slider.doubleValue - value) > 0.0005 {
            slider.doubleValue = value
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: MarkFreeZoomSlider
        init(parent: MarkFreeZoomSlider) { self.parent = parent }

        @objc func changed(_ sender: NSSlider) {
            parent.value = sender.doubleValue
        }
    }

    final class ZoomNSSlider: NSSlider {
        weak var coordinator: Coordinator?

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                coordinator?.parent.onDoubleClick()
                return
            }
            coordinator?.parent.onEditingChanged(true)
            super.mouseDown(with: event) // tracks the drag until the mouse is released
            coordinator?.parent.onEditingChanged(false)
        }
    }

    /// Draws the bar and knob only, not the size marks.
    final class MarkFreeSliderCell: NSSliderCell {
        override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
            drawBar(inside: barRect(flipped: controlView.isFlipped), flipped: controlView.isFlipped)
            drawKnob()
        }

        override func drawTickMarks() {}
    }
}
