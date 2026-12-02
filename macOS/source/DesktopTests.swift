import AppKit
import SwiftUI
import WebKit

@main struct DesktopTests {
    @MainActor static func main() async {
        _ = NSApplication.shared
        let model = AppModel(preview: true)
        let hosting = NSHostingView(rootView: MacDesktop(model: model).ignoresSafeArea(.container, edges: .top))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 990, height: 635), styleMask: [.titled, .resizable, .miniaturizable, .closable], backing: .buffered,
            defer: false)
        window.contentView = hosting
        window.orderBack(nil)
        do {
            func desktop(in root: NSView) -> DesktopHost? {
                if let host = root as? DesktopHost { return host }
                return root.subviews.lazy.compactMap { desktop(in: $0) }.first
            }
            hosting.layoutSubtreeIfNeeded()
            guard let view = desktop(in: hosting) else { throw AppError.message("未找到桌面视图。") }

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
            for width in [760, 990] {
                window.setContentSize(NSSize(width: width, height: 635))
                hosting.layoutSubtreeIfNeeded()
                try await wait {
                    let shellTop = view.shell.convert(view.shell.bounds, to: nil).maxY
                    guard abs(window.frame.height - shellTop) < 1 else { return false }
                    return try await run(
                        "document.querySelector('.cc-top').getBoundingClientRect().top === 0 && " +
                        "document.querySelector('.cc-window-controls').getClientRects().length === 0 && " +
                        "document.querySelector('.cc-brand').getBoundingClientRect().left >= 86"
                    ) as? Bool == true
                }
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    guard let button = window.standardWindowButton(kind), button.isEnabled, !button.isHiddenOrHasHiddenAncestor,
                        let chrome = window.contentView?.superview else { throw AppError.message("系统窗口按钮不可用。") }
                    let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
                    let target = chrome.hitTest(button.convert(center, to: chrome.superview))
                    guard target === button || target?.isDescendant(of: button) == true
                    else { throw AppError.message("拖动区域遮挡了系统窗口按钮。") }
                }
            }
            print("PASS: native traffic-light hit testing, no duplicate controls, content flush with window top at both widths.")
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
