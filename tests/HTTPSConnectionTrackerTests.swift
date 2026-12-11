import Foundation

@main
struct HTTPSConnectionTrackerTests {
    static func main() throws {
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            guard value() else { fputs("FAILED: \(message)\n", stderr); exit(1) }
        }
        let first = Date(timeIntervalSince1970: 1_760_000_000)
        var tracker = HTTPSConnectionTracker(pids: [871])
        let header = ",bytes_in,bytes_out,"
        let recognized = try tracker.consume(line: header, at: first)
        check(recognized, "header recognized")
        _ = try tracker.consume(line: "WeType.871,2027630,5063361,", at: first)
        _ = try tracker.consume(
            line: "tcp4 192.168.1.104:49278<->120.233.18.62:443,1042655,2730873,",
            at: first
        )
        _ = try tracker.consume(
            line: "tcp4 192.168.1.104:49253<->120.233.18.62:443,984975,2332488,",
            at: first
        )
        check(tracker.observed443Connections.count == 2, "two independent HTTPS candidates")
        check(tracker.observed443Connections.allSatisfy { $0.uploadedBytes == 0 }, "initial cumulative totals are baseline only")
        let export = try! HTTPSConnectionReport.encode(
            applicationName: "WeType", connections: tracker.observed443Connections,
            now: first
        )
        let report = String(decoding: export, as: UTF8.self)
        check(report.contains("120.233.18.62:443") && report.contains("not decrypted"),
              "metadata-only report includes address and decryption caveat")
        check(!report.contains("requestBody") && !report.contains("headers"),
              "report excludes HTTPS application content")
        _ = try tracker.consume(line: header, at: first.addingTimeInterval(2))
        _ = try tracker.consume(line: "WeType.871,2029010,5066829,", at: first.addingTimeInterval(2))
        _ = try tracker.consume(
            line: "tcp4 192.168.1.104:49278<->120.233.18.62:443,1043147,2732511,",
            at: first.addingTimeInterval(2)
        )
        _ = try tracker.consume(
            line: "tcp4 192.168.1.104:49253<->120.233.18.62:443,985863,2334318,",
            at: first.addingTimeInterval(2)
        )
        check(tracker.observed443Connections.map(\.uploadedBytes).reduce(0, +) == 3468, "actual socket byte counter delta")
        check(tracker.observed443Connections.map(\.uploadedBytes).sorted() == [1638, 1830],
              "per-flow outgoing-byte accounting")
        _ = try tracker.consume(line: header, at: first.addingTimeInterval(4))
        _ = try tracker.consume(line: "OtherApp.9999,99,99,", at: first.addingTimeInterval(4))
        _ = try tracker.consume(
            line: "tcp4 192.168.1.104:50000<->203.0.113.99:443,3000,9999,",
            at: first.addingTimeInterval(4)
        )
        check(tracker.observed443Connections.count == 2, "other process is not attributed")
        _ = try tracker.consume(line: header, at: first.addingTimeInterval(6))
        _ = try tracker.consume(line: "WeType.871,100,200,", at: first.addingTimeInterval(6))
        _ = try tracker.consume(
            line: "udp4 192.168.1.104:32000<->2001:db8::1:443,0,500,",
            at: first.addingTimeInterval(6)
        )
        check(tracker.observed443Connections.count == 3, "QUIC/UDP 443 included")
        check(tracker.observed443Connections.contains(where: { $0.protocolLabel.contains("QUIC") }),
              "UDP QUIC candidate classified cautiously")
        _ = try tracker.consume(line: header, at: first.addingTimeInterval(36))
        check(tracker.observed443Connections.count == 1, "stale socket entries aged out")
        var ipv6 = HTTPSConnectionTracker(pids: [42])
        _ = try ipv6.consume(line: header, at: first)
        _ = try ipv6.consume(line: "application.42,100,200,", at: first)
        _ = try ipv6.consume(line: "tcp6 2001:db8::1.51000<->2001:db8::2.443,100,200,", at: first)
        _ = try ipv6.consume(line: "udp6 2001:db8::1.51001<->2001:db8::3.443,100,200,", at: first)
        check(ipv6.observed443Connections.count == 2, "系统实际 IPv6 点分端口格式须识别 TCP/UDP 443")
        print("HTTPSConnectionTrackerTests: all tests passed")
    }
}
