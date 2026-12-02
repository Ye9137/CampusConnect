import AppKit
import SwiftUI
import WebKit
import Network

final class PortalController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    @Published var message = "连接校园网后，在这里完成上网认证。"
    @Published var address = ""
    @Published var loading = false
    var requiresInteraction = false
    var isAuthenticating: Bool {
        preparing || (profile != nil && clearingBrowsingData != nil) || authenticationDeadline != nil ||
            (!submitted && !filled && !requiresInteraction && fillingGeneration == generation)
    }
    var onProblem: ((PortalProblem?) -> Void)?
    var onDiagnostic: ((String) -> Void)?
    private var problemGate = PortalProblemGate()
    var onSubmission: (() -> Void)?
    var onAuthentication: (() -> Void)?
    var modelEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "captchaModelEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "captchaModelEnabled") }
    }
    @Published var exporting = false
    private var captchaDialogOpen = false
    private var watchingCaptcha: Int?
    private var statusWindows: [WKWebView:NSWindow] = [:]
    private var railwayGateway: URL?
    private var retryNotBefore = Date.distantPast
    var canExportPage: Bool { profile != nil && webView.url.flatMap(PortalScript.origin) != nil }
    var retryDue: Bool { Date() >= retryNotBefore }
    private var profile: CampusProfile?
    private var password = ""
    private var generation = 0
    private var submitted = false
    private var filled = false
    private var continueAfterNavigation = false
    private var fillingGeneration: Int?
    private var entryURL: URL?
    private var formDeadline = Date.distantPast
    private var fillRecoveryCount = 0
    private var nextFillTime: TimeInterval = 0
    private var clearingBrowsingData: Task<Void, Never>?
    private var preparing = false
    private var authenticationDeadline: Date?
    private var observingGeneration: Int?
    private var authenticationConfirmed = false
    private var internetConfirmed = false
    private var pageHTTPError = false
    private var navigationStartedAt = ProcessInfo.processInfo.systemUptime
    private var lastFillStatus: String?
    private var lastAuthenticationStatus: String?
    private let fillWiFi = WiFiService()
    private let campusProxy = CampusProxy()
    private var bootstrapSource = ""

    private func trace(_ detail: String) { onDiagnostic?("generation=\(generation) \(detail)") }

    private func clearProblem() {
        problemGate.reset()
        onProblem?(nil)
    }
    private func temporaryFailure(_ text: String) {
        if profile?.automatic != true || profile?.autoSubmit != true { reportFailure("submission-unconfirmed",text); return }
        generation += 1; authenticationDeadline=nil; submitted=false; filled=true; password=""
        requiresInteraction=false; continueAfterNavigation=false; loading=false; preparing=false
        retryNotBefore=Date().addingTimeInterval(AutoPolicy.checkInterval); message=text
        trace("暂时故障，将在下一轮联网检查后重试")
    }
    func reportFailure(_ code: String, _ message: String) {
        generation += 1
        trace("认证中断 code=\(code) requiresInteraction=true")
        requiresInteraction = true; filled = true; continueAfterNavigation = false; password = ""; authenticationDeadline = nil
        loading = false; preparing = false
        self.message = message
        if let problem = problemGate.report(code, serviceOption: profile?.serviceOption) { onProblem?(problem) }
    }

    override init() {
        let config = WKWebViewConfiguration()
        // An isolated browser session keeps campus authentication separate from Safari.
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    func open(profile: CampusProfile, password: String, discoveryHost: String? = nil, background: Bool = false) {
        clearProblem()
        generation += 1
        let expected = generation
        trace("会话开始 mode=\(profile.isWired ? "wired" : "wifi") discovery=\(profile.validPortalURL == nil) autoSubmit=\(profile.autoSubmit)")
        preparing = true
        webView.stopLoading()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.clearingBrowsingData?.value
            if background, self.entryURL?.host == profile.validPortalURL?.host, await self.hasLiveStatusForOpen(expected: expected) { self.preparing = false; return }
            guard expected == self.generation else { return }
            self.fillWiFi.readConnection(profile: profile) { [weak self] connected in
                guard let self, expected == self.generation else { return }
                self.trace("认证前接口检查 connected=\(connected)")
                guard connected else {
                    self.preparing = false; self.message = profile.isWired ? "请先插好网线并启用有线网络，再打开认证页。" : "请先连接 \(profile.ssid)，再打开认证页。"; return
                }
                self.load(profile: profile, password: password, discoveryHost: discoveryHost)
            }
        }
    }
    private func load(profile: CampusProfile, password: String, discoveryHost: String?) {
        requiresInteraction = !profile.autoSubmit
        submitted = false; filled = false; authenticationDeadline = nil; authenticationConfirmed = false; internetConfirmed = false
        self.profile = profile; self.password = password
        closeStatusWindows()
        retryNotBefore = .distantPast
        railwayGateway = profile.validPortalURL.flatMap { url in
            url.path.lowercased() == "/a79.htm" ? PortalScript.origin(url).flatMap { URL(string:$0 + "/") } : nil
        }
        entryURL = railwayGateway ?? profile.validPortalURL
        fillRecoveryCount = 0
        nextFillTime = 0
        continueAfterNavigation = profile.validPortalURL != nil
        let url = entryURL ?? URL(string: "http://captive.apple.com/hotspot-detect.html")!
        webView.configuration.userContentController.removeAllUserScripts()
        bootstrapSource = ""
        if let origin = PortalScript.origin(url),
           let resource = Bundle.main.url(forResource: "PortalBootstrap", withExtension: "js"),
           let bootstrap = try? String(contentsOf: resource, encoding: .utf8),
           let json = try? JSONSerialization.data(withJSONObject: origin, options: [.fragmentsAllowed]) {
            bootstrapSource = bootstrap
            let script = bootstrap.replacingOccurrences(of: "/*CAMPUS_ORIGIN*/", with: String(decoding: json, as: UTF8.self))
            webView.configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        loading = true
        message = profile.validPortalURL == nil ? "正在探测认证页…" : "正在打开校园网认证页…"
        let expected = generation
        let selectedName = profile.isWired ? WiredSystem.selected(profile, from: WiredSystem.interfaces())?.name : nil
        let selectedInterface = WiredNetwork.shared.interfaces.first { $0.name == selectedName }
        if profile.isWired && selectedInterface == nil {
            preparing = false; loading = false; message = "所选以太网接口尚未就绪，请等待获取地址后重试。"; return
        }
        campusProxy.start(interfaceType: profile.isWired ? .wiredEthernet : .wifi, requiredInterface: selectedInterface) { [weak self] result in
            guard let self, expected == self.generation else { return }
            switch result {
            case .success(let port):
                self.trace("校园直连代理就绪")
                self.webView.configuration.websiteDataStore.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))]
                self.preparing = false
                self.webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
            case .failure(let error):
                self.trace("校园直连初始化失败 \(DiagnosticInfo.error(error))")
                self.reportFailure("load-failed", "校园直连初始化失败，请检查校园网络后重试。")
            }
        }
    }

    func stop() {
        if profile != nil { trace("停止认证") }
        clearProblem()
        generation += 1
        profile = nil; password = ""; submitted = false; filled = false; continueAfterNavigation = false; requiresInteraction = false; authenticationDeadline = nil; authenticationConfirmed = false; internetConfirmed = false
        closeStatusWindows(); railwayGateway = nil
        entryURL = nil; address = ""; preparing = false
        webView.stopLoading(); loading = false
        campusProxy.stop()
        message = "认证已暂停。"
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard clearingBrowsingData == nil, let url = navigationAction.request.url,
              ["http", "https", "about"].contains(url.scheme?.lowercased() ?? "") else {
            decisionHandler(.cancel); return
        }
        if webView != self.webView {
            decisionHandler(isStatusURL(url) ? .allow : .cancel); return
        }
        if let host = railwayGateway?.host, url.scheme != "about", (url.host != host || (railwayGateway?.scheme == "https" && url.scheme != "https")) {
            decisionHandler(.cancel); reportFailure("load-failed", "学校网关跳转到其他站点，请确认登录入口。"); return
        }
        decisionHandler(.allow)
    }

    private func isStatusURL(_ url: URL) -> Bool {
        url.host == entryURL?.host && url.port == 9002 && ["/in0", "/0"].contains(url.path.lowercased()) && PortalScript.origin(url) != nil
    }
    private func closeStatusWindows() {
        let windows = statusWindows
        statusWindows.removeAll()
        for (view,window) in windows { view.navigationDelegate=nil; view.uiDelegate=nil; view.stopLoading(); window.close() }
    }
    @MainActor private func hasLiveStatusForOpen(expected: Int) async -> Bool {
        guard let profile else { return false }
        for view in Array(statusWindows.keys) {
            guard expected == generation, let url=view.url, isStatusURL(url),
                  let current=try? PortalScript.atCurrentPage(profile:profile,url:url),
                  let script=try? PortalScript.build(profile:current,password:"",statusOnly:true,drcomOnly:true) else { continue }
            if let result=try? await view.evaluateJavaScript(script) as? String, result=="authenticated", expected == generation, statusWindows[view] != nil {
                confirmAuthentication(); return true
            }
        }
        return false
    }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if view !== webView { webViewDidClose(view); return }
        guard profile != nil, !internetConfirmed else { return }
        if requiresInteraction { reportFailure("load-failed","认证页进程已退出，请重新打开学校页面。") }
        else { temporaryFailure("认证页进程已退出，正在复查校园网。") }
    }

    func webViewDidClose(_ view: WKWebView) { statusWindows.removeValue(forKey:view)?.close() }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if profile != nil, navigationAction.targetFrame == nil,
           let url = navigationAction.request.url, PortalScript.origin(url) != nil {
            if isStatusURL(url), statusWindows.count < 4 {
                let popup=WKWebView(frame:.zero,configuration:configuration)
                popup.navigationDelegate=self; popup.uiDelegate=self
                let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:380,height:200),styleMask:[.titled,.closable],backing:.buffered,defer:false)
                panel.isReleasedWhenClosed=false; panel.title="校园认证状态"; panel.contentView=popup
                statusWindows[popup]=panel; panel.center(); panel.orderFront(nil)
                return popup
            }
            self.webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if webView !== self.webView { decisionHandler(.allow); return }
        guard clearingBrowsingData == nil else { decisionHandler(.cancel); return }
        if !internetConfirmed, profile != nil, navigationResponse.isForMainFrame,
           let response = navigationResponse.response as? HTTPURLResponse {
            trace("HTTP 响应 status=\(response.statusCode)")
            if response.statusCode >= 400 {
                pageHTTPError = true
                if [408,429].contains(response.statusCode) || (500...599).contains(response.statusCode) {
                    temporaryFailure("学校认证服务器暂时不可用（HTTP \(response.statusCode)）。")
                } else { reportFailure("load-failed", "学校认证服务器返回 HTTP \(response.statusCode)，已暂停自动重试。") }
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        guard clearingBrowsingData == nil else { return }
        generation += 1; loading = true; pageHTTPError = false
        navigationStartedAt = ProcessInfo.processInfo.systemUptime
        trace("主框架导航开始")
        if continueAfterNavigation && !password.isEmpty {
            submitted = false; filled = false
            requiresInteraction = profile?.autoSubmit != true
        }
        if authenticationDeadline != nil { observeAuthentication() }
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        if profile != nil { trace("主框架收到服务器重定向") }
    }
    private func bindCurrentPage() {
        guard let profile, profile.validPortalURL != nil, let current = webView.url,
              let active = try? PortalScript.atCurrentPage(profile: profile, url: current) else { return }
        self.profile = active
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        guard clearingBrowsingData == nil else { return }
        bindCurrentPage()
        startFilling()
    }
    private func startFilling() {
        guard !preparing, clearingBrowsingData == nil, fillingGeneration != generation, !submitted, !filled else { return }
        fillingGeneration = generation
        lastFillStatus = nil
        trace("开始检测登录表单")
        formDeadline = Date().addingTimeInterval(90)
        let expected = generation
        let delay = max(0, nextFillTime - ProcessInfo.processInfo.systemUptime)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.attemptFill(generation: expected, attempt: 0)
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView !== self.webView {
            let expected = generation
            Task { @MainActor in _ = await hasLiveStatusForOpen(expected: expected) }
            return
        }
        guard clearingBrowsingData == nil else { return }
        loading = false
        trace("主框架导航完成 elapsedMs=\(DiagnosticInfo.elapsed(navigationStartedAt))")
        address = webView.url?.absoluteString ?? ""
        bindCurrentPage()
        guard !preparing, !pageHTTPError, let profile else { return }
        guard let allowed = profile.validPortalURL else {
            message = "请确认下方页面是学校认证页，再使用当前地址保存配置。"; return
        }
        if authenticationDeadline != nil { observeAuthentication(); return }
        // Also recognize a successful manual login after automatic filling stopped.
        if let current = webView.url, PortalScript.origin(current) == PortalScript.origin(allowed),
           current.path == "/eportal/success.jsp",
           URLComponents(url: current, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "userIndex" && !($0.value ?? "").isEmpty }) == true {
            let expected = generation
            fillWiFi.readConnection(profile: profile) { [weak self] connected in
                guard let self, expected == self.generation, connected else { return }
                self.confirmAuthentication()
            }
            return
        }
        if !submitted { startFilling() }
    }

    func confirmInternetAccess() {
        if railwayGateway != nil && !authenticationConfirmed && !filled && authenticationDeadline == nil { return }
        clearProblem()
        internetConfirmed = true; requiresInteraction = false
        authenticationDeadline = nil; submitted = true; filled = true; continueAfterNavigation = false; password = ""
        message = "已经连接成功"
    }
    func reportInternetUnavailable() {
        internetConfirmed = false
        if !requiresInteraction && !isAuthenticating { message = "未连接网络" }
    }
    @MainActor func observedLogout() async -> Bool {
        guard profile?.automatic == true, profile?.autoSubmit == true,
              webView.url?.path.lowercased() == "/a79.htm" else { return false }
        let expected = generation
        let script = #"(() => {const el=document.querySelector('#message');return !!el?.getClientRects().length && /^(?:注销成功[!！。]?|logoutsuccessful[!.]?|logoutsuccess[!.]?)$/i.test(el.innerText.replace(/\s+/g,''))})()"#
        guard let logout=try? await webView.evaluateJavaScript(script) as? Bool, logout, expected==generation else { return false }
        internetConfirmed=false; authenticationConfirmed=false; filled=true; continueAfterNavigation=false
        password=""; requiresInteraction=false; authenticationDeadline=nil; closeStatusWindows()
        return true
    }
    private func confirmAuthentication() {
        guard !authenticationConfirmed else { return }
        clearProblem()
        authenticationConfirmed = true; authenticationDeadline = nil
        trace("认证结果：学校页面确认成功")
        submitted = true; filled = true; continueAfterNavigation = false; password = ""; requiresInteraction = false
        if !internetConfirmed { message = "学校已确认登录成功，正在检查实际联网状态。" }
        onAuthentication?()
    }
    private func observeAuthentication() {
        guard authenticationDeadline != nil, observingGeneration != generation else { return }
        observingGeneration = generation
        lastAuthenticationStatus = nil
        trace("开始等待学校认证结果")
        pollAuthentication(expected: generation)
    }
    private func pollAuthentication(expected: Int) {
        guard expected == generation, let profile, let deadline = authenticationDeadline else { return }
        fillWiFi.readConnection(profile: profile) { [weak self] connected in
            guard let self, expected == self.generation else { return }
            guard connected else { self.stop(); self.message = "校园网已断开，停止登录校验。"; return }
            let next: (String?) -> Void = { [weak self] status in
                guard let self, expected == self.generation, self.authenticationDeadline != nil else { return }
                let outcome = DiagnosticInfo.portalCode(status)
                if outcome != self.lastAuthenticationStatus {
                    self.lastAuthenticationStatus = outcome
                    self.trace("学校响应状态 result=\(outcome)")
                }
                if status == "authenticated" { self.confirmAuthentication(); return }
                if PortalProblem.isAuthenticationRejected(status) {
                    self.authenticationDeadline = nil; self.requiresInteraction = true
                    self.reportFailure("authentication-rejected", PortalProblem.authenticationMessage(status)); return
                }
                if status == "authentication-request-failed" {
                    self.temporaryFailure("学校认证请求未完成，稍后重新检查。"); return
                }
                if status == "submission-unconfirmed" {
                    self.requiresInteraction = true
                    self.reportFailure("submission-unconfirmed", "学校认证请求未完成，请查看页面提示后重新认证。"); return
                }
                if Date() >= deadline {
                    self.trace("认证校验超时 limitMs=30000")
                    self.temporaryFailure("30 秒内未确认学校认证结果，正在复查联网状态。")
                    self.onSubmission?(); return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.pollAuthentication(expected: expected) }
            }
            guard let current = self.webView.url, let allowed = profile.validPortalURL,
                  PortalScript.origin(current) == PortalScript.origin(allowed),
                  let script = try? PortalScript.build(profile: profile, password: "", statusOnly: true) else { next(nil); return }
            self.webView.evaluateJavaScript(script) { result, _ in next(result as? String) }
        }
    }

    private func attemptFill(generation expected: Int, attempt: Int, formWaits: Int = 0) {
        guard expected == generation, !submitted, !filled, let profile else { return }
        fillWiFi.readConnection(profile: profile) { [weak self] connected in
            guard let self, expected == self.generation, !self.submitted, !self.filled else { return }
            guard connected else { self.message = "校园网已断开，暂停填写。"; return }
            self.evaluateFill(profile: profile, expected: expected, attempt: attempt, formWaits: formWaits)
        }
    }
    private func recoverFill(expected: Int, code: String, message: String, verifyUnsubmitted: Bool = false) {
        guard expected == generation else { return }
        guard clearingBrowsingData == nil else { return }
        guard !submitted, !filled, let entryURL, let profile,
              !profile.username.isEmpty, !password.isEmpty else {
            reportFailure(code, message)
            return
        }

        // Even when the script throws, keep a login the school may already be processing.
        let probe = verifyUnsubmitted && profile.autoSubmit ? try? PortalScript.inContext(
            "!window.__campusSubmitted && !window.__campusSubmitAttempt?.clicks && !window.__campusSubmitAttempt?.handlerStarted",
            profile: profile) : nil
        clearingBrowsingData = Task { @MainActor [weak self] in
            guard let self else { return }
            if verifyUnsubmitted && profile.autoSubmit {
                let unsubmitted: Bool?
                if let probe { unsubmitted = (try? await self.webView.evaluateJavaScript(probe)) as? Bool }
                else { unsubmitted = nil }
                guard unsubmitted == true else {
                    self.clearingBrowsingData = nil
                    if expected == self.generation && !self.submitted { self.reportFailure(code, message) }
                    return
                }
            }
            guard expected == self.generation && !self.submitted else { self.clearingBrowsingData = nil; return }
            self.fillRecoveryCount += 1
            self.webView.stopLoading()
            let started = ProcessInfo.processInfo.systemUptime
            self.trace("恢复开始：清理缓存和 Cookie reason=\(code) retry=\(self.fillRecoveryCount)")
            self.loading = true
            self.message = "自动填写未完成，正在清理缓存和 Cookie，准备第 \(self.fillRecoveryCount) 次重试…"
            await self.webView.configuration.websiteDataStore.removeData(
                ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeCookies],
                modifiedSince: .distantPast)
            self.trace("浏览器数据清理完成 elapsedMs=\(DiagnosticInfo.elapsed(started))")
            guard expected == self.generation && !self.submitted else { self.clearingBrowsingData = nil; return }
            let connected = await withCheckedContinuation { continuation in
                self.fillWiFi.readConnection(profile: profile) { continuation.resume(returning: $0) }
            }
            self.clearingBrowsingData = nil
            guard expected == self.generation && !self.submitted else { return }
            guard connected else { self.stop(); self.message = "校园网已断开，暂停填写。"; return }
            self.nextFillTime = ProcessInfo.processInfo.systemUptime + AutoPolicy.checkInterval
            self.trace("恢复重试：重新打开入口 retry=\(self.fillRecoveryCount)")
            self.webView.load(URLRequest(url: entryURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
        }
    }
    private func evaluateFill(profile: CampusProfile, expected: Int, attempt: Int, formWaits: Int) {
        guard profile.validPortalURL != nil, let current = webView.url,
              let active = try? PortalScript.atCurrentPage(profile: profile, url: current) else {
            message = "正在等待认证跳转完成…"
            return
        }
        self.profile = active
        // The entry address is only a starting point. Inspect the current landing
        // document without credentials, then bind filling to that exact origin.
        guard let probe = try? PortalScript.loginFormProbe(profile: active, normalAccount:railwayGateway != nil),
              let status = try? PortalScript.build(profile: active, password: "", statusOnly:true),
              let notice = try? PortalScript.resource("PortalRailwayNotice") else { return }
        let inspect = "(() => { const status = (" + status + "); if (status === 'authenticated' || String(status).startsWith('authentication-rejected')) return status; const notice = (" + notice.trimmingCharacters(in:.whitespacesAndNewlines) + "); return notice || (" + probe + "); })()"
        let origin = PortalScript.origin(current)!
        let json = (try? JSONSerialization.data(withJSONObject: origin, options: [.fragmentsAllowed])) ?? Data()
        let bootstrap = bootstrapSource.replacingOccurrences(of: "/*CAMPUS_ORIGIN*/", with: String(decoding: json, as: UTF8.self))
        webView.evaluateJavaScript(bootstrap.isEmpty ? "void 0" : bootstrap) { [weak self] _, _ in
            guard let self, expected == self.generation, !self.filled, !self.submitted else { return }
            self.webView.evaluateJavaScript(inspect) { [weak self] value, error in
                guard let self, expected == self.generation, !self.filled, !self.submitted else { return }
                if let result = value as? String {
                    if result == "authenticated" { self.confirmAuthentication(); return }
                    if PortalProblem.isAuthenticationRejected(result) { self.reportFailure("authentication-rejected",PortalProblem.authenticationMessage(result)); return }
                    if result == "waiting" || result == "opening" {
                        self.railwayGateway = self.railwayGateway ?? URL(string:origin + "/")
                    }
                }
                guard value as? Bool == true else {
                    if formWaits == 0 {
                        self.trace(error.map { "登录表单探测异常 \(DiagnosticInfo.error($0))" } ?? "页面已出现，正在等待可填写的登录表单")
                    }
                    if Date() >= self.formDeadline {
                        self.recoverFill(expected: expected, code: "waiting-ready", message: "90 秒内未找到认证登录表单，请检查认证地址或学校页面提示。")
                        return
                    }
                    self.message = "正在等待跳转后的认证登录表单…"
                    let delay = formWaits < PortalFillRetry.maxAttempts ? PortalFillRetry.delay : 0.5
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        self?.attemptFill(generation: expected, attempt: attempt, formWaits: min(formWaits + 1, PortalFillRetry.maxAttempts))
                    }
                    return
                }
                self.executeFill(profile: active, expected: expected, attempt: attempt)
            }
        }
    }
    private func executeFill(profile: CampusProfile, expected: Int, attempt: Int) {
        guard !profile.username.isEmpty, !password.isEmpty else {
            reportFailure("missing-credentials", "请在校园网设置中保存学号 / 账号和密码。"); return
        }
        do {
            let script = try PortalScript.build(profile: profile, password: password, normalAccount:railwayGateway != nil)
            webView.evaluateJavaScript(script) { [weak self] result, error in
                guard let self, expected == self.generation else { return }
                let status = result as? String
                let outcome = error == nil ? DiagnosticInfo.portalCode(status) : "script-error"
                if outcome != self.lastFillStatus || attempt == PortalFillRetry.maxAttempts {
                    self.lastFillStatus = outcome
                    self.trace("自动填写结果 status=\(outcome) attempt=\(attempt + 1)\(error.map { " \(DiagnosticInfo.error($0))" } ?? "")")
                }
                if PortalFillRetry.shouldRetry(result: status, scriptFailed: error != nil, attempt: attempt) {
                    self.message = status == "missing-service" ? "正在核对填写的运营商 / 服务选项，等待网页加载完成…" : status == "waiting-agreement" ? "正在等待网页确认必选框和协议项…" : status == "waiting-submit" ? "账号密码已填写，正在等待学校页面处理登录…" : "正在等待认证页面就绪…"
                    DispatchQueue.main.asyncAfter(deadline: .now() + PortalFillRetry.delay) { [weak self] in
                        self?.attemptFill(generation: expected, attempt: attempt + 1)
                    }
                    return
                }
                if error != nil {
                    self.recoverFill(expected: expected, code: "script-failed",
                                     message: "页面脚本暂未就绪，请点击立即认证重试，或在页面手动登录。", verifyUnsubmitted: true)
                    return
                }
                switch status {
                case "authenticated": self.confirmAuthentication()
                case let rejected where PortalProblem.isAuthenticationRejected(rejected):
                    self.requiresInteraction = true; self.filled = true; self.password = ""
                    self.reportFailure("authentication-rejected", PortalProblem.authenticationMessage(status))
                case "submitted", "already-submitted":
                    self.submitted = true; self.requiresInteraction = true
                    self.authenticationDeadline = Date().addingTimeInterval(30)
                    self.message = "已触发登录，正在核验学校返回结果和已登录页面…"
                    self.onSubmission?(); self.observeAuthentication(); self.watchForCaptcha(expected:expected)
                case "filled": self.requiresInteraction = true; self.filled = true; self.message = "账号密码已填写，请在页面点击登录。"; self.watchForCaptcha(expected:expected)
                case "missing-submit": self.requiresInteraction = true; self.filled = true; self.password = ""; self.reportFailure("missing-submit", "账号密码已填写，未识别登录按钮，请在网页中手动点击登录。")
                case "missing-service":
                    self.requiresInteraction = true; self.filled = true; self.password = ""
                    guard let diagnostic = try? PortalScript.serviceFailure(profile: profile) else {
                        self.reportFailure("missing-service", "服务选项未匹配，请按弹窗向导处理。"); return
                    }
                    self.webView.evaluateJavaScript(diagnostic) { [weak self] value, _ in
                        guard let self, expected == self.generation else { return }
                        self.reportFailure(PortalProblem.serviceCode(value as? String), "填写的运营商 / 服务选项未能在认证页匹配，已暂停自动登录，请按弹窗向导处理。")
                    }
                case "service-required": self.requiresInteraction = true; self.filled = true; self.password = ""; self.reportFailure("service-required", "认证页尚未选择运营商或服务。请在设置的“运营商 / 服务选项”中填写网页上的完整名称（如中国移动），保存后重新认证；也可在网页中手动选择并登录。")
                case "waiting-agreement", "agreement-required": self.requiresInteraction = true; self.filled = true; self.password = ""; self.reportFailure("agreement-required", "网页必选框或协议项无法自动确认，请在页面手动勾选后登录。")
                case "captcha-required":
                    self.requiresInteraction=true; self.filled=true; self.message="请核对并输入学校验证码。"
                    Task { @MainActor in await self.showCaptcha() }
                case "manual-required": self.requiresInteraction = true; self.filled = true; self.password = ""; self.message = "请在学校网页中手动输入验证码（支持英文字母和数字），核对后点击登录；如需运营商信息也请补充。"
                case "authentication-request-failed": self.temporaryFailure("学校认证请求暂未完成，正在复查联网状态。")
                case "waiting-submit", "submission-unconfirmed":
                    self.requiresInteraction = true; self.filled = true; self.password = ""
                    self.reportFailure("submission-unconfirmed", "学校页面尚未确认提交，请查看页面提示；可点击立即认证重试或手动登录。")
                case "waiting-ready":
                    self.recoverFill(expected: expected, code: "waiting-ready", message: "学校认证参数尚未就绪，请检查页面后重试。")
                case "missing-fields":
                    self.recoverFill(expected: expected, code: "missing-fields", message: "未识别登录表单，请在网页中手动登录。")
                case "invalid-selector": self.requiresInteraction = true; self.reportFailure("missing-fields", "认证页面暂时无法识别，请在网页中手动登录。")
                case "wrong-origin": self.requiresInteraction = true; self.reportFailure("waiting-ready", "认证页面仍在跳转，请等待页面加载后重新认证。")
                default: self.requiresInteraction = true; self.reportFailure("missing-fields", "未识别登录表单，请在网页中手动登录。")
                }
            }
        } catch {
            trace("认证脚本构建失败 \(DiagnosticInfo.error(error))")
            recoverFill(expected: expected, code: "script-failed", message: "认证页面暂时无法识别，请手动登录或查看处理建议。")
        }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        guard clearingBrowsingData == nil, !internetConfirmed, profile != nil else { return }
        if let error = error as? URLError, [.timedOut,.networkConnectionLost,.cannotConnectToHost,.notConnectedToInternet,.cannotFindHost,.dnsLookupFailed].contains(error.code) {
            temporaryFailure("认证页暂时无法连接，正在复查校园网。"); return
        }
        trace("导航连接失败 elapsedMs=\(DiagnosticInfo.elapsed(navigationStartedAt)) \(DiagnosticInfo.error(error))")
        reportFailure("load-failed", "认证页打不开，请检查校园网络和认证地址。")
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        guard clearingBrowsingData == nil, (error as NSError).code != NSURLErrorCancelled, profile != nil else { return }
        trace("导航内容加载失败 elapsedMs=\(DiagnosticInfo.elapsed(navigationStartedAt)) \(DiagnosticInfo.error(error))")
        reportFailure("load-failed", "页面加载失败，请检查校园网络和认证地址。")
    }
}

