import Foundation

struct PortalProblem: Identifiable, Equatable {
    let code: String
    let title: String
    let summary: String
    let advice: String
    var id: String { code }
    var settingsField: String? {
        if ["missing-service", "service-control-missing", "service-option-missing", "service-selection-failed", "service-required"].contains(code) { return "serviceOption" }
        if ["missing-fields", "missing-credentials"].contains(code) { return "username" }
        return ["load-failed", "wrong-origin", "waiting-ready"].contains(code) ? "portalUrl" : nil
    }
    var steps: [String] {
        settingsField == "serviceOption" ? [
            "查看学校认证网页，确认是否有运营商 / 服务选择框。页面尚未加载完成时，先等待加载。",
            code == "service-control-missing" ? "如果网页没有需要选择的选项，请打开校园网设置，清空“运营商 / 服务选项”，保持空白。未识别到控件也可能是页面结构暂不支持，请先人工确认。" : "如果网页有选项，展开后核对完整名称。请填写网页显示的完整选项名称，不要填写简称、猜测名称或网页上不存在的内容；网页没有此选项时保持空白。",
            "点击“打开对应设置”定位到运营商输入框，按网页实际情况清空或修改。这里不会自动删除你的填写内容。",
            "点击“保存设置”，再返回“上网认证”点击“立即认证”。若仍无法匹配，可先在学校网页手动选择并登录，再通过左下角入口反馈。"
        ] : [advice, "打开对应设置，核对认证地址以及账号输入位置。未识别到输入框不代表账号或密码错误；若网页是二维码模式，请先切换到账号密码登录。", "保存修改后返回上网认证，点击“立即认证”重试；也可在学校网页中手动登录。"]
    }
    static func isAuthenticationRejected(_ status: String?) -> Bool {
        status == "authentication-rejected" || status?.hasPrefix("authentication-rejected:") == true
    }
    static func authenticationMessage(_ status: String?) -> String {
        let prefix = "authentication-rejected:"
        let code = status?.hasPrefix(prefix) == true ? String(status!.dropFirst(prefix.count)) : ""
        if code.range(of: "^E[0-9]{4,8}$", options: .regularExpression) != nil && !code.contains("\n") {
            return "学校返回 \(code)，已暂停自动重试。请查看学校网页提示后处理；此代码尚无已核实的含义。"
        }
        return "学校返回登录失败，请查看网页提示并检查账号、密码和服务选项。"
    }
    static func serviceCode(_ reason: String?) -> String {
        ["service-control-missing", "service-option-missing", "service-selection-failed"].contains(reason ?? "") ? reason! : "missing-service"
    }

