import Foundation
import IOKit.ps
import SwiftUI
import SystemConfiguration

enum StorageKind: String, Codable, Sendable {
    case local
    case smb
    case external

    var systemImage: String {
        switch self {
        case .local: return StorageDeviceResolver.localMacSymbolName
        case .smb: return "server.rack"
        case .external: return "externaldrive"
        }
    }
}

struct ResolvedStorageDevice: Hashable, Sendable {
    let id: String
    let name: String
    let kind: StorageKind
    let volumeUUID: String?

    init(id: String, name: String, kind: StorageKind, volumeUUID: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.volumeUUID = volumeUUID
    }
}

/// Resolves which physical/network device a folder path lives on (this Mac, a NAS/SMB server,
/// or an external drive) so Sources can group added folders by device even across shares.
enum StorageDeviceResolver {
    static let localDeviceID = "local"

    static let localMacSymbolName: String = {
        let lower = localComputerName().lowercased()
        if lower.contains("macbook") { return "laptopcomputer" }
        if lower.contains("studio") { return "macstudio" }
        if lower.contains("mini") { return "macmini" }
        if lower.contains("mac pro") { return "macpro.gen3" }
        if lower.contains("imac") { return "desktopcomputer" }
        return hasInternalBattery() ? "laptopcomputer" : "desktopcomputer"
    }()

