using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace CampusConnect;

internal sealed partial class MainForm : Form
{
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    private CampusProfile saved = ConnectionConfiguration.Empty(false);
    private string savedPassword = "";
    private UserConnection? backupWifi;
    private string? BackupSsid => backupWifi?.Profile.Ssid;
    private bool UsingBackupWifi => !saved.IsWired && BackupSsid is not null && currentSsid == BackupSsid;
    private CampusProfile ActiveProfile => UsingBackupWifi
        ? backupWifi!.Profile with { Automatic = saved.Automatic } : saved;
    private readonly AutoPolicy policy = new();
    private readonly PortalRecovery recovery = new();
    private readonly PortalController portal;
    private WebView2 shell = new() { Dock = DockStyle.Fill };
    private readonly System.Windows.Forms.Timer timer = new() { Interval = AutoPolicy.NetworkCheckIntervalMilliseconds };
    private readonly NotifyIcon tray;
    private readonly StartupRegistration startup = new(Application.ExecutablePath);
    private IReadOnlyList<WifiNetwork> networks = [];
    private string? currentSsid;
    private Guid? wiredInterface;
    private string[] ethernetAdapters = [], broadbandEntries = [];
    private CancellationTokenSource? wiredAttempt;
    private string status = "准备就绪";
    private string portalStatus = "连接校园网后，在这里完成上网认证。";
    private string page = "dashboard";
    private bool pageTransitioning;
    private bool shellDialogOpen;
    private string lastScan = "";
    private bool busy, joining, checking, exiting, uiReady, permissionNeeded, stateQueued;
    private bool backgroundRefreshing;
    private Task? backgroundRefreshTask;
    private string? lastStateJson;
    private Task<CoreWebView2Environment>? browserEnvironment;
    private Task<(CampusProfile Profile, string Password, UserConnection? Backup)>? configurationLoad;
    private bool? online;
    private string? detectedPortalUrl;
    private int detectedPortalGeneration = -1;
    private bool openingPortal;
    private int portalOpenSerial;
    private DateTimeOffset lastInternetCheck = DateTimeOffset.MinValue;
    private DateTimeOffset lastWifiScan = DateTimeOffset.MinValue;
    private int generation;
    private Rectangle portalBounds;
    private readonly string? verificationPath;

    public MainForm(string? verificationPath = null, bool startInTray = false)
    {
        this.verificationPath = verificationPath;
        portal = new(GetBrowserEnvironmentAsync);
        portal.Diagnostic += message => Trace("网页认证", message);
        Trace("应用", $"进程启动 tray={startInTray}");
        Text = "校园Wi-Fi小助手";
        AutoScaleMode = AutoScaleMode.Dpi;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.CenterScreen;
        if (startInTray) { WindowState = FormWindowState.Minimized; ShowInTaskbar = false; }
        Icon = System.Drawing.Icon.ExtractAssociatedIcon(Application.ExecutablePath) ?? SystemIcons.Application;
        Controls.Add(shell);
        portal.View.Dock = DockStyle.None;
        portal.View.Visible = false;
        Controls.Add(portal.View);
        var menu = new ContextMenuStrip();
        menu.Items.Add("打开主窗口", null, (_, _) => RestoreWindow());
        menu.Items.Add("刷新界面", null, (_, _) => RestoreWindow());
        menu.Items.Add("暂停自动连接", null, (_, _) => Pause());
        menu.Items.Add("导出日志", null, async (_, _) => { RestoreWindow(); await SafeAsync(ExportLogAsync); });
        menu.Items.Add("退出", null, (_, _) => { exiting = true; Close(); });
        tray = new NotifyIcon { Icon = Icon, Text = "校园Wi-Fi小助手", Visible = true, ContextMenuStrip = menu };
        tray.DoubleClick += (_, _) => RestoreWindow();
        FormClosing += (_, e) => {
            if (!exiting && e.CloseReason == CloseReason.UserClosing) {
                e.Cancel = true; Hide();
                if (verificationPath is null)
                    tray.ShowBalloonTip(2500, "校园Wi-Fi小助手", "程序保留在系统托盘，右键图标可暂停或退出。", ToolTipIcon.Info);
            }
        };
        FormClosed += (_, _) => {
            wiredAttempt?.Cancel();
            timer.Stop(); timer.Dispose(); tray.Dispose();
            portal.Stop(clearView: false);
            portal.View.Dispose(); shell.Dispose();
        };
        portal.Status += message => {
            if (portalStatus != message && message != "已经连接成功") Record(message);
            portalStatus = message; UpdatePortalVisibility(); PushState();
        };
        portal.AddressChanged += () => PushState();
        portal.Problem += problem => BeginInvoke((Action)(() => {
            if (IsDisposed || !ReferenceEquals(portal.CurrentProblem, problem)) return;
            RestoreWindow();
            Navigate("portal");
            using var guide = new PortalProblemDialog(problem, () => ReferenceEquals(portal.CurrentProblem, problem));
            portal.ProblemCleared += guide.Dismiss;
            try {
                if (guide.ShowDialog(this) == DialogResult.OK && ReferenceEquals(portal.CurrentProblem, problem)) {
                    Navigate("settings");
                    Post(new { kind = "guide", field = problem.SettingsField, backup = UsingBackupWifi });
                }
            } finally { portal.ProblemCleared -= guide.Dismiss; }
        }));
        portal.CaptchaRequired += () => { Navigate("portal"); };
        portal.Submitted += async () => {
            var expected = generation;
            await Task.Delay(1000);
            if (saved.Automatic && !IsDisposed && expected == generation) await SafeAsync(CheckInternetIfDueAsync);
        };
        timer.Tick += async (_, _) => {
            if (!saved.Automatic || busy || backgroundRefreshTask is { IsCompleted: false }) return;
            backgroundRefreshTask = SafeAsync(BackgroundTickAsync);
            await backgroundRefreshTask;
        };
        InitializeBrowserRecovery();
        Activated += (_, _) => { if (uiReady) PushStartup(); };
        Shown += async (_, _) => {
            if (startInTray) Hide();
            // Overlap disk/DPAPI work with the WebView2 runtime startup.
            configurationLoad = verificationPath is null ? Task.Run(LocalStore.Load) : Task.FromResult((ConnectionConfiguration.Empty(false), "", (UserConnection?)null));
            try { await InitializeShellAsync(); }
            catch (WebView2RuntimeNotFoundException) {
                MessageBox.Show(this, "缺少 Microsoft Edge WebView2 组件。请联网后重新运行安装程序，完成组件安装再打开应用。", Text, MessageBoxButtons.OK, MessageBoxIcon.Information);
                exiting = true; Close();
            }
            catch (Exception ex) {
                MessageBox.Show(this, "界面启动失败：" + ex.Message, Text, MessageBoxButtons.OK, MessageBoxIcon.Error);
                exiting = true; Close();
            }
        };
    }

