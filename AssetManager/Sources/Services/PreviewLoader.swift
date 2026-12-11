import Foundation

/// Runs slow picture loads (reading the original file, often over the NAS) a few at a time.
///
/// - **Lanes with priority promotion:** grid cards, the opened viewer, and background preparation each
///   have their own concurrency budget. If a higher-priority caller (viewer or grid) asks for a file
///   that is already queued in a lower lane (background prep), the existing job is promoted immediately
///   instead of reading the NAS twice.
/// - **Shared loads:** if two screens ask for the same picture at once, it is loaded once and both get it.
/// - **Cancelling:** a card that scrolls away stops waiting at once. The load itself is dropped if it
///   hasn't started yet; once started, it finishes into the disk cache.
actor PreviewLoader {
    static let shared = PreviewLoader()

    enum Lane: Hashable, Sendable {
        case background // making small copies ahead of time for newly added pictures
        case grid       // grid cards, filmstrip, preloading neighbours
        case viewer     // the picture the user is looking at (full screen, Inspector)

        var priority: Int {
            switch self {
            case .background: return 0
            case .grid: return 1
            case .viewer: return 2
            }
        }
    }

    private static let limits: [Lane: Int] = [.grid: 3, .viewer: 2, .background: 2]

    private var freeSlots: [Lane: Int] = PreviewLoader.limits
    private var slotQueue: [Lane: [(id: UUID, key: String, cont: CheckedContinuation<Lane?, Never>)]] = [:]

    private struct Job {
        let token: UUID
        var lane: Lane
        var isStarted: Bool
        var queuedSlotID: UUID?
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<SendableImage?, Never>]
    }
    private var jobs: [String: Job] = [:]

    init() {}

    /// Loads `key` with `work`, sharing the load with anyone else asking for the same key and promoting
    /// queued lower-priority work when a higher-priority screen asks for it. Returns nil at once if cancelled.
    func load(
        key: String,
        lane: Lane,
        work: @escaping @Sendable () async -> SendableImage?
    ) async -> SendableImage? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<SendableImage?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                addWaiter(key: key, id: waiterID, cont: cont, lane: lane, work: work)
            }
        } onCancel: {
            Task { await self.removeWaiter(key: key, id: waiterID) }
        }
    }

    private func addWaiter(
        key: String,
        id: UUID,
        cont: CheckedContinuation<SendableImage?, Never>,
        lane: Lane,
        work: @escaping @Sendable () async -> SendableImage?
    ) {
        if jobs[key] != nil {
            jobs[key]!.waiters[id] = cont
            promoteIfNeeded(key: key, to: lane)
            return
        }
        let token = UUID()
        jobs[key] = Job(token: token, lane: lane, isStarted: false, queuedSlotID: nil, task: nil, waiters: [id: cont])
        jobs[key]!.task = Task {
            guard let acquiredLane = await self.acquire(key: key, token: token, initialLane: lane) else { return }
            // Re-check after awaiting a slot: if the job was cancelled while queued (race between release and dropQueued),
            // immediately release the lane without running `work()` over the NAS.
            guard !Task.isCancelled, self.markStartedIfActive(key: key, token: token) else {
                self.release(acquiredLane)
                self.finish(key: key, token: token, result: nil)
                return
            }
            // Run at priority matching the acquired lane so a `.background` job promoted to
            // `.grid`/`.viewer` executes on P-cores instead of staying throttled at `.utility`.
            let workPriority: TaskPriority = acquiredLane == .background ? .utility : .userInitiated
            let result = await Task.detached(priority: workPriority) {
                await work()
            }.value
            self.release(acquiredLane)
            self.finish(key: key, token: token, result: result)
        }
    }

    private func markStartedIfActive(key: String, token: UUID) -> Bool {
        guard var job = jobs[key], job.token == token, !job.waiters.isEmpty else { return false }
        job.isStarted = true
        jobs[key] = job
        return true
    }

    private func promoteIfNeeded(key: String, to newLane: Lane) {
        guard let job = jobs[key], newLane.priority > job.lane.priority else { return }
        let oldLane = job.lane
        jobs[key]?.lane = newLane

        guard let slotID = job.queuedSlotID,
              let idx = slotQueue[oldLane]?.firstIndex(where: { $0.id == slotID }) else { return }
        let entry = slotQueue[oldLane]!.remove(at: idx)

        if let free = freeSlots[newLane], free > 0 {
            freeSlots[newLane] = free - 1
            jobs[key]?.queuedSlotID = nil
            entry.cont.resume(returning: newLane)
        } else {
            slotQueue[newLane, default: []].append(entry)
        }
    }

    private func removeWaiter(key: String, id: UUID) {
        guard let cont = jobs[key]?.waiters.removeValue(forKey: id) else { return }
        cont.resume(returning: nil)
        if let job = jobs[key], job.waiters.isEmpty {
            // Only drop/cancel jobs that haven't started reading yet. Once started, keep the job entry
            // registered until `finish` so a re-request joins the in-flight read instead of duplicating NAS traffic.
            if !job.isStarted {
                job.task?.cancel()
                jobs.removeValue(forKey: key)
            }
        }
    }

    private func finish(key: String, token: UUID, result: SendableImage?) {
        guard let job = jobs[key], job.token == token else { return }
        jobs.removeValue(forKey: key)
        for cont in job.waiters.values { cont.resume(returning: result) }
    }

    // MARK: - Slots

    /// Waits for a free slot in the job's current lane (which may be promoted while queued).
    /// Returns the lane whose slot was acquired, or nil if cancelled while waiting.
    private func acquire(key: String, token: UUID, initialLane: Lane) async -> Lane? {
        if Task.isCancelled { return nil }
        let lane = (jobs[key]?.token == token ? jobs[key]?.lane : nil) ?? initialLane
        if let free = freeSlots[lane], free > 0 {
            freeSlots[lane] = free - 1
            return lane
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Lane?, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                let currentLane = (jobs[key]?.token == token ? jobs[key]?.lane : nil) ?? lane
                if let free = freeSlots[currentLane], free > 0 {
                    freeSlots[currentLane] = free - 1
                    cont.resume(returning: currentLane)
                    return
                }
                if jobs[key]?.token == token {
                    jobs[key]?.queuedSlotID = id
                }
                slotQueue[currentLane, default: []].append((id, key, cont))
            }
        } onCancel: {
            Task { await self.dropQueued(id: id) }
        }
    }

    private func dropQueued(id: UUID) {
        for lane in [Lane.viewer, .grid, .background] {
            if let i = slotQueue[lane]?.firstIndex(where: { $0.id == id }) {
                let entry = slotQueue[lane]!.remove(at: i)
                if jobs[entry.key]?.queuedSlotID == id {
                    jobs[entry.key]?.queuedSlotID = nil
                }
                entry.cont.resume(returning: nil)
                return
            }
        }
    }

    private func release(_ lane: Lane) {
        if var queue = slotQueue[lane], !queue.isEmpty {
            let next = queue.removeFirst()
            slotQueue[lane] = queue
            if jobs[next.key]?.queuedSlotID == next.id {
                jobs[next.key]?.queuedSlotID = nil
            }
            next.cont.resume(returning: lane)
        } else {
            freeSlots[lane, default: 0] += 1
        }
    }
}
