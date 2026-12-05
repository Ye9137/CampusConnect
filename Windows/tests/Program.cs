using CampusConnect;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Xml.Linq;

var checks = 0;
void Expect(bool condition, string message) { checks++; if (!condition) throw new Exception("FAIL: " + message); }
void Invalid(CampusProfile profile) {
    try { profile.Validate(); } catch (InvalidOperationException) { checks++; return; }
    throw new Exception("Invalid profile accepted.");
}
PortalRedirectTests.Run(Expect);
if (args.Length == 2 && args[0] == "--drcom-fixture") {
    var drcom = new CampusProfile { PortalUrl = "http://drcom.test/", Username = "fixture-user", AutoSubmit = true };
    var popup = drcom with { PortalUrl = "http://drcom.test:9002/In0" };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        fill = PortalScript.Build(drcom, "fixture-secret"),
        manual = PortalScript.Build(drcom with { AutoSubmit = false }, "fixture-secret"),
        status = PortalScript.Build(drcom, "", statusOnly: true),
        popup = PortalScript.Build(popup, "", statusOnly: true),
        popupFill = PortalScript.Build(popup, "fixture-secret"),
        probe = PortalScript.LoginFormProbe(drcom)
    }));
    Console.WriteLine("PASS: Dr.COM fixture generated from production embedded resources."); return;
}
Expect(PortalProblem.AuthenticationMessage("authentication-rejected:DRCOM_3").Contains("Msg=3"), "Dr.COM rejection preserves numeric school code");
foreach (var target in new[] { "http://drcom.test:9002/In0", "http://drcom.test:9002/0" })
    Expect(DrcomPortal.IsStatusPopup("http://drcom.test/", target), "same gateway cross-port status popup is kept separate");
foreach (var target in new[] { "http://other.test:9002/In0", "http://drcom.test:9002/F.htm", "http://drcom.test:9002/login", "http://drcom.test:9003/In0", "http://user:secret@drcom.test:9002/In0" })
    Expect(!DrcomPortal.IsStatusPopup("http://drcom.test/", target), "only known credential-free Dr.COM status popups are classified");
var loadGate = new PortalProblemGate();
Expect(loadGate.Report("load-failed", loadDetail: "学校认证服务器返回 HTTP 404。")?.Summary.Contains("HTTP 404") == true,
    "navigation guidance retains the concrete HTTP error");
loadGate.Reset();
Expect(loadGate.Report("load-failed", loadDetail: "认证页加载失败（WebView2：RedirectFailed）。")?.Summary.Contains("RedirectFailed") == true,
    "navigation guidance retains the concrete WebView2 error");
Expect(PortalProblem.IsAuthenticationRejected("authentication-rejected:E20027"), "school error identifier is a rejection");
Expect(PortalProblem.AuthenticationMessage("authentication-rejected:E20027").Contains("E20027"), "school error identifier remains visible");
Expect(!PortalProblem.AuthenticationMessage("authentication-rejected:dummy-password").Contains("dummy-password"), "untrusted message is excluded");
Expect(!PortalProblem.AuthenticationMessage("authentication-rejected:E20027\n").Contains("E20027"), "invalid error identifier is excluded");
var noticeGate = new PortalProblemGate();
foreach (var code in new[] { "service-control-missing", "service-option-missing", "service-selection-failed" }) {
    var guideGate = new PortalProblemGate();
    var problem = guideGate.Report(code, "中国移动\n");
    Expect(problem?.SettingsField == "serviceOption" && problem.Steps.Count == 4, "service failure offers four steps and targets operator input");
    Expect(problem!.Summary.Contains("中国移动") && !problem.Summary.Contains("中国移动\n"), "guide shows sanitized service name without raw control characters");
    Expect(PortalProblem.ServiceCode(code) == code, "service reason is preserved");
}
Expect(PortalProblem.ServiceCode("untrusted-code") == "missing-service", "unknown browser diagnostic falls back to generic service mismatch");
foreach (var normal in new[] { "authenticated", "filled", "submitted", "manual-required", "waiting-submit", "captcha-required" })
    Expect(noticeGate.Report(normal) is null, "normal and pending authentication never shows an error popup");
