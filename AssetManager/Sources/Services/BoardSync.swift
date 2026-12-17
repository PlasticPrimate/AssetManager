import Foundation

// Each folder's arrangement lives in a hidden `.board/` folder inside it, so it travels with the files
// and both Macs see the same thing (docs/board-layout-plan.md). Each Mac writes only its own file and
// reads the others'; for each kind of change (Layout and Sort, order, columns, Mosaic sizes) the newest
// wins. One file per Mac avoids the conflict copies a single shared file gets.

/// When a change was made and by which Mac (the tie-breaker).
struct BoardStamp: Codable, Sendable, Equatable {
    var at: Double
    var by: String

    func isNewer(than other: BoardStamp?) -> Bool {
        guard let other else { return true }
        return at != other.at ? at > other.at : by > other.by
    }
}

struct Stamped<Value: Codable & Sendable>: Codable, Sendable {
    var stamp: BoardStamp
    var value: Value
}

struct BoardSettings: Codable, Sendable, Equatable {
    var mode: String
    var sort: String
    var gridSizeStep: Double? = nil

    init(mode: String, sort: String, gridSizeStep: Double? = nil) {
        self.mode = mode
        self.sort = sort
        self.gridSizeStep = gridSizeStep
    }
}

/// One Mac's file. Pictures are named by their path inside the folder, so the file still fits when
/// the NAS is mounted somewhere else on another Mac.
struct BoardFile: Codable, Sendable {
    var version = 1
    var settings: Stamped<BoardSettings>?
    var order: Stamped<[String]>?
    /// Column count -> picture -> column.
    var columns: Stamped<[String: [String: Int]]>?
    var mosaic: Stamped<[String: Int]>?
    /// Relative paths of favorited pictures inside this folder (travels with the folder and syncs across Macs).
    var favorites: Stamped<[String]>?
}

enum BoardKind: String, Codable, Sendable, CaseIterable {
    case settings, order, columns, mosaic, favorites
}

struct BoardFileMeta: Equatable, Sendable {
    let modDate: Date
    let fileSize: Int
}

struct BoardPollResult: Sendable {
    let folderReachable: Bool
    let hasOwnFile: Bool
    let files: [String: BoardFile]
    let metas: [String: BoardFileMeta]
}

enum BoardIO {
    static let folderName = ".board"

    /// Reads every Mac's file in the folder. Nothing if the folder isn't there (the NAS is offline).
    static func read(folder: URL) -> [String: BoardFile] {
        let dir = folder.appendingPathComponent(folderName, isDirectory: true)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [:] }
        var files: [String: BoardFile] = [:]
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let file = try? JSONDecoder().decode(BoardFile.self, from: data) else { continue }
            files[name] = file
        }
        return files
    }

    /// Polls `.board/` efficiently: distinguishes an offline/unreachable folder from a missing `.board/`,
    /// tracks this Mac's own file alongside peers (so a wiped local catalog still restores its NAS backup
    /// on first read while subsequent unchanged 4s polls skip reading it), and only marks a file's
    /// `(modDate, fileSize)` as seen when it was already unchanged or successfully read and decoded.
    static func poll(
        folder: URL,
        ownFileName: String,
        previousMetas: [String: BoardFileMeta],
        forceRead: Bool
    ) -> BoardPollResult {
        let fm = FileManager.default
        var folderIsDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &folderIsDir), folderIsDir.boolValue else {
            return BoardPollResult(folderReachable: false, hasOwnFile: false, files: [:], metas: [:])
        }
        let dir = folder.appendingPathComponent(folderName, isDirectory: true)
        // Call `contentsOfDirectory` directly without a preceding `fileExists` stat so missing `.board/`
        // folders fail in 1 SMB round-trip instead of 2 (while non-directory `.board` returns ENOTDIR).
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: []
        ) else {
            return BoardPollResult(folderReachable: true, hasOwnFile: false, files: [:], metas: [:])
        }

        var hasOwnFile = false
        var metas: [String: BoardFileMeta] = [:]
        var files: [String: BoardFile] = [:]
        for url in urls {
            let name = url.lastPathComponent
            guard name.hasSuffix(".json"), !name.hasPrefix(".") else { continue }
            if name == ownFileName {
                hasOwnFile = true
            }
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let meta = BoardFileMeta(
                modDate: vals?.contentModificationDate ?? .distantPast,
                fileSize: vals?.fileSize ?? -1
            )
            if !forceRead, previousMetas[name] == meta {
                // Already read and applied previously; skip SMB read & JSON decode.
                metas[name] = meta
            } else if let data = try? Data(contentsOf: url),
                      let file = try? JSONDecoder().decode(BoardFile.self, from: data) {
                files[name] = file
                metas[name] = meta
            }
            // If read/decode failed (e.g. transient SMB error), intentionally omit from `metas`
            // so the next 4s poll retries instead of marking the unreadable version as seen.
        }
        return BoardPollResult(folderReachable: true, hasOwnFile: hasOwnFile, files: files, metas: metas)
    }

    /// Writes this Mac's file (to a temporary file, then renamed). Never creates the folder itself:
    /// with the NAS offline, its mount point is missing and nothing is written.
    @discardableResult
    static func write(_ file: BoardFile, named name: String, folder: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return false }
        let dir = folder.appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
        } catch {
            if !FileManager.default.fileExists(atPath: dir.path) { return false }
        }
        guard let data = try? JSONEncoder().encode(file) else { return false }
        return (try? data.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil
    }
}