    private static let cachedLocalComputerName: String = {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        if let host = Host.current().localizedName,
           !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return host
        }
        return "This Mac"
    }()

    static func localComputerName() -> String {
        cachedLocalComputerName
    }

    private static func hasInternalBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        for source in list {
            if let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
               let type = desc[kIOPSTypeKey as String] as? String,
               type == (kIOPSInternalBatteryType as String) {
                return true
            }
        }
        return false
    }

    static func normalizePath(_ path: String) -> String {
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }

    /// Returns true if `path` is either outside `/Volumes/` or sits on an actually mounted volume
    /// (preventing stale empty `/Volumes/<Share>` stub directories on the boot disk from looking online
    /// or letting downloads write onto the boot disk when a NAS disconnects).
    static func isMountedVolumePath(_ path: String) -> Bool {
        guard let volName = volumeComponent(from: path) else { return true }
        let mountPath = "/Volumes/\(volName)"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mountPath, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let mountURL = URL(fileURLWithPath: mountPath, isDirectory: true)
        let rootURL = URL(fileURLWithPath: "/", isDirectory: true)
        guard let mountVol = (try? mountURL.resourceValues(forKeys: [.volumeURLKey]))?.volume?.standardizedFileURL,
              let bootVol = (try? rootURL.resourceValues(forKeys: [.volumeURLKey]))?.volume?.standardizedFileURL else {
            return false
        }
        return mountVol != bootVol
    }

    static func volumeComponent(from path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return nil }
        return String(parts[1])
    }

    static func resolve(path: String, fallbackKind: StorageKind? = nil) -> ResolvedStorageDevice {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let normalized = normalizePath(url.path)

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: normalized, isDirectory: &isDir)

        if exists {
            let keys: Set<URLResourceKey> = [
                .volumeIsLocalKey,
                .volumeIsRootFileSystemKey,
                .volumeURLForRemountingKey,
                .volumeNameKey,
                .volumeLocalizedNameKey,
                .volumeUUIDStringKey
            ]
            if let rv = try? url.resourceValues(forKeys: keys) {
                if rv.volumeIsRootFileSystem == true || !normalized.hasPrefix("/Volumes/") {
                    return ResolvedStorageDevice(id: localDeviceID, name: localComputerName(), kind: .local, volumeUUID: rv.volumeUUIDString)
                }

                if rv.volumeIsLocal == false {
                    let volumeName = rv.volumeLocalizedName ?? rv.volumeName ?? volumeComponent(from: normalized)
                    let rawHost = rv.volumeURLForRemounting?.host ?? statfsRemoteHost(for: normalized)
                    if let rawHost, !rawHost.isEmpty {
                        let cleaned = cleanServerHost(rawHost)
                        if !cleaned.isEmpty {
                            let name = friendlyServerName(cleanHost: cleaned, volumeName: volumeName)
                            return ResolvedStorageDevice(id: "smb:\(cleaned.lowercased())", name: name, kind: .smb, volumeUUID: rv.volumeUUIDString)
                        }
                    }
                    let fallbackVol = volumeName ?? "Network Server"
                    let name = fallbackVol.lowercased().contains("zimaos") ? "ZimaOS Server" : fallbackVol
                    return ResolvedStorageDevice(id: "smb-vol:\(fallbackVol.lowercased())", name: name, kind: .smb, volumeUUID: rv.volumeUUIDString)
                }

                // Local non-root volume (USB/Thunderbolt SSD, SD card, secondary APFS volume)
                let volName = rv.volumeLocalizedName ?? rv.volumeName ?? volumeComponent(from: normalized) ?? "External Drive"
                let volKey = rv.volumeUUIDString ?? volName.lowercased()
                return ResolvedStorageDevice(id: "external:\(volKey)", name: volName, kind: .external, volumeUUID: rv.volumeUUIDString)
            }
        }

        // Offline / unmounted fallback
        if !normalized.hasPrefix("/Volumes/") || fallbackKind == .local {
            return ResolvedStorageDevice(id: localDeviceID, name: localComputerName(), kind: .local)
        }

        let vol = volumeComponent(from: normalized) ?? "Network Server"
        if fallbackKind == .external {
            return ResolvedStorageDevice(id: "external:\(vol.lowercased())", name: vol, kind: .external)
        }
        let name = vol.lowercased().contains("zimaos") ? "ZimaOS Server" : vol
        return ResolvedStorageDevice(id: "smb-vol:\(vol.lowercased())", name: name, kind: .smb)
    }

    private static func statfsRemoteHost(for path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let raw = withUnsafePointer(to: &fs.f_mntfromname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        // Typical SMB f_mntfromname: "//user@zimaos.local/Media" or "//192.168.1.50/Share"
        var trimmed = raw
        if trimmed.hasPrefix("//") {
            trimmed = String(trimmed.dropFirst(2))
        }
        if let slash = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slash])
        }
        if let at = trimmed.lastIndex(of: "@") {
            trimmed = String(trimmed[trimmed.index(after: at)...])
        }
        // Strip port if present (not IPv6)
        if let colon = trimmed.firstIndex(of: ":"), trimmed.filter({ $0 == ":" }).count == 1 {
            trimmed = String(trimmed[..<colon])
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func cleanServerHost(_ rawHost: String) -> String {
        var host = (rawHost.removingPercentEncoding ?? rawHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while host.hasSuffix(".") {
            host.removeLast()
        }
        let suffixes = [
            "._smb._tcp.local",
            "._afpovertcp._tcp.local",
            "._nfs._tcp.local",
            "._smb._tcp",
            ".local",
            ".lan",
            ".home"
        ]
        let lower = host.lowercased()
        for suffix in suffixes {
            if lower.hasSuffix(suffix) {
                host = String(host.dropLast(suffix.count))
                break
            }
        }
        return host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func friendlyServerName(cleanHost: String, volumeName: String?) -> String {
        let lower = cleanHost.lowercased()
        let lowerVol = (volumeName ?? "").lowercased()
        if lower.contains("zimaos") || lower == "zima" || lowerVol.contains("zimaos") {
            return "ZimaOS Server"
        }
        let isIP = cleanHost.allSatisfy { $0.isNumber || $0 == "." || $0 == ":" }
        if isIP {
            return "Server (\(cleanHost))"
        }
        if cleanHost.contains(" ") || cleanHost != lower {
            return cleanHost.replacingOccurrences(of: "-", with: " ")
        }
        return cleanHost
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .split(separator: " ")
            .map { word in
                let s = String(word)
                if ["nas", "smb", "mac", "pc", "ssd", "hd"].contains(s.lowercased()) {
                    return s.uppercased()
                }
                return s.prefix(1).uppercased() + s.dropFirst()
            }
            .joined(separator: " ")
    }
    /// Finds a currently mounted volume matching `targetUUID` (handles macOS remounting `/Volumes/Media` as `/Volumes/Media-1`).
    static func mountURL(forVolumeUUID targetUUID: String) -> URL? {
        let keys: [URLResourceKey] = [.volumeUUIDStringKey]
        guard let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return nil }
        for url in mounted {
            if let uuid = (try? url.resourceValues(forKeys: Set(keys)))?.volumeUUIDString,
               uuid == targetUUID {
                return url
            }
        }
        return nil
    }

    /// True if `childPath` is strictly inside `parentPath` (normalized).
    static func isPath(_ childPath: String, inside parentPath: String) -> Bool {
        let child = normalizePath(childPath)
        let parent = normalizePath(parentPath)
        guard child != parent else { return false }
        let prefix = parent == "/" ? "/" : parent + "/"
        return child.hasPrefix(prefix)
    }
}

struct StorageRoot: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var path: String
    var kind: StorageKind
    var deviceID: String?
    var deviceName: String?
    var volumeUUID: String?
    /// macOS folder bookmark (local/external drives only) so moving or renaming a Source folder
    /// anywhere on the same drive updates its saved path automatically.
    var bookmarkData: Data?

    init(
        id: UUID = UUID(),
        name: String,
        path: String,
        kind: StorageKind? = nil,
        deviceID: String? = nil,
        deviceName: String? = nil,
        volumeUUID: String? = nil,
        bookmarkData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        if let kind, let deviceID, let deviceName, volumeUUID != nil {
            self.kind = kind
            self.deviceID = deviceID
            self.deviceName = deviceName
            self.volumeUUID = volumeUUID
        } else {
            let resolved = StorageDeviceResolver.resolve(path: path, fallbackKind: kind)
            self.kind = kind ?? resolved.kind
            self.deviceID = deviceID ?? resolved.id
            self.deviceName = deviceName ?? resolved.name
            self.volumeUUID = volumeUUID ?? resolved.volumeUUID
        }
        self.bookmarkData = bookmarkData ?? (self.kind != .smb ? Self.makeBookmark(for: path) : nil)
    }

    /// Fast stored initializer used when loading already-saved roots from SQLite (never touches the filesystem/NAS).
    init(
        storedID id: UUID,
        name: String,
        path: String,
        kind: StorageKind,
        deviceID: String?,
        deviceName: String?,
        volumeUUID: String?,
        bookmarkData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.kind = kind
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.volumeUUID = volumeUUID
        self.bookmarkData = bookmarkData
    }

    /// Creates a standard macOS folder bookmark for tracking local/external moves (never used for NAS).
    static func makeBookmark(for path: String) -> Data? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Resolves a stored macOS folder bookmark without mounting volumes or showing UI.
    /// Returns nil if the folder no longer exists, isn't a directory, or was moved to Trash.
    static func resolveBookmark(_ data: Data) -> (path: String, refreshedBookmark: Data?)? {
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        let path = StorageDeviceResolver.normalizePath(resolved.standardizedFileURL.path)
        guard !isInTrash(path) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        let refreshed = isStale ? makeBookmark(for: path) : nil
        return (path, refreshed)
    }

    private static func isInTrash(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        return components.contains(".Trash") || components.contains(".Trashes")
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    var isAccessible: Bool {
        guard StorageDeviceResolver.isMountedVolumePath(path) else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

struct StorageDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: StorageKind
    let roots: [StorageRoot]
    let allOnline: Bool
}

struct FolderNode: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let url: URL
    let rootID: UUID
    var itemCount: Int
    var children: [FolderNode]

    init(name: String, url: URL, rootID: UUID, itemCount: Int, children: [FolderNode] = []) {
        self.id = url.path
        self.name = name
        self.url = url
        self.rootID = rootID
        self.itemCount = itemCount
        self.children = children
    }

    private enum CodingKeys: String, CodingKey {
        case name, url, rootID, itemCount, children
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedURL = try container.decode(URL.self, forKey: .url)
        self.id = decodedURL.path
        self.name = try container.decode(String.self, forKey: .name)
        self.url = decodedURL
        self.rootID = try container.decode(UUID.self, forKey: .rootID)
        self.itemCount = try container.decode(Int.self, forKey: .itemCount)
        self.children = try container.decodeIfPresent([FolderNode].self, forKey: .children) ?? []
    }
}

struct BreadcrumbSegment: Hashable, Sendable {
    let title: String
    let selection: SidebarSelection?
}

enum BuiltInLibraryKind: String, Codable, CaseIterable, Hashable, Sendable {
    case allAssets
    case recent
    case favorites

    var defaultTitle: String {
        switch self {
        case .allAssets: return "All Assets"
        case .recent: return "Recent"
        case .favorites: return "Favorites"
        }
    }

    var systemImage: String {
        switch self {
        case .allAssets: return "square.grid.2x2"
        case .recent: return "clock"
        case .favorites: return "star"
        }
    }

    var selection: SidebarSelection {
        switch self {
        case .allAssets: return .allAssets
        case .recent: return .recent
        case .favorites: return .favorites
        }
    }

    var canHide: Bool {
        self != .allAssets
    }
}

struct LibraryFolder: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var parentID: UUID?
    var assetPaths: [String]
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        parentID: UUID? = nil,
        assetPaths: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.assetPaths = assetPaths
        self.createdAt = createdAt
    }
}

