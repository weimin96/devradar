import Darwin
import Foundation

public struct PortInfo: Identifiable, Hashable, Sendable {
    private static let nodeExecutables: Set<String> = ["node", "nodejs", "npm", "npx", "pnpm", "yarn", "yarnpkg", "bun", "bunx"]
    private static let frameworkExecutables: Set<String> = [
        "vite", "vite.js", "vite.mjs", "next", "next.js", "next.mjs",
        "nuxt", "nuxt.js", "nuxt.mjs", "nuxi", "nuxi.js", "nuxi.mjs",
    ]
    private static let javaExecutables: Set<String> = ["java", "javaw", "gradle", "gradlew", "mvn", "mvnw", "maven"]

    // Port scanning replaces the whole collection every few seconds. Keep the
    // identity tied to the listening endpoint instead of allocating a new UUID
    // on each scan, so SwiftUI reuses the row and preserves hover/scroll state.
    public var id: String {
        if let containerID {
            return "container:\(containerID):\(port)"
        }
        if let identity = processIdentity {
            return "pid:\(pid):\(identity.startedAtSeconds).\(identity.startedAtMicroseconds):\(port)"
        }
        return "pid:\(pid):\(port)"
    }
    public let port: Int
    public let processName: String
    public let pid: Int
    public let directory: String?
    public let command: String?
    public let executable: String?
    public let projectDirectory: String?
    public let projectRootDirectory: String?
    public let projectName: String?
    public let serviceName: String?
    public let containerID: String?
    public let containerName: String?
    public let composeProject: String?
    public let composeService: String?
    public let cpuPercent: Double?
    public let memoryBytes: UInt64?
    public let uptimeSeconds: Int?
    public var processIdentity: ProcessIdentity? = nil
    var allowsLoopbackProbe = true

    public var isDevelopmentService: Bool {
        projectDirectory != nil || containerID != nil
    }

    public var runtimeName: String {
        if containerID != nil {
            return "Docker"
        }

        let executableName = Self.commandName(executable) ?? commandNames.first ?? processName
        let normalizedExecutableName = executableName.lowercased()
        let isNodeProcess = Self.nodeExecutables.contains(normalizedExecutableName)
        let isNodeToolProcess = isNodeProcess || Self.frameworkExecutables.contains(normalizedExecutableName)
        let isPythonProcess = normalizedExecutableName.hasPrefix("python")
        let isJavaProcess = Self.javaExecutables.contains(normalizedExecutableName)

        if serviceName != nil && isJavaProcess {
            return "Spring Boot"
        }

        if isNodeToolProcess && commandHasName(["vite", "vite.js", "vite.mjs"], executableName: normalizedExecutableName) {
            return "Vite"
        }
        if isNodeToolProcess && commandHasName(["next", "next.js", "next.mjs"], executableName: normalizedExecutableName) {
            return "Next.js"
        }
        if isNodeToolProcess && commandHasName(
            ["nuxt", "nuxt.js", "nuxt.mjs", "nuxi", "nuxi.js", "nuxi.mjs"],
            executableName: normalizedExecutableName
        ) {
            return "Nuxt"
        }

        if (isPythonProcess || normalizedExecutableName == "uvicorn"),
           commandHasName(["uvicorn"], executableName: normalizedExecutableName) {
            return "Uvicorn"
        }
        if (isPythonProcess || normalizedExecutableName == "gunicorn"),
           commandHasName(["gunicorn"], executableName: normalizedExecutableName) {
            return "Gunicorn"
        }
        if (isPythonProcess || normalizedExecutableName == "flask"),
           commandHasName(["flask"], executableName: normalizedExecutableName) {
            return "Flask"
        }

        if isJavaProcess {
            return "Java"
        }
        if isNodeProcess {
            return "Node"
        }
        if isPythonProcess {
            return "Python"
        }
        if normalizedExecutableName == "ruby" || normalizedExecutableName == "rails" {
            return "Ruby"
        }
        return executableName
    }

    private var commandNames: [String] {
        guard let command else { return [] }
        // Match argument basenames so a parent directory such as ~/.nvm/versions/node
        // cannot classify an unrelated executable as Node.
        return command.split(whereSeparator: { $0.isWhitespace }).map { token in
            Self.commandName(String(token)) ?? String(token).lowercased()
        }
    }

    private func commandHasName(_ names: Set<String>, executableName: String) -> Bool {
        names.contains(executableName) || commandNames.contains { names.contains($0) }
    }

    private static func commandName(_ value: String?) -> String? {
        guard let value else { return nil }
        let token = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !token.isEmpty else { return nil }
        return URL(fileURLWithPath: token).lastPathComponent.lowercased()
    }
}

public struct ProcessIdentity: Hashable, Sendable {
    let executable: String
    let startedAtSeconds: UInt64
    let startedAtMicroseconds: UInt64

    static func read(pid: Int) -> Self? {
        guard let processID = Int32(exactly: pid), processID > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(processID, &path, UInt32(path.count)) > 0 else { return nil }
        return Self(executable: String(cString: path), startedAtSeconds: info.pbi_start_tvsec,
                    startedAtMicroseconds: info.pbi_start_tvusec)
    }
}

