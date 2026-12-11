import Foundation

@main struct NettopRestartTests {
    static func main() {
        var policy = NettopRestartBudget()
        for delay in [1.0, 2, 4, 8] { precondition(policy.nextDelay() == delay) }
        precondition(policy.nextDelay() == nil)
        policy.reset()
        precondition(policy.nextDelay() == 1)
        policy.deliveredFrame(hasCounters: true); policy.deliveredFrame(hasCounters: true)
        precondition(policy.nextDelay() == 2, "a flapping child must not reset the budget")
        for _ in 0..<2 { policy.deliveredFrame(hasCounters: true) }
        policy.deliveredFrame(hasCounters: false)
        policy.deliveredFrame(hasCounters: true)
        precondition(policy.nextDelay() == 4, "invalid data breaks a healthy streak")
        for _ in 0..<3 { policy.deliveredFrame(hasCounters: true) }
        precondition(policy.nextDelay() == 1, "sustained recovery replenishes the full budget")
        exerciseProcesses()
        exerciseStopDuringBackoff()
        print("nettop restart budget: finite crash loop, terminal reporting, healthy recovery, explicit restart, concurrent stop/retry verified")
    }

    static func exerciseProcesses() {
        let queue = DispatchQueue(label: "restart.fixture")
        let terminal = DispatchSemaphore(value: 0)
        // All state below is read/written on the real reader queue.
        var starts = 0, frames = 0, failures: [String] = []
        let reader = NettopTrafficReader(interval: 2, queue: queue, restartBudget: .init(delays: [0.03, 0.07])) {
            starts += 1
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            // First run: 3 short exits exhaust its 2 retries. On explicit
            // restart child 5 delivers 3 genuine rate frames after its baseline.
            let stable = "for n in 1 2 3 4; do printf 'fixture.11,0,2\\n'; sleep 0.2; done; exit 7"
            task.arguments = ["-c", starts == 5 ? stable : "exit 7"]
            return task
        }
        reader.onFrame = { _ in frames += 1 }
        reader.onFailure = { error in
            failures.append(error)
            if error.contains("已停止自动重试") { terminal.signal() }
        }
        reader.start(); reader.start()
        precondition(terminal.wait(timeout: .now() + 4) == .success)
        Thread.sleep(forTimeInterval: 0.16)
        queue.sync {
            precondition(starts == 3 && frames == 0 && failures.count == 3)
            precondition(failures.allSatisfy { $0.contains("状态 7") })
        }
        reader.start()
        precondition(terminal.wait(timeout: .now() + 5) == .success)
        queue.sync {
            precondition(starts == 7 && frames == 3 && failures.count == 7)
            precondition(failures[4] == failures[0], "healthy child restarts at the first backoff")
        }
        reader.stop(); queue.sync {}
    }

    static func exerciseStopDuringBackoff() {
        let queue = DispatchQueue(label: "restart.stop.fixture")
        let failed = DispatchSemaphore(value: 0)
        var starts = 0, errors = 0
        let reader = NettopTrafficReader(interval: 2, queue: queue, restartBudget: .init(delays: [0.15])) {
            starts += 1
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            task.arguments = ["-c", "exit 0"] // unexpected even when status is zero
            return task
        }
        reader.onFailure = { _ in errors += 1; failed.signal() }
        reader.start()
        precondition(failed.wait(timeout: .now() + 3) == .success)
        DispatchQueue.concurrentPerform(iterations: 4) { _ in reader.stop() }
        queue.sync {}
        Thread.sleep(forTimeInterval: 0.25)
        queue.sync { precondition(starts == 1 && errors == 1, "cancelled retry or late termination must not revive a stopped reader") }
    }
}
