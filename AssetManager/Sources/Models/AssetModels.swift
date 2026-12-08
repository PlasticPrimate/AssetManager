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

struct FolderNode: Identifiable, Hashable, Sendable {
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

enum GridViewMode: String, CaseIterable, Identifiable, Sendable {
    case masonry
    case uniform

    var id: String { rawValue }
    var label: String {
        switch self {
        case .masonry: return "Masonry"
        case .uniform: return "Uniform"
        }
    }
}

enum AssetMediaType: String, Sendable {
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

    var badgeLabel: String? {
        nil
    }
}

struct AssetItem: Identifiable, Hashable, Sendable {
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
        politeRateLimit: Bool = true
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.requestedEngine = requestedEngine
        self.resolvedEngine = resolvedEngine
        self.destinationFolder = destinationFolder
        self.stageLocally = stageLocally
        self.saveMetadata = saveMetadata
        self.politeRateLimit = politeRateLimit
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