public enum ProcessStopMode: Sendable {
    case terminate
    case force
    case processTree
}

public enum PortScannerError: LocalizedError, Sendable {
    case processNotFound(Int)
    case signalFailed(pid: Int, signal: Int32)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .processNotFound(let pid):
            return "进程 \(pid) 已不存在"
        case .signalFailed(let pid, let signal):
            return "无法向进程 \(pid) 发送信号 \(signal)"
        case .commandFailed(let message):
            return message
        }
    }
}

public final class PortScanner: @unchecked Sendable {
    private struct ProcessSnapshot {
        let command: String?
        let cpuPercent: Double?
        let memoryBytes: UInt64?
        let uptimeSeconds: Int?
    }

    struct DockerPortSnapshot {
        let port: Int
        var allowsLoopbackProbe: Bool
        let containerID: String
        let containerName: String
        let composeProject: String?
        let composeService: String?
        let projectDirectory: String?
        let command: String?
    }

    private struct DockerInspect: Decodable {
        let id: String
        let name: String
        let config: DockerConfig
        let networkSettings: DockerNetworkSettings

        enum CodingKeys: String, CodingKey {
            case id = "Id"
            case name = "Name"
            case config = "Config"
            case networkSettings = "NetworkSettings"
        }
    }

    private struct DockerConfig: Decodable {
        let image: String?
        let command: [String]?
        let labels: [String: String]?

        enum CodingKeys: String, CodingKey {
            case image = "Image"
            case command = "Cmd"
            case labels = "Labels"
        }
    }

    private struct DockerNetworkSettings: Decodable {
        let ports: [String: [DockerPortBinding]?]?

        enum CodingKeys: String, CodingKey {
            case ports = "Ports"
        }
    }

    private struct DockerPortBinding: Decodable {
        let hostPort: String
        let hostIP: String?

        enum CodingKeys: String, CodingKey {
            case hostPort = "HostPort"
            case hostIP = "HostIp"
        }
    }

    private struct PM2Process: Decodable {
        let pid: Int?
        let pmID: Int?
        let name: String?

        enum CodingKeys: String, CodingKey {
            case pid
            case pmID = "pm_id"
            case name
        }
    }

    public init() {}

    struct Scan {
        let ports: [PortInfo]
        var dockerUnavailable = false
    }

    struct ListenerKey: Hashable {
        let pid: Int
        let port: Int
    }

    struct Listener {
        let port: Int
        let processName: String
        let pid: Int
        var allowsLoopbackProbe: Bool
    }

    // lsof exits 1 with no diagnostics when a scoped selection finds no sockets.
    // An execution error, incomplete output or malformed record is not an empty scan.
    static func listeners(_ result: ProjectCommandResult, excludingPIDs: Set<Int>) throws -> [Listener] {
        if result.exitCode == 1 && !result.cancelled && !result.timedOut && !result.truncated &&
            result.output.isEmpty && result.errorOutput.isEmpty { return [] }
        let output = try result.checked()
        guard result.errorOutput.isEmpty else { throw PortScannerError.commandFailed("无法完整读取端口列表") }
        var pid: Int?, name: String?, family: Substring?
        var records: [ListenerKey: Listener] = [:]
        var sawEndpoint = false
        for line in String(decoding: output, as: UTF8.self).split(separator: "\n") {
            switch line.first {
            case "p": pid = Int(line.dropFirst()); name = nil; family = nil
            case "c": name = String(line.dropFirst())
            case "t": family = line.dropFirst()
            case "n":
                let address = line.dropFirst()
                guard let pid, pid > 0, let name, let colon = address.lastIndex(of: ":"),
                      let port = Int(address[address.index(after: colon)...]), (1...65535).contains(port)
                else { throw PortScannerError.commandFailed("无法识别监听端口记录") }
                sawEndpoint = true
                guard !excludingPIDs.contains(pid) else { continue }
                let ip = address[..<colon]
                let loopback = ip == "127.0.0.1" || ((ip == "*" || ip == "0.0.0.0") && family == "IPv4")
                let key = ListenerKey(pid: pid, port: port)
                records[key] = Listener(port: port, processName: name, pid: pid,
                    allowsLoopbackProbe: loopback || records[key]?.allowsLoopbackProbe == true)
            default: break
            }
        }
        guard sawEndpoint else { throw PortScannerError.commandFailed("端口扫描缺少监听记录") }
        return Array(records.values)
    }

    public func fetchPorts(includeAll: Bool = false, excludingPIDs: Set<Int> = []) throws -> [PortInfo] {
        let result = try discoverPorts(includeAll: includeAll, excludingPIDs: excludingPIDs)
        guard !result.dockerUnavailable else { throw PortScannerError.commandFailed("无法读取 Docker 端口列表") }
        return result.ports
    }

    // A scoped host scan must never enumerate unrelated listeners or query Docker.
    func fetchPorts(includeAll: Bool = false, excludingPIDs: Set<Int> = [], localPIDs: Set<Int>) throws -> [PortInfo] {
        try discoverPorts(includeAll: includeAll, excludingPIDs: excludingPIDs, localPIDs: localPIDs).ports
    }

