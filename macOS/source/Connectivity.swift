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

private final class ProbeRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension Connectivity {
    struct Probe {
        var captive = false
        var entry: URL?
        var detail = "HTTP 探测未取得响应"
    }
    private static let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]; config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 4; config.timeoutIntervalForResource = 4
        return URLSession(configuration: config, delegate: ProbeRedirects(), delegateQueue: nil)
    }()
    static func usableEntry(_ url: URL) -> Bool {
        guard PortalScript.origin(url) != nil, url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), !["www.msftconnecttest.com","www.msftncsi.com","captive.apple.com","www.baidu.com"].contains(host) else { return false }
        let path = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if ["a79.htm","f.htm","srun_portal_success","srun_portal_success_mobile"].contains(path) ||
            (url.port == 9002 && ["in0","0"].contains(path)) { return false }
        return !path.hasPrefix("eportal/") || (!path.hasSuffix("/success.jsp") && !path.contains("redirectortosuccess") &&
            !(path.hasSuffix("/index.jsp") && (url.query ?? "").isEmpty))
    }
    static func classify(status:Int, address:URL, location:String?, body:Data) -> Probe {
        let redirect=[301,302,303,307,308].contains(status)
        let url=location.flatMap { URL(string:$0,relativeTo:address)?.absoluteURL }
        let captive=redirect || status==511 || (status==200 && String(decoding:body,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) != "Microsoft Connect Test")
        return Probe(captive:captive,entry:redirect ? url.flatMap { usableEntry($0) ? $0 : nil } : nil,
                     detail:"HTTP 状态码 \(status)，认证拦截 \(captive)，跳转 \(redirect)")
    }
    static func probe(_ address:URL = URL(string:"http://www.msftconnecttest.com/connecttest.txt")!) async -> Probe {
        do {
            let (stream,response)=try await probeSession.bytes(for: URLRequest(url:address,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:4))
            defer { stream.task.cancel() }
            guard let http=response as? HTTPURLResponse else { return Probe() }
            var data=Data()
            if http.statusCode==200 {
                for try await byte in stream { data.append(byte); if data.count==512 { break } }
            }
            return classify(status:http.statusCode,address:address,location:http.value(forHTTPHeaderField:"Location"),body:data)
        } catch { return Probe(detail:"HTTP 探测失败 "+DiagnosticInfo.error(error)) }
    }
}
