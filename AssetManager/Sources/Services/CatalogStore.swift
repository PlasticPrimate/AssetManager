import Foundation
import SQLite3

/// Shared persisted types owned by the local SQLite catalog.
struct StoredViewSettings: Codable, Sendable, Equatable {
    var mode: String
    var sort: String
    var gridSizeStep: Double? = nil

    init(mode: String, sort: String, gridSizeStep: Double? = nil) {
        self.mode = mode
        self.sort = sort
        self.gridSizeStep = gridSizeStep
    }
}

struct TrashedAssetRecord: Sendable, Equatable {
    var path: String
    var snapshot: TrashFileSnapshot?
}

struct PersistedLibrarySidebar: Codable, Sendable {
    var folders: [LibraryFolder]
    var topLevelOrder: [String]
    var builtInCustomNames: [String: String]
    var hiddenBuiltIns: [String]
}

struct PersistedUIState: Codable, Sendable {
    var sortOrder: String = AssetSortOrder.dateNewest.rawValue
    var sidebarWidth: Double = 240
    var inspectorWidth: Double = 296
    var customDeviceNames: [String: String] = [:]
    var collapsedDeviceIDs: [String] = []
    var expandedFolderPaths: [String] = []
    var expandedLibraryFolderIDs: [String] = []
    var isSidebarLibraryExpanded: Bool? = nil
    var isSidebarSourcesExpanded: Bool? = nil
}

struct CatalogSnapshot: Sendable {
    var roots: [StorageRoot] = []
    var assets: [AssetItem] = []
    var subfolders: [UUID: [FolderNode]] = [:]
    var favorites: Set<String> = []
    var trashedPaths: Set<String> = []
    var trashedSnapshots: [String: TrashFileSnapshot] = [:]
    var assetColors: [String: UInt32] = [:]
    var customOrderByView: [String: [String]] = [:]
    var columnMemory: [String: [String: Int]] = [:]
    var mosaicRoles: [String: [String: Int]] = [:]
    var customNamesByPath: [String: String] = [:]
    var viewSettings: [String: StoredViewSettings] = [:]
    var boardStamps: [String: [String: BoardStamp]] = [:]
    var librarySidebar: PersistedLibrarySidebar?
    var uiState: PersistedUIState = PersistedUIState()
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Single local SQLite catalog (`catalog.sqlite`) replacing 17 separate JSON files and preference keys.
///
/// - **Local SSD only:** originals stay on the NAS; the catalog stays on this Mac in WAL mode.
/// - **Serialized writes:** every write runs in strict FIFO order on one serial queue inside an atomic
///   transaction, so rapid edits can never finish out of order or revert earlier changes.
/// - **Zero data loss on upgrade:** on first launch, imports all legacy JSON + UserDefaults state into
///   `catalog.sqlite` and leaves the old files untouched as a rollback backup.
final class CatalogStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.atelier.AssetManager.catalog", qos: .utility)
    private let appSupportDir: URL
    private let dbURL: URL
    private let userDefaults: UserDefaults
    private var db: OpaquePointer?

    private let errorLock = NSLock()
    private var _onWriteError: (@Sendable (String) -> Void)?
    private var pendingErrors: [String] = []

    /// Called on the main queue if a database open, read, or write fails so the app can notify the user
    /// instead of failing silently (replays any early init/corruption errors immediately on attach).
    var onWriteError: (@Sendable (String) -> Void)? {
        get {
            errorLock.lock(); defer { errorLock.unlock() }
            return _onWriteError
        }
        set {
            errorLock.lock()
            _onWriteError = newValue
            let queued = newValue != nil ? pendingErrors : []
            if newValue != nil { pendingErrors.removeAll() }
            errorLock.unlock()
            if let handler = newValue, !queued.isEmpty {
                DispatchQueue.main.async {
                    for msg in queued { handler(msg) }
                }
            }
        }
    }

    init(directory: URL? = nil, userDefaults: UserDefaults = .standard) {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport.appendingPathComponent("AssetManager", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.appSupportDir = dir
        self.dbURL = dir.appendingPathComponent("catalog.sqlite")
        self.userDefaults = userDefaults

        queue.sync {
            openAndPrepareSchema()
            migrateLegacyDataIfNeeded()
        }
    }

    deinit {
        let handle = db
        db = nil
        if let handle {
            sqlite3_close_v2(handle)
        }
    }

    // MARK: - Synchronous Initial Load & Flush

    func loadSnapshot() -> CatalogSnapshot {
        queue.sync {
            readSnapshotLocked()
        }
    }

    func flush() {
        queue.sync {}
    }

    /// Runs a full SQLite B-tree `PRAGMA quick_check(1)` off the launch hot path.
    /// Returns `true` when SQLite reports `"ok"`, or `false` (and reports via `onWriteError`) otherwise.
    func runIntegrityCheck() -> Bool {
        queue.sync {
            guard let db else {
                reportError("Local catalog database is unavailable")
                return false
            }
            var checkStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA quick_check(1);", -1, &checkStmt, nil) == SQLITE_OK else {
                reportError("Local catalog integrity check failed: \(lastErrorMessage())")
                return false
            }
            defer { sqlite3_finalize(checkStmt) }
            if sqlite3_step(checkStmt) == SQLITE_ROW,
               let status = columnString(checkStmt, 0) {
                if status.lowercased() == "ok" {
                    return true
                }
                reportError("Local catalog database appears corrupted: \(status)")
                return false
            }
            reportError("Local catalog integrity check failed: \(lastErrorMessage())")
            return false
        }
    }