var serviceProblem = noticeGate.Report("missing-service");
Expect(serviceProblem is not null && serviceProblem.Advice.Contains("请清空设置中的") && serviceProblem.Advice.Contains("无法自动填写信息"), "operator mismatch explains how to clear an unnecessary setting");
Expect(noticeGate.Report("missing-service") is null && noticeGate.Report("load-failed") is null, "one popup per authentication attempt even if multiple callbacks report failures");
noticeGate.Reset();
Expect(noticeGate.Current is null, "stop or successful authentication clears a queued error");
Expect(noticeGate.Report("load-failed")?.Advice.Contains("认证地址") == true, "a new attempt can report a fresh load error with address advice");
foreach (var code in new[] { "wrong-origin", "service-required", "authentication-rejected", "missing-credentials", "missing-submit", "agreement-required", "waiting-ready", "submission-unconfirmed", "missing-fields", "script-failed" }) {
    noticeGate.Reset();
    var problem = noticeGate.Report(code);
    Expect(problem is not null && problem.Title.Length > 0 && problem.Summary.Length > 0 && problem.Advice.Length > 0, "terminal failure provides concrete guidance: " + code);
}
Expect(!DesktopBridge.ControlsBusy(true, true), "background poll keeps every control usable");
Expect(!DesktopBridge.ControlsBusy(false, false), "idle controls remain usable");
Expect(DesktopBridge.ControlsBusy(true, false), "explicit scan and connect retain the operation lock");
if (args.Length == 2 && args[0] == "--xju-fixture") {
    var xjuProfile = new CampusProfile { PortalUrl = "http://xju.test/account", Username = "fixture-user", AutoSubmit = true, ServiceOption = "中国联通" };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        fill = PortalScript.Build(xjuProfile, "fixture-secret"),
        manual = PortalScript.Build(xjuProfile with { AutoSubmit = false }, "fixture-secret"),
        noService = PortalScript.Build(xjuProfile with { ServiceOption = "" }, "fixture-secret"),
        wrongService = PortalScript.Build(xjuProfile with { ServiceOption = "中国移动" }, "fixture-secret"),
        wrongOrigin = PortalScript.Build(xjuProfile with { PortalUrl = "http://foreign.test" }, "fixture-secret"),
        commit = PortalScript.InContext(xjuProfile, "window.__campusCaptcha?.commit(window.__campusCaptcha.ticket, 'aB7Z') ?? 'captcha-stale'", "'captcha-stale'")
    }));
    Console.WriteLine("PASS: XJU fixture generated from production embedded resources."); return;
}
if (args.Length == 2 && args[0] == "--submit-id-fixture") {
    var submitIdProfile = new CampusProfile { PortalUrl = "http://submit-id.test/login", Username = "fixture-user", AutoSubmit = true };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        fill = PortalScript.Build(submitIdProfile, "fixture-secret"),
        manual = PortalScript.Build(submitIdProfile with { AutoSubmit = false }, "fixture-secret"),
        captcha = PortalScript.BuildCaptchaProbe(submitIdProfile),
        commit = PortalScript.InContext(submitIdProfile, "window.__campusCaptcha?.commit(window.__campusCaptcha.ticket, 'aB7Z') ?? 'captcha-stale'", "'captcha-stale'")
    }));
    Console.WriteLine("PASS: submit-ID fixture generated from production embedded resources."); return;
}
if (args.Length == 3 && args[0] == "--school-portal-fixture") {
    var schoolProfile = new CampusProfile { PortalUrl = args[1], Username = "fixture-user", AutoSubmit = true };
    File.WriteAllText(args[2], JsonSerializer.Serialize(new {
        fill = PortalScript.Build(schoolProfile, "fixture-password"),
        manual = PortalScript.Build(schoolProfile with { AutoSubmit = false }, "fixture-password")
    }));
    return;
}
if (args.Length == 2 && args[0] == "--srun-pro-fixture") {
    var srun = new CampusProfile { PortalUrl = "http://srun.test/srun_portal_pc", Username = "fixture-user", AutoSubmit = true };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        fill = PortalScript.Build(srun, "fixture-secret"),
        manual = PortalScript.Build(srun with { AutoSubmit = false }, "fixture-secret"),
        carrier = PortalScript.Build(srun with { ServiceOption = "中国移动" }, "fixture-secret"),
        status = PortalScript.Build(srun, "", statusOnly: true),
        probe = PortalScript.LoginFormProbe(srun),
        afterRedirect = PortalScript.Build(PortalScript.AtCurrentPage(srun, "http://srun.test/srun_portal_success"), "", statusOnly: true)
    }));
    Console.WriteLine("PASS: SRun Pro fixture generated from production embedded resources."); return;
}
if (args.Length == 2 && args[0] == "--gportal-fixture") {
    var gportalProfile = new CampusProfile { PortalUrl = "http://gportal.test/gportal/web/index?fixture=1", Username = "fixture-user", AutoSubmit = true };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        fill = PortalScript.Build(gportalProfile, "fixture-secret"),
        manual = PortalScript.Build(gportalProfile with { AutoSubmit = false }, "fixture-secret"),
        status = PortalScript.Build(gportalProfile, "", statusOnly: true)
    }));
    Console.WriteLine("PASS: Gportal fixture generated from production embedded resources."); return;
}
if (args.Length == 2 && args[0] == "--browser-policy-fixture") {
    File.WriteAllText(args[1], JsonSerializer.Serialize(new { profileName = PortalBrowserPolicy.ProfileName, arguments = PortalBrowserPolicy.Arguments.Split(' ', StringSplitOptions.RemoveEmptyEntries) }));
    Console.WriteLine("PASS: browser policy fixture generated from production options."); return;
}
if (args.Length == 2 && args[0] == "--frame-fixture") {
    var frameProfile = new CampusProfile { PortalUrl = "http://portal.test", Username = "dummy-user", AutoSubmit = true };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        probe = PortalScript.LoginFormProbe(frameProfile),
        fill = PortalScript.Build(frameProfile, "dummy-password"),
        manual = PortalScript.Build(frameProfile with { AutoSubmit = false }, "dummy-password"),
        status = PortalScript.Build(frameProfile, "", statusOnly: true),
        captcha = PortalScript.BuildCaptchaProbe(frameProfile),
        read = PortalScript.InContext(frameProfile, "JSON.stringify(window.__campusCaptcha?.read() ?? null)", "null"),
        commit = PortalScript.InContext(frameProfile, "window.__campusCaptcha?.commit(window.__campusCaptcha.ticket, 'aB7Z12') ?? 'captcha-stale'", "'captcha-stale'")
    }));
    Console.WriteLine("PASS: generated frame fixture from embedded resources.");
    return;
}
if (args.Length == 2 && args[0] == "--redirect-fixture") {
    var landing = PortalRedirectTests.LandingProfile(Expect);
    var entry = landing with { PortalUrl = "http://1.1.1.1" };
    File.WriteAllText(args[1], JsonSerializer.Serialize(new {
        finalUrl = landing.PortalUrl,
        probe = PortalScript.LoginFormProbe(landing),
        entryProbe = PortalScript.LoginFormProbe(entry),
        fill = PortalScript.Build(landing, "fixture-password"),
        wrongOriginFill = PortalScript.Build(entry, "fixture-password"),
        reboundProbe = PortalScript.LoginFormProbe(PortalScript.AtCurrentPage(landing, "http://other.test/login")),
        reboundFill = PortalScript.Build(PortalScript.AtCurrentPage(landing, "http://other.test/login"), "fixture-password")
    }));
    Console.WriteLine($"PASS: {checks} redirect checks; browser fixture generated.");
    return;
}
var legacyWifi = new CampusProfile { Ssid = "University-Custom", Username = "wifi-user", PortalUrl = "https://wifi.test/login", ServiceOption = "无线服务" };
var modeWired = legacyWifi with { ConnectionMode = "wired", Ssid = "", Username = "wired-user", PortalUrl = "https://wired.test/login", WiredAuth = "dot1x" };
var legacyConfig = new ConnectionConfiguration(legacyWifi, "protected-wifi");
var modeConfig = legacyConfig.WithActive(modeWired, "protected-wired");
var modeReload = JsonSerializer.Deserialize<ConnectionConfiguration>(JsonSerializer.Serialize(modeConfig))!;
Expect(modeReload.Profile == modeWired, "active wired profile survives restart");
Expect(modeReload.AllProfiles()["wifi"] == new StoredConnection(legacyWifi, "protected-wifi"), "legacy Wi-Fi details and protected password migrated");
Expect(modeReload.AllProfiles()["wired"] == new StoredConnection(modeWired, "protected-wired"), "wired details saved independently");
Expect(modeReload.WithActive(legacyWifi, "updated-wifi").AllProfiles()["wired"].ProtectedPassword == "protected-wired", "saving Wi-Fi preserves wired password");
var backupWifi = legacyWifi with { Ssid = "Backup-Campus", PortalUrl = "https://backup.test/login", Username = "backup-user" };
var backupEntry = new StoredConnection(backupWifi, "protected-backup");
Expect(!modeReload.AllProfiles().ContainsKey(ConnectionConfiguration.BackupWifiKey), "legacy configurations have no automatic backup");
var twoNetworks = modeReload.WithActive(legacyWifi, "protected-primary").WithBackupWifi(backupEntry);
var reloadedNetworks = JsonSerializer.Deserialize<ConnectionConfiguration>(JsonSerializer.Serialize(twoNetworks))!;
Expect(reloadedNetworks.Profile == legacyWifi && reloadedNetworks.ProtectedPassword == "protected-primary", "backup does not replace active Wi-Fi settings");
Expect(reloadedNetworks.AllProfiles()[ConnectionConfiguration.BackupWifiKey] == backupEntry, "backup settings and separate protected password survive restart");
Expect(reloadedNetworks.WithActive(modeWired, "wired-again").AllProfiles()[ConnectionConfiguration.BackupWifiKey] == backupEntry, "wired saves retain the backup Wi-Fi");
Expect(!reloadedNetworks.WithBackupWifi(null).AllProfiles().ContainsKey(ConnectionConfiguration.BackupWifiKey), "clearing the backup removes its stored credentials");
Expect(AutoPolicy.WifiCandidates(legacyWifi, backupWifi, [backupWifi.Ssid, legacyWifi.Ssid]).SequenceEqual([legacyWifi, backupWifi]), "stronger or earlier detected backup does not outrank the primary");
Expect(AutoPolicy.WifiCandidates(legacyWifi, backupWifi, [backupWifi.Ssid]).SequenceEqual([backupWifi]), "use backup when primary is absent");
Expect(!AutoPolicy.WifiCandidates(legacyWifi, null, [backupWifi.Ssid]).Any(), "no implicit backup after a legacy upgrade");
Expect(AutoPolicy.BackgroundWork(true, false, legacyWifi.Ssid, backupWifi.Ssid, backupWifi.Ssid) == AutomaticNetworkWork.CheckInternet, "connected backup stays in use even if the primary comes back");
Expect(AutoPolicy.BackgroundWork(true, false, legacyWifi.Ssid, "Unrelated", backupWifi.Ssid) == AutomaticNetworkWork.OtherNetwork, "backup does not override a user's other Wi-Fi");
Expect(AutoPolicy.BackgroundWork(true, false, legacyWifi.Ssid, null, backupWifi.Ssid) == AutomaticNetworkWork.FindTarget, "disconnected Wi-Fi checks both configured candidates");
var blankWifi = ConnectionConfiguration.Empty(false);
Expect(!blankWifi.IsWired && blankWifi.Ssid == "" && blankWifi.PortalUrl == "", "new Wi-Fi mode stays blank without school defaults");
Invalid(blankWifi);
Expect(ConnectionConfiguration.Empty(true).IsWired, "new wired mode has explicit selection");
Invalid(legacyWifi with { ConnectionMode = "invalid" });
foreach (var empty in new[] { new CampusProfile(), JsonSerializer.Deserialize<CampusProfile>("{}")!, ConnectionConfiguration.Empty(false), ConnectionConfiguration.Empty(true) }) {
    Expect(new[] { empty.Ssid, empty.PortalUrl, empty.Username, empty.ServiceOption, empty.EthernetName, empty.BroadbandName, empty.AuthenticationClient }.All(string.IsNullOrEmpty), "all editable fields default to blank, including missing legacy values");
    Expect(!empty.Automatic, "blank configuration never starts automatic connections");
}
var profile = new CampusProfile { Ssid = "HNPI-STU", PortalUrl = "http://192.168.0.123" }; profile.Validate();
Expect(profile.ServiceOption == "", "service selection defaults to blank");
var serviceProfile = JsonSerializer.Deserialize<CampusProfile>(JsonSerializer.Serialize(profile with { ServiceOption = "联通接入服务" }))!;
Expect(serviceProfile.ServiceOption == "联通接入服务", "service selection survives configuration round trip");
Expect(!profile.Automatic, "automation off for first launch");

