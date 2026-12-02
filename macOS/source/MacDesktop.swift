import AppKit
import Combine
import SwiftUI
import WebKit

struct MacDesktop: NSViewRepresentable {
    let model: AppModel
    func makeNSView(context: Context) -> DesktopHost { DesktopHost(model: model) }
    func updateNSView(_ view: DesktopHost, context: Context) {}
    static func dismantleNSView(_ view: DesktopHost, coordinator: ()) { view.detach() }
}

private final class TitleDrag: NSView {
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.zoom(nil) } else { window?.performDrag(with: event) }
    }
}

final class DesktopHost: NSView, WKScriptMessageHandler, WKNavigationDelegate {
    override var isFlipped: Bool { true }
    let model: AppModel
    let shell: WKWebView
    private let drag = TitleDrag()
    private var subscriptions = Set<AnyCancellable>()
    private var ready = false, pending = false, dialog = false, transitioning = false
    private var portalRect = NSRect.zero
    private var lastState: Data?
    private var activePage = ""
    private var snapshot: [String: Any]?
    private var restoring = false
    private var lastStartupMessage: String?

    init(model: AppModel) {
        self.model = model
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        shell = WKWebView(frame: .zero, configuration: config)
        super.init(frame: .zero)
        config.userContentController.add(self, name: "campus")
        shell.navigationDelegate = self
        addSubview(shell)
        addSubview(model.portal.webView)
        addSubview(drag)
        model.portal.webView.isHidden = true
        for publisher in [model.objectWillChange, model.portal.objectWillChange] {
            publisher.sink { [weak self] in self?.schedule() }.store(in: &subscriptions)
        }
        load()
    }
    required init?(coder: NSCoder) { fatalError() }
    func detach() {
        shell.configuration.userContentController.removeScriptMessageHandler(forName: "campus")
        subscriptions.removeAll()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.styleMask.insert(.fullSizeContentView)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
    }
    override func layout() {
        super.layout()
        shell.frame = bounds
        // Leave the system traffic lights and the status badge outside the drag surface.
        drag.frame = NSRect(x: 86, y: 0, width: max(0, bounds.width - 206), height: min(59, bounds.height))
        layoutPortal()
    }
    private func layoutPortal() {
        let view = model.portal.webView
        view.frame = portalRect.intersection(bounds).isNull ? .zero : portalRect.intersection(bounds)
        view.isHidden =
            activePage != "portal" || transitioning || dialog || model.portal.address.isEmpty && !model.portal.loading
            || view.frame.isEmpty
    }
    private func load() {
        do {
            guard let file = Bundle.main.url(forResource: "Desktop", withExtension: "html"),
                let bridge = Bundle.main.url(forResource: "MacDesktop", withExtension: "js")
            else { throw AppError.message("缺少桌面界面资源。") }
            let html = try String(contentsOf: file, encoding: .utf8)
                .replacingOccurrences(of: "</head>", with: """
                    <style>
                    html #campusconnect-glass .cc-top { padding-inline-start: 90px; }
                    html #campusconnect-glass .cc-window-controls { display: none; }
                    </style></head>
                    """)
                .replacingOccurrences(of: "Windows", with: "macOS").replacingOccurrences(of: "托盘", with: "菜单栏")
                .replacingOccurrences(
                    of: "请先在 macOS 以太网属性中配置 802.1X，并启用 Wired AutoConfig 服务。", with: "请在 macOS 网络设置安装学校的 802.1X 描述文件并启用自动连接。"
                )
                .replacingOccurrences(of: "认证客户端 EXE", with: "认证客户端 .app")
                .replacingOccurrences(
                    of: "使用 macOS 已保存的配置</option>",
                    with:
                        "使用 macOS 已保存的配置</option><option value='personal'>Wi-Fi 密码</option><option value='enterprise'>企业账号（802.1X）</option>"
                )
                .replacingOccurrences(
                    of: "<button type=\"button\" class=\"cc-text-button cc-left\" data-action=\"wifiSettings\"",
                    with:
                        "<label id='mac-wifi-user-field' hidden>企业 Wi-Fi 用户名<input id='mac-wifi-user' autocomplete='off'></label><label id='mac-wifi-secret-field' hidden>Wi-Fi 密码<input id='mac-wifi-secret' type='password' autocomplete='off'></label><button type=\"button\" class=\"cc-text-button cc-left\" data-action=\"wifiSettings\""
                )
            let controller = shell.configuration.userContentController
            controller.removeAllUserScripts()
            controller.addUserScript(
                WKUserScript(
                    source: try String(contentsOf: bridge, encoding: .utf8), injectionTime: .atDocumentStart,
                    forMainFrameOnly: true))
            shell.loadHTMLString(html, baseURL: nil)
        } catch { model.record(error.localizedDescription) }
    }
    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(
            action.request.url?.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        ready = false
        lastState = nil
        activePage = ""
        layoutPortal()
        load()
    }
    private func send(_ data: [String: Any]) {
        guard ready else { return }
        shell.callAsyncJavaScript(
            "window.campus.receive(message)", arguments: ["message": data], in: nil, in: .page, completionHandler: nil)
    }
    private var pageName: String {
        switch model.page {
        case .dashboard: return "dashboard"
        case .settings: return "settings"
        case .portal: return "portal"
        }
    }
    private func schedule() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            self?.pending = false
            self?.pushState()
        }
    }
    private func pushState() {
        guard ready else { return }
        let m = model
        let startupState = String(m.launchAtLogin) + m.startupMessage
        if lastStartupMessage != startupState {
            lastStartupMessage = startupState
            startup()
        }
        let state: [String: Any] = [
            "connectionTitle": m.connectionTitle, "status": m.status, "target": m.target,
            "backupTarget": m.backup?.profile.ssid ?? "", "wiredMode": m.wiredMode, "wiredAuth": m.saved.wiredAuth.rawValue,
            "automatic": m.automatic, "campusConnected": m.campusConnected, "internetOnline": m.internet == true,
            "internetCheck": m.internet as Any? ?? NSNull(), "webPortalEnabled": m.webPortalEnabled,
            "busy": m.scanning || m.joining,
            "permissionNeeded": !m.authorized, "portalStatus": m.portal.message, "portalAddress": m.portal.address,
            "canExportPortal": m.portal.canExportPage, "exportingPortal": m.portal.exporting,
            "currentSsid": m.currentSSID ?? "", "ethernetAdapters": m.ethernetInterfaces.map(\.name),
            "broadbandEntries": m.broadbandServices,
            "lastScan": m.lastScan?.formatted(date: .omitted, time: .shortened) ?? "",
            "networks": m.networks.map {
                ["ssid": $0.ssid, "signal": max(0, min(100, 2 * ($0.signal + 100))), "secure": $0.security != "开放"]
                    as [String: Any]
            },
        ]
        if let encoded = try? JSONSerialization.data(withJSONObject: state, options: .sortedKeys), encoded != lastState {
            lastState = encoded
            send(["kind": "state", "state": state])
        }
        if activePage != pageName {
            activePage = pageName
            send(["kind": "page", "page": pageName])
        }
        if let field = m.guidedSetting {
            m.guidedSetting = nil
            send([
                "kind": "guide", "field": field == "portalURL" ? "portalUrl" : field,
                "backup": m.activeProfile.ssid != m.saved.ssid,
            ])
        }
        layoutPortal()
    }
    private func entry(_ item: ConnectionSettings) -> [String: Any] {
        let p = item.profile
        return [
            "profile": [
                "ssid": p.ssid, "connectionMode": p.isWired ? "wired" : "wifi", "wiredAuth": p.wiredAuth.rawValue,
                "ethernetName": p.ethernetName, "broadbandName": p.broadbandName,
                "authenticationClient": p.authenticationClient,
                "portalUrl": p.portalURL, "username": p.username, "serviceOption": p.serviceOption, "autoSubmit": p.autoSubmit,
                "portalEnabled": p.portalEnabled, "automatic": model.automatic, "useSavedWifiProfile": p.joinMode == .saved,
                "joinMode": p.joinMode.rawValue, "wifiUsername": p.wifiUsername, "wifiSecret": item.secrets.wifi,
            ] as [String: Any],
            "password": item.secrets.portal,
        ]
    }
    private func profiles() {
        var entries = ["wifi": entry(model.settings(wired: false)), "wired": entry(model.settings(wired: true))]
        if let backup = model.backup { entries["wifi-backup"] = entry(backup) }
        var msg = entries[model.saved.isWired ? "wired" : "wifi"]!
        msg["kind"] = "profile"
        msg["profiles"] = entries
        send(msg)
    }
    private func startup() {
        send(["kind": "startup", "enabled": model.launchAtLogin, "available": true, "error": model.startupMessage])
    }
    private func parse(_ value: [String: Any], password: String) -> ConnectionSettings {
        var p = CampusProfile.empty(wired: value["connectionMode"] as? String == "wired")
        func string(_ key: String) -> String { value[key] as? String ?? "" }
        p.ssid = string("ssid").trimmingCharacters(in: .whitespacesAndNewlines)
        p.wiredAuth = WiredAuth(rawValue: string("wiredAuth")) ?? .web
        p.ethernetName = string("ethernetName")
        p.broadbandName = string("broadbandName")
        p.authenticationClient = string("authenticationClient")
        p.portalURL = string("portalUrl").trimmingCharacters(in: .whitespacesAndNewlines)
        p.username = string("username")
        p.serviceOption = string("serviceOption")
        p.portalEnabled = value["portalEnabled"] as? Bool ?? true
        p.autoSubmit = value["autoSubmit"] as? Bool ?? true
        p.joinMode = JoinMode(rawValue: string("joinMode")) ?? (value["useSavedWifiProfile"] as? Bool == true ? .saved : .open)
        p.wifiUsername = string("wifiUsername")
        p.automatic = value["automatic"] as? Bool ?? false
        return ConnectionSettings(profile: p, secrets: Secrets(wifi: string("wifiSecret"), portal: password))
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive event: WKScriptMessage) {
        guard event.webView === shell, event.frameInfo.isMainFrame,
            event.frameInfo.request.url?.absoluteString == "about:blank",
            let data = event.body as? [String: Any], let command = data["command"] as? String
        else { return }
        let m = model
        let enabled = data["enabled"] as? Bool == true
        switch command {
        case "ready":
            ready = true
            let previous = snapshot
            restoring = previous != nil
            profiles()
            startup()
            send(["kind": "captchaModel", "enabled": m.portal.modelEnabled])
            pushState()
            if let previous { send(["kind": "restore", "snapshot": previous, "page": pageName]) }
        case "draft": if !restoring { snapshot = data["snapshot"] as? [String: Any] }
        case "hydrated": restoring = false
        case "page":
            activePage = data["page"] as? String ?? ""
            transitioning = data["transitioning"] as? Bool == true
            m.selectPage(activePage == "portal" ? .portal : activePage == "settings" ? .settings : .dashboard)
            layoutPortal()
        case "portalBounds":
            func n(_ key: String) -> CGFloat { (data[key] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0 }
            portalRect = NSRect(x: n("x"), y: n("y"), width: n("width"), height: n("height"))
            layoutPortal()
        case "shellDialog":
            dialog = data["open"] as? Bool == true
            layoutPortal()
        case "refresh": m.refresh()
        case "connect": m.connect(manual: true)
        case "openPortal", "discoverPortal": m.openPortal(discover: command == "discoverPortal")
        case "checkInternet": m.verifyInternet(manual: true)
        case "stopPortal": m.stopAuthentication()
        case "location": m.requestPermission()
        case "save", "setAutomatic":
            if command == "setAutomatic" && !enabled {
                m.setAutomatic(false)
                pushState()
                break
            }
            guard let dict = data["profile"] as? [String: Any] else { return }
            let item = parse(dict, password: data["password"] as? String ?? "")
            let other = data["backup"] as? [String: Any] ?? [:]
            let backup = parse(other["profile"] as? [String: Any] ?? [:], password: other["password"] as? String ?? "")
            m.draft = item.profile
            m.wifiPassword = item.secrets.wifi
            m.portalPassword = item.secrets.portal
            if m.save(
                enable: command == "setAutomatic" ? enabled : item.profile.automatic, updateBackup: !item.profile.isWired,
                backupDraft: backup.profile.ssid.isEmpty ? nil : backup)
            {
                profiles()
            }
            pushState()
        case "setStartup":
            m.setLaunchAtLogin(enabled)
            startup()
        case "setCaptchaModel":
            m.portal.modelEnabled = enabled
            send(["kind": "captchaModel", "enabled": enabled])
        case "chooseAuthClient":
            m.chooseAuthenticationClient()
            send(["kind": "authClient", "path": m.draft.authenticationClient])
        case "adoptAddress":
            if m.adoptAddress() {
                send(["kind": "address", "address": m.portal.address, "backup": m.activeProfile.ssid != m.saved.ssid])
            }
        case "copyFeedback":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("3325725312q", forType: .string)
            send(["kind": "feedbackCopied"])
        case "exportLog": m.exportLog()
        case "exportPortal": Task { await m.portal.exportPage() }
        case "showCaptcha": Task { await m.portal.showCaptcha() }
        case "windowMinimize": window?.miniaturize(nil)
        case "windowMaximize":
            window?.zoom(nil)
            send(["kind": "windowState", "maximized": window?.isZoomed == true])
        case "windowClose": window?.performClose(nil)
        case "wifiSettings", "broadbandSettings", "ethernetSettings", "networkConnections":
            if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        default: break
        }
    }
}