enum LibrarySidebarItemID: Hashable, Sendable {
    case builtIn(BuiltInLibraryKind)
    case folder(UUID)

    var persistenceKey: String {
        switch self {
        case .builtIn(let kind): return "builtin:\(kind.rawValue)"
        case .folder(let id): return "folder:\(id.uuidString)"
        }
    }

    init?(persistenceKey: String) {
        if persistenceKey.hasPrefix("builtin:"),
           let kind = BuiltInLibraryKind(rawValue: String(persistenceKey.dropFirst(8))) {
            self = .builtIn(kind)
        } else if persistenceKey.hasPrefix("folder:"),
                  let id = UUID(uuidString: String(persistenceKey.dropFirst(7))) {
            self = .folder(id)
        } else {
            return nil
        }
    }
}

struct LibraryFolderEditorRequest: Identifiable, Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case create(parentID: UUID?, initialAssetPath: String?)
        case renameFolder(UUID)
        case renameBuiltIn(BuiltInLibraryKind)
    }

    let id = UUID()
    let mode: Mode
}

/// Frozen disk-identity snapshot captured at the exact moment an item enters Soft Trash.
/// Persisted in `catalog.sqlite` and never overwritten by library refreshes, so replacing a file
/// with another file at the same path (even with identical size and timestamp) is refused on Empty Trash.
struct TrashFileSnapshot: Codable, Equatable, Sendable {
    let fileSize: Int64
    let mtimeSec: Int64
    let mtimeNsec: Int64
    let deviceID: Int64
    let inode: UInt64
    let contentHash: String

