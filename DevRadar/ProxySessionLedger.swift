import Foundation

nonisolated struct LocalProxyEvent: Decodable, Identifiable {
    var id = UUID()
    var endedWithoutResult = false // presentation only; v1 export retains the last observed wire event
    var statusLabel: String {
        if endedWithoutResult { return "未收到结果" }
        switch type {
        case "started": return "进行中"
        case "request": return "已完成"
        case "error": return "失败"
        case "upgrade": return status == 101 ? "已收到升级响应" : "升级未获确认"
        default: return type
        }
    }
    var sequence: UInt64
    var requestsStarted: Int
    var totalUploadBytes: Int64
    var type: String
    var requestID: String?
    var timestamp: String?
    var durationMs: Int64?
    var method: String?
    var host: String?
    var path: String?
    var status: Int?
    var uploadBytes: Int64?
    var downloadBytes: Int64?
    var contentType: String?
    var preview: String?
    var message: String?

    private enum CodingKeys: String, CodingKey {
        case sequence, requestsStarted, totalUploadBytes, type, requestID = "requestId", timestamp, durationMs
        case method, host, path, status, uploadBytes, downloadBytes
        case contentType, preview, message
    }
}

/// One ordered stdout stream per helper. Wire sequence and producer snapshots
/// stay valid when a running row has already left the presentation window.
nonisolated struct ProxySessionLedger {
    enum Result: Equatable { case ready(String), applied, stale, invalid }
    let retainedLimit: Int
    private(set) var events = [LocalProxyEvent]()
    private(set) var requestCount = 0
    private(set) var uploadedBytes: Int64 = 0
    private(set) var hasGap = false
    private var sequence: UInt64 = 0
    private var finished = false

    init(retainedLimit: Int = 2000) {
        precondition(retainedLimit > 0)
        self.retainedLimit = retainedLimit
    }

    mutating func consume(_ data: Data) -> Result {
        guard !finished else { return .stale }
        guard var e = try? JSONDecoder().decode(LocalProxyEvent.self, from: data),
              e.sequence > 0 else { return .invalid }
        guard e.sequence > sequence else { return .stale }
        guard e.requestsStarted >= requestCount, e.totalUploadBytes >= uploadedBytes,
              (e.uploadBytes ?? 0) >= 0, (e.downloadBytes ?? 0) >= 0,
              (e.durationMs ?? 0) >= 0 else { return .invalid }
        guard sequence != 0 || (e.type == "ready" && e.sequence == 1) else { return .invalid }
        if ["started", "request", "upgrade"].contains(e.type), e.requestID?.isEmpty != false { return .invalid }
        if e.type == "ready" {
            guard sequence == 0, let address = e.host, address.hasPrefix("127.0.0.1:"),
                  let port = UInt16(address.dropFirst("127.0.0.1:".count)), port > 0 else { return .invalid }
        } else if !["started", "request", "error", "upgrade", "tls", "tunnel"].contains(e.type) {
            return .invalid
        }
        if e.sequence - sequence > 1 { hasGap = true }
        sequence = e.sequence
        requestCount = e.requestsStarted
        uploadedBytes = e.totalUploadBytes
        if e.type == "ready", let address = e.host { return .ready(address) }

        if let id = e.requestID, let i = events.firstIndex(where: { $0.requestID == id }) {
            // Later diagnostics can supersede a provisional Upgrade; never
            // turn a known failure into a success or a terminal into "running".
            if e.type == "started" || events[i].type == "error" { return .applied }
            e.id = events[i].id
            events[i] = e
        } else {
            events.append(e)
            if events.count > retainedLimit { events.removeFirst() }
        }
        return .applied
    }

    mutating func finish() {
        finished = true
        for i in events.indices where events[i].type == "started" {
            events[i].endedWithoutResult = true
            events[i].message = "监控已结束，未收到该请求的结果"
        }
    }
}

/// Partial frames never cross helper generations. Discard an oversized line
/// up to its newline without feeding its tail to the JSON decoder.
nonisolated final class ProxyEventLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var pending = Data()
    private var dropping = false

    init(maxBytes: Int = 64 * 1024) { self.maxBytes = maxBytes }

    func consume(_ data: Data) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        var lines: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 10) ?? data.endIndex
            if !dropping {
                if end - start > maxBytes - pending.count {
                    dropping = true
                    pending.removeAll()
                } else { pending.append(contentsOf: data[start..<end]) }
            }
            if end == data.endIndex { break }
            lines.append(dropping ? Data() : pending)
            pending = Data()
            dropping = false
            start = data.index(after: end)
        }
        return lines
    }
}
