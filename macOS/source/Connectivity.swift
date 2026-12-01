import Foundation
import Darwin

// Match a normal system ping: one ICMP reply from Baidu means online.
// This uses the system route (including a VPN if the system routes it there).
enum Connectivity {
    static func check(diagnostic: ((String) -> Void)? = nil, completion: @escaping (InternetStatus) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            var events: [String] = []
            let result = runPing(executable: "/sbin/ping", arguments: ["-n", "-c", "1", "-W", "3000", "-t", "4", "www.baidu.com"]) { events.append($0) }
            let trace = events
            DispatchQueue.main.async {
                trace.forEach { diagnostic?($0) }
                completion(result)
            }
        }
    }
    static func runPing(executable: String, arguments: [String], timeout: TimeInterval = 4, diagnostic: ((String) -> Void)? = nil) -> InternetStatus {
        let started = ProcessInfo.processInfo.systemUptime
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completed.signal() }
        do { try process.run() } catch {
            diagnostic?("ICMP 探测无法启动 \(DiagnosticInfo.error(error)) elapsedMs=\(DiagnosticInfo.elapsed(started))")
            return .unavailable
        }
        if completed.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if completed.wait(timeout: .now() + 1) == .timedOut && process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            diagnostic?("ICMP 探测超时 limitMs=\(Int(timeout * 1000)) elapsedMs=\(DiagnosticInfo.elapsed(started))")
            return .unavailable
        }
        diagnostic?("ICMP 探测结束 termination=\(process.terminationReason == .exit ? "exit" : "signal") code=\(process.terminationStatus) elapsedMs=\(DiagnosticInfo.elapsed(started))")
        return process.terminationReason == .exit && process.terminationStatus == 0 ? .online : .unavailable
    }
}