    static func from(_ code: String) -> PortalProblem? {
        let content: (String, String, String)
        switch code {
        case "service-control-missing": content = ("网页未找到运营商 / 服务选项", "设置中填写了运营商 / 服务选项，但当前认证网页未识别到对应的选择控件，已暂停自动登录。", "网页没有需要选择的选项时，请清空设置中的运营商 / 服务选项；网页确有选项时，先等待加载或手动选择。")
        case "service-option-missing": content = ("网页未匹配到填写的服务名称", "当前网页的可识别选项中，未找到与你填写内容完全一致且可选择的服务名称，已暂停自动登录。", "核对网页上的完整名称以及选项是否可用；请勿填写简称或不存在的名称。网页没有运营商选项时保持空白。")
        case "service-selection-failed": content = ("网页未确认服务选中", "找到相关服务项，但无法唯一确定选项，或学校网页没有确认选中，已暂停自动登录。", "请在学校网页中手动选择并确认服务项，再检查保存的完整名称；不要反复自动提交。")
        case "load-failed": content = ("认证页面无法打开", "认证页面加载失败，已暂停自动重试。", "先确认已连接校园 Wi-Fi 或网线，再核对认证地址。可在系统浏览器中打开学校登录页；地址变化时，在确认属于学校后更新认证地址。")
        case "wrong-origin": content = ("请核对认证地址", "当前页面与允许的认证地址不匹配，已停止自动填写。", "确认当前页面属于学校后，使用“使用当前页面地址”更新认证地址，再保存并重新认证。不要将外站地址保存为认证入口。")
        case "missing-service": content = ("请修改运营商 / 服务选项", "未找到或未能选中设置中填写的服务选项，无法自动填写信息。", "如果认证网页没有需要选择的选项，请不要填写，否则会导致无法自动填写信息。请清空设置中的“运营商 / 服务选项”；有选项时填写网页显示的完整名称，保存后重新认证。")
        case "service-required": content = ("请选择运营商或服务", "认证网页要求选择运营商或服务，当前尚未选中。", "在“运营商 / 服务选项”中填写网页显示的完整名称，例如中国移动，保存后重新认证；也可在学校网页中手动选择后登录。")
        case "authentication-rejected": content = ("学校未接受本次登录", "学校页面返回登录失败，已暂停自动重试。", "先查看学校网页的具体提示，再核对上网账号、密码、运营商和验证码。修改后保存设置并重新认证；账号欠费、停用或并发限制请联系学校处理。")
        case "missing-credentials": content = ("请补充上网账号和密码", "尚未保存完整的上网认证信息。", "在校园网设置中填写上网账号和上网密码，保存后重新认证。Wi-Fi 密码与上网认证密码可能不同。")
        case "missing-submit": content = ("未识别登录按钮", "账号密码已填写，但未找到可用的登录按钮。", "请先在学校网页中手动点击登录。若仍无法登录，请通过左下角反馈入口提供学校名称和失败过程。")
        case "agreement-required": content = ("请确认上网协议", "网页必选勾选项或协议尚未确认。", "在认证网页阅读并勾选必需的上网协议或使用承诺，再手动登录。不要勾选与上网无关的选项。")
        case "waiting-ready": content = ("学校页面尚未就绪", "等待后仍未取得学校认证所需的页面参数。", "等待学校网页加载完成，再点击立即认证；也可手动登录。若持续出现，请核对认证地址并反馈学校名称和失败过程。")
        case "submission-unconfirmed": content = ("尚未确认登录提交", "学校页面未确认本次登录已提交。", "检查网页是否要求验证码、服务选项或协议，补充后手动登录；不要反复提交相同信息。")
        case "missing-fields": content = ("未识别认证表单", "等待后仍未找到可自动填写的登录表单。", "确认认证地址确实打开学校登录页。若网页没有运营商选项，请清空“运营商 / 服务选项”；也可在网页中手动登录并通过左下角反馈入口反馈。")
        case "script-failed": content = ("自动填写未完成", "学校页面脚本未能完成自动填写，已暂停自动重试。", "等待页面加载完成后点击立即认证，或在网页中手动登录。若仍失败，请核对认证地址和服务选项，并反馈学校名称和失败过程。")
        default: return nil
        }
        return PortalProblem(code: code, title: content.0, summary: content.1, advice: content.2)
    }
}

struct PortalProblemGate {
    private(set) var current: PortalProblem?
    mutating func report(_ code: String, serviceOption: String? = nil) -> PortalProblem? {
        guard current == nil, var problem = PortalProblem.from(code) else { return nil }
        if problem.settingsField == "serviceOption", let value = serviceOption, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let safe = String(value.components(separatedBy: .controlCharacters).joined().prefix(80))
            problem = PortalProblem(code: problem.code, title: problem.title, summary: problem.summary + "\n填写的服务选项：" + safe, advice: problem.advice)
        }
        current = problem
        return problem
    }
    mutating func reset() { current = nil }
}

enum JoinMode: String, Codable, CaseIterable, Identifiable {
    case open, saved, personal, enterprise
    var id: String { rawValue }
    var title: String {
        switch self { case .open: return "开放网络"; case .saved: return "使用系统已保存的配置"; case .personal: return "Wi-Fi 密码"; case .enterprise: return "企业账号（802.1X）" }
    }
}

