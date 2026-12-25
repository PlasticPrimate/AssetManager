import AppKit
import Sparkle
import SwiftUI

@MainActor
private final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (@MainActor () -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

/// Owns one independent `LibraryStore` session per open macOS window while sharing the single
/// app-wide `LibraryCore`, `DownloadManager`, and `WindowRegistry`.
private struct WindowSessionHost: View {
    let downloads: DownloadManager
    let windowRegistry: WindowRegistry
    @ViewState private var library: LibraryStore
    @Environment(\.openWindow) private var openWindow

    init(
        core: LibraryCore,
        downloads: DownloadManager,
        windowRegistry: WindowRegistry,
        launchRequest: WindowLaunchRequest
    ) {
        self.downloads = downloads
        self.windowRegistry = windowRegistry
        _library = ViewState(initialValue: LibraryStore(core: core, launchRequest: launchRequest))
    }

    var body: some View {
        MainWindowView(library: library, downloads: downloads, windowRegistry: windowRegistry)
            // Smallest size that still fits the sidebar, Inspector and a usable grid.
            .frame(minWidth: 720, minHeight: 480)
            .onAppear {
                let open = openWindow
                library.openInNewWindow = { request in
                    open(id: "main", value: request)
                }
            }
    }
}

private struct AssetManagerCommands: Commands {
    let core: LibraryCore
    let windowRegistry: WindowRegistry
    let updater: SPUUpdater
    @Environment(\.openWindow) private var openWindow

    private var activeLibrary: LibraryStore? {
        windowRegistry.activeSession
    }

    private func dismissTransientMenus(in library: LibraryStore) {
        library.isSortMenuOpen = false
        library.isLayoutMenuOpen = false
        _ = library.dismissActiveDropdown?()
    }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            CheckForUpdatesMenuItem(updater: updater)
        }

        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                guard let library = activeLibrary else { return }
                dismissTransientMenus(in: library)
                library.endHeroZoomNow()
                library.lightboxAssetID = nil
                library.selection = .settings
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(activeLibrary == nil)
        }

        CommandGroup(replacing: .newItem) {
            Button("New Window") {
                openWindow(id: "main", value: WindowLaunchRequest())
            }
            .keyboardShortcut("n", modifiers: .command)

            Divider()

            Button("Download from URL...") {
                guard let library = activeLibrary else { return }
                dismissTransientMenus(in: library)
                library.endHeroZoomNow()
                library.lightboxAssetID = nil
                library.selection = .downloads
                library.focusDownloadURLTrigger += 1
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(activeLibrary == nil)

            Button("New Library Folder...") {
                guard let library = activeLibrary else { return }
                library.libraryFolderEditor = LibraryFolderEditorRequest(
                    mode: .create(parentID: nil, initialAssetPath: nil)
                )
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(activeLibrary == nil)

            Button("Add Local or ZimaOS Folder...") {
                activeLibrary?.addStorageRootViaPanel()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(activeLibrary == nil)

            Divider()

            Button("Refresh Library") {
                let target = activeLibrary ?? core.preferredToastSession ?? core.activeSessions.first
                Task { await target?.refreshAll() }
            }
            .keyboardShortcut("r", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
            Button("Search Library") {
                activeLibrary?.requestSearchFocus()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(activeLibrary == nil)

            Button("Toggle Sidebar") {
                guard let library = activeLibrary else { return }
                dismissTransientMenus(in: library)
                if library.lightboxAsset?.isPDF == true, let togglePDFSidebar = library.activePDFToggleSidebar {
                    togglePDFSidebar()
                } else {
                    library.isSidebarVisible.toggle()
                }
            }
            .keyboardShortcut("\\", modifiers: .command)
            .disabled(activeLibrary == nil)

            Button("Toggle Inspector") {
                guard let library = activeLibrary else { return }
                dismissTransientMenus(in: library)
                library.isInspectorVisible.toggle()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(activeLibrary == nil)

            Button("Next Layout") {
                guard let library = activeLibrary else { return }
                withAnimation(GridMotion.layoutChange) { library.viewMode = library.viewMode.next }
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(activeLibrary == nil)

            Button("Tidy Columns") {
                guard let library = activeLibrary else { return }
                if StudioMotion.shouldReduceMotion {
                    library.tidyColumns()
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.94)) { library.tidyColumns() }
                }
            }
            .disabled(activeLibrary == nil || activeLibrary?.viewMode != .masonry || activeLibrary?.sortOrder != .custom)

            Button("Smaller Thumbnails") {
                guard let library = activeLibrary else { return }
                if library.lightboxAsset != nil {
                    library.pendingLightboxZoomDelta = -0.25
                    library.lightboxZoomTrigger += 1
                } else {
                    library.gridSizeStep = max(1, library.gridSizeStep - 1)
                }
            }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(activeLibrary == nil)

            Button("Larger Thumbnails") {
                guard let library = activeLibrary else { return }
                if library.lightboxAsset != nil {
                    library.pendingLightboxZoomDelta = 0.25
                    library.lightboxZoomTrigger += 1
                } else {
                    library.gridSizeStep = min(7, library.gridSizeStep + 1)
                }
            }
            .keyboardShortcut("=", modifiers: .command)
            .disabled(activeLibrary == nil)
        }
    }
}

@main
struct AssetManagerApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @ViewState private var core: LibraryCore
    @ViewState private var downloads: DownloadManager
    @ViewState private var windowRegistry = WindowRegistry()
    private let updaterController: SPUStandardUpdaterController

    init() {
        let sharedCore = LibraryCore()
        let sharedDownloads = DownloadManager()
        sharedCore.attachDownloads(sharedDownloads)
        _core = ViewState(initialValue: sharedCore)
        _downloads = ViewState(initialValue: sharedDownloads)
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    var body: some Scene {
        WindowGroup(id: "main", for: WindowLaunchRequest.self) { $request in
            WindowSessionHost(
                core: core,
                downloads: downloads,
                windowRegistry: windowRegistry,
                launchRequest: request
            )
            .onAppear {
                let sharedCore = core
                let sharedDownloads = downloads
                appDelegate.onWillTerminate = {
                    sharedCore.flushPendingWrites()
                    sharedDownloads.terminateAllActiveProcesses()
                }
            }
        } defaultValue: {
            WindowLaunchRequest()
        }
        .windowStyle(.hiddenTitleBar)
        // The window itself stops at that size. Without this only the content refused to shrink: the
        // window kept shrinking around it, pushing the content (and the traffic lights) sideways.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1440, height: 900)
        .commands {
            AssetManagerCommands(
                core: core,
                windowRegistry: windowRegistry,
                updater: updaterController.updater
            )
        }
    }
}
