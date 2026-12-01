import AppKit
import Combine
import SwiftUI
import CoreLocation
import ServiceManagement
import CoreServices
import UniformTypeIdentifiers
import SystemConfiguration

enum Page: String, CaseIterable {
    case dashboard = "网络概览", settings = "校园网设置", portal = "上网认证"
    static func atSidebarPosition(_ y: CGFloat) -> Page? {
        guard y.isFinite, y >= 0, y < 149 else { return nil }
        let index = Int(y / 52)
        guard y - CGFloat(index) * 52 < 45 else { return nil }
        return allCases[index]
    }
    var icon: String {
        switch self { case .dashboard: return "wifi"; case .settings: return "slider.horizontal.3"; case .portal: return "globe" }
    }
}

@MainActor final class AppModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var draft: CampusProfile
    @Published var wifiPassword = ""
    @Published var portalPassword = ""
    @Published var page = Page.dashboard
    @Published var showingFeedback = false
    @Published var portalProblem: PortalProblem?
    @Published var guidedSetting: String?
    @Published var currentSSID: String?
    @Published var wiredConnected = false
    @Published var wiredLink = false
    @Published var ethernetInterfaces: [WiredInterface] = []
    @Published var broadbandServices: [String] = []
    @Published var networks: [VisibleNetwork] = []
    @Published var scanning = false
    @Published var joining = false
    @Published var powered = true
    @Published var authorized = false
    @Published var permissionText = "读取 Wi-Fi 名称需要定位权限"
    @Published var status = "准备就绪"
    @Published var internet: Bool?
    @Published var authenticated = false
    @Published var lastScan: Date?
    @Published var automatic = false
    @Published var navigationForward = true
    @Published var launchAtLogin = false
    @Published var startupNeedsApproval = false
    @Published var startupMessage = "登录 Mac 后自动运行，开关立即生效。"
    let portal = PortalController()
    private let wifi = WiFiService()
    private let wiredAuthentication = WiredAuthentication()
    private var connectionDrafts: ConnectionDrafts
    private let location = CLLocationManager()
    private var saved: CampusProfile
    private var policy = AutoPolicy()
    private var timer: Timer?
    private var connectionGeneration = 0
    private var recovery = PortalRecovery()
    private var lastInternetCheck = Date.distantPast
    private var checkingInternet = false
    private var readingBackgroundConnection = false
    private var diagnostics: [String] = []
    private var lastDiagnostic = ""
    private var portalDiagnostics: AnyCancellable?
    private let logTime = ISO8601DateFormatter()
    private let logSession = UUID()
    private let logStarted = Date()
    private let logUptime = ProcessInfo.processInfo.systemUptime
    private var logSequence = 0
    private static let logAddress = try! NSRegularExpression(pattern: #"https?://[^\s<>"'，。；（）]+"#, options: [.caseInsensitive])

    init(preview: Bool = false) {
        let configuration = preview ? LocalConfiguration(profile: CampusProfile.empty(wired: false)) :
            ((try? LocalStore.load()) ?? LocalConfiguration(profile: CampusProfile.empty(wired: false)))
        let loaded = configuration.profile
        connectionDrafts = ConnectionDrafts(configuration: configuration)
        saved = loaded; draft = connectionDrafts.settings(wired: loaded.isWired).profile; automatic = loaded.automatic
        super.init()
        logTime.timeZone = .current
        logTime.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        portalDiagnostics = portal.$message.dropFirst().sink { [weak self] in self?.appendDiagnostic($0) }
        portal.onDiagnostic = { [weak self] in self?.trace("网页认证", $0) }
        portal.onProblem = { [weak self] problem in
            self?.portalProblem = problem
            if problem != nil {
                self?.selectPage(.portal)
                DispatchQueue.main.async { [weak self] in
                    guard self?.portalProblem != nil else { return }
                    NSApplication.shared.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            }
        }
        if preview { return }
        trace("配置", "载入 mode=\(loaded.isWired ? "wired" : "wifi") auth=\(loaded.wiredAuth.rawValue) automatic=\(automatic) webPortal=\(loaded.usesWebPortal) autoSubmit=\(loaded.autoSubmit)")
        refreshWiredOptions()
        refreshStartup()
        WiredNetwork.shared.onChange = { [weak self] in
            guard let self, self.saved.isWired, self.automatic else { return }
            self.backgroundTick()
        }
        location.delegate = self
        authorized = isAuthorized
        updatePermission()
        do {
            wifiPassword = try LocalStore.read(loaded.ssid, "wifi")
            portalPassword = try LocalStore.read(loaded.ssid, "portal")
        } catch { record(error.localizedDescription, failure: error) }
        portal.onSubmission = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard self?.automatic == true else { return }; self?.verifyInternet(openIfOffline: true)
            }
        }
        portal.onAuthentication = { [weak self] in
            self?.authenticated = true
            self?.record("学校认证页已确认登录成功。")
            if self?.automatic == true { self?.verifyInternet(openIfOffline: true) }
        }
        updatePollingSchedule()
        NotificationCenter.default.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.automatic else { return }
                self.connectionGeneration += 1; self.policy.reset(); self.recovery.reset(); self.stopAuthentication(); self.internet = nil; self.backgroundTick()
            }
        }
        record(loaded.ssid.isEmpty && !loaded.isWired ? "请先填写校园网络配置。" : "已载入 \(loaded.isWired ? "有线网络" : loaded.ssid) 配置。")
        DispatchQueue.main.async { [weak self] in self?.backgroundTick() }
    }

    var isAuthorized: Bool {
        location.authorizationStatus == .authorizedAlways
    }
    var wiredMode: Bool { saved.isWired }
    var campusConnected: Bool { saved.matchesNetwork(currentSSID: currentSSID, wiredAvailable: wiredConnected) }
    var target: String { saved.isWired ? saved.connectionLabel : saved.ssid.isEmpty ? "尚未设置" : saved.ssid }
    var usesSystemAuthentication: Bool { saved.usesSystemAuthentication }
    var webPortalEnabled: Bool { saved.usesWebPortal }
    var connectionLabel: String { saved.connectionLabel }
    var systemAuthenticationHelp: String {
        switch saved.wiredAuth {
        case .pppoe: return "使用 macOS 已保存的 PPPoE 服务拨号，账号密码和网卡由该系统服务管理。"
        case .dot1x: return "使用 macOS 网络设置中的 802.1X 描述文件；请启用系统自动连接，需要时在系统设置中点按「连接」。"
        case .client: return "打开已选择的学校 macOS 客户端，账号、验证码和学校专有认证在该客户端中完成。"
        case .web: return "插好网线并获取地址后，使用学校网页完成认证。"
        }
    }
    var changed: Bool { draft != saved }
    var connectionTitle: String {
        if !saved.isWired && saved.ssid.isEmpty { return "请先设置校园 Wi-Fi 名称" }
        if joining { return "正在连接校园网" }
        if saved.isWired {
            guard wiredLink else { return "有线网络未连接，请插好网线或检查所选接口" }
            if !wiredConnected { return saved.usesSystemAuthentication ? "\(saved.connectionLabel) · 等待系统认证" : "有线链路已接入 · 等待获取网络地址" }
            return internet == true ? "有线校园网已连接 · 可上网" : internet == false ? "有线网络已连接 · 未联网" : "有线网络已连接 · 正在确认上网状态"
        }
        if !authorized { return "等待 Wi-Fi 访问授权" }
        if !powered { return "Wi-Fi 已关闭" }
        if campusConnected { return internet == true ? "校园网已连接 · 可上网" : internet == false ? "Wi-Fi 已连接 · 未联网" : "Wi-Fi 已连接 · 正在确认上网状态" }
        return currentSSID == nil ? "当前未连接 Wi-Fi" : "已连接 \(currentSSID!)"
    }

    func record(_ text: String, failure: Error? = nil, operation: String = #function) {
        status = text
        if let failure { trace("应用异常", "operation=\(operation) \(DiagnosticInfo.error(failure))") }
        else { appendDiagnostic(text) }
    }
    private func appendDiagnostic(_ message: String) {
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        var text = Self.logAddress.stringByReplacingMatches(in: message, range: range, withTemplate: "[网址已隐藏]")
        for value in [saved.username, draft.username, wifiPassword, portalPassword, saved.ssid, draft.ssid,
                      currentSSID ?? "", saved.ethernetName, saved.broadbandName, saved.serviceOption, NSHomeDirectory()]
            .filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            text = text.replacingOccurrences(of: value, with: "[已隐藏]", options: [.caseInsensitive, .literal])
        }
        text = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text != lastDiagnostic else { return }
        lastDiagnostic = text
        trace("状态", text)
    }
    private func trace(_ area: String, _ detail: String) {
        logSequence += 1
        if diagnostics.count == 8000 { diagnostics.removeFirst(256) }
        diagnostics.append("[\(logTime.string(from: Date()))] #\(logSequence) +\(DiagnosticInfo.elapsed(logUptime))ms [\(area)] \(detail)")
    }
    func exportLog() {
        let panel = NSSavePanel()
        panel.title = "导出诊断日志"
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "CampusConnect-log-\(logTime.string(from: Date()).replacingOccurrences(of: ":", with: "")).txt"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try writeDiagnosticLog(to: destination)
            record("日志已导出。")
        } catch {
            record("无法导出日志：\(error.localizedDescription)", failure: error)
        }
    }
    private func writeDiagnosticLog(to destination: URL) throws {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let header = """
        CampusConnect \(version) · macOS
        系统 \(ProcessInfo.processInfo.operatingSystemVersionString)
        会话 \(logSession.uuidString)
        会话开始 \(logTime.string(from: logStarted))
        导出时间 \(logTime.string(from: Date()))
        事件总数 \(logSequence) · 保留 \(diagnostics.count) · 已轮替 \(logSequence - diagnostics.count)


        """
        try (header + diagnostics.joined(separator: "\n") + "\n").write(to: destination, atomically: true, encoding: .utf8)
    }
    func requestPermission() {
        if location.authorizationStatus == .notDetermined { location.requestWhenInUseAuthorization() }
        else { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")!) }
    }
    private func updatePermission() {
        authorized = isAuthorized
        switch location.authorizationStatus {
        case .authorizedAlways: permissionText = "已获得 Wi-Fi 名称访问权限"
        case .denied, .restricted: permissionText = "请在系统设置中允许本应用使用定位服务"
        default: permissionText = "读取 Wi-Fi 名称需要定位权限"
        }
    }
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.updatePermission()
            if self.automatic && (self.saved.isWired || self.authorized) { self.backgroundTick() }
            else if !self.authorized && !self.saved.isWired { self.currentSSID = nil; self.networks = []; self.stopAuthentication() }
        }
    }

    private func updatePollingSchedule() {
        timer?.invalidate(); timer = nil
        guard automatic else { return }
        timer = Timer.scheduledTimer(withTimeInterval: AutoPolicy.checkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.backgroundTick() }
        }
    }
    private func backgroundTick() {
        guard automatic, !scanning, !joining, !checkingInternet, !readingBackgroundConnection else { return }
        if saved.isWired { refresh(scan: false); return }
        guard authorized, !saved.ssid.isEmpty else { return }
        readingBackgroundConnection = true
        let expected = connectionGeneration
        wifi.readCurrent { [weak self] current in
            guard let self else { return }
            self.readingBackgroundConnection = false
            guard self.automatic, expected == self.connectionGeneration else { return }
            let work = AutoPolicy.backgroundWork(enabled: self.automatic, wired: false, target: self.saved.ssid, current: current)
            if self.currentSSID != current {
                self.currentSSID = current; self.connectionGeneration += 1; self.recovery.reset(); self.internet = nil; self.stopAuthentication()
            }
            switch work {
            case .stopped: return
            case .otherNetwork:
                if !self.networks.isEmpty { self.networks = [] }
                if self.status != "当前连接其他网络，自动连接已暂停。" { self.record("当前连接其他网络，自动连接已暂停。") }
            case .findTarget: self.refresh(scan: false)
            case .checkInternet: self.verifyInternet(openIfOffline: true)
            }
        }
    }

    func refresh(scan: Bool = true) {
        guard !scanning, !joining else { return }
        if saved.isWired {
            refreshWiredConnection()
            if wiredConnected && automatic { verifyInternet(openIfOffline: true) }
            else if saved.usesSystemAuthentication && wiredLink && policy.shouldPrepareWired(enabled: automatic, needed: true, busy: joining, now: Date()) { prepareWired(manual: false) }
            return
        }
        guard authorized else { trace("无线", "跳过扫描：定位权限未授权 status=\(location.authorizationStatus.rawValue)"); record(permissionText); return }
        scanning = true
        let expected = connectionGeneration
        let started = ProcessInfo.processInfo.systemUptime
        trace("无线", "扫描开始 fullScan=\(scan)")
        wifi.scan(preferred: scan ? nil : saved.ssid) { [weak self] result in
            guard let self else { return }
            self.scanning = false
            guard expected == self.connectionGeneration else { return }
            switch result {
            case .failure(let error):
                self.trace("无线", "扫描失败 \(DiagnosticInfo.error(error)) elapsedMs=\(DiagnosticInfo.elapsed(started))")
                self.record("扫描失败：\(error.localizedDescription)", failure: error)
            case .success(let snapshot):
                self.trace("无线", "扫描完成 networks=\(snapshot.networks.count) hidden=\(snapshot.hiddenCount) powered=\(snapshot.powered) associated=\(snapshot.current != nil) elapsedMs=\(DiagnosticInfo.elapsed(started))")
                let before = self.currentSSID
                self.currentSSID = snapshot.current
                self.networks = snapshot.networks
                self.powered = snapshot.powered
                self.lastScan = Date()
                if before != snapshot.current {
                    self.connectionGeneration += 1; self.recovery.reset(); self.internet = nil; self.authenticated = false
                    self.stopAuthentication()
                    self.record(snapshot.current.map { "当前连接：\($0)" } ?? "Wi-Fi 连接已断开。")
                }
                if !snapshot.powered { self.record("请先在系统菜单中打开 Wi-Fi。"); return }
                if snapshot.hiddenCount > 0 && snapshot.networks.isEmpty { self.record("未能读取网络名称，请检查系统定位服务。") }
                if self.campusConnected {
                    if self.automatic { self.verifyInternet(openIfOffline: true) }
                } else if self.policy.shouldJoin(enabled: self.automatic, target: self.saved.ssid, current: snapshot.current,
                      visible: snapshot.networks.map(\.ssid), busy: self.joining, now: Date()) {
                    self.connect()
                } else if self.automatic {
                    self.record("正在等待 \(self.saved.ssid)，每 5 秒检查一次。")
                }
            }
        }
    }

    @discardableResult func save(enable: Bool) -> Bool {
        guard !joining else { return false }
        do {
            var profile = draft
            profile.ssid = profile.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.portalURL = profile.portalURL.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.serviceOption = profile.serviceOption.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.ethernetName = profile.ethernetName.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.broadbandName = profile.broadbandName.trimmingCharacters(in: .whitespacesAndNewlines)
            profile.automatic = enable
            try profile.validate()
            if !profile.isWired && profile.joinMode != .open && wifiPassword.isEmpty { throw AppError.message("请填写 Wi-Fi 密码。") }
            if profile.usesWebPortal && (profile.username.isEmpty || portalPassword.isEmpty) { throw AppError.message("请填写上网认证账号和密码。") }
            try LocalStore.save(profile: profile, secrets: Secrets(wifi: wifiPassword, portal: portalPassword))
            saved = profile; draft = profile; automatic = enable
            connectionDrafts.remember(profile: profile, secrets: Secrets(wifi: wifiPassword, portal: portalPassword))
            currentSSID = nil; wiredConnected = false; wiredLink = false; networks = []
            policy.reset(); recovery.reset(); connectionGeneration += 1; internet = nil; authenticated = false
            stopAuthentication()
            record(enable ? "设置已保存，自动连接已开启。" : "设置已保存。")
            updatePollingSchedule(); if automatic { backgroundTick() }
            return true
        } catch { record(error.localizedDescription, failure: error); return false }
    }

    func setAutomatic(_ enabled: Bool) {
        if enabled { _ = save(enable: true) }
        else {
            automatic = false; saved.automatic = false; draft.automatic = false
            updatePollingSchedule()
            connectionGeneration += 1; recovery.reset()
            stopAuthentication()
            do { try LocalStore.save(profile: saved); record("自动连接已暂停。") }
            catch { record("自动连接已暂停，但本地设置保存失败：\(error.localizedDescription)", failure: error) }
        }
    }

    func refreshWiredOptions() {
        ethernetInterfaces = WiredSystem.interfaces()
        broadbandServices = WiredSystem.pppoeServices().compactMap { SCNetworkServiceGetName($0) as String? }.sorted()
    }
    func setDraftWired(_ wired: Bool) {
        guard wired != draft.isWired else { return }
        connectionDrafts.remember(profile: draft, secrets: Secrets(wifi: wifiPassword, portal: portalPassword))
        let entry = connectionDrafts.settings(wired: wired)
        draft = entry.profile; draft.automatic = automatic
        wifiPassword = entry.secrets.wifi; portalPassword = entry.secrets.portal
    }
    func chooseAuthenticationClient() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.prompt = "选择客户端"
        if panel.runModal() == .OK, let url = panel.url { draft.authenticationClient = url.path }
    }
    private func refreshWiredConnection() {
        refreshWiredOptions()
        let linked = WiredSystem.selected(saved, from: ethernetInterfaces)?.linked == true
        let connected = WiredSystem.connected(saved)
        trace("有线", "物理链路 linked=\(linked) addressReady=\(connected) method=\(saved.wiredAuth.rawValue) ethernet=\(ethernetInterfaces.count)")
        currentSSID = nil; networks = []; lastScan = Date()
        if wiredConnected != connected || wiredLink != linked {
            wiredConnected = connected; wiredLink = linked; connectionGeneration += 1; recovery.reset()
            internet = nil; authenticated = false; stopAuthentication()
        }
        if !linked { record("有线网络未连接，请插好网线并检查所选以太网接口。") }
        else if !connected { record(saved.usesSystemAuthentication ? "有线链路已接入，等待系统认证和分配地址。" : "有线链路已接入，等待分配网络地址。") }
    }
    private func prepareWired(manual: Bool) {
        guard saved.usesSystemAuthentication, wiredLink, !joining else { return }
        joining = true; policy.begin(at: Date())
        let expected = connectionGeneration
        let started = ProcessInfo.processInfo.systemUptime
        trace("有线", "系统认证开始 method=\(saved.wiredAuth.rawValue) manual=\(manual)")
        record("正在准备 \(saved.connectionLabel)…")
        wiredAuthentication.prepare(saved, manual: manual) { [weak self] result in
            guard let self, expected == self.connectionGeneration else { return }
            self.joining = false
            switch result {
            case .success(let message):
                self.trace("有线", "系统认证命令结束 elapsedMs=\(DiagnosticInfo.elapsed(started))")
                self.record(message)
            case .failure(let error): self.record(error.localizedDescription, failure: error)
            }
            if WiredSystem.connected(self.saved) { self.verifyInternet(manual: manual) }
        }
    }
    func connect(manual: Bool = false) {
        guard !joining, !scanning else { return }
        if saved.isWired {
            refreshWiredConnection()
            if saved.usesSystemAuthentication {
                if wiredConnected && internet == true { verifyInternet(manual: manual) }
                else if wiredLink { prepareWired(manual: manual) }
            } else if wiredConnected {
                if manual && saved.usesWebPortal { openPortal() }
                verifyInternet(openIfOffline: automatic, manual: manual)
            }
            return
        }
        guard !saved.ssid.isEmpty else { record("请先保存校园 Wi-Fi 名称。"); return }
        guard authorized else { return }
        if manual { policy.reset() }
        if campusConnected { openPortal(); return }
        do {
            let secret = try LocalStore.read(saved.ssid, "wifi")
            joining = true
            policy.begin(at: Date())
            let started = ProcessInfo.processInfo.systemUptime
            trace("无线", "连接开始 joinMode=\(saved.joinMode.rawValue) manual=\(manual)")
            record("正在连接 \(saved.ssid)…")
            wifi.connect(profile: saved, password: secret, allowSwitch: manual) { [weak self] result in
                guard let self else { return }
                self.joining = false
                switch result {
                case .success(let ssid):
                    self.trace("无线", "连接成功 elapsedMs=\(DiagnosticInfo.elapsed(started))")
                    self.currentSSID = ssid; self.recovery.reset(); self.internet = nil; self.connectionGeneration += 1
                    self.record("已连接 \(ssid)。")
                    if manual && self.saved.usesWebPortal { self.openPortal() }
                    if self.automatic || manual { self.verifyInternet(openIfOffline: self.automatic, manual: manual) }
                case .failure(let error):
                    self.trace("无线", "连接失败 elapsedMs=\(DiagnosticInfo.elapsed(started)) \(DiagnosticInfo.error(error))")
                    self.record("连接失败：\(error.localizedDescription)\(self.automatic ? " 将继续自动重试，不限制次数。" : "")", failure: error)
                }
            }
        } catch { record(error.localizedDescription, failure: error) }
    }

    func verifyInternet(openIfOffline: Bool = false, manual: Bool = false) {
        guard !checkingInternet, campusConnected, automatic || manual else { return }
        guard manual || Date().timeIntervalSince(lastInternetCheck) >= AutoPolicy.checkInterval else { return }
        checkingInternet = true; lastInternetCheck = Date()
        let expected = connectionGeneration
        let active = saved
        let started = ProcessInfo.processInfo.systemUptime
        trace("联网探测", "开始 mode=\(active.isWired ? "wired" : "wifi") manual=\(manual) allowReauth=\(openIfOffline)")
        // Verify the actual interface before and after the probe, including manual checks.
        wifi.readConnection(profile: active) { [weak self] connected in
            guard let self else { return }
            guard connected, expected == self.connectionGeneration, self.automatic || manual else {
                self.trace("联网探测", "探测前取消 connected=\(connected) generationMatches=\(expected == self.connectionGeneration)")
                self.checkingInternet = false; return
            }
            Connectivity.check(diagnostic: { [weak self] in self?.trace("联网探测", $0) }) { [weak self] result in
                guard let self else { return }
                self.wifi.readConnection(profile: active) { [weak self] connected in
                    guard let self else { return }
                    self.checkingInternet = false
                    self.trace("联网探测", "结束 result=\(result) connected=\(connected) generationMatches=\(expected == self.connectionGeneration) elapsedMs=\(DiagnosticInfo.elapsed(started))")
                    guard expected == self.connectionGeneration, connected, self.automatic || manual else { return }
                    self.trace("诊断结论", result == .online ? "当前接口仍连接，ICMP 探测已收到应答。" : "当前接口仍连接，ICMP 未确认联网；继续检查系统路由、探测超时及网页认证结果。")
                    self.internet = result == .online
                    self.recovery.observe(result)
                    if result == .online { self.portal.confirmInternetAccess(); self.status = "" }
                    else {
                        self.authenticated = false; self.portal.reportInternetUnavailable()
                        self.record("未连接成功，等待恢复校园网络。")
                        if self.automatic && self.saved.usesSystemAuthentication && self.policy.shouldPrepareWired(enabled: true, needed: true, busy: self.joining, now: Date()) {
                            self.prepareWired(manual: false)
                        } else if self.automatic && !self.portal.requiresInteraction && !self.portal.isAuthenticating &&
                            self.recovery.shouldAuthenticate(enabled: true, portalEnabled: self.saved.usesWebPortal, now: Date()) {
                            self.recoverPortal()
                        }
                    }
                }
            }
        }
    }
    private func recoverPortal() {
        guard automatic, !scanning, !joining else { return }
        trace("恢复", "已达到自动重新认证条件")
        record("未连接成功，正在重新查找目标网络并登录…")
        if saved.isWired { openPortal(); return }
        scanning = true
        let expected = connectionGeneration
        wifi.scan(preferred: saved.ssid, forceScan: true) { [weak self] result in
            guard let self else { return }
            self.scanning = false
            guard self.automatic, expected == self.connectionGeneration else { return }
            switch result {
            case .failure(let error): self.record("查找目标网络失败：\(error.localizedDescription)", failure: error)
            case .success(let snapshot):
                self.trace("无线", "恢复扫描 networks=\(snapshot.networks.count) associated=\(snapshot.current != nil)")
                guard snapshot.current == nil || snapshot.current == self.saved.ssid else {
                    self.currentSSID = snapshot.current; self.internet = nil; self.stopAuthentication()
                    self.record("当前连接其他网络，自动连接已暂停。"); return
                }
                self.networks = snapshot.networks
                if snapshot.current == self.saved.ssid { self.openPortal() }
                else if self.policy.shouldJoin(enabled: true, target: self.saved.ssid, current: snapshot.current,
                    visible: snapshot.networks.map(\.ssid), busy: self.joining, now: Date()) { self.connect() }
            }
        }
    }

    func stopAuthentication() {
        wiredAuthentication.cancel(); joining = false
        portal.stop()
    }
    func openPortal(discover: Bool = false, showPage: Bool = true) {
        guard saved.usesWebPortal else { record("当前使用系统认证，请通过当前连接方式完成认证。"); return }
        guard campusConnected else { record(saved.isWired ? "请先插好网线并启用有线网络。" : "请先连接 \(saved.ssid)。"); return }
        do {
            var profile = saved
            if discover { profile.portalURL = "" }
            let password = discover ? "" : try LocalStore.read(profile.ssid, "portal")
            recovery.begin(at: Date())
            if showPage { selectPage(.portal) }
            portal.open(profile: profile, password: password, discoveryHost: discover ? saved.validPortalURL?.host : nil)
        } catch { record(error.localizedDescription, failure: error) }
    }
    func adoptAddress() {
        guard let url = URL(string: portal.address), url.host != "captive.apple.com", PortalScript.origin(url) != nil else {
            record("尚未发现有效的校园网认证地址。"); return
        }
        draft.portalURL = portal.address
        selectPage(.settings)
        record("认证地址已填入设置，保存后生效。")
    }
    func choose(_ network: VisibleNetwork) {
        setDraftWired(false)
        draft.ssid = network.ssid
        draft.joinMode = network.security == "开放" ? .open : network.security == "企业认证" ? .enterprise : .personal
        do {
            wifiPassword = try LocalStore.read(network.ssid, "wifi")
            portalPassword = try LocalStore.read(network.ssid, "portal")
        } catch { record(error.localizedDescription, failure: error) }
        selectPage(.settings)
    }
    func selectPage(_ next: Page) {
        guard page != next else { return }
        navigationForward = Page.allCases.firstIndex(of: next)! > Page.allCases.firstIndex(of: page)!
        NSApplication.shared.keyWindow?.makeFirstResponder(nil)
        page = next
    }
    func refreshStartup() {
        let state = SMAppService.mainApp.status
        launchAtLogin = state == .enabled || state == .requiresApproval
        startupNeedsApproval = state == .requiresApproval
        startupMessage = startupNeedsApproval ? "请在系统设置的登录项中允许本应用。" :
            launchAtLogin ? "已开启：登录 Mac 后在菜单栏运行。" : "登录 Mac 后在菜单栏运行，开关立即生效。"
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else if SMAppService.mainApp.status != .notRegistered { try SMAppService.mainApp.unregister() }
            refreshStartup()
        } catch {
            refreshStartup()
            startupMessage = "无法更新登录自启：\(error.localizedDescription)"
        }
    }

}

