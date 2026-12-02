using System.Text.Json;
using System.Diagnostics;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace CampusConnect;

internal sealed class PortalController
{
    public WebView2 View { get; private set; } = new() { Dock = DockStyle.Fill };
    public event Action<string>? Status;
    public event Action<string>? Diagnostic;
    public event Action<PortalProblem>? Problem;
    public event Action? ProblemCleared;
    private readonly PortalProblemGate problemGate = new();
    public PortalProblem? CurrentProblem => problemGate.Current;
    public event Action? Submitted;
    public event Action? AddressChanged;
    public event Action? CaptchaRequired;
    public event Action<bool>? ProcessFailed;
    public bool IsActive { get; private set; }
    public bool CaptchaModelEnabled { get; set; }
    public bool RequiresInteraction { get; private set; }
    public DateTimeOffset? RetryNotBefore { get; private set; }
    public bool IsAuthenticating => (IsActive && clearingBrowsingData is not null) || captchaHandlingGeneration == generation ||
        authenticationDeadline != null || (!finished && !RequiresInteraction && fillingGeneration == generation);
    public string Address {
        get {
            try { return View.CoreWebView2?.Source is { } source && source != "about:blank" ? source : ""; }
            catch (Exception ex) when (ex is InvalidOperationException or System.Runtime.InteropServices.COMException) { return ""; }
        }
    }
    private CampusProfile? profile;
    private string password = "";
    private int generation;
    private bool finished;
    private bool continueAfterNavigation;
    private int fillingGeneration = -1;
    private int fillRecoveryCount;
    private long? lastFillRecovery;
    private Task<bool>? clearingBrowsingData;
    private string? bootstrapId;
    private string bootstrapSource = "";
    private PortalRedirectSession? redirectSession;
    private bool discovering;
    private ulong navigationId;
    private long navigationStartedAt;
    private DateTimeOffset? authenticationDeadline;
    private int observingGeneration = -1;
    private int captchaHandlingGeneration = -1;
    private int captchaWatchingGeneration = -1;
    private string captchaProbeStatus = "captcha-not-found";
    private int captchaResponseSerial;
    private bool authenticationConfirmed;
    private bool internetConfirmed;
    private Task? initialization;
    private readonly Dictionary<WebView2, Form> drcomPopups = new();
    private int popupSession;
    private string openedEntryUrl = "";
    private bool drcomLogoutRequested;
    private Uri? recoveryGateway;
    private readonly Func<Task<CoreWebView2Environment>> getEnvironment;
    private readonly Func<CampusProfile, Task<bool>> campusConnected;

    public PortalController(Func<Task<CoreWebView2Environment>> getEnvironment, Func<CampusProfile, Task<bool>>? campusConnected = null)
    {
        this.getEnvironment = getEnvironment;
        this.campusConnected = campusConnected ?? CampusNetwork.IsAvailableAsync;
    }

    private void ClearProblem()
    {
        problemGate.Reset();
        ProblemCleared?.Invoke();
    }

    private void Trace(string message) => Diagnostic?.Invoke($"generation={generation} {message}");

    private void Fail(string code, string message)
    {
        // A completed login may still be loading an optional landing page.
        if (internetConfirmed) return;
        generation++;
        var decision = PortalRetryPolicy.AfterFailure(code, profile?.Automatic == true && !discovering,
            profile?.AutoSubmit == true, DateTimeOffset.UtcNow);
        Trace($"认证中断 code={code} requiresInteraction={decision.RequiresInteraction} automaticRetry={decision.RetryNotBefore is not null}");
        RequiresInteraction = decision.RequiresInteraction; RetryNotBefore = decision.RetryNotBefore;
        finished = true; continueAfterNavigation = false; password = ""; authenticationDeadline = null;
        Status?.Invoke(message + (RetryNotBefore is not null
            ? " 将先复查联网状态，等待至少 5 秒后继续自动重试。" : ""));
        // Automatic transient retries must not repeatedly open modal dialogs.
        if (RequiresInteraction && problemGate.Report(PortalRetryPolicy.ProblemCode(code), profile?.ServiceOption, code == "load-failed" ? message : null) is { } problem) Problem?.Invoke(problem);
    }

