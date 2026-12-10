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
}

enum BoardKind: String, Codable, Sendable, CaseIterable {
    case settings, order, columns, mosaic
}

enum BoardIO {
    static let folderName = ".board"

    /// Reads every Mac's file in the folder. Nothing if the folder isn't there (the NAS is offline).
    static func read(folder: URL) -> [String: BoardFile] {
        var isDir: ObjCBool = false
        let dir = folder.appendingPathComponent(folderName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [:] }
        var files: [String: BoardFile] = [:]
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(name)),
                  let file = try? JSONDecoder().decode(BoardFile.self, from: data) else { continue }
            files[name] = file
        }
        return files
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