struct RootView: View {
    @ObservedObject var model: AppModel
    @FocusState private var focusedSetting: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingNearby = false
    @State private var copiedContact = false
    private var dark: Bool { colorScheme == .dark }
    private var accent: Color { dark ? Color(red: 0.61, green: 0.75, blue: 1) : Color(red: 0.14, green: 0.34, blue: 0.78) }
    private var blueGlass: Color { dark ? Color(red: 0.14, green: 0.24, blue: 0.41) : Color(red: 0.78, green: 0.89, blue: 1) }
    private var mintGlass: Color { dark ? Color(red: 0.10, green: 0.24, blue: 0.27) : Color(red: 0.81, green: 0.94, blue: 0.91) }
    private var glass: Color { dark ? Color(red: 0.12, green: 0.19, blue: 0.29).opacity(0.87) : Color.white.opacity(0.76) }
    private var border: Color { .white.opacity(dark ? 0.13 : 0.8) }
    private var activeIndex: Int { Page.allCases.firstIndex(of: model.page) ?? 0 }
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }
    private var online: Bool { model.campusConnected && model.internet == true }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.page.rawValue).font(.system(size: 25, weight: .bold))
                        Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.scanning || model.joining { ProgressView().controlSize(.small) }
                    if model.page == .settings {
                        Button("保存设置") { _ = model.save(enable: model.automatic) }
                            .buttonStyle(.borderedProminent).disabled(model.joining)
                    }
                    Button { model.refresh() } label: { Label("刷新网络", systemImage: "arrow.clockwise") }
                        .disabled(model.scanning || model.joining)
                }.padding(.horizontal, 24).padding(.vertical, 18)
                Divider()
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                        ForEach(Array(Page.allCases.enumerated()), id: \.element) { index, page in
                            let active = model.page == page
                            Group {
                                switch page {
                                case .dashboard: dashboard
                                case .settings: settings
                                case .portal: PortalPage(model: model, portal: model.portal)
                                }
                            }
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .opacity(active ? 1 : 0)
                            .offset(x: active || reduceMotion ? 0 : (index < activeIndex ? -20 : 20))
                            .zIndex(active ? 1 : 0)
                            .allowsHitTesting(active)
                            .accessibilityHidden(!active)
                        }
                    }
                    .animation(reduceMotion ? nil : .timingCurve(0.22, 0.68, 0.3, 1, duration: 0.22), value: model.page)
                }.clipped()
                Divider()
                HStack {
                    if !model.status.isEmpty {
                        Circle().fill(online ? Color.green : Color.secondary).frame(width: 6, height: 6)
                        Text(model.status).font(.system(size: 11)).lineLimit(2)
                    }
                    Spacer()
                    Text("v\(version) · macOS").font(.system(size: 10)).foregroundStyle(.secondary)
                }.padding(.horizontal, 24).padding(.vertical, 10)
            }
        }
        .background {
            ZStack {
                LinearGradient(colors: [blueGlass, dark ? Color(red: 0.07, green: 0.11, blue: 0.20) : Color(red: 0.91, green: 0.94, blue: 0.98)], startPoint: .topLeading, endPoint: .bottomTrailing)
                RadialGradient(colors: [mintGlass, .clear], center: .topTrailing, startRadius: 10, endRadius: 720)
            }.ignoresSafeArea()
        }
        .frame(minWidth: 980, minHeight: 700).tint(accent).textSelection(.disabled)
        .sheet(isPresented: $model.showingFeedback) { feedback }
        .sheet(item: $model.portalProblem) { problem in
            PortalProblemGuide(problem: problem, openSettings: {
                model.portalProblem = nil
                model.selectPage(.settings)
                model.guidedSetting = problem.settingsField
            }, dismiss: { model.portalProblem = nil })
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshStartup() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 23) {
            HStack(spacing: 10) {
                Image(systemName: "wifi").font(.system(size: 21, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 43, height: 43)
                    .background(LinearGradient(colors: [Color(red: 0.31, green: 0.55, blue: 0.98), Color(red: 0.14, green: 0.33, blue: 0.79)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 13))
                    .shadow(color: accent.opacity(0.22), radius: 10, y: 4)
                VStack(alignment: .leading, spacing: 3) {
                    Text("校园Wi-Fi小助手").font(.system(size: 13, weight: .bold))
                    Text("自动连接与上网认证").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 7) {
                ForEach(Page.allCases, id: \.self) { page in
                    Button { model.selectPage(page) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: page == .dashboard && model.wiredMode ? "network" : page.icon).frame(width: 17)
                            Text(page.rawValue)
                            Spacer()
                        }
                        .font(.system(size: 13, weight: model.page == page ? .semibold : .regular))
                        .foregroundStyle(model.page == page ? accent : Color.primary)
                        .padding(.horizontal, 12).frame(height: 45).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.page == page ? .isSelected : [])
                }
            }
            .background(alignment: .top) {
                RoundedRectangle(cornerRadius: 10).fill(accent.opacity(0.14))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(accent.opacity(0.13)) }
                    .frame(height: 45).offset(y: CGFloat(activeIndex) * 52)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.17), value: model.page)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let point) = phase,
                   let page = Page.atSidebarPosition(point.y) { model.selectPage(page) }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 6) {
                sidebarAction("导出诊断日志", icon: "doc.text") { model.exportLog() }
                sidebarAction("问题反馈", icon: "bubble.left") {
                    copiedContact = false
                    model.showingFeedback = true
                }
            }
        }
        .padding(16).padding(.top, 6).frame(width: 199)
        .frame(maxHeight: .infinity)
        .background(.thinMaterial.opacity(0.60))
    }

    private func sidebarAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
            }.padding(.vertical, 7).padding(.horizontal, 8).contentShape(Rectangle())
        }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
    }

    private var feedback: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("问题反馈", systemImage: "bubble.left").font(.title2.bold())
            Text("关注抖音 3325725312q，进群反馈。请附上学校名称、发生时间、问题现象及导出的诊断日志。")
                .textSelection(.enabled)
            Text("也欢迎发送你的大学名称，帮助更多同学使用校园网小助手。")
            Text("By Ye · 商用须经作者授权").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(copiedContact ? "已复制" : "复制抖音号") {
                    NSPasteboard.general.clearContents()
                    copiedContact = NSPasteboard.general.setString("3325725312q", forType: .string)
                }
                Spacer()
                Button("关闭") { model.showingFeedback = false }.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width: 390)
    }
    var subtitle: String {
        switch model.page {
        case .dashboard: return "当前连接方式：\(model.connectionLabel)。"
        case .settings: return "设置目标网络、账号和上网认证方式。"
        case .portal: return model.usesSystemAuthentication ? "通过系统或学校客户端完成认证。" : "在校园网内打开登录页并填写已保存的凭据。"
        }
    }
    func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content().padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(glass, in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(border).allowsHitTesting(false))
            .shadow(color: .black.opacity(dark ? 0.16 : 0.06), radius: 10, y: 4)
    }
    var dashboard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                hero
                HStack(alignment: .top, spacing: 13) {
                    card {
                        VStack(alignment: .leading, spacing: 11) {
                            Text("连接进度").font(.system(size: 14, weight: .semibold))
                            progress("校园网络", icon: "wifi", detail: model.campusConnected ? "已连接" : "尚未连接")
                            progress("上网认证", icon: "shield", detail: model.usesSystemAuthentication ? "系统认证" : model.campusConnected ? (online ? "已可上网" : "查看认证页") : "等待连接")
                            progress("互联网", icon: "globe", detail: model.internet.map { $0 ? "可上网" : "不可上网" } ?? "等待检测")
                        }
                    }
                    card {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("网络配置").font(.system(size: 14, weight: .semibold))
                            progress("连接方式", icon: "network", detail: model.connectionLabel)
                            Toggle("自动连接与认证", isOn: Binding(get: { model.automatic }, set: { model.setAutomatic($0) })).toggleStyle(.switch)
                            Text(model.automatic ? "每 5 秒检查连接状态" : "后台网络检查已暂停").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !model.wiredMode && !model.authorized {
                    card {
                        HStack {
                            Image(systemName: "location.circle").font(.system(size: 25)).foregroundStyle(accent)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("允许读取附近 Wi-Fi").font(.system(size: 14, weight: .semibold))
                                Text(model.permissionText).font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("授权定位") { model.requestPermission() }.buttonStyle(.borderedProminent)
                        }
                    }
                }
                card {
                  DisclosureGroup(isExpanded: $showingNearby) {
                    VStack(alignment: .leading, spacing: 12) {
                    if model.networks.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: model.wiredMode ? "network" : "antenna.radiowaves.left.and.right").font(.system(size: 28)).foregroundStyle(.secondary)
                            Text(model.wiredMode ? model.systemAuthenticationHelp : model.authorized ? "点击刷新扫描附近网络" : "授权定位后显示真实网络列表").font(.system(size: 13)).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(.vertical, 28)
                    } else {
                        ForEach(model.networks) { network in
                            HStack(spacing: 12) {
                                Image(systemName: "wifi").foregroundStyle(network.ssid == model.target ? accent : .secondary).frame(width: 22)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(network.ssid).font(.system(size: 13, weight: .medium))
                                        if network.ssid == model.target { Text("校园网").font(.system(size: 10, weight: .semibold)).foregroundStyle(accent).padding(.horizontal, 6).padding(.vertical, 3).background(accent.opacity(0.1), in: Capsule()) }
                                    }
                                    Text("\(network.security) · \(network.signal) dBm").font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if network.ssid == model.currentSSID { Text("已连接").font(.system(size: 11)).foregroundStyle(accent) }
                                Button("设为目标") { model.choose(network) }.controlSize(.small).disabled(model.joining)
                            }.padding(.vertical, 9)
                            Divider()
                        }
                    }
                    }.padding(.top, 10)
                  } label: {
                    HStack {
                        Text(model.wiredMode ? "有线模式" : "附近网络").font(.system(size: 16, weight: .semibold))
                        Spacer()
                        if let date = model.lastScan { Text("更新于 \(date.formatted(date: .omitted, time: .shortened))").font(.system(size: 11)).foregroundStyle(.secondary) }
                    }
                  }
                }
            }.padding(21)
        }
    }

    private var hero: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 9) {
                Label(online ? "可上网" : "校园网络", systemImage: online ? "checkmark.circle.fill" : "network")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(accent)
                Text(model.connectionTitle).font(.system(size: 31, weight: .bold))
                Text("目标校园网  \(model.target)").font(.system(size: 13)).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("立即连接") { model.connect(manual: true) }.buttonStyle(.borderedProminent)
                        .disabled((!model.wiredMode && !model.authorized) || model.scanning || model.joining)
                    Button("修改配置") { model.selectPage(.settings) }
                }.padding(.top, 4)
            }
            Spacer()
            ZStack {
                Circle().strokeBorder(accent.opacity(0.16)).frame(width: 136, height: 136)
                Circle().strokeBorder(accent.opacity(0.18)).frame(width: 116, height: 116)
                RoundedRectangle(cornerRadius: 25)
                    .fill(LinearGradient(colors: [glass, blueGlass], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay { RoundedRectangle(cornerRadius: 25).strokeBorder(border) }
                    .frame(width: 87, height: 87).rotationEffect(.degrees(-10))
                    .shadow(color: accent.opacity(0.25), radius: 13, y: 6)
                Image(systemName: model.wiredMode ? "network" : "wifi")
                    .font(.system(size: 34, weight: .medium)).foregroundStyle(accent)
            }.frame(width: 158).accessibilityHidden(true)
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(LinearGradient(colors: [glass, blueGlass, mintGlass], startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(border).allowsHitTesting(false))
    }

    private func progress(_ title: String, icon: String, detail: String) -> some View {
        HStack {
            Label(title, systemImage: icon).foregroundStyle(accent)
            Spacer()
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }.font(.system(size: 12))
    }

    func field(_ title: String, text: Binding<String>, prompt: String = "", id: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 12, weight: .medium))
            TextField(prompt, text: text).textFieldStyle(.roundedBorder)
                .focused($focusedSetting, equals: id ?? title)
        }.id(id ?? title)
    }
    var settings: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                card {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("登录时自动启动").font(.system(size: 15, weight: .semibold))
                            Text(model.startupMessage).font(.system(size: 12)).foregroundStyle(.secondary)
                            if model.startupNeedsApproval {
                                Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }.controlSize(.small)
                            }
                        }
                        Spacer()
                        Toggle("登录时自动启动", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                            .labelsHidden().toggleStyle(.switch)
                    }
                }
                card {
                    VStack(alignment: .leading, spacing: 16) {
                        Label("校园网络", systemImage: "network").font(.system(size: 16, weight: .semibold))
                        Picker("连接方式", selection: Binding(get: { model.draft.isWired }, set: { model.setDraftWired($0) })) {
                            Text("Wi-Fi 无线网络").tag(false)
                            Text("有线网络（以太网）").tag(true)
                        }.pickerStyle(.segmented)
                        if model.draft.isWired {
                            Picker("有线认证方式", selection: $model.draft.wiredAuth) {
                                ForEach(WiredAuth.allCases) { Text($0.title).tag($0) }
                            }
                            if model.draft.wiredAuth != .pppoe {
                                field("以太网接口（可留空自动选择）", text: $model.draft.ethernetName, prompt: "例如 en5")
                                Text(model.ethernetInterfaces.isEmpty ? "尚未检测到以太网接口，请接入网卡。" : "可用接口：" + model.ethernetInterfaces.map(\.title).joined(separator: "、"))
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            if model.draft.wiredAuth == .pppoe {
                                field("已保存的 PPPoE 服务名称", text: $model.draft.broadbandName, prompt: "与 macOS 网络设置中的名称完全一致")
                                Text(model.broadbandServices.isEmpty ? "请先在系统网络设置中创建 PPPoE 服务并保存凭据。" : "已有 PPPoE 服务：" + model.broadbandServices.joined(separator: "、"))
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            if model.draft.wiredAuth == .dot1x {
                                Text("先按学校要求安装 802.1X 描述文件、配置证书和凭据，并在系统网络设置中启用自动连接；手动认证时在系统设置中点按「连接」。")
                                    .font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            if model.draft.wiredAuth == .client {
                                field("学校认证客户端", text: $model.draft.authenticationClient, prompt: "选择已安装的 .app")
                                Button("选择客户端…") { model.chooseAuthenticationClient() }
                            }
                            if model.draft.wiredAuth != .web {
                                Button("打开 macOS 网络设置") { NSWorkspace.shared.open(WiredAuthentication.networkSettings) }
                            }
                        } else {
                            field("Wi-Fi 名称", text: $model.draft.ssid, prompt: "输入校园 Wi-Fi 名称")
                            Picker("Wi-Fi 安全方式", selection: $model.draft.joinMode) {
                                ForEach(JoinMode.allCases) { Text($0.title).tag($0) }
                            }.pickerStyle(.segmented)
                            if model.draft.joinMode == .enterprise { field("Wi-Fi 企业认证用户名", text: $model.draft.wifiUsername) }
                            if model.draft.joinMode != .open {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text("Wi-Fi 连接密码").font(.system(size: 12, weight: .medium))
                                    SecureField("输入连接密码", text: $model.wifiPassword).textFieldStyle(.roundedBorder)
                                }
                            }
                        }
                        Text(model.draft.isWired ? "有线模式无需填写 Wi-Fi 名称或授予定位权限。修改后保存，实际连接才会使用所选方式。" : "Wi-Fi 名称精确匹配；学号和密码在下方网页认证中填写。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                if !model.draft.usesSystemAuthentication {
                card {
                    VStack(alignment: .leading, spacing: 16) {
                        Toggle("连接后进行上网认证", isOn: $model.draft.portalEnabled).font(.system(size: 15, weight: .semibold))
                        if model.draft.portalEnabled {
                            field("认证页面地址", text: $model.draft.portalURL, prompt: "输入学校认证页面地址", id: "portalUrl")
                            HStack(alignment: .top, spacing: 16) {
                                field("学号 / 上网账号", text: $model.draft.username, prompt: "输入账号", id: "username")
                                VStack(alignment: .leading, spacing: 7) {
                                    Text("上网密码").font(.system(size: 12, weight: .medium))
                                    SecureField("输入上网密码", text: $model.portalPassword).textFieldStyle(.roundedBorder)
                                }
                            }
                            field("运营商 / 服务选项", text: $model.draft.serviceOption, prompt: "网页没有需要选择的选项时请勿填写", id: "serviceOption")
                            Text("如果认证网页没有需要选择的选项，请不要填写，否则会导致无法自动填写信息。需要选择时，填写网页显示的完整选项名称，保存后重新认证。")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                            Toggle("自动填写后点击登录", isOn: $model.draft.autoSubmit)
                        }
                    }
                }
                }
                HStack(spacing: 12) {
                    Button("保存并开启自动连接") { _ = model.save(enable: true) }.buttonStyle(.borderedProminent)
                    Spacer()
                    Text("密码保存在本机").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text("有线和无线分别保留配置与账号密码，切换时恢复各自信息；修改后点击保存。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }.padding(26).disabled(model.joining)
        }
        .onChange(of: model.guidedSetting) { _, field in
            guard let field else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard model.page == .settings, model.guidedSetting == field else { return }
                proxy.scrollTo(field, anchor: .center)
                focusedSetting = field
                model.guidedSetting = nil
            }
        }
        }
    }

}

private final class PortalGuideState: ObservableObject {
    @Published var step = 0
}

struct PortalProblemGuide: View {
    let problem: PortalProblem
    let openSettings: () -> Void
    let dismiss: () -> Void
    @StateObject private var state = PortalGuideState()
    private var step: Int { state.step }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(problem.title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
            Text("原因：" + problem.summary).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 10) {
                Text("处理向导 · 第 \(step + 1) / \(problem.steps.count) 步").font(.system(size: 12, weight: .semibold))
                Text(problem.steps[step]).font(.system(size: 13)).lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, minHeight: 110, alignment: .topLeading).padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.1)))
            HStack {
                Button("上一步") { state.step = max(0, step - 1) }.disabled(step == 0)
                Button(step == problem.steps.count - 1 ? "打开设置" : "下一步") {
                    if step < problem.steps.count - 1 { state.step += 1 } else { openSettings() }
                }.keyboardShortcut(.defaultAction)
                Spacer()
                Button("打开对应设置", action: openSettings)
                Button("稍后处理", action: dismiss).keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width: 600).textSelection(.enabled)
    }
}

