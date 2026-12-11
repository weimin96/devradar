import Foundation

/// Upload counters from nettop's non-loopback interface filter. Process
/// summaries retain the system's accounting instead of summing live sockets.
nonisolated enum NettopUploadRates {
    enum ParseError: LocalizedError {
        case interval
        case total
        case columns
        case pid
        case counter(Int)

        var errorDescription: String? {
            switch self {
            case .interval: return "采样间隔必须大于零，已跳过本次采样"
            case .total: return "总上传速率超出可表示范围，已跳过本次采样"
            case .columns: return "网络监控列顺序不受支持，已跳过本次采样"
            case .pid: return "进程 PID 超出系统范围，已跳过本次采样"
            case .counter(let pid): return "进程 \(pid) 的字节计数无效，已跳过本次采样"
            }
        }
    }

    static func arguments(interval: Int, externalOnly: Bool) -> [String] {
        ["-P", "-n", "-x", "-d", "-L", "0", "-J", "bytes_in,bytes_out", "-s", String(interval), "-c"] +
            (externalOnly ? ["-t", "external"] : [])
    }

    static func parse(_ lines: [String], interval: Int) throws -> [Int: Int] {
        guard interval > 0 else { throw ParseError.interval }
        var rates: [Int: Int] = [:]
        var total = 0
        for rawLine in lines {
            let fields = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: ",", omittingEmptySubsequences: false)
            guard let first = fields.first else { continue }
            let process = first.trimmingCharacters(in: .whitespaces)
            if process.isEmpty {
                guard fields.dropFirst().contains(where: { !$0.isEmpty }) else { continue }
                guard fields.count >= 3, fields[1] == "bytes_in", fields[2] == "bytes_out" else { throw ParseError.columns }
                continue
            }
            guard !process.contains("<->"), let dot = process.lastIndex(of: "."), dot != process.startIndex else { continue }
            let suffix = process[process.index(after: dot)...]
            let digits = suffix.first == "-" || suffix.first == "+" ? suffix.dropFirst() : suffix[...]
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { continue }
            guard digits.count == suffix.count, let kernelPID = Int32(digits) else { throw ParseError.pid }
            guard kernelPID > 0 else { continue } // system PID zero is not an application
            let pid = Int(kernelPID)
            guard fields.count >= 3, unsignedBytes(fields[1]) != nil, let bytes = unsignedBytes(fields[2]) else {
                throw ParseError.counter(pid)
            }
            guard let rate = Int(exactly: bytes / UInt64(interval)) else { throw ParseError.total }
            let (next, overflow) = total.addingReportingOverflow(rate)
            guard !overflow else { throw ParseError.total }
            // All rates are nonnegative. Bounding the whole frame also bounds
            // each PID and every application-level subset aggregated by callers.
            total = next
            rates[pid, default: 0] += rate
        }
        return rates
    }
    private static func unsignedBytes(_ value: Substring) -> UInt64? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UInt64(value)
    }

}
