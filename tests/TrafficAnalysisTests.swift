import Foundation

@main
struct TrafficAnalysisTests {
    static func main() {
        func verify(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                fputs("FAILED: \(message)\n", stderr)
                exit(1)
            }
        }
        var history = TrafficAnalysisBuffer()
        let origin = Date(timeIntervalSince1970: 1_760_000_000)
        for index in 0..<8 {
            history.append(at: origin.addingTimeInterval(Double(index * 2)), uptime: Double(index * 2), upload: 15_000, download: 3_000)
        }
        verify(history.spikes.isEmpty, "baseline should not trigger anomalies")
        history.append(at: origin.addingTimeInterval(16), uptime: 16, upload: 3_000_000, download: 0)
        verify(history.spikes.count == 1, "one significant sudden upload")
        history.append(at: origin.addingTimeInterval(18), uptime: 18, upload: 4_000_000, download: 0)
        verify(history.spikes.count == 1, "continued upload must not create another spike")
        for index in 0..<180 {
            history.append(
                at: origin.addingTimeInterval(Double(20 + index * 2)), uptime: Double(20 + index * 2),
                upload: 0, download: 0
            )
        }
        verify(history.samples.count == 150, "memory bounded to five minutes")
        verify(history.spikes.isEmpty, "outdated spike must be removed")
        verify(history.currentUploadBytesPerSecond == 0, "last sample is current rate")

        // Boundary/property cases around the exact fourfold threshold. An
        // unrepresentable mathematical threshold must not fire even at Int.max.
        for median in [0, 1, 262_143, 262_144, Int.max / 4 - 1, Int.max / 4, Int.max / 4 + 1, Int.max] {
            let (quadruple, overflow) = median.multipliedReportingOverflow(by: 4)
            let threshold = max(1_048_576, quadruple)
            let candidates = overflow ? [Int.max - 1, Int.max] : [threshold - 1, threshold, Int.max]
            for rate in candidates {
                var buffer = TrafficAnalysisBuffer()
                for index in 0..<8 {
                    buffer.append(at: origin.addingTimeInterval(Double(index)), uptime: Double(index), upload: median, download: 0)
                }
                buffer.append(at: origin.addingTimeInterval(8), uptime: 8, upload: rate, download: 0)
                verify((!buffer.spikes.isEmpty) == (!overflow && rate >= threshold), "fourfold threshold must match mathematical crossing")
            }
        }

        var evidence = TrafficAnalysisBuffer()
        let observedBefore = EvidenceConnectionSnapshot(
            capturedAt: origin.addingTimeInterval(12),
            endpoints: [.init(address: "203.0.113.9:443", transport: "TCP", state: "ESTABLISHED")]
        )
        for index in 0..<8 {
            evidence.append(
                at: origin.addingTimeInterval(Double(index * 2)), uptime: Double(index * 2), upload: 11_000, download: 900,
                applicationName: "TestInput", observedPIDs: [42]
            )
        }
        evidence.append(
            at: origin.addingTimeInterval(16), uptime: 16, upload: 3_100_000, download: 0,
            applicationName: "TestInput", observedPIDs: [42], connectionSnapshot: observedBefore
        )
        verify(evidence.incidents.count == 1, "one evidence record per spike")
        verify(evidence.incidents[0].samples.count == 9, "preceding samples preserved")
        verify(evidence.incidents[0].observedPIDs == [42], "PID snapshot is attached")
        verify(evidence.incidents[0].connections.count == 1, "prior socket snapshot recorded")
        verify(!evidence.incidents[0].isComplete, "future window not yet complete")
        evidence.append(
            at: origin.addingTimeInterval(18), uptime: 18, upload: 700_000, download: 0,
            applicationName: "TestInput", observedPIDs: [42],
            connectionSnapshot: .init(capturedAt: origin.addingTimeInterval(18), endpoints: [])
        )
        verify(evidence.incidents[0].connections.count == 2, "after-spike empty snapshot retained")
        // The same sampled socket snapshot is not duplicated on later frames.
        evidence.append(
            at: origin.addingTimeInterval(20), uptime: 20, upload: 110_000, download: 0,
            applicationName: "TestInput", observedPIDs: [42],
            connectionSnapshot: .init(capturedAt: origin.addingTimeInterval(18), endpoints: [])
        )
        verify(evidence.incidents[0].connections.count == 2, "same timestamp not duplicated")
        for index in 11...18 {
            evidence.append(
                at: origin.addingTimeInterval(Double(index * 2)), uptime: Double(index * 2), upload: 10_000, download: 0,
                applicationName: "TestInput", observedPIDs: [42]
            )
        }
        verify(evidence.incidents[0].isComplete, "post-spike 20-second window completes")
        verify(evidence.incidents[0].peakUploadBytesPerSecond == 3_100_000, "peak preserved")
        let reportData = try! UploadEvidenceReport.encode(
            applicationID: "test.input",
            applicationName: "TestInput",
            incidents: evidence.incidents,
            automaticRecords: [],
            now: origin
        )
        let report = String(decoding: reportData, as: UTF8.self)
        verify(report.contains("203.0.113.9:443") && report.contains("Do not allocate"),
               "report records endpoints but disclaims destination bytes")
        verify(!report.contains("HTTPBody") && !report.contains("requestPath"),
               "report contains no decrypted request content")
        evidence.append(at: origin.addingTimeInterval(2000), uptime: 2000, upload: 0, download: 0)
        verify(evidence.incidents.isEmpty, "evidence memory retention bounded to 30 minutes")

