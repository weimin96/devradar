import Darwin
import Foundation

@main
struct ProjectPortImportTests {
    static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProjectError.message(message) }
    }

    @MainActor
    static func main() throws {
        let executable = "/opt/runtime/python3"
        let arguments = ["python3", "-c", "print('中文 $HOME `id`')", "", "路径 有空格"]
        var count = Int32(arguments.count)
        var bytes = withUnsafeBytes(of: &count) { Array($0) }
        bytes += Array(executable.utf8) + [0, 0]
        bytes += arguments.flatMap { Array($0.utf8) + [0] }
        bytes += Array("PRIVATE_ENV=not-an-argument".utf8) + [0]
        try expect(ProjectPortImport.parseArguments(bytes, executable: executable) == arguments,
                   "argv boundaries, Unicode and empty arguments survive; environment excluded")
        try expect(ProjectPortImport.parseArguments(bytes, executable: "/different/process") == nil, "changed executable is rejected")
        try expect(ProjectPortImport.parseArguments(Array(bytes.prefix(6)), executable: executable) == nil, "truncated data is rejected")

        guard let command = ProjectPortImport.command(arguments: arguments, executable: executable) else {
            throw ProjectError.message("Python arguments should be importable")
        }
        let output = try ProjectCommand.run(executable: "/bin/zsh", arguments: ["-c", "set -- " + command + "; printf '%s\\0' \"$@\""],
                                            directory: "/tmp").checked()
        let actual = output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
        try expect(actual == [executable] + arguments.dropFirst(), "shell quoting preserves literal arguments without expansion")
        try expect(ProjectPortImport.command(arguments: ["java", "com.company.Application"], executable: "/runtime/java") == nil,
                   "IDE Java command is not guessed")
        try expect(ProjectPortImport.command(arguments: ["java", "@/args"], executable: "/runtime/java") == nil,
                   "argument files are not persisted")
        try expect(ProjectPortImport.command(arguments: ["java", "-jar", "service.jar"], executable: "/runtime/java") != nil,
                   "direct Java jar command can be reviewed")
        try expect(ProjectPortImport.command(arguments: ["node", "/private/var/folders/cache/script.js"], executable: "/runtime/node") == nil,
                   "temporary launch paths are not persisted")
        var project = ManagedProject(name: "已有名称", directory: "/tmp", tasks: [ProjectTask(name: "已有任务", command: "pwd")])
        let original = project
        let task = ProjectTask(name: "前端", command: "node app.js", directory: "frontend")
        try expect(ProjectPortImport.append(task, to: &project), "new task is appended")
        try expect(!ProjectPortImport.append(task, to: &project), "repeated task is not appended")
        var equivalent = task
        equivalent.directory = "./frontend"
        try expect(!ProjectPortImport.append(equivalent, to: &project), "equivalent relative directory does not duplicate a task")
        try expect(project.id == original.id && project.name == original.name && project.tasks.first == original.tasks.first,
                   "existing project identity and tasks are preserved")
        func container(directory: String?) -> PortInfo {
            PortInfo(port: 3000, processName: "docker", pid: 0, directory: directory, command: nil,
                     executable: nil, projectDirectory: directory, projectRootDirectory: directory,
                     projectName: "扫描名称", serviceName: nil, containerID: "container", containerName: nil,
                     composeProject: nil, composeService: nil, cpuPercent: nil, memoryBytes: nil, uptimeSeconds: nil)
        }
        let draft = try ProjectPortImport(port: container(directory: "/tmp/."), existing: [project])
        try expect(draft.project == project && draft.note.contains("未生成任务"), "canonical directory reuses saved project without inventing a Docker task")
        let unknown = try ProjectPortImport(port: container(directory: nil), existing: [project])
        try expect(unknown.project.directory.isEmpty && unknown.project.tasks.isEmpty && unknown.note.contains("手动选择"),
                   "unknown directory requires selection instead of guessing a project")
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("DevRadar 收藏验证 \(UUID())")
        let module = workspace.appendingPathComponent("backend")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let readyFile = workspace.appendingPathComponent("backend.ready")
        func waitUntilReady(_ file: URL, process: Process) throws {
            let deadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: file.path), process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            try expect(FileManager.default.fileExists(atPath: file.path), "验证进程未能就绪")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import os,pathlib,socket,time; ss=[socket.socket(),socket.socket()]; [(s.bind(('127.0.0.1',0)),s.listen()) for s in ss]; pathlib.Path(os.environ['DEVRADAR_READY']).write_text(' '.join(str(s.getsockname()[1]) for s in ss)); time.sleep(30)"]
        process.environment = ProcessInfo.processInfo.environment.merging(["DEVRADAR_READY": readyFile.path]) { _, value in value }
        process.currentDirectoryURL = module
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        try waitUntilReady(readyFile, process: process)
        func port(_ number: Int, owner: Process, directory: URL) throws -> PortInfo {
            let pid = Int(owner.processIdentifier)
            guard let identity = ProcessIdentity.read(pid: pid) else { throw ProjectError.message("无法读取验证进程身份") }
            return PortInfo(port: number, processName: "python3", pid: pid, directory: directory.path,
                            command: PortScanner.currentCommand(for: pid), executable: identity.executable, projectDirectory: directory.path,
                            projectRootDirectory: workspace.path, projectName: "收藏验证", serviceName: nil,
                            containerID: nil, containerName: nil, composeProject: nil, composeService: nil,
                            cpuPercent: nil, memoryBytes: nil, uptimeSeconds: nil, processIdentity: identity)
        }
        let backendNumbers = try String(contentsOf: readyFile, encoding: .utf8).split(separator: " ").compactMap { Int($0) }
        try expect(backendNumbers.count == 2, "two fixture listeners ready")
        let backendPort = try port(backendNumbers[0], owner: process, directory: module)
        let changed = PortInfo(port: backendPort.port, processName: "python3", pid: backendPort.pid,
                               directory: module.path, command: "old command", executable: backendPort.executable,
                               projectDirectory: module.path, projectRootDirectory: workspace.path, projectName: nil,
                               serviceName: nil, containerID: nil, containerName: nil, composeProject: nil,
                               composeService: nil, cpuPercent: nil, memoryBytes: nil, uptimeSeconds: nil,
                               processIdentity: backendPort.processIdentity)
        try expect(try ProjectPortImport(port: changed, existing: []).project.tasks.isEmpty,
                   "a changed command is not silently persisted under the old observation")
        let sameName = ManagedProject(name: "收藏验证", directory: "/tmp")
        let collected = try ProjectPortImport(port: backendPort, existing: [sameName])
        try expect(collected.project.id != sameName.id && collected.project.directory == workspace.resolvingSymlinksInPath().path
                   && collected.project.name == "收藏验证", "different directories with the same name remain separate")
        try expect(collected.project.tasks.count == 1 && collected.project.tasks[0].command.contains("time.sleep(30)"),
                   "only the selected process is collected")
        try expect(collected.project.tasks.first?.directory == "backend", "task retains relative working directory")
        var saved = collected.project
        saved.name = "自定义项目名"
        let repeated = try ProjectPortImport(port: port(backendNumbers[1], owner: process, directory: module), existing: [saved])
        try expect(repeated.project == saved && repeated.note.contains("未重复添加"),
                   "another port of the same process preserves project identity, custom name and task")
        var stale = backendPort
        stale.processIdentity = ProcessIdentity(executable: backendPort.executable!, startedAtSeconds: 0, startedAtMicroseconds: 0)
        try expect(try ProjectPortImport(port: stale, existing: []).project.tasks.isEmpty,
                   "a reused PID with the same executable and directory must not supply a command")
        let frontend = workspace.appendingPathComponent("frontend")
        try FileManager.default.createDirectory(at: frontend, withIntermediateDirectories: true)
        let frontendProcess = Process()
        frontendProcess.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let frontendReady = workspace.appendingPathComponent("frontend.ready")
        frontendProcess.arguments = ["-c", "import os,pathlib,socket,time; ss=[socket.socket(),socket.socket()]; [(s.bind(('127.0.0.1',0)),s.listen()) for s in ss]; pathlib.Path(os.environ['DEVRADAR_READY']).write_text(' '.join(str(s.getsockname()[1]) for s in ss)); time.sleep(31)"]
        frontendProcess.environment = ProcessInfo.processInfo.environment.merging(["DEVRADAR_READY": frontendReady.path]) { _, value in value }
        frontendProcess.currentDirectoryURL = frontend
        try frontendProcess.run()
        defer { if frontendProcess.isRunning { frontendProcess.terminate(); frontendProcess.waitUntilExit() } }
        try waitUntilReady(frontendReady, process: frontendProcess)
        let frontendNumbers = try String(contentsOf: frontendReady, encoding: .utf8).split(separator: " ").compactMap { Int($0) }
        try expect(frontendNumbers.count == 2, "frontend listeners ready")
        let frontendPort = try port(frontendNumbers[0], owner: frontendProcess, directory: frontend)
        let stalePort = try port(frontendNumbers[0], owner: process, directory: module)
        try expect(try ProjectPortImport(port: stalePort, existing: []).project.tasks.isEmpty,
                   "a still-live process cannot donate a command for a listener it does not own")
        let frontendOnly = try ProjectPortImport(port: frontendPort, existing: [])
        try expect(frontendOnly.project.tasks.map(\.directory) == ["frontend"], "a sibling process is not imported automatically")
        let multiple = try ProjectPortImport(port: frontendPort, existing: [sameName, saved])
        try expect(multiple.project.id == saved.id && multiple.project.name == saved.name
                   && multiple.project.tasks.count == 2 && multiple.project.tasks.first == saved.tasks.first,
                   "collecting another module appends its task to the same project without replacing an existing task")
        try expect(multiple.project.tasks.map(\.directory) == ["backend", "frontend"], "each imported command keeps its own module directory")
        try expect(multiple.project.tasks[0].command != multiple.project.tasks[1].command && multiple.project.tasks[1].command.contains("time.sleep(31)"),
                   "distinct recognized arguments reach the corresponding task")
        let multipleAgain = try ProjectPortImport(port: backendPort, existing: [multiple.project])
        try expect(multipleAgain.project == multiple.project, "repeated collection keeps all existing tasks")
        let store = ProjectStore(url: workspace.appendingPathComponent("projects.json"))
        try expect(!FileManager.default.fileExists(atPath: store.url.path), "preview does not persist configuration")
        try ProjectStore.validate(multiple.project, among: [])
        try store.save([multiple.project], replacing: .missing)
        try expect(try store.load() == [multiple.project], "all recognized commands survive confirmation and reload")
        process.terminate(); process.waitUntilExit()
        let exited = try ProjectPortImport(port: backendPort, existing: [])
        try expect(exited.project.tasks.isEmpty && exited.note.contains("未生成任务"), "exited process is explicitly reported")
        print("ProjectPortImport: argument parsing, shell quoting, single process selection, project grouping and deduplication passed")
    }
}
