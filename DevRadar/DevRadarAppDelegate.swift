import AppKit

@MainActor
final class DevRadarAppDelegate: NSObject, NSApplicationDelegate {
    private struct Services {
        let projects: ProjectManager
        let networkReady: () -> Bool
        let prepareNetworkQuit: (@escaping (Bool) -> Void) -> Void
    }
    private enum Stage: Equatable {
        case idle, confirming, preparing(UUID), draining
    }
    private var services: Services?
    private var stage: Stage = .idle
    private var timer: Timer?

    // NSApplicationDelegateAdaptor constructs the delegate. The composition root supplies
    // the same project manager displayed by the panel rather than looking up a singleton.
    func configureTermination(projects: ProjectManager, networkReady: @escaping () -> Bool,
                              prepareNetworkQuit: @escaping (@escaping (Bool) -> Void) -> Void) {
        services = Services(projects: projects, networkReady: networkReady, prepareNetworkQuit: prepareNetworkQuit)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        requestTermination(confirmStoppingWork: {
            let alert = NSAlert()
            alert.messageText = "停止项目任务并退出？"
            alert.informativeText = "正在运行的项目任务和 Git 操作将被停止。"
            alert.addButton(withTitle: "停止并退出")
            alert.addButton(withTitle: "取消")
            return alert.runModal() == .alertFirstButtonReturn
        }, reply: { sender.reply(toApplicationShouldTerminate: $0) })
    }

    func requestTermination(confirmStoppingWork: () -> Bool,
                            reply: @escaping @MainActor (Bool) -> Void) -> NSApplication.TerminateReply {
        guard stage == .idle, let services else { return .terminateCancel }
        if services.projects.hasActiveWork {
            stage = .confirming
            guard confirmStoppingWork() else { stage = .idle; return .terminateCancel }
        }
        let attempt = UUID()
        stage = .preparing(attempt)
        services.prepareNetworkQuit { [weak self] succeeded in
            // AppKit must receive even a synchronous result after terminateLater returns.
            ApplicationRunLoop.perform { [weak self] in
                guard let self, self.stage == .preparing(attempt) else { return }
                guard succeeded else { self.stage = .idle; reply(false); return }
                self.stage = .draining
                services.projects.stopForQuit()
                self.timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
                    MainActor.assumeIsolated {
                        guard let self, !services.projects.hasActiveWork, services.networkReady() else { return }
                        timer.invalidate()
                        self.timer = nil
                        reply(true)
                    }
                }
                if let timer = self.timer { RunLoop.main.add(timer, forMode: .modalPanel) }
            }
        }
        return .terminateLater
    }
}