enum WiredAuth: String, Codable, CaseIterable, Identifiable {
    case web, pppoe, dot1x, client
    var id: String { rawValue }
    var title: String {
        switch self {
        case .web: return "网页认证"
        case .pppoe: return "PPPoE 宽带拨号"
        case .dot1x: return "802.1X 系统认证"
        case .client: return "学校专用客户端"
        }
    }
}

struct CampusProfile: Codable, Equatable {
    var ssid = ""
    var connectionMode: String?
    var wiredAuth: WiredAuth = .web
    var ethernetName = ""
    var broadbandName = ""
    var authenticationClient = ""
    var isWired: Bool { connectionMode == "wired" || (connectionMode == nil && ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
    var usesSystemAuthentication: Bool { isWired && wiredAuth != .web }
    var usesWebPortal: Bool { portalEnabled && !usesSystemAuthentication }
    var connectionLabel: String { isWired ? "有线 · \(wiredAuth.title)" : "Wi-Fi" }
    func matchesNetwork(currentSSID: String?, wiredAvailable: Bool) -> Bool {
        isWired ? wiredAvailable : currentSSID == ssid
    }
    var joinMode: JoinMode = .open
    var wifiUsername = ""
    var portalEnabled = true
    var portalURL = ""
    var username = ""
    var serviceOption = ""
    var autoSubmit = true
    var automatic = false

    enum CodingKeys: String, CodingKey {
        case ssid, connectionMode, joinMode, wifiUsername, portalEnabled, portalURL, username
        case serviceOption, autoSubmit, automatic
        case wiredAuth, ethernetName, broadbandName, authenticationClient
    }
    init() {}
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        ssid = try values.decodeIfPresent(String.self, forKey: .ssid) ?? ""
        connectionMode = try values.decodeIfPresent(String.self, forKey: .connectionMode)
        wiredAuth = try values.decodeIfPresent(WiredAuth.self, forKey: .wiredAuth) ?? .web
        ethernetName = try values.decodeIfPresent(String.self, forKey: .ethernetName) ?? ""
        broadbandName = try values.decodeIfPresent(String.self, forKey: .broadbandName) ?? ""
        authenticationClient = try values.decodeIfPresent(String.self, forKey: .authenticationClient) ?? ""
        joinMode = try values.decodeIfPresent(JoinMode.self, forKey: .joinMode) ?? .open
        wifiUsername = try values.decodeIfPresent(String.self, forKey: .wifiUsername) ?? ""
        portalEnabled = try values.decodeIfPresent(Bool.self, forKey: .portalEnabled) ?? true
        portalURL = try values.decodeIfPresent(String.self, forKey: .portalURL) ?? ""
        username = try values.decodeIfPresent(String.self, forKey: .username) ?? ""
        serviceOption = try values.decodeIfPresent(String.self, forKey: .serviceOption) ?? ""
        autoSubmit = try values.decodeIfPresent(Bool.self, forKey: .autoSubmit) ?? true
        automatic = try values.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
    }

    static func empty(wired: Bool) -> CampusProfile {
        var result = CampusProfile()
        result.connectionMode = wired ? "wired" : "wifi"; result.ssid = ""; result.portalURL = ""
        return result
    }

    var validPortalURL: URL? {
        guard let url = URL(string: portalURL), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
    func validate() throws {
        guard connectionMode == nil || ["wifi", "wired"].contains(connectionMode!) else { throw AppError.message("请选择有线或 Wi-Fi 网络。") }
        guard isWired || !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppError.message("请填写校园 Wi-Fi 名称。") }
        guard isWired || ssid.utf8.count <= 32 else { throw AppError.message("Wi-Fi 名称最多为 32 字节；有线模式请留空。") }
        if !isWired && joinMode == .enterprise && wifiUsername.isEmpty { throw AppError.message("企业认证需要 Wi-Fi 用户名。") }
        if ethernetName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) { throw AppError.message("以太网接口名称无效。") }
        if isWired && wiredAuth == .pppoe && (broadbandName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || broadbandName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)) {
            throw AppError.message("请填写 macOS 中已配置的 PPPoE 服务名称。")
        }
        if isWired && wiredAuth == .client && (!authenticationClient.hasPrefix("/") || !authenticationClient.hasSuffix(".app")) {
            throw AppError.message("请选择已安装的学校认证客户端 .app 应用。")
        }
        if usesWebPortal && !portalURL.isEmpty && validPortalURL == nil { throw AppError.message("认证地址需要以 http:// 或 https:// 开头。") }
    }
}