// Previous API/browser selections are ignored on upgrade, preserving the web form settings.
foreach (var oldMethod in new[] { "direct", "browser" }) {
    var legacy = JsonSerializer.Deserialize<CampusProfile>(JsonSerializer.Serialize(new {
        Ssid = "HNPI-STU", Username = "kept-account", PortalUrl = "http://192.0.2.1/eportal/",
        LoginMethod = oldMethod, ServiceName = "legacy-service", AutoSubmit = false,
        Automatic = true, UserSelector = "#username", PasswordSelector = "#pwd"
    }))!;
    legacy.Validate();
    Expect(legacy.Username == "kept-account" && legacy.PortalUrl == "http://192.0.2.1/eportal/", "upgrade preserves account and portal");
    Expect(legacy.Automatic && !legacy.AutoSubmit, "upgrade preserves automation and submit preference");
    using var migrated = JsonDocument.Parse(JsonSerializer.Serialize(legacy));
    Expect(!migrated.RootElement.TryGetProperty("UserSelector", out _) && !migrated.RootElement.TryGetProperty("PasswordSelector", out _) && !migrated.RootElement.TryGetProperty("SubmitSelector", out _), "saving drops removed selector settings");
    Expect(!migrated.RootElement.TryGetProperty("LoginMethod", out _) && !migrated.RootElement.TryGetProperty("ServiceName", out _), "saving drops obsolete API settings");
    Expect(PortalScript.Build(legacy, "dummy-secret").Contains("dummy-secret"), "upgraded configuration builds browser authentication script");
}

var wired = profile with { Ssid = "" };
wired.Validate();
Expect(wired.IsWired, "blank SSID selects wired mode");
Expect((profile with { Ssid = "  " }).IsWired, "whitespace selects wired mode");
Expect(!profile.IsWired, "legacy configured SSID remains Wi-Fi mode");
Expect(wired.MatchesNetwork(null, true), "wired authentication works without a Wi-Fi adapter");
Expect(!wired.MatchesNetwork("HNPI-STU", false), "Wi-Fi cannot stand in for unplugged Ethernet");
Expect(!profile.MatchesNetwork("Other", true), "Ethernet cannot bypass configured Wi-Fi SSID");
Expect(profile.MatchesNetwork("HNPI-STU", false), "configured Wi-Fi works without Ethernet");
var reloadedWired = JsonSerializer.Deserialize<CampusProfile>(JsonSerializer.Serialize(wired))!;
Expect(reloadedWired.IsWired && reloadedWired.Ssid == "", "wired mode survives config reload");
Invalid(wired with { PortalUrl = "javascript:alert(1)" });
Invalid(wired with { PortalUrl = "http://user:secret@example.com" });
foreach (var type in new[] { System.Net.NetworkInformation.NetworkInterfaceType.Ethernet,
    System.Net.NetworkInformation.NetworkInterfaceType.GigabitEthernet }) {
    Expect(CampusNetwork.IsWiredInterface(type, System.Net.NetworkInformation.OperationalStatus.Up), "Ethernet link recognized");
    Expect(!CampusNetwork.IsWiredInterface(type, System.Net.NetworkInformation.OperationalStatus.Down), "unplugged Ethernet rejected");
}
foreach (var type in new[] { System.Net.NetworkInformation.NetworkInterfaceType.Wireless80211,
    System.Net.NetworkInformation.NetworkInterfaceType.Loopback, System.Net.NetworkInformation.NetworkInterfaceType.Tunnel })
    Expect(!CampusNetwork.IsWiredInterface(type, System.Net.NetworkInformation.OperationalStatus.Up), "non-Ethernet rejected");
