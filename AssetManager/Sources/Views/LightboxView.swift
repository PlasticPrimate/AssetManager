import AVKit
import SwiftUI

struct LightboxView: View {
    let asset: AssetItem
    @Bindable var library: LibraryStore

    @ViewState private var fullImage: NSImage?
    @ViewState private var player: AVPlayer?
    @ViewState private var zoomScale: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 0) {
            // Top Floating Darkroom Header
            HStack(spacing: 12) {
                Button {
                    library.lightboxAssetID = nil
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(library.breadcrumbTitle.current)
                            .font(StudioTheme.ui(12, weight: .medium))
                    }
                    .foregroundStyle(StudioTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(StudioTheme.bgSurface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(StudioTheme.borderHairline, lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])

                Spacer()

                HStack(spacing: 10) {
                    Text(asset.filename)
                        .font(StudioTheme.ui(13, weight: .medium))
                        .foregroundStyle(StudioTheme.textPrimary)
                        .lineLimit(1)
                    Text("·")
                        .foregroundStyle(StudioTheme.textMuted)
                    Text("\(asset.dimensionsText)  ·  \(asset.formattedSize)")
                        .font(StudioTheme.mono(11.5))
                        .foregroundStyle(StudioTheme.textSecondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    if asset.mediaType == .image {
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                zoomScale = zoomScale > 1.0 ? 1.0 : 2.0
                            }
                        } label: {
                            Text("\(Int(zoomScale * 100))%")
                                .font(StudioTheme.mono(11))
                                .foregroundStyle(StudioTheme.textSecondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(StudioTheme.bgSurface)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6)
                                                .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        library.revealInFinder(asset)
                    } label: {
                        Text("Finder")
                            .font(StudioTheme.ui(11.5, weight: .medium))
                            .foregroundStyle(StudioTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(StudioTheme.bgSurface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                    )
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            library.isInspectorVisible.toggle()
                        }
                    } label: {
                        Text("Info ⌘I")
                            .font(StudioTheme.ui(11.5, weight: .medium))
                            .foregroundStyle(library.isInspectorVisible ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(library.isInspectorVisible ? StudioTheme.bgChip : StudioTheme.bgSurface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 12)
            .background(StudioTheme.bgDarkroom.opacity(0.95))
            .overlay(alignment: .bottom) {
                Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
            }

            // Center Stage
            HStack(spacing: 0) {
                ZStack {
                    StudioTheme.bgDarkroom

                    Group {
                        switch asset.mediaType {
                        case .video:
                            if let player {
                                VideoPlayer(player: player)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .padding(32)
                            } else {
                                ProgressView()
                            }
                        case .image, .design, .other:
                            if let fullImage {
                                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                                    Image(nsImage: fullImage)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .scaleEffect(zoomScale)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .onTapGesture(count: 2) {
                                            withAnimation(.easeOut(duration: 0.18)) {
                                                zoomScale = zoomScale > 1.0 ? 1.0 : 2.0
                                            }
                                        }
                                }
                                .padding(28)
                            } else {
                                ProgressView()
                            }
                        }
                    }

                    // Left / Right Chevrons
                    HStack {
                        navButton("chevron.left") {
                            library.stepLightbox(by: -1)
                        }
                        Spacer()
                        navButton("chevron.right") {
                            library.stepLightbox(by: 1)
                        }
                    }
                    .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if library.isInspectorVisible {
                    InspectorView(library: library)
                }
            }

            // Bottom Filmstrip Scrubber
            filmstripView
        }
        .background(StudioTheme.bgDarkroom)
        .task(id: asset.id) {
            zoomScale = 1.0
            player?.pause()
            player = nil
            fullImage = nil

            if asset.mediaType == .video {
                let avPlayer = AVPlayer(url: asset.url)
                player = avPlayer
                avPlayer.play()
            } else if asset.mediaType == .image {
                if let img = await ThumbnailCache.shared.fullImage(for: asset.url)?.nsImage {
                    fullImage = img
                } else {
                    fullImage = await ThumbnailCache.shared.thumbnail(for: asset, maxPixelSize: 1600)?.nsImage
                }
            } else {
                fullImage = await ThumbnailCache.shared.thumbnail(for: asset, maxPixelSize: 1400)?.nsImage
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
        .onKeyPress(.leftArrow) {
            library.stepLightbox(by: -1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            library.stepLightbox(by: 1)
            return .handled
        }
    }

    private func navButton(_ systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(StudioTheme.textSecondary)
                .frame(width: 36, height: 36)
                .background(
                    Circle()
                        .fill(StudioTheme.bgSurface.opacity(0.9))
                        .overlay(
                            Circle().stroke(StudioTheme.borderHairline, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private var filmstripView: some View {
        let items = library.filteredAssets
        let currentIdx = items.firstIndex(where: { $0.id == asset.id }) ?? 0
        let start = max(0, currentIdx - 6)
        let end = min(items.count, currentIdx + 7)
        let slice = items.isEmpty ? [] : Array(items[start..<end])

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(slice) { item in
                    FilmstripThumb(
                        item: item,
                        isActive: item.id == asset.id
                    ) {
                        library.lightboxAssetID = item.id
                        library.selectedAssetID = item.id
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .frame(height: 76)
        .background(StudioTheme.bgDarkroom)
        .overlay(alignment: .top) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }
}

private struct FilmstripThumb: View {
    let item: AssetItem
    let isActive: Bool
    let action: () -> Void

    @ViewState private var thumb: NSImage?

    var body: some View {
        Button(action: action) {
            Group {
                if let thumb {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(StudioTheme.bgSurface)
                }
            }
            .frame(width: isActive ? 74 : 56, height: isActive ? 50 : 42)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(isActive ? StudioTheme.accentFocus : Color.white.opacity(0.08), lineWidth: isActive ? 2 : 1)
            )
            .opacity(isActive ? 1.0 : 0.58)
        }
        .buttonStyle(.plain)
        .task(id: item.id) {
            thumb = await ThumbnailCache.shared.thumbnail(for: item, maxPixelSize: 180)?.nsImage
        }
    }
}
