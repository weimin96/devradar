import Darwin
import Foundation

struct TrafficHistorySnapshot {
    let applications: [HistoricalApplicationTraffic]
    let totals: TrafficTotals
}

final class NetworkTrafficHistoryStore {
    private struct Bucket: Codable {
        let appID: String
        var name: String
        var bundlePath: String?
        var bundleIdentifier: String?
        var launchSourceName: String?
        let hourStart: TimeInterval
        var downloadedBytes: UInt64
        var uploadedBytes: UInt64
    }

    private struct Payload: Codable {
        var buckets: [Bucket]
    }

    private let retention: TimeInterval = 8 * 24 * 60 * 60
    private let saveInterval: TimeInterval = 20
    private var bucketsByKey: [String: Bucket] = [:]
    private var lastObservedSessionTotals: [String: TrafficTotals] = [:]
    // Every window is a subset of retainedTotals; validated on load and before each frame.
    private var retainedTotals = TrafficTotals.zero
    private let uptime: () -> TimeInterval
    private var lastAttempt: TimeInterval?
    private var writeFailure: Error?

    private let overrideURL: URL?
    private(set) var loadError: Error?

    init(url: URL? = nil, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
        overrideURL = url
        if url == nil { migrateLegacyStoreIfNeeded() }
        do { try load() } catch { loadError = error }
        prune(now: Date())
    }

    func record(applications: [ApplicationTraffic], observedAt: Date) throws {
        if let loadError { throw loadError }
        let now = Date()
        // 15-minute buckets keep 1/3/7-day rolling totals reasonably precise
        // without turning the tiny local history file into a per-sample log.
        let hourStart = floor(observedAt.timeIntervalSince1970 / 900) * 900

        guard let stamp = Int64(exactly: hourStart) else { throw CocoaError(.fileReadCorruptFile) }
        var nextTotal = retainedTotals
        var baselines: [String: TrafficTotals] = [:]
        var deltas: [(ApplicationTraffic, UInt64, UInt64)] = []
        // A rejected frame must not partially advance another app's baseline.
        for app in applications {
            let current = TrafficTotals(downloadedBytes: app.downloadedBytes, uploadedBytes: app.uploadedBytes)
            guard baselines.updateValue(current, forKey: app.id) == nil else { throw CocoaError(.fileReadCorruptFile) }
            let previous = lastObservedSessionTotals[app.id] ?? .zero
            let down = current.downloadedBytes >= previous.downloadedBytes
                ? current.downloadedBytes - previous.downloadedBytes : current.downloadedBytes
            let up = current.uploadedBytes >= previous.uploadedBytes
                ? current.uploadedBytes - previous.uploadedBytes : current.uploadedBytes
            guard down != 0 || up != 0 else { continue }
            try Self.accumulate(down, up, into: &nextTotal)
            deltas.append((app, down, up))
        }
        lastObservedSessionTotals.merge(baselines) { _, new in new }
        retainedTotals = nextTotal
        for (app, downloadedDelta, uploadedDelta) in deltas {
            let key = "\(app.id)|\(stamp)"
            if var bucket = bucketsByKey[key] {
                bucket.name = app.name
                bucket.bundlePath = app.bundlePath
                bucket.bundleIdentifier = app.bundleIdentifier
                bucket.launchSourceName = app.launchSourceName
                bucket.downloadedBytes += downloadedDelta
                bucket.uploadedBytes += uploadedDelta
                bucketsByKey[key] = bucket
            } else {
                bucketsByKey[key] = Bucket(
                    appID: app.id,
                    name: app.name,
                    bundlePath: app.bundlePath,
                    bundleIdentifier: app.bundleIdentifier,
                    launchSourceName: app.launchSourceName,
                    hourStart: hourStart,
                    downloadedBytes: downloadedDelta,
                    uploadedBytes: uploadedDelta
                )
            }
        }

        let tick = uptime()
        if lastAttempt.map({ tick - $0 >= saveInterval }) ?? true {
            prune(now: now)
            try flush()
        } else if let writeFailure {
            throw writeFailure // keep the error visible until a write really succeeds
        }
    }

    private static func accumulate(_ download: UInt64, _ upload: UInt64, into total: inout TrafficTotals) throws {
        let (down, downOverflow) = total.downloadedBytes.addingReportingOverflow(download)
        let (up, upOverflow) = total.uploadedBytes.addingReportingOverflow(upload)
        guard !downOverflow, !upOverflow else { throw CocoaError(.fileReadCorruptFile) }
        total = TrafficTotals(downloadedBytes: down, uploadedBytes: up)
    }

