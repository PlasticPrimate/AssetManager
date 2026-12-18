import Darwin
import Foundation
import SQLite3

private let stripSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension MicroStripStore {
    // MARK: - Writer Internals (`writerQueue` only)

    func chunkFileURL(generation: UInt32, chunkID: UInt32) -> URL {
        directory.appendingPathComponent(String(format: "chunk_%06u_g%05u.bin", chunkID, generation))
    }

    func openLocked() {
        isOpen = true
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        // Acquire non-blocking exclusive writer lock; second instance gracefully opens read-only.
        let lfd = open(lockFileURL.path, O_CREAT | O_RDWR, 0o644)
        if lfd >= 0 {
            if flock(lfd, LOCK_EX | LOCK_NB) == 0 {
                lockFD = lfd
                canWrite = true
            } else {
                close(lfd)
                canWrite = false
            }
        } else {
            canWrite = false
        }

        openSQLiteLocked()
        loadAndValidateChunksLocked()
    }

    private func openSQLiteLocked() {
        var handle: OpaquePointer?
        let flags = canWrite
            ? (SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return
        }
        db = handle
        if canWrite {
            let setup = """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            PRAGMA busy_timeout=5000;
            CREATE TABLE IF NOT EXISTS strip_meta (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                generation INTEGER NOT NULL,
                next_chunk INTEGER NOT NULL,
                next_slot INTEGER NOT NULL,
                allocated_slots INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS strip_slots (
                key TEXT PRIMARY KEY,
                chunk INTEGER NOT NULL,
                slot INTEGER NOT NULL,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                flags INTEGER NOT NULL,
                generation INTEGER NOT NULL
            );
            """
            if sqlite3_exec(handle, setup, nil, nil, nil) != SQLITE_OK {
                sqlite3_close_v2(handle)
                db = nil
                // Rebuild corrupt disposable index DB cleanly.
                let fm = FileManager.default
                try? fm.removeItem(at: dbURL)
                try? fm.removeItem(atPath: dbURL.path + "-wal")
                try? fm.removeItem(atPath: dbURL.path + "-shm")
                var fresh: OpaquePointer?
                if sqlite3_open_v2(dbURL.path, &fresh, flags, nil) == SQLITE_OK, let fresh {
                    _ = sqlite3_exec(fresh, setup, nil, nil, nil)
                    db = fresh
                }
            }
        }
    }

    private func loadAndValidateChunksLocked() {
        guard let db else { return }

        var gen: UInt32 = 1
        var nextChunk: UInt32 = 0
        var nextSlot: Int = 1
        var allocated: Int = 0

        var metaStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db, "SELECT generation, next_chunk, next_slot, allocated_slots FROM strip_meta WHERE id = 1;", -1, &metaStmt, nil
        ) == SQLITE_OK {
            if sqlite3_step(metaStmt) == SQLITE_ROW {
                gen = UInt32(max(1, sqlite3_column_int64(metaStmt, 0)))
                nextChunk = UInt32(max(0, sqlite3_column_int64(metaStmt, 1)))
                nextSlot = max(1, min(Self.usableSlotsPerChunk + 1, Int(sqlite3_column_int64(metaStmt, 2))))
                allocated = max(0, Int(sqlite3_column_int64(metaStmt, 3)))
            }
            sqlite3_finalize(metaStmt)
        }

        // Load all slot entries for the active generation and verify every referenced chunk with fstat + header check.
        var loadedRefs: [String: StripRef] = [:]
        var referencedChunks: Set<UInt32> = []
        var staleKeys: [String] = []

        var slotStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db, "SELECT key, chunk, slot, width, height, flags, generation FROM strip_slots;", -1, &slotStmt, nil
        ) == SQLITE_OK {
            while sqlite3_step(slotStmt) == SQLITE_ROW {
                guard let cKey = sqlite3_column_text(slotStmt, 0) else { continue }
                let key = String(cString: cKey)
                let chunkID = UInt32(max(0, sqlite3_column_int64(slotStmt, 1)))
                let slotIdx = Int(sqlite3_column_int64(slotStmt, 2))
                let w = Int(sqlite3_column_int64(slotStmt, 3))
                let h = Int(sqlite3_column_int64(slotStmt, 4))
                let flags = Int(sqlite3_column_int64(slotStmt, 5))
                let rowGen = UInt32(max(0, sqlite3_column_int64(slotStmt, 6)))
                guard rowGen == gen,
                      Self.alignedRowBytes(width: w) * h <= Self.slotBytes,
                      let ref = StripRef(
                          chunkID: chunkID, slotIndex: slotIdx, width: w, height: h,
                          hasAlpha: (flags & 1) != 0, generation: rowGen
                      ) else {
                    staleKeys.append(key)
                    continue
                }
                loadedRefs[key] = ref
                referencedChunks.insert(chunkID)
            }
            sqlite3_finalize(slotStmt)
        }

        // Map and fstat-validate each referenced chunk (and the active write chunk if present).
        var validChunks: [UInt64: MappedChunk] = [:]
        var validChunkSizes: [UInt32: Int] = [:]
        var chunksToOpen = referencedChunks
        if nextSlot > 1 || nextChunk > 0 {
            chunksToOpen.insert(nextChunk)
        }
        for cid in chunksToOpen {
            if let mapped = openAndValidateChunkForReadLocked(generation: gen, chunkID: cid) {
                validChunks[Self.chunkMapKey(generation: gen, chunkID: cid)] = mapped
                validChunkSizes[cid] = mapped.length
            }
        }

        // Drop any index entries whose chunk file is missing, corrupt, or truncated past the slot boundary.
        var verifiedRefs: [String: StripRef] = [:]
        verifiedRefs.reserveCapacity(loadedRefs.count)
        for (key, ref) in loadedRefs {
            if let fileLen = validChunkSizes[ref.chunkID],
               (ref.slotIndex + 1) * Self.slotBytes <= fileLen {
                verifiedRefs[key] = ref
            } else {
                staleKeys.append(key)
            }
        }

        if canWrite && !staleKeys.isEmpty {
            deleteSlotKeysLocked(staleKeys)
        }

        // If the previous write chunk is missing or truncated, advance cleanly to a fresh chunk ID.
        if canWrite, (nextSlot > 1 || nextChunk > 0), validChunkSizes[nextChunk] == nil {
            let maxValid = validChunkSizes.keys.max()
            nextChunk = (maxValid.map { $0 + 1 }) ?? (nextChunk + 1)
            nextSlot = 1
        }

        activeWriteChunkID = nextChunk
        activeWriteSlot = nextSlot
        totalAllocatedSlots = max(verifiedRefs.count, allocated)

        readLock.lock()
        activeGeneration = gen
        mappedChunks = validChunks
        refsByKey = verifiedRefs
        readLock.unlock()

        if canWrite {
            persistMetaLocked(generation: gen, nextChunk: activeWriteChunkID, nextSlot: activeWriteSlot, allocated: totalAllocatedSlots)
        }
    }

    private func openAndValidateChunkForReadLocked(generation: UInt32, chunkID: UInt32) -> MappedChunk? {
        let url = chunkFileURL(generation: generation, chunkID: chunkID)
        let rfd = open(url.path, O_RDONLY)
        guard rfd >= 0 else { return nil }
        defer { close(rfd) }

        var st = stat()
        guard fstat(rfd, &st) == 0 else { return nil }
        let fileLen = Int(st.st_size)
        guard fileLen >= Self.slotBytes * 2 else { return nil }

        guard let mapped = MappedChunk(fd: rfd, length: fileLen, chunkID: chunkID, generation: generation) else {
            return nil
        }
        // Validate versioned header in page 0.
        let hdr = mapped.base.assumingMemoryBound(to: UInt32.self)
        let magic = hdr[0]
        let version = hdr[1]
        let hdrGen = hdr[2]
        let hdrSlotBytes = hdr[3]
        let hdrCap = hdr[4]
        let hdrChunkID = hdr[5]
        let hdrFlags = hdr[6]
        guard magic == Self.chunkMagic,
              version == Self.formatVersion,
              hdrGen == generation,
              hdrSlotBytes == UInt32(Self.slotBytes),
              hdrCap == UInt32(Self.usableSlotsPerChunk),
              hdrChunkID == chunkID,
              hdrFlags == Self.formatFlagsDisplayP3BGRA else {
            return nil
        }
        return mapped
    }

    private func ensureActiveWriteChunkLocked(generation: UInt32) -> Bool {
        if activeWriteSlot > Self.usableSlotsPerChunk {
            if activeWriteFD >= 0 { close(activeWriteFD); activeWriteFD = -1 }
            activeWriteChunkID &+= 1
            activeWriteSlot = 1
        }
        if activeWriteFD >= 0 {
            return true
        }
        let cid = activeWriteChunkID
        let url = chunkFileURL(generation: generation, chunkID: cid)
        let chunkKey = Self.chunkMapKey(generation: generation, chunkID: cid)

        let existed = FileManager.default.fileExists(atPath: url.path)
        let wfd = open(url.path, O_CREAT | O_RDWR, 0o644)
        guard wfd >= 0 else { return false }

        if !existed {
            guard ftruncate(wfd, off_t(Self.chunkFileBytes)) == 0 else {
                close(wfd)
                try? FileManager.default.removeItem(at: url)
                return false
            }
            // Write versioned header into page 0 (bytes 0..<32) before mapping.
            let headerWords: [UInt32] = [
                Self.chunkMagic,
                Self.formatVersion,
                generation,
                UInt32(Self.slotBytes),
                UInt32(Self.usableSlotsPerChunk),
                cid,
                Self.formatFlagsDisplayP3BGRA,
                0
            ]
            let headerOK = headerWords.withUnsafeBytes { raw in
                Self.pwriteAll(fd: wfd, buffer: raw.baseAddress!, count: raw.count, offset: 0)
            }
            guard headerOK, fcntl(wfd, F_BARRIERFSYNC) == 0 else {
                close(wfd)
                try? FileManager.default.removeItem(at: url)
                return false
            }
        } else {
            var st = stat()
            if fstat(wfd, &st) != 0 || Int(st.st_size) < Self.chunkFileBytes {
                close(wfd)
                activeWriteChunkID &+= 1
                activeWriteSlot = 1
                return ensureActiveWriteChunkLocked(generation: generation)
            }
        }

        // Ensure a read-only MAP_SHARED mapping exists for readers.
        readLock.lock()
        let alreadyMapped = mappedChunks[chunkKey] != nil
        readLock.unlock()
        if !alreadyMapped {
            guard let mapped = openAndValidateChunkForReadLocked(generation: generation, chunkID: cid) else {
                close(wfd)
                return false
            }
            readLock.lock()
            mappedChunks[chunkKey] = mapped
            readLock.unlock()
        }

        activeWriteFD = wfd
        return true
    }

    func appendBatchLocked(_ slots: [RenderedSlot]) -> Int {
        guard canWrite, let db else { return 0 }
        let gen = currentGeneration

        var written: [(slot: RenderedSlot, ref: StripRef)] = []
        written.reserveCapacity(slots.count)
        var dirtyFDs: [Int32] = []

        for item in slots {
            guard item.geometry.byteCount > 0,
                  item.geometry.byteCount <= Self.slotBytes,
                  item.pixels.count == item.geometry.byteCount else { continue }
            guard ensureActiveWriteChunkLocked(generation: gen) else { break }

            let cid = activeWriteChunkID
            let slotIdx = activeWriteSlot
            guard let ref = StripRef(
                chunkID: cid,
                slotIndex: slotIdx,
                width: item.geometry.width,
                height: item.geometry.height,
                hasAlpha: item.hasAlpha,
                generation: gen
            ) else { break }

            let fileOffset = off_t(slotIdx) * off_t(Self.slotBytes)
            // Write exact slot pixels (and zero-fill remainder of page so no stale bytes ever exist).
            let wrotePixels = item.pixels.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return Self.pwriteAll(fd: activeWriteFD, buffer: base, count: raw.count, offset: fileOffset)
            }
            guard wrotePixels else { break }
            let remainder = Self.slotBytes - item.pixels.count
            if remainder > 0 {
                let wrotePad = Self.zeroSlotBuffer.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    return Self.pwriteAll(
                        fd: activeWriteFD, buffer: base, count: remainder,
                        offset: fileOffset + off_t(item.pixels.count)
                    )
                }
                guard wrotePad else { break }
            }

            if !dirtyFDs.contains(activeWriteFD) {
                dirtyFDs.append(activeWriteFD)
            }
            activeWriteSlot += 1
            totalAllocatedSlots += 1
            written.append((item, ref))

            if activeWriteSlot > Self.usableSlotsPerChunk {
                // Flush before closing full chunk so pages hit disk before SQLite commit.
                guard fcntl(activeWriteFD, F_BARRIERFSYNC) == 0 else {
                    // Do not publish uncommitted slots from a failed barrier.
                    written.removeAll()
                    break
                }
                dirtyFDs.removeAll { $0 == activeWriteFD }
                close(activeWriteFD)
                activeWriteFD = -1
                activeWriteChunkID &+= 1
                activeWriteSlot = 1
            }
        }

        guard !written.isEmpty else { return 0 }

        // Barrier-sync every written chunk BEFORE committing index rows in SQLite.
        for fd in dirtyFDs {
            guard fcntl(fd, F_BARRIERFSYNC) == 0 else {
                return 0
            }
        }

        // Commit index rows + metadata in one SQLite transaction.
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            return 0
        }
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO strip_slots (key, chunk, slot, width, height, flags, generation) VALUES (?, ?, ?, ?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return 0
        }
        defer { sqlite3_finalize(stmt) }

        var commitOK = true
        for entry in written {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, entry.slot.key, -1, stripSQLiteTransient)
            sqlite3_bind_int64(stmt, 2, sqlite3_int64(entry.ref.chunkID))
            sqlite3_bind_int64(stmt, 3, sqlite3_int64(entry.ref.slotIndex))
            sqlite3_bind_int64(stmt, 4, sqlite3_int64(entry.ref.width))
            sqlite3_bind_int64(stmt, 5, sqlite3_int64(entry.ref.height))
            sqlite3_bind_int64(stmt, 6, entry.ref.hasAlpha ? 1 : 0)
            sqlite3_bind_int64(stmt, 7, sqlite3_int64(entry.ref.generation))
            if sqlite3_step(stmt) != SQLITE_DONE {
                commitOK = false
                break
            }
        }
        if commitOK {
            persistMetaInActiveTransactionLocked(
                generation: gen, nextChunk: activeWriteChunkID,
                nextSlot: activeWriteSlot, allocated: totalAllocatedSlots
            )
            commitOK = sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
        } else {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        }
        guard commitOK else { return 0 }

        // Publish into hot in-memory dictionary only after durable barrier + SQLite commit.
        readLock.lock()
        if activeGeneration == gen {
            for entry in written {
                refsByKey[entry.slot.key] = entry.ref
            }
        }
        readLock.unlock()

        return written.count
    }

    func compactIfNeededLocked(minDeadSlots: Int, minDeadRatio: Double) -> Bool {
        guard canWrite, let db else { return false }
        readLock.lock()
        let oldGen = activeGeneration
        let liveSnapshot = refsByKey
        let oldChunksSnapshot = mappedChunks
        readLock.unlock()

        let liveCount = liveSnapshot.count
        let deadSlots = max(0, totalAllocatedSlots - liveCount)
        guard deadSlots >= minDeadSlots,
              totalAllocatedSlots > 0,
              Double(deadSlots) / Double(totalAllocatedSlots) >= minDeadRatio else {
            return false
        }

        let newGen = oldGen &+ 1 == 0 ? 1 : oldGen &+ 1
        var newChunkID: UInt32 = 0
        var newSlot: Int = 1
        var writeFD: Int32 = -1
        var newMapped: [UInt64: MappedChunk] = [:]
        var newRefs: [String: StripRef] = [:]
        newRefs.reserveCapacity(liveCount)
        var createdURLs: [URL] = []

        func closeWriteFD(sync: Bool) -> Bool {
            guard writeFD >= 0 else { return true }
            let ok = !sync || fcntl(writeFD, F_BARRIERFSYNC) == 0
            close(writeFD)
            writeFD = -1
            return ok
        }

        func openFreshChunk(_ cid: UInt32) -> Bool {
            let url = chunkFileURL(generation: newGen, chunkID: cid)
            let fd = open(url.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
            guard fd >= 0 else { return false }
            guard ftruncate(fd, off_t(Self.chunkFileBytes)) == 0 else {
                close(fd); try? FileManager.default.removeItem(at: url); return false
            }
            let headerWords: [UInt32] = [
                Self.chunkMagic, Self.formatVersion, newGen,
                UInt32(Self.slotBytes), UInt32(Self.usableSlotsPerChunk),
                cid, Self.formatFlagsDisplayP3BGRA, 0
            ]
            let hdrOK = headerWords.withUnsafeBytes { raw in
                Self.pwriteAll(fd: fd, buffer: raw.baseAddress!, count: raw.count, offset: 0)
            }
            guard hdrOK, fcntl(fd, F_BARRIERFSYNC) == 0,
                  let mapped = openAndValidateChunkForReadLocked(generation: newGen, chunkID: cid) else {
                close(fd); try? FileManager.default.removeItem(at: url); return false
            }
            writeFD = fd
            newMapped[Self.chunkMapKey(generation: newGen, chunkID: cid)] = mapped
            createdURLs.append(url)
            return true
        }

        var failed = false
        for (key, oldRef) in liveSnapshot {
            let oldKey = Self.chunkMapKey(generation: oldRef.generation, chunkID: oldRef.chunkID)
            guard let oldChunk = oldChunksSnapshot[oldKey] else { continue }
            let srcOff = oldRef.slotIndex * Self.slotBytes
            guard srcOff + Self.slotBytes <= oldChunk.length else { continue }

            if newSlot > Self.usableSlotsPerChunk {
                if !closeWriteFD(sync: true) { failed = true; break }
                newChunkID &+= 1
                newSlot = 1
            }
            if writeFD < 0, !openFreshChunk(newChunkID) {
                failed = true; break
            }
            guard let ref = StripRef(
                chunkID: newChunkID, slotIndex: newSlot,
                width: oldRef.width, height: oldRef.height,
                hasAlpha: oldRef.hasAlpha, generation: newGen
            ) else { failed = true; break }

            let dstOff = off_t(newSlot) * off_t(Self.slotBytes)
            guard Self.pwriteAll(fd: writeFD, buffer: oldChunk.base.advanced(by: srcOff), count: Self.slotBytes, offset: dstOff) else {
                failed = true; break
            }
            newRefs[key] = ref
            newSlot += 1
        }

        if failed || !closeWriteFD(sync: true) {
            _ = closeWriteFD(sync: false)
            for u in createdURLs { try? FileManager.default.removeItem(at: u) }
            return false
        }

        // Swap SQLite table atomically.
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            for u in createdURLs { try? FileManager.default.removeItem(at: u) }
            return false
        }
        _ = sqlite3_exec(db, "DELETE FROM strip_slots;", nil, nil, nil)
        var stmt: OpaquePointer?
        let sql = "INSERT INTO strip_slots (key, chunk, slot, width, height, flags, generation) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var commitOK = sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK
        if commitOK, let stmt {
            for (key, ref) in newRefs {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, key, -1, stripSQLiteTransient)
                sqlite3_bind_int64(stmt, 2, sqlite3_int64(ref.chunkID))
                sqlite3_bind_int64(stmt, 3, sqlite3_int64(ref.slotIndex))
                sqlite3_bind_int64(stmt, 4, sqlite3_int64(ref.width))
                sqlite3_bind_int64(stmt, 5, sqlite3_int64(ref.height))
                sqlite3_bind_int64(stmt, 6, ref.hasAlpha ? 1 : 0)
                sqlite3_bind_int64(stmt, 7, sqlite3_int64(ref.generation))
                if sqlite3_step(stmt) != SQLITE_DONE { commitOK = false; break }
            }
            sqlite3_finalize(stmt)
        }
        if commitOK {
            persistMetaInActiveTransactionLocked(
                generation: newGen, nextChunk: newChunkID,
                nextSlot: newSlot, allocated: newRefs.count
            )
            commitOK = sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK
        } else {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        }
        guard commitOK else {
            for u in createdURLs { try? FileManager.default.removeItem(at: u) }
            return false
        }

        if activeWriteFD >= 0 { close(activeWriteFD); activeWriteFD = -1 }
        activeWriteChunkID = newChunkID
        activeWriteSlot = newSlot
        totalAllocatedSlots = newRefs.count

        readLock.lock()
        activeGeneration = newGen
        mappedChunks = newMapped
        refsByKey = newRefs
        readLock.unlock()

        // Unlink retired chunk files without truncating; live CGImages retain their old MappedChunk cleanly.
        unlinkChunkFilesLocked(olderThanOrEqualGeneration: oldGen)
        return true
    }

    func clearAllLocked() {
        let oldGen = currentGeneration
        let nextGen: UInt32 = (oldGen &+ 1 == 0) ? 1 : (oldGen &+ 1)

        if activeWriteFD >= 0 { close(activeWriteFD); activeWriteFD = -1 }
        activeWriteChunkID = 0
        activeWriteSlot = 1
        totalAllocatedSlots = 0

        readLock.lock()
        activeGeneration = nextGen
        refsByKey.removeAll(keepingCapacity: false)
        mappedChunks.removeAll(keepingCapacity: false)
        readLock.unlock()

        if canWrite, let db {
            _ = sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION; DELETE FROM strip_slots;", nil, nil, nil)
            persistMetaInActiveTransactionLocked(generation: nextGen, nextChunk: 0, nextSlot: 1, allocated: 0)
            _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
            unlinkChunkFilesLocked(olderThanOrEqualGeneration: oldGen)
        }
    }

    private func unlinkChunkFilesLocked(olderThanOrEqualGeneration maxGen: UInt32) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let keepGenSuffix = String(format: "_g%05u.bin", currentGeneration)
        for name in names where name.hasPrefix("chunk_") && name.hasSuffix(".bin") && !name.hasSuffix(keepGenSuffix) {
            // Only remove disposable chunk files inside `self.directory` (POSIX unlink preserves live mmaps).
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
        _ = maxGen
    }

    private func deleteSlotKeysLocked(_ keys: [String]) {
        guard canWrite, let db, !keys.isEmpty else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM strip_slots WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt {
            for k in keys {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, k, -1, stripSQLiteTransient)
                _ = sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
        _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    private func persistMetaLocked(generation: UInt32, nextChunk: UInt32, nextSlot: Int, allocated: Int) {
        guard canWrite, let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else { return }
        persistMetaInActiveTransactionLocked(
            generation: generation, nextChunk: nextChunk, nextSlot: nextSlot, allocated: allocated
        )
        _ = sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    private func persistMetaInActiveTransactionLocked(generation: UInt32, nextChunk: UInt32, nextSlot: Int, allocated: Int) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO strip_meta (id, generation, next_chunk, next_slot, allocated_slots) VALUES (1, ?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        sqlite3_bind_int64(stmt, 1, sqlite3_int64(generation))
        sqlite3_bind_int64(stmt, 2, sqlite3_int64(nextChunk))
        sqlite3_bind_int64(stmt, 3, sqlite3_int64(nextSlot))
        sqlite3_bind_int64(stmt, 4, sqlite3_int64(allocated))
        _ = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    static func pwriteAll(fd: Int32, buffer: UnsafeRawPointer, count: Int, offset: off_t) -> Bool {
        var writtenTotal = 0
        while writtenTotal < count {
            let n = pwrite(fd, buffer.advanced(by: writtenTotal), count - writtenTotal, offset + off_t(writtenTotal))
            if n > 0 {
                writtenTotal += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}
