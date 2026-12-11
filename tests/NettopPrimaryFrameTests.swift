import Foundation

@main struct NettopPrimaryFrameTests {
    typealias Ledger = NettopPrimaryLedger

    static func main() throws {
        try boundaries()
        try permutations()
        try stream()
        damagedFramesDoNotRearmRetries()
        print("primary nettop: bounds, frame/lifetime atomicity, 256 permutation scenarios, child stream rejection/recovery verified")
    }

    static func check(_ condition: Bool, _ why: String = "", line: UInt = #line) {
        precondition(condition, why, line: line)
    }
    static func expect(_ fault: Ledger.Fault, _ ledger: inout Ledger, _ lines: [String], _ interval: Int = 2) {
        let down = ledger.acceptedDownload, up = ledger.acceptedUpload
        do { _ = try ledger.accept(lines, interval: interval); fatalError("expected \(fault)") }
        catch let actual as Ledger.Fault { check(actual == fault, "got \(actual), expected \(fault)") }
        catch { fatalError("wrong error: \(error)") }
        check(down == ledger.acceptedDownload && up == ledger.acceptedUpload, "malformed suffix cannot commit a valid prefix")
    }

    static func boundaries() throws {
        var ledger = Ledger()
        let header = ",bytes_in,bytes_out,"
        check(try ledger.accept(["banner", "tcp4 10<->20,99,99", "kernel_task.0,1,1"], interval: 2) == nil)
        check(try ledger.accept([header], interval: 2)?.rows.isEmpty == true)
        expect(.interval, &ledger, [header], 0)
        expect(.layout, &ledger, ["a.1,9,12", ",bytes_out,bytes_in,"])
        for bad in ["-1", "1.5", "8 KB", "", "18446744073709551616"] {
            expect(.counter(7), &ledger, ["ok.4,4,8", "foo.7,\(bad),8,"])
            expect(.counter(7), &ledger, ["ok.4,4,8", "foo.7,8,\(bad),"])
        }
        expect(.counter(1), &ledger, ["foo.1,3"])
        expect(.pid, &ledger, ["foo.2147483648,33,33"])
        expect(.pid, &ledger, ["foo.184467440737095516160,1,1"])
        expect(.conflictingNames(8), &ledger, ["foo.8,3,1","bar.8,5,1"])
        let maxID = try ledger.accept(["com.fixture.a.2147483647,0,0"], interval: 2)!
        check(maxID.rows[Int(Int32.max)]?.name == "com.fixture.a")
        let max = UInt64.max
        expect(.range, &ledger, ["foo.1,\(max),0"], 1)
        for name in ["foo.1", "foo.2"] {
            // Individually legal rates but either PID or global frame sum does not fit Int.
            expect(.range, &ledger, ["foo.1,\(Int.max),0", "\(name),1,4"], 1)
        }
        // Duplicate PID counts retain existing sum-of-per-row-rounded-rates semantics.
        let merged = try ledger.accept(["foo.1,3,3", "foo.1,3,3"], interval: 2)!
        check(merged.rows[1]?.downloadDelta == 6 && merged.totalDownload == 2 && merged.totalUpload == 2)

        var edge = Ledger()
        let exact = try edge.accept(["x.1,\(max),0", "y.2,0,\(max)"], interval: 2)!
        check(edge.acceptedUpload == max && edge.acceptedDownload == max)
        check(exact.totalDownload == Int.max && exact.totalUpload == Int.max)
        expect(.lifetime, &edge, ["zero.6,0,0","z.1,0,1"], 2)
        check(try edge.accept(["ok.17,0,0"], interval: 1)?.rows.count == 1)

        var directional = Ledger()
        _ = try directional.accept(["full.7,0,\(max)"], interval: 3)
        expect(.lifetime, &directional, ["good.4,192,0", "bad.1,7,1"], 2)
        check(directional.acceptedDownload == 0 && directional.acceptedUpload == max)
        check(try directional.accept(["recovered.4,10,0"], interval: 2)?.totalDownload == 5)
    }

    struct RNG {
        var seed: UInt64 = 13
        mutating func next(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 32) % UInt64(limit))
        }
    }
    static func permutations() throws {
        var r = RNG()
        for _ in 0..<256 {
            let interval = r.next(12) + 1
            var input: [String] = [], down = 0, up = 0, bytesIn: UInt64 = 0, bytesOut: UInt64 = 0
            for _ in 0..<(1 + r.next(18)) {
                let id = r.next(6) + 1, d = r.next(200_000), u = r.next(200_000)
                input.append("test.\(id),\(d),\(u),")
                down += d / interval; up += u / interval
                bytesIn += UInt64(d); bytesOut += UInt64(u)
            }
            var a = Ledger(), b = Ledger()
            let expected = try a.accept(input, interval: interval)!
            check(expected.totalDownload == down && expected.totalUpload == up)
            check(a.acceptedDownload == bytesIn && a.acceptedUpload == bytesOut)
            for i in input.indices.reversed() { input.swapAt(i, r.next(i + 1)) }
            let permuted = try b.accept(input, interval: interval)!
            check(expected == permuted && a.acceptedUpload == b.acceptedUpload && a.acceptedDownload == b.acceptedDownload)
            input.insert("defective.12,?,0", at: r.next(input.count + 1))
            expect(.counter(12), &b, input, interval)
        }
    }

    /// A real reader consuming a fixture child pushes rows through the same ledger
    /// as handleFrame. No system sampler, socket inspection or live traffic.
    static func stream() throws {
        let complete = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "devradar.primary.fixture")
        var observed: [String] = [], ledger = Ledger()
        let reader = NettopTrafficReader(interval: 2, queue: queue, restartBudget: .init(delays: [])) {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.arguments = ["-c", "printf 'base.1,20,0\\n'; sleep 0.35; printf 'good.1,4,8\\n'; sleep 0.35; printf 'good.1,2,8\\nbad.2,?,33\\n'; sleep 0.35; printf 'good.1,6,4\\n'; sleep 0.35"]
            return child
        }
        reader.onFrame = { frame in
            do {
                guard let accepted = try ledger.accept(frame.lines, interval: 2) else { return }
                observed.append("ok:\(accepted.totalDownload)")
            } catch { observed.append("reject") }
            if observed.count == 3 { complete.signal() }
        }
        reader.start()
        let ready = complete.wait(timeout: .now() + 8)
        reader.stop()
        queue.sync {
            check(ready == .success)
            check(observed == ["ok:2", "reject", "ok:3"] && ledger.acceptedDownload == 10 && ledger.acceptedUpload == 12)
        }
    }
    static func damagedFramesDoNotRearmRetries() {
        let queue = DispatchQueue(label: "devradar.primary.retry-fixture")
        let terminal = DispatchSemaphore(value: 0)
        var starts = 0
        let reader = NettopTrafficReader(interval: 2, queue: queue, restartBudget: .init(delays: [0.02])) {
            starts += 1
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Each sample includes one good row; treating "any good row" as
            // recovery would rearm this child's only retry.
            child.arguments = ["-c", starts == 2 ? "for i in 1 2 3 4; do printf 'a.11,1,1\\nb.12,?,2\\n'; sleep 0.25; done; exit 7" : "exit 7"]
            return child
        }
        reader.onFailure = { if $0.contains("已停止自动重试") { terminal.signal() } }
        reader.start()
        let finished = terminal.wait(timeout: .now() + 8)
        reader.stop()
        queue.sync { check(finished == .success && starts == 2) }
    }

}