    private async Task InitializeAsync()
    {
        var view = View;
        // Reuse the already initialized browser runtime; the school's browser
        // still has its own settings and cannot access the application's bridge.
        var environment = await getEnvironment();
        if (view != View || view.IsDisposed) return;
        var options = environment.CreateCoreWebView2ControllerOptions();
        options.ProfileName = PortalBrowserPolicy.ProfileName;
        options.IsInPrivateModeEnabled = false;
        await view.EnsureCoreWebView2Async(environment, options);
        if (view != View || view.IsDisposed) return;
        Trace($"认证 WebView2 初始化成功 runtime={environment.BrowserVersionString}");
        view.CoreWebView2.ProcessFailed += (_, e) => {
            if (view != View || view.IsDisposed) return;
            Trace($"浏览器进程异常 kind={e.ProcessFailedKind} reason={e.Reason} exitCode={e.ExitCode}");
            if (e.ProcessFailedKind is CoreWebView2ProcessFailedKind.BrowserProcessExited or
                CoreWebView2ProcessFailedKind.RenderProcessExited or CoreWebView2ProcessFailedKind.RenderProcessUnresponsive)
                ProcessFailed?.Invoke(e.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited);
        };
        View.CoreWebView2.Settings.IsPasswordAutosaveEnabled = false;
        View.CoreWebView2.Settings.IsGeneralAutofillEnabled = false;
        View.CoreWebView2.Settings.IsWebMessageEnabled = false;
        View.CoreWebView2.Settings.AreHostObjectsAllowed = false;
        View.CoreWebView2.SourceChanged += (_, _) => AddressChanged?.Invoke();
        View.CoreWebView2.NewWindowRequested += async (_, e) => {
            e.Handled = true;
            if (IsActive && DrcomPortal.IsStatusPopup(view.CoreWebView2.Source, e.Uri)) {
                await OpenDrcomPopupAsync(view, e); return;
            }
            if (IsActive && CampusProfile.Origin(e.Uri) is not null) View.CoreWebView2.Navigate(e.Uri);
        };
        View.CoreWebView2.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
        View.CoreWebView2.DownloadStarting += (_, e) => e.Cancel = true;
        view.CoreWebView2.WebResourceResponseReceived += async (_, e) => await CaptureCaptchaImageAsync(view, e);
        View.CoreWebView2.NavigationStarting += async (_, e) => {
            if (clearingBrowsingData is not null && e.Uri != "about:blank") { e.Cancel = true; return; }
            if (recoveryGateway != null && (discovering || password.Length > 0) &&
                Uri.TryCreate(e.Uri, UriKind.Absolute, out var destination) &&
                destination.Scheme is "http" or "https" && Connectivity.IsPublicProbeHost(destination)) {
                e.Cancel = true;
                Fail("public-landing", "学校网关跳到了公共网页，尚未找到学校登录表单。请确认校园网连接和登录入口。");
                return;
            }
            generation++;
            if (navigationId != e.NavigationId) navigationStartedAt = Stopwatch.GetTimestamp();
            navigationId = e.NavigationId;
            if (e.Uri != "about:blank" && CampusProfile.Origin(e.Uri) is null) e.Cancel = true;
            if (IsActive && e.Uri != "about:blank") {
                var protocol = Uri.TryCreate(e.Uri, UriKind.Absolute, out var uri) && uri.Scheme is "http" or "https" ? uri.Scheme : "other";
                Trace($"导航开始 id={navigationId} redirect={e.IsRedirected} userInitiated={e.IsUserInitiated} scheme={protocol} cancelled={e.Cancel}");
            }
            FollowNavigation(e.Uri);
            if (authenticationDeadline != null) { await Task.Delay(100); await ObserveAuthenticationAsync(); }
        };
        View.CoreWebView2.ContentLoading += async (_, e) => { if (e.NavigationId == navigationId) await TryFillAsync(); };
        View.CoreWebView2.DOMContentLoaded += async (_, e) => { if (e.NavigationId == navigationId) await TryFillAsync(); };
        View.CoreWebView2.NavigationCompleted += async (_, e) => {
            if (IsActive && e.NavigationId == navigationId)
                Trace($"导航结束 id={e.NavigationId} http={e.HttpStatusCode} success={e.IsSuccess} webError={e.WebErrorStatus} elapsedMs={(long)Stopwatch.GetElapsedTime(navigationStartedAt).TotalMilliseconds}");
            if (profile is null || internetConfirmed || clearingBrowsingData is not null || e.NavigationId != navigationId) return;
            if (!e.IsSuccess || e.HttpStatusCode >= 400) {
                if (e.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled) return;
                var temporary = PortalRetryPolicy.IsTemporaryNavigationFailure(e.HttpStatusCode, e.WebErrorStatus.ToString());
                Fail(temporary ? "load-temporary" : "load-failed", e.HttpStatusCode >= 400
                    ? $"学校认证服务器返回 HTTP {e.HttpStatusCode}。" : $"认证页加载失败（WebView2：{e.WebErrorStatus}），请检查校园网络和认证地址。"); return;
            }
            if (authenticationDeadline != null) await ObserveAuthenticationAsync();
            else {
                if (await CheckAuthenticationPageAsync()) return;
                await TryFillAsync();
            }
        };
    }

    private async Task OpenDrcomPopupAsync(WebView2 opener, CoreWebView2NewWindowRequestedEventArgs request)
    {
        using var deferral = request.GetDeferral();
        var session = popupSession;
        if (!IsActive || profile is null || drcomPopups.Count >= 4) return;
        var popup = new WebView2 { Dock = DockStyle.Fill };
        var host = new Form { Text = "校园认证状态", ClientSize = new Size(360, 160), ShowInTaskbar = false, MinimizeBox = false };
        host.Controls.Add(popup);
        drcomPopups.Add(popup, host);
        // Closing the visible status window must not run the school's unload
        // handler or silently end a session. Keep it alive until Stop/reset.
        host.FormClosing += (_, e) => {
            if (e.CloseReason == CloseReason.UserClosing) { e.Cancel = true; host.Hide(); }
        };
        try {
            if (View.FindForm() is { } owner) host.Show(owner); else host.Show();
            var environment = opener.CoreWebView2.Environment;
            var options = environment.CreateCoreWebView2ControllerOptions();
            options.ProfileName = PortalBrowserPolicy.ProfileName;
            options.IsInPrivateModeEnabled = false;
            await popup.EnsureCoreWebView2Async(environment, options);
            if (session != popupSession || !IsActive || popup.IsDisposed) { CloseDrcomPopup(popup); return; }
            var core = popup.CoreWebView2;
            core.Settings.IsPasswordAutosaveEnabled = false;
            core.Settings.IsGeneralAutofillEnabled = false;
            core.Settings.IsWebMessageEnabled = false;
            core.Settings.AreHostObjectsAllowed = false;
            core.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
            core.DownloadStarting += (_, e) => e.Cancel = true;
            core.NavigationStarting += (_, e) => {
                if (e.Uri != "about:blank" && CampusProfile.Origin(e.Uri) is null) e.Cancel = true;
            };
            core.NewWindowRequested += async (_, e) => {
                e.Handled = true;
                if (session == popupSession && IsActive && DrcomPortal.IsStatusPopup(core.Source, e.Uri))
                    await OpenDrcomPopupAsync(popup, e);
                // Never convert the status window's logout request into a main
                // window navigation. Explicit logout stays inside this popup.
                else if (session == popupSession && IsActive && e.IsUserInitiated &&
                    CampusProfile.Origin(e.Uri) is not null && new Uri(e.Uri).Host == new Uri(core.Source).Host &&
                    new Uri(e.Uri).AbsolutePath.Equals("/F.htm", StringComparison.OrdinalIgnoreCase)) {
                    drcomLogoutRequested = true;
                    generation++; authenticationConfirmed = false; authenticationDeadline = null;
                    finished = true; continueAfterNavigation = false; password = "";
                    RequiresInteraction = true; RetryNotBefore = null;
                    Status?.Invoke("已请求学校注销，自动认证已暂停；需要上网时请点击立即认证。");
                    await OpenDrcomPopupAsync(popup, e);
                }
            };
            core.WindowCloseRequested += (_, _) => CloseDrcomPopup(popup);
            core.DOMContentLoaded += async (_, _) => await CheckDrcomSessionAsync();
            core.NavigationCompleted += async (_, e) => { if (e.IsSuccess) await CheckDrcomSessionAsync(); };
            // Assign the fresh, unnavigated WebView. WebView2 preserves the
            // original window.open relationship while the main form can POST.
            request.NewWindow = core;
        } catch (Exception ex) when (ex is InvalidOperationException or System.Runtime.InteropServices.COMException) {
            CloseDrcomPopup(popup);
            if (session == popupSession && IsActive) Status?.Invoke("学校状态窗口暂时无法打开，请查看认证页面或重新认证。");
        }
    }

