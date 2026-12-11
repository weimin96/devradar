import Foundation

// Only in-memory IO; work is explicitly stepped on the test thread. There
// are no system settings, credentials, sockets, processes or real journals.
nonisolated private final class FakeSystem: @unchecked Sendable {
    private final class FakeLease: ProxyJournalLease {}
    static let original = NetworkProxyEntry(enabled: true, server: "fixture.invalid", port: 777, authenticated: false)
    static let owned = NetworkProxyEntry(enabled: true, server: "127.0.0.1", port: 9000, authenticated: false)
    static let foreign = NetworkProxyEntry(enabled: true, server: "other.invalid", port: 888, authenticated: false)
    var service = "fixture"
    var serviceReads = 0
    var http = original
    var https = original
    var journal: NetworkProxyBackup?
    var pending: [@Sendable () -> Void] = []
    var applyCount = 0
    var restoreCount = 0
    var failAfterHTTP = false
    var failAfterJournal = false
    var locked = false

    func current(_ address: String) -> NetworkProxyBackup {
        NetworkProxyBackup(service: service, http: http, https: https, devRadarAddress: address)
    }
    func step(_ index: Int = 0) { precondition(pending.indices.contains(index)); pending.remove(at: index)() }
    var io: SystemProxyController.IO {
        .init(perform: { self.pending.append($0) },
              acquireLease: { FakeLease() }, hasBackup: { self.journal != nil }, readCurrent: { self.current($0) },
              readService: { _, address in self.serviceReads += 1; return self.current(address) },
              persist: { self.journal = $0; if self.failAfterJournal { throw TestError.refused } },
              load: { guard let snapshot = self.journal else { throw TestError.refused }; return snapshot },
              remove: { self.journal = nil },
              setProxy: { _, _ in
                  self.applyCount += 1
                  precondition(self.journal != nil)
                  self.http = Self.owned
                  if self.failAfterHTTP { throw TestError.refused }
                  self.https = Self.owned
              },
              restoreProxy: { backup in
                  self.restoreCount += 1
                  if self.locked { throw TestError.refused }
                  self.http = backup.http; self.https = backup.https
              })
    }
    enum TestError: Error { case refused }
}

@main struct ProxyStopTransactionTests {
    @MainActor static func awaitState(_ satisfied: () -> Bool) {
        let end = Date().addingTimeInterval(1)
        while !satisfied() && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        precondition(satisfied(), "expected acknowledgment was not delivered")
    }
    @MainActor private static func configured(_ fake: FakeSystem) -> SystemProxyController {
        let system = SystemProxyController(io: fake.io)
        system.inspectCurrentConnection { _ in }
        fake.step()
        awaitState { system.originalUpstream != nil }
        return system
    }
    @MainActor private static func staleInspectionsAndRecoveryMatrix() {
        // Complete the second inspection first; the first may not overwrite
        // either the UI indication or the approval bound to that service.
        let f = FakeSystem()
        let system = SystemProxyController(io: f.io)
        var receipts: [String] = []
        system.inspectCurrentConnection { receipts.append("old:" + ($0 ?? "ignored")) }
        system.inspectCurrentConnection { receipts.append("new:" + ($0 ?? "ignored")) }
        f.service = "second"
        f.step(1); awaitState { receipts.count == 1 }
        let current = system.originalUpstream
        f.service = "first"
        f.http = FakeSystem.foreign; f.https = f.http
        f.step(); awaitState { receipts.count == 2 }
        precondition(receipts[1] == "old:ignored" && system.serviceName == "second" && system.originalUpstream == current)
        f.http = FakeSystem.original; f.https = f.http
        var approved: Bool?
        system.enable(devRadarAddress: "127.0.0.1:9000") { approved = $0 }
        f.step(); awaitState { approved != nil }
        precondition(approved == false && f.journal == nil && f.applyCount == 0, "identical proxy on a different service cannot authorize a switch")

        let states = [FakeSystem.original, FakeSystem.owned, FakeSystem.foreign]
        for http in states { for https in states {
            let f = FakeSystem()
            f.journal = f.current("127.0.0.1:9000")
            f.http = http; f.https = https
            let resumed = SystemProxyController(io: f.io)
            var result: Bool?
            resumed.restore { result = $0 }
            f.step(); awaitState { result != nil }
            let conflict = http == FakeSystem.foreign || https == FakeSystem.foreign
            precondition(result == !conflict)
            precondition(resumed.pendingRecovery == conflict && (f.journal != nil) == conflict)
            precondition(f.http == (conflict ? http : FakeSystem.original))
            precondition(f.https == (conflict ? https : FakeSystem.original))
            let writeNeeded = !conflict && (http == FakeSystem.owned || https == FakeSystem.owned)
            precondition(f.restoreCount == (writeNeeded ? 1 : 0))
        } }

        let f2 = FakeSystem()
        let original = FakeSystem.original
        let authenticated = NetworkProxyEntry(enabled: true, server: "fixture.invalid", port: 777, authenticated: true)
        let invalidPort = NetworkProxyEntry(enabled: true, server: "fixture.invalid", port: 65536, authenticated: false)
        let disabled = NetworkProxyEntry(enabled: false, server: "fixture.invalid", port: 777, authenticated: false)
        var malformed = ["remote.invalid:9000", "127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1::9000"].map { f2.current($0) }
        for (svc, http, https) in [(" ", original, original), ("fixture", original, FakeSystem.foreign),
                                   ("fixture", authenticated, authenticated), ("fixture", invalidPort, invalidPort),
                                   ("fixture", disabled, disabled)] {
            malformed.append(NetworkProxyBackup(service: svc, http: http, https: https, devRadarAddress: "127.0.0.1:9000"))
        }
        for invalid in malformed {
            let f = FakeSystem(); f.http = FakeSystem.owned; f.https = f.http; f.journal = invalid
            let resumed = SystemProxyController(io: f.io)
            var result: Bool?
            resumed.restore { result = $0 }; f.step(); awaitState { result != nil }
            precondition(result == false && resumed.pendingRecovery && f.journal != nil)
            precondition(f.restoreCount == 0 && f.serviceReads == 0)
        }
    }

