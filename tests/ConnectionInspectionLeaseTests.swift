import AppKit
import Foundation

/// Never order a window on screen or start a sampler. Drive AppKit's actual
/// view/window binding and notifications with a synthetic visibility state.
@MainActor private final class FixtureWindow: NSWindow {
    var fixtureVisible = true
    override var isVisible: Bool { fixtureVisible }
    override var occlusionState: NSWindow.OcclusionState { fixtureVisible ? [.visible] : [] }
}

@main private struct ConnectionInspectionLeaseTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        let owner = ConnectionInspectionOwner()
        let session = UUID()
        owner.beginSession(session)
        let instant = Date(timeIntervalSince1970: 1000)
        let reading: ConnectionInspectionOwner.Reading = ([42: ConnectionSnapshot(count: 1,
            endpoints: [RemoteEndpoint(transport: "TCP", address: "192.0.2.1:443", state: nil)])], [42: "fixture"])
        var reads = 0
        var invalidations = 0
        owner.didInvalidate = { invalidations += 1 }
        func frame(_ index: Int) -> ConnectionInspectionOwner.Sample? {
            owner.frame(session: session, number: index, at: instant) { reads += 1; return reading }.sample
        }
        func mount() -> (FixtureWindow, ConnectionInspectionPresence.LeaseView) {
            let window = FixtureWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
                styleMask: [.borderless], backing: .buffered, defer: true)
            let view = ConnectionInspectionPresence.LeaseView()
            window.contentView = view
            view.bind(owner)
            view.bind(owner)
            return (window, view)
        }
        func hide(_ window: FixtureWindow) {
            window.fixtureVisible = false
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        func show(_ window: FixtureWindow) {
            window.fixtureVisible = true
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }

        precondition(frame(1) == nil && reads == 0, "no consumer must mean no inspection")
        let (list, listView) = mount()
        let (diagnostics, diagView) = mount()
        precondition(frame(2) == nil && reads == 0, "opening views must not increase the cadence")
        let captured = frame(3)!
        precondition(captured.byPID[42]?.count == 1 && reads == 1)
        hide(list)
        precondition(frame(4)?.capturedAt == instant && invalidations == 0 && reads == 1,
            "hiding the list must preserve the visible independent diagnosis snapshot")
        listView.bind(nil)
        precondition(owner.accepted(captured) != nil, "duplicate release cannot release another client")
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: diagnostics)
        precondition(owner.accepted(captured) == nil && invalidations == 1)
        hide(diagnostics)
        precondition(frame(6) == nil && reads == 1, "retained hidden NSHostingView must not sample")
        show(diagnostics)
        precondition(frame(7) == nil && owner.accepted(captured) == nil, "reopen cannot resurrect old data")
        precondition(frame(9)?.byPID[42]?.count == 1 && reads == 2)

        let beganRead = DispatchSemaphore(value: 0), continueRead = DispatchSemaphore(value: 0)
        let completed = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let stale = owner.frame(session: session, number: 12, at: instant) {
                beganRead.signal()
                precondition(continueRead.wait(timeout: .now() + 3) == .success)
                return reading
            }
            precondition(stale.sample == nil && stale.discovered.isEmpty, "late result escaped a revoked generation")
            completed.signal()
        }
        precondition(beganRead.wait(timeout: .now() + 3) == .success)
        hide(diagnostics)
        show(diagnostics)
        continueRead.signal()
        precondition(completed.wait(timeout: .now() + 3) == .success)
        precondition(frame(13) == nil, "late reader cannot repopulate after close/reopen")
        let fresh = frame(15)!
        let nextSession = UUID()
        owner.beginSession(nextSession)
        precondition(owner.accepted(fresh) == nil && frame(18) == nil && reads == 3,
            "an old reader cannot outlive a stop/start, even with an active lease")
        diagView.bind(nil)
        let empty = owner.frame(session: nextSession, number: 1, at: instant) { fatalError("unmounted") }
        precondition(empty.sample == nil)
        print("Connection inspection: two AppKit consumers, independent close, cadence, stale read and restart verified")
    }
}
