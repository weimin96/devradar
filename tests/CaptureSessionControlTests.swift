import Foundation

@MainActor private final class Harness {
    typealias Receipt = @MainActor @Sendable (Result<(pid_t, URL), Error>) -> Void
    var receipt: Receipt?
    var tick: (@MainActor @Sendable () -> Void)?
    var sent: [pid_t] = []
    var ended = false
    var outcome: CaptureChildOperations.StopResult = .sent
    var time = Date(timeIntervalSince1970: 1_000)

    var child: CaptureChildOperations {
        CaptureChildOperations(interrupt: { pid in
            precondition(self.tick != nil, "exit observation must precede a stop request")
            self.sent.append(pid)
            return self.outcome
        }, exited: { _ in self.ended }, now: { self.time }, schedule: { tick in
            self.tick = tick
            return Timer(timeInterval: 1, repeats: false) { _ in }
        })
    }

    func dns() -> DNSCaptureManager {
        DNSCaptureManager(operations: .init(authorize: { _, done in self.receipt = done }, child: child))
    }
}

@main struct CaptureSessionControlTests {
    @MainActor static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func emptyLog(_ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data().write(to: url)
            return url
        }
        let dns = Harness()
        let manager = dns.dns()
        manager.start()
        let first = dns.receipt!
        manager.stop()
        manager.stop()
        precondition(manager.running && manager.waitingForStop && dns.sent.isEmpty)
        first(.success((120, try emptyLog("dns-one"))))
        precondition(dns.sent == [120] && manager.state == .stopping)
        manager.stop()
        dns.tick!()
        precondition(dns.sent == [120] && manager.running)
        dns.ended = true
        dns.tick!()
        precondition(manager.state == .completed && !manager.running)
        let oldTick = dns.tick!
        manager.clear()
        dns.ended = false
        manager.start()
        first(.failure(NSError(domain: "old", code: 1)))
        oldTick()
        precondition(manager.state == .authorizing)
        manager.stop()
        dns.receipt!(.failure(NSError(domain: "denied", code: 2)))
        precondition(manager.state == .failed && !manager.running && dns.sent == [120])
        manager.start()
        dns.receipt!(.success((121, try emptyLog("dns-two"))))
        precondition(manager.state == .capturing)
        dns.time.addTimeInterval(299)
        dns.tick!()
        precondition(manager.state == .capturing)
        dns.outcome = .unconfirmed
        dns.time.addTimeInterval(1)
        dns.tick!()
        precondition(manager.running && !manager.waitingForStop && dns.sent == [120, 121])
        dns.outcome = .sent
        manager.stop()
        precondition(manager.waitingForStop && dns.sent == [120, 121, 121])
        dns.ended = true
        dns.tick!()
        precondition(!manager.running)
        manager.clear()

        let pcap = Harness()
        let capture = PacketCaptureManager(child: pcap.child)
        capture.state = .authorizing
        capture.didStartChild(210, textLog: try emptyLog("packet-one"))
        pcap.time.addTimeInterval(12)
        pcap.tick!()
        precondition(capture.state == .starting && pcap.sent.isEmpty)
        pcap.time.addTimeInterval(1)
        pcap.tick!()
        precondition(capture.state == .stopping && capture.isBusy && !capture.canCloseSession)
        capture.clear()
        capture.stop()
        pcap.tick!()
        precondition(capture.state == .stopping && pcap.sent == [210])
        pcap.ended = true
        pcap.tick!()
        precondition(capture.state == .failed && capture.canCloseSession && !capture.isBusy)
        precondition(capture.lastError?.contains("12 秒") == true)
        capture.clear()
        print("CaptureSessionControlTests: DNS delayed authorization, denial, stale generation, deadline/retry; PCAP startup timeout and owned-child exit passed.")
    }
}
