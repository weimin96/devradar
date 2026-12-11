import Darwin
import Foundation

@main private struct NetworkStorageInvariantsTests {
    @MainActor static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("devradar-storage-\(UUID())")
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        func rejected(_ block: () throws -> Void) -> Bool { do { try block(); return false } catch { return true } }
        func app(_ id: String, _ count: UInt64) -> ApplicationTraffic {
            ApplicationTraffic(id: id, name: id, bundlePath: nil, bundleIdentifier: nil, launchSourceName: nil,
                processNames: [], pids: [], downloadBytesPerSecond: 0, uploadBytesPerSecond: 0,
                downloadedBytes: count, uploadedBytes: count, projectDirectories: [], workingDirectories: [],
                connectionCount: 0, remoteEndpoints: [])
        }
        let at = Date(), stamp = Int(at.timeIntervalSince1970 / 900) * 900
        let history = root.appendingPathComponent("history.json")
        func oldBucket(_ id: String, _ stampText: String, _ value: UInt64) -> String {
            "{\"appID\":\"\(id)\",\"name\":\"\(id)\",\"hourStart\":\(stampText),\"downloadedBytes\":\(value),\"uploadedBytes\":\(value)}"
        }
        let maximum = oldBucket("a", String(stamp), .max)
        for invalid in [oldBucket("a", "1e100", 0), oldBucket("a", "0.5", 0),
                        maximum + "," + oldBucket("b", String(stamp), 1)] {
            let original = Data("{\"buckets\":[\(invalid)]}".utf8)
            try original.write(to: history)
            let store = NetworkTrafficHistoryStore(url: history)
            try require(store.loadError != nil && rejected { try store.flush() }, "invalid legacy history must be reported, not rewritten")
            try require(try Data(contentsOf: history) == original, "keep invalid input unchanged for recovery")
        }
        try Data("{\"buckets\":[\(maximum)]}".utf8).write(to: history)
        let limit = NetworkTrafficHistoryStore(url: history)
        try require(limit.loadError == nil && limit.snapshot(days: 1).totals.uploadedBytes == UInt64.max,
                    "full valid UInt64 range remains supported")
        try require(rejected { try limit.record(applications: [app("a", 1)], observedAt: at) }, "unrepresentable addition is rejected")
        try require(limit.snapshot(days: 1).totals.uploadedBytes == UInt64.max, "rejected update changes neither baseline nor bytes")
        try limit.clear()

        // One bad app cannot consume another app's baseline. Verify each bucket
        // really reached disk, with a rolled-back wall timestamp but advancing uptime.
        var tick: TimeInterval = 0
        let store = NetworkTrafficHistoryStore(url: history, uptime: { tick })
        try store.record(applications: [app("a", 1)], observedAt: at)
        try require(rejected { try store.record(applications: [app("a", 3), app("b", .max)], observedAt: at) }, "reject whole overflowing frame")
        tick = 21
        try store.record(applications: [app("a", 3)], observedAt: at.addingTimeInterval(-3600))
        try require(NetworkTrafficHistoryStore(url: history).snapshot(days: 1).totals.uploadedBytes == 3, "corrected frame retains two-byte delta")
        try require(chflags(history.path, UInt32(UF_IMMUTABLE)) == 0, "set temporary save failure")
        do {
            defer { _ = chflags(history.path, 0) }
            tick = 42
            try require(rejected { try store.record(applications: [app("a", 4)], observedAt: at) }, "write failure must be visible")
        }
        tick = 43
        try require(rejected { try store.record(applications: [app("a", 5)], observedAt: at) }, "throttled pending failure must not report success")
        tick = 63
        try store.record(applications: [app("a", 5)], observedAt: at.addingTimeInterval(-7200))
        try require(NetworkTrafficHistoryStore(url: history).snapshot(days: 1).totals.uploadedBytes == 5, "monotonic retry saves all queued deltas once")

        let retained = root.appendingPathComponent("notes")
        try Data("unrelated".utf8).write(to: retained)
        try files.removeItem(at: history)
        try files.createSymbolicLink(at: history, withDestinationURL: retained)
        let linked = NetworkTrafficHistoryStore(url: history)
        try require(linked.loadError != nil && rejected { try linked.clear() } && rejected { try linked.flush() }, "refuse symlink leaf")
        try require(files.fileExists(atPath: history.path) && (try Data(contentsOf: retained)) == Data("unrelated".utf8), "no link or target removal")

        func wait(_ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(4)
            while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            try require(condition(), "timed out waiting for clear callback")
        }
        let evidenceDirectory = root.appendingPathComponent("evidence")
        let archive = AutomaticHTTPSRecordArchive(directory: evidenceDirectory)
        let record = AutomaticHTTPSRecord(id: UUID(), applicationID: "app", applicationName: "fixture", pids: [1],
            triggeredAt: at, triggerUploadBytesPerSecond: 0, monitorStartedAt: at, monitorFinishedAt: at, status: "completed", observations: [])
        archive.append(record)
        try files.removeItem(at: history)
        try files.createDirectory(at: history, withIntermediateDirectories: false)
        let child = history.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: child)
        let monitor = NetworkTrafficMonitor(historyStore: store, evidence: AutomaticHTTPSEvidenceManager(archive: archive))
        monitor.clearTrafficHistory()
        try wait { !monitor.isClearingHistory && monitor.historyClearError != nil }
        try require(try Data(contentsOf: child) == Data("keep".utf8) && archive.records.count == 1, "never recursively clear a directory or touch evidence if history fails")
        try files.removeItem(at: child); try files.removeItem(at: history)

        // Same UI action: settle history deletion, then fail evidence, then retry.
        try store.flush()
        let file = evidenceDirectory.appendingPathComponent(record.id.uuidString + ".json")
        try require(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0, "block one temporary evidence record")
        do {
            defer { _ = chflags(file.path, 0) }
            monitor.clearTrafficHistory()
            try wait { !monitor.isClearingHistory && monitor.historyClearError?.contains("流量历史已清空") == true && monitor.history1DayTotals.uploadedBytes == 0 }
            try require(!files.fileExists(atPath: history.path) && files.fileExists(atPath: file.path) && archive.records.count == 1, "partial result must match both stores")
        }
        monitor.clearTrafficHistory()
        try wait { !monitor.isClearingHistory && archive.records.isEmpty }
        try require(monitor.historyClearError == nil && !files.fileExists(atPath: file.path), "retry completes both stores")
        print("storage invariants: exact integer boundaries, frame atomicity, monotonic retry, protected paths and actual two-store clear verified")
    }
}
