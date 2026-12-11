import Foundation

@main private struct NettopHistoryPipelineTests {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("devradar-pipeline-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let q = floor(Date().timeIntervalSince1970 / 900) * 900
        let captured = Date(timeIntervalSince1970: q - 3600 + 899)
        var stream = NettopFrameStream()
        let streamID = stream.start()
        let baseline = stream.receive(Data("fixture.42,900,900\n".utf8), at: captured.addingTimeInterval(-2), uptime: 8, stream: streamID)!
        let head = stream.receive(Data("fixture.42,20".utf8), at: captured.addingTimeInterval(-0.01), uptime: 9.99, stream: streamID)!
        precondition(head.prior == nil && stream.flush(stream: streamID, ticket: baseline.ticket) == nil,
            "drop first cumulative sample and reject its late timer")
        let tail = stream.receive(Data(",14\r\n".utf8), at: captured, uptime: 10, stream: streamID)!
        precondition(stream.flush(stream: streamID, ticket: head.ticket) == nil)
        // These calls execute back to back, as when work queued behind a slow
        // lookup drains. The two actual receive times are two seconds apart.
        let next = stream.receive(Data("fixture.42,30,16\n".utf8), at: captured.addingTimeInterval(2), uptime: 12, stream: streamID)!
        let first = next.prior!
        let second = stream.flush(stream: streamID, ticket: next.ticket)!
        precondition(first.observedAt == captured && first.lines == ["fixture.42,20,14"])
        precondition(second.observedAt == captured.addingTimeInterval(2) && second.lines == ["fixture.42,30,16"])
        precondition(!first.isAfterClear(11) && second.isAfterClear(11), "a queued pre-clear frame cannot resurrect old counters")
        var primary = NettopPrimaryLedger()
        let row = try primary.accept(first.lines, interval: 2)!.rows[42]!
        precondition(row.pid == 42 && row.download == 10 && row.upload == 7)
        stream.stop()
        let nextID = stream.start()
        precondition(stream.receive(Data("old.99,500,500\n".utf8), at: Date(), uptime: 13, stream: streamID) == nil)
        precondition(stream.flush(stream: streamID, ticket: tail.ticket) == nil)
        let newBase = stream.receive(Data("new.1,1000,1000\n".utf8), at: Date(), uptime: 13, stream: nextID)!
        precondition(stream.flush(stream: nextID, ticket: newBase.ticket) == nil, "new child needs its own baseline")

        func pid(_ id: Int, name: String, bytes: Int, bundleID: String?) -> ProcessTraffic {
            ProcessTraffic(pid: id, processName: name, downloadBytesPerSecond: bytes, uploadBytesPerSecond: bytes,
                downloadedDeltaBytes: UInt64(bytes), uploadedDeltaBytes: UInt64(bytes),
                downloadedBytes: UInt64(bytes), uploadedBytes: UInt64(bytes), directory: nil,
                projectDirectory: nil, executablePath: "/devradar-fixture/bin/tool", command: nil,
                launchSourceName: "Fixture", launchSourceBundlePath: "/devradar-fixture/Editor.app",
                launchSourceBundleIdentifier: bundleID, connectionCount: 0, remoteEndpoints: [])
        }
        let a = pid(42, name: "Tool", bytes: Int(row.uploadDelta), bundleID: nil)
        let b = pid(43, name: "TOOL", bytes: 3, bundleID: "fixture.editor")
        var counters: [String: (download: UInt64, upload: UInt64)] = [:]
        var reversed: [String: (download: UInt64, upload: UInt64)] = [:]
        let both = ApplicationTrafficProjection.aggregate([a, b], cumulativeTotals: &counters)
        precondition(both == ApplicationTrafficProjection.aggregate([b, a], cumulativeTotals: &reversed))
        precondition(both.count == 1 && both[0].pids == [42, 43] && both[0].uploadedBytes == 17 && both[0].bundleIdentifier == "fixture.editor")
        // Production discards a frame on the sampler queue using this exact
        // receipt-time gate. Drive the real delayed flush AFTER clearing disk.
        var delayed = NettopFrameStream()
        let delayedID = delayed.start()
        let initial = delayed.receive(Data("base.1,99,99\n".utf8), at: captured, uptime: 8, stream: delayedID)!
        _ = delayed.flush(stream: delayedID, ticket: initial.ticket)
        let pending = delayed.receive(Data("fixture.42,20,14\n".utf8), at: captured, uptime: 10, stream: delayedID)!
        let clearedURL = directory.appendingPathComponent("cleared.json")
        let cleared = NetworkTrafficHistoryStore(url: clearedURL)
        try cleared.record(applications: both, observedAt: first.observedAt)
        try cleared.clear()
        let resetUptime: TimeInterval = 11
        let late = delayed.flush(stream: delayedID, ticket: pending.ticket)!
        if late.isAfterClear(resetUptime) { try cleared.record(applications: both, observedAt: late.observedAt) }
        try cleared.flush()
        precondition(NetworkTrafficHistoryStore(url: clearedURL).snapshot(days: 1).applications.isEmpty)
        let post = delayed.receive(Data("fixture.42,30,16\n".utf8), at: second.observedAt, uptime: 12, stream: delayedID)!
        let live = delayed.flush(stream: delayedID, ticket: post.ticket)!
        precondition(live.isAfterClear(resetUptime))
        try cleared.record(applications: both, observedAt: live.observedAt)
        try cleared.flush()
        precondition(NetworkTrafficHistoryStore(url: clearedURL).snapshot(days: 1).totals.uploadedBytes == 17)
        let url = directory.appendingPathComponent("history.json")
        let store = NetworkTrafficHistoryStore(url: url)
        try store.record(applications: both, observedAt: first.observedAt)
        let later = ApplicationTrafficProjection.aggregate([a], cumulativeTotals: &counters)
        try store.record(applications: later, observedAt: second.observedAt)
        try store.flush()
        let payload = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let buckets = payload["buckets"] as! [[String: Any]]
        precondition(Set(buckets.map { $0["hourStart"] as! Double }) == [q - 3600, q - 2700],
            "crossing 15 minutes is determined by observation, never time of save")
        // Test pre-existing on-disk format and arbitrary array order. This
        // legacy bucket also has identical counts and title for a second ID.
        var tie = buckets.max { ($0["hourStart"] as! Double) < ($1["hourStart"] as! Double) }!
        tie["appID"] = "z-fixture"; tie["uploadedBytes"] = 31; tie["downloadedBytes"] = 31
        var ancient = tie; ancient["appID"] = "legacy"; ancient["hourStart"] = q - 2 * 86400
        let timestamp = Date(timeIntervalSince1970: q)
        for items in [buckets + [tie, ancient], [ancient, tie] + Array(buckets.reversed())] {
            try JSONSerialization.data(withJSONObject: ["buckets": items]).write(to: url)
            let loaded = NetworkTrafficHistoryStore(url: url); precondition(loaded.loadError == nil)
            let short = loaded.snapshot(days: 1, asOf: timestamp)
            let long = loaded.snapshot(days: 3, asOf: timestamp)
            precondition(short.applications.map(\.id) == [both[0].id, "z-fixture"])
            precondition(short.applications[0].name == later[0].name && short.applications[0].bundleIdentifier == nil)
            precondition(short.totals.uploadedBytes == 62 && long.totals.uploadedBytes == 93)
            let early = loaded.snapshot(days: 1, asOf: first.observedAt)
            precondition(early.applications.count == 1 && early.applications[0].bundleIdentifier == "fixture.editor")
        }
        try runReader(directory: directory)
        print("nettop: split rows, capture-time buckets, unique apps, legacy projection order, stale frames/restart and fixture child verified")
    }

