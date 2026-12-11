import Darwin
import Foundation

@main
struct TrafficProcessGenerationTests {
    static func main() {
        // PID 41 and all frames/names are synthetic. Only the kernel check at
        // the end reads an OS process, and that is exclusively this test itself.
        let pid = 41
        let startedA = TrafficProcessBirth(seconds: 100, microseconds: 1)
        let startedB = TrafficProcessBirth(seconds: 150, microseconds: 1)
        func at(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }
        var state = TrafficPIDOwnership()
        var counters: [Int: (download: UInt64, upload: UInt64)] = [:]
        var reads = 0
        var primary = NettopPrimaryLedger()
        func update(_ line: String, captured: Double, generation: TrafficProcessBirth?) {
            let row = try! primary.accept([line], interval: 2)!.rows[pid]!
            state.reconcile([row.pid], at: at(captured - 2), name: { _ in row.name }, counters: &counters) { id in
                precondition(id == pid)
                reads += 1
                return generation
            }
            if state.owners[row.pid] != nil { state.context[row.pid, default: .init()].name = row.name }
            state.account(row.pid, download: UInt64(row.downloadDelta), upload: UInt64(row.uploadDelta), counters: &counters)
        }
        update("worker.41,8,12", captured: 110, generation: startedA)
        state.context[pid]?.directory = "/fixture/project-A"
        state.context[pid]?.executable = "/fixture/A.app/Contents/MacOS/worker"
        state.context[pid]?.resolvedDirectory = true
        state.context[pid]?.resolvedExecutable = true
        state.context[pid]?.resolvedOrigin = true
        state.context[pid]?.origin = .init(command: nil, launchSourceName: "Launcher A",
            launchSourceBundlePath: nil, launchSourceBundleIdentifier: nil, inferredProjectDirectory: nil)
        let externalA = state.owners
        update("worker.41,3,2", captured: 120, generation: startedA)
        precondition(state.context[pid]?.origin?.launchSourceName == "Launcher A")
        precondition(counters[pid]!.download == 11 && counters[pid]!.upload == 14)
        // Replacement with the exact same name: discard every old lookup,
        // including negative lookups and totals. Old upload/socket evidence rejected.
        update("worker.41,20,4", captured: 155, generation: startedB)
        precondition(counters[pid]!.download == 20 && counters[pid]!.upload == 4)
        let c = state.context[pid]!
        precondition(c.directory == nil && c.origin == nil && c.executable == nil &&
            !c.resolvedOrigin && !c.resolvedDirectory && !c.resolvedExecutable)
        precondition(!TrafficPIDOwnership.agrees(pid, externalA, state.owners))
        precondition(TrafficPIDOwnership.agrees(pid, [pid: startedB], state.owners))
        precondition(!startedB.existed(at: at(150)) && startedB.existed(at: at(151)))
        update("renamed.41,9,9", captured: 165, generation: startedB)
        precondition(counters[pid]!.download == 9 && counters[pid]!.upload == 9, "an exec rename still expires old attribution")
        // Permission failure/gone, including two unknown frames, is not an
        // identity. Recovery never revives the previous incarnation's cache.
        update("renamed.41,7,7", captured: 170, generation: nil)
        update("renamed.41,2,2", captured: 172, generation: nil)
        precondition(state.context[pid] == nil && counters[pid] == nil && !TrafficPIDOwnership.agrees(pid, [:], [:]))
        update("renamed.41,1,3", captured: 174, generation: startedB)
        precondition(counters[pid]!.upload == 3)
        // A birth inside the nettop interval cannot own the whole delta.
        update("renamed.41,500,500", captured: 175, generation: .init(seconds: 174, microseconds: 2))
        precondition(counters.isEmpty && state.owners.isEmpty && reads == 8)
        update("worker.41,2,4", captured: 180, generation: startedB)
        state.invalidate(pid, counters: &counters)
        precondition(state.owners.isEmpty && state.context.isEmpty && counters.isEmpty,
            "reuse during slow ps/lsof must invalidate the partly enriched row")
        update("worker.41,2,4", captured: 190, generation: startedB)
        state.reconcile([], at: at(600), name: { _ in nil }, counters: &counters, read: { _ in fatalError("no PID scan") })
        precondition(state.context.isEmpty && counters.isEmpty && state.owners.isEmpty)

        // Same app, two named processes, but only one verified uploader: the
        // event and automatic-evidence handoff must exclude the sibling PID/endpoints.
        func process(_ id: Int) -> ProcessTraffic {
            .init(pid: id, processName: "worker", downloadBytesPerSecond: 0, uploadBytesPerSecond: 0,
                downloadedDeltaBytes: 0, uploadedDeltaBytes: 0, downloadedBytes: 0, uploadedBytes: 0,
                directory: nil, projectDirectory: nil, executablePath: "/fixture/GenerationTest.app/Contents/MacOS/worker", command: nil, launchSourceName: nil,
                launchSourceBundlePath: nil, launchSourceBundleIdentifier: nil, connectionCount: 1,
                remoteEndpoints: [.init(transport: "tcp", address: "192.0.2.\(id):443", state: nil)])
        }
        let uploader = process(pid), sibling = process(42)
        var totals: [String: (download: UInt64, upload: UInt64)] = [:]
        let app = ApplicationTrafficProjection.aggregate([uploader, sibling], cumulativeTotals: &totals)[0]
        let event = ApplicationTrafficProjection.externalUploadSnapshot(app, verifiedRates: [pid: 75],
            byPID: [pid: uploader, 42: sibling])
        precondition(event.pids == [pid] && event.remoteEndpoints == uploader.remoteEndpoints &&
            event.connectionCount == 1 && event.uploadBytesPerSecond == 75 && app.pids == [pid, 42])

        let selfPID = Int(getpid())
        let first = TrafficProcessBirth.read(selfPID)!
        precondition(first.existed(at: Date()) && TrafficProcessBirth.read(-1) == nil && TrafficProcessBirth.read(Int.max) == nil)
        let iterations = 10_000
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { precondition(TrafficProcessBirth.read(selfPID) == first) }
        let micros = Double(DispatchTime.now().uptimeNanoseconds - start) / 1000 / Double(iterations)
        print(String(format: "PID ownership: same-name reuse, exec, unknown/partial/stale, expiry, external join and post-enrichment invalidation passed; own PID %.2f µs/read (%d calls).", micros, iterations))
    }
}
