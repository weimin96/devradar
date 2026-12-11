import AppKit
import Foundation
import Observation
import UserNotifications

@Observable
final class NetworkTrafficMonitor {
    var processes: [ProcessTraffic] = []
    var applications: [ApplicationTraffic] = []
    var totalDownloadBytesPerSecond = 0
    var totalUploadBytesPerSecond = 0
    var history1DayApplications: [HistoricalApplicationTraffic] = []
    var history3DayApplications: [HistoricalApplicationTraffic] = []
    var history7DayApplications: [HistoricalApplicationTraffic] = []
    var history1DayTotals = TrafficTotals.zero
    var history3DayTotals = TrafficTotals.zero
    var history7DayTotals = TrafficTotals.zero
    var lastError: String?
    private(set) var historyClearError: String?
    var isRunning = false
    private(set) var uploadAnalysis: [String: TrafficAnalysisBuffer] = [:]
    let automaticHTTPSEvidence: AutomaticHTTPSEvidenceManager

    private let sampleInterval = 2
    // All primary readers, including after a failed quit/restart, serialize
    // enrichment and per-PID counters on this one queue.
    private let sampleQueue = DispatchQueue(label: "devradar.network.nettop", qos: .utility)
    private var historyPublication = UUID()
    private var sampleClearCutoff: TimeInterval = 0 // sampleQueue only
    private var analysisClearCutoff: TimeInterval = 0 // main thread only
    private let activityRetention: TimeInterval = 300
    private let historyStore: NetworkTrafficHistoryStore
    private let historyQueue = DispatchQueue(label: "devradar.network.history", qos: .utility)
    private var historyError: String?
    private(set) var isClearingHistory = false
    private var generation = UUID()
    private var reader: NettopTrafficReader?
    private var externalReader: NettopTrafficReader?
    private let incidentClock = IncidentMaintenanceClock()
    private var uploadMonitoringError: String?
    private var analysisInspectedAt: Date?
    private var pidOwnership = TrafficPIDOwnership() // primary reader queue
    private var publishedOwners: [Int: TrafficProcessBirth] = [:] // main queue
    private var inputMethodProcesses: [Int: String] = [:]
    private var inputMethodsObservedAt = Date.distantPast
    private var cumulativeByPID: [Int: (download: UInt64, upload: UInt64)] = [:]
    private var cumulativeByApplicationID: [String: (download: UInt64, upload: UInt64)] = [:]
    let connectionInspection = ConnectionInspectionOwner()
    private var primaryLedger = NettopPrimaryLedger() // sampleQueue only; same epoch as both cumulative maps
    private(set) var primaryFrameError: String? // main queue; independent of history, reader and evidence failures
    private var frameNumber = 0
    private var lastHistoryRefreshAt = Date.distantPast
    private var highUploadFramesByApplicationID: [String: Int] = [:]
    private var lastNetworkAlertAtByApplicationID: [String: Date] = [:]

    init(historyStore: NetworkTrafficHistoryStore = NetworkTrafficHistoryStore(),
         evidence: AutomaticHTTPSEvidenceManager = AutomaticHTTPSEvidenceManager()) {
        self.historyStore = historyStore
        self.automaticHTTPSEvidence = evidence
        connectionInspection.didInvalidate = { [weak self] in self?.clearPublishedConnections() }
        refreshHistorySnapshots()
    }

