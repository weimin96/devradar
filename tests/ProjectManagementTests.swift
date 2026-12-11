import AppKit
import Darwin
import Foundation

@main
struct ProjectManagementTests {
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProjectError.message(message) }
    }

    static func rejects(_ message: String, _ operation: () throws -> Void) throws {
        do { try operation() } catch { return }
        throw ProjectError.message(message)
    }

    static func git(_ arguments: [String], at directory: URL) throws -> String {
        String(decoding: try ProjectGit.command(arguments, at: directory.path), as: UTF8.self)
            .trimmingCharacters(in: .newlines)
    }

    @MainActor
    static func modalCleanupCompletion() throws {
        let completion = ProjectLog()
        DispatchQueue.global().async {
            ApplicationRunLoop.perform {
                completion.append(Data("回调".utf8))
                let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
                    completion.append(Data("完成".utf8))
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while completion.text != "回调完成", Date() < deadline {
            _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
        }
        try expect(completion.text == "回调完成", "AppKit 退出模态循环中须能执行清理回调和定时器")
        print("PASS: asynchronous cleanup completes in the native modal run loop")
    }

    @MainActor
    static func main() async throws {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--snapshot-writer" {
            try writerFixture(in: URL(fileURLWithPath: CommandLine.arguments[2]), name: CommandLine.arguments[3])
            return
        }
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("DevRadar 项目验证 \(UUID())")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try modalCleanupCompletion()
        try configuration(in: workspace)
        try privateConfiguration(in: workspace)
        try staleWriter(in: workspace)
        try competingWriters(in: workspace)
        try synchronization(in: workspace)
        try execution(in: workspace)
        try terminationBoundary(in: workspace)
        try await projectScopedTasks(in: workspace)
        try phaseTransitions()
        try await lifecycle(in: workspace)
        print("ProjectManagement: configuration, removal, Git synchronization and process lifecycle passed")
    }

    static func configuration(in workspace: URL) throws {
        let store = ProjectStore(url: workspace.appendingPathComponent("配置/projects.json"))
        try expect(try store.load().isEmpty, "missing configuration starts empty")
        let task = ProjectTask(name: "打印路径", command: "pwd")
        let project = ManagedProject(name: "中文项目", directory: workspace.path, tasks: [task])
        try ProjectStore.validate(project, among: [])
        try store.save([project], replacing: .missing)
        try expect(try store.load() == [project], "project and task identities survive reload")
        let duplicate = ManagedProject(name: "重复目录", directory: workspace.appendingPathComponent(".").path)
        try rejects("duplicate canonical directory must be rejected") { try ProjectStore.validate(duplicate, among: [project]) }
        try rejects("relative directory cannot escape project") {
            _ = try project.workingDirectory(for: ProjectTask(command: "pwd", directory: ".."))
        }
        let link = workspace.appendingPathComponent("外部目录")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: workspace.deletingLastPathComponent())
        try rejects("symlink directory cannot escape project") {
            _ = try project.workingDirectory(for: ProjectTask(command: "pwd", directory: "外部目录"))
        }
        try rejects("empty commands must be rejected") { _ = try project.workingDirectory(for: ProjectTask()) }
        let before = try Data(contentsOf: store.url)
        var ambiguous = project
        ambiguous.tasks = [task, task]
        try rejects("repeated task IDs inside the same project must not be saved") { try store.save([ambiguous], replacing: .file(before)) }
        try expect(try Data(contentsOf: store.url) == before, "invalid updates must preserve the original file")
        for malformed in [[ambiguous], [project, project]] {
            let input = try JSONEncoder().encode(malformed)
            try input.write(to: store.url)
            try rejects("ambiguous persisted identities must not be accepted") { _ = try store.load() }
            try expect(try Data(contentsOf: store.url) == input, "identity errors must not trigger automatic repair")
        }
        try Data("invalid json".utf8).write(to: store.url)
        try rejects("corrupt configuration must be reported") { _ = try store.load() }
        try expect(try Data(contentsOf: store.url) == Data("invalid json".utf8), "failed load does not overwrite configuration")
        print("PASS: configuration roundtrip, duplicate paths, symlink escape, corrupt data")
    }

    static func privateConfiguration(in workspace: URL) throws {
        let parent = workspace.appendingPathComponent("private-config")
        let store = ProjectStore(url: parent.appendingPathComponent("projects.json"))
        let originalMask = umask(mode_t(0o022)); defer { _ = umask(originalMask) }
        func mode(_ url: URL) throws -> Int? {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? NSNumber)?.intValue
        }
        let project = ManagedProject(name: "权限测试", directory: parent.path)
        let first = try store.save([project], replacing: .missing)
        try expect(try mode(store.url) == 0o600 && mode(parent) == 0o700, "new configuration must start private")
        // Simulate a legacy installation; a successful rewrite must harden the file but not change existing directory ACLs.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.url.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: parent.path)
        let second = try store.save([project], replacing: first)
        try expect(try mode(store.url) == 0o600 && mode(parent) == 0o750, "replacement keeps only the new inode private")
        let before = try Data(contentsOf: store.url)
        try expect(chflags(store.url.path, UInt32(UF_IMMUTABLE)) == 0, "inject temporary-file rename failure")
        defer { _ = chflags(store.url.path, 0) }
        try rejects("publishing over an immutable file must fail") { try store.save([], replacing: second) }
        try expect(try Data(contentsOf: store.url) == before && mode(store.url) == 0o600,
                   "failed publication leaves the durable archive unchanged")
        try expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["projects.json"],
                   "failed private publication removes its temporary file")
        print("PASS: owner-only new/replaced file, private new directory, failed rename leaves original bytes")
    }

    @MainActor
    static func staleWriter(in workspace: URL) throws {
        let store = ProjectStore(url: workspace.appendingPathComponent("snapshot-conflict/projects.json"))
        let first = ProjectManager(store: store), stale = ProjectManager(store: store)
        let a = ManagedProject(name: "进程一的项目", directory: workspace.path)
        let b = ManagedProject(name: "进程二的项目", directory: workspace.appendingPathComponent("snapshot-conflict").path)
        try first.save(a, replacing: nil)
        let durable = try Data(contentsOf: store.url)
        try rejects("a stale writer must not silently replace a newer file") { try stale.save(b, replacing: nil) }
        try expect(try Data(contentsOf: store.url) == durable, "conflict preserves the winner's exact bytes")
        stale.reload()
        try stale.save(b, replacing: nil)
        try expect(try store.load() == [a, b], "explicit reload makes a later edit safe")
        var current = a, oldDraft = a
        current.name = "更名"; oldDraft.name = "旧编辑窗"
        try stale.save(current, replacing: a)
        first.reload()
        try rejects("an editor opened before reload must not clobber another edit") { try first.save(oldDraft, replacing: a) }
        try expect(!first.remove(a) && (try? store.load()) == [current, b], "stale removal confirmation cannot delete the renamed project")
        // A decode failure after a concurrent external change must not become an empty successful save.
        let external = Data("external-invalid-bytes".utf8)
        try external.write(to: store.url, options: .atomic)
        try expect(!first.remove(current) && first.loadFailed, "a second process may replace the file before deletion")
        try expect(try Data(contentsOf: store.url) == external, "conflict must leave corrupt external bytes untouched")
        first.reload()
        try expect(first.loadFailed, "unreadable snapshots block writes until explicitly recovered")
        print("PASS: stale create, edit and remove preserve disk changes; reload enables safe retry")
    }

    static func writerFixture(in root: URL, name: String) throws {
        let store = ProjectStore(url: root.appendingPathComponent("race.json"))
        let initial = try store.snapshot()
        try Data().write(to: root.appendingPathComponent(name + ".ready"))
        let gate = root.appendingPathComponent("release"), deadline = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: gate.path) && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        try expect(FileManager.default.fileExists(atPath: gate.path), "writer fixture timed out waiting for its gate")
        let item = ManagedProject(name: name, directory: root.path)
        let won: Bool
        do { try store.save(initial.projects + [item], replacing: initial.revision); won = true }
        catch is ProjectStore.WriteConflict { won = false }
        try Data((won ? "won" : "rejected").utf8).write(to: root.appendingPathComponent(name + ".result"))
    }

    static func competingWriters(in workspace: URL) throws {
        let race = workspace.appendingPathComponent("concurrent")
        try FileManager.default.createDirectory(at: race, withIntermediateDirectories: true)
        var children: [Process] = []
        defer { for child in children where child.isRunning { child.terminate(); child.waitUntilExit() } }
        let names = (0..<6).map { "writer-\($0)" }
        for name in names {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--snapshot-writer", race.path, name]
            try child.run()
            children.append(child)
        }
        let deadline = Date().addingTimeInterval(8)
        func allReady() -> Bool { names.allSatisfy { FileManager.default.fileExists(atPath: race.appendingPathComponent($0 + ".ready").path) } }
        while !allReady() && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        try expect(allReady(), "all writers must hold the same durable snapshot before release")
        try Data().write(to: race.appendingPathComponent("release"))
        for child in children { child.waitUntilExit(); try expect(child.terminationStatus == 0, "writer fixture failed") }
        let winners = try names.filter { try String(contentsOf: race.appendingPathComponent($0 + ".result"), encoding: .utf8) == "won" }
        let durable = try ProjectStore(url: race.appendingPathComponent("race.json")).load()
        try expect(winners.count == 1 && durable.map(\.name) == winners, "exactly one process can replace a given revision")
        print("PASS: six independently launched writer processes share one commit point")
    }

    static func synchronization(in workspace: URL) throws {
        let remote = workspace.appendingPathComponent("远端.git")
        let first = workspace.appendingPathComponent("项目 一")
        let second = workspace.appendingPathComponent("项目 二")
        _ = try git(["init", "--bare", "--initial-branch=main", remote.path], at: workspace)
        _ = try git(["clone", remote.path, first.path], at: workspace)
        for directory in [first] {
            _ = try git(["config", "user.name", "DevRadar QA"], at: directory)
            _ = try git(["config", "user.email", "devradar-qa@example.invalid"], at: directory)
        }
        try Data("initial".utf8).write(to: first.appendingPathComponent("文件.txt"))
        _ = try git(["add", "."], at: first)
        _ = try git(["commit", "-m", "initial"], at: first)
        _ = try git(["push", "-u", "origin", "main"], at: first)
        _ = try git(["clone", remote.path, second.path], at: workspace)
        _ = try git(["config", "user.name", "DevRadar QA"], at: second)
        _ = try git(["config", "user.email", "devradar-qa@example.invalid"], at: second)

        let renamed = "改名\n# branch.head fake.txt"
        _ = try git(["mv", "文件.txt", renamed], at: first)
        try Data("untracked".utf8).write(to: first.appendingPathComponent("未跟踪\n空 格.txt"))
        let dirty = try ProjectGit.snapshot(at: first.path)
        try expect(dirty.changedFiles == 2 && dirty.branch == "main", "NUL parser handles rename and newline filenames")
        let target = try ProjectGit.target(at: first.path, action: .pull)
        try rejects("dirty worktree must block pull") {
            try ProjectGit.perform(.pull, target: target, at: first.path, cancellation: ProjectCancellation())
        }
        _ = try git(["add", "."], at: first)
        _ = try git(["commit", "-m", "rename"], at: first)
        try expect(try ProjectGit.snapshot(at: first.path).ahead == 1, "ahead commit count")
        try ProjectGit.perform(.push, target: ProjectGit.target(at: first.path, action: .push), at: first.path, cancellation: ProjectCancellation())
        try ProjectGit.perform(.fetch, target: ProjectGit.target(at: second.path, action: .fetch), at: second.path, cancellation: ProjectCancellation())
        try expect(try ProjectGit.snapshot(at: second.path).behind == 1, "fetch updates tracking state")
        try ProjectGit.perform(.pull, target: ProjectGit.target(at: second.path, action: .pull), at: second.path, cancellation: ProjectCancellation())
        try expect(try git(["rev-parse", "HEAD"], at: first) == git(["rev-parse", "HEAD"], at: second), "fast-forward updates exact commit")

        let staleTarget = try ProjectGit.target(at: second.path, action: .push)
        _ = try git(["config", "branch.main.merge", "refs/heads/other"], at: second)
        try rejects("changed target must be rejected") {
            try ProjectGit.perform(.push, target: staleTarget, at: second.path, cancellation: ProjectCancellation())
        }
        _ = try git(["config", "branch.main.merge", "refs/heads/main"], at: second)
        for (directory, name) in [(first, "远端变更"), (second, "本地变更")] {
            try Data(name.utf8).write(to: directory.appendingPathComponent(name))
            _ = try git(["add", "."], at: directory)
            _ = try git(["commit", "-m", name], at: directory)
        }
        try ProjectGit.perform(.push, target: ProjectGit.target(at: first.path, action: .push), at: first.path, cancellation: ProjectCancellation())
        let before = try git(["rev-parse", "HEAD"], at: second)
        try rejects("diverged branches must not merge automatically") {
            try ProjectGit.perform(.pull, target: ProjectGit.target(at: second.path, action: .pull), at: second.path, cancellation: ProjectCancellation())
        }
        try expect(try git(["rev-parse", "HEAD"], at: second) == before, "failed pull preserves local HEAD")
        try rejects("non-fast-forward push must fail without force") {
            try ProjectGit.perform(.push, target: ProjectGit.target(at: second.path, action: .push), at: second.path, cancellation: ProjectCancellation())
        }
        _ = try git(["checkout", "--detach"], at: second)
        try rejects("detached HEAD must not push") { _ = try ProjectGit.target(at: second.path, action: .push) }
        print("PASS: real bare remote, rename parsing, fetch/pull/push, dirty worktree, target changes, divergence, detached HEAD")
    }

    @MainActor
    static func terminationBoundary(in workspace: URL) throws {
        let delegate = DevRadarAppDelegate()
        var replies: [Bool] = []
        func request(_ confirm: Bool) -> NSApplication.TerminateReply {
            delegate.requestTermination(confirmStoppingWork: { confirm }, reply: { replies.append($0) })
        }
        func pump(until done: () -> Bool, seconds: TimeInterval = 5) {
            let end = Date().addingTimeInterval(seconds)
            while !done(), Date() < end {
                _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.02))
            }
        }
        try expect(request(true) == .terminateCancel, "do not terminate before application dependencies are wired")
        let manager = ProjectManager(store: ProjectStore(url: workspace.appendingPathComponent("quit-projects.json")))
        let unrelated = ProjectManager(store: ProjectStore(url: workspace.appendingPathComponent("other-projects.json")))
        let task = ProjectTask(name: "退出夹具", command: "/bin/sleep 20")
        let project = ManagedProject(name: "退出夹具", directory: workspace.path, tasks: [task])
        manager.start(task, in: project)
        unrelated.start(task, in: project)
        defer {
            manager.stopForQuit(); unrelated.stopForQuit()
            pump(until: { !manager.hasActiveWork && !unrelated.hasActiveWork })
        }
        var networkReady = false, attempts: [(Bool) -> Void] = []
        delegate.configureTermination(projects: manager, networkReady: { networkReady }) { attempts.append($0) }
        try expect(request(false) == .terminateCancel && attempts.isEmpty && !manager.isQuitting,
                   "canceling confirmation must leave projects and network alone")
        try expect(request(true) == .terminateLater && attempts.count == 1, "accepted shutdown starts network cleanup")
        try expect(request(true) == .terminateCancel && attempts.count == 1, "a second quit must not start another cleanup")
        attempts[0](false)
        try expect(replies.isEmpty, "a synchronous cleanup callback must not reply before AppKit enters its modal loop")
        pump(until: { replies == [false] })
        try expect(replies == [false] && !manager.isQuitting && manager.hasActiveWork, "failed cleanup cancels quit without stopping projects")
        try expect(request(true) == .terminateLater && attempts.count == 2, "a failed shutdown is retryable")
        attempts[0](true)
        pump(until: { false }, seconds: 0.1)
        try expect(!manager.isQuitting && replies == [false], "stale callback from the rejected attempt cannot stop the next one")
        attempts[1](true)
        pump(until: { manager.isQuitting && !manager.hasActiveWork })
        try expect(manager.isQuitting && !manager.hasActiveWork && unrelated.hasActiveWork && replies == [false],
                   "stop exactly the injected manager, but keep waiting for the network")
        networkReady = true
        pump(until: { replies.count == 2 })
        try expect(replies == [false, true] && !unrelated.isQuitting, "successful modal shutdown replies exactly once when all work drains")
        print("PASS: application quit injection, cancellation, save failure, stale completion, retry and readiness in AppKit modal mode")
    }

    @MainActor
    static func projectScopedTasks(in workspace: URL) async throws {
        let store = ProjectStore(url: workspace.appendingPathComponent("shared-task-ids.json"))
        let a = ProjectTask(name: "任务 A", command: "/bin/sleep 20")
        var b = a
        b.name = "任务 B"; b.command = "/bin/sleep 21"
        let dirA = workspace.appendingPathComponent("项目甲"), dirB = workspace.appendingPathComponent("项目乙")
        for dir in [dirA, dirB] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let first = ManagedProject(name: "甲", directory: dirA.path, tasks: [a])
        let second = ManagedProject(name: "乙", directory: dirB.path, tasks: [b])
        try store.save([first, second], replacing: .missing)
        let manager = ProjectManager(store: store)
        defer { manager.stopForQuit() }
        try expect(!manager.loadFailed && manager.projects == [first, second], "load legacy cross-project repeated task UUIDs without rewriting them")
        manager.start(a, in: first)
        guard let one = manager.run(for: a, in: first) else { throw ProjectError.message("first run missing") }
        manager.start(b, in: second)
        guard let two = manager.run(for: b, in: second) else { throw ProjectError.message("second run missing") }
        try expect(one.id != two.id && one.taskKey != two.taskKey && one.projectID == first.id && two.projectID == second.id,
                   "rows in two different projects must never point to the same run even with repeated task UUIDs")
        one.stop()
        let end = Date().addingTimeInterval(5)
        while one.phase.isActive && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        try expect(!manager.isBusy(first) && manager.isBusy(second) && two.phase.canStop,
                   "stopping project A leaves B active")
        try expect(manager.remove(first) && manager.run(for: b, in: second)?.id == two.id, "removing A must keep B's run and logs")
        manager.stopForQuit()
        let stopEnd = Date().addingTimeInterval(5)
        while manager.hasActiveWork && Date() < stopEnd { try await Task.sleep(nanoseconds: 20_000_000) }
        try expect(!manager.hasActiveWork, "scoped test processes must finish")
        print("PASS: repeated task IDs in separate projects have isolated launch, stop, and removal")
    }

    static func phaseTransitions() throws {
        var phase = ProjectRunPhase.starting
        try expect(phase.isActive && phase.canStop && phase.label == "启动中", "starting is active and cancellable")
        phase.requestStop()
        phase.didStart()
        try expect(phase == .stopping && phase.isActive && !phase.canStop && phase.label == "停止中",
                   "a late start must not undo a requested stop")
        phase.finish(.stopped)
        phase.requestStop()
        phase.didStart()
        phase.finish(.exited(0))
        try expect(phase == .finished(.stopped) && !phase.isActive && !phase.canStop, "terminal state is immutable")
        phase = .starting
        phase.didStart()
        try expect(phase == .running && phase.label == "运行中", "started callback makes the task running")
        phase.finish(.exited(7))
        try expect(phase.label == "失败，退出码 7", "unsuccessful exit code is preserved")
        print("PASS: task phase transitions, stale callbacks and authoritative labels")
    }

    @MainActor
    static func lifecycle(in workspace: URL) async throws {
        let store = ProjectStore(url: workspace.appendingPathComponent("生命周期/projects.json"))
        let manager = ProjectManager(store: store)
        let task = ProjectTask(name: "持续运行", command: "/bin/sleep 30")
        let secondTask = ProjectTask(name: "独立运行", command: "/bin/sleep 31")
        let fastTask = ProjectTask(name: "快速退出", command: "exit 7")
        let project = ManagedProject(name: "任务生命周期", directory: workspace.path, tasks: [task, secondTask, fastTask])
        try manager.save(project, replacing: nil)
        manager.start(task, in: project)
        guard let run = manager.run(for: task, in: project) else { throw ProjectError.message("run was not created") }
        try expect(run.phase == .starting, "the panel and log initially read starting from the same run")

        manager.start(task, in: project)
        try expect(manager.run(for: task, in: project)?.id == run.id, "duplicate launch retains the original run")
        manager.start(secondTask, in: project)
        guard let secondRun = manager.run(for: secondTask, in: project) else { throw ProjectError.message("second run was not created") }
        defer { manager.stopForQuit() }
        try expect(secondRun.id != run.id && run.phase.isActive && secondRun.phase.isActive, "multiple tasks in the same project run independently")
        run.stop()
        try expect(run.phase == .stopping && manager.hasActiveWork, "a stop request remains active until the process finishes")
        let stopDeadline = Date().addingTimeInterval(5)
        while run.phase.isActive && Date() < stopDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try expect(!run.phase.isActive && run.phase == .finished(.stopped) && secondRun.phase.isActive && secondRun.phase.canStop,
                   "stopping one task leaves the other task running")
        manager.start(fastTask, in: project)
        guard let fastRun = manager.run(for: fastTask, in: project) else { throw ProjectError.message("quick run was not created") }
        let fastDeadline = Date().addingTimeInterval(5)
        while fastRun.phase.isActive && Date() < fastDeadline { try await Task.sleep(nanoseconds: 20_000_000) }
        fastRun.stop()
        try expect(fastRun.phase == .finished(.exited(7)), "a late stop preserves an actual nonzero exit")
        try rejects("running project cannot be edited") { try manager.save(project, replacing: project) }
        manager.stopForQuit()
        let deadline = Date().addingTimeInterval(5)
        while manager.hasActiveWork && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        try expect(!manager.hasActiveWork && run.phase == .finished(.stopped) && secondRun.phase == .finished(.stopped), "quit cancels queued or running work and converges")
        run.stop()
        try expect(!run.phase.isActive && run.phase == .finished(.stopped), "late stop must not replace an already completed outcome")
        manager.start(task, in: project)
        try expect(manager.run(for: task, in: project)?.id == run.id, "quitting prevents new runs")
        let log = ProjectLog()
        log.append(Data(repeating: 65, count: 150_000))
        try expect(log.text.hasPrefix("仅保留最近") && log.text.count < 132_000, "display log retention is bounded")
        let staleStore = ProjectStore(url: workspace.appendingPathComponent("失效项目/projects.json"))
        let staleProject = ManagedProject(name: "目录已失效", directory: workspace.appendingPathComponent("不存在").path)
        try staleStore.save([staleProject], replacing: .missing)
        let staleManager = ProjectManager(store: staleStore)
        try expect(staleManager.remove(staleProject), "a project with a missing directory must remain removable")
        try expect(try staleStore.load().isEmpty, "removing a project only deletes its configuration")
        try Data("broken".utf8).write(to: store.url)
        let broken = ProjectManager(store: store)
        try expect(broken.loadFailed, "load failure is exposed")
        try rejects("load failure must block overwriting stored projects") { try broken.save(project, replacing: nil) }
        try expect(try Data(contentsOf: store.url) == Data("broken".utf8), "failed load preserves source file")
        print("PASS: duplicate launch, edit guard, quit lifecycle, log limit, failed-load write protection")
    }

    static func execution(in workspace: URL) throws {
        let result = try ProjectCommand.run(executable: "/bin/zsh", arguments: ["-lc", "pwd; printf '错误输出' >&2"], directory: workspace.path)
        try expect(result.exitCode == 0 && String(decoding: result.output, as: UTF8.self).contains(workspace.path), "working directory with unicode and spaces")
        try expect(String(decoding: result.errorOutput, as: UTF8.self) == "错误输出", "stderr retained separately")
        let failed = try ProjectCommand.run(executable: "/bin/zsh", arguments: ["-c", "exit 7"], directory: workspace.path)
        try expect(failed.exitCode == 7, "failure exit code retained")
        let timeout = try ProjectCommand.run(executable: "/bin/sleep", arguments: ["10"], directory: workspace.path, timeout: 0.15)
        try expect(timeout.timedOut, "long commands time out")
        let cancellation = ProjectCancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { cancellation.cancel() }
        let stopped = try ProjectCommand.run(executable: "/bin/zsh",
            arguments: ["-c", "sleep 30 & child=$!; printf '%s' $child > child.pid; wait"],
            directory: workspace.path, timeout: 3, cancellation: cancellation)
        let childText = try String(contentsOf: workspace.appendingPathComponent("child.pid"), encoding: .utf8)
        guard let child = Int32(childText) else { throw ProjectError.message("missing child PID") }
        for _ in 0..<50 { if kill(child, 0) == -1 { break }; usleep(20_000) }
        try expect(stopped.cancelled && kill(child, 0) == -1 && errno == ESRCH, "cancellation also stops child process")
        let large = try ProjectCommand.run(executable: "/bin/zsh", arguments: ["-c", "head -c 1200000 /dev/zero"], directory: workspace.path)
        try expect(large.truncated && large.output.count == 1_048_576, "output retention is bounded")
        print("PASS: real shell, stderr, exit status, timeout, child cleanup, bounded output")
    }
}