    // Real Foundation.Process and Pipe. This factory never runs nettop or lsof.
    static func runReader(directory: URL) throws {
        let marker = directory.appendingPathComponent("fixture-starts")
        let signalled = DispatchSemaphore(value: 0)
        var reader: NettopTrafficReader? = NettopTrafficReader(interval: 2, makeProcess: {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = ["-c", "echo start >> \"$1\"; printf 'test.17,100,90\\n'; sleep 0.30; printf 'test.17,2,4\\n'; sleep 0.30", "fixture", marker.path]
            return task
        })
        reader!.onFrame = { frame in
            precondition(frame.lines == ["test.17,2,4"])
            signalled.signal()
        }
        reader!.start()
        precondition(signalled.wait(timeout: .now() + 5) == .success)
        Thread.sleep(forTimeInterval: 0.4) // fixture ended, one restart pending
        reader!.stop()
        Thread.sleep(forTimeInterval: 1.2)
        let starts = try String(contentsOf: marker, encoding: .utf8).split(separator: "\n")
        precondition(starts.count == 1, "an already scheduled retry must not respawn after stop")
        reader = nil

        // The monitor drops its reader immediately after stop. Even if the
        // owner queue is currently occupied, the child must still terminate.
        let queue = DispatchQueue(label: "devradar.test.reader-stop")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["8"]
        var transient: NettopTrafficReader? = NettopTrafficReader(interval: 2, queue: queue, makeProcess: { child })
        transient!.start(); queue.sync {}
        precondition(child.isRunning)
        defer { if child.isRunning { child.terminate() } }
        queue.suspend()
        transient!.stop(); transient = nil
        queue.resume(); queue.sync {}
        let timeout = Date().addingTimeInterval(2)
        while child.isRunning && Date() < timeout { Thread.sleep(forTimeInterval: 0.02) }
        precondition(!child.isRunning, "stop must outlive immediate release of the reader")
    }
}