// This call must work even on macOS, where Windows WLAN APIs cannot load.
_ = await CampusNetwork.IsAvailableAsync(wired);
// Each wired method bypasses WLAN and uses the chosen interface, even before an IP is assigned.
var fakeEthernet = Guid.NewGuid();
var wifiReads = 0; var wiredReads = 0;
Expect(await CampusNetwork.IsAvailableAsync(wired, () => { wiredReads++; return fakeEthernet; }, _ => { wifiReads++; throw new Exception("WLAN must not load"); }), "wired branch works without WLAN");
Expect(wifiReads == 0 && wiredReads == 1, "wired does not read Wi-Fi");
Expect(!await CampusNetwork.IsAvailableAsync(wired, () => null, _ => Task.FromResult<string?>("HNPI-STU")), "active Wi-Fi cannot replace missing Ethernet");
Expect(await CampusNetwork.IsAvailableAsync(profile, () => throw new Exception("wrong branch"), _ => Task.FromResult<string?>("HNPI-STU")), "Wi-Fi ignores wired interfaces");
var linkA = new NetworkLink(fakeEthernet, "Ethernet A", System.Net.NetworkInformation.NetworkInterfaceType.Ethernet, System.Net.NetworkInformation.OperationalStatus.Up);
var linkB = linkA with { Id = Guid.NewGuid(), Name = "Ethernet B" };
Expect(CampusNetwork.SelectEthernet("Ethernet B", [linkA, linkB])?.Id == linkB.Id, "exact selected Ethernet interface");
Expect(CampusNetwork.SelectEthernet("Missing", [linkA]) is null, "missing interface cannot fall back to another network");
Expect(CampusNetwork.SelectEthernet("", [linkA])?.Id == fakeEthernet, "link detected without a DHCP address");
Expect(CampusNetwork.SelectEthernet("", [linkA with { Status = System.Net.NetworkInformation.OperationalStatus.Down }]) is null, "unplugged link rejected");
var pppLink = linkA with { Type = System.Net.NetworkInformation.NetworkInterfaceType.Ppp, Name = "School broadband" };
Expect(CampusNetwork.SelectPpp("School broadband", [pppLink]) is not null, "matching dial-up interface recognized");
Expect(CampusNetwork.SelectPpp("Other", [pppLink]) is null, "other VPN or dial-up interface cannot replace selected PPPoE");
var entries = WiredAuthentication.ParsePhonebook("[VPN]\nType=2\n[School broadband]\nType=5\n[拨号]\nType=1\n", "/test/rasphone.pbk");
Expect(entries.Count == 1 && entries[0].Name == "School broadband", "only broadband phonebook entries selectable");
var dialProfile = wired with { WiredAuth = "pppoe", BroadbandName = "School broadband", Username = "never-a-command-argument", PortalUrl = "unused" };
dialProfile.Validate();
Expect(dialProfile.UsesSystemAuthentication && !dialProfile.UsesWebPortal, "PPPoE does not require portal credentials");
var dialCommand = WiredAuthentication.BuildCommand(dialProfile, "Ethernet A", entries, "/system");
Expect(Path.GetFileName(dialCommand.Executable) == "rasdial.exe", "PPPoE invokes Windows dialer");
Expect(dialCommand.Arguments.SequenceEqual(new[] { "School broadband", "/PHONEBOOK:/test/rasphone.pbk" }), "dialer receives only existing profile and phonebook path");
Expect(!string.Join(" ", dialCommand.Arguments).Contains(dialProfile.Username), "no credential in command arguments");
var dot1x = wired with { WiredAuth = "dot1x", EthernetName = "Campus Ethernet & 2", PortalUrl = "unused" };
dot1x.Validate();
var dotCommand = WiredAuthentication.BuildCommand(dot1x, dot1x.EthernetName, [], "/system");
Expect(dotCommand.Arguments.SequenceEqual(new[] { "lan", "reconnect", "interface=Campus Ethernet & 2" }), "802.1X targets only selected interface as one argument");
try { WiredAuthentication.BuildCommand(dot1x, "", [], "/system"); throw new Exception("reconnect-all accepted"); } catch (InvalidOperationException) { checks++; }
try { WiredAuthentication.BuildCommand(dialProfile with { BroadbandName = "VPN" }, "", entries, "/system"); throw new Exception("VPN accepted as PPPoE"); } catch (InvalidOperationException) { checks++; }
foreach (var method in new[] { "web", "pppoe", "dot1x", "client" }) {
    var configured = wired with { WiredAuth = method, BroadbandName = "School broadband", AuthenticationClient = @"C:\School\client.exe" };
    configured.Validate();
    var reload = JsonSerializer.Deserialize<CampusProfile>(JsonSerializer.Serialize(configured))!;
    Expect(reload.WiredAuth == method && reload.IsWired, "wired method persists");
}
Invalid(wired with { WiredAuth = "unknown" });
Invalid(wired with { WiredAuth = "pppoe" });
Invalid(wired with { WiredAuth = "client", AuthenticationClient = "https://example.com" });
Invalid(profile with { Ssid = new string('网', 11) });
Invalid(profile with { PortalUrl = "javascript:alert(1)" });
Invalid(profile with { PortalUrl = "https://user:secret@example.com" });
Expect(CampusProfile.Origin("http://EXAMPLE.com:80/a") == "http://example.com", "default port normalization");
Expect(CampusProfile.Origin("https://example.com:8443/a") == "https://example.com:8443", "port retained");
Expect(CampusProfile.Origin("http://[::1]/") == "http://[::1]", "IPv6 origin");
Expect(AutoPolicy.NetworkCheckIntervalMilliseconds == 5000 && AutoPolicy.InternetCheckInterval == TimeSpan.FromSeconds(5), "five second recovery and reachability cadence");
foreach (var current in new string?[] { null, "Other", "Target" }) {
    Expect(AutoPolicy.BackgroundWork(false, false, "Target", current) == AutomaticNetworkWork.Stopped, "disabled mode permits no background work");
}
Expect(AutoPolicy.BackgroundWork(false, true, "", null) == AutomaticNetworkWork.Stopped, "wired background stops when disabled");
Expect(AutoPolicy.BackgroundWork(true, false, "Target", "Other") == AutomaticNetworkWork.OtherNetwork, "other Wi-Fi skips scans and reachability checks");
Expect(AutoPolicy.BackgroundWork(true, false, "Target", "Target") == AutomaticNetworkWork.CheckInternet, "target network checks internet");
Expect(AutoPolicy.BackgroundWork(true, false, "Target", null) == AutomaticNetworkWork.FindTarget, "disconnected mode rediscovers target");
Expect(AutoPolicy.BackgroundWork(true, false, "", null) == AutomaticNetworkWork.Stopped, "blank target cannot initiate background work");
var policy = new AutoPolicy(); var now = DateTimeOffset.UtcNow;
Expect(!policy.ShouldJoin(true, "", null, [""], false, now), "wired mode never joins a Wi-Fi network");
Expect(policy.ShouldPrepareWired(true, true, false, now), "system authentication starts immediately");
Expect(!policy.ShouldPrepareWired(false, true, false, now), "pause prevents system authentication");
Expect(!policy.ShouldPrepareWired(true, true, true, now), "no overlapping system authentication");
Expect(!policy.ShouldPrepareWired(true, false, false, now), "online connection is not repeatedly authenticated");
Expect(!policy.ShouldJoin(true, "HNPI-STU", "Home", ["HNPI-STU"], false, now), "other Wi-Fi never triggers automatic switching");
Expect(policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], false, now), "disconnected target can reconnect");
Expect(!policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU-fake"], false, now), "exact SSID");
Expect(!policy.ShouldJoin(false, "HNPI-STU", null, ["HNPI-STU"], false, now), "pause");
Expect(!policy.ShouldJoin(true, "HNPI-STU", "HNPI-STU", ["HNPI-STU"], false, now), "already connected");
Expect(!policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], true, now), "busy guard");
policy.Begin(now);
Expect(!policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], false, now.AddMilliseconds(4999)), "no Wi-Fi retry before five seconds");
Expect(policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], false, now.AddSeconds(5)), "Wi-Fi retry at five seconds");
Expect(!policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], true, now.AddSeconds(5)), "five-second polling does not overlap a join");
Expect(!policy.ShouldJoin(true, "HNPI-STU", null, [], false, now.AddSeconds(5)), "startup waits for target to appear");
Expect(!policy.ShouldPrepareWired(true, true, false, now.AddSeconds(59)), "system authentication keeps its cooldown");
Expect(policy.ShouldPrepareWired(true, true, false, now.AddSeconds(60)), "system authentication retries at sixty seconds");
for (var i = 1; i <= 1000; i++) {
    var retryAt = now.AddSeconds(i * 5);
    Expect(policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], false, retryAt), "Wi-Fi retries without a failure limit");
    policy.Begin(retryAt);
}
policy.Reset(); Expect(policy.ShouldJoin(true, "HNPI-STU", null, ["HNPI-STU"], false, now), "reset allows immediate connection");
var special = "校<&\"园";
var xml = XDocument.Parse(WifiService.OpenProfileXml(special));
XNamespace ns = "http://www.microsoft.com/networking/WLAN/profile/v1";
Expect(xml.Descendants(ns + "SSID").Single().Element(ns + "name")!.Value == special, "SSID XML escaping");
Expect(xml.Root!.Element(ns + "connectionMode")!.Value == "manual", "OS cannot autoconnect behind pause toggle");
Expect(Marshal.SizeOf<WifiService.Ssid>() == 36, "native SSID ABI");
Expect(Marshal.SizeOf<WifiService.InterfaceInfo>() == 532, "native interface ABI");
Expect(Marshal.SizeOf<WifiService.AvailableNetwork>() == 628, "native network ABI");
Expect(Marshal.SizeOf<WifiService.Association>() == 68, "native association ABI");
Expect(Marshal.SizeOf<WifiService.ConnectionAttributes>() == 604, "native connection ABI");
var secret = "test'\\\"\n</script>";
var script = PortalScript.Build(profile with { Username = secret, ServiceOption = secret }, secret);
var payload = script.Split("const cfg = ")[1].Split(';')[0];
using var json = JsonDocument.Parse(payload);
Expect(json.RootElement.GetProperty("password").GetString() == secret, "credential JSON escaping");
Expect(json.RootElement.GetProperty("serviceOption").GetString() == secret, "service option JSON escaping");
Expect(!script.Contains("/*CAMPUS_CONFIG*/"), "embedded resource substituted");
Expect(!script.Contains("/*CAMPUS_AGREEMENTS*/") && script.Contains("__campusAgreementAttempts"), "Windows agreement resource injected into generated script");
Expect(!script.Contains("/*CAMPUS_CAPTCHA*/") && script.Contains("captcha-required"), "Windows captcha resource injected into generated script");
var probe = PortalScript.BuildCaptchaProbe(profile with { PortalUrl = "http://portal.test", Username = "not-in-probe" });
Expect(!probe.Contains("/*CAPTCHA*/") && probe.Contains("captcha-required"), "standalone captcha probe embeds helper");
Expect(!probe.Contains("not-in-probe") && !probe.Contains(secret), "standalone captcha probe contains no saved credentials");
var imageScript = PortalScript.BuildCaptchaImage(profile with { PortalUrl = "http://portal.test" }, "fixture-image");
Expect(!imageScript.Contains("/*RESPONSE*/") && !imageScript.Contains(secret), "response image bridge excludes saved credentials");
await CaptchaResponseTests.RunAsync(Expect);
foreach (var code in new[] { "aB7Z", "1234", "abcd", "ABCD" }) {
    Expect(CaptchaInput.IsValid(code, 4, false), "manual alphanumeric CAPTCHA preserves case");
    Expect(code.All(c => CaptchaInput.Allows(c, false)), "typed alphanumeric CAPTCHA allowed");
}
foreach (var code in new[] { "", "abc", "abcde", "ab 7", "中文12", "ＡB12", "ab-7", "ab\n7" })
    Expect(!CaptchaInput.IsValid(code, 4, false), "invalid pasted CAPTCHA rejected");
