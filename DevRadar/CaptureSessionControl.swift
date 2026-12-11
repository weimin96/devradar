import AppKit
import Darwin
import Foundation

/// Stop during authorization must survive until ownership is known. A sent
/// signal is not a receipt of exit; the owner must keep observing the child.
struct CaptureSessionControl {
    private(set) var generation = UUID()
    private(set) var stopRequested = false
    private(set) var stopDelivered = false

    mutating func reset() {
        generation = UUID()
        stopRequested = false
        stopDelivered = false
    }

    mutating func requestStop() { stopRequested = true }
    mutating func didSendStop() { stopDelivered = true }
}

/// OS effects are isolated from stop intent. Only the expected executable is
/// eligible for a signal; an inconclusive lookup is not evidence of exit.
@MainActor
struct CaptureChildOperations {
    enum StopResult { case sent, noLongerOwned, unconfirmed }

    struct Birth: Equatable { let seconds: UInt64; let microseconds: UInt64 }
    enum Observation: Equatable { case child(Birth), gone, unknown }
    struct Lease { fileprivate let pid: pid_t; fileprivate let initial: Observation }

    let observe: (pid_t) -> Observation
    let sendInterrupt: (pid_t) -> StopResult
    let now: () -> Date
    let schedule: (@escaping @MainActor @Sendable () -> Void) -> Timer

    func register(_ pid: pid_t) -> Lease { Lease(pid: pid, initial: observe(pid)) }

    func interrupt(_ lease: Lease) -> StopResult {
        let current = observe(lease.pid)
        if current == .gone || lease.initial == .gone { return .noLongerOwned }
        guard case .child(let birth) = lease.initial, case .child(let observed) = current else {
            return .unconfirmed
        }
        guard birth == observed else { return .noLongerOwned }
        return sendInterrupt(lease.pid)
    }

    func exited(_ lease: Lease) -> Bool {
        let current = observe(lease.pid)
        if current == .gone || lease.initial == .gone { return true }
        if case .child(let saved) = lease.initial, case .child(let found) = current {
            return saved != found
        }
        return false
    }

    static var system: Self {
        Self(
            observe: { pid in
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
                    return kill(pid, 0) == -1 && errno == ESRCH ? .gone : .unknown
                }
                var path = [CChar](repeating: 0, count: 4096)
                guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return .unknown }
                guard String(cString: path) == "/usr/sbin/tcpdump" else { return .gone }
                guard info.pbi_start_tvsec > 0 else { return .unknown }
                return .child(Birth(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec))
            },
            sendInterrupt: { kill($0, SIGINT) == 0 ? .sent : .unconfirmed },
            now: Date.init,
            schedule: { tick in
                let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                    MainActor.assumeIsolated { tick() }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
                return timer
            }
        )
    }
}
