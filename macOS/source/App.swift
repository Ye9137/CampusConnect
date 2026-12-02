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
    private(set) var saved: CampusProfile
    private(set) var backup: ConnectionSettings?
    var activeProfile: CampusProfile {
        if !saved.isWired, let backup, currentSSID == backup.profile.ssid { return backup.profile }
        return saved
    }
    func settings(wired: Bool) -> ConnectionSettings { connectionDrafts.settings(wired: wired) }
    private func candidate(in networks: [VisibleNetwork]) -> CampusProfile {
        if !networks.contains(where: { $0.ssid == saved.ssid }), let backup,
           networks.contains(where: { $0.ssid == backup.profile.ssid }) { return backup.profile }
        return saved
    }
    private var policy = AutoPolicy()
    private var timer: Timer?
    private var connectionGeneration = 0
    private var recovery = PortalRecovery()
    private var lastInternetCheck = Date.distantPast
    private var checkingInternet = false
    private var detectedEntry: (generation: Int, url: URL)?
    private var portalRequest = 0
    private var openingPortal = false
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
        if let profile = configuration.profiles["wifi-backup"] {
            backup = ConnectionSettings(profile: profile, secrets: configuration.credentials[profile.ssid] ?? Secrets())
        }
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
    var campusConnected: Bool { activeProfile.matchesNetwork(currentSSID: currentSSID, wiredAvailable: wiredConnected) }
    var target: String { saved.isWired ? saved.connectionLabel : saved.ssid.isEmpty ? "尚未设置" : saved.ssid }
    var usesSystemAuthentication: Bool { saved.usesSystemAuthentication }
    var webPortalEnabled: Bool { activeProfile.usesWebPortal }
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
        for value in [backup?.profile.username ?? "", backup?.secrets.portal ?? "", backup?.profile.ssid ?? "", saved.username, draft.username, wifiPassword, portalPassword, saved.ssid, draft.ssid,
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
            let work = AutoPolicy.backgroundWork(enabled: self.automatic, wired: false, target: current == self.backup?.profile.ssid ? current ?? self.saved.ssid : self.saved.ssid, current: current)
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
        wifi.scan(preferred: scan || backup != nil ? nil : saved.ssid) { [weak self] result in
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
                } else if self.policy.shouldJoin(enabled: self.automatic, target: self.candidate(in: snapshot.networks).ssid, current: snapshot.current,
                      visible: snapshot.networks.map(\.ssid), busy: self.joining, now: Date()) {
                    self.connect()
                } else if self.automatic {
                    self.record("正在等待 \(self.saved.ssid)，每 5 秒检查一次。")
                }
            }
        }
    }

    @discardableResult func save(enable: Bool, updateBackup: Bool = false, backupDraft: ConnectionSettings? = nil) -> Bool {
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
            if !profile.isWired && [.personal, .enterprise].contains(profile.joinMode) && wifiPassword.isEmpty { throw AppError.message("请填写 Wi-Fi 密码。") }
            if profile.usesWebPortal && (profile.username.isEmpty || portalPassword.isEmpty) { throw AppError.message("请填写上网认证账号和密码。") }
            if updateBackup, let other = backupDraft {
                try other.profile.validate()
                guard other.profile.ssid != profile.ssid else { throw AppError.message("主用和备用 Wi-Fi 名称不能相同。") }
                if other.profile.usesWebPortal && (other.profile.username.isEmpty || other.secrets.portal.isEmpty) {
                    throw AppError.message("请填写备用网络的认证账号和密码。")
                }
            }
            try LocalStore.save(profile: profile, secrets: Secrets(wifi: wifiPassword, portal: portalPassword),
                                updateBackup: updateBackup, backup: backupDraft)
            if updateBackup { backup = backupDraft }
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
    func connect(manual: Bool = false, fallback: CampusProfile? = nil) {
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
            let joiningProfile = fallback ?? candidate(in: networks)
            let expected = connectionGeneration
            let secret = try LocalStore.read(joiningProfile.ssid, "wifi")
            joining = true
            policy.begin(at: Date())
            let started = ProcessInfo.processInfo.systemUptime
            trace("无线", "连接开始 joinMode=\(saved.joinMode.rawValue) manual=\(manual)")
            record("正在连接 \(joiningProfile.ssid)…")
            wifi.connect(profile: joiningProfile, password: secret, allowSwitch: manual) { [weak self] result in
                guard let self else { return }
                self.joining = false
                guard expected == self.connectionGeneration else { return }
                switch result {
                case .success(let ssid):
                    self.trace("无线", "连接成功 elapsedMs=\(DiagnosticInfo.elapsed(started))")
                    self.currentSSID = ssid; self.recovery.reset(); self.internet = nil; self.connectionGeneration += 1
                    self.record("已连接 \(ssid)。")
                    if manual && self.activeProfile.usesWebPortal { self.openPortal() }
                    if self.automatic || manual { self.verifyInternet(openIfOffline: self.automatic, manual: manual) }
                case .failure(let error):
                    self.trace("无线", "连接失败 elapsedMs=\(DiagnosticInfo.elapsed(started)) \(DiagnosticInfo.error(error))")
                    if fallback == nil, joiningProfile.ssid == self.saved.ssid, let backup = self.backup,
                       self.networks.isEmpty || self.networks.contains(where: { $0.ssid == backup.profile.ssid }) {
                        self.connect(manual: manual, fallback: backup.profile)
                        return
                    }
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
        let active = activeProfile
        let started = ProcessInfo.processInfo.systemUptime
        trace("联网探测", "开始 mode=\(active.isWired ? "wired" : "wifi") manual=\(manual) allowReauth=\(openIfOffline)")
        // Verify the actual interface before and after the probe, including manual checks.
        Task { @MainActor in
            defer { checkingInternet = false }
            @MainActor func connectionIsCurrent() async -> Bool {
                let connected: Bool = await withCheckedContinuation { continuation in
                    wifi.readConnection(profile: active) { continuation.resume(returning: $0) }
                }
                return connected && connectionGeneration == expected && (automatic || manual)
            }
            guard await connectionIsCurrent() else { return }
            async let http = active.usesWebPortal ? Connectivity.probe() : Connectivity.Probe()
            let ping: InternetStatus = await withCheckedContinuation { continuation in
                Connectivity.check(diagnostic: { [weak self] in self?.trace("联网探测", $0) }) {
                    continuation.resume(returning: $0)
                }
            }
            let observation = await http
            guard await connectionIsCurrent() else { return }
            let loggedOut = await portal.observedLogout()
            guard connectionGeneration == expected, automatic || manual else { return }
            if active.usesWebPortal { trace("联网探测", observation.detail) }
            detectedEntry = observation.entry.map { (expected, $0) }
            let result: InternetStatus = observation.captive || loggedOut ? .unavailable : ping
            trace("联网探测", "结束 耗时=\(DiagnosticInfo.elapsed(started))ms ICMP=\(ping.rawValue) 学校注销=\(loggedOut)")
            internet = result == .online
            recovery.observe(result)
            if result == .online {
                portal.confirmInternetAccess()
                status = ""
                return
            }
            authenticated = false
            portal.reportInternetUnavailable()
            record(loggedOut ? "学校页面已确认注销，正在重新认证。" :
                   observation.captive ? "校园网要求网页认证，正在检查登录状态。" : "未连接成功，等待恢复校园网络。")
            if automatic && saved.usesSystemAuthentication &&
                policy.shouldPrepareWired(enabled:true, needed:true, busy:joining, now:Date()) {
                prepareWired(manual:false)
            } else if automatic && !openingPortal && !portal.requiresInteraction && !portal.isAuthenticating && portal.retryDue &&
                        recovery.shouldAuthenticate(enabled:true, portalEnabled:active.usesWebPortal, now:Date()) {
                recoverPortal()
            }
        }
    }
    private func recoverPortal() {
        guard automatic, !scanning, !joining else { return }
        trace("恢复", "已达到自动重新认证条件")
        record("未连接成功，正在重新查找目标网络并登录…")
        if saved.isWired { openPortal(background:true); return }
        scanning = true
        let expected = connectionGeneration
        wifi.scan(preferred: backup == nil ? saved.ssid : nil, forceScan: true) { [weak self] result in
            guard let self else { return }
            self.scanning = false
            guard self.automatic, expected == self.connectionGeneration else { return }
            switch result {
            case .failure(let error): self.record("查找目标网络失败：\(error.localizedDescription)", failure: error)
            case .success(let snapshot):
                self.trace("无线", "恢复扫描 networks=\(snapshot.networks.count) associated=\(snapshot.current != nil)")
                guard snapshot.current == nil || snapshot.current == self.saved.ssid || snapshot.current == self.backup?.profile.ssid else {
                    self.currentSSID = snapshot.current; self.internet = nil; self.stopAuthentication()
                    self.record("当前连接其他网络，自动连接已暂停。"); return
                }
                self.networks = snapshot.networks
                self.currentSSID = snapshot.current
                if self.campusConnected { self.openPortal(background:true) }
                else if self.policy.shouldJoin(enabled: true, target: self.candidate(in: snapshot.networks).ssid, current: snapshot.current,
                    visible: snapshot.networks.map(\.ssid), busy: self.joining, now: Date()) { self.connect() }
            }
        }
    }

    func stopAuthentication() {
        portalRequest += 1; openingPortal = false
        wiredAuthentication.cancel(); joining = false
        portal.stop()
    }
    func openPortal(discover: Bool = false, showPage: Bool = true, background: Bool = false) {
        guard activeProfile.usesWebPortal || discover else { record("当前使用系统认证，请通过当前连接方式完成认证。"); return }
        guard campusConnected else { record(saved.isWired ? "请先插好网线并启用有线网络。" : "请先连接 \(saved.ssid)。"); return }
        do {
            var profile = activeProfile
            if discover { profile.portalURL = "" }
            let password = discover ? "" : try LocalStore.read(profile.ssid, "portal")
            recovery.begin(at: Date())
            if showPage { selectPage(.portal) }
            if openingPortal && background { return }
            portalRequest += 1; let request = portalRequest
            let expected = connectionGeneration
            openingPortal = true
            Task { @MainActor in
                defer { if request == portalRequest { openingPortal = false } }
                if !discover, profile.validPortalURL?.path.lowercased() != "/a79.htm" {
                    var observed = detectedEntry.flatMap { $0.generation == expected ? $0.url : nil }
                    if observed == nil { observed = await Connectivity.probe().entry }
                    if observed == nil, let configured = profile.validPortalURL,
                       configured.path.lowercased().hasPrefix("/eportal"), let origin = PortalScript.origin(configured), let root = URL(string:origin+"/") {
                        observed = await Connectivity.probe(root).entry
                    }
                    if let observed, let configured=profile.validPortalURL, configured.host?.lowercased() == observed.host?.lowercased(), configured.scheme != "https" || observed.scheme == "https" {
                        profile.portalURL = observed.absoluteString
                    }
                }
                guard expected == connectionGeneration, request == portalRequest else { return }
                profile.automatic = automatic && !discover
                portal.open(profile:profile,password:password,discoveryHost:discover ? saved.validPortalURL?.host : nil,background:background)
            }
        } catch { record(error.localizedDescription, failure: error) }
    }
    @discardableResult func adoptAddress() -> Bool {
        guard let url = URL(string: portal.address), Connectivity.usableEntry(url) else {
            record("请在学校登录页保存认证入口。"); return false
        }
        draft.portalURL = portal.address
        selectPage(.settings)
        record("认证地址已填入设置，保存后生效。"); return true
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

#if !DESKTOP_TESTS
@main
#endif
struct CampusConnectApp: App {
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
        Window("校园Wi-Fi小助手", id: "main") {
            MacDesktop(model:model).ignoresSafeArea(.container, edges: .top)
                .frame(minWidth:760,minHeight:520)
                .sheet(item:$model.portalProblem) { problem in
                    PortalProblemGuide(problem:problem,openSettings:{
                        model.portalProblem=nil; model.selectPage(.settings); model.guidedSetting=problem.settingsField
                    },dismiss:{ model.portalProblem=nil })
                }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in model.refreshStartup() }
        }.windowStyle(.hiddenTitleBar).defaultSize(width:990,height:635)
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
        Button("导出诊断日志") { model.exportLog() }
        Divider()
        Button("退出") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
    }
}