    /// Compares persistent file identity without `deviceID` (`st_dev`), because macOS assigns
    /// `st_dev` dynamically on every mount (external drives, disk images, SMB reconnects, reboots).
    func matchesPersistedIdentity(_ other: TrashFileSnapshot) -> Bool {
        fileSize == other.fileSize
            && mtimeSec == other.mtimeSec
            && mtimeNsec == other.mtimeNsec
            && inode == other.inode
            && contentHash == other.contentHash
    }
}

enum SidebarSelection: Hashable, Codable, Sendable {
    case allAssets
    case recent
    case favorites
    case trash
    case downloads
    case settings
    case libraryFolder(UUID)
    case device(String)
    case root(UUID)
    case folder(URL, rootID: UUID)
}

/// The choices in the Layout menu, in menu order.
/// Uniform: every tile square. Masonry: equal columns, every picture at its own height. Justified: rows
/// that fill the width, pictures whole. Mosaic: whole pictures sized by pixel size, interlocking.
enum GridViewMode: String, CaseIterable, Identifiable, Sendable {
    case uniform
    case masonry
    case justified
    case mosaic

    /// Justified and Mosaic show every picture whole at its true shape and have no columns.
    var wholePictures: Bool { self == .justified || self == .mosaic }

    var id: String { rawValue }
    var label: String {
        switch self {
        case .masonry: return "Masonry"
        case .justified: return "Justified"
        case .mosaic: return "Mosaic"
        case .uniform: return "Uniform"
        }
    }

