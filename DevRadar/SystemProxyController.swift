import Darwin
import Foundation
import Observation

nonisolated struct NetworkProxyEntry: Codable, Equatable {
    let enabled: Bool
    let server: String
    let port: Int
    let authenticated: Bool
}

nonisolated struct NetworkProxyBackup: Codable {
    let service: String
    let http: NetworkProxyEntry
    let https: NetworkProxyEntry
    let devRadarAddress: String
}

private extension NetworkProxyBackup {
    /// Both directions have to be representable by the existing no-auth restoration.
    /// Use the same preconditions for a fresh inspection and a decoded recovery journal.
    nonisolated var restorableOriginal: Bool {
        !service.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            http == https && http.enabled && !http.authenticated &&
            !http.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (1...65535).contains(http.port)
    }

    nonisolated static func localPort(_ address: String) -> Int? {
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "127.0.0.1",
              let port = Int(parts[1]), (1...65535).contains(port),
              String(port) == parts[1] else { return nil }
        return port
    }
}

// A cooperative lease covers the *lifetime* of a system setting, not just the
// individual journal read/write. Only the stable sidecar inode is locked:
// replacing or deleting a journal never unlocks a living owner's session.
nonisolated protocol ProxyJournalLease: AnyObject, Sendable {}
nonisolated enum ProxyLeaseError: LocalizedError {
    case occupied
    var errorDescription: String? { "另一个 DevRadar 实例正在管理系统代理；请在该实例结束会话后重试" }
}
nonisolated private final class ProxyJournalFileLease: ProxyJournalLease {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { _ = Darwin.close(descriptor) } // kernel also releases on process death
}

nonisolated struct ProxyJournalFile: Sendable {
    let url: URL
    func exists() throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw Self.error(code)
    }
    private static func error(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    func acquireLease() throws -> any ProxyJournalLease {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = url.appendingPathExtension("lock").path
        // Never unlink this file: doing so could create a second independently
        // lockable inode while the first is held. Never pass this FD on exec.
        let fd = Darwin.open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Self.error() }
        do {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0 else { throw Self.error() }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid() else { throw Self.error(EPERM) }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EWOULDBLOCK { throw ProxyLeaseError.occupied }
                throw Self.error(code)
            }
            return ProxyJournalFileLease(fd)
        } catch { _ = Darwin.close(fd); throw error }
    }
    func persist(_ snapshot: NetworkProxyBackup) throws {
        let data = try JSONEncoder().encode(snapshot)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".proxy-journal-" + UUID().uuidString)
        let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Self.error() }
        defer { _ = Darwin.unlink(temp.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        // An atomic, no-replace publication of complete, already-private bytes.
        guard Darwin.link(temp.path, url.path) == 0 else { throw Self.error() }
    }
    func load() throws -> NetworkProxyBackup {
        try JSONDecoder().decode(NetworkProxyBackup.self, from: Data(contentsOf: url))
    }
    func remove() throws { try FileManager.default.removeItem(at: url) }
}

/// Explicit, temporary system-proxy switching for existing, already-running
/// clients that honor macOS proxy settings. NOT a per-process network hook.
/// Never updates SOCKS/PAC or bypass lists and never runs as root from a file.
@MainActor @Observable
final class SystemProxyController {
    enum State {
        case idle, updating, active, restoring, failed
    }

    private(set) var state: State = .idle
    var message: String?
    private(set) var serviceName = ""
    private var inspection = UUID()
    private(set) var pendingRecovery = false
    private(set) var originalUpstream: String?