struct PortalWebView: NSViewRepresentable {
    let controller: PortalController
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

import Vision

extension PortalController {
    @MainActor private func stillConnected(_ profile: CampusProfile) async -> Bool {
        await withCheckedContinuation { continuation in
            fillWiFi.readConnection(profile:profile) { continuation.resume(returning:$0) }
        }
    }

    private func captchaProbe(for profile:CampusProfile, origin:String) throws -> String {
        let cfg:[String:Any]=["origin":origin,"userSelector":"","passwordSelector":"","submitSelector":"","submit":profile.autoSubmit]
        return try PortalScript.resource("PortalCaptchaProbe").replacingOccurrences(of:"/*CAPTCHA*/",with:PortalScript.resource("PortalCaptcha"))
            .replacingOccurrences(of:"/*CONFIG*/",with:PortalScript.json(cfg)).trimmingCharacters(in:.whitespacesAndNewlines)
    }

    private func watchForCaptcha(expected:Int) {
        guard watchingCaptcha != expected, let profile, let origin=profile.validPortalURL.flatMap(PortalScript.origin),
              let probe=try? PortalScript.inContext(captchaProbe(for:profile,origin:origin),profile:profile) else { return }
        watchingCaptcha=expected
        Task { @MainActor [weak self] in
            defer { if self?.watchingCaptcha == expected { self?.watchingCaptcha=nil } }
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds:1_000_000_000)
                guard let self, self.generation==expected, !self.internetConfirmed, !self.authenticationConfirmed else { return }
                if !self.captchaDialogOpen, (try? await self.webView.evaluateJavaScript(probe) as? String) == "captcha-required",
                   self.generation==expected {
                    await self.showCaptcha(); return
                }
            }
        }
    }
    @MainActor func showCaptcha() async {
        guard !captchaDialogOpen, let profile, let url=webView.url, let origin=PortalScript.origin(url),
              origin == profile.validPortalURL.flatMap(PortalScript.origin) else { return }
        let expected=generation
        captchaDialogOpen=true
        defer { captchaDialogOpen=false }
        do {
            guard await stillConnected(profile), expected==generation else { return }
            let probe=try captchaProbe(for:profile,origin:origin)
            let read=try PortalScript.inContext("(() => { const r = ("+probe.trimmingCharacters(in:.whitespacesAndNewlines)+"); return r === 'captcha-required' ? window.__campusCaptcha.read() : null; })()",profile:profile)
            guard let challenge=try await webView.evaluateJavaScript(read) as? [String:Any],
                  let pixels=challenge["image"] as? String,pixels.count <= 1_500_000, pixels.hasPrefix("data:image/"),
                  let data=Data(base64Encoded:String(pixels.split(separator:",",maxSplits:1).last ?? "")),
                  let image=NSImage(data:data), let ticket=challenge["ticket"] as? String,expected==generation else {
                if expected==generation { message="当前没有可读取的验证码图片，请在学校网页中手动输入。" }; return
            }
            authenticationDeadline=nil
            requiresInteraction=true; filled=true
            let input=NSTextField(frame:NSRect(x:0,y:0,width:255,height:26))
            let preview=NSImageView(frame:NSRect(x:0,y:37,width:255,height:62))
            preview.image=image; preview.imageScaling = .scaleProportionallyUpOrDown
            if modelEnabled {
                let candidate = await Task.detached(priority:.userInitiated) { () -> String? in
                    let request=VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate; request.usesLanguageCorrection=false
                    guard (try? VNImageRequestHandler(data:data).perform([request])) != nil,
                          let text=request.results?.first?.topCandidates(1).first?.string,
                          text.range(of:"^[0-9]{1,12}$",options:.regularExpression) != nil else { return nil }
                    return text
                }.value
                if modelEnabled, let candidate, (challenge["length"] as? Int ?? 0) == 0 || candidate.count == challenge["length"] as? Int { input.stringValue=candidate }
            }
            guard expected==generation else { return }
            let alert=NSAlert()
            alert.messageText="输入学校验证码"
            alert.informativeText="请核对图片后确认。"
            alert.addButton(withTitle:profile.autoSubmit ? "确认并登录":"填入验证码"); alert.addButton(withTitle:"取消")
            let box=NSView(frame:NSRect(x:0,y:0,width:255,height:103))
            box.addSubview(preview); box.addSubview(input); alert.accessoryView=box; alert.window.initialFirstResponder=input
            guard alert.runModal() == .alertFirstButtonReturn, expected==generation, await stillConnected(profile), expected==generation else { return }
            let expression=try "window.__campusCaptcha?.commit("+PortalScript.json(ticket)+","+PortalScript.json(input.stringValue)+")"
            let commit=try PortalScript.inContext(expression,profile:profile)
            let result=try await webView.evaluateJavaScript(commit) as? String
            guard expected==generation else { return }
            if result=="submitted" {
                submitted=true; filled=true; requiresInteraction=true; authenticationDeadline=Date().addingTimeInterval(30)
                message="已提交验证码，等待学校认证结果。"; onSubmission?(); observeAuthentication()
            } else { message=result=="filled" ? "验证码已填写，请在网页中登录。" : "请核对验证码，若图片已更新请重新输入。" }
        } catch { if expected==generation { message="验证码图片暂时无法读取，请在网页中输入。" } }
    }

    @MainActor func exportPage() async {
        guard !exporting, canExportPage else { return }
        let expected=generation
        let panel=NSSavePanel()
        panel.allowedContentTypes=[.zip]
        panel.nameFieldStringValue="认证页前端-"+Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds:false)).replacingOccurrences(of:":",with:"-")+".zip"
        guard panel.runModal() == .OK,let target=panel.url,expected==generation else { return }
        exporting=true; defer { exporting=false }
        do {
            let script=try PortalScript.resource("PortalExport")
            // WKWebView returns structured DOM/CSS snapshots. Only save stripped addresses.
            guard let result=try await webView.evaluateJavaScript(script) as? [String:Any],
                  var pages=result["pages"] as? [[String:Any]],!pages.isEmpty,expected==generation else {
                throw AppError.message("认证页面已变化，请重新导出。")
            }
            let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let content=temp.appendingPathComponent("认证页前端")
            try FileManager.default.createDirectory(at:content,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:temp) }
            var hidden=[profile?.username ?? "",password]
            if let ssid=profile?.ssid, let secret=try? LocalStore.read(ssid,"portal") { hidden.append(secret) }
            func redact(_ text:String)->String {
                hidden.filter { !$0.isEmpty }.reduce(text) { $0.replacingOccurrences(of:$1,with:"[已省略]") }
            }
            var assets=[[String:String]]()
            var notes=result["notes"] as? [String] ?? []
            do {
                let archive: Data = try await withCheckedThrowingContinuation { continuation in
                    webView.createWebArchiveData { continuation.resume(with:$0) }
                }
                guard expected == generation else { throw AppError.message("认证页面已变化。") }
                assets = try PortalArchive.assets(from:archive,pages:pages,into:content,redact:redact)
            } catch { notes.append("WebKit 未提供全部已加载资源。") }
            guard expected==generation else { throw AppError.message("认证页面已变化，请重新导出。") }
            for index in pages.indices {
                let html=pages[index].removeValue(forKey:"html") as? String ?? ""
                pages[index].removeValue(forKey:"documentAddress")
                pages[index].removeValue(forKey:"references")
                let file=index==0 ? "index.html":"frame-\(index).html"
                func clean(_ value:Any) -> Any {
                    if let text=value as? String { return redact(text) }
                    if let list=value as? [Any] { return list.map(clean) }
                    if let object=value as? [String:Any] { return object.mapValues(clean) }
                    return value
                }
                pages[index]=pages[index].mapValues(clean)
                pages[index]["file"]=file
                try redact(html).write(to:content.appendingPathComponent(file),atomically:true,encoding:.utf8)
            }
            let manifest=try PortalScript.json(["pages":pages,"assets":assets,"notes":notes.map(redact)])
            try manifest.write(to:content.appendingPathComponent("页面信息.json"),atomically:true,encoding:.utf8)
            let zip=temp.appendingPathComponent("export.zip")
            let process=Process(); process.executableURL=URL(fileURLWithPath:"/usr/bin/ditto")
            process.arguments=["-c","-k","--keepParent",content.path,zip.path]
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus==0 else { throw AppError.message("压缩认证页面失败。") }
            try Data(contentsOf:zip).write(to:target,options:.atomic)
            message="已导出认证页面。"
        } catch { message="导出认证页面失败："+error.localizedDescription }
    }
}

