import AppKit
import SwiftUI

/// A retained NSHostingView can outlive the window it is displaying.
/// Keep one token per mounted consumer, only while its window is visible.
struct ConnectionInspectionPresence: NSViewRepresentable {
    let owner: ConnectionInspectionOwner

    func makeNSView(context: Context) -> LeaseView { LeaseView() }
    func updateNSView(_ view: LeaseView, context: Context) { view.bind(owner) }
    static func dismantleNSView(_ view: LeaseView, coordinator: ()) { view.bind(nil) }

    final class LeaseView: NSView {
        private let id = UUID()
        private weak var owner: ConnectionInspectionOwner?

        func bind(_ next: ConnectionInspectionOwner?) {
            guard owner !== next else { return }
            owner?.release(id)
            owner = next
            refresh()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(windowChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: window)
                center.addObserver(self, selector: #selector(windowChanged(_:)), name: NSWindow.didDeminiaturizeNotification, object: window)
                center.addObserver(self, selector: #selector(windowClosing(_:)), name: NSWindow.willMiniaturizeNotification, object: window)
                center.addObserver(self, selector: #selector(windowClosing(_:)), name: NSWindow.willCloseNotification, object: window)
            }
            refresh()
        }

        override func viewDidHide() { super.viewDidHide(); revoke() }
        override func viewDidUnhide() { super.viewDidUnhide(); refresh() }

        @objc private func windowChanged(_ notification: Notification) { refresh() }
        @objc private func windowClosing(_ notification: Notification) { revoke() }

        private func refresh() {
            guard let window, window.isVisible, !window.isMiniaturized,
                  window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor else { revoke(); return }
            owner?.acquire(id)
        }

        private func revoke() { owner?.release(id) }
    }
}
