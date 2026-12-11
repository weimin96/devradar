import Darwin
import Foundation

/// nettop, ps and lsof publish numeric PIDs at different times. A PID alone
/// (even with the same display name) is never an ownership token.
nonisolated struct TrafficProcessBirth: Hashable, Sendable {
    let seconds: UInt64
    let microseconds: UInt64

    static func read(_ pid: Int) -> Self? {
        guard let key = Int32(exactly: pid), key > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(key, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(key), info.pbi_start_tvsec > 0,
              info.pbi_start_tvusec < 1_000_000 else { return nil }
        return Self(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    func existed(at time: Date) -> Bool {
        Double(seconds) + Double(microseconds) / 1_000_000 <= time.timeIntervalSince1970
    }
}

nonisolated struct TrafficProcessOrigins {
    let command: String?
    let launchSourceName: String?
    let launchSourceBundlePath: String?
    let launchSourceBundleIdentifier: String?
    let inferredProjectDirectory: String?
}

/// All cached attributes (including failed lookups) belong to one incarnation.
/// Counters are separate only because clearing history must preserve live metadata.
nonisolated struct TrafficProcessContext {
    var name: String?
    var lastActive: Date?
    var directory: String?
    var executable: String?
    var origin: TrafficProcessOrigins?
    var resolvedDirectory = false
    var resolvedExecutable = false
    var resolvedOrigin = false
}

nonisolated struct TrafficPIDOwnership {
    private(set) var owners: [Int: TrafficProcessBirth] = [:]
    var context: [Int: TrafficProcessContext] = [:]
    // Change primary ownership and evict the corresponding counter together.
    mutating func reconcile(_ pids: Set<Int>, at time: Date, name: (Int) -> String?,
                            counters: inout [Int: (download: UInt64, upload: UInt64)],
                            read: (Int) -> TrafficProcessBirth?) {
        let current = Self.identities(pids, at: time, read: read)
        // exec can change image/name without changing the start time. Keep the
        // existing name-change invalidation too (for counters and metadata).
        let reusable = Set(current.keys.filter { pid in
            guard Self.agrees(pid, current, owners) else { return false }
            if let old = context[pid]?.name, let new = name(pid), old != new { return false }
            return true
        })
        context = context.filter { reusable.contains($0.key) }
        counters = counters.filter { reusable.contains($0.key) }
        owners = current
    }

    func account(_ pid: Int, download: UInt64, upload: UInt64,
                 counters: inout [Int: (download: UInt64, upload: UInt64)]) {
        guard owners[pid] != nil else { return }
        let previous = counters[pid] ?? (0, 0)
        counters[pid] = (previous.download + download, previous.upload + upload)
    }

    static func identities(_ pids: Set<Int>, at time: Date,
                           read: (Int) -> TrafficProcessBirth?) -> [Int: TrafficProcessBirth] {
        var values: [Int: TrafficProcessBirth] = [:]
        for pid in pids {
            if let birth = read(pid), birth.existed(at: time) { values[pid] = birth }
        }
        return values
    }

    static func agrees(_ pid: Int, _ first: [Int: TrafficProcessBirth], _ other: [Int: TrafficProcessBirth]) -> Bool {
        guard let owner = first[pid] else { return false }
        return other[pid] == owner
    }

    mutating func invalidate(_ pid: Int, counters: inout [Int: (download: UInt64, upload: UInt64)]) {
        owners.removeValue(forKey: pid)
        context.removeValue(forKey: pid)
        counters.removeValue(forKey: pid)
    }
}
