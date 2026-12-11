import Foundation

@MainActor private final class Harness {
    typealias Receipt = @MainActor @Sendable (Result<(pid_t, URL), Error>) -> Void
    var receipt: Receipt?
    var tick: (@MainActor @Sendable () -> Void)?
    var sent: [pid_t] = []
    var ended = false
    var observation = CaptureChildOperations.Observation.child(.init(seconds: 10, microseconds: 300))
    var outcome: CaptureChildOperations.StopResult = .sent
    var time = Date(timeIntervalSince1970: 1_000)

    var child: CaptureChildOperations {
        CaptureChildOperations(observe: { _ in self.ended ? .gone : self.observation }, sendInterrupt: { pid in
            precondition(self.tick != nil, "exit observation must precede a stop request")
            self.sent.append(pid)
            return self.outcome
        }, now: { self.time }, schedule: { tick in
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
        // Retaining a numeric PID and matching executable is not proof that
        // the new process is the one returned by the authorization receipt.
        for useDNS in [true, false] {
            let h = Harness()
            let log = try emptyLog(useDNS ? "dns-reuse" : "packet-reuse")
            let d = h.dns()
            let p = PacketCaptureManager(child: h.child)
            if useDNS {
                d.start()
                h.receipt!(.success((42, log)))
            } else {
                p.state = .authorizing
                p.didStartChild(42, textLog: log)
            }
            h.observation = .child(.init(seconds: 10, microseconds: 301))
            if useDNS { d.stop() } else { p.stop() }
            precondition(h.sent.isEmpty && !d.running && !p.isBusy)
        }
        let unknown = Harness()
        unknown.observation = .unknown
        let unknownLease = unknown.child.register(45)
        unknown.observation = .child(.init(seconds: 11, microseconds: 8))
        precondition(unknown.child.interrupt(unknownLease) == .unconfirmed && unknown.sent.isEmpty)
        precondition(!unknown.child.exited(unknownLease))
        unknown.ended = true
        precondition(unknown.child.exited(unknownLease))

        print("CaptureSessionControlTests: DNS delayed authorization, denial, stale generation, deadline/retry; PCAP startup timeout and owned-child exit passed.")
    }
}
