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

@main
struct AssetManagerApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @ViewState private var library = LibraryStore()
    @ViewState private var downloads = DownloadManager()
    private let updaterController: SPUStandardUpdaterController

    init() {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    var body: some Scene {
        WindowGroup {
            MainWindowView(library: library, downloads: downloads)
                // Smallest size that still fits the sidebar, Inspector and a usable grid.
                .frame(minWidth: 720, minHeight: 480)
                .onAppear {
                    let lib = library
                    let dl = downloads
                    appDelegate.onWillTerminate = {
                        lib.flushPendingWrites()
                        dl.terminateAllActiveProcesses()
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        // The window itself stops at that size. Without this only the content refused to shrink: the
        // window kept shrinking around it, pushing the content (and the traffic lights) sideways.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesMenuItem(updater: updaterController.updater)
            }

            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    library.endHeroZoomNow()
                    library.lightboxAssetID = nil
                    library.selection = .settings
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(after: .newItem) {
                Button("Download from URL...") {
                    library.endHeroZoomNow()
                    library.lightboxAssetID = nil
                    library.selection = .downloads
                    downloads.focusURLInputTrigger += 1
                }
                .keyboardShortcut("d", modifiers: .command)

                Button("New Library Folder...") {
                    library.libraryFolderEditor = LibraryFolderEditorRequest(
                        mode: .create(parentID: nil, initialAssetPath: nil)
                    )
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("Add Local or ZimaOS Folder...") {
                    library.addStorageRootViaPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Divider()

                Button("Refresh Library") {
                    Task { await library.refreshAll() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }

            CommandGroup(after: .sidebar) {
                Button("Search Library") {
                    library.requestSearchFocus()
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("Toggle Sidebar") {
                    if library.lightboxAsset?.isPDF == true, let togglePDFSidebar = library.activePDFToggleSidebar {
                        togglePDFSidebar()
                    } else {
                        library.isSidebarVisible.toggle()
                    }
                }
                .keyboardShortcut("\\", modifiers: .command)

                Button("Toggle Inspector") {
                    library.isInspectorVisible.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("Next Layout") {
                    withAnimation(GridMotion.layoutChange) { library.viewMode = library.viewMode.next }
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])

                Button("Tidy Columns") {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.94)) { library.tidyColumns() }
                }
                .disabled(library.viewMode != .masonry || library.sortOrder != .custom)

                Button("Smaller Thumbnails") {
                    if library.lightboxAsset != nil {
                        library.pendingLightboxZoomDelta = -0.25
                        library.lightboxZoomTrigger += 1
                    } else {
                        library.gridSizeStep = max(1, library.gridSizeStep - 1)
                    }
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Larger Thumbnails") {
                    if library.lightboxAsset != nil {
                        library.pendingLightboxZoomDelta = 0.25
                        library.lightboxZoomTrigger += 1
                    } else {
                        library.gridSizeStep = min(7, library.gridSizeStep + 1)
                    }
                }
                .keyboardShortcut("=", modifiers: .command)
            }
        }
    }
}
