import AppKit
import Foundation
import Observation

@Observable
final class AppPortScanner {
    var ports: [PortInfo] = []
    var lastError: String?
    var isScanning = false
    var webServicePorts = Set<Int>()

    typealias Discover = (@escaping ([PortInfo]) -> Void) -> Void
    typealias Probe = ([Int], @escaping (Set<Int>) -> Void) -> Void
    typealias Stop = (PortInfo, ProcessStopMode, @escaping (String?) -> Void) -> Void

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var webState = PortWebProbeState()
    private let discover: Discover
    private let probe: Probe
    private let stopProcess: Stop

    init(discover: @escaping Discover, probe: @escaping Probe, stop: @escaping Stop) {
        self.discover = discover
        self.probe = probe
        self.stopProcess = stop
    }

    convenience init() {
        let scanner = PortScanner()
        self.init(discover: { completion in
            let guiAppPIDs = Set(NSWorkspace.shared.runningApplications
                .filter { $0.bundleIdentifier != nil }.map { Int($0.processIdentifier) })
            DispatchQueue.global(qos: .userInitiated).async {
                let results = scanner.fetchPorts(includeAll: true, excludingPIDs: guiAppPIDs)
                DispatchQueue.main.async { completion(results) }
            }
        }, probe: Self.probeWebServices, stop: { port, mode, completion in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try scanner.stop(port, mode: mode)
                    Thread.sleep(forTimeInterval: 0.25)
                    DispatchQueue.main.async { completion(nil) }
                } catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async { completion(message) }
                }
            }
        })
    }

    func startScanning() {
        scan()
        guard timer == nil else { return }
        let active = generation
        timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, self.generation == active else { return }
            self.scan()
        }
    }

    func stopScanning() {
        generation &+= 1
        timer?.invalidate()
        timer = nil
        isScanning = false
    }

    func scan() {
        guard !isScanning else { return }
        isScanning = true
        let active = generation
        discover { [weak self] results in
            guard let self, self.generation == active else { return }
            self.ports = results
            self.refreshWebServices(for: results)
            self.isScanning = false
        }
    }

    func stop(port: PortInfo, mode: ProcessStopMode) {
        let active = generation
        stopProcess(port, mode) { [weak self] message in
            guard let self, self.generation == active else { return }
            self.lastError = message
            self.scan()
        }
    }

    func preferredWebPort(for ports: [PortInfo]) -> Int? {
        let detected = ports.filter { webServicePorts.contains($0.port) }
        let candidates = detected.isEmpty ? ports : detected
        return candidates.max { lhs, rhs in
            webScore(lhs) < webScore(rhs)
        }?.port
    }

    func isWebService(port: Int) -> Bool {
        webServicePorts.contains(port)
    }

    private func refreshWebServices(for ports: [PortInfo]) {
        let batch = webState.plan(ports, now: ProcessInfo.processInfo.systemUptime)
        publishWebState()
        guard let batch else { return }
        let active = generation
        probe(batch.ports) { [weak self] responsive in
            guard let self, self.generation == active else { return }
            self.webState.apply(responsive, to: batch)
            self.publishWebState()
        }
    }

    private func publishWebState() {
        let responsive = webState.responsivePorts
        if responsive != webServicePorts { webServicePorts = responsive }
    }

    private func webScore(_ port: PortInfo) -> Int {
        var score = 0
        switch port.runtimeName.lowercased() {
        case let value where value.contains("vite"): score += 100
        case let value where value.contains("next") || value.contains("nuxt"): score += 95
        case let value where value.contains("spring") || value.contains("uvicorn") || value.contains("gunicorn") || value.contains("flask"): score += 80
        case let value where value.contains("node"): score += 40
        default: break
        }
        if [3000, 3001, 4000, 5000, 5173, 5174, 8000, 8080, 8081, 8888].contains(port.port) {
            score += 60
        } else if (3000...9999).contains(port.port) {
            score += 10
        }
        return score
    }

    nonisolated static func probeWebServices(
        _ ports: [Int],
        completion: @escaping (Set<Int>) -> Void
    ) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 1
        configuration.connectionProxyDictionary = [:]
        // The first HTTP response is sufficient, including a redirect. Never follow
        // a local development server's Location header to another port or host.
        let session = URLSession(configuration: configuration, delegate: LoopbackProbeDelegate(), delegateQueue: nil)
        let group = DispatchGroup()
        let lock = NSLock()
        var responsivePorts = Set<Int>()

        for port in ports {
            guard let url = URL(string: "http://127.0.0.1:\(port)/") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.cachePolicy = .reloadIgnoringLocalCacheData
            group.enter()
            session.dataTask(with: request) { _, response, _ in
                if response is HTTPURLResponse {
                    lock.lock()
                    responsivePorts.insert(port)
                    lock.unlock()
                }
                group.leave()
            }.resume()
        }

        group.notify(queue: .main) {
            session.finishTasksAndInvalidate()
            completion(responsivePorts)
        }
    }

}

private final class LoopbackProbeDelegate: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