enum DiagnosticInfo {
    static func error(_ error: Error) -> String {
        var result: [String] = []
        var current: NSError? = error as NSError
        while let value = current, result.count < 3 {
            result.append("\(String(reflecting: type(of: value))) domain=\(value.domain) code=\(value.code)")
            current = value.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result.joined(separator: " → ")
    }
    static func elapsed(_ started: TimeInterval) -> Int {
        Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
    }
    static func portalCode(_ value: String?) -> String {
        switch value {
        case "authenticated", "submitted", "already-submitted", "awaiting-authentication", "not-submitted",
            "waiting-ready", "waiting-submit", "waiting-agreement", "missing-fields", "missing-service",
            "missing-submit", "invalid-selector", "wrong-origin", "manual-required", "agreement-required",
            "service-required", "filled", "submission-unconfirmed", "authentication-request-failed": return value!
        case let result where PortalProblem.isAuthenticationRejected(result): return "authentication-rejected"
        case nil: return "no-result"
        default: return "unrecognized"
        }
    }
}

enum AppError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(text) = self { return text }; return nil }
}

struct Secrets: Codable, Equatable {
    var wifi = ""
    var portal = ""
}

struct LocalConfiguration: Codable {
    var profile: CampusProfile
    var credentials: [String: Secrets] = [:]
    var profiles: [String: CampusProfile] = [:]
    enum CodingKeys: String, CodingKey { case profile, credentials, profiles }
    init(profile: CampusProfile) { self.profile = profile }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        profile = try values.decode(CampusProfile.self, forKey: .profile)
        credentials = try values.decodeIfPresent([String: Secrets].self, forKey: .credentials) ?? [:]
        profiles = try values.decodeIfPresent([String: CampusProfile].self, forKey: .profiles) ?? [:]
    }
    var allProfiles: [String: CampusProfile] {
        var result = profiles
        result[profile.isWired ? "wired" : "wifi"] = profile
        return result
    }
}

struct ConnectionSettings: Equatable {
    var profile: CampusProfile
    var secrets: Secrets
}

struct ConnectionDrafts {
    private var entries: [String: ConnectionSettings] = [:]
    init(configuration: LocalConfiguration) {
        for (key, profile) in configuration.allProfiles {
            entries[key] = ConnectionSettings(profile: profile, secrets: configuration.credentials[profile.ssid] ?? Secrets())
        }
    }
    mutating func remember(profile: CampusProfile, secrets: Secrets) {
        entries[profile.isWired ? "wired" : "wifi"] = ConnectionSettings(profile: profile, secrets: secrets)
    }
    func settings(wired: Bool) -> ConnectionSettings {
        let key = wired ? "wired" : "wifi"
        var entry = entries[key] ?? ConnectionSettings(profile: .empty(wired: wired), secrets: Secrets())
        entry.profile.connectionMode = key
        return entry
    }
}