    private void CloseDrcomPopup(WebView2 popup)
    {
        if (drcomPopups.Remove(popup, out var host)) host.Dispose();
    }

    private void CloseDrcomPopups()
    {
        popupSession++;
        foreach (var popup in drcomPopups.Keys.ToArray()) CloseDrcomPopup(popup);
    }

    private async Task<bool> CheckDrcomSessionAsync()
    {
        var session = popupSession;
        if (!IsActive || drcomLogoutRequested || profile is not { } active || !await campusConnected(active)) return false;
        foreach (var popup in drcomPopups.Keys.ToArray()) {
            try {
                if (session != popupSession || popup.IsDisposed || !DrcomPortal.IsStatusAddress(popup.CoreWebView2.Source)) continue;
                var current = PortalScript.AtCurrentPage(active, popup.CoreWebView2.Source);
                var result = JsonSerializer.Deserialize<string>(await popup.CoreWebView2.ExecuteScriptAsync(PortalScript.Build(current, "", statusOnly: true, drcomOnly: true)));
                if (session != popupSession || popup.IsDisposed || !IsActive) return false;
                if (result == "authenticated") { ConfirmAuthentication(); return true; }
            } catch { /* A status window may replace itself during onUnload. */ }
        }
        try {
            if (session != popupSession || View.IsDisposed || CampusProfile.Origin(View.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl)) return false;
            var result = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.Build(active, "", statusOnly: true, drcomOnly: true)));
            if (session != popupSession || !IsActive) return false;
            if (result == "authenticated") { ConfirmAuthentication(); return true; }
        } catch { /* Main-document navigation can replace the script context. */ }
        return false;
    }

    private void FollowNavigation(string url)
    {
        if (!IsActive || profile is null || redirectSession is null) return;
        var decision = redirectSession.Navigate(url);
        if (decision == PortalNavigationDecision.Invalid) return;
        if (decision == PortalNavigationDecision.Redirected) Trace("导航切换到另一认证来源，自动填写重新校验来源");
        profile = PortalScript.AtCurrentPage(profile, redirectSession.CurrentUrl);
        if (continueAfterNavigation && password.Length > 0) {
            finished = false;
            RequiresInteraction = discovering || !profile.AutoSubmit;
        }
        if (decision == PortalNavigationDecision.Redirected) Status?.Invoke("正在跟随校园认证页面跳转…");
    }

    private async Task CaptureCaptchaImageAsync(WebView2 view, CoreWebView2WebResourceResponseReceivedEventArgs response)
    {
        var expected = generation;
        try {
            if (view != View || view.IsDisposed || !IsActive || profile is not { } active ||
                CampusProfile.Origin(view.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl) ||
                !PortalCaptchaResponse.IsCandidate(active.PortalUrl, response.Request.Uri, response.Request.Method, response.Response.StatusCode)) return;
            var serial = ++captchaResponseSerial;
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(4));
            using var content = await response.Response.GetContentAsync().WaitAsync(timeout.Token);
            if (content is null) return;
            var image = await PortalCaptchaResponse.ReadAsync(content, timeout.Token);
            if (image is null || serial != captchaResponseSerial || expected != generation || view != View || view.IsDisposed || !IsActive || profile != active) return;
            var connected = await campusConnected(active);
            if (!connected || serial != captchaResponseSerial || expected != generation || view != View || view.IsDisposed || !IsActive ||
                CampusProfile.Origin(view.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl)) return;
            await view.CoreWebView2.ExecuteScriptAsync(PortalScript.BuildCaptchaImage(active, image));
            if (expected == generation && IsActive) _ = WatchForCaptchaAsync(expected);
        } catch (Exception) {
            // A page can navigate or cancel the image request at any time. The normal page-image fallback remains available.
        }
    }

    public async Task OpenAsync(CampusProfile saved, string secret, bool discover = false, bool automaticRetry = false)
    {
        // HTTP probes can disagree with a Dr.COM online window. Recheck its
        // current document before an automatic retry can POST another login.
        if (automaticRetry && !discover && CampusProfile.Origin(saved.PortalUrl) == CampusProfile.Origin(openedEntryUrl)) {
            var session = popupSession;
            var stillOnline = await CheckDrcomSessionAsync();
            if (session != popupSession) return;
            if (stillOnline) {
                Status?.Invoke("Dr.COM 状态窗口仍显示已登录，继续检查实际联网状态；如无法上网，请检查学校页面提示。");
                return;
            }
        }
        Stop(clearView: false);
        var expected = generation;
        Trace($"认证会话开始 discovery={discover} automaticRetry={automaticRetry} interface={(saved.IsWired ? "wired" : "wifi")} autoSubmit={saved.AutoSubmit}");
        if (clearingBrowsingData is { } pendingClear) await pendingClear;
        if (expected != generation) return;
        initialization ??= InitializeAsync();
        try { await initialization; }
        catch { initialization = null; throw; }
        if (expected != generation) return;
        var connected = await campusConnected(saved);
        if (expected != generation || View.IsDisposed) return;
        Trace($"认证前接口检查 connected={connected}");
        if (!connected) throw new InvalidOperationException(saved.IsWired ? "请先插好网线并启用有线网络，再打开认证页。" : "请先连接已设置的校园 Wi-Fi，再打开认证页。");
        saved.Validate();
        openedEntryUrl = saved.PortalUrl;
        // a79.htm is a result document. Loading the gateway itself in WebView2 also
        // handles a 200 response with a JS/meta redirect or a form rendered in place.
        recoveryGateway = DrcomPortal.IsUsageAddress(saved.PortalUrl) ? new Uri(CampusProfile.Origin(saved.PortalUrl)! + "/") : null;
        var entry = recoveryGateway?.AbsoluteUri ?? (discover ? "http://www.msftconnecttest.com/redirect" : saved.PortalUrl);
        profile = discover ? saved with { PortalUrl = entry, Username = "", AutoSubmit = false } : saved with { PortalUrl = entry };
        discovering = discover;
        fillRecoveryCount = 0;
        lastFillRecovery = null;
        redirectSession = new(profile.PortalUrl);
        continueAfterNavigation = !discover;
        password = discover ? "" : secret; RequiresInteraction = discover || !saved.AutoSubmit;
        if (bootstrapId != null) View.CoreWebView2.RemoveScriptToExecuteOnDocumentCreated(bootstrapId);
        using var stream = typeof(PortalController).Assembly.GetManifestResourceStream("CampusConnect.PortalBootstrap.js")!;
        using var reader = new StreamReader(stream);
        bootstrapSource = reader.ReadToEnd();
        var bootstrap = BootstrapFor(profile);
        bootstrapId = await View.CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync(bootstrap);
        if (expected != generation || profile is null) return;
        IsActive = true;
        View.CoreWebView2.Navigate(profile.PortalUrl);
        Status?.Invoke(recoveryGateway != null ? "正在打开学校网关，等待登录页面…" : discover ? "正在探测认证地址，请确认学校页面后使用当前地址。" : "正在打开校园认证页…");
    }
    private string BootstrapFor(CampusProfile active) => bootstrapSource.Replace("/*CAMPUS_ORIGIN*/", JsonSerializer.Serialize(CampusProfile.Origin(active.PortalUrl)));
    public void ConfirmInternetAccess()
    {
        // A whitelisted probe can succeed while the school is still showing or
        // loading its login form. Keep an explicit gateway attempt alive through submission.
        if (recoveryGateway != null && !authenticationConfirmed &&
            (discovering || (!finished && authenticationDeadline == null))) return;
        if (!internetConfirmed) generation++;
        ClearProblem();
        internetConfirmed = true; RequiresInteraction = drcomLogoutRequested; RetryNotBefore = null;
        authenticationDeadline = null; finished = true; continueAfterNavigation = false; password = "";
        Status?.Invoke("已经连接成功");
    }
    // The railway portal renders its logout result into the current document.
    // A successful public connectivity probe can outlive the school session.
    internal async Task<bool> ObserveSchoolLogoutAsync()
    {
        if (!IsActive || discovering || profile is not { AutoSubmit: true, Automatic: true } ||
            !DrcomPortal.IsUsageAddress(Address)) return false;
        var expected = generation;
        var view = View;
        try {
            var response = await view.CoreWebView2.ExecuteScriptAsync("""
                (() => {
                  const message = document.querySelector('#message');
                  if (!message?.getClientRects().length) return false;
                  const text = message.innerText.replace(/\s+/g,'').toLowerCase();
                  return /^(?:注销成功[!！。]?|logoutsuccessful[!.]?|logoutsuccess[!.]?)$/.test(text);
                })()
                """);
            if (expected != generation || view != View || !IsActive || response != "true") return false;
            internetConfirmed = false; authenticationConfirmed = false;
            finished = true; continueAfterNavigation = false; password = "";
            RequiresInteraction = false; authenticationDeadline = null; RetryNotBefore = null;
            return true;
        } catch (Exception ex) when (ex is InvalidOperationException or System.Runtime.InteropServices.COMException) {
            return false;
        }
    }
    public void ReportInternetUnavailable() { internetConfirmed = false; if (!RequiresInteraction) Status?.Invoke("未连接网络"); }
    public void ResumeView()
    {
        try {
            View.CoreWebView2?.Resume();
            View.Invalidate(true);
            View.Update();
        } catch (Exception ex) when (ex is InvalidOperationException or System.Runtime.InteropServices.COMException) {
            ProcessFailed?.Invoke(false);
        }
    }
    public void ResetBrowser()
    {
        CloseDrcomPopups();
        drcomLogoutRequested = false;
        recoveryGateway = null;
        var waitingForUser = RequiresInteraction && authenticationDeadline is null;
        ClearProblem();
        generation++;
        profile = null; password = ""; finished = false; continueAfterNavigation = false; IsActive = false;
        redirectSession = null;
        authenticationDeadline = null; authenticationConfirmed = false; internetConfirmed = false; observingGeneration = -1;
        // A vanished browser cannot keep an automatic attempt pending forever.
        // Preserve existing manual/CAPTCHA holds; retry active automatic work only
        // after the normal connectivity probe and cooldown, never from this callback.
        RequiresInteraction = waitingForUser;
        RetryNotBefore = waitingForUser ? null : DateTimeOffset.UtcNow + PortalRetryPolicy.Cooldown;
        initialization = null; bootstrapId = null; fillingGeneration = -1;
        var oldView = View;
        View = new() { Dock = DockStyle.Fill };
        oldView.Dispose();
    }
    public void Stop(bool clearView = true)
    {
        CloseDrcomPopups();
        drcomLogoutRequested = false;
        recoveryGateway = null;
        ClearProblem();
        generation++;
        if (IsActive) Trace($"停止认证 clearView={clearView}");
        profile = null; password = ""; finished = false; continueAfterNavigation = false; authenticationDeadline = null; authenticationConfirmed = false; internetConfirmed = false;
        redirectSession = null;
        IsActive = false; RequiresInteraction = false; RetryNotBefore = null;
        try {
            if (View.CoreWebView2 is not null) {
                View.CoreWebView2.Stop();
                if (clearView) View.CoreWebView2.Navigate("about:blank");
            }
        } catch (Exception ex) when (ex is InvalidOperationException or System.Runtime.InteropServices.COMException) { }
    }
    private async Task<bool> CheckAuthenticationPageAsync()
    {
        var expected = generation;
        if (profile is not { } active) return true;
        try {
            if (await CheckDrcomSessionAsync()) return true;
            if (CampusProfile.Origin(View.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl)) return false;
            var connected = await campusConnected(active);
            if (expected != generation || View.IsDisposed) return true;
            if (!connected) { Stop(); return true; }
            var result = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.Build(active, "", statusOnly: true)));
            if (expected != generation) return true;
            if (result == "authenticated") { ConfirmAuthentication(); return true; }
        } catch { /* A navigation can destroy the old script context. */ }
        return expected != generation;
    }
    private void ConfirmAuthentication()
    {
        if (authenticationConfirmed) return;
        ClearProblem();
        authenticationConfirmed = true; authenticationDeadline = null;
        Trace("认证结果：学校页面确认成功");
        finished = true; continueAfterNavigation = false; password = ""; RequiresInteraction = false; RetryNotBefore = null;
        if (!internetConfirmed) Status?.Invoke("学校已确认登录成功，正在检查实际联网状态。");
        Submitted?.Invoke();
    }
    private async Task ObserveAuthenticationAsync()
    {
        var expected = generation;
        if (observingGeneration == expected || authenticationDeadline == null) return;
        observingGeneration = expected;
        string? lastStatus = null;
        Trace("开始等待学校认证结果");
        try {
            while (expected == generation && profile is { } active && authenticationDeadline is { } deadline) {
                if (await CheckDrcomSessionAsync()) return;
                var connected = await campusConnected(active);
                if (expected != generation || View.IsDisposed) return;
                if (!connected) { Stop(); Status?.Invoke("校园网已断开，停止登录校验。"); return; }
                string? result = null;
                if (CampusProfile.Origin(View.CoreWebView2.Source) == CampusProfile.Origin(active.PortalUrl)) {
                    if (await TryShowCaptchaAsync(expected)) {
                        if (authenticationDeadline is null) return;
                        await Task.Delay(500); continue;
                    }
                    result = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.Build(active, "", statusOnly: true)));
                }
                if (expected != generation || authenticationDeadline == null) return;
                var observedStatus = DiagnosticLog.PortalCode(result);
                if (lastStatus != observedStatus) {
                    lastStatus = observedStatus;
                    Trace($"学校响应状态 result={observedStatus}");
                }
                if (result == "authenticated") { ConfirmAuthentication(); return; }
                if (PortalProblem.IsAuthenticationRejected(result)) {
                    authenticationDeadline = null; RequiresInteraction = true;
                    Fail("authentication-rejected", PortalProblem.AuthenticationMessage(result)); return;
                }
                if (result == "authentication-request-failed") {
                    Fail("authentication-request-failed", "学校认证请求暂时失败。"); return;
                }
                if (result == "submission-unconfirmed") {
                    Fail("submission-unconfirmed", "学校认证请求未完成，请查看页面提示后重新认证。"); return;
                }
                if (DateTimeOffset.UtcNow >= deadline) {
                    Fail("authentication-timeout", "30 秒内未确认学校登录结果。"); return;
                }
                await Task.Delay(500);
            }
        } catch (Exception ex) {
            Trace($"校验执行异常 {DiagnosticLog.ErrorDetails(ex)}");
            if (expected == generation) {
                Fail("result-check-interrupted", "登录结果校验暂时中断。");
            }
        } finally { if (observingGeneration == expected) observingGeneration = -1; }
    }
    private async Task TryFillAsync()
    {
        var expected = generation;
        if (!IsActive || clearingBrowsingData is not null || fillingGeneration == expected || finished || profile is null) return;
        fillingGeneration = expected;
        var started = Stopwatch.GetTimestamp();
        Trace("开始检测登录表单");
        try { await FillAsync(expected); }
        catch (Exception ex) {
            Trace($"填写执行异常 {DiagnosticLog.ErrorDetails(ex)}");
            if (expected == generation && !await RecoverFillAsync(expected, verifyUnsubmitted: true)) {
                Fail("script-failed", "自动填写暂时未完成。");
            }
        }
        finally {
            Trace($"填写流程结束 generationAtStart={expected} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}");
            if (fillingGeneration == expected) fillingGeneration = -1;
        }
    }
    private async Task<bool> RecoverFillAsync(int expected, bool verifyUnsubmitted = false)
    {
        if (expected != generation) return true;
        if (!IsActive || discovering || finished || clearingBrowsingData is not null || authenticationDeadline != null ||
            authenticationConfirmed || internetConfirmed || profile is not { } active ||
            active.Username.Length == 0 || password.Length == 0 || View.IsDisposed) return false;

        var core = View.CoreWebView2;
        if (verifyUnsubmitted && active.AutoSubmit) {
            // A script error can also occur after the school starts submitting.
            try {
                var probe = PortalScript.InContext(active,
                    "!window.__campusSubmitted && !window.__campusSubmitAttempt?.clicks && !window.__campusSubmitAttempt?.handlerStarted", "false");
                var unsubmitted = await core.ExecuteScriptAsync(probe);
                if (expected != generation) return true;
                if (unsubmitted != "true") return false;
            } catch { return expected != generation; }
        }

        if (expected != generation || finished) return true;
        fillRecoveryCount++;
        navigationId = 0;
        var started = Stopwatch.GetTimestamp();
        Trace($"恢复开始：清除认证浏览器缓存和 Cookie retry={fillRecoveryCount}");
        var clear = clearingBrowsingData = ClearPortalBrowsingDataAsync(core);
        Status?.Invoke($"自动填写未完成，正在清理缓存和 Cookie，准备第 {fillRecoveryCount} 次重试…");
        var cleared = await clear;
        clearingBrowsingData = null;
        Trace($"浏览器数据清理结束 success={cleared} elapsedMs={(long)Stopwatch.GetElapsedTime(started).TotalMilliseconds}");
        if (expected != generation || finished || View.IsDisposed) return true;
        if (!cleared) {
            Status?.Invoke("未能清除认证浏览器的缓存和 Cookie。");
            return false;
        }
        try {
            var connected = await campusConnected(active);
            if (expected != generation || finished || View.IsDisposed) return true;
            if (!connected) { Stop(); Status?.Invoke("校园网已断开，停止自动填写。"); return true; }
            var entry = DrcomPortal.IsUsageAddress(openedEntryUrl) && recoveryGateway is not null
                ? recoveryGateway.AbsoluteUri : openedEntryUrl;
            redirectSession = new(entry);
            lastFillRecovery = Stopwatch.GetTimestamp();
            Trace($"恢复重试：重新打开入口 retry={fillRecoveryCount}");
            core.Navigate(entry);
            return true;
        } catch (Exception ex) { Trace($"清理后重试失败 {DiagnosticLog.ErrorDetails(ex)}"); return expected != generation; }
    }

    private async Task<bool> ClearPortalBrowsingDataAsync(CoreWebView2 core)
    {
        try {
            core.Stop();
            await core.Profile.ClearBrowsingDataAsync(CoreWebView2BrowsingDataKinds.DiskCache | CoreWebView2BrowsingDataKinds.Cookies);
            return true;
        } catch (Exception ex) when (ex is InvalidOperationException or NotImplementedException or System.Runtime.InteropServices.COMException) {
            Trace($"浏览器数据清理失败 {DiagnosticLog.ErrorDetails(ex)}");
            return false;
        }
    }
    private async Task HandleCaptchaAsync(int expected)
    {
        if (captchaHandlingGeneration == expected) return;
        captchaHandlingGeneration = expected;
        try { await HandleCaptchaCoreAsync(expected); }
        finally { if (captchaHandlingGeneration == expected) captchaHandlingGeneration = -1; }
        if (expected == generation && authenticationDeadline is not null) await ObserveAuthenticationAsync();
    }
    public async Task ShowCaptchaAsync()
    {
        if (!await TryShowCaptchaAsync(generation)) Status?.Invoke(captchaProbeStatus switch {
            "wrong-origin" => "认证页面正在跳转，请等待当前页面加载后再输入验证码。",
            "not-connected" => "请先连接已设置的校园网络。",
            "missing-fields" => "请先在学校页面填写账号密码，再点输入验证码。",
            _ => "未找到可读取的空白图片验证码。请等待页面加载，或在学校页面手动输入。"
        });
    }
    private async Task<bool> TryShowCaptchaAsync(int expected)
    {
        if (captchaHandlingGeneration == expected) return true;
        captchaProbeStatus = "captcha-not-found";
        if (expected != generation || !IsActive || profile is not { } active || View.IsDisposed) return false;
        if (CampusProfile.Origin(View.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl)) { captchaProbeStatus = "wrong-origin"; return false; }
        var connected = await campusConnected(active);
        if (!connected || expected != generation) { captchaProbeStatus = "not-connected"; return false; }
        var result = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.BuildCaptchaProbe(active)));
        captchaProbeStatus = result ?? "captcha-not-found";
        if (expected != generation || result != "captcha-required") return false;
        await HandleCaptchaAsync(expected);
        return true;
    }
    private async Task WatchForCaptchaAsync(int expected)
    {
        if (captchaWatchingGeneration == expected) return;
        captchaWatchingGeneration = expected;
        try {
            for (var i = 0; i < 60 && expected == generation && IsActive; i++) {
                if (await TryShowCaptchaAsync(expected)) return;
                await Task.Delay(500);
            }
        } catch { /* Navigation can replace the current document. The manual entry remains available. */ }
        finally { if (captchaWatchingGeneration == expected) captchaWatchingGeneration = -1; }
    }
    private async Task HandleCaptchaCoreAsync(int expected)
    {
        authenticationDeadline = null;
        RequiresInteraction = true; finished = true; continueAfterNavigation = false; password = "";
        Status?.Invoke("请在验证码窗口根据原图输入英文字母和数字，确认后继续登录。");
        CaptchaRequired?.Invoke();
        for (var attempt = 0; attempt < 25; attempt++) {
            if (expected != generation || profile is not { } active || View.IsDisposed) return;
            if (CampusProfile.Origin(View.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl)) return;
            var json = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.InContext(active, CaptchaSupport.ReadScript, "null")));
            if (expected != generation) return;
            var challenge = json is null ? null : JsonSerializer.Deserialize<CaptchaChallenge>(json, new JsonSerializerOptions(JsonSerializerDefaults.Web));
            if (challenge is null) { await Task.Delay(150); continue; }
            if (string.IsNullOrEmpty(challenge.Ticket) || challenge.Ticket.Length > 100 || challenge.Image is null || challenge.Length is < 0 or > 12) return;
            Trace($"验证码等待用户输入 numeric={challenge.NumericOnly} modelEnabled={CaptchaModelEnabled}");
            var code = await CaptchaSupport.PromptAsync(View.FindForm() as IWin32Window ?? View, challenge, CaptchaModelEnabled, Trace);
            Trace($"验证码窗口已关闭 userConfirmed={code is not null}");
            if (expected != generation || profile is null || View.IsDisposed || code is null) return;
            var connected = await campusConnected(active);
            if (expected != generation || !connected || CampusProfile.Origin(View.CoreWebView2.Source) != CampusProfile.Origin(active.PortalUrl)) return;
            var result = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.InContext(active, CaptchaSupport.CommitScript(challenge, code), "'captcha-stale'")));
            if (expected != generation) return;
            Trace($"提交验证码结果 status={DiagnosticLog.PortalCode(result)}");
            if (result == "submitted") {
                authenticationDeadline = DateTimeOffset.UtcNow.AddSeconds(30);
                Status?.Invoke("验证码已提交，正在确认学校登录结果…");
                Submitted?.Invoke();
            } else Status?.Invoke(result == "filled" ? "验证码已填入，请在学校网页点击登录。" : "验证码已变化或输入不完整，请在学校页面确认后重新认证。");
            return;
        }
        Status?.Invoke("验证码图片暂时无法读取，请在学校页面手动输入。");
    }
    private async Task FillAsync(int expected)
    {
        if (lastFillRecovery is long since) {
            var remaining = PortalRetryPolicy.Cooldown - Stopwatch.GetElapsedTime(since);
            if (remaining > TimeSpan.Zero) await Task.Delay(remaining);
        }
        var formWaits = 0;
        string? noticeStatus = null;
        string? lastFillStatus = null;
        var formDeadline = DateTimeOffset.UtcNow.AddSeconds(90);
        for (var attempt = 0; attempt <= 80; attempt++) {
            if (expected != generation || finished || profile is null) return;
            var activeProfile = profile;
            var connected = await campusConnected(activeProfile);
            if (expected != generation || finished || View.IsDisposed) return;
            if (!connected) { Stop(); Status?.Invoke("校园网已断开，停止自动填写。"); return; }
            if (CampusProfile.Origin(View.CoreWebView2.Source) != CampusProfile.Origin(profile.PortalUrl)) {
                // The document can commit before the navigation callback updates
                // the active URL. Wait for that callback instead of clearing secrets.
                if (attempt < 80) { await Task.Delay(150); continue; }
                Fail("waiting-ready", "认证跳转尚未完成，请等待页面加载后重新认证。"); return;
            }
            if (recoveryGateway is { } gateway && Uri.TryCreate(View.CoreWebView2.Source, UriKind.Absolute, out var current) &&
                (current.IdnHost != gateway.IdnHost || (gateway.Scheme == "https" && current.Scheme != "https"))) {
                RequiresInteraction = true; finished = true; password = "";
                Status?.Invoke("网关跳转到了其他站点。请确认学校登录入口后重新认证。"); return;
            }
            var notice = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(
                PortalScript.InContext(activeProfile, DrcomPortal.AdvanceRailwayNotice, "''")));
            if (expected != generation || finished) return;
            if (notice is "waiting" or "opening") {
                recoveryGateway ??= new Uri(CampusProfile.Origin(activeProfile.PortalUrl)!);
                if (noticeStatus != notice) {
                    noticeStatus = notice;
                    Trace($"学校须知页 state={notice}");
                    Status?.Invoke(notice == "waiting" ? "已找到校园网络使用须知，等待页面可以点击…" : "已点击校园网络使用须知，正在等待学校显示登录框…");
                }
                if (DateTimeOffset.UtcNow >= formDeadline) {
                    Fail("waiting-ready", "学校须知页尚未显示登录框，请点击须知正文后继续。"); return;
                }
                await Task.Delay(250); attempt--; continue;
            }
            if (discovering && recoveryGateway == null) { RequiresInteraction = true; Status?.Invoke("已打开探测到的页面，请确认属于学校后使用当前地址。"); return; }
            if (!discovering && !Connectivity.IsSrunSuccessAddress(View.CoreWebView2.Source) &&
                (activeProfile.Username.Length == 0 || password.Length == 0)) {
                RequiresInteraction = true; Fail("missing-credentials", "请在设置中填写上网账号密码，或直接在网页中手动登录。"); return;
            }
            // The document-start script was scoped to the saved entry origin.
            // Install it on the current redirect destination too, without reloads.
            await View.CoreWebView2.ExecuteScriptAsync(PortalScript.InContext(activeProfile, BootstrapFor(activeProfile)));
            if (expected != generation || finished) return;
            var hasForm = JsonSerializer.Deserialize<bool>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.LoginFormProbe(activeProfile, requireNormalAccount: recoveryGateway != null)));
            if (expected != generation || finished) return;
            if (!hasForm) {
                if (await CheckAuthenticationPageAsync()) return;
                if (DateTimeOffset.UtcNow >= formDeadline) {
                    if (!await RecoverFillAsync(expected))
                        Fail("waiting-ready", "90 秒内未找到认证登录表单，请检查认证地址或学校页面提示。");
                    return;
                }
                // A slow intermediate page is not a failed login. Keep the attempt
                // alive until navigation, a form, success, disconnection or Stop.
                if (formWaits == 0) { Trace("页面已出现，正在等待可填写的登录表单"); Status?.Invoke("正在等待跳转后的认证登录表单…"); }
                await Task.Delay(formWaits++ < 80 ? 150 : 500);
                attempt--; continue;
            }
            if (discovering) {
                finished = true; RequiresInteraction = true;
                Status?.Invoke("已找到学校登录表单，可以使用当前页面地址。"); return;
            }
            var result = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.Build(activeProfile, password, requireNormalAccount: recoveryGateway != null)));
            if (expected != generation || authenticationConfirmed || internetConfirmed) return;
            var fillStatus = DiagnosticLog.PortalCode(result);
            if (lastFillStatus != fillStatus || attempt == 80) {
                lastFillStatus = fillStatus;
                Trace($"自动填写结果 status={fillStatus} attempt={attempt + 1} formWaitCount={formWaits}");
            }
            switch (result) {
                case "captcha-required": await HandleCaptchaAsync(expected); return;
                case "authenticated":
                    ConfirmAuthentication(); return;
                case var rejected when PortalProblem.IsAuthenticationRejected(rejected):
                    RequiresInteraction = true; finished = true; password = "";
                    Fail("authentication-rejected", PortalProblem.AuthenticationMessage(result)); return;
                case "submitted": case "already-submitted":
                    finished = true; RequiresInteraction = true;
                    authenticationDeadline = DateTimeOffset.UtcNow.AddSeconds(30);
                    Status?.Invoke("已触发登录，正在核验学校返回结果和已登录页面…");
                    _ = WatchForCaptchaAsync(expected);
                    Submitted?.Invoke(); await ObserveAuthenticationAsync(); return;
                case "authentication-request-failed":
                    Fail("authentication-request-failed", "学校认证请求暂时失败。"); return;
                case "waiting-submit" when attempt < 80: await Task.Delay(150); continue;
                case "waiting-submit": case "submission-unconfirmed":
                    RequiresInteraction = true; finished = true; password = "";
                    Fail("submission-unconfirmed", "学校登录函数未完成提交，请查看网页提示，补充信息后重试。"); return;
                case "waiting-ready" when attempt < 80:
                case "missing-submit" when attempt < 80: await Task.Delay(150); continue;
                case "missing-service" when attempt < 80: await Task.Delay(150); continue;
                case "missing-service":
                    RequiresInteraction = true; finished = true; password = "";
                    string? reason = null;
                    try { reason = JsonSerializer.Deserialize<string>(await View.CoreWebView2.ExecuteScriptAsync(PortalScript.ServiceFailure(activeProfile))); }
                    catch { /* Navigation can replace the diagnostic context. Keep the generic explanation. */ }
                    if (expected != generation) return;
                    Fail(PortalProblem.ServiceCode(reason), "填写的运营商 / 服务选项未能在认证页匹配，已暂停自动登录，请按弹窗向导处理。"); return;
                case "service-required":
                    RequiresInteraction = true; finished = true; password = "";
                    Fail("service-required", "认证页尚未选择运营商或服务。请在设置的“运营商 / 服务选项”中填写网页上的完整名称（如中国移动、中国联通、中国电信），保存后重新认证；也可直接在网页中手动选择并登录。"); return;
                case "filled":
                    RequiresInteraction = true; finished = true; Status?.Invoke("账号密码已填写，请在网页中手动点击登录。"); _ = WatchForCaptchaAsync(expected); return;
                case "missing-submit":
                    RequiresInteraction = true; finished = true; password = ""; Fail("missing-submit", "账号密码已填写，未识别可用的认证按钮，请在网页中手动点击登录。"); return;
                case "missing-fields" when attempt < 80: await Task.Delay(150); continue;
                case "waiting-agreement" when attempt < 80: await Task.Delay(150); continue;
                case "waiting-agreement": case "agreement-required":
                    RequiresInteraction = true; finished = true; password = "";
                    Fail("agreement-required", "网页必选勾选项尚未确认，请在认证页完成协议阅读或手动勾选后重试。"); return;
                case "manual-required": RequiresInteraction = true; finished = true; password = ""; Status?.Invoke("学校要求验证码或运营商信息，请在认证页补充。"); _ = WatchForCaptchaAsync(expected); return;
                case "waiting-ready":
                    if (!await RecoverFillAsync(expected)) Fail("waiting-ready", "学校认证参数尚未就绪。");
                    return;
                case "missing-fields":
                    if (!await RecoverFillAsync(expected)) Fail("missing-fields", "未识别登录表单，请在网页中手动登录。");
                    return;
                case null:
                    if (!await RecoverFillAsync(expected, verifyUnsubmitted: true)) Fail("script-failed", "自动填写暂时未完成。");
                    return;
                case "invalid-selector": RequiresInteraction = true; Fail("missing-fields", "认证页面暂时无法识别，请在网页中手动登录。"); return;
                case "wrong-origin" when attempt < 80: await Task.Delay(150); continue;
                case "wrong-origin": RequiresInteraction = true; Fail("waiting-ready", "认证页面仍在跳转，请等待页面加载后重新认证。"); return;
                default: RequiresInteraction = true; Fail("missing-fields", "未识别登录表单，请在网页中手动登录。"); return;
            }
        }
    }
}
