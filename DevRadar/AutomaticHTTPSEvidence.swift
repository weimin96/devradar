import Foundation
import Observation

/// Explicitly metadata-only, automatic on an upload anomaly. This starts
/// non-privileged nettop for a bounded time, NOT tcpdump, MITM, or HTTPS body
/// capture. Records are local and never uploaded.
@Observable
final class AutomaticHTTPSEvidenceManager {
    private final class Running {
        let id = UUID()
        let app: ApplicationTraffic
        let triggeredAt: Date
        let startedAt: Date
        let reader: HTTPSConnectionReader
        var captured: [AutomaticHTTPSObservation] = []
        var timer: Timer?
        var error: String?

        init(app: ApplicationTraffic, triggeredAt: Date, reader: HTTPSConnectionReader) {
            self.app = app
            self.triggeredAt = triggeredAt
            self.startedAt = Date()
            self.reader = reader
        }
    }

    var records: [AutomaticHTTPSRecord] { archive.records }
    private(set) var activeApps: Set<String> = []
    var lastError: String? { archive.lastError }

    @ObservationIgnored private var sessions: [String: Running] = [:]
    @ObservationIgnored private var recentTriggers: [String: Date] = [:]
    @ObservationIgnored private var highSampleCount: [String: Int] = [:]

    private static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DevRadar/AutomaticHTTPS", isDirectory: true)
    }

    private let archive: AutomaticHTTPSRecordArchive

    convenience init(directory: URL = AutomaticHTTPSEvidenceManager.defaultDirectory) {
        self.init(archive: AutomaticHTTPSRecordArchive(directory: directory))
    }

    init(archive: AutomaticHTTPSRecordArchive) {
        self.archive = archive
    }

    /// A missing frame breaks the run of consecutive high observations.
    func missingSample(for applicationID: String) {
        highSampleCount.removeValue(forKey: applicationID)
    }

    func observe(application: ApplicationTraffic, newlyDetectedSpike: Bool, at now: Date) {
        let enabled = (UserDefaults.standard.object(forKey: "automaticHTTPSConnectionEvidence") as? Bool) ?? true
        let ignored = IgnoreRules.strings(
            from: UserDefaults.standard.string(forKey: IgnoreRules.networkApplicationsKey) ?? "[]"
        )
        guard enabled, !ignored.contains(application.id) else {
            highSampleCount.removeValue(forKey: application.id)
            return
        }
        let warningRate = UserDefaults.standard.object(forKey: "networkAlertThresholdMBps") as? Double ?? 5
        let threshold = Int(max(1, warningRate) * 1_048_576)
        let count = application.uploadBytesPerSecond >= threshold
            ? min(3, (highSampleCount[application.id] ?? 0) + 1) : 0
        highSampleCount[application.id] = count
        guard AutomaticHTTPSPolicy.shouldBegin(
            now: now, pids: application.pids,
            uploadRate: application.uploadBytesPerSecond, newSpike: newlyDetectedSpike,
            consecutiveHighSamples: count,
            activeCount: sessions.count, lastCapture: recentTriggers[application.id]
        ) else { return }
        guard archive.acceptsNewSession() else { return }
        begin(application: application, triggeredAt: now)
    }

    @discardableResult
    func stopAll() -> Bool {
        for key in Array(sessions.keys) { finish(key: key, status: "stopped") }
        highSampleCount.removeAll()
        return archive.flush()
    }

    @discardableResult
    func clearSavedRecords() -> Bool {
        _ = stopAll()
        guard archive.clear() else { return false }
        recentTriggers.removeAll()
        return true
    }

    @discardableResult
    func deleteRecord(_ record: AutomaticHTTPSRecord) -> Bool {
        archive.delete(record)
    }

    private func begin(application: ApplicationTraffic, triggeredAt: Date) {
        let reader = HTTPSConnectionReader(pids: application.pids)
        let session = Running(app: application, triggeredAt: triggeredAt, reader: reader)
        sessions[application.id] = session
        recentTriggers[application.id] = triggeredAt
        activeApps.insert(application.id)
        reader.onUpdate = { [weak self, weak session] connections in
            DispatchQueue.main.async {
                guard let self, let session,
                      self.sessions[session.app.id] === session else { return }
                let time = Date()
                let flows = Array(connections.prefix(80)).map { connection in
                    AutomaticHTTPSFlow(
                        id: connection.id, pid: connection.pid,
                        transport: connection.transport, remoteAddress: connection.remoteAddress,
                        classification: connection.protocolLabel,
                        uploadedBytes: connection.uploadedBytes, downloadedBytes: connection.downloadedBytes
                    )
                }
                let observation = AutomaticHTTPSObservation(timestamp: time, flows: flows)
                if let last = session.captured.last,
                   time.timeIntervalSince(last.timestamp) < 1.5 {
                    // nettop may deliver multiple rows in separate chunks.
                    // Replace the partial current frame instead of filling the
                    // 32-observation limit in the first few milliseconds.
                    session.captured[session.captured.count - 1] = observation
                } else if session.captured.count < 32 {
                    session.captured.append(observation)
                }
            }
        }
        reader.onError = { [weak self, weak session] error in
            DispatchQueue.main.async {
                guard let self, let session,
                      self.sessions[session.app.id] === session else { return }
                session.error = error
                self.finish(key: session.app.id, status: "reader-error")
            }
        }
        reader.start()
        session.timer = Timer.scheduledTimer(withTimeInterval: AutomaticHTTPSPolicy.duration, repeats: false) { [weak self] _ in
            self?.finish(key: application.id, status: "completed")
        }
    }

    private func finish(key: String, status: String) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        session.timer?.invalidate()
        session.reader.stop()
        activeApps.remove(key)
        let record = AutomaticHTTPSRecord(
            id: session.id, applicationID: session.app.id,
            applicationName: session.app.name,
            pids: session.app.pids,
            triggeredAt: session.triggeredAt,
            triggerUploadBytesPerSecond: session.app.uploadBytesPerSecond,
            monitorStartedAt: session.startedAt, monitorFinishedAt: Date(),
            status: session.error.map { "\(status): \($0)" } ?? status,
            observations: session.captured
        )
        archive.append(record)
    }
}
