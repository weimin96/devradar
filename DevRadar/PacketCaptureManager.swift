import AppKit
import Darwin
import Foundation
import Observation

enum PacketCaptureState: String {
    case idle
    case ready
    case authorizing
    case starting
    case capturing
    case stopping
    case completed
    case failed
}

@MainActor @Observable
final class PacketCaptureManager {
    var state = PacketCaptureState.idle
    var applicationName = ""
    var selectedApplicationID = ""
    var packetLines: [String] = []
    var packetCount = 0
    var lastError: String?
    var selectedConnectionCount = 0
    var selectedRemoteEndpoints: [String] = []
    var selectedPIDs: [Int] = []
    var httpsConnections: [HTTPSConnection] = []
    var httpsMonitoringError: String?
    private var httpsReader: HTTPSConnectionReader?

    private var directory: URL?
    private var packetTextLog: URL?
    private var packetTextOffset: UInt64 = 0
    private var packetAccumulator = PacketLineAccumulator()
    private var captureLease: CaptureChildOperations.Lease?
    private var session = CaptureSessionControl()
    private var startupTimedOut = false
    private let child: CaptureChildOperations
    private var timer: Timer?
    private var beganAt: Date?
    private var lastReadAt = Date.distantPast
    private var readingPackets = false
    private let maximumDuration: TimeInterval = 600

    init(child: CaptureChildOperations) { self.child = child }

