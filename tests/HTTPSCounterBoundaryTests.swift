import Foundation

@main private struct HTTPSCounterBoundaryTests {
    static func main() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let header = ",bytes_in,bytes_out,"
        let process = "fixture.42,0,0,"
        let socket = "tcp4 127.0.0.1:51000<->192.0.2.1:443"
        func row(_ input: UInt64, _ output: UInt64) -> String { "\(socket),\(input),\(output)," }
        for outgoing in [false, true] {
            var tracker = HTTPSConnectionTracker(pids: [42])
            func consume(_ line: String, at seconds: Double = 0) throws {
                _ = try tracker.consume(line: line, at: start.addingTimeInterval(seconds))
            }
            try consume(header); try consume(process); try consume(row(5, 8))
            try consume(row(9, 3), at: 1)
            precondition(tracker.observed443Connections[0].downloadedBytes == 4 && tracker.observed443Connections[0].uploadedBytes == 0)
            try consume(row(0, 0), at: 2)
            try consume(row(outgoing ? 1 : .max - 4, outgoing ? .max : 1), at: 3)
            try consume(row(0, 0), at: 4)
            let prior = tracker.observed443Connections[0]
            precondition((outgoing ? prior.uploadedBytes : prior.downloadedBytes) == .max)
            do { try consume(row(1, 1), at: 5); fatalError("overflow accepted") }
            catch HTTPSConnectionTracker.Failure.totalOverflow {}
            let after = tracker.observed443Connections[0]
            precondition(prior.uploadedBytes == after.uploadedBytes && prior.downloadedBytes == after.downloadedBytes)
            precondition(prior.latestBytesIn == after.latestBytesIn && prior.latestBytesOut == after.latestBytesOut && prior.lastObserved == after.lastObserved)
            do { try consume(header, at: 100); fatalError("poisoned reader resumed") }
            catch HTTPSConnectionTracker.Failure.totalOverflow {}
        }
        var invalid = HTTPSConnectionTracker(pids: [42])
        _ = try invalid.consume(line: process, at: start)
        do { _ = try invalid.consume(line: "\(socket),18446744073709551616,0,", at: start); fatalError("unrepresentable input accepted") }
        catch HTTPSConnectionTracker.Failure.invalidRawCount {}
        precondition(invalid.connections.isEmpty)

        // A harmless fake child writes one atomic pipe chunk and then waits;
        // exercise actual Process/Pipe, parser, terminal callback and cleanup.
        let stream = [header, process, row(0,0), row(0,.max), row(0,0), row(9,1), row(9,0)].joined(separator: "\n") + "\n"
        let hasFailed = DispatchSemaphore(value: 0)
        let reader = HTTPSConnectionReader(pids: [42], makeProcess: { _ in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = ["-c", #"printf '%s' "$1"; read -r ignored"#, "fixture", stream]
            return task
        })
        reader.onUpdate = { _ in fatalError("overflowing input chunk emitted a snapshot") }
        reader.onError = { reason in
            precondition(reason.contains("超出范围"))
            hasFailed.signal()
        }
        reader.start()
        precondition(hasFailed.wait(timeout: .now() + 5) == .success)
        reader.stop()
        precondition(hasFailed.wait(timeout: .now() + 0.2) == .timedOut, "terminal failure emitted twice")
        print("HTTPSCounterBoundaryTests: reset/rebaseline, 2-direction atomic overflow, bad raw field, terminal fake reader callback passed.")
    }
}
