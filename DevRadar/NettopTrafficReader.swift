import Foundation

nonisolated struct NettopFrame {
    /// Time the last complete, non-empty row was received, before queueing,
    /// process enrichment, UI publication, or local history I/O.
    let observedAt: Date
    let receivedUptime: TimeInterval
    let lines: [String]

    func isAfterClear(_ cutoff: TimeInterval) -> Bool { receivedUptime >= cutoff }
}

/// Each child process gets its own baseline and byte stream. Old pipe
/// callbacks and replaced debounce timers cannot complete a newer frame.
nonisolated struct NettopFrameStream {
    static let debounce: TimeInterval = 0.1
    private(set) var id: UUID?
    private var partial = Data()
    private var lines: [String] = []
    private var observedAt: Date?
    private var observedUptime: TimeInterval = 0
    private var lastArrival: TimeInterval?
    private var ticket: UInt64 = 0
    private var discardedBaseline = false

    mutating func start() -> UUID {
        self = Self()
        let next = UUID()
        id = next
        return next
    }
    mutating func stop() { self = Self() }

    mutating func receive(_ data: Data, at date: Date, uptime: TimeInterval, stream: UUID) -> (prior: NettopFrame?, ticket: UInt64)? {
        guard id == stream, !data.isEmpty else { return nil }
        // When enrichment stalls the serial queue, two byte batches that
        // arrived seconds apart may run back-to-back before the timer fires.
        let prior = lastArrival.map { uptime - $0 >= Self.debounce } == true ? finish() : nil
        lastArrival = uptime
        partial.append(data)
        while let index = partial.firstIndex(of: 0x0A) {
            let line = String(decoding: partial[partial.startIndex..<index], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            partial.removeSubrange(partial.startIndex...index)
            if !line.isEmpty { lines.append(line); observedAt = date; observedUptime = uptime }
        }
        ticket &+= 1
        return (prior, ticket)
    }

    mutating func flush(stream: UUID, ticket expected: UInt64) -> NettopFrame? {
        guard id == stream, ticket == expected else { return nil }
        return finish()
    }

    private mutating func finish() -> NettopFrame? {
        guard let observedAt, !lines.isEmpty else { return nil }
        let frame = NettopFrame(observedAt: observedAt, receivedUptime: observedUptime, lines: lines)
        lines.removeAll(keepingCapacity: true)
        self.observedAt = nil
        guard discardedBaseline else { discardedBaseline = true; return nil }
        return frame
    }
}

/// Queue-local retry budget. A child that only prints its initial counters
/// or one transient frame is not recovered: require three consecutive rate frames.
nonisolated struct NettopRestartBudget {
    private let delays: [TimeInterval]
    private var used = 0
    private var healthyFrames = 0

    init(delays: [TimeInterval] = [1, 2, 4, 8]) {
        self.delays = delays
    }

    mutating func nextDelay() -> TimeInterval? {
        healthyFrames = 0
        guard used < delays.count else { return nil }
        defer { used += 1 }
        return delays[used]
    }

    mutating func deliveredFrame(hasCounters: @autoclosure () -> Bool) {
        guard used > 0 else { return }
        guard hasCounters() else { healthyFrames = 0; return }
        healthyFrames += 1
        if healthyFrames == 3 { reset() }
    }

    mutating func reset() { used = 0; healthyFrames = 0 }
}

nonisolated final class NettopTrafficReader: @unchecked Sendable {
    var onFrame: ((NettopFrame) -> Void)?
    var onFailure: ((String) -> Void)?

    private let hasUsableCounters: ([String]) -> Bool
    private let makeProcess: () -> Process
    private let queue: DispatchQueue
    // Mutable child/stream state below is owned exclusively by queue.
    private var run: UUID?
    private var restartBudget: NettopRestartBudget
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var frames = NettopFrameStream()
    private var flushWork: DispatchWorkItem?

    init(interval: Int, externalOnly: Bool = false,
         queue: DispatchQueue = DispatchQueue(label: "devradar.network.nettop", qos: .utility),
         restartBudget: NettopRestartBudget = NettopRestartBudget(),
         makeProcess: (() -> Process)? = nil) {
        self.restartBudget = restartBudget
        hasUsableCounters = { lines in
            if !externalOnly {
                // A good row next to a malformed one isn't a healthy primary frame.
                var fresh = NettopPrimaryLedger()
                return (try? fresh.accept(lines, interval: interval)?.rows.isEmpty) == false
            }
            return lines.contains { line in
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard fields.count >= 3, !fields[0].contains("<->"),
                      let dot = fields[0].lastIndex(of: "."), dot != fields[0].startIndex,
                      let pid = Int32(fields[0][fields[0].index(after: dot)...]), pid > 0 else { return false }
                return UInt64(fields[1]) != nil && UInt64(fields[2]) != nil
            }
        }
        self.queue = queue
        self.makeProcess = makeProcess ?? {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            task.arguments = ["-q", "/dev/null", "/usr/bin/nettop"] +
                NettopUploadRates.arguments(interval: interval, externalOnly: externalOnly)
            return task
        }
    }

    func start() {
        queue.async { [self] in
            guard run == nil else { return }
            let id = UUID()
            restartBudget.reset()
            run = id
            spawn(run: id)
        }
    }

    func stop() {
        // Retain until cleanup: the monitor releases its reader immediately.
        queue.async { [self] in
            run = nil
            process?.terminationHandler = nil
            if let process, process.isRunning { process.terminate() }
            cleanup()
        }
    }

    private func spawn(run id: UUID) {
        guard run == id, process == nil else { return }
        let child = frames.start()
        let task = makeProcess()
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = stderr
        // Keep the pseudo-TTY's input open so nettop does not busy-spin.
        stdinPipe = stdin; stdoutPipe = stdout; stderrPipe = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            let arrivedAt = Date(), uptime = ProcessInfo.processInfo.systemUptime
            guard !data.isEmpty, let self else { return }
            self.queue.async { [self] in
                guard let batch = self.frames.receive(data, at: arrivedAt, uptime: uptime, stream: child) else { return }
                if let frame = batch.prior { self.deliver(frame) }
                self.flushWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, let frame = self.frames.flush(stream: child, ticket: batch.ticket) else { return }
                    self.deliver(frame)
                }
                self.flushWork = work
                self.queue.asyncAfter(deadline: .now() + NettopFrameStream.debounce, execute: work)
            }
        }
        task.terminationHandler = { [weak self] stopped in
            let status = stopped.terminationStatus
            self?.queue.async { [weak self] in
                guard let self, self.frames.id == child else { return }
                self.cleanup()
                self.scheduleRestart(run: id, reason: "网络采样子进程已退出（状态 \(status)）")
            }
        }
        do {
            try task.run()
            process = task
        } catch {
            cleanup()
            scheduleRestart(run: id, reason: "无法启动网络监控：\(error.localizedDescription)")
        }
    }

    private func deliver(_ frame: NettopFrame) {
        // Only inspect rows while recovering. Banners or bad rows alone do
        // not make a repeatedly failing child healthy.
        restartBudget.deliveredFrame(hasCounters: hasUsableCounters(frame.lines))
        onFrame?(frame)
    }

    private func scheduleRestart(run id: UUID, reason: String) {
        guard run == id else { return }
        guard let delay = restartBudget.nextDelay() else {
            run = nil
            onFailure?("\(reason)。已停止自动重试，重新打开网络监控页面可重试。")
            return
        }
        onFailure?("\(reason)，\(delay.formatted()) 秒后重试。")
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.spawn(run: id) }
    }

    private func cleanup() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        flushWork?.cancel(); flushWork = nil
        frames.stop()
        process = nil; stdinPipe = nil; stdoutPipe = nil; stderrPipe = nil
    }
}

