import AppKit
import SwiftUI

struct InspectorView: View {
    @Bindable var library: LibraryStore

    @ViewState private var previewImage: NSImage?
    @ViewState private var palette: [Color] = []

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
            .padding(.top, 18)
            .padding(.bottom, 14)

            if library.selectedAssetIDs.count > 1 {
                let items = library.selectedAssets
                let totalBytes = items.reduce(Int64(0)) { $0 + $1.fileSize }
                let allFav = !items.isEmpty && items.allSatisfy { library.isFavorite($0) }
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(spacing: 8) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 26, weight: .light))
                                .foregroundStyle(StudioTheme.textSecondary)
                            Text("\(items.count) items selected")
                                .font(StudioTheme.ui(14, weight: .medium))
                                .foregroundStyle(StudioTheme.textPrimary)
                            Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textSecondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                        .background(StudioTheme.bgDarkroom, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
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
            } else if let asset = library.selectedAsset {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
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
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                        .onTapGesture {
                            library.lightboxAssetID = asset.id
                        }

                        // Filename & Storage Path
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text(library.displayName(for: asset))
                                    .font(StudioTheme.ui(13.5, weight: .medium))
                                    .foregroundStyle(StudioTheme.textPrimary)
                                    .textSelection(.enabled)
                                    .lineLimit(2)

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

                            HStack(spacing: 6) {
                                let root = library.roots.first(where: { $0.id == asset.rootID })
                                let dotColor: Color = {
                                    guard let root else { return StudioTheme.textSecondary }
                                    if !library.isRootAccessible(root) { return StudioTheme.accentOffline }
                                    return root.kind == .local ? StudioTheme.textSecondary : StudioTheme.accentOnline
                                }()
                                Circle()
                                    .fill(dotColor)
                                    .frame(width: 6, height: 6)
                                Text(asset.url.deletingLastPathComponent().path)
                                    .font(StudioTheme.mono(10))
                                    .foregroundStyle(StudioTheme.textSecondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }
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
                        VStack(alignment: .leading, spacing: 10) {
                            Text("PROPERTIES")
                                .font(StudioTheme.eyebrow(10))
                                .tracking(0.9)
                                .foregroundStyle(StudioTheme.textMuted)

                            metaRow("Dimensions", asset.dimensionsText)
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

                                HStack(spacing: 6) {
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
                    // Clear stale thumbnail/palette immediately so the previous asset never lingers under the new name.
                    previewImage = ThumbnailCache.shared.syncPreviewImage(for: asset)
                        ?? ThumbnailCache.shared.cachedMicroThumbnail(for: asset)
                    palette = []
                    // Debounce rapid arrow-key navigation so holding a key doesn't queue competing viewer-lane decodes & palettes.
                    try? await Task.sleep(for: .milliseconds(45))
                    guard !Task.isCancelled else { return }
                    let loaded = await ThumbnailCache.shared.thumbnail(
                        for: asset,
                        maxPixelSize: CGFloat(ThumbnailCache.smallTier),
                        lane: .viewer
                    )?.nsImage
                    guard !Task.isCancelled else { return }
                    if let loaded {
                        previewImage = loaded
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
            Spacer(minLength: 8)
            Text(value)
                .font(StudioTheme.mono(11))
                .foregroundStyle(StudioTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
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
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                Text(title)
                    .font(StudioTheme.ui(12, weight: .medium))
                Spacer()
            }
            .foregroundStyle(StudioTheme.textPrimary)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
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
        .buttonStyle(.plain)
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
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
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
        .buttonStyle(.plain)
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
        .buttonStyle(.plain)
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
                .scaleEffect(isHovered ? 1.04 : 1.0)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Copy \(hex)")
    }
}
