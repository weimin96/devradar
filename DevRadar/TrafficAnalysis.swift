import Foundation

struct UploadRateSample: Identifiable, Codable {
    let date: Date
    let uploadBytesPerSecond: Int
    let downloadBytesPerSecond: Int
    var id: Date { date }
}

struct UploadSpike: Identifiable {
    let date: Date
    let bytesPerSecond: Int
    let uptime: TimeInterval
    var id: Date { date }
}

struct EvidenceEndpoint: Codable, Hashable {
    let address: String
    let transport: String
    let state: String?
}

/// Capturing a socket snapshot does not establish that upload bytes reached
/// any of these endpoints. Time correlation is the strongest available claim.
struct EvidenceConnectionSnapshot: Codable, Hashable {
    let capturedAt: Date
    let endpoints: [EvidenceEndpoint]
}

enum IncidentObservationState: String, Codable {
    case collecting, windowElapsed, missingSamples, interrupted

    var label: String {
        switch self {
        case .collecting: "速率采样中"
        case .windowElapsed: "观察窗口已结束"
        case .missingSamples: "观察窗口已结束，有采样缺口"
        case .interrupted: "监测已中断，仅保留实测样本"
        }
    }
}

struct UploadIncident: Identifiable, Codable {
    let id: UUID
    let applicationName: String
    let observedPIDs: [Int]
    let triggeredAt: Date
    let triggerBytesPerSecond: Int
    let windowEnd: Date // requested wall-clock end, for display/export only
    var samples: [UploadRateSample]
    var connections: [EvidenceConnectionSnapshot]
    var observationState: IncidentObservationState
    // Keep the v2 JSON bit for old readers; partial evidence is never "complete".
    var isComplete: Bool { observationState == .windowElapsed }
    var peakUploadBytesPerSecond: Int {
        samples.map(\.uploadBytesPerSecond).max() ?? triggerBytesPerSecond
    }
}

extension UploadIncident {
    private enum Keys: String, CodingKey {
        case id, applicationName, observedPIDs, triggeredAt, triggerBytesPerSecond, windowEnd,
             samples, connections, isComplete, observationState
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(UUID.self, forKey: .id)
        applicationName = try c.decode(String.self, forKey: .applicationName)
        observedPIDs = try c.decode([Int].self, forKey: .observedPIDs)
        triggeredAt = try c.decode(Date.self, forKey: .triggeredAt)
        triggerBytesPerSecond = try c.decode(Int.self, forKey: .triggerBytesPerSecond)
        windowEnd = try c.decode(Date.self, forKey: .windowEnd)
        samples = try c.decode([UploadRateSample].self, forKey: .samples)
        connections = try c.decode([EvidenceConnectionSnapshot].self, forKey: .connections)
        observationState = try c.decodeIfPresent(IncidentObservationState.self, forKey: .observationState)
            ?? (c.decode(Bool.self, forKey: .isComplete) ? .windowElapsed : .collecting)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(applicationName, forKey: .applicationName)
        try c.encode(observedPIDs, forKey: .observedPIDs)
        try c.encode(triggeredAt, forKey: .triggeredAt)
        try c.encode(triggerBytesPerSecond, forKey: .triggerBytesPerSecond)
        try c.encode(windowEnd, forKey: .windowEnd)
        try c.encode(samples, forKey: .samples)
        try c.encode(connections, forKey: .connections)
        try c.encode(observationState, forKey: .observationState)
        try c.encode(isComplete, forKey: .isComplete)
    }
}