    func start() {
        if let reader {
            // Explicit reconnect from the monitoring page after a terminal failure.
            // Each reader ignores start while healthy or already backing off.
            reader.start()
            externalReader?.start()
            return
        }

        let session = UUID()
        generation = session
        publishedOwners.removeAll(keepingCapacity: true)
        connectionInspection.beginSession(session)
        incidentClock.start(every: .seconds(sampleInterval)) { [weak self] in
            guard let self, self.generation == session else { return }
            self.maintainIncidents(at: ProcessInfo.processInfo.systemUptime)
        }
        let reader = NettopTrafficReader(interval: sampleInterval, queue: sampleQueue)
        reader.onFrame = { [weak self] frame in
            self?.handleFrame(frame, session: session)
        }
        reader.onFailure = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.generation == session else { return }
                self.interruptIncidents()
                self.lastError = message
                self.isRunning = false
            }
        }
        let externalReader = NettopTrafficReader(interval: sampleInterval, externalOnly: true)
        externalReader.onFrame = { [weak self] frame in self?.handleExternalFrame(frame, session: session) }
        externalReader.onFailure = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.generation == session else { return }
                self.interruptIncidents()
                self.uploadMonitoringError = message
                self.lastError = message
                self.highUploadFramesByApplicationID.removeAll(keepingCapacity: true)
            }
        }
        self.reader = reader
        self.externalReader = externalReader
        isRunning = true
        reader.start()
        externalReader.start()
    }

    func stop(completion: @escaping (Bool) -> Void) {
        generation = UUID()
        incidentClock.stop()
        interruptIncidents()
        connectionInspection.beginSession(nil)
        reader?.stop()
        reader = nil
        externalReader?.stop()
        externalReader = nil
        isRunning = false
        highUploadFramesByApplicationID.removeAll(keepingCapacity: true)
        let evidenceSaved = automaticHTTPSEvidence.stopAll()
        historyQueue.async { [self] in
            let result = Result { try self.historyStore.flush() }
            ApplicationRunLoop.perform {
                switch result {
                case .success:
                    if !evidenceSaved { self.lastError = self.automaticHTTPSEvidence.lastError }
                    completion(evidenceSaved)
                case .failure(let error):
                    self.historyError = "网络记录保存失败：\(error.localizedDescription)"
                    self.lastError = self.historyError
                    completion(false)
                }
            }
        }
    }

    func clearTrafficHistory() {
        guard !isClearingHistory else { return }
        isClearingHistory = true
        historyClearError = nil
        historyPublication = UUID()
        historyQueue.async { [self] in
            let result = Result { try self.historyStore.clear() }
            DispatchQueue.main.async {
                switch result {
                case .success:
                    // The history deletion has committed. Do not claim these
                    // independent files are atomically cleared, or resurrect
                    // committed history when an evidence deletion fails.
                    if !self.automaticHTTPSEvidence.clearSavedRecords() {
                        self.historyClearError = "流量历史已清空，连接证据未全部清空。"
                            + (self.automaticHTTPSEvidence.lastError ?? "请重试。")
                    }
                    // A worker may still be enriching a frame. Reset on its
                    // queue and only reopen writes after the matching UI reset.
                    self.sampleQueue.async { [self] in
                        let cutoff = ProcessInfo.processInfo.systemUptime
                        self.sampleClearCutoff = cutoff
                        self.cumulativeByPID.removeAll(keepingCapacity: true)
                        self.primaryLedger = NettopPrimaryLedger()
                        DispatchQueue.main.async {
                            self.analysisClearCutoff = cutoff
                            self.historyError = nil
                            self.lastError = self.uploadMonitoringError ?? self.automaticHTTPSEvidence.lastError
                            self.resetTrafficHistory()
                            self.isClearingHistory = false
                        }
                    }
                case .failure(let error):
                    self.isClearingHistory = false
                    self.historyClearError = "流量历史未清空；未改动连接证据。\(error.localizedDescription)"
                    self.lastError = self.historyClearError
                }
            }
        }
    }

    private func resetTrafficHistory() {
        uploadAnalysis.removeAll()
        cumulativeByApplicationID.removeAll(keepingCapacity: true)

        processes = processes.map { process in
            ProcessTraffic(
                pid: process.pid,
                processName: process.processName,
                downloadBytesPerSecond: process.downloadBytesPerSecond,
                uploadBytesPerSecond: process.uploadBytesPerSecond,
                downloadedDeltaBytes: 0,
                uploadedDeltaBytes: 0,
                downloadedBytes: 0,
                uploadedBytes: 0,
                directory: process.directory,
                projectDirectory: process.projectDirectory,
                executablePath: process.executablePath,
                command: process.command,
                launchSourceName: process.launchSourceName,
                launchSourceBundlePath: process.launchSourceBundlePath,
                launchSourceBundleIdentifier: process.launchSourceBundleIdentifier,
                connectionCount: process.connectionCount,
                remoteEndpoints: process.remoteEndpoints
            )
        }

        var resetApplicationTotals: [String: (download: UInt64, upload: UInt64)] = [:]
        applications = ApplicationTrafficProjection.aggregate(processes, cumulativeTotals: &resetApplicationTotals)
        cumulativeByApplicationID = resetApplicationTotals
        refreshHistorySnapshots()
        lastHistoryRefreshAt = Date()
    }

    func traffic(for pid: Int) -> ProcessTraffic? {
        processes.first { $0.pid == pid }
    }

    private func clearPublishedConnections() {
        analysisInspectedAt = nil
        for index in processes.indices where processes[index].connectionCount != 0 || !processes[index].remoteEndpoints.isEmpty {
            processes[index].connectionCount = 0
            processes[index].remoteEndpoints = []
        }
        for index in applications.indices where applications[index].connectionCount != 0 || !applications[index].remoteEndpoints.isEmpty {
            applications[index].connectionCount = 0
            applications[index].remoteEndpoints = []
        }
    }

    func inspectOpenProjectFiles(
        for pids: [Int],
        completion: @escaping ([OpenProjectFile]) -> Void
    ) {
        let processNames = Dictionary(uniqueKeysWithValues: processes
            .filter { pids.contains($0.pid) }
            .map { ($0.pid, $0.processName) })

        DispatchQueue.global(qos: .utility).async {
            let files = Self.openProjectFiles(for: pids, processNames: processNames)
            DispatchQueue.main.async {
                completion(files)
            }
        }
    }

    private func maintainIncidents(at uptime: TimeInterval) {
        let active = Set(applications.map(\.id))
        for id in Array(uploadAnalysis.keys) {
            guard let buffer = uploadAnalysis[id] else { continue }
            if buffer.maintenanceDue(at: uptime) { uploadAnalysis[id]?.advance(to: uptime) }
            if !active.contains(id), uploadAnalysis[id]?.retainsIncidents == false {
                uploadAnalysis.removeValue(forKey: id)
            }
        }
    }

    private func interruptIncidents() {
        let uptime = ProcessInfo.processInfo.systemUptime
        for id in Array(uploadAnalysis.keys) { uploadAnalysis[id]?.interrupt(at: uptime) }
    }

    private func handleExternalFrame(_ frame: NettopFrame, session: UUID) {
        let externalUploadRates: [Int: Int]
        do {
            externalUploadRates = try NettopUploadRates.parse(frame.lines, interval: sampleInterval)
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == session else { return }
                self.interruptIncidents()
                self.uploadMonitoringError = error.localizedDescription
                self.lastError = error.localizedDescription
                self.highUploadFramesByApplicationID.removeAll(keepingCapacity: true)
            }
            return
        }
        // External and primary readers run independently. Bind actual rows (including measured zeros)
        // to the observed incarnation before dispatch; a missing owner never matches.
        let uploadOwners = TrafficPIDOwnership.identities(Set(externalUploadRates.keys),
            at: frame.observedAt.addingTimeInterval(-Double(sampleInterval)), read: TrafficProcessBirth.read)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == session, self.isRunning, !self.isClearingHistory,
                  frame.isAfterClear(self.analysisClearCutoff) else { return }
            let verifiedRates = externalUploadRates.filter { pid, _ in
                TrafficPIDOwnership.agrees(pid, uploadOwners, self.publishedOwners)
            }
            self.uploadMonitoringError = nil
            let now = frame.observedAt
            let processesByPID = Dictionary(uniqueKeysWithValues: self.processes.map { ($0.pid, $0) })
            for application in self.applications {
                let app = ApplicationTrafficProjection.externalUploadSnapshot(application,
                    verifiedRates: verifiedRates, byPID: processesByPID)
                guard UploadObservationCoverage.hasSample(pids: application.pids, reported: externalUploadRates, verified: verifiedRates) else {
                    self.automaticHTTPSEvidence.missingSample(for: app.id)
                    continue
                }
                var buffer = self.uploadAnalysis[app.id] ?? TrafficAnalysisBuffer()
                let previousSpikeID = buffer.incidents.last?.id
                buffer.append(
                    at: now, uptime: frame.receivedUptime,
                    upload: app.uploadBytesPerSecond,
                    download: app.downloadBytesPerSecond,
                    applicationName: app.name,
                    observedPIDs: app.pids,
                    connectionSnapshot: self.analysisInspectedAt.map { observedAt in
                        EvidenceConnectionSnapshot(
                            capturedAt: observedAt,
                            endpoints: Array(app.remoteEndpoints.filter { !$0.isLocal }
                                .prefix(24).map {
                                    EvidenceEndpoint(
                                        address: $0.address,
                                        transport: $0.transport,
                                        state: $0.state
                                    )
                                })
                        )
                    }
                )
                self.uploadAnalysis[app.id] = buffer
                self.automaticHTTPSEvidence.observe(
                    application: app,
                    newlyDetectedSpike: previousSpikeID != buffer.incidents.last?.id &&
                        buffer.incidents.last?.triggeredAt == now,
                    at: now
                )
            }
            self.evaluateNetworkAlerts(externalUploadRates: verifiedRates)
        }
    }

    private func handleFrame(_ frame: NettopFrame, session: UUID) {
        // A frame fully received before clear can still be waiting for its debounce timer.
        guard frame.isAfterClear(sampleClearCutoff) else { return }
        let accepted: NettopPrimaryLedger.Frame
        do {
            guard let value = try primaryLedger.accept(frame.lines, interval: sampleInterval) else { return }
            accepted = value
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == session, frame.isAfterClear(self.analysisClearCutoff) else { return }
                self.primaryFrameError = error.localizedDescription
            }
            return
        }
        let ratesByPID = accepted.rows
        let totalDownload = accepted.totalDownload, totalUpload = accepted.totalUpload
        let now = Date()
        frameNumber += 1
        // Keep the original discovery cadence. A cached input method or socket
        // is usable only if the current incarnation already existed at discovery.
        if frameNumber == 1 || frameNumber.isMultiple(of: 6) {
            let previousPIDs = Set(inputMethodProcesses.keys)
            inputMethodsObservedAt = now
            inputMethodProcesses = Self.runningInputMethodProcesses()
            for pid in previousPIDs.subtracting(inputMethodProcesses.keys) {
                pidOwnership.context[pid]?.lastActive = nil
            }
        }
        let inspection = connectionInspection.frame(session: session, number: frameNumber, at: now,
            read: Self.connectionSnapshotsForAllProcesses)
        let recent = pidOwnership.context.compactMap { pid, state in
            state.lastActive.map { now.timeIntervalSince($0) <= activityRetention } == true ? pid : nil
        }
        let busy = Set(ratesByPID.compactMap { pid, row in
            row.downloadDelta > 0 || row.uploadDelta > 0 ? pid : nil
        })
        let watched = Set(recent).union(busy).union(inputMethodProcesses.keys).union(inspection.discovered.keys)
        // Cheap kernel birth lookup for watched PIDs only, not all idle nettop rows.
        // nettop deltas cover an interval, not an instant. If a replacement
        // was born during that interval the row stays raw for this frame.
        pidOwnership.reconcile(watched, at: frame.observedAt.addingTimeInterval(-Double(sampleInterval)),
            name: { ratesByPID[$0]?.name }, counters: &cumulativeByPID, read: TrafficProcessBirth.read)
        for pid in busy where pidOwnership.owners[pid] != nil {
            guard let row = ratesByPID[pid] else { continue }
            pidOwnership.context[pid, default: .init()].lastActive = now
            pidOwnership.context[pid]?.name = row.name
            pidOwnership.account(pid, download: row.downloadDelta, upload: row.uploadDelta, counters: &cumulativeByPID)
        }
        for (pid, path) in inputMethodProcesses where pidOwnership.owners[pid]?.existed(at: inputMethodsObservedAt) == true {
            pidOwnership.context[pid, default: .init()].lastActive = now
            pidOwnership.context[pid]?.executable = path
            pidOwnership.context[pid]?.resolvedExecutable = true
            if pidOwnership.context[pid]?.name == nil {
                pidOwnership.context[pid]?.name = URL(fileURLWithPath: path).lastPathComponent
            }
        }
        if let sample = inspection.sample {
            for (pid, name) in inspection.discovered where pidOwnership.owners[pid]?.existed(at: sample.capturedAt) == true {
                pidOwnership.context[pid, default: .init()].lastActive = now
                if pidOwnership.context[pid]?.name == nil { pidOwnership.context[pid]?.name = name }
            }
        }

        // An unreadable owner still contributes its raw frame rate and bytes,
        // but no metadata, cross-frame accumulator, or negative cache is reused.
        let visible = Set(pidOwnership.context.compactMap { $0.value.lastActive != nil ? $0.key : nil }).union(busy)
        let active = visible.map { pid in
            let row = ratesByPID[pid]
            return (pid: pid, name: row?.name ?? pidOwnership.context[pid]?.name ?? "process",
                    download: row?.download ?? 0, upload: row?.upload ?? 0)
        }.sorted { lhs, rhs in
            if lhs.upload != rhs.upload { return lhs.upload > rhs.upload }
            if lhs.download != rhs.download { return lhs.download > rhs.download }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        let verified = active.map(\.pid).filter { pidOwnership.owners[$0] != nil }
        let dirPIDs = verified.prefix(24).filter { pidOwnership.context[$0]?.resolvedDirectory != true }
        if !dirPIDs.isEmpty {
            let results = PortScanner.workingDirectories(for: dirPIDs)
            for pid in dirPIDs {
                pidOwnership.context[pid]?.directory = results[pid]
                pidOwnership.context[pid]?.resolvedDirectory = true
            }
        }
        let exePIDs = Array(verified.lazy.filter { self.pidOwnership.context[$0]?.resolvedExecutable != true }.prefix(96))
        if !exePIDs.isEmpty {
            let results = Self.executablePaths(for: exePIDs)
            for pid in exePIDs {
                pidOwnership.context[pid]?.executable = results[pid]
                    ?? NSRunningApplication(processIdentifier: pid_t(pid))?.executableURL?.path
                pidOwnership.context[pid]?.resolvedExecutable = true
            }
        }
        let originPIDs = Array(verified.lazy.filter { self.pidOwnership.context[$0]?.resolvedOrigin != true }.prefix(96))
        if !originPIDs.isEmpty {
            let results = Self.processOrigins(for: originPIDs, directories: pidOwnership.context.compactMapValues(\.directory))
            for pid in originPIDs {
                pidOwnership.context[pid]?.origin = results[pid]
                pidOwnership.context[pid]?.resolvedOrigin = true
            }
        }
        // Slow metadata commands may span a PID reuse. Verify just the enriched
        // subset again before publishing. Stable, already-enriched rows cost one query.
        for pid in Set(dirPIDs).union(exePIDs).union(originPIDs) {
            if TrafficProcessBirth.read(pid) != pidOwnership.owners[pid] {
                pidOwnership.invalidate(pid, counters: &cumulativeByPID)
            }
        }
        let owners = pidOwnership.owners
        let snapshots = active.compactMap { item -> ProcessTraffic? in
            let pid = item.pid
            guard owners[pid] != nil || busy.contains(pid) else { return nil }
            let context = pidOwnership.context[pid]
            let directory = context?.directory
            let origin = context?.origin
            let projectDirectory = Self.meaningfulProjectDirectory(from: directory) ?? origin?.inferredProjectDirectory
            let downloadDelta = ratesByPID[pid]?.downloadDelta ?? 0
            let uploadDelta = ratesByPID[pid]?.uploadDelta ?? 0
            let cumulative = cumulativeByPID[pid] ?? (downloadDelta, uploadDelta)
            return ProcessTraffic(
                pid: pid, processName: item.name,
                downloadBytesPerSecond: item.download, uploadBytesPerSecond: item.upload,
                downloadedDeltaBytes: downloadDelta, uploadedDeltaBytes: uploadDelta,
                downloadedBytes: cumulative.download, uploadedBytes: cumulative.upload,
                directory: directory, projectDirectory: projectDirectory,
                executablePath: context?.executable, command: origin?.command,
                launchSourceName: origin?.launchSourceName, launchSourceBundlePath: origin?.launchSourceBundlePath,
                launchSourceBundleIdentifier: origin?.launchSourceBundleIdentifier,
                connectionCount: 0, remoteEndpoints: []
            )
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == session else { return }
            self.primaryFrameError = nil
            // Last-close can race both lsof itself and this queued UI update.
            let sample = self.connectionInspection.accepted(inspection.sample)
            let processes = snapshots.map { process in
                guard let sample, owners[process.pid]?.existed(at: sample.capturedAt) == true,
                      let socket = sample.byPID[process.pid] else { return process }
                var enriched = process
                enriched.connectionCount = socket.count
                enriched.remoteEndpoints = socket.endpoints
                return enriched
            }
            self.publishedOwners = owners
            self.processes = processes
            var applicationTotals = self.cumulativeByApplicationID
            self.applications = ApplicationTrafficProjection.aggregate(processes, cumulativeTotals: &applicationTotals)
            self.analysisInspectedAt = sample?.capturedAt
            self.cumulativeByApplicationID = applicationTotals
            if !self.isClearingHistory {
                let applications = self.applications
                let publication = self.historyPublication
                self.historyQueue.async { [self] in
                    let result = Result { try self.historyStore.record(applications: applications, observedAt: frame.observedAt) }
                    DispatchQueue.main.async {
                        guard self.historyPublication == publication, self.generation == session else { return }
                        switch result {
                        case .success: self.historyError = nil
                        case .failure(let error): self.historyError = "网络记录保存失败：\(error.localizedDescription)"
                        }
                        self.lastError = self.uploadMonitoringError ?? self.historyError ?? self.automaticHTTPSEvidence.lastError
                    }
                }
            }
            let now = Date()
            if !self.isClearingHistory && now.timeIntervalSince(self.lastHistoryRefreshAt) >= 10 {
                self.refreshHistorySnapshots()
                self.lastHistoryRefreshAt = now
            }
            self.totalDownloadBytesPerSecond = totalDownload
            self.totalUploadBytesPerSecond = totalUpload
            self.lastError = self.uploadMonitoringError ?? self.historyError ?? self.automaticHTTPSEvidence.lastError
            self.isRunning = true
        }
    }


    func requestNetworkAlertPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func evaluateNetworkAlerts(externalUploadRates: [Int: Int]) {
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: "networkAlertEnabled") as? Bool ?? true
        guard enabled else {
            highUploadFramesByApplicationID.removeAll(keepingCapacity: true)
            return
        }

        let thresholdMBps = defaults.object(forKey: "networkAlertThresholdMBps") as? Double ?? 5
        let thresholdBytesPerSecond = Int(thresholdMBps * 1_024 * 1_024)
        let ignoredApplications = IgnoreRules.strings(
            from: defaults.string(forKey: IgnoreRules.networkApplicationsKey) ?? "[]"
        )
        let activeIDs = Set(applications.map(\.id))
        highUploadFramesByApplicationID = highUploadFramesByApplicationID.filter { activeIDs.contains($0.key) }

        for application in applications {
            guard !ignoredApplications.contains(application.id) else {
                highUploadFramesByApplicationID[application.id] = 0
                continue
            }

            let uploadRate = application.pids.reduce(0) { $0 + (externalUploadRates[$1] ?? 0) }
            if uploadRate >= thresholdBytesPerSecond {
                let frames = (highUploadFramesByApplicationID[application.id] ?? 0) + 1
                highUploadFramesByApplicationID[application.id] = frames
                guard frames >= 2 else { continue }

                let now = Date()
                if let previous = lastNetworkAlertAtByApplicationID[application.id],
                   now.timeIntervalSince(previous) < 600 {
                    continue
                }
                lastNetworkAlertAtByApplicationID[application.id] = now
                deliverNetworkAlert(application, uploadRate: uploadRate, thresholdMBps: thresholdMBps)
            } else {
                highUploadFramesByApplicationID[application.id] = 0
            }
        }
    }

    private func deliverNetworkAlert(_ application: ApplicationTraffic, uploadRate: Int, thresholdMBps: Double) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "异常上传提醒"
        let rate = Double(uploadRate) / 1_024 / 1_024
        content.body = String(
            format: "%@ 持续上传 %.1f MB/s，超过 %.0f MB/s 阈值",
            application.name,
            rate,
            thresholdMBps
        )
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "network-upload-\(application.id)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )

        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                center.add(request)
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { center.add(request) }
                }
            default:
                break
            }
        }
    }

    private func refreshHistorySnapshots() {
        let publication = historyPublication
        historyQueue.async { [self] in
            let asOf = Date()
            let oneDay = historyStore.snapshot(days: 1, asOf: asOf)
            let threeDays = historyStore.snapshot(days: 3, asOf: asOf)
            let sevenDays = historyStore.snapshot(days: 7, asOf: asOf)
            let loadError = historyStore.loadError.map { "网络记录读取失败：\($0.localizedDescription)" }
            DispatchQueue.main.async {
                guard self.historyPublication == publication, !self.isClearingHistory else { return }
                self.history1DayApplications = oneDay.applications
                self.history3DayApplications = threeDays.applications
                self.history7DayApplications = sevenDays.applications
                self.history1DayTotals = oneDay.totals
                self.history3DayTotals = threeDays.totals
                self.history7DayTotals = sevenDays.totals
                if let loadError { self.historyError = loadError; self.lastError = loadError }
            }
        }
    }

    private static func executablePaths(for pids: [Int]) -> [Int: String] {
        guard !pids.isEmpty else { return [:] }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = [
            "-p", pids.map(String.init).joined(separator: ","),
            "-o", "pid=",
            "-o", "comm=",
        ]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            var result: [Int: String] = [:]
            for rawLine in output.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty,
                      let split = line.firstIndex(where: { $0.isWhitespace }),
                      let pid = Int(line[..<split]) else { continue }
                let path = line[split...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty {
                    result[pid] = path
                }
            }
            return result
        } catch {
            return [:]
        }
    }

    private static func runningInputMethodProcesses() -> [Int: String] {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,comm="]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { return [:] }
            var found: [Int: String] = [:]
            for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard let split = trimmed.firstIndex(where: { $0.isWhitespace }),
                      let pid = Int(trimmed[..<split]) else { continue }
                let path = trimmed[split...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard path.hasPrefix("/Library/Input Methods/") ||
                      path.hasPrefix(NSHomeDirectory() + "/Library/Input Methods/"),
                      path.contains(".app/Contents/") else { continue }
                found[pid] = path
            }
            return found
        } catch {
            return [:]
        }
    }

    private static func processOrigins(
        for pids: [Int],
        directories: [Int: String]
    ) -> [Int: TrafficProcessOrigins] {
        guard !pids.isEmpty else { return [:] }

        let commands = processCommands(for: pids)
        let parents = parentPIDMap()
        return Dictionary(uniqueKeysWithValues: pids.map { pid in
            let command = commands[pid]
            let launcher = launchSource(for: pid, parents: parents)
            let inferredProjectDirectory = projectDirectoryFromCommand(command)
            return (
                pid,
                TrafficProcessOrigins(
                    command: command,
                    launchSourceName: launcher?.name,
                    launchSourceBundlePath: launcher?.bundlePath,
                    launchSourceBundleIdentifier: launcher?.bundleIdentifier,
                    inferredProjectDirectory: meaningfulProjectDirectory(from: directories[pid])
                        ?? inferredProjectDirectory
                )
            )
        })
    }

    private static func processCommands(for pids: [Int]) -> [Int: String] {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = [
            "-ww",
            "-p", pids.map(String.init).joined(separator: ","),
            "-o", "pid=",
            "-o", "command=",
        ]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            var result: [Int: String] = [:]
            for rawLine in output.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty,
                      let split = line.firstIndex(where: { $0.isWhitespace }),
                      let pid = Int(line[..<split]) else { continue }
                let command = line[split...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !command.isEmpty {
                    result[pid] = command
                }
            }
            return result
        } catch {
            return [:]
        }
    }

    private static func parentPIDMap() -> [Int: Int] {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-axo", "pid=,ppid="]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            var result: [Int: Int] = [:]
            for line in output.components(separatedBy: .newlines) {
                let columns = line.split(whereSeparator: { $0.isWhitespace })
                guard columns.count >= 2,
                      let pid = Int(columns[0]),
                      let ppid = Int(columns[1]) else { continue }
                result[pid] = ppid
            }
            return result
        } catch {
            return [:]
        }
    }

    private static func launchSource(
        for pid: Int,
        parents: [Int: Int]
    ) -> (name: String, bundlePath: String, bundleIdentifier: String?)? {
        var currentPID = parents[pid]
        var depth = 0

        while let candidatePID = currentPID, candidatePID > 1, depth < 12 {
            if let runningApplication = NSRunningApplication(processIdentifier: pid_t(candidatePID)),
               let executableURL = runningApplication.executableURL,
               let appURL = ApplicationTrafficProjection.outermostApplicationURL(for: executableURL),
               appURL.standardizedFileURL.path != Bundle.main.bundleURL.standardizedFileURL.path {
                let bundle = Bundle(url: appURL)
                let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? appURL.deletingPathExtension().lastPathComponent
                return (name, appURL.path, bundle?.bundleIdentifier)
            }
            currentPID = parents[candidatePID]
            depth += 1
        }
        return nil
    }

    private static func projectDirectoryFromCommand(_ command: String?) -> String? {
        guard let command, !command.isEmpty else { return nil }
        let home = NSHomeDirectory()
        let ignoredPrefixes = [
            "\(home)/.nvm/",
            "\(home)/.npm/",
            "\(home)/.pnpm/",
            "\(home)/.local/",
            "\(home)/Library/",
            "/opt/homebrew/",
            "/usr/",
        ]
        let tokens = command.split(whereSeparator: { $0.isWhitespace }).dropFirst()

        for rawToken in tokens {
            var token = String(rawToken).trimmingCharacters(in: CharacterSet(charactersIn: "\"'(),[]{}"))
            if token.hasPrefix("~") {
                token = token.replacingOccurrences(of: "~", with: home, options: [.anchored])
            }
            guard token.hasPrefix(home) else { continue }
            guard !ignoredPrefixes.contains(where: { token.hasPrefix($0) }) else { continue }

            let path = URL(fileURLWithPath: token).standardizedFileURL.path
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            let directory = isDirectory.boolValue
                ? path
                : URL(fileURLWithPath: path).deletingLastPathComponent().path
            if let projectDirectory = meaningfulProjectDirectory(from: directory) {
                return projectDirectory
            }
        }
        return nil
    }

    private static func meaningfulProjectDirectory(from directory: String?) -> String? {
        guard let projectDirectory = PortScanner.projectDirectory(from: directory) else { return nil }
        let normalized = URL(fileURLWithPath: projectDirectory).standardizedFileURL.path
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        return normalized == home ? nil : normalized
    }

    nonisolated private static func connectionSnapshotsForAllProcesses() -> (
        snapshots: [Int: ConnectionSnapshot],
        processNames: [Int: String]
    ) {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-i", "-n", "-P", "-FpcnPT"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            let output = String(decoding: data, as: UTF8.self)
            var currentPID: Int?
            var currentTransport = "TCP"
            var currentState: String?
            var currentRemote: String?
            var endpointsByPID: [Int: Set<RemoteEndpoint>] = [:]
            var counts: [Int: Int] = [:]
            var names: [Int: String] = [:]

            func flushConnection() {
                guard let pid = currentPID, let remote = currentRemote, !remote.isEmpty else {
                    currentRemote = nil
                    currentState = nil
                    return
                }
                endpointsByPID[pid, default: []].insert(
                    RemoteEndpoint(
                        transport: currentTransport,
                        address: remote,
                        state: currentState
                    )
                )
                counts[pid, default: 0] += 1
                currentRemote = nil
                currentState = nil
            }

            for line in output.components(separatedBy: .newlines) {
                guard let prefix = line.first else { continue }
                let value = String(line.dropFirst())
                switch prefix {
                case "p":
                    flushConnection()
                    currentPID = Int(value)
                    currentTransport = "TCP"
                    currentState = nil
                case "c":
                    if let currentPID, !value.isEmpty {
                        names[currentPID] = value
                    }
                case "f":
                    flushConnection()
                case "P":
                    currentTransport = value
                case "T":
                    if value.hasPrefix("ST=") {
                        currentState = String(value.dropFirst(3))
                    }
                case "n":
                    guard currentPID != nil,
                          let arrowRange = value.range(of: "->") else { continue }
                    let remote = String(value[arrowRange.upperBound...])
                    if !remote.isEmpty {
                        currentRemote = remote
                    }
                default:
                    continue
                }
            }
            flushConnection()

            let pids = Set(endpointsByPID.keys).union(counts.keys)
            let snapshots = Dictionary(uniqueKeysWithValues: pids.map { pid in
                let endpoints = endpointsByPID[pid, default: []].sorted { lhs, rhs in
                    if lhs.isLocal != rhs.isLocal { return !lhs.isLocal }
                    return lhs.address.localizedCaseInsensitiveCompare(rhs.address) == .orderedAscending
                }
                return (pid, ConnectionSnapshot(count: counts[pid, default: 0], endpoints: endpoints))
            })
            return (snapshots, names)
        } catch {
            return ([:], [:])
        }
    }

    private static func openProjectFiles(
        for pids: [Int],
        processNames: [Int: String]
    ) -> [OpenProjectFile] {
        guard !pids.isEmpty else { return [] }

        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = [
            "-a",
            "-p", pids.map(String.init).joined(separator: ","),
            "-Fpn",
        ]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            let home = NSHomeDirectory()
            let output = String(decoding: data, as: UTF8.self)
            var currentPID: Int?
            var seen = Set<String>()
            var files: [OpenProjectFile] = []

            for line in output.components(separatedBy: .newlines) {
                guard let prefix = line.first else { continue }
                let value = String(line.dropFirst())
                if prefix == "p" {
                    currentPID = Int(value)
                    continue
                }
                guard prefix == "n",
                      let currentPID,
                      value.hasPrefix(home),
                      isInterestingProjectFile(value),
                      !PortScanner.isSystemPath(value) else {
                    continue
                }

                let key = "\(currentPID):\(value)"
                guard seen.insert(key).inserted else { continue }
                let parent = URL(fileURLWithPath: value).deletingLastPathComponent().path
                files.append(
                    OpenProjectFile(
                        pid: currentPID,
                        processName: processNames[currentPID] ?? "process",
                        path: value,
                        projectDirectory: PortScanner.projectDirectory(from: parent)
                    )
                )
            }

            return files.sorted { lhs, rhs in
                let lhsProject = lhs.projectDirectory != nil
                let rhsProject = rhs.projectDirectory != nil
                if lhsProject != rhsProject { return lhsProject }
                if lhs.projectDirectory != rhs.projectDirectory {
                    return (lhs.projectDirectory ?? "") < (rhs.projectDirectory ?? "")
                }
                return lhs.path.localizedCaseInsensitiveCompare(rhs.path) == .orderedAscending
            }
        } catch {
            return []
        }
    }

    private static func isInterestingProjectFile(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent.lowercased()
        let extensionName = url.pathExtension.lowercased()
        let sourceExtensions: Set<String> = [
            "c", "cc", "cpp", "css", "dart", "go", "h", "hpp", "html",
            "java", "js", "json", "jsx", "kt", "kts", "md", "mjs", "php",
            "properties", "py", "rb", "rs", "scss", "sh", "sql", "swift",
            "toml", "ts", "tsx", "vue", "xml", "yaml", "yml",
        ]
        let projectFileNames: Set<String> = [
            ".env", ".env.local", ".env.production", "dockerfile", "gemfile",
            "go.mod", "package.json", "pnpm-lock.yaml", "pom.xml", "pyproject.toml",
            "requirements.txt", "settings.gradle", "settings.gradle.kts",
        ]
        return sourceExtensions.contains(extensionName) || projectFileNames.contains(name)
    }
}