Expect(CaptchaInput.IsValid("aB7Z", 0, false), "unspecified length accepts letters");
Expect(!CaptchaInput.IsValid(new string('a', 13), 0, false), "CAPTCHA length bounded");
Expect(CaptchaInput.IsValid("1234", 4, true) && !CaptchaInput.IsValid("aB7Z", 4, true), "explicit numeric page constraint retained");
if (args.Length >= 1) { Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(args[0]))!); File.WriteAllText(args[0], script); }
if (args.Length >= 2) { Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(args[1]))!); File.WriteAllText(args[1], probe); }
if (args.Length >= 3) { Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(args[2]))!); File.WriteAllText(args[2], imageScript); }
if (args.Length >= 4) {
    foreach (var file in Directory.EnumerateFiles(args[3], "*.json")) {
        using var response = File.OpenRead(file);
        Expect(await PortalCaptchaResponse.ReadAsync(response) is not null, "local image-only response replay accepted");
    }
}

Expect(DesktopBridge.IsTrustedSource("https://campusconnect-ui.invalid/"), "trust exact embedded UI");
Expect(!DesktopBridge.IsTrustedSource("http://campusconnect-ui.invalid/"), "reject insecure UI origin");
Expect(!DesktopBridge.IsTrustedSource("https://campusconnect-ui.invalid.evil/"), "reject lookalike host");
Expect(!DesktopBridge.IsTrustedSource("https://campusconnect-ui.invalid/?redirect=school"), "reject extra UI URL");
Expect(!DesktopBridge.IsTrustedSource("http://192.168.0.123/"), "school page cannot issue native UI commands");
Expect(!DesktopBridge.IsTrustedSource(null), "missing message origin rejected");
using var rect = JsonDocument.Parse("""{"x":244,"y":220,"width":792,"height":476,"viewportWidth":1060,"viewportHeight":760}""");
var scaled = DesktopBridge.ScaleBounds(rect.RootElement, 1325, 950);
Expect(scaled == (305, 275, 990, 595), "portal bounds scale to Windows 125 percent DPI");
using var invalidRect = JsonDocument.Parse("""{"x":-10,"y":0,"width":100,"height":100,"viewportWidth":1060,"viewportHeight":760}""");
Expect(DesktopBridge.ScaleBounds(invalidRect.RootElement, 1060, 760) is null, "reject offscreen browser bounds");
using var missingRect = JsonDocument.Parse("{}");
Expect(DesktopBridge.ScaleBounds(missingRect.RootElement, 1060, 760) is null, "reject missing browser bounds");

