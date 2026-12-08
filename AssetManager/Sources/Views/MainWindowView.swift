import SwiftUI

struct MainWindowView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager
    @Bindable var updater: UpdateChecker
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // Core 3-Pane Layout
            HStack(spacing: 0) {
                SidebarView(library: library, downloads: downloads)

                VStack(spacing: 0) {
                    topToolbar
                    AssetGridContainer(library: library)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if library.isInspectorVisible {
                    InspectorView(library: library)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .background(StudioTheme.bgCanvas)

            // Anchored Bottom-Left Download Queue Popover
            if downloads.isQueuePopoverPresented {
                DownloadQueuePopover(downloads: downloads)
                    .padding(.leading, 14)
                    .padding(.bottom, 76)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Full-Window Lightbox Darkroom Focus Mode
            if let activeLightbox = library.lightboxAsset {
                LightboxView(asset: activeLightbox, library: library)
                    .transition(.opacity)
                    .zIndex(20)
            }

            // Spotlight-Style ⌘D URL Intake Modal
            if downloads.isIntakeModalPresented {
                URLIntakeModal(downloads: downloads, library: library)
                    .transition(.opacity)
                    .zIndex(30)
            }

            // Software Update Modal (AssetManager -> Check for Updates…)
            if updater.isPresented {
                UpdateModalView(updater: updater)
                    .transition(.opacity)
                    .zIndex(40)
            }
        }
        .animation(.easeOut(duration: 0.16), value: library.isInspectorVisible)
        .animation(.easeOut(duration: 0.15), value: downloads.isQueuePopoverPresented)
        .animation(.easeOut(duration: 0.15), value: downloads.isIntakeModalPresented)
        .animation(.easeOut(duration: 0.15), value: updater.isPresented)
        .animation(.easeOut(duration: 0.15), value: library.lightboxAssetID)
        .preferredColorScheme(.dark)
        .onAppear {
            downloads.onDownloadCompleted = { [weak library] in
                Task { @MainActor in
                    await library?.refreshAll()
                }
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 14) {
            // Breadcrumb + count chip
            HStack(spacing: 7) {
                Text(library.breadcrumbTitle.parent)
                    .font(StudioTheme.ui(13))
                    .foregroundStyle(StudioTheme.textSecondary)
                Text("/")
                    .font(StudioTheme.ui(13))
                    .foregroundStyle(StudioTheme.textMuted)
                Text(library.breadcrumbTitle.current)
                    .font(StudioTheme.ui(13.5, weight: .medium))
                    .foregroundStyle(StudioTheme.textPrimary)

                Text("\(library.filteredAssets.count)")
                    .font(StudioTheme.mono(10.5))
                    .foregroundStyle(StudioTheme.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(StudioTheme.bgSurface, in: Capsule())
            }

            Spacer(minLength: 8)

            // Minimal Search Bar
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5))
                    .foregroundStyle(StudioTheme.textMuted)

                TextField("Search assets, format, URL...", text: $library.searchQuery)
                    .textFieldStyle(.plain)
                    .font(StudioTheme.ui(12))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .focused($isSearchFocused)

                if !library.searchQuery.isEmpty {
                    Button {
                        library.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("⌘K")
                        .font(StudioTheme.mono(10, weight: .medium))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(StudioTheme.bgChip, in: RoundedRectangle(cornerRadius: 4))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: 260)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(StudioTheme.bgSurface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(StudioTheme.borderHairline, lineWidth: 1)
                    )
            )

            Spacer(minLength: 8)

            // Right Controls: Compact Scale Slider + Single Animated View Switcher + URL CTA + Inspector Toggle
            HStack(spacing: 10) {
                scaleSlider
                viewModeIconButton

                Button {
                    downloads.isIntakeModalPresented = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text("URL")
                            .font(StudioTheme.ui(12, weight: .medium))
                        Text("⌘D")
                            .font(StudioTheme.mono(10, weight: .medium))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                    .foregroundStyle(StudioTheme.bgCanvas)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(StudioTheme.textPrimary, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)

                Button {
                    library.isInspectorVisible.toggle()
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13))
                        .foregroundStyle(library.isInspectorVisible ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 30, height: 28)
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
                .help("Toggle Inspector (⌘I)")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 54)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
        .background {
            // Hidden shortcut button for ⌘K search focus
            Button("") { isSearchFocused = true }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
        }
    }

    private var scaleSlider: some View {
        HStack(spacing: 5) {
            Image(systemName: "square.grid.3x3")
                .font(.system(size: 9))
                .foregroundStyle(StudioTheme.textMuted)

            Slider(value: $library.thumbnailScale, in: 130...380)
                .controlSize(.mini)
                .tint(StudioTheme.textSecondary)
                .frame(width: 72)

            Image(systemName: "square")
                .font(.system(size: 9))
                .foregroundStyle(StudioTheme.textMuted)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(StudioTheme.bgSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(StudioTheme.borderHairline, lineWidth: 1)
                )
        )
        .help("Thumbnail Size (⌘- / ⌘=)")
    }

    private var viewModeIconButton: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                library.viewMode = library.viewMode == .masonry ? .uniform : .masonry
            }
        } label: {
            Image(systemName: library.viewMode == .masonry ? "rectangle.3.group" : "square.grid.2x2")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(StudioTheme.textPrimary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 30, height: 28)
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
        .help(library.viewMode == .masonry ? "Switch to Uniform Grid (⌘⇧G)" : "Switch to Masonry Grid (⌘⇧G)")
    }
}