enum LocalStore {
    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CampusConnect", isDirectory: true)
    }
    static func load(directory: URL = directory) throws -> LocalConfiguration {
        let file = directory.appendingPathComponent("configuration.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            let legacy = UserDefaults.standard.data(forKey: "campus.profile")
                .flatMap { try? JSONDecoder().decode(CampusProfile.self, from: $0) } ?? CampusProfile.empty(wired: false)
            return LocalConfiguration(profile: legacy)
        }
        return try JSONDecoder().decode(LocalConfiguration.self, from: Data(contentsOf: file))
    }
    static func read(_ ssid: String, _ kind: String, directory: URL = directory) throws -> String {
        let secrets = try load(directory: directory).credentials[ssid] ?? Secrets()
        return kind == "wifi" ? secrets.wifi : secrets.portal
    }
    static func save(profile: CampusProfile, secrets: Secrets? = nil, updateBackup: Bool = false, backup: ConnectionSettings? = nil, directory: URL = directory) throws {
        var configuration = try load(directory: directory)
        configuration.profiles = configuration.allProfiles
        configuration.profiles[profile.isWired ? "wired" : "wifi"] = profile
        if updateBackup {
            configuration.profiles["wifi-backup"] = backup?.profile
            if let backup { configuration.credentials[backup.profile.ssid] = backup.secrets }
        }
        configuration.profile = profile
        if let secrets { configuration.credentials[profile.ssid] = secrets }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(configuration)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let file = directory.appendingPathComponent("configuration.json")
        try data.write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

enum AutomaticNetworkWork { case stopped, otherNetwork, findTarget, checkInternet }

struct AutoPolicy {
    static let checkInterval: TimeInterval = 5
    static func backgroundWork(enabled: Bool, wired: Bool, target: String, current: String?) -> AutomaticNetworkWork {
        if !enabled || (!wired && target.isEmpty) { return .stopped }
        if wired || current == target { return .checkInternet }
        return current == nil || current?.isEmpty == true ? .findTarget : .otherNetwork
    }
    var lastAttempt = Date.distantPast
    func shouldJoin(enabled: Bool, target: String, current: String?, visible: [String], busy: Bool, now: Date) -> Bool {
        enabled && !target.isEmpty && (current == nil || current?.isEmpty == true) && visible.contains(target) && !busy && now.timeIntervalSince(lastAttempt) >= Self.checkInterval
    }
    func shouldPrepareWired(enabled: Bool, needed: Bool, busy: Bool, now: Date) -> Bool {
        enabled && needed && !busy && now.timeIntervalSince(lastAttempt) >= 60
    }
    mutating func begin(at date: Date) { lastAttempt = date }
    mutating func reset() { lastAttempt = .distantPast }
}

enum InternetStatus: String { case online, unavailable }
struct PortalRecovery {
    private(set) var failures = 0
    private(set) var attempts = 0
    private(set) var lastAttempt = Date.distantPast
    private(set) var state: InternetStatus = .unavailable
    var retryDelay: TimeInterval { AutoPolicy.checkInterval }
    mutating func observe(_ result: InternetStatus) {
        if result == .online { reset(); state = .online }
        else { state = result; failures = min(2, failures + 1) }
    }
    func shouldAuthenticate(enabled: Bool, portalEnabled: Bool, now: Date) -> Bool {
        enabled && portalEnabled && state != .online && ((attempts == 0 && failures == 0) || failures >= 1)
            && now.timeIntervalSince(lastAttempt) >= retryDelay
    }
    mutating func begin(at now: Date) { lastAttempt = now; attempts = min(4, attempts + 1) }
    mutating func reset() { self = PortalRecovery() }
}

enum PortalFillRetry {
    static let maxAttempts = 200
    static let delay: TimeInterval = 0.15
    static func shouldRetry(result: String?, scriptFailed: Bool, attempt: Int) -> Bool {
        if !scriptFailed && result == "missing-service" { return attempt < 80 }
        return attempt < maxAttempts && (scriptFailed || ["waiting-ready", "waiting-submit", "waiting-agreement", "wrong-origin", "missing-fields", "missing-submit", "missing-service"].contains(result ?? ""))
    }
}

enum PortalScript {
    static func atCurrentPage(profile: CampusProfile, url: URL) throws -> CampusProfile {
        guard origin(url) != nil, url.user == nil, url.password == nil else {
            throw AppError.message("当前页面不是有效的 HTTP/HTTPS 认证页。")
        }
        var result = profile
        result.portalURL = url.absoluteString
        return result
    }
    static func loginFormProbe(profile: CampusProfile, normalAccount:Bool = false) throws -> String {
        let config = try json(["origin": profile.validPortalURL.flatMap(origin) ?? "", "passwordSelector": "",
                               "requireNormalAccount": normalAccount])
        let probe = try resource("PortalFormProbe").replacingOccurrences(of: "/*PROBE*/", with: config)
        return try inContext(probe, profile: profile, fallback: "false")
    }
    static func serviceFailure(profile: CampusProfile) throws -> String {
        try inContext("window.__campusServiceFailure || 'missing-service'", profile: profile)
    }
    static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host?.lowercased() else { return nil }
        let port = url.port
        let defaultPort = scheme == "https" ? 443 : 80
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(formattedHost)\(port != nil && port != defaultPort ? ":\(port!)" : "")"
    }
    private static let resources: [String: String] = {
        let names = ["PortalTemplate", "PortalContext", "PortalAccount", "PortalAgreements", "PortalCaptcha",
                     "PortalGportal", "PortalExport", "PortalRailwayNotice", "PortalFormProbe", "PortalCaptchaProbe"]
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return Dictionary(uniqueKeysWithValues: names.compactMap { name in
            var locations = [Bundle.main.url(forResource: name, withExtension: "js")].compactMap { $0 }
            if Bundle.main.bundleURL.pathExtension != "app" {
                locations += [source, source.appendingPathComponent("../../Windows/source")].map { $0.appendingPathComponent(name + ".js") }
            }
            guard let text = locations.lazy.compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first else { return nil }
            return (name, text)
        })
    }()
    static func resource(_ name: String) throws -> String {
        guard let text = resources[name] else { throw AppError.message("缺少认证资源 " + name) }
        return text
    }
    static func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]), as: UTF8.self)
    }
    static func inContext(_ script: String, profile: CampusProfile, fallback: String = "'missing-fields'") throws -> String {
        guard let url = profile.validPortalURL, let origin = origin(url) else { throw AppError.message("认证地址无效。") }
        return try resource("PortalContext").replacingOccurrences(of: "/*CONTEXT_ORIGIN*/", with: json(origin))
            .replacingOccurrences(of: "/*CONTEXT_FALLBACK*/", with: fallback)
            .replacingOccurrences(of: "/*CONTEXT_PASSWORD_SELECTOR*/", with: "\"\"")
            .replacingOccurrences(of: "/*CONTEXT_SCRIPT*/", with: script)
    }
    static func build(profile: CampusProfile, password: String, statusOnly: Bool = false, drcomOnly: Bool = false, normalAccount: Bool = false) throws -> String {
        guard let url = profile.validPortalURL, let origin = origin(url) else { throw AppError.message("请先保存认证地址。") }
        let payload: [String: Any] = ["origin": origin, "username": statusOnly ? "" : profile.username, "password": statusOnly ? "" : password,
            "serviceOption": profile.serviceOption, "userSelector": "", "passwordSelector": "", "submitSelector": "",
            "submit": profile.autoSubmit, "confirmSubmit": true, "statusOnly": statusOnly, "drcomOnly": drcomOnly, "requireNormalAccount": normalAccount]
        var script = try resource("PortalTemplate")
        for (marker, name) in [("ACCOUNT","PortalAccount"), ("GPORTAL","PortalGportal"), ("CAPTCHA","PortalCaptcha"), ("AGREEMENTS","PortalAgreements")] {
            script = try script.replacingOccurrences(of: "/*CAMPUS_" + marker + "*/", with: resource(name))
        }
        return try inContext(script.replacingOccurrences(of: "/*CAMPUS_CONFIG*/", with: json(payload)), profile: profile, fallback: "'wrong-origin'")
    }
}