if (OperatingSystem.IsWindows()) {
    // Use an isolated HKCU key: tests must never enable the real logon application.
    var testKey = @"Software\CampusConnect.StartupTests\" + Guid.NewGuid().ToString("N");
    try {
        var startup = new StartupRegistration(@"C:\含空格 Test\CampusConnect.exe", testKey);
        Expect(!startup.IsEnabled(), "startup defaults off");
        startup.SetEnabled(true);
        using (var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(testKey))
            Expect((string?)key!.GetValue(StartupRegistration.ValueName) == "\"C:\\含空格 Test\\CampusConnect.exe\" --startup", "quoted startup path and tray flag");
        Expect(startup.IsEnabled(), "startup enabled");
        startup.SetEnabled(true);
        startup.SetEnabled(false);
        startup.SetEnabled(false);
        Expect(!startup.IsEnabled(), "startup removed idempotently");
        using (var key = Microsoft.Win32.Registry.CurrentUser.CreateSubKey(testKey)) key.SetValue("OtherApp", "unchanged");
        startup.SetEnabled(true); startup.SetEnabled(false);
        using (var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(testKey))
            Expect((string?)key!.GetValue("OtherApp") == "unchanged", "preserve unrelated startup entries");
        try { new StartupRegistration(new string('x', 261), testKey).SetEnabled(true); throw new Exception("Long path accepted"); }
        catch (InvalidOperationException) { checks++; }
    } finally { if (OperatingSystem.IsWindows()) Microsoft.Win32.Registry.CurrentUser.DeleteSubKeyTree(testKey, false); }
} else Console.WriteLine("SKIP: Windows startup registry integration (requires Windows).");

// Transient failure policy and the full background retry gate.
foreach (var code in new[] { "load-temporary", "authentication-timeout", "result-check-interrupted", "authentication-request-failed", "waiting-ready", "script-failed" }) {
    var decision = PortalRetryPolicy.AfterFailure(code, true, true, now);
    var retry = new PortalRecovery(); retry.Observe(InternetStatus.Unavailable);
    Expect(!decision.RequiresInteraction && decision.RetryNotBefore == now.AddSeconds(5), "transient failure schedules recovery: " + code);
    Expect(!retry.ShouldAuthenticate(true, true, now.AddSeconds(4), decision.RequiresInteraction, false, decision.RetryNotBefore), "cooldown begins at failure, not original login: " + code);
    Expect(retry.ShouldAuthenticate(true, true, now.AddSeconds(5), decision.RequiresInteraction, false, decision.RetryNotBefore), "same-network recovery unblocks after failure: " + code);
    Expect(!retry.ShouldAuthenticate(true, true, now.AddSeconds(5), decision.RequiresInteraction, true, decision.RetryNotBefore), "in-flight requests are never overlapped");
    Expect(PortalRetryPolicy.AfterFailure(code, false, true, now).RequiresInteraction, "pause remains paused");
    Expect(PortalRetryPolicy.AfterFailure(code, true, false, now).RequiresInteraction, "manual submit stays manual");
}
foreach (var code in new[] { "authentication-rejected", "missing-credentials", "service-required", "agreement-required", "submission-unconfirmed", "wrong-origin", "load-failed", "missing-fields", "unknown" }) {
    var decision = PortalRetryPolicy.AfterFailure(code, true, true, now);
    Expect(decision.RequiresInteraction && decision.RetryNotBefore is null, "manual blocker is never retried: " + code);
}
foreach (var http in new[] { 408, 429, 500, 502, 503, 504 }) Expect(PortalRetryPolicy.IsTemporaryNavigationFailure(http, "Unknown"), "temporary HTTP failure retries");
foreach (var http in new[] { 400, 401, 403, 404 }) Expect(!PortalRetryPolicy.IsTemporaryNavigationFailure(http, "Unknown"), "permanent HTTP/configuration failure requires attention");
foreach (var error in new[] { "ServerUnreachable", "Timeout", "ConnectionAborted", "ConnectionReset", "Disconnected", "CannotConnect", "HostNameNotResolved", "ErrorHttpInvalidServerResponse" }) Expect(PortalRetryPolicy.IsTemporaryNavigationFailure(0, error), "temporary network error retries");
Expect(PortalRetryPolicy.IsTemporaryNavigationFailure(200, "ConnectionReset"), "network failure after response headers remains retryable");
Expect(!PortalRetryPolicy.IsTemporaryNavigationFailure(404, "ConnectionReset"), "explicit bad endpoint is not hidden by a later connection error");
foreach (var error in new[] { "CertificateExpired", "CertificateIsInvalid", "ValidAuthenticationCredentialsRequired", "ValidProxyAuthenticationRequired", "RedirectFailed", "OperationCanceled", "Unknown" }) Expect(!PortalRetryPolicy.IsTemporaryNavigationFailure(0, error), "security/configuration failure is not retried");

// Regression: unchanged SSID must not latch a formerly successful authentication forever.
var recovery = new PortalRecovery();
Expect(recovery.ShouldAuthenticate(true, true, now), "first authentication starts before probes or timer ticks");
Expect(!recovery.ShouldAuthenticate(false, true, now), "startup respects pause");
Expect(!recovery.ShouldAuthenticate(true, false, now), "startup respects disabled portal");
recovery.Observe(InternetStatus.Online);
Expect(!recovery.ShouldAuthenticate(true, true, now), "online does not reauthenticate");
recovery.Observe(InternetStatus.Unavailable);
Expect(recovery.ShouldAuthenticate(true, true, now), "expired authentication on same SSID recovers");
recovery.Begin(now);
Expect(!recovery.ShouldAuthenticate(true, true, now.AddSeconds(4)), "no retry before five seconds");
Expect(recovery.ShouldAuthenticate(true, true, now.AddSeconds(5)), "retry after five seconds");
recovery.Begin(now.AddSeconds(5));
Expect(!recovery.ShouldAuthenticate(true, true, now.AddSeconds(9)), "second attempt respects five second cooldown");
Expect(recovery.ShouldAuthenticate(true, true, now.AddSeconds(10)), "second five second cooldown expires");
Expect(!recovery.ShouldAuthenticate(false, true, now.AddHours(1)), "pause prevents authentication");
Expect(!recovery.ShouldAuthenticate(true, false, now.AddHours(1)), "disabled portal prevents authentication");
recovery.Observe(InternetStatus.Online);
Expect(recovery.Attempts == 0 && !recovery.ShouldAuthenticate(true, true, now.AddHours(1)), "internet recovery resets attempts");
recovery.Observe(InternetStatus.Unavailable);
Expect(recovery.ShouldAuthenticate(true, true, now), "first failed ping triggers recovery");
recovery.Observe(InternetStatus.Unavailable);
Expect(recovery.ShouldAuthenticate(true, true, now), "repeated failures trigger recovery");
var authenticationTime = now;
for (var i = 0; i < 1000; i++) {
    Expect(recovery.ShouldAuthenticate(true, true, authenticationTime), "authentication retries indefinitely");
    recovery.Begin(authenticationTime);
    recovery.Observe(InternetStatus.Unavailable);
    authenticationTime += recovery.RetryDelay;
}
recovery.Reset();
Expect(recovery.ShouldAuthenticate(true, true, now), "new connection resets first authentication delay");
Expect(await Connectivity.CheckAsync(null) == InternetStatus.Unavailable, "missing campus adapter is offline");
Expect(await Connectivity.CheckWithPingAsync(() => Task.FromResult(System.Net.NetworkInformation.IPStatus.Success)) == InternetStatus.Online, "ICMP reply is online");
foreach (var status in new[] { System.Net.NetworkInformation.IPStatus.TimedOut, System.Net.NetworkInformation.IPStatus.DestinationHostUnreachable, System.Net.NetworkInformation.IPStatus.TtlExpired })
    Expect(await Connectivity.CheckWithPingAsync(() => Task.FromResult(status)) == InternetStatus.Unavailable, "non-success ICMP reply is offline");
