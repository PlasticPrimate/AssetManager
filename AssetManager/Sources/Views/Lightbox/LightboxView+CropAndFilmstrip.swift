import AppKit
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension LightboxView {
    // MARK: - Interactive Crop Stage & Docked Studio Dark Crop Bar

    /// Current visual aspect ratio of the displayed photo, accounting for 90°/270° rotation.
    private var currentCropVisualAspect: CGFloat {
        let img = fullImage ?? previewImage
            ?? ThumbnailCache.shared.syncPreviewImage(for: asset)
            ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
        let base = img.map { HeroZoom.aspectRatio(for: asset, fallbackImage: $0) } ?? asset.aspectRatio
        let quarterTurn = Int(rotationDegrees.rounded()) % 180 != 0
        return quarterTurn ? (1.0 / max(0.1, base)) : max(0.1, base)
    }

    /// Compact bottom Studio Dark crop bar occupying the 68pt bottom filmstrip slot (zero photo shift
    /// when toggling Crop). Follows `DESIGN.md` strictly: `radiusMenu` (10pt) surface (`bgSurface` +
    /// 1px `borderStrong`), `radiusControl` (6pt) controls, one hairline divider, zero pixel readout.
    var cropBar: some View {
        let visualAspect = currentCropVisualAspect
        let isModified = abs(cropRect.minX) > 0.002 || abs(cropRect.minY) > 0.002
            || abs(cropRect.width - 1.0) > 0.002 || abs(cropRect.height - 1.0) > 0.002
        let canFlip = cropAspectPreset == .fourThree
            || cropAspectPreset == .threeTwo
            || cropAspectPreset == .sixteenNine

        return HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(CropAspectPreset.allCases) { preset in
                    CropBarOptionButton(
                        title: preset.rawValue,
                        isActive: cropAspectPreset == preset,
                        isDisabled: isSavingCrop
                    ) {
                        cropAspectPreset = preset
                        if preset == .free || preset == .original || preset == .square {
                            cropAspectPortrait = false
                        }
                        if let ratio = preset.ratio(forImageAspect: visualAspect, portrait: cropAspectPortrait) {
                            cropRect = CropGeometry.fittedRect(
                                targetRatio: ratio,
                                around: cropRect,
                                imageAspect: visualAspect
                            )
                        }
                    }
                }

                CropBarIconButton(
                    systemName: "rectangle.portrait.rotate",
                    isActive: canFlip && cropAspectPortrait,
                    isDisabled: isSavingCrop || !canFlip,
                    help: "Flip Portrait / Landscape"
                ) {
                    cropAspectPortrait.toggle()
                    if let ratio = cropAspectPreset.ratio(forImageAspect: visualAspect, portrait: cropAspectPortrait) {
                        cropRect = CropGeometry.fittedRect(
                            targetRatio: ratio,
                            around: cropRect,
                            imageAspect: visualAspect
                        )
                    }
                }
                .padding(.leading, 2)
            }

            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(width: 1, height: 14)

            HStack(spacing: 8) {
                CropBarTextButton(title: "Reset", isDisabled: isSavingCrop || (!isModified && cropAspectPreset == .free)) {
                    cropAspectPreset = .free
                    cropAspectPortrait = false
                    cropRect = CropGeometry.full
                }

                CropBarTextButton(title: "Cancel", isDisabled: isSavingCrop) {
                    withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                        isCropping = false
                    }
                    cropRect = CropGeometry.full
                    cropAspectPreset = .free
                    cropAspectPortrait = false
                }

                CropBarPrimaryButton(title: isSavingCrop ? "Saving…" : "Save Copy", isDisabled: isSavingCrop) {
                    saveCroppedCopy()
                }
            }
        }
        .modifier(LightboxToolBarContainerModifier())
    }

    func cropStageView(
        displayImage: NSImage,
        stageSize: CGSize,
        availWidth: CGFloat,
        availHeight: CGFloat,
        baseAspect: CGFloat
    ) -> some View {
        let quarterTurn = Int(rotationDegrees.rounded()) % 180 != 0
        let visualAspect = quarterTurn ? (1.0 / max(0.1, baseAspect)) : max(0.1, baseAspect)
        let usableH = max(120, availHeight)
        let usableW = max(120, availWidth)
        let cropStageH = min(usableH, usableW / visualAspect)
        let cropStageW = cropStageH * visualAspect
        let drawW = quarterTurn ? cropStageH : cropStageW
        let drawH = quarterTurn ? cropStageW : cropStageH

        let imageOriginX = ((stageSize.width - cropStageW) * 0.5).rounded()
        let imageOriginY = ((stageSize.height - cropStageH) * 0.5).rounded()
        let imageFrame = CGRect(x: imageOriginX, y: imageOriginY, width: cropStageW, height: cropStageH)
        let lockedRatio = cropAspectPreset.ratio(forImageAspect: visualAspect, portrait: cropAspectPortrait)

        return ZStack(alignment: .topLeading) {
            imageContent(displayImage, width: drawW, height: drawH)
                .frame(width: cropStageW, height: cropStageH)
                .offset(x: imageFrame.minX, y: imageFrame.minY)

            CropOverlayRepresentable(
                imageFrame: imageFrame,
                cropRect: $cropRect,
                lockedRatio: lockedRatio,
                imageAspect: visualAspect
            )
            .frame(width: stageSize.width, height: stageSize.height)
        }
        .frame(width: stageSize.width, height: stageSize.height)
    }

    /// Exports a full-resolution cropped copy off the main thread, preserving rotation, Quick Edit
    /// adjustments, and PNG transparency, and never overwriting an existing file.
    func saveCroppedCopy() {
        guard !isSavingCrop else { return }
        isSavingCrop = true
        let savedAssetID = asset.id
        let sourceURL = asset.url
        let rect = CropGeometry.clamped(cropRect)
        let rot = rotationDegrees
        let bright = brightness
        let contr = contrast
        let sat = saturation

        Task {
            let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                Self.exportCroppedOriginal(
                    from: sourceURL,
                    cropRect: rect,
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
                    withAnimation(StudioMotion.opacityOrEaseOut(duration: 0.16, reducedDuration: 0.10)) {
                        isCropping = false
                    }
                    cropRect = CropGeometry.full
                    cropAspectPreset = .free
                    cropAspectPortrait = false
                }
                library.showToast("Saved \(outURL.lastPathComponent)", icon: "crop")
                await library.refresh(containing: outURL)
            case .failure(let error):
                library.showToast("Crop failed: \(error.localizedDescription)", icon: "exclamationmark.triangle", isError: true)
            }
        }
    }

    /// Backwards-compatible inset wrapper forwarding to the normalized `cropRect` exporter.
    nonisolated static func exportCroppedOriginal(
        from sourceURL: URL,
        insetX: CGFloat,
        insetY: CGFloat,
        rotationDegrees: Double,
        brightness: Double,
        contrast: Double,
        saturation: Double
    ) -> Result<URL, Error> {
        let rect = CGRect(
            x: insetX,
            y: insetY,
            width: max(0.02, 1.0 - insetX * 2),
            height: max(0.02, 1.0 - insetY * 2)
        )
        return exportCroppedOriginal(
            from: sourceURL,
            cropRect: rect,
            rotationDegrees: rotationDegrees,
            brightness: brightness,
            contrast: contrast,
            saturation: saturation
        )
    }

    nonisolated static func exportCroppedOriginal(
        from sourceURL: URL,
        cropRect normalizedCropRect: CGRect,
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
        let sourceColorSpace = ciImage.colorSpace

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
        let cropRect = CropGeometry.ciCropRect(from: normalizedCropRect, extent: extent)
        let outColorSpace = sourceColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard !cropRect.isEmpty,
              let cg = Self.cropCIContext.createCGImage(ciImage, from: cropRect, format: .RGBA8, colorSpace: outColorSpace) else {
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
        radius: Int = 24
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

    private nonisolated static let cropCIContext = CIContext(options: [.useSoftwareRenderer: false])

    var filmstripView: some View {
        LightboxFilmstripBar(
            library: library,
            listVersion: library.listVersion,
            activeID: asset.id,
            deferDiskLoad: isHeroOpening
        ) { item in
            guard !isSavingCrop else { return }
            library.endHeroZoomNow()
            library.lightboxStepDirection = 0
            library.lightboxAssetID = item.id
            library.selectedAssetID = item.id
        }
        .equatable()
    }

    struct NeighborPreloadPlan: Sendable {
        let fullNeighbors: [AssetItem]
        let fullConcurrency: Int
        let pdfNeighbors: [AssetItem]
        let filmstripNeighbors: [AssetItem]
        let filmstripConcurrency: Int
        let localFilmstripIDs: Set<String>
    }

    /// Deterministic direction-aware neighbor preload plan shared by `preloadNeighbors()` and tests.
    /// - Skips completely when viewing a self-contained PDF.
    /// - Detects storage type per candidate (handles mixed local/NAS virtual collections).
    /// - Caps local full-res neighbors to fit comfortably within `ThumbnailCache.fullImageCache` (180 MiB)
    ///   without evicting the active photo, running up to 3 parallel decodes on SSD or 2 on NAS.
    /// - Orders filmstrip warming center-out within ±12 (4 concurrent on SSD, 2 on NAS).
    nonisolated static func buildNeighborPreloadPlan(
        activeAsset: AssetItem,
        items: [AssetItem],
        activeIndex idx: Int,
        direction: Int,
        roots: [StorageRoot],
        fullCacheBudgetBytes: Int = 150 * 1024 * 1024
    ) -> NeighborPreloadPlan {
        guard !activeAsset.isPDF, items.indices.contains(idx) else {
            return NeighborPreloadPlan(
                fullNeighbors: [],
                fullConcurrency: 0,
                pdfNeighbors: [],
                filmstripNeighbors: [],
                filmstripConcurrency: 0,
                localFilmstripIDs: []
            )
        }

        let localOffsets: [Int] = if direction > 0 {
            [1, 2, -1, 3]
        } else if direction < 0 {
            [-1, -2, 1, -3]
        } else {
            [1, -1, 2, -2]
        }
        let nasOffsets: [Int] = if direction > 0 {
            [1, -1, 2]
        } else if direction < 0 {
            [-1, 1, -2]
        } else {
            [1, -1, 2]
        }

        func estimatedViewerBytes(for item: AssetItem) -> Int {
            guard let w = item.pixelWidth, let h = item.pixelHeight, w > 0, h > 0 else {
                return 28 * 1024 * 1024
            }
            let maxSide = max(w, h)
            let scale = maxSide > 3200 ? (3200.0 / Double(maxSide)) : 1.0
            let rw = max(1, Int((Double(w) * scale).rounded()))
            let rh = max(1, Int((Double(h) * scale).rounded()))
            return rw * rh * 4
        }

        let activeIsLocal = LibraryStore.isLocalFastPath(item: activeAsset, roots: roots)
        let candidateOffsets = activeIsLocal ? localOffsets : nasOffsets
        var fullNeighbors: [AssetItem] = []
        var anyFullOnNAS = false
        var estimatedBytes = estimatedViewerBytes(for: activeAsset)

        for offset in candidateOffsets {
            let target = idx + offset
            guard items.indices.contains(target) else { continue }
            let candidate = items[target]
            guard candidate.mediaType == .image, !candidate.isPDF, !candidate.isSVG else { continue }
            let isLocal = LibraryStore.isLocalFastPath(item: candidate, roots: roots)
            // Enforce NAS limit (at most 3 full neighbors) and avoid pushing a 4th huge photo into
            // the 180 MiB NSCache when estimated decoded bytes would evict earlier neighbors.
            let cost = estimatedViewerBytes(for: candidate)
            if fullNeighbors.count >= 3 {
                guard isLocal && !anyFullOnNAS && (estimatedBytes + cost <= fullCacheBudgetBytes) else { continue }
            }
            if !isLocal { anyFullOnNAS = true }
            estimatedBytes += cost
            fullNeighbors.append(candidate)
        }

        // Immediate PDF neighbor(s) when viewing a photo (since arrows can step from a photo into a PDF):
        // warm both ±1 on local SSD; on NAS only warm the direction of travel (+1 when forward/neutral, -1 when backward).
        let pdfOffsets = direction < 0 ? [-1, 1] : [1, -1]
        var pdfNeighbors: [AssetItem] = []
        for offset in pdfOffsets {
            let target = idx + offset
            guard items.indices.contains(target) else { continue }
            let candidate = items[target]
            guard candidate.isPDF else { continue }
            let isLocal = LibraryStore.isLocalFastPath(item: candidate, roots: roots)
            let isPreferredDir = (direction < 0 && offset == -1) || (direction >= 0 && offset == 1)
            if !isLocal && !isPreferredDir { continue }
            pdfNeighbors.append(candidate)
        }

        // Center-out filmstrip thumbnails within ±12, favoring the direction of travel.
        var filmstripNeighbors: [AssetItem] = []
        var localFilmstripIDs = Set<String>()
        var anyFilmstripOnNAS = false
        for dist in 1...12 {
            let pair = direction < 0 ? [-dist, dist] : [dist, -dist]
            for offset in pair {
                let target = idx + offset
                guard items.indices.contains(target) else { continue }
                let candidate = items[target]
                let isLocal = LibraryStore.isLocalFastPath(item: candidate, roots: roots)
                if isLocal {
                    localFilmstripIDs.insert(candidate.id)
                } else {
                    anyFilmstripOnNAS = true
                }
                filmstripNeighbors.append(candidate)
            }
        }

        return NeighborPreloadPlan(
            fullNeighbors: fullNeighbors,
            fullConcurrency: anyFullOnNAS ? 2 : 3,
            pdfNeighbors: pdfNeighbors,
            filmstripNeighbors: filmstripNeighbors,
            filmstripConcurrency: anyFilmstripOnNAS ? 2 : 4,
            localFilmstripIDs: localFilmstripIDs
        )
    }

    func preloadNeighbors() {
        preloadTask?.cancel()
        guard !asset.isPDF else { return }
        let items = library.filteredAssets
        let idx: Int
        if library.drag.cachedLayout?.key.listVersion == library.listVersion,
           let cached = library.drag.cachedLayout?.indexByID[asset.id],
           items.indices.contains(cached), items[cached].id == asset.id {
            idx = cached
        } else if let found = items.firstIndex(where: { $0.id == asset.id }) {
            idx = found
        } else {
            return
        }

        let plan = Self.buildNeighborPreloadPlan(
            activeAsset: asset,
            items: items,
            activeIndex: idx,
            direction: library.lightboxStepDirection,
            roots: library.roots
        )
        let smallSize = CGFloat(ThumbnailCache.smallTier)

        // Tracked & cancellable off the main actor: warm direction-biased full-res photos in parallel
        // (3 concurrent on SSD, 2 on NAS, strictly in `.grid` lane so `.viewer` lane stays uncontended),
        // then any adjacent PDF, then center-out filmstrip thumbs with bounded concurrency.
        preloadTask = Task.detached(priority: .utility) {
            if !plan.fullNeighbors.isEmpty && !Task.isCancelled {
                let concurrency = max(1, min(plan.fullConcurrency, plan.fullNeighbors.count))
                await withTaskGroup(of: Void.self) { group in
                    var nextIndex = 0
                    for _ in 0..<concurrency {
                        guard nextIndex < plan.fullNeighbors.count, !Task.isCancelled else { break }
                        let item = plan.fullNeighbors[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            _ = await ThumbnailCache.shared.fullImage(for: item, lane: .grid)
                        }
                    }
                    while await group.next() != nil {
                        guard nextIndex < plan.fullNeighbors.count, !Task.isCancelled else { continue }
                        let item = plan.fullNeighbors[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            _ = await ThumbnailCache.shared.fullImage(for: item, lane: .grid)
                        }
                    }
                }
            }

            for pdfItem in plan.pdfNeighbors {
                if Task.isCancelled { return }
                _ = await PDFPreloadCache.shared.preload(
                    url: pdfItem.url,
                    assetID: pdfItem.id,
                    dateModified: pdfItem.dateModified,
                    sidebarThumbCount: 6,
                    priority: .utility
                )
            }

            if !plan.filmstripNeighbors.isEmpty && !Task.isCancelled {
                let savedFiles = ThumbnailCache.shared.savedDiskFilenames()
                let filmstripWork = plan.filmstripNeighbors.filter { item in
                    if ThumbnailCache.shared.syncPreviewImage(for: item) != nil { return false }
                    // For speculative NAS filmstrip warming, prefer already-saved local disk copies so
                    // rapid arrow-keying never floods SMB with distant thumbnail reads.
                    if !plan.localFilmstripIDs.contains(item.id) {
                        return ThumbnailCache.shared.hasSavedCopy(for: item, size: ThumbnailCache.smallTier, in: savedFiles)
                    }
                    return true
                }
                guard !filmstripWork.isEmpty, !Task.isCancelled else { return }
                let concurrency = max(1, min(plan.filmstripConcurrency, filmstripWork.count))
                await withTaskGroup(of: Void.self) { group in
                    var nextIndex = 0
                    for _ in 0..<concurrency {
                        guard nextIndex < filmstripWork.count, !Task.isCancelled else { break }
                        let item = filmstripWork[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            _ = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: smallSize, lane: .grid)
                        }
                    }
                    while await group.next() != nil {
                        guard nextIndex < filmstripWork.count, !Task.isCancelled else { continue }
                        let item = filmstripWork[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            guard !Task.isCancelled else { return }
                            _ = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: smallSize, lane: .grid)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    func toolbarIconButton(
        _ systemName: String,
        isActive: Bool,
        tooltip: String,
        shortcut: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        StudioToolbarIconButton(isActive: isActive, action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5))
        }
        .studioTooltip(tooltip, shortcut: shortcut, alignment: .trailing)
    }

    func navButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        LightboxNavButton(systemName: systemName, action: action)
    }
}

private struct LightboxNavButton: View {
    let systemName: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: 36, height: 36)
                .background(
                    Circle()
                        .fill((isHovered ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface).opacity(0.92))
                        .overlay(
                            Circle().stroke(isHovered ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
                .contentShape(Circle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

/// Equatable filmstrip container so Lightbox zoom, Quick Edit, and crop slider updates skip
/// rebuilding the 49-item filmstrip slice and avoid 45–75 per-frame `FilmstripThumb.init` cache lookups.
struct LightboxFilmstripBar: View, Equatable {
    let library: LibraryStore
    let listVersion: Int
    let activeID: String
    let deferDiskLoad: Bool
    let onSelect: (AssetItem) -> Void

    nonisolated static func == (lhs: LightboxFilmstripBar, rhs: LightboxFilmstripBar) -> Bool {
        lhs.listVersion == rhs.listVersion
            && lhs.activeID == rhs.activeID
            && lhs.deferDiskLoad == rhs.deferDiskLoad
    }

    var body: some View {
        let items = library.filteredAssets
        let cachedIdx: Int? = (library.drag.cachedLayout?.key.listVersion == listVersion)
            ? library.drag.cachedLayout?.indexByID[activeID]
            : nil
        let visibleSlice = LightboxView.filmstripSlice(items: items, activeID: activeID, cachedIndex: cachedIdx)

        GeometryReader { stripGeo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(visibleSlice) { item in
                            FilmstripThumb(
                                item: item,
                                isActive: item.id == activeID,
                                deferDiskLoad: deferDiskLoad
                            ) {
                                onSelect(item)
                            }
                            .equatable()
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, max(24, (stripGeo.size.width - 72) / 2))
                    .frame(height: 68, alignment: .center)
                }
                .onAppear {
                    proxy.scrollTo(activeID, anchor: .center)
                }
                .onChange(of: activeID) { _, newID in
                    withAnimation(StudioMotion.easeOut(duration: 0.18)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 68)
        .background(Color.clear)
    }
}
