import Foundation

nonisolated struct ConnectionSnapshot {
    let count: Int
    let endpoints: [RemoteEndpoint]
}

/// Lease changes and the last published socket observation have a single lock.
/// Never hold it while running lsof or invoking UI code.
nonisolated final class ConnectionInspectionOwner: @unchecked Sendable {
    struct Sample {
        fileprivate let epoch: UUID
        let capturedAt: Date
        let byPID: [Int: ConnectionSnapshot]
    }
    typealias Reading = (snapshots: [Int: ConnectionSnapshot], processNames: [Int: String])

    private let lock = NSLock()
    private var leases = Set<UUID>()
    private var session: UUID?
    private var epoch = UUID()
    private var cached: Sample?
    @MainActor var didInvalidate: (() -> Void)?

    @MainActor func beginSession(_ id: UUID?) {
        lock.withLock {
            session = id
            invalidateLocked()
        }
        didInvalidate?()
    }

    @MainActor func acquire(_ id: UUID) {
        _ = lock.withLock { leases.insert(id) }
    }

    @MainActor func release(_ id: UUID) {
        let closed = lock.withLock {
            guard leases.remove(id) != nil, leases.isEmpty else { return false }
            invalidateLocked()
            return true
        }
        if closed { didInvalidate?() }
    }

    /// Only the existing nettop reader calls this; no timer or new sampler.
    func frame(session id: UUID, number: Int, at: Date, read: () -> Reading)
        -> (sample: Sample?, discovered: [Int: String]) {
        let state: (UUID, Sample?)? = lock.withLock {
            guard session == id, !leases.isEmpty else { return nil }
            return (epoch, cached)
        }
        guard let (ticket, previous) = state else { return (nil, [:]) }
        guard number == 1 || number.isMultiple(of: 3) else { return (previous, [:]) }
        let reading = read()
        return lock.withLock {
            guard epoch == ticket else { return (nil, [:]) }
            let sample = Sample(epoch: ticket, capturedAt: at, byPID: reading.snapshots)
            cached = sample
            return (sample, reading.processNames)
        }
    }

    /// Check again when the already-queued frame reaches the main thread:
    /// last-close and even close/reopen must not resurrect stale endpoints.
    @MainActor func accepted(_ sample: Sample?) -> Sample? {
        guard let sample else { return nil }
        return lock.withLock { epoch == sample.epoch ? sample : nil }
    }

    private func invalidateLocked() {
        epoch = UUID()
        cached = nil
    }
}