/// A process delta is unsigned, its displayed rate must fit the signed UI model,
/// and its PID must round-trip through Darwin pid_t. Headers/banners are not rows.
nonisolated struct NettopProcessRow: Equatable {
    let pid: Int
    let name: String
    var download: Int
    var upload: Int
    var downloadDelta: UInt64
    var uploadDelta: UInt64

    fileprivate static func classify(_ line: String, interval: Int) throws -> Input {
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ",", omittingEmptySubsequences: false)
        guard let first = fields.first else { return .noise }
        let process = first.trimmingCharacters(in: .whitespaces)
        if process.isEmpty {
            guard fields.dropFirst().contains(where: { !$0.isEmpty }) else { return .noise }
            guard fields.count >= 3, fields[1] == "bytes_in", fields[2] == "bytes_out" else {
                throw NettopPrimaryLedger.Fault.layout
            }
            return .header
        }
        guard !process.contains("<->"), let dot = process.lastIndex(of: "."), dot != process.startIndex else { return .noise }
        let suffix = process[process.index(after: dot)...]
        guard !suffix.isEmpty, suffix.utf8.allSatisfy({ (48...57).contains($0) }) else { return .noise }
        guard let id = Int32(suffix) else { throw NettopPrimaryLedger.Fault.pid }
        guard id > 0 else { return .noise } // kernel PID zero is not a user process
        let pid = Int(id)
        guard fields.count >= 3, let incoming = UInt64(fields[1]), let outgoing = UInt64(fields[2]) else {
            throw NettopPrimaryLedger.Fault.counter(pid)
        }
        guard let down = Int(exactly: incoming / UInt64(interval)), let up = Int(exactly: outgoing / UInt64(interval)) else {
            throw NettopPrimaryLedger.Fault.range
        }
        return .row(Self(pid: pid, name: String(process[..<dot]), download: down, upload: up,
                         downloadDelta: incoming, uploadDelta: outgoing))
    }
    fileprivate enum Input { case noise, header, row(NettopProcessRow) }
}

