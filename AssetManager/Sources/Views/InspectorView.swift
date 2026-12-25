import AppKit
import PDFKit
import SwiftUI

struct InspectorView: View {
    @Bindable var library: LibraryStore

    @ViewState private var previewImage: NSImage?
    @ViewState private var palette: [Color] = []
    @ViewState private var pdfMeta: (pageCount: Int, widthPt: CGFloat, heightPt: CGFloat, title: String?, author: String?)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text("INSPECTOR")
                    .font(StudioTheme.eyebrow(10))
                    .tracking(0.9)
                    .foregroundStyle(StudioTheme.textMuted)
                Spacer()
                Text("⌘I")
                    .font(StudioTheme.mono(10))
                    .foregroundStyle(StudioTheme.textMuted)
            }
            .padding(.horizontal, StudioTheme.panelInset)
            .padding(.top, 16)
            .padding(.bottom, 16)

            let visibleSelected = library.selectedAssets
            if library.lightboxAsset == nil && visibleSelected.count > 1 {
                let items = visibleSelected
                let totalBytes = items.reduce(Int64(0)) { $0 + $1.fileSize }
                let allFav = !items.isEmpty && items.allSatisfy { library.isFavorite($0) }
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(spacing: 8) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 26, weight: .light))
                                .foregroundStyle(StudioTheme.textSecondary)
                            Text("\(items.count.formatted()) items selected")
                                .font(StudioTheme.ui(14, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(StudioTheme.textPrimary)
                            Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .background(StudioTheme.bgDarkroom, in: RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )

                        VStack(spacing: 8) {
                            InspectorListActionButton(
                                icon: allFav ? "star.slash" : "star.fill",
                                title: allFav ? "Remove All from Favorites" : "Add All to Favorites"
                            ) {
                                library.toggleFavorites(items)
                            }

                            InspectorListActionButton(
                                icon: "folder",
                                title: "Reveal in Finder"
                            ) {
                                library.revealInFinder(items)
                            }

                            InspectorListActionButton(
                                icon: "doc.on.doc",
                                title: "Copy File Paths"
                            ) {
                                library.copyPaths(items)
                            }
                        }
                    }
                    .padding(.horizontal, StudioTheme.panelInset)
                    .padding(.bottom, 24)
                }
            } else if let asset = library.lightboxAsset ?? visibleSelected.first ?? library.selectedAsset {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        // Preview Thumbnail
                        Group {
                            if let previewImage {
                                Image(nsImage: previewImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                            } else {
                                Rectangle()
                                    .fill(StudioTheme.bgSurface)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 174)
                        .background(StudioTheme.bgDarkroom)
                        .clipShape(RoundedRectangle(cornerRadius: StudioTheme.radiusCard))
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusCard)
                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                        .onTapGesture {
                            library.lightboxAssetID = asset.id
                        }

                        // Filename & Storage Path
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .top, spacing: 8) {
                                Text(library.displayName(for: asset))
                                    .font(StudioTheme.ui(13.5, weight: .medium))
                                    .foregroundStyle(StudioTheme.textPrimary)
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                                    .truncationMode(.middle)

                                Spacer(minLength: 4)

                                InspectorIconButton(
                                    symbol: "pencil",
                                    help: library.usesVirtualRename(for: asset)
                                        ? "Rename in AssetManager (keeps NAS file unchanged)"
                                        : "Rename File on Disk"
                                ) {
                                    library.renamingAsset = asset
                                }
                            }

                            if library.isVirtualName(for: asset) {
                                Text("Original: \(asset.filename)")
                                    .font(StudioTheme.mono(10))
                                    .foregroundStyle(StudioTheme.textMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            let folderPath = asset.url.deletingLastPathComponent().path
                            HStack(alignment: .top, spacing: 8) {
                                let root = library.roots.first(where: { $0.id == asset.rootID })
                                let dotColor: Color = {
                                    guard let root else { return StudioTheme.textSecondary }
                                    if !library.isRootAccessible(root) { return StudioTheme.accentOffline }
                                    return root.kind == .local ? StudioTheme.textSecondary : StudioTheme.accentOnline
                                }()
                                Circle()
                                    .fill(dotColor)
                                    .frame(width: 6, height: 6)
                                    .padding(.top, 4)
                                Text(folderPath)
                                    .font(StudioTheme.mono(10))
                                    .foregroundStyle(StudioTheme.textSecondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }
                            .help(folderPath)
                        }

                        // Quick Actions
                        HStack(spacing: 8) {
                            inspectorAction("Reveal in Finder") {
                                library.revealInFinder(asset)
                            }
                            inspectorAction("Copy Path") {
                                library.copyPath(asset)
                            }
                        }

                        // Properties Table
                        VStack(alignment: .leading, spacing: 8) {
                            Text("PROPERTIES")
                                .font(StudioTheme.eyebrow(10))
                                .tracking(0.9)
                                .foregroundStyle(StudioTheme.textMuted)

                            if asset.isPDF {
                                if let pages = pdfMeta?.pageCount ?? asset.pageCount, pages > 0 {
                                    metaRow("Pages", pages.formatted())
                                }
                                if let meta = pdfMeta, meta.widthPt > 0, meta.heightPt > 0 {
                                    metaRow("Page Size", Self.formattedPDFPageSize(widthPt: meta.widthPt, heightPt: meta.heightPt))
                                }
                                if let title = pdfMeta?.title, !title.isEmpty {
                                    metaRow("Title", title)
                                }
                                if let author = pdfMeta?.author, !author.isEmpty {
                                    metaRow("Author", author)
                                }
                            } else {
                                metaRow("Dimensions", asset.dimensionsText)
                                if asset.isAnimated, let frames = asset.frameCount {
                                    metaRow("Frames", frames.formatted())
                                    if let length = asset.formattedAnimationDuration {
                                        metaRow("Duration", length)
                                    }
                                }
                            }
                            metaRow("File Size", asset.formattedSize)
                            metaRow("Format", asset.fileExtension.uppercased())
                            metaRow("Modified", asset.dateModified.formatted(date: .abbreviated, time: .shortened))
                            if let tool = asset.sourceTool {
                                metaRow("Downloader", tool)
                            }
                            if let source = asset.sourceURL {
                                metaRow("Source", URL(string: source)?.host ?? source)
                            }
                        }

                        // Dominant Color Palette
                        if !palette.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("DOMINANT PALETTE")
                                    .font(StudioTheme.eyebrow(10))
                                    .tracking(0.9)
                                    .foregroundStyle(StudioTheme.textMuted)

                                HStack(spacing: 8) {
                                    ForEach(Array(palette.enumerated()), id: \.offset) { _, color in
                                        let hex = Self.hexString(for: color)
                                        PaletteSwatchButton(color: color, hex: hex) {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(hex, forType: .string)
                                            library.showToast("Copied \(hex)", icon: "doc.on.doc")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, StudioTheme.panelInset)
                    .padding(.bottom, 24)
                }
                .task(id: asset.id) {
                    // Clear stale thumbnail/palette/PDF metadata immediately so the previous asset never lingers under the new name.
                    previewImage = ThumbnailCache.shared.syncPreviewImage(for: asset)
                        ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
                    palette = []
                    pdfMeta = nil
                    // Debounce rapid arrow-key navigation so holding a key doesn't queue competing viewer-lane decodes & palettes.
                    try? await Task.sleep(for: .milliseconds(45))
                    guard !Task.isCancelled else { return }
                    let pdfTask: Task<(pageCount: Int, widthPt: CGFloat, heightPt: CGFloat, title: String?, author: String?)?, Never>? = asset.isPDF
                        ? Task.detached(priority: .utility) { [url = asset.url] in
                            Self.readPDFMetadata(from: url)
                        }
                        : nil
                    defer { pdfTask?.cancel() }
                    let loaded = await ThumbnailCache.shared.thumbnail(
                        for: asset,
                        maxPixelSize: CGFloat(ThumbnailCache.smallTier),
                        lane: .viewer
                    )?.nsImage
                    guard !Task.isCancelled else { return }
                    if let loaded {
                        previewImage = loaded
                    }
                    if let pdfTask {
                        let meta = await pdfTask.value
                        guard !Task.isCancelled else { return }
                        pdfMeta = meta
                    }
                    let colors = await ThumbnailCache.shared.dominantPalette(for: asset)
                    guard !Task.isCancelled else { return }
                    palette = colors
                }
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Text("No asset selected")
                        .font(StudioTheme.ui(12.5, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                    Text("Click any item to inspect metadata, path, and color palette.")
                        .font(StudioTheme.ui(11.5))
                        .foregroundStyle(StudioTheme.textMuted)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(StudioTheme.bgSidebar)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(StudioTheme.borderHairline)
                .frame(width: 1)
        }
    }

    private func inspectorAction(_ title: String, action: @escaping () -> Void) -> some View {
        InspectorCompactActionButton(title: title, action: action)
    }

    nonisolated static func readPDFMetadata(
        from url: URL
    ) -> (pageCount: Int, widthPt: CGFloat, heightPt: CGFloat, title: String?, author: String?)? {
        guard let doc = PDFDocument(url: url), !doc.isLocked else { return nil }
        let pageCount = doc.pageCount
        guard pageCount > 0 else { return nil }
        var widthPt: CGFloat = 0
        var heightPt: CGFloat = 0
        if let page = doc.page(at: 0) {
            let box = page.bounds(for: .cropBox)
            let rotation = ((page.rotation % 360) + 360) % 360
            let rawW = (rotation == 90 || rotation == 270) ? box.height : box.width
            let rawH = (rotation == 90 || rotation == 270) ? box.width : box.height
            if rawW.isFinite && rawH.isFinite && abs(rawW) > 0 && abs(rawH) > 0 && abs(rawW) < 1_000_000 && abs(rawH) < 1_000_000 {
                widthPt = abs(rawW)
                heightPt = abs(rawH)
            }
        }
        let attrs = doc.documentAttributes
        let rawTitle = (attrs?[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAuthor = (attrs?[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
        let author = (rawAuthor?.isEmpty == false) ? rawAuthor : nil
        return (pageCount: pageCount, widthPt: widthPt, heightPt: heightPt, title: title, author: author)
    }

    nonisolated static func formattedPDFPageSize(widthPt: CGFloat, heightPt: CGFloat) -> String {
        guard widthPt.isFinite, heightPt.isFinite,
              widthPt > 0, heightPt > 0,
              widthPt < 1_000_000, heightPt < 1_000_000 else { return "—" }
        let w = Int(widthPt.rounded())
        let h = Int(heightPt.rounded())
        guard w > 0, h > 0 else { return "—" }

        let minPt = min(widthPt, heightPt)
        let maxPt = max(widthPt, heightPt)
        let isLandscape = widthPt > heightPt

        let isoMatches: [(name: String, shortPt: CGFloat, longPt: CGFloat, shortIn: String, longIn: String)] = [
            ("A5", 419.5, 595.3, "5.8", "8.3"),
            ("A4", 595.3, 841.9, "8.3", "11.7"),
            ("A3", 841.9, 1190.6, "11.7", "16.5")
        ]
        for iso in isoMatches {
            if abs(minPt - iso.shortPt) <= 3.0 && abs(maxPt - iso.longPt) <= 3.0 {
                let dims = isLandscape ? "\(iso.longIn) × \(iso.shortIn)" : "\(iso.shortIn) × \(iso.longIn)"
                return "\(dims) in (\(iso.name))"
            }
        }

        let wIn = widthPt / 72.0
        let hIn = heightPt / 72.0
        let wHalf = (wIn * 2.0).rounded() / 2.0
        let hHalf = (hIn * 2.0).rounded() / 2.0
        if wIn >= 3.0, hIn >= 3.0, wIn <= 48.0, hIn <= 48.0,
           abs(widthPt - wHalf * 72.0) <= 2.0,
           abs(heightPt - hHalf * 72.0) <= 2.0 {
            let fmt: (CGFloat) -> String = { v in
                v.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(v))" : String(format: "%.1f", v)
            }
            return "\(fmt(wHalf)) × \(fmt(hHalf)) in"
        }

        return "\(w) × \(h) pt"
    }

    /// Formats a SwiftUI `Color` as uppercase `#RRGGBB` in sRGB for click-to-copy swatches.
    nonisolated static func hexString(for color: Color) -> String {
        hexString(forNSColor: NSColor(color))
    }

    nonisolated static func hexString(forNSColor nsColor: NSColor) -> String {
        guard let rgb = nsColor.usingColorSpace(.sRGB) else { return "#000000" }
        let r = Int((min(max(rgb.redComponent, 0), 1) * 255).rounded())
        let g = Int((min(max(rgb.greenComponent, 0), 1) * 255).rounded())
        let b = Int((min(max(rgb.blueComponent, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func metaRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(StudioTheme.ui(11.5))
                .foregroundStyle(StudioTheme.textMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            Text(value)
                .font(StudioTheme.mono(11))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(value)
        }
    }
}

private struct InspectorListActionButton: View {
    let icon: String
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Text(title)
                    .font(StudioTheme.ui(12.5, weight: .medium))
                    .lineLimit(1)
                Spacer()
            }
            .foregroundStyle(StudioTheme.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: StudioTheme.controlHeight)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isHovered ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .stroke(isHovered ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct InspectorCompactActionButton: View {
    let title: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(StudioTheme.ui(11.5, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.88)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: StudioTheme.controlHeight)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(isHovered ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
    }
}

private struct InspectorIconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .fill(isHovered ? StudioTheme.bgSurfaceHover : StudioTheme.bgSurface)
                        .overlay(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                                .stroke(isHovered ? StudioTheme.borderStrong : StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
        .help(help)
    }
}

private struct PaletteSwatchButton: View {
    let color: Color
    let hex: String
    let action: () -> Void
    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                .fill(color)
                .frame(height: 24)
                .overlay(
                    RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                        .stroke(Color.white.opacity(isHovered ? 0.38 : 0.12), lineWidth: 1)
                )
                .scaleEffect(isHovered && !StudioMotion.shouldReduceMotion ? 1.04 : 1.0)
                .animation(StudioMotion.easeOut(duration: 0.12), value: isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .onHover { isHovered = $0 }
        .help("Copy \(hex)")
    }
}
