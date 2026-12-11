import Foundation

@main private struct ProxyAnalyticsBoundaryTests {
    static func main() throws {
        func failure<T>(_ result: Result<T, ProxyAnalyticsError>, _ expected: ProxyAnalyticsError) {
            guard case .failure(let actual) = result, actual == expected else {
                fatalError("Expected \(expected); aggregate unexpectedly available or wrong failure")
            }
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let same = [ProxyUploadRecord(host: "a", uploadBytes: .max), .init(host: "A", uploadBytes: 1)]
        for r in [same, Array(same.reversed())] {
            failure(ProxyDestinationRanking.rank(r + [.init(host: "valid", uploadBytes: 9)]), .totalOverflow)
            failure(ProxyUploadTimeline.buckets(r.map { .init(date: date, uploadBytes: $0.uploadBytes) }), .totalOverflow)
        }
        let exact = try ProxyDestinationRanking.rank([.init(host: "a", uploadBytes: .max), .init(host: "a", uploadBytes: 0)]).get()
        precondition(exact[0].uploadBytes == .max && exact[0].requestCount == 2)
        let isolated = try ProxyUploadTimeline.buckets([.init(date: date, uploadBytes: .max),
            .init(date: date.addingTimeInterval(15), uploadBytes: 1)]).get()
        precondition(isolated.count == 2 && isolated[0].uploadBytes == .max)
        failure(ProxyDestinationRanking.rank([.init(host: "a", uploadBytes: -1)]), .negativeByteCount)
        failure(ProxyDestinationRanking.rank([.init(host: " ", uploadBytes: 0)]), .missingHost)
        failure(ProxyUploadTimeline.buckets([.init(date: date, uploadBytes: -1)]), .negativeByteCount)
        for interval in [0, -1, .infinity, -.infinity, Double.nan] {
            failure(ProxyUploadTimeline.buckets([], interval: interval), .invalidInterval)
        }
        for time in [Double.infinity, -.infinity, .nan, .greatestFiniteMagnitude] {
            failure(ProxyUploadTimeline.buckets([.init(date: Date(timeIntervalSince1970: time), uploadBytes: 4)]), .invalidTimestamp)
        }
        failure(ProxyUploadTimeline.buckets([.init(date: date, uploadBytes: 7)], interval: .leastNonzeroMagnitude), .invalidTimestamp)
        let timestamps: [String?] = ["2025-01-01T00:00:00Z", "2025-01-01T00:00:00.123456789Z", "2025-01-01T08:00:00+08:00"]
        let leapDay = try ProxyUploadTimeline.buckets(records: [("2024-02-29T23:59:59.012345678+08:00", 1)]).get()
        precondition(leapDay.count == 1)
        let good = try ProxyUploadTimeline.buckets(records: timestamps.map { ($0, 1) }).get()
        precondition(good.count == 1 && good[0].uploadBytes == 3)
        for bad: String? in [nil, "", "bad", "2025-02-29T01:00:00Z", "2025-02-10T00:00:00+24:00", "2025-01-01T00:00:00Zbroken", "2025-01-01T00:00:00Z\n"] {
            failure(ProxyUploadTimeline.buckets(records: [(timestamps[0], 6), (bad, 1)]), .invalidTimestamp)
        }
        let beforeEpoch = try ProxyUploadTimeline.buckets([.init(date: Date(timeIntervalSince1970: -1), uploadBytes: 0)]).get()
        precondition(beforeEpoch.first?.date.timeIntervalSince1970 == -15 && beforeEpoch.first?.uploadBytes == 0)

        // Grouping is independent of event order; visible totals represent only that group.
        for pivot in 0..<21 {
            let bytes = (0..<21).map { (pivot + $0) % 21 }
            let records = bytes.map { ProxyUploadRecord(host: $0.isMultiple(of: 2) ? "A" : "B", uploadBytes: Int64($0)) }
            let rows = try ProxyDestinationRanking.rank(records).get()
            precondition(rows.map(\.uploadBytes) == [110, 100] && rows.map(\.requestCount) == [11, 10])
        }
        let large = UInt64(Int64.max) + 1
        precondition(AutomaticHTTPSRecord.totalBytes([UInt64.max, 0]) == .max)
        precondition(AutomaticHTTPSRecord.totalBytes([UInt64.max, 1]) == nil)
        precondition(AutomaticHTTPSRecord.displayBytes(large).contains(String(large)))
        precondition(AutomaticHTTPSRecord.displayBytes(nil) == "总量超出范围")
        print("ProxyAnalyticsBoundaryTests: checked ranking, timeline, RFC3339 timestamps, overflow and 443 display passed.")
    }
}
