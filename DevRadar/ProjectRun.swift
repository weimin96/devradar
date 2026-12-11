import Foundation
import Observation

nonisolated final class ProjectLog: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var truncated = false

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        bytes.append(data)
        if bytes.count > 131_072 { bytes.removeFirst(bytes.count - 131_072); truncated = true }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return (truncated ? "仅保留最近 128 KB 日志\n" : "") + String(decoding: bytes, as: UTF8.self)
    }
}

nonisolated enum ProjectRunOutcome: Equatable, Sendable {
    case stopped
    case exited(Int32)
    case failure(String)
}

nonisolated enum ProjectRunPhase: Equatable, Sendable {
    case starting, running, stopping
    case finished(ProjectRunOutcome)

    var isActive: Bool {
        if case .finished = self { return false }
        return true
    }

    var canStop: Bool { self == .starting || self == .running }

    var label: String {
        switch self {
        case .starting: "启动中"
        case .running: "运行中"
        case .stopping: "停止中"
        case .finished(.stopped): "已停止"
        case .finished(.exited(0)): "已结束"
        case .finished(.exited(let code)): "失败，退出码 \(code)"
        case .finished(.failure(let message)): "失败：\(message)"
        }
    }

    // A modal run loop can deliver callbacks after the stop button or a final result.
    mutating func didStart() { if self == .starting { self = .running } }
    mutating func requestStop() { if canStop { self = .stopping } }
    mutating func finish(_ outcome: ProjectRunOutcome) {
        if isActive { self = .finished(outcome) }
    }
}

@MainActor
@Observable
final class ProjectRun: Identifiable {
    let id = UUID()
    let projectID: UUID
    let task: ProjectTask
    let log = ProjectLog()
    var taskKey: ProjectTaskKey { ProjectTaskKey(projectID: projectID, taskID: task.id) }
    private let cancellation = ProjectCancellation()
    private(set) var phase = ProjectRunPhase.starting

    private init(projectID: UUID, task: ProjectTask) {
        self.projectID = projectID
        self.task = task
    }

    static func launch(_ task: ProjectTask, projectID: UUID, directory: String) -> ProjectRun {
        let run = ProjectRun(projectID: projectID, task: task)
        let cancellation = run.cancellation, log = run.log
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: ProjectRunOutcome
            do {
                let result = try ProjectCommand.run(executable: "/bin/zsh", arguments: ["-lc", task.command],
                    directory: directory, timeout: nil, cancellation: cancellation,
                    onStarted: { ApplicationRunLoop.perform { run.phase.didStart() } }, onOutput: log.append)
                outcome = result.cancelled ? .stopped : .exited(result.exitCode)
            } catch {
                outcome = cancellation.isCancelled ? .stopped : .failure(error.localizedDescription)
            }
            ApplicationRunLoop.perform { run.phase.finish(outcome) }
        }
        return run
    }

    func stop() {
        guard phase.canStop else { return }
        phase.requestStop()
        cancellation.cancel()
    }
}