Expect(await Connectivity.CheckWithPingAsync(() => throw new System.Net.NetworkInformation.PingException("fixture")) == InternetStatus.Unavailable, "ping error is offline");
Expect(await Connectivity.CheckWithPingAsync(() => throw new System.Net.Sockets.SocketException()) == InternetStatus.Unavailable, "DNS error is offline");
Expect(await Connectivity.CheckWithPingAsync(() => new TaskCompletionSource<System.Net.NetworkInformation.IPStatus>().Task, TimeSpan.FromMilliseconds(20)) == InternetStatus.Unavailable, "hung DNS/ping has a deadline");
// Regression from the supplied capture: ICMP succeeds while HTTP is redirected
// to a school login page and rad_user_info says not_online_error.
var probeAddress = new Uri("http://www.msftconnecttest.com/connecttest.txt");
var intercepted = Connectivity.ClassifyPortalResponse(307, probeAddress, new Uri("http://portal.test/"), "");
var captiveObservation = await Connectivity.CheckWithPortalAsync(
    () => Task.FromResult(System.Net.NetworkInformation.IPStatus.Success), () => Task.FromResult(intercepted));
Expect(captiveObservation.Status == InternetStatus.Unavailable && captiveObservation.Portal.PortalUrl == "http://portal.test/", "a pingable captive network never clears the login attempt");
var captiveRecovery = new PortalRecovery(); captiveRecovery.Observe(captiveObservation.Status);
Expect(captiveRecovery.ShouldAuthenticate(true, true, now), "ping-positive captive network still opens and fills the school page");
foreach (var redirectStatus in new[] { 301,302,303,307,308 })
    Expect(Connectivity.ClassifyPortalResponse(redirectStatus, probeAddress, new Uri("http://school.test:8080/entry?ticket=fixture"), "").PortalUrl == "http://school.test:8080/entry?ticket=fixture", "live portal retains port and query");
Expect(Connectivity.ClassifyPortalResponse(302, probeAddress, new Uri("/login", UriKind.Relative), "").PortalUrl == "http://www.msftconnecttest.com/login", "relative login redirect resolves against probe address");
Expect(Connectivity.ClassifyPortalResponse(200, probeAddress, null, "Microsoft Connect Test\r\n").State == PortalProbeState.Clear, "expected probe body is clear");
Expect(Connectivity.ClassifyPortalResponse(200, probeAddress, null, "<html>School login</html>").State == PortalProbeState.Captive, "HTTP 200 login replacement is captive");
Expect(Connectivity.ClassifyPortalResponse(511, probeAddress, null, "").State == PortalProbeState.Captive, "HTTP 511 is captive");
foreach (var code in new[] { 404,500,503 }) Expect(Connectivity.ClassifyPortalResponse(code, probeAddress, null, "").State == PortalProbeState.Unknown, "probe server outage is not invented as a captive portal");
foreach (var dest in new[] { "javascript:alert(1)", "file:///C:/login", "http://user:secret@school.test/" })
    Expect(Connectivity.ClassifyPortalResponse(302, probeAddress, new Uri(dest), "").PortalUrl is null, "only credential-free web entries are used");
var clearProbe = new PortalProbe(PortalProbeState.Clear);
var captiveFinding = Connectivity.DiagnosticFinding(new(InternetStatus.Unavailable, new(PortalProbeState.Captive)), true);
var icmpFinding = Connectivity.DiagnosticFinding(new(InternetStatus.Unavailable, clearProbe), true);
Expect(captiveFinding.Contains("认证拦截") && icmpFinding.Contains("ICMP 不通") && !icmpFinding.Contains("认证拦截"),
    "diagnostics distinguish captive HTTP from failed ICMP with working HTTP");
Expect((await Connectivity.CheckWithPortalAsync(() => Task.FromResult(System.Net.NetworkInformation.IPStatus.Success), () => Task.FromResult(clearProbe))).Status == InternetStatus.Online, "real ping and clear HTTP remain online");
Expect((await Connectivity.CheckWithPortalAsync(() => Task.FromResult(System.Net.NetworkInformation.IPStatus.TimedOut), () => Task.FromResult(clearProbe))).Status == InternetStatus.Unavailable, "existing failed-ping behavior is retained");
Expect((await Connectivity.CheckWithPortalAsync(() => Task.FromResult(System.Net.NetworkInformation.IPStatus.Success), () => throw new System.Net.Http.HttpRequestException("fixture"))).Status == InternetStatus.Online, "unreachable probe service alone does not reject good ping");
Expect((await Connectivity.CheckWithPortalAsync(() => Task.FromResult(System.Net.NetworkInformation.IPStatus.Success), () => new TaskCompletionSource<PortalProbe>().Task, TimeSpan.FromMilliseconds(20))).Status == InternetStatus.Online, "hung HTTP probe is bounded and does not freeze the UI");
// The supplied ePortal client refreshes the current network's URL from Baidu,
// then the configured gateway root. Exercise those responses without network I/O.
HttpResponseMessage EntryResponse(int status, string? location = null) {
    var response = new HttpResponseMessage((System.Net.HttpStatusCode)status);
    if (location is not null) response.Headers.Location = new Uri(location, UriKind.RelativeOrAbsolute);
    return response;
}
var staleEportal = "http://gateway.test:8080/eportal/index.jsp?t=wireless-v2&wlanuserip=192.0.2.10&ticket=old";
var freshWire = "http://gateway.test:8080/eportal/index.jsp?t=wire-v2&userip=192.0.2.20&ticket=new%2Bwire";
var freshWireless = "http://gateway.test:8080/eportal/index.jsp?t=wireless-v2&wlanuserip=192.0.2.30&ticket=new%2Bwifi";
var entryProbes = new List<string>();
var entryDiagnostics = new List<string>();
var diagnosticEntry = await Connectivity.DiscoverPortalEntryAsync(staleEportal, null, (request, _) =>
    request.RequestUri!.Host == "www.baidu.com"
        ? Task.FromException<HttpResponseMessage>(new HttpRequestException(HttpRequestError.NameResolutionError, "fixture-secret"))
        : Task.FromResult(EntryResponse(302, freshWire)), diagnostic: entryDiagnostics.Add);
