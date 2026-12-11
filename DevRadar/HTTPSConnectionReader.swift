import Foundation

/// One non-privileged native nettop reader for the explicitly selected PIDs.
/// It does not alter the system proxy, inspect TLS payloads or start any app.
final class HTTPSConnectionReader {
    var onUpdate: (([HTTPSConnection]) -> Void)?
    var onError: ((String) -> Void)?
    private let pids: [Int]
    private let queue = DispatchQueue(label: "devradar.https.socket", qos: .utility)
    private var tracker: HTTPSConnectionTracker
    private let makeProcess: ([Int]) -> Process
    private var process: Process?
    private var stdin: Pipe?
    private var stdout: Pipe?
    private var pending = Data()
    private var running = false
    private var lastPublishedAt = Date.distantPast

    init(pids: [Int], makeProcess: (([Int]) -> Process)? = nil) {
        self.makeProcess = makeProcess ?? { pids in
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            task.arguments = ["-q", "/dev/null", "/usr/bin/nettop", "-n", "-x", "-L", "0",
                              "-s", "2", "-J", "bytes_in,bytes_out"] +
                pids.flatMap { ["-p", String($0)] }
            return task
        }
        self.pids = Array(Set(pids.filter { $0 > 0 })).sorted().prefix(16).map { $0 }
        tracker = HTTPSConnectionTracker(pids: self.pids)
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.running, self.tracker.failure == nil, !self.pids.isEmpty else { return }
            self.running = true
            let task = self.makeProcess(self.pids)
            let stdout = Pipe(), stdin = Pipe()
            task.standardInput = stdin
            task.standardOutput = stdout
            task.standardError = FileHandle.nullDevice
            self.process = task
            self.stdin = stdin
            self.stdout = stdout
            stdout.fileHandleForReading.readabilityHandler = { [weak self, weak task] handle in
                let data = handle.availableData
                guard !data.isEmpty else { return }
                self?.queue.async { [weak self, weak task] in
                    guard let self, let task, self.running, self.process === task else { return }
                    self.ingest(data)
                }
            }
            task.terminationHandler = { [weak self] child in
                self?.queue.async { [weak self] in
                    guard let self, self.process === child else { return }
                    if self.running {
                        self.onError?("逐连接网络监控已结束，请重新选择应用")
                    }
                    self.running = false
                    self.stdout?.fileHandleForReading.readabilityHandler = nil
                    self.process = nil
                    self.stdout = nil
                    self.stdin = nil
                }
            }
            do {
                try task.run()
            } catch {
                self.running = false
                self.onError?(error.localizedDescription)
            }
        }
    }

    func stop() {
        // Retain the reader until termination completes even if its owner
        // immediately replaces the selected application.
        queue.async { [self] in stopOnQueue() }
    }

    private func stopOnQueue(interactiveQuit: Bool = true) {
        running = false
        stdout?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        // nettop reacts to 'q' while running inside script's pseudo-tty.
        if process?.isRunning == true {
            // Fatal input may arrive as the helper is exiting: do not write to
            // its potentially already closed pipe on the numeric-error path.
            if interactiveQuit { try? stdin?.fileHandleForWriting.write(contentsOf: Data("q".utf8)) }
            process?.terminate()
        }
        process = nil; stdout = nil; stdin = nil
        pending.removeAll(keepingCapacity: false)
    }

    private func ingest(_ data: Data) {
        pending.append(data)
        if pending.count > 1024 * 1024 { pending.removeAll(); return }
        var latest = false
        while let newLine = pending.firstIndex(of: 10) {
            let line = String(decoding: pending[..<newLine], as: UTF8.self)
            pending.removeSubrange(...newLine)
            do {
                if try tracker.consume(line: line, at: Date()) { latest = true }
            } catch {
                // No snapshot from this chunk is published. Consumers retain only
                // earlier confirmed evidence; automatic sessions finish reader-error.
                stopOnQueue(interactiveQuit: false)
                onError?(error.localizedDescription)
                return
            }
        }
        if latest, Date().timeIntervalSince(lastPublishedAt) >= 1 {
            lastPublishedAt = Date()
            onUpdate?(tracker.observed443Connections)
        }
    }
}