    func discoverPorts(includeAll: Bool, excludingPIDs: Set<Int>, localPIDs: Set<Int>? = nil) throws -> Scan {
        var selectors = ["-a", "-u", NSUserName()]
        if let localPIDs {
            guard localPIDs.allSatisfy({ $0 > 0 && Int32(exactly: $0) != nil }) else {
                throw PortScannerError.commandFailed("无效的进程标识")
            }
            guard !localPIDs.isEmpty else { return Scan(ports: []) }
            selectors += ["-p", localPIDs.sorted().map(String.init).joined(separator: ",")]
        }
        let listing = try ProjectCommand.run(executable: "/usr/sbin/lsof",
            arguments: selectors + ["-iTCP", "-sTCP:LISTEN", "-n", "-P", "-Fpcnt"], directory: "/", timeout: 10)
        let rawPorts = try Self.listeners(listing, excludingPIDs: excludingPIDs)
        let dockerPorts = localPIDs == nil ? Self.dockerPortSnapshots() : []
        let published = Set((dockerPorts ?? []).map(\.port))
        let pids = Array(Set(rawPorts.map(\.pid)))
        let identities = Dictionary(uniqueKeysWithValues: pids.compactMap { pid in
            ProcessIdentity.read(pid: pid).map { (pid, $0) }
        })
        // Docker Desktop's forwarding process is not the container. Keep independent local
        // sockets even when another interface publishes the same number through Docker.
        let regularRawPorts = rawPorts.filter { row in
            guard published.contains(row.port), let executable = identities[row.pid]?.executable else { return true }
            return !Self.isDockerPortForwarder(executable)
        }
        let directories = Self.workingDirectories(for: pids)
        let snapshots = Self.processSnapshots(for: pids)

        var results = regularRawPorts.compactMap { raw -> PortInfo? in
            let identity = identities[raw.pid]
            guard ProcessIdentity.read(pid: raw.pid) == identity else { return nil }
            let directory = directories[raw.pid]
            let projectDirectory = Self.projectDirectory(from: directory)
            let projectRootDirectory = Self.projectRootDirectory(from: projectDirectory)
            let snapshot = snapshots[raw.pid]
            let serviceName = Self.springBootServiceName(
                command: snapshot?.command,
                projectDirectory: projectDirectory
            )
            return PortInfo(
                port: raw.port,
                processName: raw.processName,
                pid: raw.pid,
                directory: directory,
                command: snapshot?.command,
                executable: identity?.executable,
                projectDirectory: projectDirectory,
                projectRootDirectory: projectRootDirectory,
                projectName: Self.projectName(for: projectRootDirectory),
                serviceName: serviceName,
                containerID: nil,
                containerName: nil,
                composeProject: nil,
                composeService: nil,
                cpuPercent: snapshot?.cpuPercent,
                memoryBytes: snapshot?.memoryBytes,
                uptimeSeconds: snapshot?.uptimeSeconds,
                processIdentity: identity,
                allowsLoopbackProbe: raw.allowsLoopbackProbe
            )
        }

        results.append(contentsOf: (dockerPorts ?? []).map { docker in
            PortInfo(
                port: docker.port,
                processName: "docker",
                pid: 0,
                directory: docker.projectDirectory,
                command: docker.command,
                executable: nil,
                projectDirectory: docker.projectDirectory,
                projectRootDirectory: docker.projectDirectory,
                projectName: docker.composeProject ?? docker.containerName,
                serviceName: docker.composeService ?? docker.containerName,
                containerID: docker.containerID,
                containerName: docker.containerName,
                composeProject: docker.composeProject,
                composeService: docker.composeService,
                cpuPercent: nil,
                memoryBytes: nil,
                uptimeSeconds: nil, allowsLoopbackProbe: docker.allowsLoopbackProbe
            )
        })

        if !includeAll {
            results = results.filter(\.isDevelopmentService)
        }

        let sorted = results.sorted { a, b in
            if (a.projectDirectory != nil) != (b.projectDirectory != nil) {
                return a.projectDirectory != nil
            }
            if a.projectName != b.projectName {
                return (a.projectName ?? "") < (b.projectName ?? "")
            }
            return a.port == b.port ? a.id < b.id : a.port < b.port
        }
        return Scan(ports: sorted, dockerUnavailable: dockerPorts == nil)
    }

    public func stop(_ port: PortInfo, mode: ProcessStopMode) throws {
        if let containerID = port.containerID {
            try Self.stopDockerContainer(containerID, port: port.port, force: mode == .force)
            return
        }

        let identity = try Self.verifiedListener(port)

        if let pm2 = Self.pm2Process(for: port) {
            guard let expected = pm2.pmID, Self.pm2Process(for: port)?.pmID == expected,
                  (try? Self.verifiedListener(port)) == identity else {
                throw PortScannerError.commandFailed("进程身份已变化，请刷新端口列表")
            }
            try Self.stopPM2Process(pm2, port: port)
            return
        }

        let target = TreeMember(pid: port.pid, identity: identity)
        let signal = mode == .force ? SIGKILL : SIGTERM
        let root = Self.treeRoot(of: target, project: port.projectDirectory, includeLaunchers: mode == .processTree)
        _ = try Self.verifiedListener(port)
        if mode == .processTree || root != target {
            try Self.stopManagedTree(root, listener: port, signal: signal)
        } else {
            try Self.send(signal: signal, to: target)
        }
    }