    /// The next layout, for the ⌘⇧G shortcut.
    var next: GridViewMode {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// The five choices in the Sort menu. Alphabetical, Date, Color, and File Size flip direction when chosen again.
enum SortKind: CaseIterable, Sendable {
    case alphabetical, date, fileSize, color, custom

    var title: String {
        switch self {
        case .alphabetical: return "Alphabetical"
        case .date: return "Date Added"
        case .color: return "Color"
        case .fileSize: return "File Size"
        case .custom: return "Custom"
        }
    }

    var icon: String {
        switch self {
        case .alphabetical: return "textformat"
        case .date: return "calendar"
        case .color: return "paintpalette"
        case .fileSize: return "internaldrive"
        case .custom: return "hand.draw"
        }
    }
}

enum AssetSortOrder: String, CaseIterable, Identifiable, Sendable {
    case dateNewest
    case dateOldest
    case nameAsc
    case nameDesc
    case colorAsc
    case colorDesc
    case sizeLargest
    case sizeSmallest
    case custom

    var id: String { rawValue }

    var kind: SortKind {
        switch self {
        case .nameAsc, .nameDesc: return .alphabetical
        case .dateNewest, .dateOldest: return .date
        case .colorAsc, .colorDesc: return .color
        case .sizeLargest, .sizeSmallest: return .fileSize
        case .custom: return .custom
        }
    }

    /// Z→A, oldest first, reversed color spectrum, or smallest first (the second click).
    var isReversed: Bool { self == .nameDesc || self == .dateOldest || self == .colorDesc || self == .sizeSmallest }
}

enum AssetMediaType: String, Codable, Sendable {
    case image
    case video
    case design
    case other

    static func detect(from url: URL) -> AssetMediaType {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "apng", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "avif",
             "jxl", "exr", "hdr", "ico", "icns", "svg",
             "dng", "cr2", "cr3", "nef", "arw", "raf", "raw", "orf", "rw2", "pef", "srw", "crw":
            return .image
        case "mp4", "mov", "m4v", "mkv", "webm", "avi":
            return .video
        case "psd", "psb", "ai", "eps", "pdf", "fig", "sketch", "afdesign", "afphoto", "blend", "usdz", "obj", "otf", "ttf":
            return .design
        default:
            return .other
        }
    }
}

struct AssetItem: Identifiable, Hashable, Codable, Sendable {
    /// Stored file path so reading `item.id` never repeatedly bridges `URL.path` through CFURL.
    let id: String
    let url: URL
    let rootID: UUID
    let filename: String
    let fileExtension: String
    let mediaType: AssetMediaType
    let fileSize: Int64
    let dateModified: Date
    let dateAdded: Date
    var pixelWidth: Int?
    var pixelHeight: Int?
    var durationSeconds: Double?
    var pageCount: Int? = nil
    /// GIF / WebP / PNG frame count (1 = static, nil = not probed yet). Animated files keep their
    /// total loop length in `durationSeconds`.
    var frameCount: Int? = nil
    var sourceURL: String?
    var sourceTool: String?
    /// True once metadata (like video dimensions or PDF page count) has been probed, so unreadable
    /// files aren't re-read over the NAS on every refresh unless their size or modified date changes.
    var metadataProbed: Bool? = nil

