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

nonisolated final class NettopTrafficReader: @unchecked Sendable {
    var onFrame: ((NettopFrame) -> Void)?
    var onFailure: ((String) -> Void)?

    private let makeProcess: () -> Process
    private let queue: DispatchQueue
    // Mutable child/stream state below is owned exclusively by queue.
    private var run: UUID?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var frames = NettopFrameStream()
    private var flushWork: DispatchWorkItem?

    init(interval: Int, externalOnly: Bool = false,
         queue: DispatchQueue = DispatchQueue(label: "devradar.network.nettop", qos: .utility),
         makeProcess: (() -> Process)? = nil) {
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
                if let frame = batch.prior { self.onFrame?(frame) }
                self.flushWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, let frame = self.frames.flush(stream: child, ticket: batch.ticket) else { return }
                    self.onFrame?(frame)
                }
                self.flushWork = work
                self.queue.asyncAfter(deadline: .now() + NettopFrameStream.debounce, execute: work)
            }
        }
        task.terminationHandler = { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.frames.id == child else { return }
                self.cleanup()
                self.scheduleRestart(run: id)
            }
        }
        do {
            try task.run()
            process = task
        } catch {
            cleanup()
            onFailure?("无法启动网络监控：\(error.localizedDescription)")
            scheduleRestart(run: id)
        }
    }

    private func scheduleRestart(run id: UUID) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.spawn(run: id) }
    }

    private func cleanup() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        flushWork?.cancel(); flushWork = nil
        frames.stop()
        process = nil; stdinPipe = nil; stdoutPipe = nil; stderrPipe = nil
    }
}

nonisolated enum NettopProcessRow {
    static func parse(_ line: String, interval: Int) -> (
        pid: Int,
        name: String,
        download: Int,
        upload: Int,
        downloadDelta: Int,
        uploadDelta: Int
    )? {
        guard interval > 0 else { return nil }
        let columns = line.split(separator: ",", omittingEmptySubsequences: false)
        guard columns.count >= 3 else { return nil }

        let processField = String(columns[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !processField.isEmpty, !processField.contains("<->") else { return nil }

        let processParts = processField.split(separator: ".", omittingEmptySubsequences: false)
        guard processParts.count >= 2,
              let pid = Int(processParts.last ?? ""),
              pid > 0 else {
            return nil
        }

        let name = processParts.dropLast().joined(separator: ".")
        guard !name.isEmpty else { return nil }

        let downloadDelta = max(0, Int(columns[1]) ?? 0)
        let uploadDelta = max(0, Int(columns[2]) ?? 0)
        let download = downloadDelta / interval
        let upload = uploadDelta / interval
        return (pid, name, download, upload, downloadDelta, uploadDelta)
    }
}
