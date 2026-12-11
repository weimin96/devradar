import Foundation

@main
struct PortWebProbeStateTests {
    static func endpoint(_ port: Int, pid: Int = 71, birth: UInt64 = 17,
                         container: String? = nil, development: Bool = true) -> PortInfo {
        PortInfo(port: port, processName: container == nil ? "node" : "docker",
                 pid: container == nil ? pid : 0, directory: nil, command: "same-command", executable: nil,
                 projectDirectory: development ? "/example" : nil, projectRootDirectory: nil,
                 projectName: nil, serviceName: nil, containerID: container, containerName: nil,
                 composeProject: nil, composeService: nil, cpuPercent: nil, memoryBytes: nil, uptimeSeconds: nil,
                 processIdentity: container == nil
                     ? ProcessIdentity(executable: "/node", startedAtSeconds: birth, startedAtMicroseconds: 0) : nil)
    }

    @MainActor
    static func main() async throws {
        func check(_ value: @autoclosure () -> Bool, _ message: String) {
            guard value() else { fatalError(message) }
        }

        var state = PortWebProbeState()
        let listeners = (5100...5157).map { endpoint($0) }
        let first = state.plan(listeners.reversed(), now: 100)!
        check(first.ports == Array(5100...5147), "48 distinct, deterministic requests per refresh")
        state.apply(Set(first.ports), to: first)
        let second = state.plan(listeners, now: 105)!
        check(second.ports == Array(5148...5157), "all deferred ports stay due at the next refresh")
        state.apply(Set(second.ports), to: second)
        check(state.plan(listeners, now: 129) == nil, "no probes before the individual TTL")
        let expired = state.plan(listeners, now: 130)!
        check(expired.ports == first.ports, "30-second expiry applies only to attempted ports")
        state.apply([], to: expired)
        state.apply(Set(first.ports), to: first)
        check(state.responsivePorts == Set(second.ports), "old completion cannot restore a newer negative result")

        let a = endpoint(8000, container: "A"), b = endpoint(8000, container: "B")
        let p = endpoint(8080), replacement = endpoint(8080, birth: 18)
        let old = state.plan([a, a, p, endpoint(9999, development: false)], now: 131)!
        check(old.ports == [8000, 8080], "ignore non-dev listeners and coalesce identical rows")
        let changed = state.plan([b, replacement], now: 132)!
        check(changed.ports == old.ports, "replaced container or reused PID with same command is a new listener")
        state.apply(Set(old.ports), to: old)
        check(state.responsivePorts.isEmpty, "previous owner cannot confirm replacement")
        state.apply(Set(changed.ports), to: changed)
        check(state.plan([a, b, p, replacement], now: 133) == nil && state.responsivePorts.isEmpty,
              "shared numeric endpoints cannot prove which listener speaks HTTP")
        let reappeared = state.plan([b], now: 134)!
        _ = state.plan([], now: 135)
        _ = state.plan([b], now: 136)
        state.apply([8000], to: reappeared)
        check(state.responsivePorts.isEmpty, "disappearance invalidates a late reply even when the same owner returns")

        // Exercise the menubar entry points without lsof, network requests or process signals.
        var scans: [(AppPortScanner.Discovery) -> Void] = []
        var probes: [([Int], (Set<Int>) -> Void)] = []
        var stops: [(String?) -> Void] = []
        let app = AppPortScanner(discover: { scans.append($0) },
                                 probe: { probes.append(($0, $1)) },
                                 stop: { _, _, done in stops.append(done) })
        app.startScanning()
        app.scan()
        check(scans.count == 1 && app.isScanning, "refresh coalesces with the active scan")
        app.stopScanning()
        app.startScanning()
        scans[0](.success(.init(ports: [a])))
        check(app.isScanning && app.ports.isEmpty && probes.isEmpty, "old scan cannot finish or trigger probes in new session")
        scans[1](.success(.init(ports: [b])))
        check(!app.isScanning && probes[0].0 == [8000], "accepted discoveries dispatch only planned ports")
        app.stop(port: b, mode: .terminate)
        app.stopScanning()
        probes[0].1([8000])
        stops[0]("obsolete")
        check(!app.isWebService(port: 8000) && app.lastError == nil && scans.count == 2,
              "stop invalidates discovery, probe and process-stop callbacks")
        app.startScanning()
        scans[2](.success(.init(ports: [p, b])))
        probes.last!.1([8080])
        check(app.preferredWebPort(for: [b, p]) == 8080, "the UI prefers the confirmed current web service")
        app.scan()
        scans.last!(.failure(PortScannerError.commandFailed("test failure")))
        check(app.ports == [p, b] && !app.isScanning && app.lastError?.contains("test failure") == true,
              "failed refresh retains observed rows and displays a diagnostic")
        app.scan()
        scans.last!(.success(.init(ports: [], dockerUnavailable: true)))
        check(app.ports.map(\.id) == [b.id] && app.preferredWebPort(for: app.ports) == nil && !app.isWebService(port: b.port) && app.lastError?.contains("Docker") == true,
              "Docker failure retains stale containers without probing them")
        app.scan()
        scans.last!(.success(.init(ports: [])))
        check(app.ports.isEmpty && app.lastError == nil, "successful empty scan clears previous rows and scan errors")

        var outside = endpoint(5432)
        outside.allowsLoopbackProbe = false
        check(state.plan([outside], now: 160) == nil, "interface-only listeners do not trigger a localhost request")
        app.stopScanning()
        if CommandLine.arguments.dropFirst().contains("--loopback") {
            try await LoopbackWebProbeCheck.run()
        }
        print("PortWebProbeStateTests: scheduling, identity, expiry and stop/restart passed (offline)")
    }
}