/// Receive uptime owns deadlines, cooldown, retention and observation ordering.
/// Wall times are evidence, not a timer; a clock correction must not change the window.
struct TrafficAnalysisBuffer {
    private struct RatePoint { let uptime: TimeInterval; let sample: UploadRateSample }
    private struct ConnectionPoint { let uptime: TimeInterval; let snapshot: EvidenceConnectionSnapshot }
    private struct Window {
        let start: TimeInterval
        var lastObservation: TimeInterval
        var hasGap = false
        var incident: UploadIncident
    }
    private var points: [RatePoint] = []
    private var windows: [Window] = []
    private var connections: [ConnectionPoint] = []
    private(set) var spikes: [UploadSpike] = []
    private var uninterruptedCount = 0
    var samples: [UploadRateSample] { points.map(\.sample) }
    var incidents: [UploadIncident] { windows.map(\.incident) }
    private static let duration: TimeInterval = 20
    private static let retention: TimeInterval = 1800
    // Allow ordinary jitter on the 2 s cadence, not a whole missing sample.
    private static let maxGap: TimeInterval = 3
    var peakUploadBytesPerSecond: Int { points.map(\.sample.uploadBytesPerSecond).max() ?? 0 }
    var currentUploadBytesPerSecond: Int { points.last?.sample.uploadBytesPerSecond ?? 0 }

    func maintenanceDue(at now: TimeInterval) -> Bool {
        windows.contains {
            now - $0.start >= Self.retention ||
            ($0.incident.observationState == .collecting && now - $0.start >= Self.duration)
        }
    }
    var retainsIncidents: Bool { !windows.isEmpty }

    mutating func advance(to now: TimeInterval) {
        guard now.isFinite else { return }
        windows.removeAll { now - $0.start >= Self.retention }
        for i in windows.indices where windows[i].incident.observationState == .collecting &&
            now - windows[i].start >= Self.duration {
            let tail = Self.duration - (windows[i].lastObservation - windows[i].start)
            windows[i].incident.observationState = windows[i].hasGap || tail > Self.maxGap ? .missingSamples : .windowElapsed
        }
    }

    mutating func interrupt(at now: TimeInterval) {
        advance(to: now)
        for i in windows.indices where windows[i].incident.observationState == .collecting {
            windows[i].incident.observationState = .interrupted
        }
        uninterruptedCount = 0
        connections.removeAll(keepingCapacity: true)
    }

    mutating func append(
        at date: Date, uptime: TimeInterval,
        upload: Int, download: Int,
        applicationName: String = "", observedPIDs: [Int] = [],
        connectionSnapshot: EvidenceConnectionSnapshot? = nil
    ) {
        guard uptime.isFinite, uptime >= 0,
              points.last.map({ uptime > $0.uptime }) ?? true else { return }
        // Use a half-open [start, start+20) interval. A heartbeat and a frame at
        // exactly the boundary have identical results regardless of callback order.
        advance(to: uptime)
        let safeUpload = max(0, upload)
        if let connectionSnapshot {
            let age = date.timeIntervalSince(connectionSnapshot.capturedAt)
            if (0...8).contains(age), connections.last?.snapshot.capturedAt != connectionSnapshot.capturedAt {
                connections.append(.init(uptime: uptime - age, snapshot: connectionSnapshot))
            }
        }
        connections.removeAll { uptime - $0.uptime > 20 }
        if let last = points.last, uptime - last.uptime > Self.maxGap { uninterruptedCount = 0 }
        let baseline = points.suffix(min(8, uninterruptedCount)).map(\.sample.uploadBytesPerSecond).sorted()
        let median = baseline.isEmpty ? 0 : baseline[baseline.count / 2]
        let previous = points.last?.sample.uploadBytesPerSecond ?? 0
        func reachesThreshold(_ rate: Int) -> Bool { rate >= 1_048_576 && rate / 4 >= median }
        let isSpike = uninterruptedCount >= 4 && reachesThreshold(safeUpload) && !reachesThreshold(previous) &&
            (spikes.last.map { uptime - $0.uptime >= 20 } ?? true)
        if isSpike { spikes.append(.init(date: date, bytesPerSecond: safeUpload, uptime: uptime)) }
        let sample = UploadRateSample(date: date, uploadBytesPerSecond: safeUpload,
                                      downloadBytesPerSecond: max(0, download))
        points.append(RatePoint(uptime: uptime, sample: sample))
        uninterruptedCount = min(8, uninterruptedCount + 1)
        for i in windows.indices where windows[i].incident.observationState == .collecting {
            if uptime - windows[i].lastObservation > Self.maxGap { windows[i].hasGap = true }
            windows[i].lastObservation = uptime
            windows[i].incident.samples.append(sample)
            if let candidate = connections.last, uptime - candidate.uptime <= 8,
               candidate.snapshot.capturedAt == connectionSnapshot?.capturedAt,
               windows[i].incident.connections.last?.capturedAt != candidate.snapshot.capturedAt {
                windows[i].incident.connections.append(candidate.snapshot)
            }
        }
        if isSpike {
            let incident = UploadIncident(id: UUID(), applicationName: applicationName,
                observedPIDs: observedPIDs.sorted(), triggeredAt: date, triggerBytesPerSecond: safeUpload,
                windowEnd: date.addingTimeInterval(Self.duration),
                samples: points.filter { uptime - $0.uptime <= 16 }.map(\.sample),
                connections: connections.filter { uptime - $0.uptime <= 16 }.map(\.snapshot),
                observationState: .collecting)
            windows.append(Window(start: uptime, lastObservation: uptime, incident: incident))
            if windows.count > 12 { windows.removeFirst(windows.count - 12) }
        }
        if points.count > 150 { points.removeFirst(points.count - 150) }
        if let first = points.first { spikes.removeAll { $0.uptime < first.uptime } }
    }
}