enum PortalArchive {
    // Extract static assets only. The archive containers also carry response headers and live HTML.
    static func assets(from data: Data, pages: [[String:Any]], into folder: URL,
                       redact: (String) -> String) throws -> [[String:String]] {
        let references = Set(pages.flatMap { page in
            (page["references"] as? [[String]] ?? []).compactMap { $0.first }
        })
        guard !references.isEmpty,
              let root = try PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any] else { return [] }
        let fm=FileManager.default
        let types=["text/css":"css","text/javascript":"js","application/javascript":"js","application/x-javascript":"js",
                   "image/png":"png","image/jpeg":"jpg","image/gif":"gif","image/webp":"webp","image/svg+xml":"svg",
                   "font/woff2":"woff2","font/woff":"woff","font/ttf":"ttf","application/wasm":"wasm"]
        var queue=[root], saved=Set<String>(), assets=[[String:String]](), total=0
        while let frame=queue.popLast() {
            queue.append(contentsOf:frame["WebSubframeArchives"] as? [[String:Any]] ?? [])
            for resource in frame["WebSubresources"] as? [[String:Any]] ?? [] {
                guard let address=resource["WebResourceURL"] as? String, references.contains(address),!saved.contains(address),
                      let url=URL(string:address),let origin=PortalScript.origin(url),
                      let mime=resource["WebResourceMIMEType"] as? String,let ext=types[mime.lowercased()],
                      var body=resource["WebResourceData"] as? Data, body.count<=8*1024*1024,
                      total+body.count<=64*1024*1024,assets.count<2048 else { continue }
                if ["js","css","svg"].contains(ext) {
                    guard let source=String(data:body,encoding:.utf8) else { continue }
                    body=Data(redact(source).utf8)
                }
                saved.insert(address); total+=body.count
                let file="assets/"+String(assets.count+1)+"."+ext
                try fm.createDirectory(at:folder.appendingPathComponent("assets"),withIntermediateDirectories:true)
                try body.write(to:folder.appendingPathComponent(file))
                assets.append(["url":redact(origin+url.path),"file":file,"type":mime])
            }
        }
        return assets
    }
}