        var missingConnections = TrafficAnalysisBuffer()
        for index in 0..<8 {
            missingConnections.append(
                at: origin.addingTimeInterval(Double(index * 2)), uptime: Double(index * 2),
                upload: 12_000, download: 0
            )
        }
        missingConnections.append(
            at: origin.addingTimeInterval(16), uptime: 16, upload: 2_000_000, download: 0,
            applicationName: "NoSockets", observedPIDs: [123],
            connectionSnapshot: .init(
                capturedAt: origin.addingTimeInterval(-100),
                endpoints: [.init(address: "198.51.100.2:443", transport: "TCP", state: nil)]
            )
        )
        verify(missingConnections.incidents.count == 1, "spike still saved without fresh socket inspection")
        verify(missingConnections.incidents[0].connections.isEmpty, "stale socket snapshots must not be attributed")

        // The application's receive clock is injected independently of all wall
        // dates. A clock jump must not advance, reopen or expire evidence.
        func opened() -> TrafficAnalysisBuffer {
            var value = TrafficAnalysisBuffer()
            for n in 0..<8 {
                value.append(at: origin.addingTimeInterval(Double(n)), uptime: Double(n), upload: 1, download: 0)
            }
            value.append(at: origin, uptime: 8, upload: 3_000_000, download: 0)
            return value
        }
        let original = opened()
        var silent = original
        let sampleCount = silent.incidents[0].samples.count
        silent.advance(to: 27.999)
        verify(silent.incidents[0].observationState == .collecting, "not closed early")
        silent.advance(to: 28)
        verify(silent.incidents[0].observationState == .missingSamples && !silent.incidents[0].isComplete
               && silent.incidents[0].samples.count == sampleCount, "silence is terminal, not a zero or complete observation")
        silent.append(at: origin.addingTimeInterval(-86400), uptime: 30, upload: 0, download: 0)
        verify(silent.incidents[0].samples.count == sampleCount, "backdated wall sample cannot reopen closed incident")
        silent.advance(to: 1808)
        verify(!silent.retainsIncidents, "silent application's retention uses uptime")

        var broken = original
        broken.interrupt(at: 19)
        broken.advance(to: 35)
        broken.append(at: origin.addingTimeInterval(86400), uptime: 36, upload: 0, download: 0)
        verify(broken.incidents[0].observationState == .interrupted && !broken.incidents[0].isComplete &&
               broken.incidents[0].samples.count == sampleCount, "stop or reader failure is terminal, not a completed window")