    private Task<CoreWebView2Environment> GetBrowserEnvironmentAsync()
    {
        var dataDirectory = verificationPath is null
            ? Path.Combine(LocalStore.DirectoryPath, "WebView2")
            : Path.GetFullPath(verificationPath) + ".webview";
        Directory.CreateDirectory(dataDirectory);
        if (browserEnvironment is { IsFaulted: true } or { IsCanceled: true }) browserEnvironment = null;
        return browserEnvironment ??= CoreWebView2Environment.CreateAsync(null,
            dataDirectory, new CoreWebView2EnvironmentOptions(PortalBrowserPolicy.Arguments));
    }

    private async Task InitializeShellAsync()
    {
        var view = shell;
        var environment = await GetBrowserEnvironmentAsync();
        if (IsDisposed || view.IsDisposed || view != shell) return;
        var options = environment.CreateCoreWebView2ControllerOptions();
        options.IsInPrivateModeEnabled = true;
        await view.EnsureCoreWebView2Async(environment, options);
        if (IsDisposed || view.IsDisposed || view != shell) return;
        Trace("浏览器", $"应用界面 WebView2={environment.BrowserVersionString}");
        var core = view.CoreWebView2;
        core.Settings.AreHostObjectsAllowed = false;
        core.Settings.AreDevToolsEnabled = false;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.AreBrowserAcceleratorKeysEnabled = false;
        core.Settings.IsZoomControlEnabled = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.IsPasswordAutosaveEnabled = false;
        core.Settings.IsGeneralAutofillEnabled = false;
        core.Settings.IsWebMessageEnabled = true;
        core.NavigationStarting += (_, e) => { if (!DesktopBridge.IsTrustedSource(e.Uri)) e.Cancel = true; };
        core.NewWindowRequested += (_, e) => e.Handled = true;
        core.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
        core.DownloadStarting += (_, e) => e.Cancel = true;
        using var stream = typeof(MainForm).Assembly.GetManifestResourceStream("CampusConnect.Desktop.html")
            ?? throw new InvalidOperationException("缺少内置界面。");
        using var reader = new StreamReader(stream);
        var bytes = Encoding.UTF8.GetBytes(await reader.ReadToEndAsync());
        core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += (_, e) => {
            var trusted = DesktopBridge.IsTrustedSource(e.Request.Uri);
            e.Response = environment.CreateWebResourceResponse(
                new MemoryStream(trusted ? bytes : []), trusted ? 200 : 403, trusted ? "OK" : "Forbidden",
                "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff");
        };
        core.WebMessageReceived += async (_, e) => {
            // This bridge belongs ONLY to the embedded application UI, never the school browser.
            if (view != shell || !DesktopBridge.IsTrustedSource(e.Source) || e.WebMessageAsJson.Length > 65536) return;
            await SafeAsync(async () => {
                using var document = JsonDocument.Parse(e.WebMessageAsJson);
                await HandleCommandAsync(document.RootElement);
            });
        };
        core.ProcessFailed += (_, e) => {
            if (view == shell) OnShellProcessFailed(e.ProcessFailedKind);
        };
        core.Navigate(DesktopBridge.Uri);
    }