struct PortalPage: View {
    @ObservedObject var model: AppModel
    @ObservedObject var portal: PortalController
    var body: some View {
        if model.usesSystemAuthentication {
            VStack(alignment: .leading, spacing: 16) {
                Label(model.connectionLabel, systemImage: "network").font(.system(size: 20, weight: .semibold))
                Text(model.systemAuthenticationHelp).foregroundStyle(.secondary)
                HStack {
                    Button("开始系统认证") { model.connect(manual: true) }.buttonStyle(.borderedProminent).disabled(model.joining)
                    Button("检查上网状态") { model.verifyInternet(manual: true) }.disabled(!model.campusConnected)
                    Button("打开网络设置") { NSWorkspace.shared.open(WiredAuthentication.networkSettings) }
                }
                Spacer()
            }.padding(26).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("立即认证") { model.openPortal() }.buttonStyle(.borderedProminent).disabled(!model.campusConnected)
                Button("探测认证地址") { model.openPortal(discover: true) }.disabled(!model.campusConnected)
                Button("检查上网状态") { model.verifyInternet(manual: true) }.disabled(!model.campusConnected)
                Spacer()
                if portal.loading { ProgressView().controlSize(.small) }
                Button("停止") { model.stopAuthentication(); model.record("认证已暂停。") }.disabled(portal.address.isEmpty && !portal.loading)
            }
            Label(portal.message, systemImage: model.internet == true ? "checkmark.shield" : "shield")
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            if !portal.address.isEmpty {
                HStack {
                    Text(portal.address).font(.system(size: 11, design: .monospaced)).lineLimit(1).textSelection(.disabled)
                    Spacer()
                    Button("使用当前页面地址") { model.adoptAddress() }.controlSize(.small)
                }
            }
            PortalWebView(controller: portal).frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.1)))
        }.padding(24)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationDidFinishLaunching(_ notification: Notification) {
        let loginLaunch = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAELaunchedAsLogInItem)) != nil
        if loginLaunch {
            DispatchQueue.main.async {
                NSApplication.shared.windows.filter { $0.canBecomeMain }.forEach { $0.orderOut(nil) }
                NSApplication.shared.hide(nil)
            }
        } else { NSApplication.shared.activate(ignoringOtherApps: true) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { sender.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil) }
        return true
    }
}