    // The same fail-closed ownership check protects both stop and command import.
    static func verifiedListener(_ port: PortInfo) throws -> ProcessIdentity {
        guard port.containerID == nil, port.pid > 1, (1...65535).contains(port.port),
              let identity = port.processIdentity, port.executable == identity.executable,
              ProcessIdentity.read(pid: port.pid) == identity else {
            throw PortScannerError.commandFailed("进程身份已变化或无法验证，请刷新端口列表")
        }
        let listening = runCommand(executableURL: URL(fileURLWithPath: "/usr/sbin/lsof"),
            arguments: ["-a", "-p", String(port.pid), "-iTCP:\(port.port)", "-sTCP:LISTEN", "-n", "-P", "-Fp"])
        guard listening.status == 0, listening.output.split(separator: "\n").contains("p\(port.pid)"),
              ProcessIdentity.read(pid: port.pid) == identity else {
            throw PortScannerError.commandFailed("端口归属已变化或无法验证，请刷新端口列表")
        }
        return identity
    }

    public static func isSystemPath(_ path: String) -> Bool {
        let systemPrefixes = [
            "/Library/",
            "/System/",
            "/usr/",
            "/var/",
            "/private/",
            "/Applications/",
        ]
        let homeLibrary = NSHomeDirectory() + "/Library/"
        if path.hasPrefix(homeLibrary) { return true }
        return systemPrefixes.contains { path.hasPrefix($0) }
    }

    public static func workingDirectory(for pid: Int) -> String? {
        workingDirectories(for: [pid])[pid]
    }