    private async Task HandleCommandAsync(JsonElement message)
    {
        if (!message.TryGetProperty("command", out var property)) return;
        var command = property.GetString();
        // Background reads leave controls usable. Honor a click after the active
        // read finishes instead of rejecting it as a competing scan/connection.
        if (command is "refresh" or "connect" or "save" ||
            command == "setAutomatic" && message.GetProperty("enabled").GetBoolean()) {
            if (backgroundRefreshing && backgroundRefreshTask is { IsCompleted: false } pending)
                await pending;
            if (IsDisposed || Disposing) return;
        }
        switch (command) {
            case "ready":
                if (uiReady) break;
                var firstReady = !configurationLoaded;
                try { if (firstReady && configurationLoad is not null) (saved, savedPassword, backupWifi) = await configurationLoad; }
                catch (Exception ex) { TraceError("配置读取失败", ex); Record("无法读取配置，请重新填写并保存：" + ex.Message, includeInDiagnostics: false); }
                if (firstReady) {
                    portal.CaptchaModelEnabled = verificationPath is null && LocalStore.IsCaptchaModelEnabled(LocalStore.DirectoryPath);
                    Trace("配置", $"载入 mode={saved.ConnectionMode ?? (saved.IsWired ? "wired" : "wifi")} wiredAuth={saved.WiredAuth} automatic={saved.Automatic} webPortal={saved.UsesWebPortal} autoSubmit={saved.AutoSubmit} backupConfigured={backupWifi is not null} captchaModel={portal.CaptchaModelEnabled}");
                }
                configurationLoaded = true;
                lastStateJson = null;
                uiReady = true; PushProfile(); PushStartup(); SendState();
                PushCaptchaModel();
                PushWindowState(force: true);
                Post(new { kind = "restore", page, snapshot = shellSnapshot });
                if (!firstReady) { UpdatePollingSchedule(); break; }
                if (verificationPath is not null) {
                    var result = await shell.CoreWebView2.ExecuteScriptAsync("JSON.stringify({pageCount:document.querySelectorAll('.nav button').length,title:document.title,passwordMasked:document.getElementById('password').type==='password',startupToggle:!!document.getElementById('startup'),byYe:document.querySelector('.author').textContent,windowControls:document.querySelectorAll('.cc-top .cc-window-button').length,viewportWidth:innerWidth,viewportHeight:innerHeight,nonCommercial:document.querySelector('.license-note').innerText.includes('禁止商用'),operatorHint:document.getElementById('service-help').textContent.includes('如果认证网页没有需要选择的选项，请不要填写，否则会导致无法自动填写信息。')})");
                    var snapshot = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(JsonSerializer.Deserialize<string>(result) ?? "{}") ?? [];
                    snapshot["windowWidth"] = JsonSerializer.SerializeToElement(Width);
                    snapshot["windowHeight"] = JsonSerializer.SerializeToElement(Height);
                    snapshot["windowDpi"] = JsonSerializer.SerializeToElement(DeviceDpi);
                    snapshot["borderless"] = JsonSerializer.SerializeToElement(FormBorderStyle == FormBorderStyle.None);
                    snapshot["clientWidth"] = JsonSerializer.SerializeToElement(ClientSize.Width);
                    snapshot["clientHeight"] = JsonSerializer.SerializeToElement(ClientSize.Height);
                    snapshot["mainWindowVisible"] = JsonSerializer.SerializeToElement(Visible);
                    snapshot["showInTaskbar"] = JsonSerializer.SerializeToElement(ShowInTaskbar);
                    if (Visible && WindowState == FormWindowState.Normal) {
                        var maximized = await VerifyWindowButtonAsync("windowMaximize", () => WindowState == FormWindowState.Maximized);
                        var restored = maximized && await VerifyWindowButtonAsync("windowMaximize", () => WindowState == FormWindowState.Normal);
                        var minimized = await VerifyWindowButtonAsync("windowMinimize", () => WindowState == FormWindowState.Minimized);
                        WindowState = FormWindowState.Normal;
                        var closedToTray = await VerifyWindowButtonAsync("windowClose", () => !Visible);
                        snapshot["windowButtonResults"] = JsonSerializer.SerializeToElement(new { maximized, restored, minimized, closedToTray });
                    }
                    File.WriteAllText(verificationPath, JsonSerializer.Serialize(snapshot));
                    exiting = true; Close(); return;
                }
                UpdatePollingSchedule();
                // Connect immediately from the WLAN cache when the target is already visible.
                if (saved.Automatic) await BackgroundTickAsync(); break;
            case "hydrated":
                shellReady?.TrySetResult(true);
                break;
            case "draft":
                if (uiReady && message.TryGetProperty("snapshot", out var snapshotData) && snapshotData.ValueKind == JsonValueKind.Object)
                    shellSnapshot = snapshotData.Clone();
                break;
            case "windowMinimize":
                WindowState = FormWindowState.Minimized;
                break;
            case "windowMaximize":
                ToggleMaximized();
                break;
            case "windowClose":
                Close();
                break;
            case "windowMove":
                MoveOrResizeWindow(message.TryGetProperty("edge", out var edge) ? edge.GetString() : null);
                break;
            case "page":
                var next = message.GetProperty("page").GetString();
                if (next is "dashboard" or "settings" or "portal") {
                    page = next;
                    pageTransitioning = message.TryGetProperty("transitioning", out var transition) && transition.ValueKind == JsonValueKind.True;
                    UpdatePortalVisibility();
                }
                break;
            case "copyFeedback":
                Clipboard.SetText("3325725312q");
                Post(new { kind = "feedbackCopied" });
                break;
            case "shellDialog":
                shellDialogOpen = message.GetProperty("open").GetBoolean();
                UpdatePortalVisibility();
                break;
            case "portalBounds":
                var requestedPage = message.GetProperty("page").GetString();
                if (requestedPage != page) break;
                var bounds = DesktopBridge.ScaleBounds(message, ClientSize.Width, ClientSize.Height);
                if (bounds is { } value) portalBounds = new(value.X, value.Y, value.Width, value.Height);
                UpdatePortalVisibility(); break;
            case "refresh": await RefreshAsync(); break;
            case "connect": await ManualConnectAsync(); break;
            case "save": SaveFromMessage(message); break;
            case "setAutomatic":
                if (!message.GetProperty("enabled").GetBoolean()) Pause();
                else SaveFromMessage(message, enable: true);
                break;
            case "openPortal": await OpenPortalAsync(); break;
            case "exportPortal": await ExportPortalAsync(); break;
            case "exportLog": await ExportLogAsync(); break;
            case "showCaptcha": await portal.ShowCaptchaAsync(); break;
            case "discoverPortal": await OpenPortalAsync(discover: true); break;
            case "stopPortal": StopAuthentication(); portalStatus = "认证已暂停。"; PushState(); UpdatePortalVisibility(); break;
            case "checkInternet": await CheckInternetAsync(false); break;
            case "adoptAddress":
                var url = portal.Address;
                if (CampusProfile.Origin(url) is null) throw new InvalidOperationException("当前没有可保存的认证网址。");
                if (Connectivity.IsPublicProbeHost(new Uri(url))) { Record("当前是公共探测页面，请在学校登录表单出现后保存地址。"); break; }
                if (DrcomPortal.IsUsageAddress(url) || Connectivity.IsSrunSuccessAddress(url)) { Record("当前显示已用时间和流量，请在登录前的页面保存认证地址。"); break; }
                Post(new { kind = "address", address = url, backup = UsingBackupWifi });
                Record("请确认网址属于学校，点击保存后生效。");
                break;
            case "setStartup":
                try {
                    startup.SetEnabled(message.GetProperty("enabled").GetBoolean());
                    Record(startup.IsEnabled() ? "开机自启已开启，登录 Windows 后在托盘运行。" : "开机自启已关闭。");
                } finally { PushStartup(); }
                break;
            case "setCaptchaModel":
                var enableModel = message.GetProperty("enabled").GetBoolean();
                try {
                    if (enableModel == portal.CaptchaModelEnabled) break;
                    LocalStore.SetCaptchaModelEnabled(LocalStore.DirectoryPath, enableModel);
                    portal.CaptchaModelEnabled = enableModel;
                    if (!enableModel) await CaptchaOcr.ReleaseModelAsync();
                    Trace("验证码", $"模型开关 enabled={enableModel}");
                    Record(enableModel ? "验证码模型已开启。" : "验证码模型已关闭，请手动输入验证码。");
                } finally { PushCaptchaModel(); }
                break;
            case "location": OpenSettings("ms-settings:privacy-location"); break;
            case "wifiSettings": OpenSettings("ms-settings:network-wifi"); break;
            case "ethernetSettings": OpenSettings("ms-settings:network-ethernet"); break;
            case "broadbandSettings": OpenSettings("ms-settings:network-dialup"); break;
            case "networkConnections": Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "control.exe")) { Arguments = "ncpa.cpl", UseShellExecute = true }); break;
            case "chooseAuthClient":
                using (var picker = new OpenFileDialog { Title = "选择学校认证客户端", Filter = "应用程序 (*.exe)|*.exe", CheckFileExists = true }) {
                    if (picker.ShowDialog(this) == DialogResult.OK) Post(new { kind = "authClient", path = picker.FileName });
                }
                break;
        }
    }

    private void UpdatePortalVisibility()
    {
        if (IsDisposed) return;
        var show = uiReady && page == "portal" && !pageTransitioning && !shellDialogOpen && portal.IsActive && portalBounds.Width > 0 && portalBounds.Height > 0;
        if (show) {
            if (portal.View.Bounds != portalBounds) portal.View.Bounds = portalBounds;
            if (!portal.View.Visible) portal.View.BringToFront();
        }
        if (portal.View.Visible != show) {
            portal.View.Visible = show;
            if (show) portal.ResumeView();
        }
    }
    private void Post(object message)
    {
        if (!uiReady || IsDisposed || Disposing) return;
        try {
            if (shell.CoreWebView2 is { } core && DesktopBridge.IsTrustedSource(core.Source))
                core.PostWebMessageAsJson(JsonSerializer.Serialize(message, JsonOptions));
        } catch (Exception ex) when (ex is InvalidOperationException or System.Runtime.InteropServices.COMException) {
            RequestShellRecovery();
        }
    }
    private void PushStartup()
    {
        try { Post(new { kind = "startup", enabled = startup.IsEnabled(), available = true }); }
        catch (Exception ex) { Post(new { kind = "startup", enabled = false, available = false, error = "无法读取启动项：" + ex.Message }); }
    }
    private void PushCaptchaModel() => Post(new { kind = "captchaModel", enabled = portal.CaptchaModelEnabled });
    private void PushProfile() => Post(new { kind = "profile", profile = saved, password = savedPassword,
        profiles = verificationPath is null ? LocalStore.LoadProfiles() : new Dictionary<string, UserConnection>() });
    private void PushState()
    {
        if (!uiReady || IsDisposed || Disposing || !IsHandleCreated || stateQueued) return;
        // Several updates in one command should render a single final snapshot.
        stateQueued = true;
        BeginInvoke((Action)(() => {
            stateQueued = false;
            if (!IsDisposed && !Disposing) SendState();
        }));
    }
    private void SendState()
    {
        var connectionLabel = saved.ConnectionLabel;
        var windowTitle = "校园Wi-Fi小助手 · " + connectionLabel;
        if (Text != windowTitle) Text = windowTitle;
        if (tray.Text != windowTitle) tray.Text = windowTitle;
        var active = ActiveProfile;
        var connected = active.MatchesNetwork(currentSsid, saved.IsWired && CampusNetwork.ReadWiredInterface(saved) is not null);
        var title = !saved.IsWired && string.IsNullOrWhiteSpace(saved.Ssid) ? "请先设置校园 Wi-Fi 名称" : saved.IsWired ? (connected ? (online == true ? "有线校园网已连接 · 可上网" : online == false ? "有线网络已连接 · 未联网" : "有线网络已连接 · 正在确认上网状态") : "有线网络未连接，请插好网线") : joining ? "正在连接校园网" : permissionNeeded ? "等待 Wi-Fi 访问授权" :
            connected ? (online == true ? "校园网已连接 · 可上网" : online == false ? "Wi-Fi 已连接 · 未联网" : "Wi-Fi 已连接 · 正在确认上网状态") :
            currentSsid is null ? "当前未连接 Wi-Fi" : "已连接 " + currentSsid;
        if (saved.IsWired && saved.UsesSystemAuthentication) title = joining ? "正在连接 · " + saved.ConnectionLabel
            : wiredInterface is null ? "有线网络未连接，请插好网线"
            : online == true && connected ? saved.ConnectionLabel + " · 可上网" : saved.ConnectionLabel + " · 等待认证或联网确认";
        if (UsingBackupWifi && connected) title = "备用 Wi-Fi " + currentSsid + (online == true ? " · 可上网" : online == false ? " · 未联网" : " · 正在确认上网状态");
        var message = new { kind = "state", state = new {
            target = saved.IsWired ? "有线网络" : saved.Ssid, backupTarget = saved.IsWired ? null : BackupSsid, wiredMode = saved.IsWired, currentSsid, campusConnected = connected, internetOnline = connected && online == true, connectionTitle = title,
            internetCheck = connected ? online : null, wiredAuth = saved.WiredAuth, connectionLabel = saved.ConnectionLabel, webPortalEnabled = active.UsesWebPortal,
            ethernetAdapters, broadbandEntries,
            automatic = saved.Automatic, busy = DesktopBridge.ControlsBusy(busy, backgroundRefreshing), permissionNeeded, lastScan, status,
            canExportPortal = portal.IsActive && CampusProfile.Origin(portal.Address) is not null, exportingPortal,
            portalStatus, portalAddress = portal.Address,
            networks = networks.DistinctBy(n => n.Ssid).Select(n => new { n.Ssid, n.Signal, n.Secure }).ToArray()
        }};
        var serialized = JsonSerializer.Serialize(message, JsonOptions);
        if (serialized == lastStateJson) return;
        lastStateJson = serialized;
        Post(message);
    }
    private void Navigate(string target) { page = target; UpdatePortalVisibility(); Post(new { kind = "page", page = target }); }
    private void SaveFromMessage(JsonElement message, bool? enable = null)
    {
        if (busy) { Record("正在扫描或连接，请稍候再保存。"); PushState(); return; }
        var draft = message.GetProperty("profile").Deserialize<CampusProfile>(JsonOptions)
            ?? throw new InvalidOperationException("设置无效。");
        draft = draft with { Ssid = draft.Ssid.Trim(), PortalUrl = draft.PortalUrl.Trim(), Username = draft.Username.Trim(),
            EthernetName = draft.EthernetName.Trim(), BroadbandName = draft.BroadbandName.Trim() };
        if (enable is not null) draft = draft with { Automatic = enable.Value };
        var secret = message.GetProperty("password").GetString() ?? "";
        draft.Validate();
        if (draft.Automatic && draft.UsesWebPortal && (draft.Username.Length == 0 || secret.Length == 0))
            throw new InvalidOperationException("请先填写上网账号和密码，再开启自动连接。");
        UserConnection? backup = null;
        if (!draft.IsWired && message.TryGetProperty("backup", out var backupData) && backupData.ValueKind == JsonValueKind.Object) {
            var candidate = backupData.GetProperty("profile").Deserialize<CampusProfile>(JsonOptions)
                ?? throw new InvalidOperationException("备用网络设置无效。");
            var backupProfile = candidate with { Ssid = candidate.Ssid.Trim(), ConnectionMode = "wifi", Automatic = false,
                PortalUrl = candidate.PortalUrl.Trim(), Username = candidate.Username.Trim(), ServiceOption = candidate.ServiceOption.Trim() };
            if (backupProfile.Ssid.Length > 0) {
                backupProfile.Validate();
                if (backupProfile.Ssid == draft.Ssid) throw new InvalidOperationException("主用和备用 Wi-Fi 名称必须不同。");
                var backupPassword = backupData.GetProperty("password").GetString() ?? "";
                if (draft.Automatic && backupProfile.UsesWebPortal && (backupProfile.Username.Length == 0 || backupPassword.Length == 0))
                    throw new InvalidOperationException("请填写备用网络的上网账号和密码，或关闭备用网络的网页认证。");
                backup = new(backupProfile, backupPassword);
            }
        }
        LocalStore.Save(draft, secret, backup, updateBackup: !draft.IsWired);
        if (!draft.IsWired) backupWifi = backup;
        wiredAttempt?.Cancel();
        generation++; saved = draft; savedPassword = secret; policy.Reset(); recovery.Reset(); online = null;
        UpdatePollingSchedule();
        currentSsid = null; wiredInterface = null; permissionNeeded = false; networks = [];
        StopAuthentication(); UpdatePortalVisibility(); shellSnapshot = null; PushProfile();
        Trace("配置", $"保存 mode={(saved.IsWired ? "wired" : "wifi")} wiredAuth={saved.WiredAuth} automatic={saved.Automatic} webPortal={saved.UsesWebPortal} autoSubmit={saved.AutoSubmit} backupConfigured={backupWifi is not null}");
        Record(saved.Automatic ? "设置已保存，自动连接已开启。" : "设置已保存。");
        if (saved.Automatic) _ = SafeAsync(BackgroundTickAsync);
    }
    private void Pause()
    {
        wiredAttempt?.Cancel();
        generation++; recovery.Reset(); saved = saved with { Automatic = false }; StopAuthentication(); UpdatePortalVisibility();
        UpdatePollingSchedule();
        try { LocalStore.Save(saved, savedPassword); Record("自动连接已暂停。"); }
        catch (Exception ex) { TraceError("配置写入失败", ex); Record("本次运行已暂停，但保存设置失败：" + ex.Message, includeInDiagnostics: false); }
    }
    private void Record(string message, bool includeInDiagnostics = true)
    {
        if (IsDisposed) return;
        if (includeInDiagnostics) AppendDiagnostic(message);
        status = message;
        PushState();
    }
    private async Task SafeAsync(Func<Task> action)
    {
        try { await action(); }
        catch (Exception ex) {
            if (ex.Message.Contains("定位", StringComparison.Ordinal)) permissionNeeded = true;
            TraceError("应用异常", ex);
            Record(ex.Message, includeInDiagnostics: false);
        }
    }
    private async Task BackgroundTickAsync()
    {
        if (!saved.Automatic || busy || joining || checking || IsDisposed) return;
        var active = saved; var expected = generation;
        var current = active.IsWired ? null : await WifiService.ReadCurrentAsync(active.Ssid, BackupSsid);
        if (!saved.Automatic || busy || joining || checking || expected != generation || IsDisposed) return;
        if (!active.IsWired) ObserveWifi(current);
        var work = AutoPolicy.BackgroundWork(saved.Automatic, active.IsWired, active.Ssid, current, BackupSsid);
        if (work == AutomaticNetworkWork.Stopped) return;
        if (work == AutomaticNetworkWork.OtherNetwork) {
            networks = [];
            if (status != "当前连接其他网络，自动连接已暂停。") Record("当前连接其他网络，自动连接已暂停。");
            return;
        }
        if (active.IsWired || work == AutomaticNetworkWork.FindTarget)
            await RefreshAsync(scan: !active.IsWired, waitForScan: false, background: true);
        else await CheckInternetIfDueAsync();
    }
    private void ObserveWifi(string? current)
    {
        if (currentSsid == current) return;
        currentSsid = current;
        Trace("无线", $"连接变化 active={WifiRole(current)}");
        generation++; recovery.Reset(); online = null;
        StopAuthentication(); UpdatePortalVisibility();
        Record(current is null ? "Wi-Fi 连接已断开。" : "当前连接：" + current);
    }
    private string WifiRole(string? ssid) => string.IsNullOrEmpty(ssid) ? "none" :
        ssid == saved.Ssid ? "primary" : ssid == BackupSsid ? "backup" : "other";

    private async Task RefreshAsync(bool scan = true, bool waitForScan = true, bool background = false)
    {
        if (busy || IsDisposed) return;
        busy = true; backgroundRefreshing = background;
        var started = Stopwatch.GetTimestamp();
        Trace("网络", $"刷新开始 scan={scan} waitForScan={waitForScan} background={background}");
        if (!background) PushState();
        try {
            await SafeAsync(async () => {
                var expected = generation;
                var choices = await Task.Run(() => (
                    Ethernet: CampusNetwork.ReadLinks().Where(n => CampusNetwork.IsWiredInterface(n.Type, System.Net.NetworkInformation.OperationalStatus.Up)).Select(n => n.Name).ToArray(),
                    Broadband: WiredAuthentication.ReadBroadbandEntries().Select(e => e.Name).ToArray()));
                if (IsDisposed || expected != generation) return;
                ethernetAdapters = choices.Ethernet; broadbandEntries = choices.Broadband;
                Trace("网络", $"系统接口枚举 ethernet={choices.Ethernet.Length} pppoeProfiles={choices.Broadband.Length}");
                if (saved.IsWired) {
                    RefreshWiredConnection();
                    if (wiredInterface is not null) await ConnectWiredAsync(manual: false);
                    return;
                }
                if (scan) lastWifiScan = DateTimeOffset.UtcNow;
                var snapshot = await WifiService.ReadSnapshotAsync(saved.Ssid, scan, waitForScan, BackupSsid);
                if (IsDisposed || expected != generation) return;
                Trace("无线", $"快照 networks={snapshot.Networks.Count} active={WifiRole(snapshot.Current)} scan={scan}");
                permissionNeeded = false; networks = snapshot.Networks; lastScan = DateTime.Now.ToString("HH:mm");
                ObserveWifi(snapshot.Current);
                if (!saved.Automatic) return;
                if (ActiveProfile.MatchesNetwork(snapshot.Current, false))
                    _ = SafeAsync(CheckInternetIfDueAsync);
                else if (string.IsNullOrEmpty(snapshot.Current) && policy.WifiRetryDue(DateTimeOffset.UtcNow))
                    await ConnectWifiAsync(snapshot, generation, manual: false);
                else if (!string.IsNullOrEmpty(snapshot.Current))
                    Record("当前连接其他网络，自动连接已暂停。");
            });
        } finally { Trace("网络", $"刷新结束 elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}"); backgroundRefreshing = false; busy = false; PushState(); }
    }
    private void RefreshWiredConnection()
    {
        var current = CampusNetwork.ReadPhysicalLink(saved)?.Id;
        permissionNeeded = false; currentSsid = null; networks = []; lastScan = DateTime.Now.ToString("HH:mm");
        if (wiredInterface != current) {
            Trace("有线", $"物理链路变化 connected={current is not null} method={saved.WiredAuth}");
            wiredInterface = current; generation++; recovery.Reset(); online = null;
            StopAuthentication(); UpdatePortalVisibility();
        }
        if (current is null) Record("有线网络未连接，请插好网线并在系统中启用以太网。");
    }
    private async Task ManualConnectAsync()
    {
        if (busy) { Record("正在扫描或连接，请稍候。"); return; }
        saved.Validate();
        busy = true; PushState();
        try {
            policy.Reset();
            if (saved.IsWired) {
                RefreshWiredConnection();
                if (wiredInterface is null) return;
                await ConnectWiredAsync(manual: true);
                return;
            }
            var expected = generation;
            Record("正在寻找已保存的校园 Wi-Fi…");
            var started = Stopwatch.GetTimestamp();
            var snapshot = await WifiService.ReadSnapshotAsync(saved.Ssid, alternate: BackupSsid);
            if (expected != generation || IsDisposed) return;
            Trace("无线", $"手动扫描 networks={snapshot.Networks.Count} active={WifiRole(snapshot.Current)} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}");
            permissionNeeded = false; networks = snapshot.Networks; lastScan = DateTime.Now.ToString("HH:mm");
            ObserveWifi(snapshot.Current);
            if (ActiveProfile.MatchesNetwork(snapshot.Current, false))
                await FinishWifiConnectionAsync(manual: true);
            else await ConnectWifiAsync(snapshot, generation, manual: true);
        } finally { busy = false; PushState(); }
    }
    private async Task ConnectWiredAsync(bool manual)
    {
        var expected = generation;
        var active = saved;
        if (active.UsesSystemAuthentication && (manual || policy.ShouldPrepareWired(active.Automatic, online != true, joining, DateTimeOffset.UtcNow))) {
            if (active.WiredAuth != "pppoe" || !await CampusNetwork.IsAvailableAsync(active)) {
                using var cancellation = new CancellationTokenSource();
                wiredAttempt = cancellation;
                joining = true; policy.Begin(DateTimeOffset.UtcNow); PushState();
                var started = Stopwatch.GetTimestamp();
                Trace("有线", $"系统认证开始 method={active.WiredAuth} manual={manual}");
                try {
                    Record("正在连接 · " + active.ConnectionLabel);
                    var result = await WiredAuthentication.ConnectAsync(active, CampusNetwork.ReadPhysicalLink(active)?.Name ?? "", cancellation.Token,
                        message => Trace("有线", message));
                    if (expected != generation || IsDisposed) return;
                    Trace("有线", $"系统认证命令完成 method={active.WiredAuth} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}");
                    Record(result);
                } catch (OperationCanceledException) { Trace("有线", "系统认证已取消"); return; }
                finally { if (wiredAttempt == cancellation) wiredAttempt = null; joining = false; PushState(); }
            }
        }
        if (expected != generation || IsDisposed) return;
        if (manual && active.UsesWebPortal) await OpenPortalAsync();
        if (manual) await CheckInternetAsync(false);
        else await CheckInternetIfDueAsync();
    }
    private async Task ConnectWifiAsync(WifiSnapshot snapshot, int expected, bool manual)
    {
        var candidates = AutoPolicy.WifiCandidates(saved, backupWifi?.Profile, snapshot.Networks.Select(network => network.Ssid)).ToArray();
        Trace("无线", $"连接规划 candidates={candidates.Length} manual={manual}");
        if (candidates.Length == 0) {
            var targets = BackupSsid is { } backup ? $"{saved.Ssid} 或 {backup}" : saved.Ssid;
            Record(manual ? $"未找到 {targets}，请刷新后重试。" : $"正在等待 {targets}，每 5 秒检查一次。");
            return;
        }
        policy.Begin(DateTimeOffset.UtcNow);
        joining = true; PushState();
        string? failure = null;
        try {
            foreach (var candidate in candidates) {
                if (expected != generation || IsDisposed) return;
                Record($"正在连接 {(candidate.Ssid == saved.Ssid ? "主用" : "备用")} Wi-Fi：{candidate.Ssid}…");
                var started = Stopwatch.GetTimestamp();
                Trace("无线", $"连接开始 target={WifiRole(candidate.Ssid)} savedProfile={candidate.UseSavedWifiProfile} allowSwitch={manual}");
                try {
                    await WifiService.JoinAsync(candidate, snapshot, allowSwitch: manual);
                } catch (Exception ex) when (ex is (InvalidOperationException or TimeoutException or System.ComponentModel.Win32Exception)
                    && !ex.Message.Contains("定位", StringComparison.Ordinal)) {
                    Trace("无线", $"连接失败 target={WifiRole(candidate.Ssid)} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds} {DiagnosticLog.ErrorDetails(ex)}");
                    if (expected != generation || IsDisposed) return;
                    failure = $"{candidate.Ssid}：{ex.Message}";
                    var current = await WifiService.ReadCurrentAsync(saved.Ssid, BackupSsid);
                    if (expected != generation || IsDisposed) return;
                    if (current == saved.Ssid || current == BackupSsid && BackupSsid is not null) {
                        ObserveWifi(current);
                        failure = null;
                        break;
                    }
                    if (!string.IsNullOrEmpty(current) && (!manual || current != snapshot.Current)) {
                        ObserveWifi(current);
                        Record("当前连接其他网络，自动连接已暂停。");
                        return;
                    }
                    continue;
                }
                if (expected != generation || IsDisposed) return;
                Trace("无线", $"连接确认 target={WifiRole(candidate.Ssid)} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}");
                ObserveWifi(candidate.Ssid);
                failure = null;
                break;
            }
        } finally { joining = false; PushState(); }
        if (failure is not null) {
            Record(saved.Automatic ? failure + " 将继续自动重试。" : failure, includeInDiagnostics: false);
            return;
        }
        await FinishWifiConnectionAsync(manual);
    }
    private async Task FinishWifiConnectionAsync(bool manual)
    {
        permissionNeeded = false;
        Record(UsingBackupWifi ? $"已连接备用 Wi-Fi：{currentSsid}，正在检查上网状态…" : "已连接校园 Wi-Fi，正在检查上网状态…");
        var expected = generation;
        if (manual && ActiveProfile.UsesWebPortal) await OpenPortalAsync();
        if (expected == generation && !IsDisposed) await CheckInternetAsync(!manual && saved.Automatic);
    }
    private Task CheckInternetIfDueAsync()
        => saved.Automatic && (online is null || DateTimeOffset.UtcNow - lastInternetCheck >= AutoPolicy.InternetCheckInterval)
            ? CheckInternetAsync(true) : Task.CompletedTask;

    private void UpdatePollingSchedule()
    {
        if (IsDisposed || Disposing || exiting) return;
        if (!configurationLoaded || !saved.Automatic) { timer.Stop(); return; }
        var interval = AutoPolicy.NetworkCheckIntervalMilliseconds;
        if (timer.Interval != interval) timer.Interval = interval;
        if (!timer.Enabled) timer.Start();
    }

    private async Task CheckInternetAsync(bool openIfOffline)
    {
        if (checking || (openIfOffline && !saved.Automatic)) return;
        checking = true;
        lastInternetCheck = DateTimeOffset.UtcNow;
        var expected = generation;
        var started = Stopwatch.GetTimestamp();
        try {
            var activeProfile = ActiveProfile;
            Trace("联网探测", $"开始 mode={(activeProfile.IsWired ? "wired" : WifiRole(activeProfile.Ssid))} webPortal={activeProfile.UsesWebPortal} allowReauth={openIfOffline}");
            var connected = await CampusNetwork.IsAvailableAsync(activeProfile);
            if (expected != generation || IsDisposed) return;
            if (!connected) {
                online = false; recovery.Observe(InternetStatus.Unavailable);
                portal.Stop(clearView: false);
                Record(activeProfile.IsWired ? activeProfile.WiredAuth == "pppoe" ? "PPPoE 尚未建立连接，请检查 Windows 宽带连接设置。" : "请先插好网线并启用有线网络。" : "请先连接校园 Wi-Fi。"); return;
            }
            var adapter = await CampusNetwork.ReadInterfaceAsync(activeProfile);
            if (expected != generation || IsDisposed) return;
            var observation = await Connectivity.InspectAsync(adapter, checkPortal: activeProfile.UsesWebPortal, diagnostic: TraceProbe);
            var result = observation.Status;
            if (expected != generation || IsDisposed) return;
            connected = await CampusNetwork.IsAvailableAsync(activeProfile);
            if (expected != generation || IsDisposed) return;
            if (!connected) {
                online = false; recovery.Observe(InternetStatus.Unavailable); portal.Stop(clearView: false);
                Record("校园网络连接已变化，等待重新连接。"); return;
            }
            if (activeProfile.Automatic && activeProfile.AutoSubmit && activeProfile.UsesWebPortal &&
                await portal.ObserveSchoolLogoutAsync()) result = InternetStatus.Unavailable;
            if (expected != generation || IsDisposed) return;
            online = result == InternetStatus.Online;
            Trace("联网探测", $"结果 internet={result} portal={observation.Portal.State} entryDetected={observation.Portal.PortalUrl is not null} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}");
            Trace("诊断结论", Connectivity.DiagnosticFinding(observation, activeProfile.UsesWebPortal));
            if (result != observation.Status) Trace("诊断结论", "学校状态窗口报告已注销，已按认证失效处理。");
            detectedPortalUrl = observation.Portal.PortalUrl;
            detectedPortalGeneration = generation;
            recovery.Observe(result);
            if (result == InternetStatus.Online) { portal.ConfirmInternetAccess(); status = ""; }
            else portal.ReportInternetUnavailable();
            if (result != InternetStatus.Online) Record(observation.Portal.State == PortalProbeState.Captive
                ? "当前网络仍要求网页认证，正在等待或继续校园登录。" : "未连接成功，等待恢复校园网络。");
            if (recovery.ShouldAuthenticate(saved.Automatic, activeProfile.UsesWebPortal, DateTimeOffset.UtcNow,
                requiresInteraction: portal.RequiresInteraction, authenticating: openingPortal || portal.IsAuthenticating, retryNotBefore: portal.RetryNotBefore)) {
                Trace("恢复", "已达到自动重新认证条件");
                Record("未连接成功，正在准备校园网认证…");
                if (!activeProfile.IsWired) {
                    var current = await WifiService.ReadCurrentAsync(saved.Ssid, BackupSsid);
                    if (expected != generation || !saved.Automatic || IsDisposed) return;
                    if (current != activeProfile.Ssid) {
                        ObserveWifi(current);
                        return;
                    }
                }
                await OpenPortalAsync(showPage: true, automaticRetry: true);
            }
        } catch {
            if (expected == generation) online = false;
            throw;
        } finally { Trace("联网探测", $"检查结束 currentGeneration={expected == generation} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}"); checking = false; UpdatePollingSchedule(); PushState(); }
    }
    private void StopAuthentication()
    {
        portalOpenSerial++; openingPortal = false;
        portal.Stop();
    }
    private async Task OpenPortalAsync(bool discover = false, bool showPage = true, bool automaticRetry = false)
    {
        var profile = ActiveProfile;
        var password = UsingBackupWifi ? backupWifi!.Password : savedPassword;
        if (profile.UsesSystemAuthentication) { Record("当前使用系统认证，请在网络概览点击立即连接。"); return; }
        if (!profile.UsesWebPortal && !discover) { Record("网页认证已关闭，请在设置中开启并保存。"); return; }
        if (openingPortal) return;
        openingPortal = true;
        var serial = ++portalOpenSerial;
        Trace("恢复", $"打开认证页 request={serial} discovery={discover} automaticRetry={automaticRetry} backup={UsingBackupWifi}");
        try {
            var expected = generation;
            recovery.Begin(DateTimeOffset.UtcNow);
            if (showPage) Navigate("portal");
            var usageEntry = DrcomPortal.IsUsageAddress(profile.PortalUrl);
            if (!usageEntry && !discover && await CampusNetwork.IsAvailableAsync(profile)) {
                if (detectedPortalGeneration != expected) {
                    var probe = await Connectivity.ProbePortalAsync(TraceProbe);
                    if (expected != generation || serial != portalOpenSerial || IsDisposed) return;
                    detectedPortalUrl = probe.PortalUrl;
                }
                // ePortal can exempt the Microsoft probe while returning a fresh
                // wired/wireless entry from Baidu or the configured gateway root.
                var discoveredEntry = await Connectivity.DiscoverPortalEntryAsync(profile.PortalUrl, detectedPortalUrl, TraceProbe);
                if (expected != generation || serial != portalOpenSerial || IsDisposed) return;
                detectedPortalUrl = discoveredEntry; detectedPortalGeneration = expected;
            }
            if (expected != generation || serial != portalOpenSerial || IsDisposed) return;
            // Live entry is scoped to this attempt; keep all saved profile fields.
            var active = !usageEntry && !discover && detectedPortalGeneration == expected && detectedPortalUrl is { } entry && CampusProfile.Origin(entry) is not null
                ? profile with { PortalUrl = entry } : profile;
            Trace("恢复", $"入口选定 request={serial} source={(active.PortalUrl == profile.PortalUrl ? "configured" : "detected")} DrCOMGateway={usageEntry}");
            await portal.OpenAsync(active, password, discover, automaticRetry);
            if (serial != portalOpenSerial || IsDisposed) return;
            UpdatePortalVisibility(); PushState();
        } finally { if (serial == portalOpenSerial) openingPortal = false; }
    }

    private static void OpenSettings(string uri) => Process.Start(new ProcessStartInfo(uri) { UseShellExecute = true });
    private void RestoreWindow() {
        ShowInTaskbar = true; Show(); WindowState = FormWindowState.Normal; Activate();
        RequestShellRecovery(userRequested: true);
    }
}
