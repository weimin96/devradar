import Foundation
import Darwin
import Observation

/// The published list contains only committed files. A failed write remains pending
/// for the next flush and cannot evict an older durable record.
@Observable
final class AutomaticHTTPSRecordArchive {
    private(set) var records: [AutomaticHTTPSRecord] = []
    private(set) var lastError: String?
    private let directory: URL
    @ObservationIgnored private var pending: [AutomaticHTTPSRecord] = []
    @ObservationIgnored private var cleanup: Set<UUID> = []
    @ObservationIgnored private var readWarning: String?
    @ObservationIgnored private var lastWriteAttempt: TimeInterval?
    private let uptime: () -> TimeInterval
    private let files = FileManager.default

    init(directory: URL, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
        self.directory = directory
        restore()
    }

    /// A storage outage must not start an unbounded queue. At most the two
    /// already-running sessions can finish after the first failing write.
    func acceptsNewSession() -> Bool {
        guard !pending.isEmpty else { return true }
        if let lastWriteAttempt, uptime() - lastWriteAttempt < 20 { return false }
        return flush()
    }

    func append(_ record: AutomaticHTTPSRecord) {
        guard !records.contains(where: { $0.id == record.id }), !pending.contains(where: { $0.id == record.id }) else { return }
        pending.append(record)
        _ = flush()
    }

    @discardableResult
    func flush() -> Bool {
        while let next = pending.first {
            lastWriteAttempt = uptime()
            do { try write(next) } catch {
                lastError = "自动连接证据保存失败：\(error.localizedDescription)"
                return false
            }
            pending.removeFirst()
            records.removeAll { $0.id == next.id }
            records.append(next)
        }
        applyRetention()
        return true
    }

    @discardableResult
    func delete(_ record: AutomaticHTTPSRecord) -> Bool {
        do {
            try removeOwnedIfPresent(record.id)
            records.removeAll { $0.id == record.id }
            cleanup.remove(record.id)
            lastError = pending.isEmpty ? readWarning : lastError
            return true
        } catch {
            lastError = "自动连接证据删除失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func clear() -> Bool {
        do {
            let snapshot = try readSnapshot(requireReadable: true)
            var kept: [AutomaticHTTPSRecord] = []
            var failure: Error?
            for record in snapshot.records {
                do { try removeOwnedIfPresent(record.id) }
                catch { kept.append(record); failure = error }
            }
            records = kept
            cleanup.removeAll()
            readWarning = snapshot.warning
            applyRetention(retryCleanup: false)
            if let failure { throw failure }
            pending.removeAll()
            return true
        } catch {
            lastError = "自动连接证据清空失败：\(error.localizedDescription)"
            return false
        }
    }

    private func archiveFD() throws -> Int32? {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { return fd }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    // Use the opened archive directory and a non-following leaf descriptor. unlinkat
    // never recurses into a directory if a previously valid entry has been replaced.
    private func confirmedRecord(_ id: UUID, in parent: Int32, remove: Bool = false) throws -> AutomaticHTTPSRecord? {
        let name = id.uuidString + ".json"
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw CocoaError(.fileReadCorruptFile) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard (opened.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let record = try? decoder.decode(AutomaticHTTPSRecord.self, from: data), record.id == id else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if remove {
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard unlinkat(parent, name, 0) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return record
    }

    private func removeOwnedIfPresent(_ id: UUID) throws {
        guard let parent = try archiveFD() else { return }
        defer { close(parent) }
        _ = try confirmedRecord(id, in: parent, remove: true)
    }

    private func write(_ record: AutomaticHTTPSRecord) throws {
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        // The temporary file is private from creation. Publish only after the whole
        // record has been written and closed; an existing file is never replaced.
        guard let parent = try archiveFD() else { throw CocoaError(.fileNoSuchFile) }
        defer { close(parent) }
        let temp = ".pending-" + UUID().uuidString
        let fd = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = unlinkat(parent, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard renameatx_np(parent, temp, parent, record.id.uuidString + ".json", UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func readSnapshot(requireReadable: Bool) throws -> (records: [AutomaticHTTPSRecord], warning: String?) {
        guard let parent = try archiveFD() else { return ([], nil) }
        defer { close(parent) }
        var found: [AutomaticHTTPSRecord] = []
        var warning: String?
        for name in try files.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".json") {
            do {
                guard let id = UUID(uuidString: String(name.dropLast(5))), name == id.uuidString + ".json" else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let record = try confirmedRecord(id, in: parent) { found.append(record) }
            } catch {
                if requireReadable, (error as? CocoaError)?.code != .fileReadCorruptFile { throw error }
                warning = "自动连接证据读取失败，已保留原文件：\(name)"
            }
        }
        return (found, warning)
    }

    private func restore() {
        do {
            let snapshot = try readSnapshot(requireReadable: false)
            records = snapshot.records
            readWarning = snapshot.warning
            applyRetention()
        } catch {
            readWarning = "自动连接证据读取失败：\(error.localizedDescription)"
            lastError = readWarning
        }
    }

    private func applyRetention(retryCleanup: Bool = true) {
        let cutoff = Date().addingTimeInterval(-AutomaticHTTPSPolicy.retention)
        let keep = records.filter { $0.triggeredAt > cutoff }.sorted {
            if $0.triggeredAt != $1.triggeredAt { return $0.triggeredAt > $1.triggeredAt }
            return $0.id.uuidString < $1.id.uuidString
        }.prefix(AutomaticHTTPSPolicy.maxSavedRecords)
        let keptIDs = Set(keep.map(\.id))
        cleanup.formUnion(records.lazy.map(\.id).filter { !keptIDs.contains($0) })
        records = Array(keep)
        lastError = readWarning
        guard retryCleanup else { return }
        for id in Array(cleanup) {
            do { try removeOwnedIfPresent(id); cleanup.remove(id) }
            catch { lastError = "自动连接证据清理失败：\(error.localizedDescription)" }
        }
    }
}
