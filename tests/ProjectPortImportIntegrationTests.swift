import Foundation

@main
struct ProjectPortImportIntegrationTests {
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ProjectError.message(message) }
    }

    @MainActor
    static func main() throws {
        let fm = FileManager.default
        // PortScanner intentionally excludes /private and /var. Use a disposable development
        // directory in the home folder; do not inspect or write the application's project store.
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".devradar-import-e2e-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".git"))
        try Data("""
            import json, socket, sys, time
            sockets = [socket.socket() for _ in range(int(sys.argv[1]))]
            for sock in sockets:
                sock.bind(("127.0.0.1", 0))
                sock.listen()
            with open("ports.json", "w") as output:
                json.dump([s.getsockname()[1] for s in sockets], output)
            time.sleep(45)
            """.utf8).write(to: root.appendingPathComponent("listener.py"))

        var children: [Process] = []
        defer {
            for child in children where child.isRunning { child.terminate(); child.waitUntilExit() }
        }
        func start(_ module: String, count: Int) throws -> (pid: Int, ports: [Int]) {
            let cwd = root.appendingPathComponent(module)
            try fm.createDirectory(at: cwd, withIntermediateDirectories: false)
            try Data().write(to: cwd.appendingPathComponent("pyproject.toml"))
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["../listener.py", String(count)]
            child.currentDirectoryURL = cwd
            try child.run()
            children.append(child)
            let ready = cwd.appendingPathComponent("ports.json")
            for _ in 0..<200 where child.isRunning {
                if let data = try? Data(contentsOf: ready),
                   let ports = try? JSONDecoder().decode([Int].self, from: data), ports.count == count {
                    return (Int(child.processIdentifier), ports)
                }
                Thread.sleep(forTimeInterval: 0.025)
            }
            throw ProjectError.message("Test listener did not become ready: \(module)")
        }

        let api = try start("backend", count: 2), web = try start("frontend", count: 1)
        let scanner = PortScanner()
        try require(scanner.fetchPorts(localPIDs: []).isEmpty, "Empty PID scope must not discover anything")
        let onlyAPI = try scanner.fetchPorts(localPIDs: [api.pid])
        try require(onlyAPI.count == 2 && onlyAPI.allSatisfy { $0.pid == api.pid },
                    "Scoped scan should omit even another fixture's listening process")
        let rows = try scanner.fetchPorts(localPIDs: [api.pid, web.pid])
        try require(rows.count == 3, "Expected exactly 3 discovered listening sockets")
        func row(_ number: Int, owner: Int) throws -> PortInfo {
            guard let row = rows.first(where: { $0.port == number && $0.pid == owner }),
                  row.processIdentity != nil, row.projectRootDirectory == root.path else {
                throw ProjectError.message("Scanner lost the listener identity or its repository")
            }
            return row
        }
        let store = ProjectStore(url: root.appendingPathComponent("state/projects.json"))
        let first = try ProjectPortImport(port: row(api.ports[0], owner: api.pid), existing: store.load()).project
        try require(first.tasks.map(\.directory) == ["backend"] && first.tasks[0].command.contains("listener.py"),
                    "Collecting a single row must not add the sibling service")
        try require(!fm.fileExists(atPath: store.url.path), "Preview must not save")
        try ProjectStore.validate(first, among: [])
        let firstRevision = try store.save([first], replacing: .missing)
        let duplicate = try ProjectPortImport(port: row(api.ports[1], owner: api.pid), existing: store.load()).project
        try require(duplicate == first, "Same process listening twice should not duplicate its startup task")
        let second = try ProjectPortImport(port: row(web.ports[0], owner: web.pid), existing: store.load()).project
        try require(second.id == first.id && second.tasks.map(\.directory) == ["backend", "frontend"]
                    && second.tasks[0] == first.tasks[0] && second.tasks[0].command != second.tasks[1].command,
                    "A second selected module must append to the same saved project")
        try ProjectStore.validate(second, among: store.load())
        try store.save([second], replacing: firstRevision)
        try require(try store.load() == [second], "Saved module commands and identities must survive reload")
        print("ProjectPortImportIntegration: 2 real loopback processes, 3 listening sockets, scoped discovery, preview, save, deduplication and reload passed")
    }
}