        // Exhaust every subset of the nine interior 2-second observations.
        // One missing frame makes an internal or trailing gap exceed the jitter allowance.
        for mask in 0..<512 {
            var v = original
            var interior: [Int] = []
            for n in 1...9 where mask & (1 << (n - 1)) != 0 {
                let t = 8 + n * 2
                interior.append(t)
                v.append(at: origin.addingTimeInterval(n.isMultiple(of: 2) ? 90000 : -90000),
                         uptime: Double(t), upload: 0, download: 0)
            }
            var tickFirst = v
            tickFirst.advance(to: 28)
            tickFirst.append(at: origin, uptime: 28, upload: 0, download: 0)
            v.append(at: origin, uptime: 28, upload: 0, download: 0)
            let stamps = [8] + interior + [28]
            let expected: IncidentObservationState = zip(stamps, stamps.dropFirst()).contains { $1 - $0 > 3 }
                ? .missingSamples : .windowElapsed
            verify(v.incidents[0].observationState == expected &&
                   tickFirst.incidents[0].observationState == expected &&
                   v.incidents[0].samples.count == sampleCount + interior.count &&
                   tickFirst.incidents[0].samples.count == v.incidents[0].samples.count,
                   "half-open window, actual samples only (mask \(mask))")
        }
        verify(!UploadObservationCoverage.hasSample(pids: [1], reported: [:], verified: [:]), "missing is not zero")
        verify(UploadObservationCoverage.hasSample(pids: [1], reported: [1: 0], verified: [1: 0]), "measured zero is allowed")
        verify(!UploadObservationCoverage.hasSample(pids: [1,2], reported: [1: 5,2: 7], verified: [1: 5]), "unverified sibling makes the observed sum partial")

        // Execute the same frame-independent clock used by the monitor. No nettop
        // process, packet fixture, network setting, wall clock or real deadline is needed.
        let heartbeat = IncidentMaintenanceClock()
        var timed = original
        var ticks = 0
        heartbeat.start(every: .milliseconds(10)) {
            ticks += 1
            timed.advance(to: 28)
            heartbeat.stop()
        }
        let timeout = ProcessInfo.processInfo.systemUptime + 2
        while ticks == 0 && ProcessInfo.processInfo.systemUptime < timeout {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        verify(ticks == 1 && timed.incidents[0].observationState == .missingSamples, "heartbeat closes without any nettop frame")
        // V2 artifacts only stored isComplete. New artifacts expose the typed
        // state to new readers, without making an old reader call partial data complete.
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        for state in [IncidentObservationState.collecting, .windowElapsed, .missingSamples, .interrupted] {
            var artifact = original.incidents[0]
            artifact.observationState = state
            let bytes = try! encoder.encode(artifact)
            var legacy = try! JSONSerialization.jsonObject(with: bytes) as! [String: Any]
            verify(legacy["isComplete"] as? Bool == (state == .windowElapsed) &&
                   legacy["observationState"] as? String == state.rawValue, "old and new wire fields agree")
            verify((try! decoder.decode(UploadIncident.self, from: bytes)).observationState == state, "typed state round trips")
            legacy.removeValue(forKey: "observationState")
            let old = try! decoder.decode(UploadIncident.self, from: JSONSerialization.data(withJSONObject: legacy))
            verify(old.observationState == (state == .windowElapsed ? .windowElapsed : .collecting), "pre-change JSON decodes")
        }

        let ranking = try! ProxyDestinationRanking.rank([
            .init(host: "API.EXAMPLE.COM", uploadBytes: 2_000),
            .init(host: "api.example.com", uploadBytes: 3_000),
            .init(host: "other.example.com", uploadBytes: 6_000),
            .init(host: "api.example.com", uploadBytes: 0)
        ]).get()
        verify(ranking.count == 2, "case-folded host grouping")
        verify(ranking[0].host == "other.example.com" && ranking[0].uploadBytes == 6_000,
               "largest destination first")
        verify(ranking[1].uploadBytes == 5_000 && ranking[1].requestCount == 3,
               "bytes and counts aggregated without negative bytes")
        let grouped = try! ProxyUploadTimeline.buckets([
            .init(date: origin.addingTimeInterval(2), uploadBytes: 100),
            .init(date: origin.addingTimeInterval(6), uploadBytes: 200),
            .init(date: origin.addingTimeInterval(30), uploadBytes: 400),
            .init(date: origin.addingTimeInterval(31), uploadBytes: 0)
        ]).get()
        verify(grouped.count >= 2, "upload times grouped by 15-second buckets")
        verify(grouped.reduce(Int64(0)) { $0 + $1.uploadBytes } == 700,
               "proxy time chart does not invent negative upload totals")
        verify(grouped.map(\.date) == grouped.map(\.date).sorted(),
               "proxy time series sorted chronologically")
        print("TrafficAnalysisTests: all tests passed")
    }
}
