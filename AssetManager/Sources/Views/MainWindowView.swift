import SwiftUI

struct MainWindowView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Core 3-Pane Layout
            HStack(spacing: 0) {
                if library.isSidebarVisible {
                    SidebarView(library: library, downloads: downloads)
                        .transition(.move(edge: .leading))
                }

                if library.selection == .downloads {
                    DownloadCenterView(downloads: downloads, library: library)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        topToolbar
                        AssetGridContainer(library: library)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                    )

                    if library.isInspectorVisible {
                        InspectorView(library: library)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
            .background(StudioTheme.bgCanvas)
            .ignoresSafeArea(.container, edges: .top)

            // Single pixel-locked sidebar toggle button (never moves or flashes when toggling)
            if library.lightboxAsset == nil {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        library.isSidebarVisible.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13))
                        .foregroundStyle(library.isSidebarVisible ? StudioTheme.textSecondary : StudioTheme.textPrimary)
                        .frame(width: 28, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(library.isSidebarVisible ? "Hide Sidebar (⌘\\)" : "Show Sidebar (⌘\\)")
                .padding(.leading, 82)
                .frame(height: 48)
                .ignoresSafeArea(.container, edges: .top)
                .zIndex(10)
            }

            // Full-Window Lightbox Darkroom Focus Mode
            if let activeLightbox = library.lightboxAsset {
                LightboxView(asset: activeLightbox, library: library)
                    .transition(.opacity)
                    .zIndex(20)
            }
        }
        .animation(.easeOut(duration: 0.18), value: library.isSidebarVisible)
        .animation(.easeOut(duration: 0.16), value: library.isInspectorVisible)
        .animation(.easeOut(duration: 0.15), value: library.lightboxAssetID)
        .preferredColorScheme(.dark)
        .background(WindowChromeConfigurator(topBarHeight: 48))
        .background {
            Group {
                Button("") { library.requestSearchFocus() }
                    .keyboardShortcut("f", modifiers: .control)
                Button("") { library.requestSearchFocus() }
                    .keyboardShortcut("k", modifiers: .command)
            }
            .hidden()
        }
        .onAppear {
            let store = library
            downloads.onDownloadCompleted = { [weak store] in
                Task { @MainActor in
                    await store?.refreshAll()
                }
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 12) {
            // Clear traffic lights + pinned sidebar toggle when sidebar is collapsed
            if !library.isSidebarVisible {
                Spacer().frame(width: 102)
            }

            // Breadcrumb + count chip (aligned dead-center with traffic lights)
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

            Spacer(minLength: 12)

            // Right Controls: Snapping Scale Slider + Animated Grid Switcher + Info Inspector
            HStack(spacing: 10) {
                scaleSlider
                viewModeIconButton

                Button {
                    library.isInspectorVisible.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 13.5))
                        .foregroundStyle(library.isInspectorVisible ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 30, height: 26)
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
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(StudioTheme.bgCanvas)
        .overlay(alignment: .bottom) {
            Rectangle().fill(StudioTheme.borderHairline).frame(height: 1)
        }
    }

    private var scaleSlider: some View {
        Slider(value: $library.gridSizeStep, in: 1...7, step: 1)
            .controlSize(.mini)
            .tint(StudioTheme.textSecondary)
            .frame(width: 88)
            .help("Thumbnail Size · \(library.gridColumnCount) columns (⌘- / ⌘=)")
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
                .frame(width: 30, height: 26)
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
