import AppKit
import Observation

struct ProjectGitRequest: Identifiable {
    let id = UUID()
    let project: ManagedProject
    let action: ProjectGitAction
    let target: ProjectGitTarget
}

@MainActor
@Observable
final class ProjectManager {
    private(set) var projects: [ManagedProject] = []
    var error: String?
    private(set) var loadFailed = false
    private var runs: [ProjectTaskKey: ProjectRun] = [:]
    private(set) var gitStates: [UUID: ProjectGitSnapshot] = [:]
    private(set) var gitMessages: [UUID: String] = [:]
    private(set) var gitProjectID: UUID?
    private var gitCancellation: ProjectCancellation?
    var gitRequest: ProjectGitRequest?
    private(set) var isQuitting = false
    @ObservationIgnored private var revision: ProjectStore.Revision?
    private let store: ProjectStore

    init(store: ProjectStore = ProjectStore()) {
        self.store = store
        reload()
    }

    func reload() {
        do {
            let snapshot = try store.snapshot()
            projects = snapshot.projects
            revision = snapshot.revision
            loadFailed = false; error = nil
        } catch {
            revision = nil; loadFailed = true
            self.error = "无法读取项目配置：\(error.localizedDescription)"
        }
    }

    // For an editor opened before a reload, validate its own draft base as well as
    // the manager's disk revision. A removed project cannot be recreated by an old edit.
    func save(_ project: ManagedProject, replacing original: ManagedProject?) throws {
        guard !loadFailed else { throw ProjectError.message("请先修复项目配置文件并重新读取") }
        guard !isBusy(project) else { throw ProjectError.message("请先停止该项目的任务并等待 Git 操作结束") }
        guard projects.first(where: { $0.id == project.id }) == original else {
            throw ProjectError.message("项目已变化，请关闭编辑窗口并重新打开")
        }
        try ProjectStore.validate(project, among: projects)
        var updated = projects
        if let index = updated.firstIndex(where: { $0.id == project.id }) { updated[index] = project }
        else { updated.append(project) }
        try persist(updated)
        gitStates[project.id] = nil; gitMessages[project.id] = nil
    }

    @discardableResult
    func remove(_ project: ManagedProject) -> Bool {
        do {
            guard !loadFailed, !isBusy(project) else { throw ProjectError.message("项目当前不可移除") }
            guard projects.contains(project) else { throw ProjectError.message("项目已变化，请重新确认移除") }
            let updated = projects.filter { $0.id != project.id }
            try persist(updated)
            gitStates[project.id] = nil; gitMessages[project.id] = nil
            runs = runs.filter { $0.value.projectID != project.id }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func persist(_ updated: [ManagedProject]) throws {
        guard let revision else { throw ProjectError.message("请先重新读取项目配置") }
        do {
            self.revision = try store.save(updated, replacing: revision)
            projects = updated
        } catch ProjectStore.WriteConflict.changed {
            self.revision = nil; loadFailed = true
            error = ProjectStore.WriteConflict.changed.localizedDescription
            throw ProjectStore.WriteConflict.changed
        }
    }

    func isBusy(_ project: ManagedProject) -> Bool {
        gitProjectID == project.id || runs.values.contains { $0.projectID == project.id && $0.phase.isActive }
    }

    func run(for task: ProjectTask, in project: ManagedProject) -> ProjectRun? {
        runs[ProjectTaskKey(projectID: project.id, taskID: task.id)]
    }

    func start(_ task: ProjectTask, in project: ManagedProject) {
        let key = ProjectTaskKey(projectID: project.id, taskID: task.id)
        guard !isQuitting, runs[key]?.phase.isActive != true else { return }
        do {
            let directory = try project.workingDirectory(for: task).path
            runs[key] = ProjectRun.launch(task, projectID: project.id, directory: directory)
        } catch { self.error = error.localizedDescription }
    }

    func refresh(_ project: ManagedProject) {
        performGitWork(project) { cancellation in try .state(ProjectGit.snapshot(at: project.directory, cancellation: cancellation)) }
    }

    func prepare(_ action: ProjectGitAction, for project: ManagedProject) {
        performGitWork(project) { cancellation in try .request(ProjectGit.target(at: project.directory, action: action, cancellation: cancellation), action) }
    }

    func execute(_ request: ProjectGitRequest) {
        performGitWork(request.project) { cancellation in
            try ProjectGit.perform(request.action, target: request.target, at: request.project.directory, cancellation: cancellation)
            do {
                return .completed(try ProjectGit.snapshot(at: request.project.directory, cancellation: cancellation), request.action)
            } catch {
                throw ProjectError.message("\(request.action.rawValue)已完成，但状态刷新失败：\(error.localizedDescription)")
            }
        }
    }

    nonisolated private enum GitOutcome: Sendable {
        case state(ProjectGitSnapshot)
        case request(ProjectGitTarget, ProjectGitAction)
        case completed(ProjectGitSnapshot, ProjectGitAction)
    }

    private func performGitWork(_ project: ManagedProject, work: @escaping @Sendable (ProjectCancellation) throws -> GitOutcome) {
        guard gitProjectID == nil, !isQuitting else { return }
        gitProjectID = project.id
        gitMessages[project.id] = nil
        let cancellation = ProjectCancellation()
        gitCancellation = cancellation
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work(cancellation) }
            ApplicationRunLoop.perform {
                self.gitProjectID = nil; self.gitCancellation = nil
                switch result {
                case .success(.state(let state)): self.gitStates[project.id] = state
                case .success(.request(let target, let action)):
                    if !self.isQuitting { self.gitRequest = ProjectGitRequest(project: project, action: action, target: target) }
                case .success(.completed(let state, let action)):
                    self.gitStates[project.id] = state
                    self.gitMessages[project.id] = "\(action.rawValue)完成 · \(Date().formatted(date: .omitted, time: .shortened))"
                case .failure(let error):
                    self.gitStates[project.id] = nil
                    self.gitMessages[project.id] = error.localizedDescription
                }
            }
        }
    }

    func cancelGit() { gitCancellation?.cancel() }

    func openDirectory(_ project: ManagedProject, terminal: Bool) {
        do {
            try ProjectStore.checkDirectory(project.directory)
            if terminal {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                process.arguments = ["-a", "Terminal", project.directory]
                try process.run()
            } else if !NSWorkspace.shared.open(URL(fileURLWithPath: project.directory)) {
                throw ProjectError.message("无法打开项目目录")
            }
        } catch { self.error = error.localizedDescription }
    }

    func openInVSCode(_ project: ManagedProject) {
        guard let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.VSCode") else {
            self.error = "未找到 Visual Studio Code"
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(
            [URL(fileURLWithPath: project.directory, isDirectory: true)],
            withApplicationAt: applicationURL,
            configuration: configuration
        )
    }

    var hasActiveWork: Bool { gitProjectID != nil || runs.values.contains { $0.phase.isActive } }

    func stopForQuit() {
        isQuitting = true
        gitRequest = nil
        cancelGit()
        for run in runs.values where run.phase.isActive { run.stop() }
    }
}
