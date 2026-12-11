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

    let interrupt: (pid_t) -> StopResult
    let exited: (pid_t) -> Bool
    let now: () -> Date
    let schedule: (@escaping @MainActor @Sendable () -> Void) -> Timer

    static var system: Self {
        Self(
            interrupt: { pid in
                var executable = [CChar](repeating: 0, count: 4096)
                let count = proc_pidpath(pid, &executable, UInt32(executable.count))
                guard count > 0 else {
                    return kill(pid, 0) == -1 && errno == ESRCH ? .noLongerOwned : .unconfirmed
                }
                guard String(cString: executable) == "/usr/sbin/tcpdump" else { return .noLongerOwned }
                return kill(pid, SIGINT) == 0 ? .sent : .unconfirmed
            },
            exited: { kill($0, 0) == -1 && errno == ESRCH },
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