    init(
        url: URL,
        rootID: UUID,
        filename: String,
        fileExtension: String,
        mediaType: AssetMediaType,
        fileSize: Int64,
        dateModified: Date,
        dateAdded: Date,
        pixelWidth: Int?,
        pixelHeight: Int?,
        durationSeconds: Double?,
        pageCount: Int? = nil,
        frameCount: Int? = nil,
        sourceURL: String?,
        sourceTool: String?,
        metadataProbed: Bool? = nil,
        cachedPath: String? = nil
    ) {
        self.id = cachedPath ?? url.path
        self.url = url
        self.rootID = rootID
        self.filename = filename
        self.fileExtension = fileExtension
        self.mediaType = mediaType
        self.fileSize = fileSize
        self.dateModified = dateModified
        self.dateAdded = dateAdded
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.pageCount = pageCount
        self.frameCount = frameCount
        self.sourceURL = sourceURL
        self.sourceTool = sourceTool
        self.metadataProbed = metadataProbed
    }

    private enum CodingKeys: String, CodingKey {
        case url, rootID, filename, fileExtension, mediaType, fileSize,
             dateModified, dateAdded, pixelWidth, pixelHeight, durationSeconds,
             pageCount, frameCount, sourceURL, sourceTool, metadataProbed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let url = try c.decode(URL.self, forKey: .url)
        self.id = url.path
        self.url = url
        self.rootID = try c.decode(UUID.self, forKey: .rootID)
        self.filename = try c.decode(String.self, forKey: .filename)
        self.fileExtension = try c.decode(String.self, forKey: .fileExtension)
        self.mediaType = try c.decode(AssetMediaType.self, forKey: .mediaType)
        self.fileSize = try c.decode(Int64.self, forKey: .fileSize)
        self.dateModified = try c.decode(Date.self, forKey: .dateModified)
        self.dateAdded = try c.decode(Date.self, forKey: .dateAdded)
        self.pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth)
        self.pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight)
        self.durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        self.pageCount = try c.decodeIfPresent(Int.self, forKey: .pageCount)
        self.frameCount = try c.decodeIfPresent(Int.self, forKey: .frameCount)
        self.sourceURL = try c.decodeIfPresent(String.self, forKey: .sourceURL)
        self.sourceTool = try c.decodeIfPresent(String.self, forKey: .sourceTool)
        self.metadataProbed = try c.decodeIfPresent(Bool.self, forKey: .metadataProbed)
    }

    var isPDF: Bool { fileExtension.lowercased() == "pdf" }

    /// Vector SVG: an image asset rendered natively (crisp thumbnails, sharp Lightbox zoom re-renders).
    var isSVG: Bool { fileExtension.lowercased() == "svg" }

    /// Animated GIF / WebP / APNG (more than one frame, found at scan time).
    var isAnimated: Bool { (frameCount ?? 0) > 1 && mediaType == .image }

    /// Worth probing for animation when opened (known animated, or an older catalog entry never probed).
    var mayBeAnimated: Bool {
        guard mediaType == .image else { return false }
        if let frameCount { return frameCount > 1 }
        return AnimatedImage.candidateExtensions.contains(fileExtension.lowercased())
    }

    /// "1.2 s" / "12.4 s" / "1:05" for the Inspector.
    var formattedAnimationDuration: String? {
        guard isAnimated, let d = durationSeconds, d > 0 else { return nil }
        if d < 60 { return String(format: d < 10 ? "%.2f s" : "%.1f s", d) }
        let total = Int(d.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var isPDFCompatible: Bool {
        let e = fileExtension.lowercased()
        return e == "pdf" || e == "ai"
    }

    var aspectRatio: CGFloat {
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            let raw = CGFloat(w) / CGFloat(h)
            return min(max(raw, 0.52), 2.1)
        }
        return mediaType == .video ? 16.0 / 9.0 : 4.0 / 3.0
    }

    /// Real pixel size (zero if unknown). Mosaic sizes tiles from it.
    /// Mosaic: a fixed number per picture that decides whether it's nudged bigger or smaller than its
    /// pixel size asks (see AssetGalleryLayout.targetSides). Made from what a rename keeps (date added,
    /// file size), not the name or path, so renaming never changes a picture's size.
    var layoutSeed: UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        @inline(__always) func mix(_ v: UInt64) {
            for shift in stride(from: 0, to: 64, by: 8) {
                h = (h ^ ((v >> UInt64(shift)) & 0xff)) &* 0x0000_0100_0000_01b3
            }
        }
        mix(dateAdded.timeIntervalSinceReferenceDate.bitPattern)
        mix(UInt64(truncatingIfNeeded: fileSize))
        return h
    }

    var pixelSize: CGSize {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return .zero }
        return CGSize(width: w, height: h)
    }

    var dimensionsText: String {
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            return isPDF ? "\(w) × \(h) pt" : "\(w) × \(h)"
        }
        return fileExtension.uppercased()
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var formattedDuration: String? {
        guard let d = durationSeconds, d > 0 else { return nil }
        let total = Int(d.rounded())
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    /// Small play mark that tells animated cards apart from static GIF/WebP ones.
    static let animatedBadgeMark = "\u{25B8}"

    var badgeText: String? {
        if mediaType == .video, let dur = formattedDuration {
            return dur
        }
        if isPDF {
            if let pages = pageCount, pages > 1 {
                return "PDF · \(pages)"
            }
            return "PDF"
        }
        let ext = fileExtension.uppercased()
        if isAnimated {
            // Animated cards: "GIF ▸" / "WEBP ▸" / "APNG ▸" (static GIF/WebP keep their plain badge).
            return (ext == "PNG" ? "APNG" : ext) + " " + Self.animatedBadgeMark
        }
        if [
            "RAW", "DNG", "CR2", "CR3", "ARW", "NEF", "RAF", "ORF", "RW2", "PEF", "SRW", "CRW",
            "JXL", "EXR", "HDR", "ICO", "ICNS",
            "PSD", "AI", "TIF", "TIFF", "PDF", "SVG", "MP4", "MOV", "GIF", "WEBP"
        ].contains(ext) {
            return ext == "TIFF" ? "TIF" : ext
        }
        return nil
    }
}