/// One accepted frame is published in full or not at all. Bound all raw incoming
/// and outgoing bytes since the last counter reset, so no downstream PID/app
/// subset can overflow UInt64, even across accepted frames. Queue-owned.
nonisolated struct NettopPrimaryLedger {
    enum Fault: LocalizedError, Equatable {
        case interval, layout, pid, counter(Int), conflictingNames(Int), range, lifetime
        var errorDescription: String? {
            let reason: String
            switch self {
            case .interval: reason = "采样间隔无效"
            case .layout: reason = "采样列顺序不匹配"
            case .pid: reason = "PID 超出系统范围"
            case .counter(let pid): reason = "进程 \(pid) 的字节计数无效"
            case .conflictingNames(let pid): reason = "同一帧内进程 \(pid) 名称冲突"
            case .range: reason = "帧计数或速率超出范围"
            case .lifetime: reason = "本次监控累计字节超出范围"
            }
            return "主流量采样：\(reason)，已忽略整帧。"
        }
    }
    struct Frame: Equatable {
        fileprivate(set) var rows: [Int: NettopProcessRow] = [:]
        fileprivate(set) var totalDownload = 0
        fileprivate(set) var totalUpload = 0
    }
    private(set) var acceptedDownload: UInt64 = 0
    private(set) var acceptedUpload: UInt64 = 0

    mutating func accept(_ lines: [String], interval: Int) throws -> Frame? {
        guard interval > 0 else { throw Fault.interval }
        func add<T: FixedWidthInteger>(_ a: T, _ b: T, _ fault: Fault = .range) throws -> T {
            let sum = a.addingReportingOverflow(b)
            guard !sum.overflow else { throw fault }
            return sum.partialValue
        }
        var frame = Frame(), hasInput = false
        var nextDownload = acceptedDownload, nextUpload = acceptedUpload
        for line in lines {
            switch try NettopProcessRow.classify(line, interval: interval) {
            case .noise: continue
            case .header: hasInput = true
            case .row(var row):
                hasInput = true
                frame.totalDownload = try add(frame.totalDownload, row.download)
                frame.totalUpload = try add(frame.totalUpload, row.upload)
                nextDownload = try add(nextDownload, row.downloadDelta, .lifetime)
                nextUpload = try add(nextUpload, row.uploadDelta, .lifetime)
                if let prev = frame.rows[row.pid] {
                    guard prev.name == row.name else { throw Fault.conflictingNames(row.pid) }
                    // All quantities are nonnegative and the whole-frame/lifetime
                    // bounds above cover even repeated rows for the same PID.
                    row.download += prev.download; row.upload += prev.upload
                    row.downloadDelta += prev.downloadDelta; row.uploadDelta += prev.uploadDelta
                }
                frame.rows[row.pid] = row
            }
        }
        guard hasInput else { return nil }
        acceptedDownload = nextDownload; acceptedUpload = nextUpload
        return frame
    }
}