    public static func workingDirectories(for pids: [Int]) -> [Int: String] {
        guard !pids.isEmpty else { return [:] }

        let task = Process()
        let pipe = Pipe()

        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-a", "-p", pids.map(String.init).joined(separator: ","), "-d", "cwd", "-Fpn"]
        // lsof escapes non-ASCII path bytes under the C locale inherited by GUI apps.
        task.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { _, value in value }
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            let output = String(decoding: data, as: UTF8.self)
            var currentPID: Int?
            var result: [Int: String] = [:]
            for line in output.components(separatedBy: "\n") {
                if line.hasPrefix("p") {
                    currentPID = Int(line.dropFirst())
                } else if line.hasPrefix("n/"), let currentPID {
                    result[currentPID] = String(line.dropFirst())
                }
            }
            return result
        } catch {
            return [:]
        }
    }

    public static func projectDirectory(from directory: String?) -> String? {
        guard let directory, directory != "/", !isSystemPath(directory) else { return nil }

        var url = URL(fileURLWithPath: directory).standardizedFileURL
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        var gitCandidate: URL?

        while url.path.count >= home.count {
            if containsProjectMarker(at: url) {
                return url.path
            }
            if gitCandidate == nil, FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                gitCandidate = url
            }

            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { break }
            url = parent
        }

        return gitCandidate?.path ?? directory
    }

    public static func projectRootDirectory(from directory: String?) -> String? {
        guard let directory else { return nil }
        var url = URL(fileURLWithPath: directory).standardizedFileURL
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                return url.path
            }
            url.deleteLastPathComponent()
        }
        return directory
    }

    private static let projectMarkers = [
        "package.json",
        "pnpm-workspace.yaml",
        "pom.xml",
        "build.gradle",
        "build.gradle.kts",
        "settings.gradle",
        "settings.gradle.kts",
        "gradlew",
        "pyproject.toml",
        "requirements.txt",
        "Gemfile",
        "Package.swift",
        "Cargo.toml",
        "go.mod",
    ]

    private static func containsProjectMarker(at directory: URL) -> Bool {
        projectMarkers.contains { marker in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(marker).path)
        }
    }

    private static func projectName(for projectDirectory: String?) -> String? {
        guard let projectDirectory else { return nil }

        let root = URL(fileURLWithPath: projectDirectory).standardizedFileURL
        let gitEntry = root.appendingPathComponent(".git")
        var isDirectory = ObjCBool(false)

        if FileManager.default.fileExists(atPath: gitEntry.path, isDirectory: &isDirectory), !isDirectory.boolValue,
           let contents = try? String(contentsOf: gitEntry, encoding: .utf8),
           let firstLine = contents.split(whereSeparator: { $0.isNewline }).first {
            let line = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("gitdir:") {
                let rawPath = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                let gitDirectory: URL
                if rawPath.hasPrefix("/") {
                    gitDirectory = URL(fileURLWithPath: rawPath).standardizedFileURL
                } else {
                    gitDirectory = root.appendingPathComponent(rawPath).standardizedFileURL
                }

                if let range = gitDirectory.path.range(of: "/.git/worktrees/") {
                    let mainRepositoryPath = String(gitDirectory.path[..<range.lowerBound])
                    let name = URL(fileURLWithPath: mainRepositoryPath).lastPathComponent
                    if !name.isEmpty {
                        return name
                    }
                }
            }
        }

        return root.lastPathComponent
    }

    private static func springBootServiceName(command: String?, projectDirectory: String?) -> String? {
        guard let command else { return nil }
        let lower = command.lowercased()
        let isJavaProcess = lower.contains("java") || lower.contains("mvn") || lower.contains("gradle")
        guard isJavaProcess else { return nil }

        if let explicit = firstRegexGroup(
            in: command,
            pattern: #"(?:-D|--)spring\.application\.name=([^\s]+)"#
        ) {
            return trimQuotes(explicit)
        }

        if let configured = springApplicationName(from: projectDirectory) {
            return configured
        }

        let looksLikeSpringBoot = lower.contains("spring-boot") ||
            lower.contains("org.springframework.boot") ||
            lower.contains("org.springframework.boot.loader")

        if looksLikeSpringBoot,
           let jarPath = firstRegexGroup(in: command, pattern: #"-jar\s+([^\s]+\.jar)"#) {
            return normalizedJarServiceName(jarPath)
        }

        return nil
    }

    private static func springApplicationName(from projectDirectory: String?) -> String? {
        guard let projectDirectory else { return nil }

        let root = URL(fileURLWithPath: projectDirectory)
        let relativeCandidates = [
            "src/main/resources/application.properties",
            "src/main/resources/application.yml",
            "src/main/resources/application.yaml",
            "src/main/resources/bootstrap.properties",
            "src/main/resources/bootstrap.yml",
            "src/main/resources/bootstrap.yaml",
            "config/application.properties",
            "config/application.yml",
            "config/application.yaml",
            "application.properties",
            "application.yml",
            "application.yaml",
        ]

        for relativePath in relativeCandidates {
            let url = root.appendingPathComponent(relativePath)
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }

            if url.pathExtension == "properties" {
                for rawLine in content.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.hasPrefix("#"), !line.hasPrefix("!") else { continue }
                    let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2,
                          parts[0].trimmingCharacters(in: .whitespaces) == "spring.application.name" else {
                        continue
                    }
                    let value = trimQuotes(parts[1].trimmingCharacters(in: .whitespacesAndNewlines))
                    if !value.isEmpty, !value.contains("${") {
                        return value
                    }
                }
            } else if let value = springApplicationNameFromYAML(content) {
                return value
            }
        }

        return nil
    }

    private static func springApplicationNameFromYAML(_ content: String) -> String? {
        var springIndent: Int?
        var applicationIndent: Int?

        for rawLine in content.components(separatedBy: .newlines) {
            let withoutComment = rawLine.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawLine
            let trimmed = withoutComment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if let flat = firstRegexGroup(in: trimmed, pattern: #"^spring\.application\.name\s*:\s*(.+)$"#) {
                let value = trimQuotes(flat.trimmingCharacters(in: .whitespaces))
                if !value.isEmpty, !value.contains("${") { return value }
            }

            let indent = withoutComment.prefix { $0 == " " || $0 == "\t" }.count
            if trimmed == "spring:" {
                springIndent = indent
                applicationIndent = nil
                continue
            }

            if let activeSpringIndent = springIndent {
                if indent <= activeSpringIndent {
                    applicationIndent = nil
                    springIndent = nil
                    continue
                }
                if trimmed == "application:" {
                    applicationIndent = indent
                    continue
                }
            }

            if let applicationIndent, indent > applicationIndent, trimmed.hasPrefix("name:") {
                let value = trimQuotes(String(trimmed.dropFirst("name:".count)).trimmingCharacters(in: .whitespaces))
                if !value.isEmpty, !value.contains("${") { return value }
            }
        }

        return nil
    }

    private static func normalizedJarServiceName(_ jarPath: String) -> String {
        var name = URL(fileURLWithPath: trimQuotes(jarPath)).deletingPathExtension().lastPathComponent
        if let range = name.range(
            of: #"-(?:\d+\.)+\d+(?:[-.][A-Za-z0-9]+)*$"#,
            options: .regularExpression
        ) {
            name.removeSubrange(range)
        }
        return name
    }

    private static func firstRegexGroup(in value: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: value) else {
            return nil
        }
        return String(value[range])
    }

    private static func trimQuotes(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    static func isDockerPortForwarder(_ path: String) -> Bool {
        ["com.docker.backend", "com.docker.vpnkit", "vpnkit"].contains(URL(fileURLWithPath: path).lastPathComponent)
    }

    // Never silently switch to a remote daemon selected by a Docker context.
    private static func localDockerHost(_ docker: URL) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let host: String
        if environment["DOCKER_CONTEXT", default: ""].isEmpty, let configured = environment["DOCKER_HOST"], !configured.isEmpty {
            host = configured
        } else {
            let info = runCommand(executableURL: docker, arguments: ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"])
            guard info.status == 0 else { return nil }
            host = info.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return isLocalDockerHost(host) ? host : nil
    }

    static func isLocalDockerHost(_ host: String) -> Bool {
        guard host.rangeOfCharacter(from: .newlines) == nil,
              let endpoint = URLComponents(string: host), endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil else { return false }
        if endpoint.scheme == "unix" {
            return host.hasPrefix("unix:///") && (endpoint.host ?? "").isEmpty && endpoint.path.count > 1
        }
        return endpoint.scheme == "tcp" && ["127.0.0.1", "[::1]"].contains(endpoint.host ?? "")
            && endpoint.path.isEmpty && (1...65535).contains(endpoint.port ?? 0)
    }

    // nil denotes unavailable (not zero containers); [] is authoritative.
    private static func dockerPortSnapshots() -> [DockerPortSnapshot]? {
        guard let dockerURL = dockerExecutableURL() else { return [] }
        guard let host = localDockerHost(dockerURL) else { return nil }
        let list = runCommand(executableURL: dockerURL, arguments: ["--host", host, "ps", "-q", "--no-trunc"])
        guard list.status == 0 else { return nil }
        let ids = list.output.split(whereSeparator: { $0.isNewline }).map(String.init)
        guard !ids.isEmpty else { return [] }
        guard ids.allSatisfy(isContainerID) else { return nil }
        let inspect = runCommand(executableURL: dockerURL, arguments: ["--host", host, "inspect"] + ids)
        guard inspect.status == 0 else { return nil }
        return try? parseDockerPorts(Data(inspect.output.utf8))
    }

    nonisolated static func isContainerID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func parseDockerPorts(_ data: Data) throws -> [DockerPortSnapshot] {
        let containers = try JSONDecoder().decode([DockerInspect].self, from: data)
        struct Binding: Hashable { let container: String; let port: Int }
        var result: [Binding: DockerPortSnapshot] = [:]
        for container in containers {
            guard isContainerID(container.id) else { throw PortScannerError.commandFailed("无效的 Docker 容器标识") }
            let labels = container.config.labels ?? [:]
            let composeProject = labels["com.docker.compose.project"]
            let composeService = labels["com.docker.compose.service"]
            let workingDirectory = labels["com.docker.compose.project.working_dir"]
            let containerName = container.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            let commandParts = [container.config.image].compactMap { $0 } + (container.config.command ?? [])
            let command = commandParts.isEmpty ? nil : commandParts.joined(separator: " ")

            if let ports = container.networkSettings.ports {
                for (containerPort, bindings) in ports where containerPort.hasSuffix("/tcp") {
                    guard let bindings else { continue }
                    for binding in bindings {
                        guard let hostPort = Int(binding.hostPort), (1...65535).contains(hostPort) else { continue }
                        let key = Binding(container: container.id, port: hostPort)
                        let loopback = ["0.0.0.0", "127.0.0.1"].contains(binding.hostIP ?? "")
                        result[key] = DockerPortSnapshot(
                            port: hostPort, allowsLoopbackProbe: loopback || result[key]?.allowsLoopbackProbe == true,
                            containerID: container.id,
                            containerName: containerName,
                            composeProject: composeProject,
                            composeService: composeService,
                            projectDirectory: workingDirectory,
                            command: command
                        )
                    }
                }
            }
        }

        return Array(result.values)
    }

    private static func dockerExecutableURL() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/docker",
            "/usr/local/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map(URL.init(fileURLWithPath:))
    }

    private static func stopDockerContainer(_ containerID: String, port: Int, force: Bool) throws {
        guard let dockerURL = dockerExecutableURL() else {
            throw PortScannerError.commandFailed("未找到 Docker CLI")
        }

        guard isContainerID(containerID), let host = localDockerHost(dockerURL) else {
            throw PortScannerError.commandFailed("无法验证本机 Docker 容器")
        }
        let inspect = runCommand(executableURL: dockerURL, arguments: ["--host", host, "inspect", containerID])
        guard inspect.status == 0,
              let bindings = try? parseDockerPorts(Data(inspect.output.utf8)),
              bindings.contains(where: { $0.containerID == containerID && $0.port == port }) else {
            throw PortScannerError.commandFailed("Docker 端口归属已变化，请刷新端口列表")
        }
        let command = force ? "kill" : "stop"
        let result = runCommand(executableURL: dockerURL, arguments: ["--host", host, command, containerID])
        guard result.status == 0 else {
            throw PortScannerError.commandFailed("Docker \(command) 失败：\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private static func runCommand(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) -> (status: Int32, output: String) {
        do {
            let result = try ProjectCommand.run(executable: executableURL.path, arguments: arguments,
                directory: "/", environment: environment ?? [:], timeout: 10)
            if result.timedOut { return (-1, "命令执行超时：\(executableURL.lastPathComponent)") }
            if result.cancelled { return (-1, "命令已取消") }
            if result.truncated { return (-1, "命令输出过大，无法完整读取") }
            return (result.exitCode, String(decoding: result.output + result.errorOutput, as: UTF8.self))
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    private static func pm2Process(for port: PortInfo) -> PM2Process? {
        guard hasPM2Parent(port.pid), let pm2URL = pm2ExecutableURL(projectDirectory: port.projectDirectory) else { return nil }
        let environment = pm2Environment(pm2URL: pm2URL, nodeExecutable: port.executable)

        let result = runCommand(executableURL: pm2URL, arguments: ["jlist"], environment: environment)
        guard result.status == 0,
              let data = result.output.data(using: .utf8),
              let processes = try? JSONDecoder().decode([PM2Process].self, from: data) else {
            return nil
        }
        return processes.first { $0.pid == port.pid }
    }

    private static func stopPM2Process(_ process: PM2Process, port: PortInfo) throws {
        guard let pmID = process.pmID, let pm2URL = pm2ExecutableURL(projectDirectory: port.projectDirectory) else {
            throw PortScannerError.commandFailed("无法确定 PM2 应用 ID")
        }
        let environment = pm2Environment(pm2URL: pm2URL, nodeExecutable: port.executable)

        let result = runCommand(
            executableURL: pm2URL,
            arguments: ["stop", String(pmID)],
            environment: environment
        )
        guard result.status == 0 else {
            let name = process.name ?? String(pmID)
            throw PortScannerError.commandFailed("PM2 停止 \(name) 失败：\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    private static func pm2Environment(pm2URL: URL, nodeExecutable: String?) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        var pathParts = [pm2URL.deletingLastPathComponent().path]
        if let nodeExecutable {
            let nodeURL = URL(fileURLWithPath: nodeExecutable)
            if nodeURL.lastPathComponent.lowercased().hasPrefix("node") {
                pathParts.append(nodeURL.deletingLastPathComponent().path)
            }
        }
        pathParts.append(environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        environment["PATH"] = pathParts.joined(separator: ":")
        environment["PM2_SILENT"] = "true"
        environment["NO_COLOR"] = "1"
        return environment
    }

    // Only look up PM2 for a process actually parented by its daemon. A system-wide
    // match can select an unrelated daemon and executes project tooling unnecessarily.
    private static func hasPM2Parent(_ pid: Int) -> Bool {
        guard let parent = parentPID(of: pid), parent > 1, let executable = ProcessIdentity.read(pid: parent)?.executable,
              ["node", "nodejs", "pm2", "bun"].contains(URL(fileURLWithPath: executable).lastPathComponent.lowercased()),
              let command = processValue(pid: parent, field: "command")?.lowercased() else { return false }
        return command.contains("pm2") && command.contains("daemon")
    }

    private static func pm2ExecutableURL(projectDirectory: String?) -> URL? {
        let fileManager = FileManager.default
        var candidates: [String] = []
        if let projectDirectory {
            candidates.append(URL(fileURLWithPath: projectDirectory).appendingPathComponent("node_modules/.bin/pm2").path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/pm2",
            "/usr/local/bin/pm2",
            NSHomeDirectory() + "/Library/pnpm/pm2",
        ])

        let nvmRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".nvm/versions/node")
        if let versions = try? fileManager.contentsOfDirectory(
            at: nvmRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            candidates.append(contentsOf: versions.map { $0.appendingPathComponent("bin/pm2").path })
        }

        if let candidate = candidates.first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: candidate)
        }

        let shellLookup = runCommand(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: ["-lic", "command -v pm2"]
        )
        let path = shellLookup.output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .reversed()
            .first { $0.hasPrefix("/") }
        guard shellLookup.status == 0, let path, fileManager.isExecutableFile(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private static func processValue(pid: Int, field: String) -> String? {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", String(pid), "-o", "\(field)="]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard task.terminationStatus == 0, !value.isEmpty else {
                return nil
            }
            return value
        } catch {
            return nil
        }
    }

    static func currentCommand(for pid: Int) -> String? {
        guard pid > 1, Int32(exactly: pid) != nil else { return nil }
        return processSnapshots(for: [pid])[pid]?.command
    }

    private static func processSnapshots(for pids: [Int]) -> [Int: ProcessSnapshot] {
        guard !pids.isEmpty else { return [:] }

        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = [
            "-p", pids.map(String.init).joined(separator: ","),
            "-o", "pid=",
            "-o", "%cpu=",
            "-o", "rss=",
            "-o", "etime=",
            "-o", "command=",
        ]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            let output = String(decoding: data, as: UTF8.self)
            var result: [Int: ProcessSnapshot] = [:]
            for line in output.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                let columns = trimmed.split(
                    maxSplits: 4,
                    omittingEmptySubsequences: true,
                    whereSeparator: { $0.isWhitespace }
                )
                guard columns.count >= 4, let pid = Int(columns[0]) else {
                    continue
                }

                let cpuPercent = Double(columns[1])
                let memoryBytes = UInt64(columns[2]).map { $0 * 1024 }
                let uptimeSeconds = parseElapsedTime(String(columns[3]))
                let command = columns.count == 5 ? String(columns[4]) : nil

                result[pid] = ProcessSnapshot(
                    command: command,
                    cpuPercent: cpuPercent,
                    memoryBytes: memoryBytes,
                    uptimeSeconds: uptimeSeconds
                )
            }
            return result
        } catch {
            return [:]
        }
    }

    private static func parseElapsedTime(_ value: String) -> Int? {
        let dayParts = value.split(separator: "-", maxSplits: 1)
        let days: Int
        let timePart: Substring

        if dayParts.count == 2 {
            guard let parsedDays = Int(dayParts[0]) else { return nil }
            days = parsedDays
            timePart = dayParts[1]
        } else {
            days = 0
            timePart = dayParts[0]
        }

        let components = timePart.split(separator: ":").compactMap { Int($0) }
        guard components.count == 2 || components.count == 3 else { return nil }

        let hours = components.count == 3 ? components[0] : 0
        let minutes = components.count == 3 ? components[1] : components[0]
        let seconds = components.count == 3 ? components[2] : components[1]
        return days * 86_400 + hours * 3_600 + minutes * 60 + seconds
    }

    private struct TreeMember: Hashable {
        let pid: Int
        let identity: ProcessIdentity
        var current: Bool { ProcessIdentity.read(pid: pid) == identity }
    }

    private static func send(signal: Int32, to member: TreeMember) throws {
        guard member.pid > 1, let pid = pid_t(exactly: member.pid), member.current else {
            throw PortScannerError.processNotFound(member.pid)
        }
        // macOS 14 has no supported generation-bound signal operation for arbitrary
        // external processes. Never use process-group IDs or a newly sampled identity.
        guard kill(pid, signal) == 0 else {
            if errno == ESRCH { throw PortScannerError.processNotFound(member.pid) }
            throw PortScannerError.signalFailed(pid: member.pid, signal: signal)
        }
    }

    private static func treeRoot(of target: TreeMember, project: String?, includeLaunchers: Bool) -> TreeMember {
        guard let project else { return target }
        var current = target
        for _ in 0..<8 {
            guard current.current, let pid = parentPID(of: current.pid), pid > 1,
                  let identity = ProcessIdentity.read(pid: pid),
                  let directory = workingDirectory(for: pid), isInsideProject(directory, projectDirectory: project),
                  let command = processValue(pid: pid, field: "command"),
                  ProcessIdentity.read(pid: pid) == identity, parentPID(of: current.pid) == pid, current.current else { break }
            let parent = TreeMember(pid: pid, identity: identity)
            if includeLaunchers {
                guard isManagedLauncher(command.lowercased()) else { break }
            } else if command.split(whereSeparator: { $0.isWhitespace }).prefix(2).contains(where: {
                ["nodemon", "nodemon.js"].contains(URL(fileURLWithPath: String($0)).lastPathComponent.lowercased())
            }) {
                return parent
            }
            current = parent
        }
        return includeLaunchers ? current : target
    }

    private static func stopManagedTree(_ root: TreeMember, listener: PortInfo, signal: Int32) throws {
        var members: [TreeMember] = []
        var seen: Set<TreeMember> = [root], pending = [root]
        while let parent = pending.popLast() {
            guard parent.current else {
                if parent == root { throw PortScannerError.processNotFound(root.pid) }
                continue
            }
            for pid in childPIDs(of: parent.pid) {
                guard pid > 1, let identity = ProcessIdentity.read(pid: pid),
                      parentPID(of: pid) == parent.pid, parent.current, ProcessIdentity.read(pid: pid) == identity else { continue }
                let child = TreeMember(pid: pid, identity: identity)
                if seen.insert(child).inserted { members.append(child); pending.append(child) }
            }
        }
        let identity = try verifiedListener(listener)
        var selected = TreeMember(pid: listener.pid, identity: identity)
        for _ in 0..<8 where selected != root {
            guard selected.current, let pid = parentPID(of: selected.pid), pid > 1,
                  let parent = seen.first(where: { $0.pid == pid && $0.current }) else { break }
            selected = parent
        }
        guard selected == root else { throw PortScannerError.commandFailed("进程树归属已变化，请刷新端口列表") }
        try send(signal: signal, to: root)
        if signal == SIGTERM { Thread.sleep(forTimeInterval: 0.2) }
        for member in members.reversed() {
            do { try send(signal: signal, to: member) }
            catch PortScannerError.processNotFound { continue }
        }
    }

    private static func isManagedLauncher(_ command: String) -> Bool {
        guard let firstArgument = command.split(whereSeparator: { $0.isWhitespace }).first else { return false }
        let executable = URL(fileURLWithPath: String(firstArgument)).lastPathComponent.lowercased()
        let launchers: Set<String> = [
            "node", "npm", "npx", "pnpm", "yarn", "bun",
            "vite", "next", "nodemon", "tsx", "ts-node",
            "java", "mvn", "mvnw", "gradle", "gradlew",
            "uvicorn", "gunicorn", "flask",
        ]
        return launchers.contains(executable) || executable.hasPrefix("python")
    }

    private static func isInsideProject(_ directory: String, projectDirectory: String) -> Bool {
        directory == projectDirectory || directory.hasPrefix(projectDirectory + "/")
    }

    private static func parentPID(of pid: Int) -> Int? {
        guard let value = processValue(pid: pid, field: "ppid") else { return nil }
        return Int(value)
    }

    private static func childPIDs(of pid: Int) -> [Int] {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-P", String(pid)]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            return output.split(whereSeparator: { $0.isNewline }).compactMap { Int($0) }
        } catch {
            return []
        }
    }

}
