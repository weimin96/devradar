import Foundation
import Darwin

nonisolated struct ProjectTaskKey: Hashable, Sendable {
    let projectID: UUID
    let taskID: UUID
}

nonisolated struct ProjectTask: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name = "开发服务"
    var command = ""
    var directory = "."
}

nonisolated struct ManagedProject: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var directory: String
    var tasks: [ProjectTask] = []

    func workingDirectory(for task: ProjectTask) throws -> URL {
        guard !task.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !task.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectError.message("任务名称和启动命令不能为空")
        }
        let root = URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL
        guard !task.directory.hasPrefix("/") else {
            throw ProjectError.message("工作目录须为项目内的相对路径")
        }
        let target = root.appendingPathComponent(task.directory).resolvingSymlinksInPath().standardizedFileURL
        guard target.path == root.path || target.path.hasPrefix(root.path + "/") else {
            throw ProjectError.message("工作目录不能超出项目目录")
        }
        try ProjectStore.checkDirectory(target.path)
        return target
    }
}

nonisolated enum ProjectError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

nonisolated struct ProjectStore: Sendable {
    let url: URL

    init(url: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DevRadar/projects.json")) {
        self.url = url
    }

    // Compare the bytes actually read, including fields not represented by this client.
    // A missing file is not interchangeable with a stored empty JSON array.
    enum Revision: Equatable, Sendable { case missing, file(Data) }
    enum WriteConflict: LocalizedError {
        case changed, busy
        var errorDescription: String? {
            switch self {
            case .changed: "项目配置已被其他窗口或程序修改，请重新读取后再编辑"
            case .busy: "项目配置正在保存，请稍后重试"
            }
        }
    }

    func snapshot() throws -> (projects: [ManagedProject], revision: Revision) {
        let actual = try revision()
        guard case .file(let bytes) = actual else { return ([], .missing) }
        let projects = try JSONDecoder().decode([ManagedProject].self, from: bytes)
        try Self.checkIdentities(projects)
        return (projects, actual)
    }

    private func revision() throws -> Revision {
        do { return .file(try Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return .missing }
    }

    func load() throws -> [ManagedProject] { try snapshot().projects }

    @discardableResult
    func save(_ projects: [ManagedProject], replacing expected: Revision) throws -> Revision {
        try Self.checkIdentities(projects)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(projects)
        let parent = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        // The archive is atomically replaced, so locking its inode would not serialize
        // the next opener. Lock the stable directory for this short compare-and-replace.
        let fd = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw WriteConflict.busy }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard try revision() == expected else { throw WriteConflict.changed }
        // A task command can contain credentials. Foundation's atomic writer
        // inherits umask, so publish an already-private inode instead of chmod after rename.
        let temporary = ".devradar-projects-" + UUID().uuidString
        let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        do {
            guard fchmod(output, mode_t(0o600)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard renameat(fd, temporary, fd, url.lastPathComponent) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return .file(data)
    }

    private static func checkIdentities(_ projects: [ManagedProject]) throws {
        var projectIDs = Set<UUID>()
        for project in projects {
            guard projectIDs.insert(project.id).inserted else {
                throw ProjectError.message("项目配置中存在重复的项目 ID，请修正后重新读取")
            }
            guard Set(project.tasks.map(\.id)).count == project.tasks.count else {
                throw ProjectError.message("项目「\(project.name)」内存在重复的任务 ID，请修正后重试")
            }
        }
    }

    static func checkDirectory(_ path: String) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: path) else {
            throw ProjectError.message("项目目录不可用，请重新选择：\(path)")
        }
    }

    static func validate(_ project: ManagedProject, among projects: [ManagedProject]) throws {
        guard !project.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProjectError.message("项目名称不能为空")
        }
        try checkDirectory(project.directory)
        let path = URL(fileURLWithPath: project.directory).resolvingSymlinksInPath().standardizedFileURL.path
        guard !projects.contains(where: {
            $0.id != project.id && URL(fileURLWithPath: $0.directory).resolvingSymlinksInPath().standardizedFileURL.path == path
        }) else { throw ProjectError.message("该目录已添加") }
        for task in project.tasks { _ = try project.workingDirectory(for: task) }
    }
}
