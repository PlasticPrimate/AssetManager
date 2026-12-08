import AppKit
import AVFoundation
import Foundation
import ImageIO
import Observation

@MainActor
@Observable
final class LibraryStore {
    var roots: [StorageRoot] = []
    var subfoldersByRoot: [UUID: [FolderNode]] = [:]
    var allAssets: [AssetItem] = []
    var favoritePaths: Set<String> = []
    var selection: SidebarSelection = .allAssets
    var viewMode: GridViewMode = .masonry
    var searchQuery: String = ""
    var selectedAssetID: String?
    var lightboxAssetID: String?
    var isInspectorVisible: Bool = false
    var isScanning: Bool = false
    /// Target thumbnail width in points (drives both Masonry and Uniform grid density smoothly).
    var thumbnailScale: Double = 240

    private let rootsDefaultsKey = "AssetManager.StorageRoots.v1"
    private let favoritesDefaultsKey = "AssetManager.Favorites.v1"
    private var volumeObservers: [NSObjectProtocol] = []

    init() {
        loadPersistedState()
        setupVolumeMonitoring()
        Task { await refreshAll() }
    }

    var filteredAssets: [AssetItem] {
        let base: [AssetItem]
        switch selection {
        case .allAssets:
            base = allAssets
        case .recent:
            let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
            base = allAssets.filter { $0.dateModified >= cutoff }
        case .favorites:
            base = allAssets.filter { favoritePaths.contains($0.url.path) }
        case .downloads:
            base = []
        case .root(let rootID):
            base = allAssets.filter { $0.rootID == rootID }
        case .folder(let folderURL, _):
            let prefix = folderURL.path.hasSuffix("/") ? folderURL.path : folderURL.path + "/"
            base = allAssets.filter { $0.url.path.hasPrefix(prefix) }
        }

        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { item in
            item.filename.lowercased().contains(q)
            || item.fileExtension.lowercased().contains(q)
            || (item.sourceURL?.lowercased().contains(q) ?? false)
            || (item.sourceTool?.lowercased().contains(q) ?? false)
        }
    }

    var selectedAsset: AssetItem? {
        guard let id = selectedAssetID else { return nil }
        return allAssets.first { $0.id == id }
    }

    var lightboxAsset: AssetItem? {
        guard let id = lightboxAssetID else { return nil }
        return filteredAssets.first { $0.id == id } ?? allAssets.first { $0.id == id }
    }

    var breadcrumbTitle: (parent: String, current: String) {
        switch selection {
        case .allAssets: return ("Library", "All Assets")
        case .recent: return ("Library", "Recent")
        case .favorites: return ("Library", "Favorites")
        case .downloads: return ("Downloads", "Download Center")
        case .root(let id):
            let name = roots.first(where: { $0.id == id })?.name ?? "Storage"
            return ("Storage", name)
        case .folder(let url, let rootID):
            let rootName = roots.first(where: { $0.id == rootID })?.name ?? "Storage"
            return (rootName, url.lastPathComponent)
        }
    }

    var defaultDownloadFolder: URL? {
        switch selection {
        case .folder(let url, _):
            return url
        case .root(let id):
            return roots.first(where: { $0.id == id })?.url
        default:
            return roots.first(where: { $0.isAccessible })?.url
                ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        }
    }

    func assetCount(for rootID: UUID) -> Int {
        allAssets.filter { $0.rootID == rootID }.count
    }

    func toggleFavorite(_ item: AssetItem) {
        if favoritePaths.contains(item.url.path) {
            favoritePaths.remove(item.url.path)
        } else {
            favoritePaths.insert(item.url.path)
        }
        UserDefaults.standard.set(Array(favoritePaths), forKey: favoritesDefaultsKey)
    }

    func isFavorite(_ item: AssetItem) -> Bool {
        favoritePaths.contains(item.url.path)
    }

    func addStorageRootViaPanel() {
        let panel = NSOpenPanel()
        panel.title = "Choose Local or ZimaOS SMB Folder"
        panel.message = "Select a local folder or a mounted ZimaOS SMB share under /Volumes."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        if panel.runModal() == .OK, let url = panel.url {
            addStorageRoot(url: url)
        }
    }

    func addStorageRoot(url: URL, customName: String? = nil) {
        let normalized = url.standardizedFileURL.path
        if let existing = roots.first(where: { $0.path == normalized }) {
            selection = .root(existing.id)
            return
        }
        let name = customName ?? url.lastPathComponent
        let root = StorageRoot(name: name, path: normalized)
        roots.append(root)
        persistRoots()
        selection = .root(root.id)
        Task { await refreshAll() }
    }

    func removeStorageRoot(_ root: StorageRoot) {
        roots.removeAll { $0.id == root.id }
        subfoldersByRoot.removeValue(forKey: root.id)
        allAssets.removeAll { $0.rootID == root.id }
        if case .root(let id) = selection, id == root.id {
            selection = .allAssets
        }
        persistRoots()
    }

    func revealInFinder(_ item: AssetItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func copyPath(_ item: AssetItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.url.path, forType: .string)
    }

    func trashItem(_ item: AssetItem) {
        do {
            try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            allAssets.removeAll { $0.id == item.id }
            if selectedAssetID == item.id { selectedAssetID = nil }
            if lightboxAssetID == item.id { lightboxAssetID = nil }
        } catch {
            print("Failed to trash item: \(error)")
        }
    }

    func stepLightbox(by offset: Int) {
        let list = filteredAssets
        guard let currentID = lightboxAssetID,
              let idx = list.firstIndex(where: { $0.id == currentID }) else { return }
        let next = idx + offset
        guard list.indices.contains(next) else { return }
        lightboxAssetID = list[next].id
        selectedAssetID = list[next].id
    }

