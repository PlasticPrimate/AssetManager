import AppKit
import AVKit
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension LightboxView {
    // MARK: - Interactive Crop Stage & Toolbar

    func cropStageView(
        displayImage: NSImage,
        stageSize: CGSize,
        availWidth: CGFloat,
        availHeight: CGFloat,
        baseAspect: CGFloat
    ) -> some View {
        let quarterTurn = Int(rotationDegrees.rounded()) % 180 != 0
        let visualAspect = quarterTurn ? (1.0 / max(0.1, baseAspect)) : max(0.1, baseAspect)
        let barReserve: CGFloat = 68
        let usableH = max(120, availHeight - barReserve)
        let usableW = max(120, availWidth)
        let cropStageH = min(usableH, usableW / visualAspect)
        let cropStageW = cropStageH * visualAspect
        let drawW = quarterTurn ? cropStageH : cropStageW
        let drawH = quarterTurn ? cropStageW : cropStageH

        // Canvas area above the floating crop bar, where the image and AppKit crop overlay sit.
        let canvasH = max(cropStageH + 24, stageSize.height - barReserve)
        let imageOriginX = ((stageSize.width - cropStageW) * 0.5).rounded()
        let imageOriginY = ((canvasH - cropStageH) * 0.5).rounded()
        let imageFrame = CGRect(x: imageOriginX, y: imageOriginY, width: cropStageW, height: cropStageH)
        let lockedRatio = cropAspectPreset.ratio(forImageAspect: visualAspect, portrait: cropAspectPortrait)

        // Live output pixel dimensions based on real image pixel size (accounting for rotation).
        let rawPxW = CGFloat(asset.pixelWidth ?? Int(displayImage.size.width))
        let rawPxH = CGFloat(asset.pixelHeight ?? Int(displayImage.size.height))
        let basePxW = quarterTurn ? rawPxH : rawPxW
        let basePxH = quarterTurn ? rawPxW : rawPxH
        let outPxW = max(1, Int((basePxW * cropRect.width).rounded()))
        let outPxH = max(1, Int((basePxH * cropRect.height).rounded()))
        let isModified = abs(cropRect.minX) > 0.002 || abs(cropRect.minY) > 0.002
            || abs(cropRect.width - 1.0) > 0.002 || abs(cropRect.height - 1.0) > 0.002

        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                imageContent(displayImage, width: drawW, height: drawH)
                    .frame(width: cropStageW, height: cropStageH)
                    .offset(x: imageFrame.minX, y: imageFrame.minY)

                CropOverlayRepresentable(
                    imageFrame: imageFrame,
                    cropRect: $cropRect,
                    lockedRatio: lockedRatio,
                    imageAspect: visualAspect
                )
                .frame(width: stageSize.width, height: canvasH)
            }
            .frame(width: stageSize.width, height: canvasH)

            // Floating Crop Control Bar (below the photo — never blocks the bottom crop handle)
            HStack(spacing: 10) {
                // Aspect ratio presets
                HStack(spacing: 3) {
                    ForEach(CropAspectPreset.allCases) { preset in
                        let selected = cropAspectPreset == preset
                        Button(preset.rawValue) {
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
                        .buttonStyle(.plain)
                        .font(StudioTheme.ui(11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(selected ? Color.white.opacity(0.16) : Color.clear)
                        )
                    }

                    if cropAspectPreset == .fourThree || cropAspectPreset == .threeTwo || cropAspectPreset == .sixteenNine {
                        Button {
                            cropAspectPortrait.toggle()
                            if let ratio = cropAspectPreset.ratio(forImageAspect: visualAspect, portrait: cropAspectPortrait) {
                                cropRect = CropGeometry.fittedRect(
                                    targetRatio: ratio,
                                    around: cropRect,
                                    imageAspect: visualAspect
                                )
                            }
                        } label: {
                            Image(systemName: "rectangle.portrait.rotate")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(cropAspectPortrait ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                                .frame(width: 24, height: 22)
                                .background(
                                    Circle().fill(cropAspectPortrait ? Color.white.opacity(0.16) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Flip Portrait / Landscape")
                    }
                }

                Rectangle()
                    .fill(StudioTheme.borderHairline)
                    .frame(width: 1, height: 16)

                // Live pixel size readout
                Text("\(outPxW) × \(outPxH)")
                    .font(StudioTheme.mono(11))
                    .foregroundStyle(StudioTheme.textMuted)
                    .monospacedDigit()

                if isModified || cropAspectPreset != .free {
                    Button("Reset") {
                        cropAspectPreset = .free
                        cropAspectPortrait = false
                        cropRect = CropGeometry.full
                    }
                    .buttonStyle(.plain)
                    .font(StudioTheme.ui(11.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .disabled(isSavingCrop)
                }

                Rectangle()
                    .fill(StudioTheme.borderHairline)
                    .frame(width: 1, height: 16)

                Button("Cancel") {
                    isCropping = false
                    cropRect = CropGeometry.full
                    cropAspectPreset = .free
                    cropAspectPortrait = false
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .disabled(isSavingCrop)

                Button(isSavingCrop ? "Saving…" : "Save Copy") {
                    saveCroppedCopy()
                }
                .buttonStyle(.plain)
                .font(StudioTheme.ui(12, weight: .semibold))
                .foregroundStyle(StudioTheme.bgCanvas)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(StudioTheme.textPrimary, in: Capsule())
                .disabled(isSavingCrop)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule()
                    .fill(StudioTheme.bgSurface.opacity(0.96))
                    .overlay(Capsule().stroke(StudioTheme.borderStrong, lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
            )
            .frame(height: barReserve)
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
                    isCropping = false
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
            library.lightboxAssetID = item.id
            library.selectedAssetID = item.id
        }
        .equatable()
    }

    func preloadNeighbors() {
        preloadTask?.cancel()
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

        // Tracked & cancellable off the main actor: warm immediate next/prev full-res photos FIRST
        // so stepping left/right is instant, then fill the surrounding filmstrip thumbs.
        preloadTask = Task.detached(priority: .utility) {
            for item in fullNeighbors where item.mediaType == .image {
                if Task.isCancelled { return }
                _ = await ThumbnailCache.shared.fullImage(for: item, lane: .grid)
            }
            for item in thumbSlice {
                if Task.isCancelled { return }
                if ThumbnailCache.shared.syncPreviewImage(for: item) == nil {
                    _ = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: smallSize, lane: .grid)
                }
            }
        }
    }

    // MARK: - Helpers

    func toolbarIconButton(_ systemName: String, isActive: Bool, help: String, action: @escaping () -> Void) -> some View {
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

    func navButton(_ systemName: String, action: @escaping () -> Void) -> some View {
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
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 68)
        .background(Color.clear)
    }
}
