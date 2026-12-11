import AppKit
import AVKit
import CoreImage
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

extension LightboxView {
    // MARK: - Interactive Crop Overlay

    func cropOverlay(imageWidth: CGFloat, imageHeight: CGFloat) -> some View {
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
    func saveCroppedCopy() {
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

    var filmstripView: some View {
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