/// Independent of nettop's output: a silent stream cannot leave an incident
/// collecting forever. Receives the same monotonic clock domain as NettopFrame.
final class IncidentMaintenanceClock {
    private var source: DispatchSourceTimer?
    func start(every period: DispatchTimeInterval, tick: @escaping () -> Void) {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + period, repeating: period)
        timer.setEventHandler(handler: tick)
        source = timer
        timer.resume()
    }
    func stop() { source?.cancel(); source = nil }
    deinit { source?.cancel() }
}

enum UploadObservationCoverage {
    /// Absent rows, unlike a reported numeric zero, are not observations.
    /// If a reported sibling has ambiguous ownership, don't label a partial
    /// sum as the application's measured rate.
    static func hasSample(pids: [Int], reported: [Int: Int], verified: [Int: Int]) -> Bool {
        var found = false
        for pid in pids where reported[pid] != nil {
            guard verified[pid] != nil else { return false }
            found = true
        }
        return found
    }
}

struct ProxyDestinationRow: Identifiable {
    let host: String
    let uploadBytes: Int64
    let requestCount: Int
    var id: String { host }
}

/// Numeric aggregation only. Callers must pass completed proxy events once;
/// there is no verified PID in these records.
struct ProxyUploadRecord {
    let host: String
    let uploadBytes: Int64
}

struct ProxyUploadSample {
    let date: Date
    let uploadBytes: Int64
}

struct ProxyUploadBucket: Identifiable {
    let date: Date
    let uploadBytes: Int64
    var id: Date { date }
}

enum ProxyAnalyticsError: Error, Equatable, LocalizedError {
    case invalidInterval, invalidTimestamp, missingHost, negativeByteCount, totalOverflow

    var errorDescription: String? {
        switch self {
        case .invalidInterval: return "时间分桶间隔无效"
        case .invalidTimestamp: return "记录时间无效或超出图表范围"
        case .missingHost: return "已完成请求缺少目的地"
        case .negativeByteCount: return "记录含负数字节数"
        case .totalOverflow: return "累计值超出可表示范围"
        }
    }
}

enum ProxyUploadTimeline {
    // Foundation accepts 2025-02-29 as March 1 and offsets such as +24:00.
    // Do not normalize corrupt records into a real event in a different time bucket.
    private static let wireShape = try! NSRegularExpression(
        pattern: #"^[0-9]{4}-(?:0[1-9]|1[0-2])-[0-3][0-9]T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#
    )

