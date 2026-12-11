import Foundation

/// A HEAD request identifies one loopback endpoint, not a specific process sharing it.
struct PortWebProbeState {
    struct Batch {
        let id: UInt64
        let ports: [Int]
    }

    private struct Owner: Equatable {
        let row: String
        let process: ProcessIdentity?
        let name: String
        let command: String?

        init(_ listener: PortInfo) {
            row = listener.id
            process = listener.processIdentity
            name = listener.processName
            command = listener.command
        }
    }

    private struct Entry {
        let owner: Owner
        var lastAttempt: TimeInterval?
        var inFlight: UInt64?
        var responsive = false
    }

    private var entries: [Int: Entry] = [:]
    private var sequence: UInt64 = 0

    var responsivePorts: Set<Int> {
        Set(entries.compactMap { $0.value.responsive ? $0.key : nil })
    }

    /// Only dispatched endpoints consume their 30-second interval. Use monotonic time.
    mutating func plan(_ listeners: [PortInfo], now: TimeInterval) -> Batch? {
        let groups = Dictionary(grouping: listeners, by: \.port)
        entries = entries.filter { groups[$0.key] != nil }
        var due: [Int] = []
        for (port, rows) in groups {
            guard (1...65535).contains(port), let representative = rows.first(where: { $0.isDevelopmentService && $0.allowsLoopbackProbe }) else {
                entries.removeValue(forKey: port)
                continue
            }
            let owner = Owner(representative)
            guard rows.allSatisfy({ Owner($0) == owner }) else {
                entries.removeValue(forKey: port)
                continue
            }
            if entries[port]?.owner != owner { entries[port] = Entry(owner: owner) }
            if let last = entries[port]?.lastAttempt, now - last < 30 { continue }
            due.append(port)
        }

        // Never-attempted entries first; deterministic tie-break when many become due together.
        let selected = due.sorted { lhs, rhs in
            let l = entries[lhs]?.lastAttempt ?? -.infinity
            let r = entries[rhs]?.lastAttempt ?? -.infinity
            return l == r ? lhs < rhs : l < r
        }.prefix(48)
        guard !selected.isEmpty else { return nil }
        sequence &+= 1
        for port in selected {
            entries[port]?.lastAttempt = now
            entries[port]?.inFlight = sequence
        }
        return Batch(id: sequence, ports: Array(selected))
    }

    mutating func apply(_ responsive: Set<Int>, to batch: Batch) {
        for port in batch.ports where entries[port]?.inFlight == batch.id {
            entries[port]?.responsive = responsive.contains(port)
            entries[port]?.inFlight = nil
        }
    }
}