    func snapshot(days: Int, asOf: Date = Date()) -> TrafficHistorySnapshot {
        let end = asOf.timeIntervalSince1970
        let cutoff = end - TimeInterval(days) * 24 * 60 * 60
        var grouped: [String: (latest: Bucket, totals: TrafficTotals)] = [:]
        for bucket in bucketsByKey.values where cutoff <= bucket.hourStart && bucket.hourStart <= end {
            var entry = grouped[bucket.appID] ?? (bucket, .zero)
            // Never let hash table iteration or JSON array order choose an app's identity.
            if bucket.hourStart > entry.latest.hourStart { entry.latest = bucket }
            entry.totals.downloadedBytes += bucket.downloadedBytes
            entry.totals.uploadedBytes += bucket.uploadedBytes
            grouped[bucket.appID] = entry
        }

        let applications = grouped.map { id, value in
            HistoricalApplicationTraffic(
                id: id,
                name: value.latest.name,
                bundlePath: value.latest.bundlePath,
                bundleIdentifier: value.latest.bundleIdentifier,
                launchSourceName: value.latest.launchSourceName,
                totals: value.totals
            )
        }
        .sorted { lhs, rhs in
            if lhs.totals.uploadedBytes != rhs.totals.uploadedBytes {
                return lhs.totals.uploadedBytes > rhs.totals.uploadedBytes
            }
            if lhs.totals.downloadedBytes != rhs.totals.downloadedBytes {
                return lhs.totals.downloadedBytes > rhs.totals.downloadedBytes
            }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return nameOrder == .orderedSame ? lhs.id < rhs.id : nameOrder == .orderedAscending
        }

        let totals = applications.reduce(into: TrafficTotals.zero) { partial, app in
            partial.downloadedBytes += app.totals.downloadedBytes
            partial.uploadedBytes += app.totals.uploadedBytes
        }
        return TrafficHistorySnapshot(applications: applications, totals: totals)
    }

    func clear() throws {
        if let parent = try directoryFD() {
            defer { close(parent) }
            if try regularLeaf(in: parent) {
                // No recursive removeItem: a raced-in directory can never be deleted.
                guard unlinkat(parent, storageURL.lastPathComponent, 0) == 0 || errno == ENOENT else {
                    throw Self.diskError(.fileWriteUnknown)
                }
            }
        }
        bucketsByKey.removeAll(keepingCapacity: false)
        lastObservedSessionTotals.removeAll(keepingCapacity: false)
        retainedTotals = .zero
        lastAttempt = uptime()
        writeFailure = nil
        loadError = nil
    }

    func flush() throws {
        if let loadError { throw loadError }
        lastAttempt = uptime()
        do { try save(); writeFailure = nil }
        catch { writeFailure = error; throw error }
    }

    private func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-retention).timeIntervalSince1970
        bucketsByKey = bucketsByKey.filter { _, bucket in
            guard bucket.hourStart < cutoff else { return true }
            retainedTotals.downloadedBytes -= bucket.downloadedBytes
            retainedTotals.uploadedBytes -= bucket.uploadedBytes
            return false
        }
    }

    private func load() throws {
        guard let parent = try directoryFD() else { return }
        defer { close(parent) }
        let fd = openat(parent, storageURL.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { if errno == ENOENT { return }; throw Self.diskError(.fileReadUnknown) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        var loaded: [String: Bucket] = [:]
        var total = TrafficTotals.zero
        for bucket in payload.buckets {
            guard let stamp = Int64(exactly: bucket.hourStart), stamp % 900 == 0 else { throw CocoaError(.fileReadCorruptFile) }
            try Self.accumulate(bucket.downloadedBytes, bucket.uploadedBytes, into: &total)
            let key = "\(bucket.appID)|\(stamp)"
            guard loaded.updateValue(bucket, forKey: key) == nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        bucketsByKey = loaded
        retainedTotals = total
    }

    private func save() throws {
        let payload = Payload(buckets: Array(bucketsByKey.values))
        let data = try JSONEncoder().encode(payload)
        try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let parent = try directoryFD() else { throw CocoaError(.fileNoSuchFile) }
        defer { close(parent) }
        _ = try regularLeaf(in: parent)
        let temp = ".network-history-" + UUID().uuidString
        let fd = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Self.diskError(.fileWriteUnknown) }
        defer { _ = unlinkat(parent, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(parent, temp, parent, storageURL.lastPathComponent) == 0 else { throw Self.diskError(.fileWriteUnknown) }
    }

    private static func diskError(_ code: CocoaError.Code) -> CocoaError {
        CocoaError(code, userInfo: [NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
    }

    private func directoryFD() throws -> Int32? {
        let fd = Darwin.open(storageURL.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { if errno == ENOENT { return nil }; throw Self.diskError(.fileReadUnknown) }
        return fd
    }

    private func regularLeaf(in parent: Int32) throws -> Bool {
        var info = stat()
        guard fstatat(parent, storageURL.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw Self.diskError(.fileReadUnknown)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        return true
    }

    private func migrateLegacyStoreIfNeeded() {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: storageURL.path),
              fileManager.fileExists(atPath: legacyStorageURL.path) else {
            return
        }

        do {
            try fileManager.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.moveItem(at: legacyStorageURL, to: storageURL)

            let legacyDirectory = legacyStorageURL.deletingLastPathComponent()
            if (try? fileManager.contentsOfDirectory(atPath: legacyDirectory.path).isEmpty) == true {
                try? fileManager.removeItem(at: legacyDirectory)
            }
        } catch {
            loadError = error
        }
    }

    private var storageURL: URL {
        if let overrideURL { return overrideURL }
        return applicationSupportURL
            .appendingPathComponent("DevRadar", isDirectory: true)
            .appendingPathComponent("network-history.json")
    }

    private var legacyStorageURL: URL {
        applicationSupportURL
            .appendingPathComponent("pscan", isDirectory: true)
            .appendingPathComponent("network-history.json")
    }

    private var applicationSupportURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    }
}

