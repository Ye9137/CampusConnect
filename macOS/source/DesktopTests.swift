import AppKit
import WebKit

@main struct DesktopTests {
    @MainActor static func main() async {
        _ = NSApplication.shared
        let model = AppModel(preview: true)
        let view = DesktopHost(model: model)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 990, height: 635), styleMask: [.titled, .resizable], backing: .buffered,
            defer: false)
        window.contentView = view
        window.orderBack(nil)
        do {
            func wait(_ condition: @escaping () async throws -> Bool) async throws {
                for _ in 0..<120 {
                    if (try? await condition()) == true { return }
                    try await Task.sleep(nanoseconds: 50_000_000)
                }
                throw AppError.message("桌面页面没有到达预期状态。")
            }
            func run(_ code: String) async throws -> Any? { try await view.shell.evaluateJavaScript(code) }
            try await wait {
                try await run(
                    "document.querySelector('#connection-title')?.textContent === '请先设置校园 Wi-Fi 名称' && !document.querySelector('#captcha-model').disabled"
                ) as? Bool == true
            }
            if let screenshot = ProcessInfo.processInfo.environment["CAMPUS_DESKTOP_PREVIEW"] {
                try await Task.sleep(nanoseconds: 300_000_000)
                let image = try await view.shell.takeSnapshot(configuration: nil)
                if let data = image.tiffRepresentation,
                    let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
                {
                    try png.write(to: URL(fileURLWithPath: screenshot))
                }
            }
            _ = try await run(
                "document.querySelector('[data-page=settings]').dispatchEvent(new PointerEvent('pointerenter',{pointerType:'mouse'}))"
            )
            try await wait { model.page == .settings }
            _ = try await run(
                "document.querySelector('#wifi-mode').value='enterprise';document.querySelector('#wifi-mode').dispatchEvent(new Event('change')); void 0"
            )
            guard
                try await run(
                    "!document.querySelector('#mac-wifi-user-field').hidden && !document.querySelector('#mac-wifi-secret-field').hidden"
                ) as? Bool == true
            else { throw AppError.message("企业认证输入项不可见。") }
            _ = try await run("document.querySelector('#open-feedback').click()")
            guard try await run("document.querySelector('#feedback').open") as? Bool == true else {
                throw AppError.message("反馈入口不可用。")
            }
            _ = try await run(
                "document.querySelector('#feedback').close();document.querySelector('[data-page=portal]').click()")
            try await wait { model.page == .portal }
            model.selectPage(.dashboard)
            try await wait {
                try await run("document.querySelector('[data-page=dashboard]').getAttribute('aria-current') === 'page'")
                    as? Bool == true
            }
            let fixtureURL = "https://portal.test/app.js?token=private-value"
            let archive: [String: Any] = [
                "WebMainResource": ["WebResourceData": Data("raw-private-html".utf8)],
                "WebSubresources": [
                    [
                        "WebResourceURL": fixtureURL, "WebResourceMIMEType": "application/javascript",
                        "WebResourceData": Data("fixture();".utf8),
                    ],
                    [
                        "WebResourceURL": "https://portal.test/session", "WebResourceMIMEType": "application/json",
                        "WebResourceData": Data("private".utf8),
                    ],
                ],
            ]
            let bytes = try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0)
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let files = try PortalArchive.assets(
                from: bytes, pages: [["references": [[fixtureURL, "Script"]]]], into: dir, redact: { $0 })
            guard files.count == 1, files[0]["url"] == "https://portal.test/app.js", let path = files[0]["file"],
                try String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8) == "fixture();"
            else { throw AppError.message("网页源码包未正确导出静态脚本。") }
            print("PASS: archive exports the referenced JavaScript, omits query tokens and session records.")
            print(
                "PASS: native WKWebView desktop, state handshake, navigation in both directions, enterprise fields, feedback, CAPTCHA switch."
            )
            view.detach()
            exit(0)
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }
}
