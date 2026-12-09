import Foundation
import SwiftUI

enum StorageKind: String, Codable, Sendable {
    case local
    case smb

    var label: String {
        switch self {
        case .local: return "Local"
        case .smb: return "SMB"
        }
    }

    var systemImage: String {
        switch self {
        case .local: return "laptopcomputer"
        case .smb: return "externaldrive.connected.to.line.below"
        }
    }
}

struct StorageRoot: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var path: String
    var kind: StorageKind

    init(id: UUID = UUID(), name: String, path: String, kind: StorageKind? = nil) {
        self.id = id
        self.name = name
        self.path = path
        if let kind {
            self.kind = kind
        } else {
            self.kind = path.hasPrefix("/Volumes/") ? .smb : .local
        }
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    var isAccessible: Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }
}

struct FolderNode: Identifiable, Hashable, Codable, Sendable {
    var id: String { url.path }
    let name: String
    let url: URL
    let rootID: UUID
    var itemCount: Int
}

enum SidebarSelection: Hashable, Sendable {
    case allAssets
    case recent
    case favorites
    case downloads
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
    /// Uniform and Masonry put every picture in the same column (owner's choice, v0.5.141), so switching
    /// between them only changes heights, and dragging in either keeps the other pictures still.
    var sharesColumns: Bool { self == .masonry || self == .uniform }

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

/// The three choices in the Sort menu. Alphabetical and Date flip direction when chosen again.
enum SortKind: CaseIterable, Sendable {
    case alphabetical, date, custom

    var title: String {
        switch self {
        case .alphabetical: return "Alphabetical"
        case .date: return "Date"
        case .custom: return "Custom"
        }
    }

    var icon: String {
        switch self {
        case .alphabetical: return "textformat"
        case .date: return "calendar"
        case .custom: return "hand.draw"
        }
    }
}

enum AssetSortOrder: String, CaseIterable, Identifiable, Sendable {
    case dateNewest
    case dateOldest
    case nameAsc
    case nameDesc
    case custom

    var id: String { rawValue }

    var kind: SortKind {
        switch self {
        case .nameAsc, .nameDesc: return .alphabetical
        case .dateNewest, .dateOldest: return .date
        case .custom: return .custom
        }
    }

    /// Z→A or oldest first (the second click).
    var isReversed: Bool { self == .nameDesc || self == .dateOldest }

    var shortLabel: String {
        switch self {
        case .dateNewest: return "Newest"
        case .dateOldest: return "Oldest"
        case .nameAsc: return "A → Z"
        case .nameDesc: return "Z → A"
        case .custom: return "Custom"
        }
    }
}

enum AssetMediaType: String, Codable, Sendable {
    case image
    case video
    case design
    case other

    static func detect(from url: URL) -> AssetMediaType {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "tif", "bmp", "avif", "dng", "cr2", "cr3", "nef", "arw", "raf", "raw":
            return .image
        case "mp4", "mov", "m4v", "mkv", "webm", "avi":
            return .video
        case "psd", "psb", "ai", "eps", "svg", "pdf", "fig", "sketch", "afdesign", "afphoto", "blend", "usdz", "obj", "otf", "ttf":
            return .design
        default:
            return .other
        }
    }
}

struct AssetItem: Identifiable, Hashable, Codable, Sendable {
    var id: String { url.path }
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
    var sourceURL: String?
    var sourceTool: String?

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
        for v in [dateAdded.timeIntervalSinceReferenceDate.bitPattern, UInt64(truncatingIfNeeded: fileSize)] {
            for shift in stride(from: 0, to: 64, by: 8) { h = (h ^ ((v >> UInt64(shift)) & 0xff)) &* 0x0000_0100_0000_01b3 }
        }
        return h
    }

    var pixelSize: CGSize {
        guard let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 else { return .zero }
        return CGSize(width: w, height: h)
    }

    var dimensionsText: String {
        if let w = pixelWidth, let h = pixelHeight, w > 0, h > 0 {
            return "\(w) × \(h)"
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

    var badgeText: String? {
        if mediaType == .video, let dur = formattedDuration {
            return dur
        }
        let ext = fileExtension.uppercased()
        if ["RAW", "DNG", "CR3", "ARW", "NEF", "PSD", "TIF", "TIFF", "PDF", "SVG", "MP4", "MOV", "GIF", "WEBP"].contains(ext) {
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

    var menuLabel: String {
        switch self {
        case .mp4:  return "MP4 (Default · Best Compatibility)"
        case .mkv:  return "MKV (Highest Quality)"
        case .webm: return "WebM (Native YouTube)"
        case .mp3:  return "MP3 (Audio Only)"
        case .wav:  return "WAV (Lossless Audio)"
        }
    }

    var ytDlpArgs: [String] {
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
    let requestedEngine: DownloadEngine
    var resolvedEngine: DownloadEngine
    let destinationFolder: URL
    let stageLocally: Bool
    let saveMetadata: Bool
    let politeRateLimit: Bool
    let videoFormat: VideoFormat
    var title: String
    var status: DownloadJobStatus
    var progress: Double
    var filesDownloaded: Int = 0
    var totalFiles: Int? = nil
    var detailText: String
    var logs: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        sourceURL: String,
        requestedEngine: DownloadEngine,
        resolvedEngine: DownloadEngine,
        destinationFolder: URL,
        stageLocally: Bool,
        saveMetadata: Bool,
        politeRateLimit: Bool = true,
        videoFormat: VideoFormat = .mp4
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.requestedEngine = requestedEngine
        self.resolvedEngine = resolvedEngine
        self.destinationFolder = destinationFolder
        self.stageLocally = stageLocally
        self.saveMetadata = saveMetadata
        self.politeRateLimit = politeRateLimit
        self.videoFormat = videoFormat
        self.title = URL(string: sourceURL)?.host.map { host in
            let path = URL(string: sourceURL)?.lastPathComponent ?? ""
            return path.isEmpty || path == "/" ? host : "\(host)/\(path)"
        } ?? sourceURL
        self.status = .queued
        self.progress = 0
        self.detailText = "Queued..."
        self.logs = ""
        self.createdAt = Date()
    }
}