enum DownloadEngine: String, CaseIterable, Identifiable, Sendable {
    case auto
    case ytDlp = "yt-dlp"
    case galleryDl = "gallery-dl"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .ytDlp: return "yt-dlp"
        case .galleryDl: return "gallery-dl"
        }
    }
}

enum VideoFormat: String, CaseIterable, Identifiable, Sendable {
    case mp4
    case mkv
    case webm
    case mp3
    case wav

    var id: String { rawValue }

    var shortLabel: String {
        rawValue.uppercased()
    }

    var isAudioOnly: Bool {
        self == .mp3 || self == .wav
    }

    var ytDlpArgs: [String] {
        ytDlpArgs(quality: .best)
    }

    func ytDlpArgs(quality: VideoQuality) -> [String] {
        guard let h = quality.maxHeight, !isAudioOnly else {
            switch self {
            case .mp4:
                return ["-f", "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b", "--merge-output-format", "mp4"]
            case .mkv:
                return ["-f", "bv*+ba/b", "--merge-output-format", "mkv"]
            case .webm:
                return ["-f", "bv*[ext=webm]+ba[ext=webm]/bv*+ba/b", "--merge-output-format", "webm"]
            case .mp3:
                return ["-x", "--audio-format", "mp3", "--audio-quality", "0"]
            case .wav:
                return ["-x", "--audio-format", "wav"]
            }
        }
        switch self {
        case .mp4:
            return ["-f", "bv*[height<=\(h)][ext=mp4]+ba[ext=m4a]/b[height<=\(h)][ext=mp4]/bv*[height<=\(h)]+ba/b[height<=\(h)]/b", "--merge-output-format", "mp4"]
        case .mkv:
            return ["-f", "bv*[height<=\(h)]+ba/b[height<=\(h)]/b", "--merge-output-format", "mkv"]
        case .webm:
            return ["-f", "bv*[height<=\(h)][ext=webm]+ba[ext=webm]/bv*[height<=\(h)]+ba/b[height<=\(h)]/b", "--merge-output-format", "webm"]
        case .mp3, .wav:
            return ytDlpArgs
        }
    }
}