    nonisolated private static var backupURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DevRadar/system-proxy-backup.json")
    }

    nonisolated struct IO: Sendable {
        let perform: @Sendable (@escaping @Sendable () -> Void) -> Void
        let acquireLease: @Sendable () throws -> any ProxyJournalLease
        let hasBackup: @Sendable () throws -> Bool
        let readCurrent: @Sendable (String) throws -> NetworkProxyBackup
        let readService: @Sendable (String, String) throws -> NetworkProxyBackup
        let persist: @Sendable (NetworkProxyBackup) throws -> Void
        let load: @Sendable () throws -> NetworkProxyBackup
        let remove: @Sendable () throws -> Void
        let setProxy: @Sendable (String, Int) throws -> Void
        let restoreProxy: @Sendable (NetworkProxyBackup) throws -> Void

        static var system: Self {
            let file = ProxyJournalFile(url: SystemProxyController.backupURL)
            return Self(perform: { DispatchQueue.global(qos: .userInitiated).async(execute: $0) },
                 acquireLease: { try file.acquireLease() }, hasBackup: { try file.exists() },
                 readCurrent: { try SystemProxyController.readCurrent(devRadarAddress: $0) },
                 readService: { try SystemProxyController.readService($0, devRadarAddress: $1) },
                 persist: { try file.persist($0) },
                 load: { try file.load() },
                 remove: { try file.remove() },
                 setProxy: { try SystemProxyController.setProxy(service: $0, port: $1) },
                 restoreProxy: { try SystemProxyController.restoreProxy($0) })
        }
    }

    private let io: IO
    @ObservationIgnored private var lease: (any ProxyJournalLease)?
    @ObservationIgnored private var restoreWaiters: [(forStop: Bool, complete: (Bool) -> Void)] = []
    private enum RestoreOutcome { case restored, failed, foreignOwner }

    init(io: IO = .system) {
        self.io = io
        do { pendingRecovery = try io.hasBackup() }
        catch {
            pendingRecovery = true // unreadable is not absent
            message = "无法确认系统代理恢复记录：" + error.localizedDescription
            return
        }
        if pendingRecovery {
            message = "检测到系统代理恢复记录。如其他 DevRadar 实例正在接管，请在该实例结束会话；否则可恢复原配置。"
        }
    }

    var isActive: Bool { state == .active }
    var isPending: Bool { state == .updating || state == .restoring }

    /// Called before starting the local proxy process. All calls here are
    /// read-only; no network configuration is modified.
    func inspectCurrentConnection(completion: @escaping (String?) -> Void) {
        guard !isPending, !isActive, !pendingRecovery else { completion(nil); return }
        let epoch = UUID()
        inspection = epoch
        originalUpstream = nil
        serviceName = ""
        io.perform { [weak self, io] in
            let result = Result { try io.readCurrent("") }
            ApplicationRunLoop.perform { [weak self] in
                guard let self, self.inspection == epoch, !self.isPending,
                      !self.isActive, !self.pendingRecovery else { completion(nil); return }
                switch result {
                case .success(let backup):
                    self.serviceName = backup.service
                    let web = backup.http
                    guard backup.restorableOriginal else {
                        self.originalUpstream = nil
                        self.message = "当前系统 HTTP/HTTPS 代理不一致或有鉴权，无法安全自动接力。仍可抓取原始数据包。"
                        completion(nil)
                        return
                    }
                    self.originalUpstream = "http://\(web.server):\(web.port)"
                    completion(self.originalUpstream)
                case .failure(let error):
                    self.originalUpstream = nil
                    self.message = "无法识别当前网络代理：\(error.localizedDescription)"
                    completion(nil)
                }
            }
        }
    }

    func enable(devRadarAddress: String, completion: @escaping (Bool) -> Void) {
        guard !isPending, !pendingRecovery, state != .active else {
            message = "已有系统代理切换正在进行，或存在尚未恢复的配置"
            completion(false)
            return
        }
        guard let originalUpstream else {
            message = "现有 HTTP/HTTPS 代理无法安全串联，拒绝覆盖系统设置"
            completion(false)
            return
        }
        guard let port = NetworkProxyBackup.localPort(devRadarAddress) else {
            message = "代理监听地址无效"
            completion(false)
            return
        }
        let owner: any ProxyJournalLease
        do { owner = try io.acquireLease() }
        catch {
            pendingRecovery = (try? io.hasBackup()) ?? true
            state = .failed
            message = "无法取得系统代理控制权：" + error.localizedDescription
            completion(false)
            return
        }
        lease = owner
        let expected = originalUpstream
        let expectedService = serviceName
        state = .updating
        io.perform { [self, io] in
            defer { withExtendedLifetime(self) {} }
            var attemptedPublish = false
            var published = false
            do {
                guard try !io.hasBackup() else {
                    throw ProxyError.invalid("已有未恢复的系统代理记录，拒绝覆盖")
                }
                let backup = try io.readCurrent(devRadarAddress)
                let currentURL = "http://\(backup.http.server):\(backup.http.port)"
                guard backup.restorableOriginal, backup.service == expectedService,
                      currentURL == expected else {
                    throw ProxyError.invalid("系统代理已变化，拒绝覆盖，请重新开始抓包会话")
                }
                // Persist original settings before making any changes, so
                // a failed partial update remains recoverable.
                attemptedPublish = true
                try io.persist(backup)
                published = true
                try io.setProxy(backup.service, port)
                // networksetup may return success while another proxy manager
                // immediately changes the active service. Verify both entries.
                let applied = try io.readService(backup.service, devRadarAddress)
                let expectedProxy = NetworkProxyEntry(
                    enabled: true, server: "127.0.0.1", port: port, authenticated: false
                )
                guard applied.http == expectedProxy, applied.https == expectedProxy else {
                    throw ProxyError.invalid("系统代理未正确切换，请点击「恢复原系统代理」")
                }
                ApplicationRunLoop.perform { [weak self] in
                    self?.pendingRecovery = true
                    self?.state = .active
                    self?.message = "已临时切换 \(backup.service) 的系统 HTTP/HTTPS 代理；其他遵循系统代理的应用也可能经过此端口。结束后必须恢复。"
                    self?.resumeQueuedRestore()
                    completion(true)
                }
            } catch {
                let needsRecovery = published || ((try? io.hasBackup()) ?? true)
                let keepOwner = attemptedPublish && needsRecovery
                ApplicationRunLoop.perform { [weak self] in
                    if !keepOwner { self?.lease = nil }
                    self?.pendingRecovery = needsRecovery
                    self?.state = .failed
                    self?.message = "切换失败：\(error.localizedDescription)。如已经修改了系统代理，请立即点击恢复。"
                    self?.resumeQueuedRestore()
                    completion(false)
                }
            }
        }
    }

    /// Keeps the helper alive until restoration succeeds. Otherwise a network
    /// outage could be caused by stopping the proxy before reverting settings.
    func restore(completion: @escaping (Bool) -> Void) {
        restoreWaiters.append((false, completion))
        resumeQueuedRestore()
    }

    // An unrelated instance's live session must not be restored, nor may it
    // trap this instance in a failed quit. Explicit recovery still reports busy.
    func restoreForStop(completion: @escaping (Bool) -> Void) {
        restoreWaiters.append((true, completion))
        resumeQueuedRestore()
    }

    private func resumeQueuedRestore() {
        guard !restoreWaiters.isEmpty, !isPending else { return }
        guard pendingRecovery else { finishRestore(.restored); return }
        let owner: any ProxyJournalLease
        let previouslyOwned = lease != nil
        do {
            if let lease { owner = lease } else { owner = try io.acquireLease() }
        } catch {
            state = .failed
            message = "无法取得系统代理恢复权：" + error.localizedDescription
            finishRestore(error is ProxyLeaseError ? .foreignOwner : .failed)
            return
        }
        self.lease = owner
        state = .restoring
        io.perform { [self, io] in
            defer { withExtendedLifetime(self) {} }
            do {
                // A previous owner may have restored after this instance started.
                // In contrast, a missing journal belonging to *us* is uncertainty.
                if !previouslyOwned, try !io.hasBackup() {
                    ApplicationRunLoop.perform { [weak self] in
                        self?.pendingRecovery = false; self?.lease = nil; self?.state = .idle
                        self?.message = "当前没有待恢复的系统代理记录"
                        self?.finishRestore(.restored)
                    }
                    return
                }
                let backup = try io.load()
                guard backup.restorableOriginal, let port = NetworkProxyBackup.localPort(backup.devRadarAddress) else {
                    throw ProxyError.invalid("原始恢复记录不符合系统代理约束，未修改网络设置")
                }
                let current = try io.readService(backup.service, backup.devRadarAddress)
                // A cancelled authorization may have left the system unchanged.
                // In that case no second elevation prompt should be necessary.
                if current.http != backup.http || current.https != backup.https {
                    let devRadarProxy = NetworkProxyEntry(
                        enabled: true, server: "127.0.0.1", port: port, authenticated: false
                    )
                    // Refuse to overwrite changes made by other VPN/proxy
                    // clients during capture. Either setting can be partially
                    // switched if an administrator command was interrupted.
                    guard (current.http == backup.http || current.http == devRadarProxy),
                          (current.https == backup.https || current.https == devRadarProxy) else {
                        throw ProxyError.invalid("系统代理已被其他程序修改。为避免覆盖新设置，请手动核对原代理并完成恢复")
                    }
                    try io.restoreProxy(backup)
                }
                // Do not delete recovery evidence until BOTH settings are
                // re-read and match the stored snapshot exactly.
                let verified = try io.readService(backup.service, backup.devRadarAddress)
                guard verified.http == backup.http, verified.https == backup.https else {
                    throw ProxyError.invalid("系统代理恢复命令已执行，但验证未通过；恢复记录已保留")
                }
                try io.remove()
                ApplicationRunLoop.perform { [weak self] in
                    self?.lease = nil
                    self?.pendingRecovery = false
                    self?.state = .idle
                    self?.message = "已恢复 \(backup.service) 原有的 HTTP/HTTPS 代理设置"
                    self?.finishRestore(.restored)
                }
            } catch {
                ApplicationRunLoop.perform { [weak self] in
                    self?.state = .failed
                    if !previouslyOwned { self?.lease = nil }
                    self?.message = "恢复失败：\(error.localizedDescription)。系统代理备份仍保留，请重试恢复。"
                    self?.finishRestore(.failed)
                }
            }
        }
    }

    private func finishRestore(_ outcome: RestoreOutcome) {
        let waiting = restoreWaiters
        restoreWaiters.removeAll()
        for waiter in waiting { waiter.complete(outcome == .restored || (outcome == .foreignOwner && waiter.forStop)) }
    }

    private enum ProxyError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            if case .invalid(let reason) = self { return reason }
            return nil
        }
    }

    nonisolated private static func output(_ executable: String, _ args: [String]) throws -> String {
        let result = try ProjectCommand.run(executable: executable, arguments: args, directory: "/",
            timeout: executable == "/usr/bin/osascript" ? 120 : 10).checked()
        return String(decoding: result, as: UTF8.self)
    }

    nonisolated private static func readCurrent(devRadarAddress: String) throws -> NetworkProxyBackup {
        let route = try output("/sbin/route", ["-n", "get", "default"])
        guard let interfaceLine = route.components(separatedBy: .newlines)
            .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("interface:") }),
              let interface = interfaceLine.split(separator: ":", maxSplits: 1).last?
                .trimmingCharacters(in: .whitespacesAndNewlines), !interface.isEmpty else {
            throw ProxyError.invalid("无法识别默认网络接口")
        }
        let services = try output("/usr/sbin/networksetup", ["-listnetworkserviceorder"])
        let lines = services.components(separatedBy: .newlines)
        var service: String?
        for (index, line) in lines.enumerated() where line.contains("Device: \(interface)") {
            guard index > 0 else { continue }
            let previous = lines[index - 1]
            if let closing = previous.firstIndex(of: ")") {
                service = String(previous[previous.index(after: closing)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            break
        }
        guard let service, !service.isEmpty, !service.hasPrefix("*") else {
            throw ProxyError.invalid("默认接口 \(interface) 没有可用网络服务")
        }
        return try readService(service, devRadarAddress: devRadarAddress)
    }

    nonisolated private static func readService(_ service: String, devRadarAddress: String) throws -> NetworkProxyBackup {
        let pac = try output("/usr/sbin/networksetup", ["-getautoproxyurl", service])
        guard !pac.contains("Enabled: Yes") else {
            throw ProxyError.invalid("检测到自动代理配置（PAC），为避免破坏现有网络，不进行系统代理切换")
        }
        let web = try parseProxy(output("/usr/sbin/networksetup", ["-getwebproxy", service]))
        let secure = try parseProxy(output("/usr/sbin/networksetup", ["-getsecurewebproxy", service]))
        return NetworkProxyBackup(service: service, http: web, https: secure, devRadarAddress: devRadarAddress)
    }

    nonisolated private static func parseProxy(_ data: String) throws -> NetworkProxyEntry {
        let dict = Dictionary(uniqueKeysWithValues: data.components(separatedBy: .newlines)
            .compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (String(line[..<colon]), String(line[line.index(after: colon)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            })
        guard let enabled = dict["Enabled"], let server = dict["Server"],
              let rawPort = dict["Port"], let port = Int(rawPort) else {
            throw ProxyError.invalid("网络代理返回格式不受支持")
        }
        return NetworkProxyEntry(
            enabled: enabled == "Yes", server: server, port: port,
            authenticated: dict["Authenticated Proxy Enabled"] != "0"
        )
    }

    nonisolated private static func setProxy(service: String, port: Int) throws {
        let svc = shellQuote(service)
        let commands = [
            "/usr/sbin/networksetup -setwebproxy \(svc) 127.0.0.1 \(port)",
            "/usr/sbin/networksetup -setsecurewebproxy \(svc) 127.0.0.1 \(port)"
        ]
        try runAdmin(commands)
    }

    nonisolated private static func restoreProxy(_ backup: NetworkProxyBackup) throws {
        let svc = shellQuote(backup.service)
        func commands(_ entry: NetworkProxyEntry, isSecure: Bool) -> [String] {
            let operation = isSecure ? "securewebproxy" : "webproxy"
            var result: [String] = []
            if !entry.server.isEmpty && entry.port > 0 && entry.port <= 65535 {
                result.append("/usr/sbin/networksetup -set\(operation) \(svc) \(shellQuote(entry.server)) \(entry.port)")
            }
            result.append("/usr/sbin/networksetup -set\(operation)state \(svc) \(entry.enabled ? "on" : "off")")
            return result
        }
        try runAdmin(commands(backup.http, isSecure: false) + commands(backup.https, isSecure: true))
    }

    nonisolated private static func runAdmin(_ commands: [String]) throws {
        let shell = "set -e; " + commands.joined(separator: "; ")
        let escaped = shell.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        _ = try output("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }

    nonisolated private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