Expect(diagnosticEntry == freshWire && entryDiagnostics.Count == 2 &&
    entryDiagnostics[0].Contains("httpError=NameResolutionError") &&
    entryDiagnostics[1].Contains("source=configured-gateway") && entryDiagnostics[1].Contains("status=302") &&
    entryDiagnostics.All(line => !line.Contains("fixture-secret") && !line.Contains("ticket=")),
    "DNS failure and successful gateway fallback leave distinct timestampable evidence with no portal tokens");
Task<HttpResponseMessage> CaptureEntryRequest(HttpRequestMessage request, CancellationToken token) {
    Expect(request.Method == HttpMethod.Get, "entry discovery uses only GET");
    Expect(request.Headers.Authorization is null && !request.Headers.Contains("Cookie"), "entry discovery adds no account or browser session credentials");
    Expect(request.RequestUri!.UserInfo.Length == 0 && request.RequestUri.Query.Length == 0, "entry probes omit saved session and user parameters");
    Expect(token.CanBeCanceled, "each entry probe has a cancellation deadline");
    entryProbes.Add(request.RequestUri.AbsoluteUri);
    return Task.FromResult(EntryResponse(200));
}
Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, freshWire, CaptureEntryRequest) == freshWire && entryProbes.Count == 0,
    "usable observed entry retains its port and query and avoids all extra probes");
var microsoftClear = Connectivity.ClassifyPortalResponse(200, probeAddress, null, "Microsoft Connect Test");
Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, microsoftClear.PortalUrl, async (request, token) => {
    using var ignored = await CaptureEntryRequest(request, token);
    return EntryResponse(302, freshWire);
}) == freshWire && entryProbes.SequenceEqual(new[] { "http://www.baidu.com/" }),
    "Baidu gateway redirect discovers the live wired entry when Microsoft is not intercepted");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, null, async (request, token) => {
    using var ignored = await CaptureEntryRequest(request, token);
    if (request.RequestUri!.Host == "www.baidu.com") throw new HttpRequestException("fixture: public probe unreachable");
    return EntryResponse(307, freshWire);
}) == freshWire && entryProbes.SequenceEqual(new[] { "http://www.baidu.com/", "http://gateway.test:8080/" }),
    "failed public probe falls back to the configured ePortal origin root without old wireless parameters");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, null, async (request, token) => {
    using var ignored = await CaptureEntryRequest(request, token);
    return request.RequestUri!.Host == "www.baidu.com" ? EntryResponse(200) :
        EntryResponse(302, "/eportal/index.jsp?t=wireless-v2&wlanuserip=192.0.2.30&ticket=new%2Bwifi");
}) == freshWireless, "relative gateway redirect retains fresh wireless parameters and the configured port");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, null, async (request, token) => {
    using var ignored = await CaptureEntryRequest(request, token);
    return request.RequestUri!.Host == "www.baidu.com" ? EntryResponse(302, "https://www.baidu.com/") : EntryResponse(302, freshWire);
}) == freshWire && entryProbes.SequenceEqual(new[] { "http://www.baidu.com/", "http://gateway.test:8080/" }),
    "public probe HTTP-to-HTTPS redirect is skipped and the gateway still supplies the fresh wired entry");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync("http://gateway.test:8080/a79.htm", "https://www.msn.cn/zh-cn", async (request, token) => {
    using var ignored = await CaptureEntryRequest(request, token);
    return request.RequestUri!.Host == "www.baidu.com" ? EntryResponse(200) : EntryResponse(302, "/login");
}) == "http://gateway.test:8080/login" && entryProbes.SequenceEqual(new[] { "http://www.baidu.com/", "http://gateway.test:8080/" }),
    "old railway status URL recovers a current gateway login redirect and ignores MSN");
foreach (var rejectedEntry in new[] {
    "http://gateway.test/eportal/index.jsp", "http://gateway.test/eportal/index.jsp?",
    "http://gateway.test/eportal/success.jsp?userIndex=fixture",
    "http://gateway.test/eportal/redirectortosuccess?userIndex=fixture",
    "http://gateway.test/EPORTAL/SUCCESS.JSP?userIndex=fixture",
    "javascript:alert(1)", "file:///C:/login", "http://user:secret@gateway.test/eportal/index.jsp?ticket=fixture",
    "http://gateway.test/srun_portal_success?ac_id=fixture",
    "http://gateway.test/srun_portal_success_mobile/",
    "http://gateway.test/a79.htm", "https://www.msn.cn/zh-cn", "https://www.msn.com/",
    "https://baidu.com/", "https://www.baidu.com/", "http://sub.baidu.com/landing",
    "https://www.BAIDU.COM./", "http://www.msftconnecttest.com/", "https://www.msftconnecttest.com/connecttest.txt",
    "http://msftconnecttest.com/redirect", "http://www.msftncsi.com/ncsi.txt",
    "http://gateway.test:9002/In0", "http://gateway.test:9002/0", "http://gateway.test/F.htm",
    "https://www.hao123.com/", "http://hao123.com/", "https://www.HAO123.COM./"
}) {
    entryProbes.Clear();
    Expect(!Connectivity.IsUsablePortalEntry(rejectedEntry), "success, parameter-free and unsafe observed entries are rejected");
    Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, rejectedEntry, async (request, token) => {
        using var ignored = await CaptureEntryRequest(request, token);
        return EntryResponse(302, rejectedEntry);
    }) is null && entryProbes.Count == 2, "rejected discovery responses never become the next login entry or stale fallback");
}
Expect(Connectivity.IsUsablePortalEntry("http://ordinary.test/login") &&
    Connectivity.IsUsablePortalEntry("http://baidu.com.school.test/login"), "only known probe domains are excluded, without broad third-party or substring filtering");
var freshSrun = "http://gateway.test/srun_portal_pc?ac_id=live&theme=pro";
var srunStatus = "http://gateway.test/srun_portal_success?ac_id=fixture";
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync(srunStatus, freshSrun, CaptureEntryRequest) == freshSrun && entryProbes.Count == 0,
    "fresh SRun login URL is used intact when a saved SRun status URL exists");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync("http://ordinary.test/login?ticket=old", null, CaptureEntryRequest) is null &&
    entryProbes.SequenceEqual(new[] { "http://www.baidu.com/" }), "ordinary school login does not trigger an unsolicited origin-root probe");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync("http://user:secret@gateway.test/eportal/index.jsp?ticket=old", null, CaptureEntryRequest) is null &&
    entryProbes.Count == 1, "credential-bearing saved addresses cannot trigger a root request");
entryProbes.Clear();
Expect(await Connectivity.DiscoverPortalEntryAsync(staleEportal, null, async (request, token) => {
    using var ignored = await CaptureEntryRequest(request, token);
    if (request.RequestUri!.Host == "www.baidu.com") return await new TaskCompletionSource<HttpResponseMessage>().Task;
    return EntryResponse(302, freshWire);
}, TimeSpan.FromMilliseconds(20)) == freshWire && entryProbes.Count == 2, "hung public discovery is bounded and continues to the gateway root");
Console.WriteLine($"PASS: {checks} checks (validation, ping, retry policy, native ABI, XML, credentials).");
