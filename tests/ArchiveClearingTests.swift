import Darwin
import Foundation

@main
struct ArchiveClearingTests {
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "ArchiveClearingTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    static func record() -> AutomaticHTTPSRecord {
        let now = Date()
        return AutomaticHTTPSRecord(id: UUID(), applicationID: "fixture", applicationName: "fixture", pids: [],
            triggeredAt: now, triggerUploadBytesPerSecond: 0, monitorStartedAt: now,
            monitorFinishedAt: now, status: "completed", observations: [])
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("devradar-archive-clear-\(UUID())")
        let directory = root.appendingPathComponent("evidence")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func file(_ record: AutomaticHTTPSRecord) -> URL { directory.appendingPathComponent(record.id.uuidString + ".json") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let removable = record(), locked = record(), replaced = record()
        for item in [removable, locked, replaced] { try encoder.encode(item).write(to: file(item)) }
        let archive = AutomaticHTTPSRecordArchive(directory: directory)
        try require(archive.records.count == 3, "three valid records must be restored")

        let other = Data("not an evidence record".utf8)
        let folder = file(record()), nested = folder.appendingPathComponent("child")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let outside = root.appendingPathComponent("outside"), link = file(record())
        let protected: [(URL, Data)] = [
            (file(replaced), other), // Was a known record at load time.
            (directory.appendingPathComponent("notes.txt"), other), (file(record()), other),
            (file(record()), try encoder.encode(record())), // UUID in the file does not match its name.
            (directory.appendingPathComponent("imported-copy.json"), try encoder.encode(removable)),
            (nested, other), (outside, other),
        ]
        for (path, data) in protected { try data.write(to: path) }
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        try require(chflags(file(locked).path, UInt32(UF_IMMUTABLE)) == 0, "lock one fixture file")
        do {
            defer { _ = chflags(file(locked).path, 0) }
            try require(!archive.clear() && archive.lastError != nil, "partial clear must report failure")
            try require(!fm.fileExists(atPath: file(removable).path), "unlocked evidence should be removed")
            let reopened = AutomaticHTTPSRecordArchive(directory: directory)
            try require(archive.records.map(\.id) == [locked.id] && reopened.records.map(\.id) == [locked.id],
                        "both lists must match the single durable record left behind")
        }
        try require(archive.clear() && archive.records.isEmpty && archive.lastError != nil,
                    "retry removes remaining evidence without silencing the warning about unrecognized files")
        for (path, expected) in protected { try require(try Data(contentsOf: path) == expected, "unowned content changed") }
        try require(try fm.destinationOfSymbolicLink(atPath: link.path) == outside.path, "the link itself must remain")

        let alias = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
        let item = record()
        try encoder.encode(item).write(to: file(item))
        try require(!AutomaticHTTPSRecordArchive(directory: alias).clear() && fm.fileExists(atPath: file(item).path),
                    "a symlinked archive directory must not be followed")
        let stale = AutomaticHTTPSRecordArchive(directory: directory)
        try fm.removeItem(at: file(item))
        try fm.createDirectory(at: file(item), withIntermediateDirectories: false)
        let child = file(item).appendingPathComponent("keep")
        try other.write(to: child)
        try require(!stale.delete(item) && (try? Data(contentsOf: child)) == other,
                    "single-record deletion must not recurse into a replacement directory")
        print("Archive clearing: ownership, partial failure, retry and symlink protection passed")
    }
}
