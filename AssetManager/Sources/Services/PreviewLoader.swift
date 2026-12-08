import Foundation

/// Runs slow picture loads (reading the original file, often over the NAS) a few at a time.
///
/// - **Lanes:** grid cards share one lane; the picture you opened (full screen, Inspector) has its
///   own, so a click never waits behind a screenful of cards.
/// - **Shared loads:** if two screens ask for the same picture at once, it's loaded once and both get it.
/// - **Cancelling:** a card that scrolls away stops waiting at once. The load itself is dropped only
///   when nobody is waiting for it any more; once started, it finishes into the cache.
actor PreviewLoader {
    static let shared = PreviewLoader()

    enum Lane: Hashable, Sendable {
        case grid    // grid cards, filmstrip, preloading neighbours
        case viewer  // the picture the user is looking at (full screen, Inspector)
        case background // making small copies ahead of time for newly added pictures
    }

    private static let limits: [Lane: Int] = [.grid: 3, .viewer: 2, .background: 2]

    private var freeSlots: [Lane: Int] = PreviewLoader.limits
    private var slotQueue: [Lane: [(id: UUID, cont: CheckedContinuation<Bool, Never>)]] = [:]

    private struct Job {
        let token: UUID
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<SendableImage?, Never>]
    }
    private var jobs: [String: Job] = [:]

    /// Loads `key` with `work` (which should also store the result in the cache), sharing the load
    /// with anyone else asking for the same key. Returns nil at once if the caller is cancelled.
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
            return
        }
        let token = UUID()
        jobs[key] = Job(token: token, task: nil, waiters: [id: cont])
        jobs[key]!.task = Task {
            guard await self.acquire(lane) else { return }
            let result = await work()
            self.release(lane)
            self.finish(key: key, token: token, result: result)
        }
    }

    private func removeWaiter(key: String, id: UUID) {
        guard let cont = jobs[key]?.waiters.removeValue(forKey: id) else { return }
        cont.resume(returning: nil)
        if jobs[key]?.waiters.isEmpty == true {
            // Nobody wants it any more: drop it if it hasn't started (a started load still finishes into the cache).
            jobs[key]?.task?.cancel()
            jobs.removeValue(forKey: key)
        }
    }

    private func finish(key: String, token: UUID, result: SendableImage?) {
        guard let job = jobs[key], job.token == token else { return }
        jobs.removeValue(forKey: key)
        for cont in job.waiters.values { cont.resume(returning: result) }
    }

    // MARK: - Slots

    /// Waits for a free slot in `lane`. Returns false if the load was cancelled while waiting.
    private func acquire(_ lane: Lane) async -> Bool {
        if Task.isCancelled { return false }
        if let free = freeSlots[lane], free > 0 {
            freeSlots[lane] = free - 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    cont.resume(returning: false)
                    return
                }
                slotQueue[lane, default: []].append((id, cont))
            }
        } onCancel: {
            Task { await self.dropQueued(lane: lane, id: id) }
        }
    }

    private func dropQueued(lane: Lane, id: UUID) {
        guard let i = slotQueue[lane]?.firstIndex(where: { $0.id == id }) else { return }
        let entry = slotQueue[lane]!.remove(at: i)
        entry.cont.resume(returning: false)
    }

    private func release(_ lane: Lane) {
        if var queue = slotQueue[lane], !queue.isEmpty {
            // Hand the slot straight to the next one waiting.
            let next = queue.removeFirst()
            slotQueue[lane] = queue
            next.cont.resume(returning: true)
        } else {
            freeSlots[lane, default: 0] += 1
        }
    }
}