    static func main() {
        if CommandLine.arguments.count > 1 {
            ProxyJournalProcesses.worker(CommandLine.arguments[1], root: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        ProxyJournalProcesses.check()
        staleInspectionsAndRecoveryMatrix()
        // A caller can stop during apply before its journal write. Callers
        // joining a manual restore or quit all get exactly one common result.
        let fake = FakeSystem()
        let system = configured(fake)
        var signals = 0, finished: [Bool] = []
        let proxy = LocalProxyManager(systemProxy: system) { signals += 1 }
        proxy.state = .listening
        system.enable(devRadarAddress: "127.0.0.1:9000") { _ in }
        proxy.stop { finished.append($0) }
        proxy.stopForQuit { finished.append($0) }
        precondition(signals == 0 && finished.isEmpty && system.state == .updating && fake.journal == nil)
        fake.step()
        precondition(signals == 0 && finished.isEmpty && fake.journal != nil)
        awaitState { system.state == .restoring }
        var manual: [Bool] = []
        system.restore { manual.append($0) }
        precondition(fake.pending.count == 1)
        fake.step()
        awaitState { signals == 1 }
        precondition(manual == [true] && fake.journal == nil && fake.http == FakeSystem.original)
        precondition(finished.isEmpty && !proxy.isListening)
        proxy.ownedHelperDidExit()
        precondition(finished == [true, true] && proxy.state == .stopped)

        // Helper exits while application of system settings is still in flight.
        // A partial switch can be restored; errors retain the recovery journal.
        let partial = FakeSystem()
        let s2 = configured(partial)
        let p2 = LocalProxyManager(systemProxy: s2) { preconditionFailure("dead helper") }
        p2.state = .listening
        partial.failAfterHTTP = true
        partial.locked = true
        s2.enable(devRadarAddress: "127.0.0.1:9000") { _ in }
        p2.ownedHelperDidExit()
        var deadQuit: [Bool] = []
        p2.stopForQuit { deadQuit.append($0) }
        partial.step()
        awaitState { s2.state == .restoring }
        partial.step()
        awaitState { deadQuit == [false] }
        precondition(p2.state == .failed && s2.pendingRecovery && partial.journal != nil)
        partial.locked = false
        partial.http = FakeSystem.foreign
        p2.stopForQuit { deadQuit.append($0) }; partial.step()
        awaitState { deadQuit.count == 2 }
        precondition(deadQuit == [false, false] && partial.restoreCount == 1 && partial.http == FakeSystem.foreign)
        partial.http = FakeSystem.owned
        p2.stopForQuit { deadQuit.append($0) }; partial.step()
        awaitState { deadQuit.count == 3 }
        precondition(deadQuit.last == true && partial.journal == nil && partial.http == FakeSystem.original)

        // A write that fails after creating a journal still needs cleanup.
        let persistence = FakeSystem()
        let s3 = configured(persistence)
        persistence.failAfterJournal = true
        s3.enable(devRadarAddress: "127.0.0.1:9000") { _ in }
        var removed = false
        s3.restore { removed = $0 }; persistence.step()
        awaitState { s3.state == .restoring }
        persistence.step()
        awaitState { removed }
        precondition(persistence.applyCount == 0 && persistence.restoreCount == 0 && persistence.journal == nil)

        // An unchanged original requires no write. A previously stored journal
        // disallows a new switch until the original settings have been reread.
        let recovery = FakeSystem()
        recovery.journal = recovery.current("127.0.0.1:9000")
        let restarted = SystemProxyController(io: recovery.io)
        precondition(restarted.pendingRecovery)
        var accepted: Bool?
        restarted.enable(devRadarAddress: "127.0.0.1:9000") { accepted = $0 }
        precondition(accepted == false && recovery.pending.isEmpty)
        restarted.restore { accepted = $0 }; recovery.step(); awaitState { accepted == true }
        precondition(!restarted.pendingRecovery && recovery.restoreCount == 0 && recovery.journal == nil)
        // Never send a stop to a live helper when restoration is refused,
        // nor tell a quit caller that a sent stop means the helper is gone.
        let live = FakeSystem()
        let s4 = configured(live)
        var liveStops = 0, quitResult: [Bool] = []
        let p4 = LocalProxyManager(systemProxy: s4, exitAcknowledgementTimeout: 0.025) { liveStops += 1 }
        p4.state = .listening
        s4.enable(devRadarAddress: "127.0.0.1:9000") { _ in }; live.step()
        awaitState { s4.state == .active }
        live.locked = true
        p4.stopForQuit { quitResult.append($0) }; live.step()
        awaitState { quitResult == [false] }
        precondition(liveStops == 0 && p4.isListening && s4.pendingRecovery)
        live.locked = false
        p4.stopForQuit { quitResult.append($0) }; live.step()
        awaitState { liveStops == 1 }
        precondition(quitResult == [false] && live.journal == nil)
        awaitState { quitResult == [false, false] }
        precondition(!p4.isListening && p4.isBusy && p4.lastError?.contains("尚未确认") == true)
        p4.ownedHelperDidExit()
        precondition(p4.state == .stopped && quitResult == [false, false])

        // If the owner loses the backing journal unexpectedly, it cannot
        // convert an unknowable recovery to success or stop its own live helper.
        let lost = FakeSystem()
        let s5 = configured(lost)
        var lostResult: Bool?, stopCalls = 0
        let p5 = LocalProxyManager(systemProxy: s5) { stopCalls += 1 }
        p5.state = .listening
        s5.enable(devRadarAddress: "127.0.0.1:9000") { _ in }; lost.step()
        awaitState { s5.isActive }
        lost.journal = nil
        p5.stopForQuit { lostResult = $0 }; lost.step()
        awaitState { lostResult != nil }
        precondition(lostResult == false && s5.pendingRecovery && stopCalls == 0 && p5.isListening)

        print("ProxyStopTransactionTests: queued stop, exit acknowledgment, partial mutation, restore conflict/retry, journal failure cold recovery, retained live helper and late exit acknowledgment passed.")
    }
}

// These processes run the real controller, real journal publication, and real
// kernel file lease. Only network settings and authorization are simulated. All
// I/O is confined to a fresh test directory; no live proxy or traffic is read.
private enum ProxyJournalProcesses {
    nonisolated static func file(_ root: URL, _ name: String) -> URL { root.appendingPathComponent(name) }
    nonisolated static func touch(_ root: URL, _ name: String) {
        try! Data().write(to: file(root, name), options: .atomic)
    }
    nonisolated static func waitFor(_ root: URL, _ name: String) {
        let limit = ProcessInfo.processInfo.systemUptime + 10
        while !FileManager.default.fileExists(atPath: file(root, name).path) {
            precondition(ProcessInfo.processInfo.systemUptime < limit, "fixture timed out: " + name)
            Thread.sleep(forTimeInterval: 0.01)
        }
    }
    nonisolated static func io(_ root: URL, _ who: String) -> SystemProxyController.IO {
        let journal = ProxyJournalFile(url: file(root, "journal"))
        let state = file(root, "fake-network")
        let read: @Sendable (String) throws -> NetworkProxyBackup = { address in
            let original = try String(contentsOf: state, encoding: .utf8) == "original"
            let entry = original ? FakeSystem.original : FakeSystem.owned
            return NetworkProxyBackup(service: "fixture", http: entry, https: entry, devRadarAddress: address)
        }
        return .init(perform: { DispatchQueue.global().async(execute: $0) },
                     acquireLease: { try journal.acquireLease() }, hasBackup: { try journal.exists() },
                     readCurrent: read, readService: { _, address in try read(address) },
                     persist: { try journal.persist($0) }, load: { try journal.load() },
                     remove: { try journal.remove() },
                     setProxy: { _, _ in
                         precondition(who == "owner", "nonowner reached simulated network mutation")
                         try Data("owned".utf8).write(to: state, options: .atomic)
                     }, restoreProxy: { _ in
                         precondition(who == "recovery", "nonowner reached simulated network restoration")
                         touch(root, "restoring"); waitFor(root, "finish-restore")
                         try Data("original".utf8).write(to: state, options: .atomic)
                     })
    }
    static func result(_ operation: (@escaping (Bool) -> Void) -> Void) -> Bool {
        var value: Bool?
        operation { value = $0 }
        let end = ProcessInfo.processInfo.systemUptime + 12
        while value == nil && ProcessInfo.processInfo.systemUptime < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        precondition(value != nil, "controller failed to complete")
        return value!
    }
    static func worker(_ kind: String, root: URL) {
        let controller = SystemProxyController(io: io(root, kind))
        switch kind {
        case "owner", "stale", "contender":
            precondition(result { done in controller.inspectCurrentConnection { done($0 != nil) } })
            touch(root, kind + "-inspected"); waitFor(root, kind + "-go")
            let enabled = result { controller.enable(devRadarAddress: "127.0.0.1:9000", completion: $0) }
            precondition(enabled == (kind == "owner"))
            if enabled {
                precondition(controller.isActive)
                touch(root, "active")
                withExtendedLifetime(controller) { waitFor(root, "unused-owner-exit") }
            } else {
                precondition(controller.pendingRecovery)
            }
        case "observer", "retry-observer", "restore-contender":
            precondition(controller.pendingRecovery)
            precondition(!result(controller.restore), "explicit recovery cannot claim a live owner's journal")
            let proxy = LocalProxyManager(systemProxy: controller)
            precondition(result(proxy.stopForQuit), "a different live owner's journal cannot trap this instance at quit")
            if kind == "retry-observer" {
                touch(root, "retry-observing"); waitFor(root, "retry-go")
                precondition(result(controller.restore), "stale pending indication must clear under the lease")
                precondition(!controller.pendingRecovery)
            }
        case "recovery":
            precondition(controller.pendingRecovery)
            precondition(result(controller.restore) && !controller.pendingRecovery)
        default: preconditionFailure("unknown fixture mode")
        }
    }

    static func check() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("devradar-journal-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = ProxyJournalFile(url: file(root, "journal"))
        let state = file(root, "fake-network")
        try! Data("original".utf8).write(to: state)
        func spawn(_ kind: String) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = [kind, root.path]
            try! p.run()
            return p
        }
        func succeeded(_ p: Process) {
            p.waitUntilExit()
            precondition(p.terminationReason == .exit && p.terminationStatus == 0)
        }
        // All three observed identical originals before anyone acquired a lease.
        let stale = spawn("stale"), contender = spawn("contender"), owner = spawn("owner")
        for kind in ["owner", "stale", "contender"] { waitFor(root, kind + "-inspected") }
        touch(root, "owner-go"); waitFor(root, "active")
        let originalBytes = try! Data(contentsOf: journal.url)
        let mode = try! FileManager.default.attributesOfItem(atPath: journal.url.path)[.posixPermissions] as! NSNumber
        precondition(mode.intValue == 0o600)
        touch(root, "contender-go"); succeeded(contender)
        succeeded(spawn("observer"))
        let retryObserver = spawn("retry-observer"); waitFor(root, "retry-observing")
        precondition(try! Data(contentsOf: journal.url) == originalBytes)
        // Kill only our own synthetic child: no cleanup or explicit unlock.
        precondition(kill(owner.processIdentifier, SIGKILL) == 0)
        owner.waitUntilExit(); precondition(owner.terminationReason == .uncaughtSignal)
        // Now the stale contender can acquire the lock, but may not republish
        // over the abandoned original. Kernel release != permission to enable.
        touch(root, "stale-go"); succeeded(stale)
        precondition(try! Data(contentsOf: journal.url) == originalBytes)
        do {
            try journal.persist(NetworkProxyBackup(service: "wrong", http: FakeSystem.foreign,
                                                   https: FakeSystem.foreign, devRadarAddress: "invalid"))
            preconditionFailure("atomic publication replaced original")
        } catch { precondition(try! Data(contentsOf: journal.url) == originalBytes) }
        let recovery = spawn("recovery"); waitFor(root, "restoring")
        succeeded(spawn("restore-contender"))
        precondition(try! Data(contentsOf: journal.url) == originalBytes)
        touch(root, "finish-restore"); succeeded(recovery)
        precondition(try! !journal.exists())
        precondition(try! String(contentsOf: state, encoding: .utf8) == "original")
        touch(root, "retry-go"); succeeded(retryObserver)
        print("Proxy journal: process lease across active state, graceful nonowner quit, no-replace publication, killed-owner recovery, stale UI, and competing restore passed")
    }
}
