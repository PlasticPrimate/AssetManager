import SwiftUI

struct MainWindowView: View {
    @Bindable var library: LibraryStore
    @Bindable var downloads: DownloadManager
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // Core 3-Pane Layout
            HStack(spacing: 0) {
                if library.isSidebarVisible {
                    SidebarView(library: library, downloads: downloads)
                        .transition(.move(edge: .leading).combined(with: .opacity))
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

                    if library.isInspectorVisible {
                        InspectorView(library: library)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
            .background(StudioTheme.bgCanvas)
            .ignoresSafeArea(.container, edges: .top)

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
        .onAppear {
            downloads.onDownloadCompleted = { [weak library] in
                Task { @MainActor in
                    await library?.refreshAll()
                }
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 12) {
            if !library.isSidebarVisible {
                Spacer().frame(width: 64)
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        library.isSidebarVisible = true
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 13))
                        .foregroundStyle(StudioTheme.textSecondary)
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show Sidebar (⌘\\)")
            }

            // Breadcrumb + count chip (aligned in line with macOS traffic lights)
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
                    library.selection = .downloads
                    downloads.focusURLInputTrigger += 1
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
        .background {
            // Hidden shortcut button for ⌘K search focus
            Button("") { isSearchFocused = true }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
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
