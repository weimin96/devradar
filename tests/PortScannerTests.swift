import Foundation

@main
struct PortScannerTests {
    static func main() throws {
        func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
            guard condition() else { throw NSError(domain: "PortScannerChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: label]) }
        }

        func listing(_ status: Int32, _ output: String, _ error: String = "", timeout: Bool = false, truncated: Bool = false) -> ProjectCommandResult {
            .init(output: Data(output.utf8), errorOutput: Data(error.utf8), exitCode: status, cancelled: false, timedOut: timeout, truncated: truncated)
        }
        let noMatches = try PortScanner.listeners(listing(1, ""), excludingPIDs: [])
        try check(noMatches.isEmpty, "lsof no-match is authoritative empty")
        for failed in [listing(1, "", "permission denied"), listing(0, "", timeout: true), listing(0, "", truncated: true),
                       listing(3, ""), listing(0, "p5\nctest\nnmalformed")] {
            var rejected = false
            do { _ = try PortScanner.listeners(failed, excludingPIDs: []) } catch { rejected = true }
            try check(rejected, "incomplete scan is never an empty list")
        }
        let record = "p10\ncperson one\ntIPv4\nn127.0.0.1:4321\ntIPv6\nn[::1]:4321\np11\ncother\ntIPv4\nn192.0.2.1:4321\n"
        let local = try PortScanner.listeners(listing(0, record), excludingPIDs: [])
        try check(local.count == 2 && local.contains { $0.pid == 10 && $0.processName == "person one" && $0.allowsLoopbackProbe }
                  && local.contains { $0.pid == 11 && !$0.allowsLoopbackProbe }, "same port/different PID survives; dual-stack rows coalesce")
        let c1 = String(repeating: "a", count: 64), c2 = String(repeating: "b", count: 64)
        func container(_ id: String, _ hosts: [String]) -> [String: Any] {
            ["Id": id, "Name": "/test", "Config": [:], "NetworkSettings": ["Ports": ["80/tcp": hosts.map { ["HostIp": $0, "HostPort": "4321"] }]]]
        }
        let docker = try PortScanner.parseDockerPorts(JSONSerialization.data(withJSONObject: [container(c1, ["127.0.0.1", "::1"]), container(c2, ["192.0.2.1"])]))
        try check(docker.count == 2 && docker.contains { $0.containerID == c1 && $0.allowsLoopbackProbe }
                  && docker.contains { $0.containerID == c2 && !$0.allowsLoopbackProbe }, "Docker may publish one port for different owners")
        try check(!PortScanner.isDockerPortForwarder("/usr/bin/node") && PortScanner.isDockerPortForwarder("/Applications/Docker.app/Contents/MacOS/com.docker.backend"),
                  "a same-number host listener is not itself a Docker port forwarder")
        for host in ["unix:///tmp/fixture.sock", "tcp://127.0.0.1:2375", "tcp://[::1]:2376"] {
            try check(PortScanner.isLocalDockerHost(host), "explicit local Docker engine")
        }
        for host in ["unix://remote/tmp/sock", "ssh://machine", "tcp://192.0.2.1:2375", "tcp://127.0.0.1:0"] {
            try check(!PortScanner.isLocalDockerHost(host), "remote or ambiguous engine must not be used")
        }
        try check(ProcessIdentity.read(pid: Int.max) == nil && ProcessIdentity.read(pid: -1) == nil,
                  "invalid PID is rejected before conversion to Darwin pid_t")
        let repository = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".devradar-port-checks-\(UUID().uuidString)/产品/model-manager")
        let backend = repository.appendingPathComponent("backend")
        let frontend = repository.appendingPathComponent("frontend")
        try FileManager.default.createDirectory(at: backend, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: frontend, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repository.deletingLastPathComponent().deletingLastPathComponent()) }
        try Data().write(to: backend.appendingPathComponent("pom.xml"))
        try Data().write(to: frontend.appendingPathComponent("package.json"))
        try Data().write(to: repository.appendingPathComponent(".git"))

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        process.currentDirectoryURL = backend
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        setenv("LC_ALL", "C", 1)
        try check(PortScanner.workingDirectory(for: Int(process.processIdentifier)) == backend.path,
              "C locale must preserve Chinese working directory")
        try check(PortScanner.projectDirectory(from: backend.path) == backend.path,
              "backend module remains the service directory")
        try check(PortScanner.projectDirectory(from: frontend.path) == frontend.path,
              "frontend module remains the service directory")
        try check(PortScanner.projectRootDirectory(from: backend.path) == repository.path,
                  "backend groups under repository root with git file")
        try check(PortScanner.projectRootDirectory(from: frontend.path) == repository.path,
                  "frontend groups under the same repository")
        try FileManager.default.removeItem(at: repository.appendingPathComponent(".git"))
        try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: false)
        try check(PortScanner.projectRootDirectory(from: backend.path) == repository.path,
                  "regular repository git directory is recognized")
        try FileManager.default.removeItem(at: repository.appendingPathComponent(".git"))
        try check(PortScanner.projectRootDirectory(from: backend.path) == backend.path,
                  "standalone module keeps its own directory")
        try check(PortScanner.projectRootDirectory(from: nil) == nil, "unknown root remains unknown")
        let listener = Process()
        let ready = Pipe()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        listener.arguments = ["-u", "-c", "import socket,time; s=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(); print(s.getsockname()[1],flush=True); time.sleep(30)"]
        listener.standardOutput = ready
        try listener.run()
        defer { if listener.isRunning { listener.terminate(); listener.waitUntilExit() } }
        var line = Data()
        while let byte = try ready.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte[0] != 10 { line.append(byte) }
        guard let number = Int(String(decoding: line, as: UTF8.self)),
              let identity = ProcessIdentity.read(pid: Int(listener.processIdentifier)) else {
            throw PortScannerError.commandFailed("验证服务未就绪")
        }
        func snapshot(pid: Int, port: Int, identity: ProcessIdentity?) -> PortInfo {
            PortInfo(port: port, processName: "python3", pid: pid, directory: nil, command: nil,
                executable: identity?.executable, projectDirectory: nil, projectRootDirectory: nil,
                projectName: nil, serviceName: nil, containerID: nil, containerName: nil,
                composeProject: nil, composeService: nil, cpuPercent: nil, memoryBytes: nil,
                uptimeSeconds: nil, processIdentity: identity)
        }
        let pid = Int(listener.processIdentifier)
        let firstSnapshot = snapshot(pid: pid, port: number, identity: identity)
        try check(firstSnapshot.id == snapshot(pid: pid, port: number, identity: identity).id,
                  "重复扫描同一监听端口时必须保持稳定行标识")
        try check(firstSnapshot.id != snapshot(pid: pid, port: number == 65535 ? 65534 : number + 1, identity: identity).id,
                  "不同监听端口必须使用不同行标识")
        let stale = ProcessIdentity(executable: identity.executable, startedAtSeconds: identity.startedAtSeconds + 1,
                                    startedAtMicroseconds: identity.startedAtMicroseconds)
        try check(firstSnapshot.id != snapshot(pid: pid, port: number, identity: stale).id, "reused PID gets a new row identity")
        for port in [snapshot(pid: pid, port: number, identity: nil),
                     snapshot(pid: pid, port: number, identity: stale),
                     snapshot(pid: pid, port: number == 65535 ? 65534 : number + 1, identity: identity)] {
            do {
                try PortScanner().stop(port, mode: .terminate)
                throw NSError(domain: "PortScannerChecks", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "身份或端口不匹配时必须拒绝停止"])
            } catch is PortScannerError {}
        }
        try check(listener.isRunning, "被拒绝的停止操作不得影响现有服务")
        try PortScanner().stop(snapshot(pid: pid, port: number, identity: identity), mode: .force)
        listener.waitUntilExit()
        try check(!listener.isRunning, "身份和端口一致的服务可以停止")
        print("PortScannerTests: 路径识别、进程身份、端口归属及真实服务停止验证通过")
    }
}
