import AppKit
import Foundation

/// Resolve display origins and aggregate one live row per persistent application ID.
enum ApplicationTrafficProjection {
    /// Incident evidence may name only uploaders whose primary/external
    /// generations matched. Don't attach an idle or recycled sibling PID
    /// (or its endpoints) just because a different process in the app uploaded.
    static func externalUploadSnapshot(_ application: ApplicationTraffic, verifiedRates: [Int: Int],
                                       byPID: [Int: ProcessTraffic]) -> ApplicationTraffic {
        var result = application
        result.pids = application.pids.filter { (verifiedRates[$0] ?? 0) > 0 }
        result.uploadBytesPerSecond = result.pids.reduce(0) { $0 + (verifiedRates[$1] ?? 0) }
        let rows = result.pids.compactMap { byPID[$0] }
        let endpoints = Set(rows.flatMap(\.remoteEndpoints))
        result.remoteEndpoints = application.remoteEndpoints.filter { endpoints.contains($0) }
        result.connectionCount = rows.reduce(0) { $0 + $1.connectionCount }
        return result
    }

    static func aggregate(
        _ processes: [ProcessTraffic],
        cumulativeTotals: inout [String: (download: UInt64, upload: UInt64)]
    ) -> [ApplicationTraffic] {
        struct ApplicationKey: Hashable {
            let id: String
            let name: String
            let bundlePath: String?
            let bundleIdentifier: String?
            let launchSourceName: String?
        }

        func identity(for process: ProcessTraffic) -> ApplicationKey {
            let executableURL = process.executablePath.map(URL.init(fileURLWithPath:))
            if let executableURL,
               let appURL = outermostApplicationURL(for: executableURL) {
                let bundle = Bundle(url: appURL)
                let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? appURL.deletingPathExtension().lastPathComponent
                return ApplicationKey(
                    id: "app:\(appURL.path)",
                    name: displayName,
                    bundlePath: appURL.path,
                    bundleIdentifier: bundle?.bundleIdentifier,
                    launchSourceName: nil
                )
            }

            let projectName = process.projectName
            let displayName: String
            if let projectName, !projectName.isEmpty {
                displayName = "\(process.processName) · \(projectName)"
            } else if let launchSourceName = process.launchSourceName, !launchSourceName.isEmpty {
                displayName = "\(process.processName) · \(launchSourceName)"
            } else {
                displayName = process.processName
            }

            let groupingID = [
                process.processName.lowercased(),
                process.projectDirectory ?? "",
                process.launchSourceBundlePath ?? process.launchSourceName ?? "",
            ].joined(separator: "|")
            return ApplicationKey(
                id: "process:\(groupingID)",
                name: displayName,
                bundlePath: process.launchSourceBundlePath,
                bundleIdentifier: process.launchSourceBundleIdentifier,
                launchSourceName: process.launchSourceName
            )
        }

        // Display metadata can differ across PIDs (even case-only process
        // names). It must never split the persistent application identity or
        // increment its cumulative total twice in unspecified dictionary order.
        let grouped = Dictionary(grouping: processes.map { (identity(for: $0), $0) }, by: { $0.0.id })
        return grouped.values.map { members in
            let items = members.map { $0.1 }
            let key = members.min { lhs, rhs in
                // Prefer a known application origin; then stable PID ordering.
                if (lhs.0.bundlePath != nil) != (rhs.0.bundlePath != nil) { return lhs.0.bundlePath != nil }
                if (lhs.0.bundleIdentifier != nil) != (rhs.0.bundleIdentifier != nil) { return lhs.0.bundleIdentifier != nil }
                return lhs.1.pid < rhs.1.pid
            }!.0
            let deltaDownload = items.reduce(UInt64.zero) { $0 + $1.downloadedDeltaBytes }
            let deltaUpload = items.reduce(UInt64.zero) { $0 + $1.uploadedDeltaBytes }
            let previous = cumulativeTotals[key.id] ?? (0, 0)
            let cumulative = (
                download: previous.download + deltaDownload,
                upload: previous.upload + deltaUpload
            )
            cumulativeTotals[key.id] = cumulative

            return ApplicationTraffic(
                id: key.id,
                name: key.name,
                bundlePath: key.bundlePath,
                bundleIdentifier: key.bundleIdentifier,
                launchSourceName: key.launchSourceName,
                processNames: Array(Set(items.map(\.processName))).sorted(),
                pids: items.map(\.pid).sorted(),
                downloadBytesPerSecond: items.reduce(0) { $0 + $1.downloadBytesPerSecond },
                uploadBytesPerSecond: items.reduce(0) { $0 + $1.uploadBytesPerSecond },
                downloadedBytes: cumulative.download,
                uploadedBytes: cumulative.upload,
                projectDirectories: Array(Set(items.compactMap(\.projectDirectory))).sorted(),
                workingDirectories: Array(Set(items.compactMap(\.directory))).sorted(),
                connectionCount: items.reduce(0) { $0 + $1.connectionCount },
                remoteEndpoints: Array(Set(items.flatMap(\.remoteEndpoints))).sorted { lhs, rhs in
                    if lhs.isLocal != rhs.isLocal { return !lhs.isLocal }
                    return lhs.address.localizedCaseInsensitiveCompare(rhs.address) == .orderedAscending
                }
            )
        }
        .filter { application in
            if application.bundlePath != nil { return true }
            return application.workingDirectories.contains { $0.hasPrefix(NSHomeDirectory()) }
                || application.projectDirectories.contains { $0.hasPrefix(NSHomeDirectory()) }
        }
        .sorted { lhs, rhs in
            if lhs.uploadBytesPerSecond != rhs.uploadBytesPerSecond {
                return lhs.uploadBytesPerSecond > rhs.uploadBytesPerSecond
            }
            if lhs.downloadBytesPerSecond != rhs.downloadBytesPerSecond {
                return lhs.downloadBytesPerSecond > rhs.downloadBytesPerSecond
            }
            let comparison = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
        }
    }

    static func outermostApplicationURL(for executableURL: URL) -> URL? {
        let components = executableURL.standardizedFileURL.pathComponents
        guard let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) else {
            return nil
        }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components[...appIndex])))
    }
}