    // MARK: - Serialized Asynchronous Writes

    func saveRoots(_ roots: [StorageRoot]) {
        queue.async { [weak self] in
            self?.writeRootsLocked(roots)
        }
    }

    func saveAssets(_ assets: [AssetItem], forRootIDs rootIDs: Set<UUID>, subfolders: [UUID: [FolderNode]]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                for rootID in rootIDs {
                    try self.execute("DELETE FROM assets WHERE root_id = ?;", bindings: [.text(rootID.uuidString)])
                }
                try self.upsertAssetsBatchLocked(assets)
                try self.setKVJSONLocked("subfolders", value: subfolders)
            }
        }
    }

    /// Targeted delta sync for scanned roots: deletes only removed paths and upserts only added/changed rows
    /// instead of deleting and re-inserting every asset in a 20k-photo root when 1 file changes.
    func syncRootAssetsDelta(
        removedPaths: [String],
        upserted: [AssetItem],
        subfolders: [UUID: [FolderNode]]?
    ) {
        guard !removedPaths.isEmpty || !upserted.isEmpty || subfolders != nil else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                if !removedPaths.isEmpty {
                    try self.deletePathsBatchLocked(table: .assets, paths: removedPaths)
                }
                if !upserted.isEmpty {
                    try self.upsertAssetsBatchLocked(upserted)
                }
                if let subfolders {
                    try self.setKVJSONLocked("subfolders", value: subfolders)
                }
            }
        }
    }

    /// Atomically replaces one renamed asset row without rewriting the rest of the catalog.
    func renameAsset(oldPath: String, newItem: AssetItem) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                if oldPath != newItem.id {
                    try self.execute("DELETE FROM assets WHERE path = ?;", bindings: [.text(oldPath)])
                }
                try self.upsertAssetsBatchLocked([newItem])
            }
        }
    }

    /// Deletes only the specified asset rows in a single atomic transaction.
    func deleteAssets(paths: [String]) {
        guard !paths.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.deletePathsBatchLocked(table: .assets, paths: paths)
            }
        }
    }

    /// Reassigns all assets belonging to `oldRootID` over to `newRootID` using `idx_assets_root_id`.
    func reassignRoot(from oldRootID: UUID, to newRootID: UUID) {
        guard oldRootID != newRootID else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.execute(
                    "UPDATE assets SET root_id = ? WHERE root_id = ?;",
                    bindings: [.text(newRootID.uuidString), .text(oldRootID.uuidString)]
                )
            }
        }
    }

    func saveSubfolders(_ subfolders: [UUID: [FolderNode]]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.setKVJSONLocked("subfolders", value: subfolders)
            }
        }
    }

    func replaceAllAssets(_ assets: [AssetItem], subfolders: [UUID: [FolderNode]]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.execute("DELETE FROM assets;")
                try self.upsertAssetsBatchLocked(assets)
                try self.setKVJSONLocked("subfolders", value: subfolders)
            }
        }
    }

    func saveFavorites(_ favorites: Set<String>) {
        let list = Array(favorites)
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.execute("DELETE FROM favorites;")
                try self.insertFavoritesBatchLocked(list)
            }
        }
    }

    func addFavorites(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.insertFavoritesBatchLocked(paths)
            }
        }
    }

    func removeFavorites(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.deletePathsBatchLocked(table: .favorites, paths: paths)
            }
        }
    }

    func saveTrashedPaths(_ trashedPaths: Set<String>, snapshots: [String: TrashFileSnapshot] = [:]) {
        let entries: [(String, TrashFileSnapshot?)] = trashedPaths.map { ($0, snapshots[$0]) }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.execute("DELETE FROM trashed_paths;")
                try self.insertTrashedPathsBatchLocked(entries)
            }
        }
    }

    func upsertTrashedRecord(_ record: TrashedAssetRecord) {
        upsertTrashedRecords([record])
    }

    func upsertTrashedPath(_ path: String, snapshot: TrashFileSnapshot?) {
        upsertTrashedRecords([TrashedAssetRecord(path: path, snapshot: snapshot)])
    }

    func upsertTrashedRecords(_ records: [TrashedAssetRecord]) {
        guard !records.isEmpty else { return }
        let entries: [(String, TrashFileSnapshot?)] = records.map { ($0.path, $0.snapshot) }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.insertTrashedPathsBatchLocked(entries)
            }
        }
    }

    func removeTrashedPaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.deletePathsBatchLocked(table: .trashedPaths, paths: paths)
            }
        }
    }

    func saveAssetColors(_ colors: [String: UInt32]) {
        guard !colors.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.upsertAssetColorsBatchLocked(colors)
            }
        }
    }

    func upsertAssetColors(_ entries: [String: UInt32]) {
        saveAssetColors(entries)
    }

    func renameAssetColor(oldPath: String, newPath: String) {
        guard oldPath != newPath else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.execute(
                    "UPDATE OR REPLACE asset_colors SET path = ? WHERE path = ?;",
                    bindings: [.text(newPath), .text(oldPath)]
                )
            }
        }
    }

    func deleteAssetColors(paths: [String]) {
        guard !paths.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.deletePathsBatchLocked(table: .assetColors, paths: paths)
            }
        }
    }

    func replaceAssetColors(_ colors: [String: UInt32]) {
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.execute("DELETE FROM asset_colors;")
                try self.upsertAssetColorsBatchLocked(colors)
            }
        }
    }

    /// Persists a full remapped catalog snapshot (roots, assets, favorites, trash, colors, sidebar,
    /// layout metadata, board stamps, subfolders, and UI state) in a single atomic SQLite transaction
    /// instead of 13 separate disk flushes.
    func applyVolumeRemapSnapshot(_ snapshot: CatalogSnapshot) {
        let favoritesList = Array(snapshot.favorites)
        let trashedEntries: [(String, TrashFileSnapshot?)] = snapshot.trashedPaths.map {
            ($0, snapshot.trashedSnapshots[$0])
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.inTransactionLocked {
                try self.replaceRootsRawLocked(snapshot.roots)
                try self.execute("DELETE FROM assets;")
                try self.upsertAssetsBatchLocked(snapshot.assets)
                try self.execute("DELETE FROM favorites;")
                try self.insertFavoritesBatchLocked(favoritesList)
                try self.execute("DELETE FROM trashed_paths;")
                try self.insertTrashedPathsBatchLocked(trashedEntries)
                try self.execute("DELETE FROM asset_colors;")
                try self.upsertAssetColorsBatchLocked(snapshot.assetColors)
                try self.setKVJSONLocked("subfolders", value: snapshot.subfolders)
                if let sidebar = snapshot.librarySidebar {
                    try self.setKVJSONLocked("library_sidebar", value: sidebar)
                }
                try self.setKVJSONLocked("custom_order", value: snapshot.customOrderByView)
                try self.setKVJSONLocked("custom_names", value: snapshot.customNamesByPath)
                try self.setKVJSONLocked("column_memory", value: snapshot.columnMemory)
                try self.setKVJSONLocked("mosaic_roles", value: snapshot.mosaicRoles)
                try self.setKVJSONLocked("view_settings", value: snapshot.viewSettings)
                try self.setKVJSONLocked("board_stamps", value: snapshot.boardStamps)
                try self.setKVJSONLocked("ui_state", value: snapshot.uiState)
            }
        }
    }

    func saveLibrarySidebar(_ sidebar: PersistedLibrarySidebar) {
        queue.async { [weak self] in
            self?.writeKVLocked("library_sidebar", value: sidebar)
        }
    }

    func saveCustomOrder(_ order: [String: [String]]) {
        queue.async { [weak self] in
            self?.writeKVLocked("custom_order", value: order)
        }
    }

    func saveColumnMemory(_ memory: [String: [String: Int]]) {
        queue.async { [weak self] in
            self?.writeKVLocked("column_memory", value: memory)
        }
    }

    func saveMosaicRoles(_ roles: [String: [String: Int]]) {
        queue.async { [weak self] in
            self?.writeKVLocked("mosaic_roles", value: roles)
        }
    }

    func saveCustomNames(_ names: [String: String]) {
        queue.async { [weak self] in
            self?.writeKVLocked("custom_names", value: names)
        }
    }

    func saveViewSettings(_ settings: [String: StoredViewSettings]) {
        queue.async { [weak self] in
            self?.writeKVLocked("view_settings", value: settings)
        }
    }

    func saveBoardStamps(_ stamps: [String: [String: BoardStamp]]) {
        queue.async { [weak self] in
            self?.writeKVLocked("board_stamps", value: stamps)
        }
    }

    func saveUIState(_ state: PersistedUIState) {
        queue.async { [weak self] in
            self?.writeKVLocked("ui_state", value: state)
        }
    }

    // MARK: - Schema & Migration

    private func openAndPrepareSchema() {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Could not open catalog.sqlite"
            if let handle { sqlite3_close_v2(handle) }
            reportError(msg)
            return
        }
        self.db = handle

        let pragmas = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA busy_timeout=5000;
        PRAGMA foreign_keys=ON;
        """
        if sqlite3_exec(handle, pragmas, nil, nil, nil) != SQLITE_OK {
            let msg = lastErrorMessage()
            sqlite3_close_v2(handle)
            self.db = nil
            reportError("Local catalog database error: \(msg)")
            return
        }

        let schema = """
        CREATE TABLE IF NOT EXISTS kv (
            key TEXT PRIMARY KEY,
            value BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS roots (
            sort_order INTEGER NOT NULL,
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            path TEXT NOT NULL,
            kind TEXT NOT NULL,
            device_id TEXT,
            device_name TEXT,
            volume_uuid TEXT,
            bookmark_data BLOB
        );
        CREATE TABLE IF NOT EXISTS assets (
            path TEXT PRIMARY KEY,
            root_id TEXT NOT NULL,
            filename TEXT NOT NULL,
            file_ext TEXT NOT NULL,
            media_type TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            date_modified REAL NOT NULL,
            date_added REAL NOT NULL,
            pixel_width INTEGER,
            pixel_height INTEGER,
            duration REAL,
            source_url TEXT,
            source_tool TEXT,
            metadata_probed INTEGER,
            page_count INTEGER,
            frame_count INTEGER
        );
        CREATE INDEX IF NOT EXISTS idx_assets_root_id ON assets(root_id);
        CREATE TABLE IF NOT EXISTS favorites (
            path TEXT PRIMARY KEY
        );
        CREATE TABLE IF NOT EXISTS trashed_paths (
            path TEXT PRIMARY KEY,
            snapshot_json TEXT
        );
        CREATE TABLE IF NOT EXISTS asset_colors (
            path TEXT PRIMARY KEY,
            color_key INTEGER NOT NULL
        );
        """
        if sqlite3_exec(handle, schema, nil, nil, nil) != SQLITE_OK {
            let msg = lastErrorMessage()
            sqlite3_close_v2(handle)
            self.db = nil
            reportError("Local catalog database error: \(msg)")
            return
        }
        // Safe additive column migrations for existing catalogs.
        sqlite3_exec(handle, "ALTER TABLE roots ADD COLUMN bookmark_data BLOB;", nil, nil, nil)
        sqlite3_exec(handle, "ALTER TABLE trashed_paths ADD COLUMN snapshot_json TEXT;", nil, nil, nil)
        sqlite3_exec(handle, "ALTER TABLE assets ADD COLUMN page_count INTEGER;", nil, nil, nil)
        sqlite3_exec(handle, "ALTER TABLE assets ADD COLUMN frame_count INTEGER;", nil, nil, nil)

        // Fast O(1) header/schema integrity probe on launch instead of full-DB PRAGMA quick_check(1),
        // which scans every B-tree page synchronously before the window can appear.
        var checkStmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, "SELECT count(*) FROM sqlite_master;", -1, &checkStmt, nil)
        let stepRC = prepRC == SQLITE_OK ? sqlite3_step(checkStmt) : prepRC
        sqlite3_finalize(checkStmt)
        if prepRC != SQLITE_OK || stepRC != SQLITE_ROW {
            let msg = lastErrorMessage()
            sqlite3_close_v2(handle)
            self.db = nil
            reportError("Local catalog database appears corrupted: \(msg)")
            return
        }
    }

    private struct LegacyPersistedIndex: Codable {
        let assets: [AssetItem]
        let subfolders: [UUID: [FolderNode]]
    }

    private func migrateLegacyDataIfNeeded() {
        guard db != nil else { return }
        // Only migrate when the sentinel key is genuinely missing; never overwrite newer SQLite data
        // on a transient SQLITE_BUSY / read error.
        guard case .missing = readKVResultLocked("migrated_v1") else { return }

        var snapshot = CatalogSnapshot()
        let decoder = JSONDecoder()

        if let data = userDefaults.data(forKey: "AssetManager.StorageRoots.v1"),
           let decoded = try? decoder.decode([StorageRoot].self, from: data) {
            snapshot.roots = decoded
        }
        if let favs = userDefaults.array(forKey: "AssetManager.Favorites.v1") as? [String] {
            snapshot.favorites = Set(favs)
        }
        if let rawSort = userDefaults.string(forKey: "AssetManager.SortOrder.v1") {
            snapshot.uiState.sortOrder = rawSort
        }
        let savedSidebar = userDefaults.double(forKey: "AssetManager.SidebarWidth.v1")
        if savedSidebar >= 190 && savedSidebar <= 400 {
            snapshot.uiState.sidebarWidth = savedSidebar
        }
        let savedInspector = userDefaults.double(forKey: "AssetManager.InspectorWidth.v1")
        if savedInspector >= 240 && savedInspector <= 460 {
            snapshot.uiState.inspectorWidth = savedInspector
        }
        if let names = userDefaults.dictionary(forKey: "AssetManager.DeviceNames.v1") as? [String: String] {
            snapshot.uiState.customDeviceNames = names
        }
        if let collapsed = userDefaults.array(forKey: "AssetManager.CollapsedDevices.v1") as? [String] {
            snapshot.uiState.collapsedDeviceIDs = collapsed
        }
        if let expanded = userDefaults.array(forKey: "AssetManager.ExpandedFolders.v1") as? [String] {
            snapshot.uiState.expandedFolderPaths = expanded
        }
        if let expandedLib = userDefaults.array(forKey: "AssetManager.ExpandedLibraryFolders.v1") as? [String] {
            snapshot.uiState.expandedLibraryFolderIDs = expandedLib
        }

        func readLegacyJSON<T: Decodable>(_ filename: String, as type: T.Type) -> T? {
            let url = appSupportDir.appendingPathComponent(filename)
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(type, from: data)
        }

        if let idx = readLegacyJSON("library_index.json", as: LegacyPersistedIndex.self) {
            snapshot.assets = idx.assets
            snapshot.subfolders = idx.subfolders
        }
        if let order = readLegacyJSON("custom_order.json", as: [String: [String]].self) {
            snapshot.customOrderByView = order
        }
        if let cols = readLegacyJSON("column_memory.json", as: [String: [String: Int]].self) {
            snapshot.columnMemory = cols
        }
        if let roles = readLegacyJSON("mosaic_roles.json", as: [String: [String: Int]].self) {
            snapshot.mosaicRoles = roles
        }
        if let names = readLegacyJSON("custom_names.json", as: [String: String].self) {
            snapshot.customNamesByPath = names
        }
        if let settings = readLegacyJSON("view_settings.json", as: [String: StoredViewSettings].self) {
            snapshot.viewSettings = settings
        }
        if let stamps = readLegacyJSON("board_stamps.json", as: [String: [String: BoardStamp]].self) {
            snapshot.boardStamps = stamps
        }
        if let sidebar = readLegacyJSON("library_folders.json", as: PersistedLibrarySidebar.self) {
            snapshot.librarySidebar = sidebar
        }

        inTransactionLocked {
            try self.replaceRootsRawLocked(snapshot.roots)
            try self.upsertAssetsBatchLocked(snapshot.assets)
            try self.insertFavoritesBatchLocked(Array(snapshot.favorites))
            try self.setKVJSONLocked("subfolders", value: snapshot.subfolders)
            try self.setKVJSONLocked("custom_order", value: snapshot.customOrderByView)
            try self.setKVJSONLocked("column_memory", value: snapshot.columnMemory)
            try self.setKVJSONLocked("mosaic_roles", value: snapshot.mosaicRoles)
            try self.setKVJSONLocked("custom_names", value: snapshot.customNamesByPath)
            try self.setKVJSONLocked("view_settings", value: snapshot.viewSettings)
            try self.setKVJSONLocked("board_stamps", value: snapshot.boardStamps)
            if let sidebar = snapshot.librarySidebar {
                try self.setKVJSONLocked("library_sidebar", value: sidebar)
            }
            try self.setKVJSONLocked("ui_state", value: snapshot.uiState)
            try self.execute("INSERT OR REPLACE INTO kv(key, value) VALUES (?, ?);",
                             bindings: [.text("migrated_v1"), .blob(Data("1".utf8))])
        }
    }

    // MARK: - Internal SQLite Helpers

    private enum Binding {
        case text(String)
        case optionalText(String?)
        case int64(Int64)
        case optionalInt(Int?)
        case double(Double)
        case optionalDouble(Double?)
        case blob(Data)
        case optionalBlob(Data?)
    }

    private struct SQLiteError: Error {
        let message: String
    }

    private func inTransactionLocked(_ body: () throws -> Void) {
        guard let db else {
            reportError("Local catalog database is unavailable")
            return
        }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            reportError(lastErrorMessage())
            return
        }
        do {
            try body()
            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                let err = lastErrorMessage()
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                reportError(err)
            }
        } catch let err as SQLiteError {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            reportError(err.message)
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            reportError(error.localizedDescription)
        }
    }

    private func writeRootsLocked(_ roots: [StorageRoot]) {
        inTransactionLocked {
            try replaceRootsRawLocked(roots)
        }
    }

    private func replaceRootsRawLocked(_ roots: [StorageRoot]) throws {
        try execute("DELETE FROM roots;")
        for (idx, root) in roots.enumerated() {
            try execute(
                """
                INSERT OR REPLACE INTO roots(sort_order, id, name, path, kind, device_id, device_name, volume_uuid, bookmark_data)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bindings: [
                    .int64(Int64(idx)),
                    .text(root.id.uuidString),
                    .text(root.name),
                    .text(root.path),
                    .text(root.kind.rawValue),
                    .optionalText(root.deviceID),
                    .optionalText(root.deviceName),
                    .optionalText(root.volumeUUID),
                    .optionalBlob(root.bookmarkData)
                ]
            )
        }
    }

    /// Reuses a single prepared SQLite statement across all asset rows (5–10× faster than re-preparing per row).
    private func upsertAssetsBatchLocked(_ assets: [AssetItem]) throws {
        guard !assets.isEmpty else { return }
        guard let db else { throw SQLiteError(message: "Catalog database is closed") }
        let sql = """
        INSERT OR REPLACE INTO assets(
            path, root_id, filename, file_ext, media_type, file_size,
            date_modified, date_added, pixel_width, pixel_height, duration,
            source_url, source_tool, metadata_probed, page_count, frame_count
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastErrorMessage())
        }
        var rootStrings: [UUID: String] = [:]
        for item in assets {
            let rootStr: String
            if let cached = rootStrings[item.rootID] {
                rootStr = cached
            } else {
                let s = item.rootID.uuidString
                rootStrings[item.rootID] = s
                rootStr = s
            }
            sqlite3_bind_text(stmt, 1, item.id, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 2, rootStr, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 3, item.filename, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 4, item.fileExtension, -1, sqliteTransient)
            sqlite3_bind_text(stmt, 5, item.mediaType.rawValue, -1, sqliteTransient)
            sqlite3_bind_int64(stmt, 6, item.fileSize)
            sqlite3_bind_double(stmt, 7, item.dateModified.timeIntervalSinceReferenceDate)
            sqlite3_bind_double(stmt, 8, item.dateAdded.timeIntervalSinceReferenceDate)
            if let pw = item.pixelWidth { sqlite3_bind_int64(stmt, 9, Int64(pw)) } else { sqlite3_bind_null(stmt, 9) }
            if let ph = item.pixelHeight { sqlite3_bind_int64(stmt, 10, Int64(ph)) } else { sqlite3_bind_null(stmt, 10) }
            if let dur = item.durationSeconds { sqlite3_bind_double(stmt, 11, dur) } else { sqlite3_bind_null(stmt, 11) }
            if let srcURL = item.sourceURL { sqlite3_bind_text(stmt, 12, srcURL, -1, sqliteTransient) } else { sqlite3_bind_null(stmt, 12) }
            if let srcTool = item.sourceTool { sqlite3_bind_text(stmt, 13, srcTool, -1, sqliteTransient) } else { sqlite3_bind_null(stmt, 13) }
            if let probed = item.metadataProbed { sqlite3_bind_int64(stmt, 14, probed ? 1 : 0) } else { sqlite3_bind_null(stmt, 14) }
            if let pages = item.pageCount { sqlite3_bind_int64(stmt, 15, Int64(pages)) } else { sqlite3_bind_null(stmt, 15) }
            if let frames = item.frameCount { sqlite3_bind_int64(stmt, 16, Int64(frames)) } else { sqlite3_bind_null(stmt, 16) }

            let stepResult = sqlite3_step(stmt)
            guard stepResult == SQLITE_DONE else {
                throw SQLiteError(message: lastErrorMessage())
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    private enum PathTable: String {
        case assets = "assets"
        case favorites = "favorites"
        case trashedPaths = "trashed_paths"
        case assetColors = "asset_colors"
    }

    private func deletePathsBatchLocked(table: PathTable, paths: [String]) throws {
        guard !paths.isEmpty else { return }
        guard let db else { throw SQLiteError(message: "Catalog database is closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "DELETE FROM \(table.rawValue) WHERE path = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastErrorMessage())
        }
        for path in paths {
            sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
            let stepResult = sqlite3_step(stmt)
            guard stepResult == SQLITE_DONE else {
                throw SQLiteError(message: lastErrorMessage())
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    private func insertFavoritesBatchLocked(_ paths: [String]) throws {
        guard !paths.isEmpty else { return }
        guard let db else { throw SQLiteError(message: "Catalog database is closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO favorites(path) VALUES (?);", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastErrorMessage())
        }
        for path in paths {
            sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
            let stepResult = sqlite3_step(stmt)
            guard stepResult == SQLITE_DONE else {
                throw SQLiteError(message: lastErrorMessage())
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    private func insertTrashedPathsBatchLocked(_ entries: [(String, TrashFileSnapshot?)]) throws {
        guard !entries.isEmpty else { return }
        guard let db else { throw SQLiteError(message: "Catalog database is closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO trashed_paths(path, snapshot_json) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastErrorMessage())
        }
        let encoder = JSONEncoder()
        for (path, snapshot) in entries {
            sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
            if let snapshot, let data = try? encoder.encode(snapshot), let json = String(data: data, encoding: .utf8) {
                sqlite3_bind_text(stmt, 2, json, -1, sqliteTransient)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            let stepResult = sqlite3_step(stmt)
            guard stepResult == SQLITE_DONE else {
                throw SQLiteError(message: lastErrorMessage())
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    private func upsertAssetColorsBatchLocked(_ colors: [String: UInt32]) throws {
        guard !colors.isEmpty else { return }
        guard let db else { throw SQLiteError(message: "Catalog database is closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO asset_colors(path, color_key) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastErrorMessage())
        }
        for (path, colorKey) in colors {
            sqlite3_bind_text(stmt, 1, path, -1, sqliteTransient)
            sqlite3_bind_int64(stmt, 2, Int64(colorKey))
            let stepResult = sqlite3_step(stmt)
            guard stepResult == SQLITE_DONE else {
                throw SQLiteError(message: lastErrorMessage())
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
    }

    private func writeKVLocked<T: Encodable>(_ key: String, value: T) {
        inTransactionLocked {
            try setKVJSONLocked(key, value: value)
        }
    }

    private func setKVJSONLocked<T: Encodable>(_ key: String, value: T) throws {
        let data = try JSONEncoder().encode(value)
        try execute("INSERT OR REPLACE INTO kv(key, value) VALUES (?, ?);", bindings: [.text(key), .blob(data)])
    }

    private enum KVReadResult {
        case found(Data)
        case missing
        case error(String)
    }

    private func readKVResultLocked(_ key: String) -> KVReadResult {
        guard let db else { return .error("Database not open") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value FROM kv WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return .error(lastErrorMessage())
        }
        sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            let len = Int(sqlite3_column_bytes(stmt, 0))
            guard len > 0, let ptr = sqlite3_column_blob(stmt, 0) else { return .found(Data()) }
            return .found(Data(bytes: ptr, count: len))
        }
        if rc == SQLITE_DONE { return .missing }
        return .error(lastErrorMessage())
    }

    private func readKVDataLocked(_ key: String) -> Data? {
        switch readKVResultLocked(key) {
        case .found(let data): return data
        case .missing: return nil
        case .error(let msg):
            reportError("Catalog read failed (\(key)): \(msg)")
            return nil
        }
    }

    private func readKVJSONLocked<T: Decodable>(_ key: String, as type: T.Type, decoder: JSONDecoder) -> T? {
        guard let data = readKVDataLocked(key) else { return nil }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            reportError("Catalog key \(key) failed to decode: \(error.localizedDescription)")
            return nil
        }
    }

    private func readSnapshotLocked() -> CatalogSnapshot {
        var snap = CatalogSnapshot()
        guard let db else {
            reportError("Local catalog database could not be read")
            return snap
        }

        // Roots (use stored metadata directly — never probe SMB volumes synchronously on startup)
        var rootUUIDCache: [String: UUID] = [:]
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, "SELECT id, name, path, kind, device_id, device_name, volume_uuid, bookmark_data FROM roots ORDER BY sort_order ASC;", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let idStr = columnString(stmt, 0), let id = UUID(uuidString: idStr),
                          let name = columnString(stmt, 1),
                          let path = columnString(stmt, 2),
                          let kindStr = columnString(stmt, 3),
                          let kind = StorageKind(rawValue: kindStr) else { continue }
                    rootUUIDCache[idStr] = id
                    let devID = columnString(stmt, 4)
                    let devName = columnString(stmt, 5)
                    let volUUID = columnString(stmt, 6)
                    let bookmark = columnBlob(stmt, 7)
                    snap.roots.append(StorageRoot(
                        storedID: id, name: name, path: path, kind: kind,
                        deviceID: devID, deviceName: devName, volumeUUID: volUUID,
                        bookmarkData: bookmark
                    ))
                }
            }
        }

        // Assets (O(1) capacity hint via MAX(rowid) instead of full-table COUNT(*),
        // cache root UUID parsing, and pass stored path so URL.path isn't bridged)
        do {
            var hintStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT MAX(rowid) FROM assets;", -1, &hintStmt, nil) == SQLITE_OK {
                if sqlite3_step(hintStmt) == SQLITE_ROW,
                   sqlite3_column_type(hintStmt, 0) != SQLITE_NULL {
                    let maxRowID = Int(sqlite3_column_int64(hintStmt, 0))
                    if maxRowID > 0 {
                        snap.assets.reserveCapacity(min(maxRowID, 250_000))
                    }
                }
            }
            sqlite3_finalize(hintStmt)

            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
            SELECT path, root_id, filename, file_ext, media_type, file_size,
                   date_modified, date_added, pixel_width, pixel_height, duration,
                   source_url, source_tool, metadata_probed, page_count, frame_count
            FROM assets;
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let path = columnString(stmt, 0),
                          let rootStr = columnString(stmt, 1),
                          let filename = columnString(stmt, 2),
                          let ext = columnString(stmt, 3),
                          let mediaStr = columnString(stmt, 4),
                          let mediaType = AssetMediaType(rawValue: mediaStr) else { continue }
                    let rootID: UUID
                    if let cached = rootUUIDCache[rootStr] {
                        rootID = cached
                    } else if let parsed = UUID(uuidString: rootStr) {
                        rootUUIDCache[rootStr] = parsed
                        rootID = parsed
                    } else {
                        continue
                    }
                    let fileSize = sqlite3_column_int64(stmt, 5)
                    let dateMod = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 6))
                    let dateAdd = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(stmt, 7))
                    let pw: Int? = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 8))
                    let ph: Int? = sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 9))
                    let dur: Double? = sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10)
                    let srcURL = columnString(stmt, 11)
                    let srcTool = columnString(stmt, 12)
                    let probed: Bool? = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : (sqlite3_column_int64(stmt, 13) != 0)
                    let pageCount: Int? = sqlite3_column_type(stmt, 14) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 14))
                    let frameCount: Int? = sqlite3_column_type(stmt, 15) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 15))
                    snap.assets.append(AssetItem(
                        url: URL(fileURLWithPath: path),
                        rootID: rootID,
                        filename: filename,
                        fileExtension: ext,
                        mediaType: mediaType,
                        fileSize: fileSize,
                        dateModified: dateMod,
                        dateAdded: dateAdd,
                        pixelWidth: pw,
                        pixelHeight: ph,
                        durationSeconds: dur,
                        pageCount: pageCount,
                        frameCount: frameCount,
                        sourceURL: srcURL,
                        sourceTool: srcTool,
                        metadataProbed: probed,
                        cachedPath: path
                    ))
                }
            }
        }

        // Favorites
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, "SELECT path FROM favorites;", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let path = columnString(stmt, 0) {
                        snap.favorites.insert(path)
                    }
                }
            }
        }

        // Trashed paths & frozen file-identity snapshots (in-app soft trash)
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let decoder = JSONDecoder()
            if sqlite3_prepare_v2(db, "SELECT path, snapshot_json FROM trashed_paths;", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let path = columnString(stmt, 0) {
                        snap.trashedPaths.insert(path)
                        if let json = columnString(stmt, 1),
                           let data = json.data(using: .utf8),
                           let snapshot = try? decoder.decode(TrashFileSnapshot.self, from: data) {
                            snap.trashedSnapshots[path] = snapshot
                        }
                    }
                }
            }
        }

        // Perceptual OKLCH color sort keys
        do {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if sqlite3_prepare_v2(db, "SELECT path, color_key FROM asset_colors;", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let path = columnString(stmt, 0) {
                        let raw = sqlite3_column_int64(stmt, 1)
                        if raw >= 0 && raw <= Int64(UInt32.max) {
                            snap.assetColors[path] = UInt32(raw)
                        }
                    }
                }
            }
        }

        let decoder = JSONDecoder()
        snap.subfolders = readKVJSONLocked("subfolders", as: [UUID: [FolderNode]].self, decoder: decoder) ?? [:]
        snap.customOrderByView = readKVJSONLocked("custom_order", as: [String: [String]].self, decoder: decoder) ?? [:]
        snap.columnMemory = readKVJSONLocked("column_memory", as: [String: [String: Int]].self, decoder: decoder) ?? [:]
        snap.mosaicRoles = readKVJSONLocked("mosaic_roles", as: [String: [String: Int]].self, decoder: decoder) ?? [:]
        snap.customNamesByPath = readKVJSONLocked("custom_names", as: [String: String].self, decoder: decoder) ?? [:]
        snap.viewSettings = readKVJSONLocked("view_settings", as: [String: StoredViewSettings].self, decoder: decoder) ?? [:]
        snap.boardStamps = readKVJSONLocked("board_stamps", as: [String: [String: BoardStamp]].self, decoder: decoder) ?? [:]
        snap.librarySidebar = readKVJSONLocked("library_sidebar", as: PersistedLibrarySidebar.self, decoder: decoder)
        snap.uiState = readKVJSONLocked("ui_state", as: PersistedUIState.self, decoder: decoder) ?? PersistedUIState()
        return snap
    }

    private func execute(_ sql: String, bindings: [Binding] = []) throws {
        guard let db else { throw SQLiteError(message: "Catalog database is closed") }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteError(message: lastErrorMessage())
        }
        for (i, binding) in bindings.enumerated() {
            let idx = Int32(i + 1)
            switch binding {
            case .text(let s):
                sqlite3_bind_text(stmt, idx, s, -1, sqliteTransient)
            case .optionalText(let s):
                if let s { sqlite3_bind_text(stmt, idx, s, -1, sqliteTransient) }
                else { sqlite3_bind_null(stmt, idx) }
            case .int64(let n):
                sqlite3_bind_int64(stmt, idx, n)
            case .optionalInt(let n):
                if let n { sqlite3_bind_int64(stmt, idx, Int64(n)) }
                else { sqlite3_bind_null(stmt, idx) }
            case .double(let d):
                sqlite3_bind_double(stmt, idx, d)
            case .optionalDouble(let d):
                if let d { sqlite3_bind_double(stmt, idx, d) }
                else { sqlite3_bind_null(stmt, idx) }
            case .blob(let data):
                _ = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(data.count), sqliteTransient)
                }
            case .optionalBlob(let data):
                if let data {
                    _ = data.withUnsafeBytes { raw in
                        sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(data.count), sqliteTransient)
                    }
                } else {
                    sqlite3_bind_null(stmt, idx)
                }
            }
        }
        let stepResult = sqlite3_step(stmt)
        guard stepResult == SQLITE_DONE || stepResult == SQLITE_ROW else {
            throw SQLiteError(message: lastErrorMessage())
        }
    }

    private func columnString(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr)
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ idx: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, idx) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, idx))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private func lastErrorMessage() -> String {
        guard let db else { return "Unknown SQLite error" }
        return String(cString: sqlite3_errmsg(db))
    }

    private func reportError(_ message: String) {
        errorLock.lock()
        let handler = _onWriteError
        if handler == nil {
            pendingErrors.append(message)
        }
        errorLock.unlock()
        if let handler {
            DispatchQueue.main.async {
                handler(message)
            }
        }
    }
}
