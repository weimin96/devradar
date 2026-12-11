import Foundation

// Only in-memory IO; work is explicitly stepped on the test thread. There
// are no system settings, credentials, sockets, processes or real journals.
nonisolated private final class FakeSystem: @unchecked Sendable {
    static let original = NetworkProxyEntry(enabled: true, server: "fixture.invalid", port: 777, authenticated: false)
    static let owned = NetworkProxyEntry(enabled: true, server: "127.0.0.1", port: 9000, authenticated: false)
    static let foreign = NetworkProxyEntry(enabled: true, server: "other.invalid", port: 888, authenticated: false)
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
        NetworkProxyBackup(service: "fixture", http: http, https: https, devRadarAddress: address)
    }
    func step() { precondition(!pending.isEmpty); pending.removeFirst()() }
    var io: SystemProxyController.IO {
        .init(perform: { self.pending.append($0) },
              hasBackup: { self.journal != nil }, readCurrent: { self.current($0) },
              readService: { _, address in self.current(address) },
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
    static func main() {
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

        print("ProxyStopTransactionTests: queued stop, exit acknowledgment, partial mutation, restore conflict/retry, journal failure cold recovery, retained live helper and late exit acknowledgment passed.")
    }
}