@main struct CampusConnectApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model: AppModel
    init() {
        if CommandLine.arguments.contains("--configure-from-stdin") {
            do {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                let input = try JSONSerialization.jsonObject(with: data) as? [String: String] ?? [:]
                guard let username = input["username"], let password = input["password"], !username.isEmpty, !password.isEmpty else {
                    throw AppError.message("账号和密码不能为空。")
                }
                var profile = try LocalStore.load().profile
                profile.username = username; profile.automatic = false
                let wifi = try LocalStore.read(profile.ssid, "wifi")
                try LocalStore.save(profile: profile, secrets: Secrets(wifi: wifi, portal: password))
                print("Default profile saved to local configuration. Automatic connection disabled.")
                exit(0)
            } catch { fputs("Configuration failed: \(error.localizedDescription)\n", stderr); exit(1) }
        }
        _model = StateObject(wrappedValue: AppModel())
    }
    var body: some Scene {
        WindowGroup("校园Wi-Fi小助手", id: "main") { RootView(model: model) }.defaultSize(width: 1060, height: 760)
        MenuBarExtra("校园Wi-Fi小助手", systemImage: model.wiredMode ? "network" : "wifi") {
            MenuBarControls(model: model)
        }
    }
}

struct MenuBarControls: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(model.connectionTitle)
        Button("打开主窗口") {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        Toggle("自动连接", isOn: Binding(get: { model.automatic }, set: { model.setAutomatic($0) }))
        Button("刷新网络") { model.refresh() }
        Divider()
        Button("退出") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
    }
}