    convenience init() {
        self.init(child: .system)
        // Finished capture sessions cannot be resumed after an app restart.
        let base = FileManager.default.temporaryDirectory
        let previous = (try? FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        )) ?? []
        for folder in previous where folder.lastPathComponent.hasPrefix("DevRadar-Capture-") {
            let modified = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            if Date().timeIntervalSince(modified) > 3600 {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        // Auxiliary logs are created by mktemp, initially owned by root and
        // then handed to the user. Clean only OUR stale user-owned logs.
        let tempFiles = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: "/private/tmp", isDirectory: true),
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in tempFiles where file.lastPathComponent.hasPrefix("DevRadarPacketText.") {
            guard let info = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let owner = info[.ownerAccountID] as? NSNumber,
                  owner.intValue == Int(getuid()),
                  let modified = info[.modificationDate] as? Date,
                  Date().timeIntervalSince(modified) > 3600
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    var isBusy: Bool {
        state == .authorizing || state == .starting || state == .capturing || state == .stopping
    }

    var canRequestStop: Bool {
        isBusy && (!session.stopRequested || (captureLease != nil && !session.stopDelivered))
    }

    /// A prepared connection monitor has no privileged packet capture yet.
    /// It must be dismissible even when the user never started PCAPNG.
    var canCloseSession: Bool {
        state == .ready || state == .completed || state == .failed
    }

    /// Opens the persistent inspector before authorization. A confirmation
    /// dialog inside MenuBarExtra can disappear while the menu is dismissed.
    func prepare(application: ApplicationTraffic) {
        guard !isBusy else { return }
        let pids = Array(Set(application.pids.filter { $0 > 0 })).sorted()
        guard !pids.isEmpty else {
            lastError = "应用没有可捕获的进程"
            state = .failed
            return
        }
        discardFinishedSession()
        selectedPIDs = pids
        applicationName = application.name
        selectedApplicationID = application.id
        selectedConnectionCount = application.connectionCount
        selectedRemoteEndpoints = Array(application.remoteEndpoints.filter { !$0.isLocal }.map(\.address).prefix(6))
        packetLines = []
        packetCount = 0
        packetAccumulator.reset()
        packetTextOffset = 0
        lastError = nil
        // Begin reading the original process' encrypted TCP/UDP 443
        // connection counters immediately. This never requires CA, admin
        // privileges, a proxy change, or restarting the selected application.
        httpsReader?.stop()
        httpsConnections = []
        httpsMonitoringError = nil
        let reader = HTTPSConnectionReader(pids: pids)
        httpsReader = reader
        reader.onUpdate = { [weak self, weak reader] connections in
            ApplicationRunLoop.perform { [weak self, weak reader] in
                guard let self, let reader, self.httpsReader === reader else { return }
                self.httpsConnections = connections
            }
        }
        reader.onError = { [weak self, weak reader] message in
            ApplicationRunLoop.perform { [weak self, weak reader] in
                guard let self, let reader, self.httpsReader === reader else { return }
                self.httpsMonitoringError = message
            }
        }
        reader.start()
        state = .ready
    }

    /// Called only by the explicit Start button in the inspector window.
    func startPreparedCapture() {
        guard state == .ready || state == .failed,
              !selectedPIDs.isEmpty else { return }
        let pids = selectedPIDs
        let username = NSUserName()
        guard username.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil else {
            lastError = "当前账户名无法用于系统抓包降权"
            state = .failed
            return
        }
        discardFinishedSession()
        packetLines = []
        packetCount = 0
        packetAccumulator.reset()
        packetTextOffset = 0
        lastError = nil
        startupTimedOut = false
        let generation = session.generation
        state = .authorizing

        do {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("DevRadar-Capture-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            directory = folder

            let expression = pids.map { "(pid=\($0) or epid=\($0))" }.joined(separator: " or ")
            // Never silently omit TLS traffic: input methods and many background
            // applications communicate directly over TCP/UDP 443. Metadata-only
            // captures remain encrypted; filtering these ports yields false zeroes.
            let filter = "tcp or udp"
            let capturePath = folder.appendingPathComponent("capture-%Y%m%d%H%M%S.pcapng").path
            let arguments = [
                "/usr/sbin/tcpdump", "-Z", username,
                "-i", "pktap,all", "--apple-md-filter", expression,
                "-n", "-q", "-l", "--print", "-g", "-s", "256", "-U", "-c", "10000",
                "-G", "600", "-W", "1", "-w", capturePath, filter
            ]
            let invocation = arguments.map(Self.shellQuote).joined(separator: " ")

            // The only privileged operation is opening the system pktap
            // device. tcpdump -Z switches to the logged-in user before
            // creating any capture files. No user-writable script runs as root.
            // AppleScript's privileged "do shell script" runs without a
            // controlling terminal. macOS nohup fails in that environment
            // with "can't detach from console: No such process". A background
            // child with all three standard streams redirected survives the
            // AppleScript process exit; no nohup or second application needed.
            //
            // Capture startup stderr into a root-owned, unpredictable mktemp
            // file and return it only if tcpdump exits immediately.
            // Never have a privileged shell truncate a user-controlled path.
            let command = """
            diagnostic=$(/usr/bin/mktemp -t DevRadarCapture) || exit 1
            packetlog=$(/usr/bin/mktemp -p /private/tmp -t DevRadarPacketText) || exit 1
            exec 3>"$packetlog"
            /usr/sbin/chown \(Self.shellQuote(username)) "$packetlog" || exit 1
            /bin/sh -c \(Self.shellQuote("umask 077; ulimit -f 32768; exec \(invocation)")) </dev/null >&3 2>"$diagnostic" &
            child=$!
            sleep 2
            if kill -0 "$child" 2>/dev/null; then
                printf 'STARTED:%s:%s' "$child" "$packetlog"
            else
                printf 'FAILED:%s' "$(/usr/bin/head -c 500 "$diagnostic")"
                /bin/rm -f "$packetlog"
            fi
            /bin/rm -f "$diagnostic"
            """
            let escaped = command
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let source = "do shell script \"\(escaped)\" with administrator privileges"

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let process = Process()
                let stdout = Pipe()
                let stderr = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", source]
                process.standardOutput = stdout
                process.standardError = stderr
                do {
                    try process.run()
                    process.waitUntilExit()
                    let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    let errorText = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    ApplicationRunLoop.perform { [weak self] in
                        guard let self, self.session.generation == generation, self.directory == folder else { return }
                        let response = output.trimmingCharacters(in: .whitespacesAndNewlines)
                        let startParts = response.split(separator: ":", maxSplits: 2)
                        guard process.terminationStatus == 0,
                              startParts.count == 3,
                              startParts[0] == "STARTED",
                              let pid = Int32(startParts[1]), pid > 0,
                              (startParts[2].hasPrefix("/private/tmp/DevRadarPacketText.") ||
                               startParts[2].hasPrefix("/tmp/DevRadarPacketText.")) else {
                            self.lastError = response.hasPrefix("FAILED:")
                                ? "抓包引擎启动失败：\(response.dropFirst("FAILED:".count).isEmpty ? "tcpdump 进程提前退出且未返回诊断内容" : String(response.dropFirst("FAILED:".count)))"
                                : errorText.isEmpty ? "管理员授权失败或被取消：\(response)" : errorText
                            self.state = .failed
                            return
                        }
                        self.didStartChild(pid, textLog: URL(fileURLWithPath: String(startParts[2])))
                    }
                } catch {
                    ApplicationRunLoop.perform { [weak self] in
                        guard let self, self.session.generation == generation else { return }
                        self.state = .failed
                        self.lastError = error.localizedDescription
                    }
                }
            }
        } catch {
            lastError = error.localizedDescription
            state = .failed
        }
    }

    // Called after the authorization receipt is validated. Registration and
    // observation precede all stop signals, including startup-timeout cleanup.
    func didStartChild(_ pid: pid_t, textLog: URL) {
        guard state == .authorizing || state == .stopping, captureLease == nil else { return }
        captureLease = child.register(pid)
        packetTextLog = textLog
        beganAt = child.now()
        state = .starting
        let generation = session.generation
        timer = child.schedule { [weak self] in
            guard let self, self.session.generation == generation else { return }
            self.refresh()
        }
        if session.stopRequested { stop() } else { refresh() }
    }

    func stop() {
        guard isBusy else { return }
        session.requestStop()
        state = .stopping
        guard let lease = captureLease, !session.stopDelivered else { return }
        switch child.interrupt(lease) {
        case .noLongerOwned:
            timer?.invalidate()
            timer = nil
            captureLease = nil
            state = startupTimedOut || captureFile() == nil ? .failed : .completed
            if !startupTimedOut { lastError = "抓包进程已退出或身份已变化，未发送停止信号" }
            readCapturedPackets()
        case .sent:
            session.didSendStop()
        case .unconfirmed:
            lastError = startupTimedOut
                ? "启动超时且尚未确认停止，请重试停止抓包"
                : "停止抓包失败：无法确认进程已停止，请重试"
        }
    }

    func clear() {
        guard !isBusy else { return }
        discardFinishedSession()
        httpsReader?.stop()
        httpsReader = nil
        httpsConnections = []
        httpsMonitoringError = nil
        state = .idle
        applicationName = ""
        selectedApplicationID = ""
        selectedPIDs = []
        selectedConnectionCount = 0
        selectedRemoteEndpoints = []
        packetLines = []
        packetCount = 0
        lastError = nil
    }

    func saveCapture() {
        guard state == .completed, let source = captureFile() else {
            lastError = "没有可导出的数据包"
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "DevRadar-Capture.pcapng"
        if panel.runModal() == .OK, let target = panel.url {
            do {
                if FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
                try FileManager.default.copyItem(at: source, to: target)
            } catch {
                lastError = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func refresh() {
        guard state == .starting || state == .capturing || state == .stopping else { return }
        let file = captureFile()
        if state == .starting, file != nil {
            state = .capturing
        }
        if let lease = captureLease, child.exited(lease) {
            captureLease = nil
            timer?.invalidate()
            timer = nil
            state = startupTimedOut || file == nil ? .failed : .completed
            if state == .failed && !startupTimedOut {
                lastError = "抓包后台进程已退出，未生成 PCAPNG 文件。可能是 tcpdump / pktap 权限不足或启动参数不被支持。已停止启动，请勿把此状态当作没有网络流量。"
            }
            readCapturedPackets()
            return
        }
        if state == .starting, let beganAt,
           child.now().timeIntervalSince(beganAt) > 12 {
            startupTimedOut = true
            lastError = "管理员授权后 12 秒内未生成抓包文件，已请求停止"
            stop()
            return
        }
        if let beganAt, child.now().timeIntervalSince(beganAt) >= maximumDuration, state == .capturing {
            stop()
        }
        if Date().timeIntervalSince(lastReadAt) >= 1 {
            readCapturedPackets()
        }
    }

    private func readCapturedPackets() {
        guard !readingPackets, let source = packetTextLog else { return }
        readingPackets = true
        lastReadAt = Date()
        let offset = packetTextOffset
        let generation = session.generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let file = try FileHandle(forReadingFrom: source)
                defer { try? file.close() }
                try file.seek(toOffset: offset)
                let data = try file.read(upToCount: 256 * 1024) ?? Data()
                ApplicationRunLoop.perform { [weak self] in
                    guard let self, self.session.generation == generation, self.packetTextLog == source else { return }
                    self.readingPackets = false
                    self.packetTextOffset += UInt64(data.count)
                    self.packetAccumulator.ingest(data)
                    self.packetCount = self.packetAccumulator.count
                    self.packetLines = self.packetAccumulator.lines
                    // A busy capture may leave more than one read-sized
                    // chunk at shutdown. Drain it without rescanning the file.
                    if self.state == .completed && data.count == 256 * 1024 {
                        self.readCapturedPackets()
                    }
                }
            } catch {
                ApplicationRunLoop.perform { [weak self] in
                    guard let self, self.session.generation == generation, self.packetTextLog == source else { return }
                    self.readingPackets = false
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    private func captureFile() -> URL? {
        guard let directory else { return nil }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        )) ?? []
        return files.first {
            $0.lastPathComponent.hasPrefix("capture-") && $0.pathExtension == "pcapng"
        }
    }

    private func discardFinishedSession() {
        guard !isBusy else { return }
        session.reset()
        readingPackets = false
        timer?.invalidate()
        timer = nil
        captureLease = nil
        if let packetTextLog {
            try? FileManager.default.removeItem(at: packetTextLog)
            self.packetTextLog = nil
        }
        packetTextOffset = 0
        packetAccumulator.reset()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
            self.directory = nil
        }
    }

    nonisolated private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