    func refreshAll() async {
        isScanning = true
        defer { isScanning = false }

        let currentRoots = roots
        let scanned = await Task.detached(priority: .userInitiated) {
            Self.scanRoots(currentRoots)
        }.value

        self.allAssets = scanned.assets.sorted { $0.dateModified > $1.dateModified }
        self.subfoldersByRoot = scanned.subfolders
    }

    // MARK: - Persistence & Volume Monitoring

    private func loadPersistedState() {
        if let data = UserDefaults.standard.data(forKey: rootsDefaultsKey),
           let decoded = try? JSONDecoder().decode([StorageRoot].self, from: data),
           !decoded.isEmpty {
            self.roots = decoded
        } else {
            // Seed with user's Pictures folder if available so first launch feels alive immediately
            if let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
                self.roots = [StorageRoot(name: "Pictures (Local)", path: pictures.path, kind: .local)]
            }
        }

        if let favs = UserDefaults.standard.array(forKey: favoritesDefaultsKey) as? [String] {
            self.favoritePaths = Set(favs)
        }
    }

    private func persistRoots() {
        if let data = try? JSONEncoder().encode(roots) {
            UserDefaults.standard.set(data, forKey: rootsDefaultsKey)
        }
    }

    private func setupVolumeMonitoring() {
        let nc = NSWorkspace.shared.notificationCenter
        let mountObs = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll() }
        }
        let unmountObs = nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll() }
        }
        volumeObservers = [mountObs, unmountObs]
    }

    // MARK: - Background Scanner

    private nonisolated static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "avif",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "raw",
        "mp4", "mov", "m4v", "mkv", "webm",
        "psd", "psb", "ai", "svg", "pdf", "fig", "sketch", "blend", "usdz"
    ]

    private nonisolated static func scanRoots(_ roots: [StorageRoot]) -> (assets: [AssetItem], subfolders: [UUID: [FolderNode]]) {
        let fm = FileManager.default
        var collectedAssets: [AssetItem] = []
        var foldersMap: [UUID: [FolderNode]] = [:]

        for root in roots {
            guard root.isAccessible else {
                foldersMap[root.id] = []
                continue
            }

            // First-level subfolders for clean sidebar navigation
            var topFolders: [FolderNode] = []
            if let children = try? fm.contentsOfDirectory(
                at: root.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) {
                for child in children {
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
                    if values?.isDirectory == true {
                        topFolders.append(FolderNode(name: child.lastPathComponent, url: child, rootID: root.id, itemCount: 0))
                    }
                }
            }
            topFolders.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            // Enumerate media files (cap per root at 3000 for snappy initial MVP scan)
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .addedToDirectoryDateKey]
            guard let enumerator = fm.enumerator(
                at: root.url,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                foldersMap[root.id] = topFolders
                continue
            }

            var rootAssets: [AssetItem] = []
            while let fileURL = enumerator.nextObject() as? URL {
                if rootAssets.count >= 3000 { break }
                let ext = fileURL.pathExtension.lowercased()
                guard supportedExtensions.contains(ext) else { continue }
                guard let rv = try? fileURL.resourceValues(forKeys: Set(keys)),
                      rv.isRegularFile == true else { continue }

                let mediaType = AssetMediaType.detect(from: fileURL)
                var w: Int?
                var h: Int?
                if mediaType == .image, let dims = readImageDimensions(url: fileURL) {
                    w = dims.width
                    h = dims.height
                }

                // Read sidecar .info.json if saved by yt-dlp or gallery-dl
                let sidecar = readSourceSidecar(for: fileURL)

                let item = AssetItem(
                    url: fileURL,
                    rootID: root.id,
                    filename: fileURL.lastPathComponent,
                    fileExtension: ext,
                    mediaType: mediaType,
                    fileSize: Int64(rv.fileSize ?? 0),
                    dateModified: rv.contentModificationDate ?? .distantPast,
                    dateAdded: rv.addedToDirectoryDate ?? rv.contentModificationDate ?? .distantPast,
                    pixelWidth: w,
                    pixelHeight: h,
                    durationSeconds: nil,
                    sourceURL: sidecar?.url,
                    sourceTool: sidecar?.tool
                )
                rootAssets.append(item)
            }

            // Populate subfolder counts
            for idx in topFolders.indices {
                let prefix = topFolders[idx].url.path + "/"
                topFolders[idx].itemCount = rootAssets.filter { $0.url.path.hasPrefix(prefix) }.count
            }

            foldersMap[root.id] = topFolders
            collectedAssets.append(contentsOf: rootAssets)
        }

        return (collectedAssets, foldersMap)
    }

    private nonisolated static func readImageDimensions(url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let pw = props[kCGImagePropertyPixelWidth] as? Int,
              let ph = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        if orientation >= 5 && orientation <= 8 {
            return (ph, pw)
        }
        return (pw, ph)
    }

    private nonisolated static func readSourceSidecar(for fileURL: URL) -> (url: String, tool: String)? {
        let base = fileURL.deletingPathExtension()
        let ytInfo = base.appendingPathExtension("info.json")
        if let data = try? Data(contentsOf: ytInfo),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let webURL = (json["webpage_url"] as? String) ?? (json["original_url"] as? String) {
            return (webURL, "yt-dlp")
        }
        let gdlInfo = URL(fileURLWithPath: fileURL.path + ".json")
        if let data = try? Data(contentsOf: gdlInfo),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let webURL = (json["url"] as? String) ?? (json["post_url"] as? String) {
            return (webURL, "gallery-dl")
        }
        return nil
    }
}