enum VideoQuality: String, CaseIterable, Identifiable, Sendable {
    case best
    case p1080 = "1080p"
    case p720 = "720p"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .best:  return "Best"
        case .p1080: return "1080p"
        case .p720:  return "720p"
        }
    }

    var subtitle: String {
        switch self {
        case .best:  return "Highest available"
        case .p1080: return "Full HD cap"
        case .p720:  return "Compact reference"
        }
    }

    var maxHeight: Int? {
        switch self {
        case .best:  return nil
        case .p1080: return 1080
        case .p720:  return 720
        }
    }
}

enum BrowserCookieSource: String, CaseIterable, Identifiable, Sendable {
    case off
    case safari
    case chrome
    case arc
    case firefox

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off:     return "Off"
        case .safari:  return "Safari"
        case .chrome:  return "Chrome"
        case .arc:     return "Arc"
        case .firefox: return "Firefox"
        }
    }

    /// Value passed to `--cookies-from-browser` in both `yt-dlp` and `gallery-dl`.
    var cliArgument: String? {
        switch self {
        case .off:     return nil
        case .safari:  return "safari"
        case .chrome:  return "chrome"
        case .arc:     return "chrome:\(NSHomeDirectory())/Library/Application Support/Arc/User Data"
        case .firefox: return "firefox"
        }
    }
}

enum DownloadJobStatus: String, Sendable {
    case queued
    case downloading
    case movingToDestination
    case completed
    case failed
    case cancelled
}

struct DownloadJob: Identifiable, Sendable {
    let id: UUID
    let sourceURL: String
    var resolvedEngine: DownloadEngine
    let destinationFolder: URL
    let stageLocally: Bool
    let saveMetadata: Bool
    let politeRateLimit: Bool
    let videoFormat: VideoFormat
    let videoQuality: VideoQuality
    let itemLimit: Int?
    var title: String
    var status: DownloadJobStatus
    var progress: Double
    var filesDownloaded: Int = 0
    var totalFiles: Int? = nil
    var detailText: String
    var logs: String

    init(
        id: UUID = UUID(),
        sourceURL: String,
        resolvedEngine: DownloadEngine,
        destinationFolder: URL,
        stageLocally: Bool,
        saveMetadata: Bool,
        politeRateLimit: Bool = true,
        videoFormat: VideoFormat = .mp4,
        videoQuality: VideoQuality = .best,
        itemLimit: Int? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.resolvedEngine = resolvedEngine
        self.destinationFolder = destinationFolder
        self.stageLocally = stageLocally
        self.saveMetadata = saveMetadata
        self.politeRateLimit = politeRateLimit
        self.videoFormat = videoFormat
        self.videoQuality = videoQuality
        self.itemLimit = itemLimit
        self.title = URL(string: sourceURL)?.host.map { host in
            let path = URL(string: sourceURL)?.lastPathComponent ?? ""
            return path.isEmpty || path == "/" ? host : "\(host)/\(path)"
        } ?? sourceURL
        self.status = .queued
        self.progress = 0
        self.detailText = "Queued..."
        self.logs = ""
    }
}