    private static func validWireTime(_ timestamp: String) -> Bool {
        let bytes = Array(timestamp.utf8)
        guard (20...35).contains(bytes.count),
              wireShape.firstMatch(in: timestamp, range: NSRange(timestamp.startIndex..., in: timestamp)) != nil
        else { return false }
        // Matched positions are ASCII digits (not arbitrary Unicode numbers).
        func decimal(_ range: Range<Int>) -> Int {
            bytes[range].reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        let year = decimal(0..<4), month = decimal(5..<7), day = decimal(8..<10)
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let lastDay = month == 2 ? (leap ? 29 : 28) : ([4, 6, 9, 11].contains(month) ? 30 : 31)
        return year >= 1 && (1...lastDay).contains(day)
    }

    /// Go emits RFC3339Nano: a request ending precisely on a second has NO fraction.
    /// Missing/invalid timestamps in a completed request invalidate the projection;
    /// compactMap would silently show a partial chart as if it were complete.
    static func buckets(records: [(timestamp: String?, uploadBytes: Int64)],
                        interval: TimeInterval = 15) -> Result<[ProxyUploadBucket], ProxyAnalyticsError> {
        let fractional = ISO8601DateFormatter(), whole = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        whole.formatOptions = [.withInternetDateTime]
        var samples: [ProxyUploadSample] = []
        samples.reserveCapacity(records.count)
        for record in records {
            guard let timestamp = record.timestamp,
                  // The helper emits UTC; also permit RFC3339 offsets for older records.
                  validWireTime(timestamp),
                  let date = fractional.date(from: timestamp) ?? whole.date(from: timestamp)
            else { return .failure(.invalidTimestamp) }
            samples.append(.init(date: date, uploadBytes: record.uploadBytes))
        }
        return buckets(samples, interval: interval)
    }

    static func buckets(_ samples: [ProxyUploadSample], interval: TimeInterval = 15)
        -> Result<[ProxyUploadBucket], ProxyAnalyticsError> {
        guard interval.isFinite, interval > 0 else { return .failure(.invalidInterval) }
        // Valid wall times for a chart of RFC3339 (four-digit year) wire records.
        // Check the computed coordinate too: even finite operands can overflow.
        let bounds: Range<TimeInterval> = -62_135_596_800..<253_402_300_800
        var totals: [Date: Int64] = [:]
        for sample in samples {
            let timestamp = sample.date.timeIntervalSince1970
            guard timestamp.isFinite, bounds.contains(timestamp) else { return .failure(.invalidTimestamp) }
            guard sample.uploadBytes >= 0 else { return .failure(.negativeByteCount) }
            let start = floor(timestamp / interval) * interval
            guard start.isFinite, bounds.contains(start) else { return .failure(.invalidTimestamp) }
            let key = Date(timeIntervalSince1970: start)
            let (bytes, overflow) = totals[key, default: 0].addingReportingOverflow(sample.uploadBytes)
            guard !overflow else { return .failure(.totalOverflow) }
            totals[key] = bytes
        }
        return .success(totals.map { ProxyUploadBucket(date: $0.key, uploadBytes: $0.value) }
            .sorted { $0.date < $1.date })
    }
}

enum ProxyDestinationRanking {
    static func rank(_ events: [ProxyUploadRecord]) -> Result<[ProxyDestinationRow], ProxyAnalyticsError> {
        var totals: [String: (bytes: Int64, count: Int)] = [:]
        for event in events {
            let key = event.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { return .failure(.missingHost) }
            guard event.uploadBytes >= 0 else { return .failure(.negativeByteCount) }
            let current = totals[key] ?? (0, 0)
            let (bytes, overflow) = current.bytes.addingReportingOverflow(event.uploadBytes)
            guard !overflow else { return .failure(.totalOverflow) }
            // At most one increment per Array element; per-host count <= events.count.
            totals[key] = (bytes, current.count + 1)
        }
        return .success(totals.map { host, total in
            ProxyDestinationRow(host: host, uploadBytes: total.bytes, requestCount: total.count)
        }.sorted {
            if $0.uploadBytes != $1.uploadBytes { return $0.uploadBytes > $1.uploadBytes }
            return $0.host < $1.host
        })
    }
}
