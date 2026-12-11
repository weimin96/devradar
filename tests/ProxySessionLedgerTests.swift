import Foundation

@main
enum ProxySessionLedgerTests {
    static func main() throws {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let wire = bytes.split(separator: 10).map { Data($0) }
        precondition(wire.count == 9)
        let framer = ProxyEventLineBuffer()
        var fragmented: [Data] = []
        for byte in bytes { fragmented += framer.consume(Data([byte])) }
        precondition(fragmented == wire)
        let limit = ProxyEventLineBuffer(maxBytes: 8)
        precondition(limit.consume(Data("12345678".utf8)).isEmpty)
        precondition(limit.consume(Data("9bad\nok\n".utf8)) == [Data(), Data("ok".utf8)])

        var all = ProxySessionLedger(retainedLimit: 3)
        precondition(all.consume(wire[0]) == .ready("127.0.0.1:41414"))
        for frame in wire[1...4] { precondition(all.consume(frame) == .applied) }
        precondition(all.events.count == 3 && all.requestCount == 2)
        // The first start is evicted; its completion must not invent another request.
        precondition(all.consume(wire[5]) == .applied && all.requestCount == 2 && all.uploadedBytes == 9)
        let chosen = all.events.last!.id
        precondition(all.consume(wire[5]) == .stale && all.events.last!.id == chosen)
        precondition(all.consume(wire[1]) == .stale && all.events.last!.type == "request")
        for frame in wire[6...] { _ = all.consume(frame) }
        precondition(all.requestCount == 3 && all.uploadedBytes == 17 && all.events.count == 3)
        precondition(!all.hasGap && all.events.last?.type == "started")
        all.finish()
        precondition(all.events.last?.endedWithoutResult == true && all.events.last?.type == "started" && all.consume(wire[5]) == .stale)
        var reordered = ProxySessionLedger()
        _ = reordered.consume(wire[0])
        _ = reordered.consume(wire[6])
        precondition(reordered.hasGap && reordered.requestCount == 2 && reordered.uploadedBytes == 12)
        precondition(reordered.consume(wire[2]) == .stale && reordered.events.count == 1 &&
                     reordered.events[0].type == "error")

        var invalid = ProxySessionLedger()
        precondition(invalid.consume(Data(#"{"type":"ready","host":"127.0.0.1:42"}"#.utf8)) == .invalid)
        precondition(invalid.consume(wire[2]) == .invalid)
        _ = invalid.consume(wire[0]); _ = invalid.consume(wire[1]); _ = invalid.consume(wire[5])
        let selected = invalid.events[0].id
        let bad = Data(#"{"sequence":77,"type":"request","requestId":"1","requestsStarted":0,"totalUploadBytes":1}"#.utf8)
        precondition(invalid.consume(bad) == .invalid && invalid.uploadedBytes == 9 && invalid.requestCount == 2)
        precondition(invalid.events[0].id == selected && invalid.events[0].type == "request")
        print("Helper NDJSON contract: real Go encoder → fragmented Swift reader; bounded history, stale frames, gaps, failures and totals verified")
    }
}
