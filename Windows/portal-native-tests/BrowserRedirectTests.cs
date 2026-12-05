using CampusConnect;
using Microsoft.Web.WebView2.Core;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Collections.Concurrent;

internal static class BrowserRedirectTests
{
    // Only the campus-adapter check is substituted. The production controller,
    // WebView2 callbacks, injected scripts and document lifecycle run unchanged.
    public static void Run(Action<bool, string> expect)
    {
        using var server = new FixtureServer();
        using var form = new Form { Width = 1000, Height = 700, ShowInTaskbar = false };
        var data = Path.Combine(Path.GetTempPath(), "CampusConnect-redirect-" + Guid.NewGuid().ToString("N"));
        var portal = new PortalController(() => CoreWebView2Environment.CreateAsync(null, data,
            new CoreWebView2EnvironmentOptions(PortalBrowserPolicy.Arguments)), _ => Task.FromResult(true));
        form.Controls.Add(portal.View);
        Exception? failure = null;
        form.Shown += async (_, _) => {
            try {
                var notices = new List<PortalProblem>();
                var diagnostics = new List<string>();
                var statuses = new List<string>();
                portal.Problem += notices.Add;
                portal.Diagnostic += diagnostics.Add;
                portal.Status += statuses.Add;
                var profile = new CampusProfile { Ssid = "Fixture-Campus", PortalUrl = server.Url("127.0.0.1", "/entry"),
                    Username = "fixture-user", AutoSubmit = true, Automatic = true };
                await portal.OpenAsync(profile, "fixture-secret");
                expect(!portal.View.CoreWebView2.Profile.IsInPrivateModeEnabled && portal.View.CoreWebView2.Profile.ProfileName.Equals(PortalBrowserPolicy.ProfileName, StringComparison.OrdinalIgnoreCase), "HTTP portal uses its own normal profile instead of InPrivate HTTPS-First mode");
                await Until(async () => {
                    if (notices.Count > 0) throw new Exception("Redirect raised a blocking notice: " + notices[0].Code);
                    if (server.Records.Count < 2 || !portal.Address.Contains("/second")) return false;
                    return JsonSerializer.Deserialize<int>(await portal.View.CoreWebView2.ExecuteScriptAsync("window.clicks || 0")) == 1;
                }, TimeSpan.FromSeconds(65));
                expect(server.Requests.Count(url => url.Contains("/bounce")) == 12, "native WebView2 follows more than ten redirects with host revisits");
                expect(server.Records.Count == 2 && server.Records.All(body => body == "[\"fixture-user\",\"fixture-secret\"]"), "both login documents receive the original account after slow redirect and popup");
                expect(notices.Count == 0, "31-second intermediate page and login popup never open the failure wizard");
                expect(profile.PortalUrl.EndsWith("/entry"), "native flow does not replace the saved entry");
                portal.ConfirmInternetAccess();
                expect(!portal.RequiresInteraction && !portal.IsAuthenticating, "actual connectivity confirmation finishes the redirected login attempt");

                // Reproduce a slow post-login landing failure after the network probe wins.
                var completed = new TaskCompletionSource<bool>();
                void LandingCompleted(object? _, CoreWebView2NavigationCompletedEventArgs e) { if (e.HttpStatusCode == 404) completed.TrySetResult(true); }
                portal.View.CoreWebView2.NavigationCompleted += LandingCompleted;
                portal.View.CoreWebView2.Navigate(server.Url("localhost", "/landing-error"));
                await Until(() => Task.FromResult(server.Requests.Any(url => url == "/landing-error")), TimeSpan.FromSeconds(10));
                portal.ConfirmInternetAccess();
                server.ReleaseLandingFailure.TrySetResult(true);
                await completed.Task.WaitAsync(TimeSpan.FromSeconds(10));
                portal.View.CoreWebView2.NavigationCompleted -= LandingCompleted;
                expect(notices.Count == 0 && portal.CurrentProblem is null && !portal.RequiresInteraction,
                    "a real late HTTP 404 cannot reopen the wizard after internet confirmation");

                // AutoSubmit=false must still fill the new destination after navigation.
                portal.Stop(clearView: false);
                await portal.OpenAsync(profile with { AutoSubmit = false, PortalUrl = server.Url("127.0.0.1", "/manual") }, "fixture-secret");
                await Until(async () => JsonSerializer.Deserialize<string>(await portal.View.CoreWebView2.ExecuteScriptAsync(
                    "document.querySelector('input[type=password]')?.value || ''")) == "fixture-secret", TimeSpan.FromSeconds(10));
                portal.View.CoreWebView2.Navigate(server.Url("localhost", "/manual-next"));
                await Until(async () => portal.Address.Contains("/manual-next") && JsonSerializer.Deserialize<string>(
                    await portal.View.CoreWebView2.ExecuteScriptAsync("document.querySelector('input[type=password]')?.value || ''")) == "fixture-secret", TimeSpan.FromSeconds(10));
                expect(server.Records.Count == 2 && portal.RequiresInteraction, "manual mode follows and fills another host without submitting");
                // The supplied working client accepts ePortal's original
                // doauthen handler without requiring AuthInterFace.login.
                await portal.OpenAsync(profile with { PortalUrl = server.Url("localhost", "/eportal/index.jsp?t=wire-v2&userip=fixture") }, "fixture-secret");
                await Until(() => Task.FromResult(server.Records.Count == 3 && portal.Address.Contains("/eportal/success.jsp")), TimeSpan.FromSeconds(15));
                expect(server.Records.Last() == "[\"fixture-user\",\"fixture-secret\"]",
                    "production WebView2 updates keyup-driven ePortal fields and invokes the school doauthen handler without AuthInterFace");
                expect(notices.Count == 0, "alternate ePortal implementation does not produce a login failure guide");
                await portal.OpenAsync(profile with { PortalUrl = server.Url("localhost", "/eportal/index.jsp?fixture=named-load") }, "fixture-secret");
                await Until(() => Task.FromResult(server.Records.Count == 4), TimeSpan.FromSeconds(15));
                expect(JsonSerializer.Deserialize<string>(await portal.View.CoreWebView2.ExecuteScriptAsync("document.readyState")) == "interactive",
                    "native Jiangnong-shaped named initialization can submit while its background image is still pending");
                expect(JsonSerializer.Deserialize<int[]>(await portal.View.CoreWebView2.ExecuteScriptAsync("[window.infoCalls,window.serviceCalls]"))!.SequenceEqual(new[] { 1, 1 }),
                    "native named initialization awaits both school callbacks and runs each once");
                server.ReleaseBackground.TrySetResult(true);
                await Until(async () => JsonSerializer.Deserialize<string>(await portal.View.CoreWebView2.ExecuteScriptAsync("document.readyState")) == "complete", TimeSpan.FromSeconds(10));
                expect(JsonSerializer.Deserialize<int[]>(await portal.View.CoreWebView2.ExecuteScriptAsync("[window.infoCalls,window.serviceCalls]"))!.SequenceEqual(new[] { 1, 1 }) && server.Records.Count == 4,
                    "late background completion cannot repeat named page initialization or submit twice");
                // The same HTTP error before confirmation must still be actionable.
                await portal.OpenAsync(profile with { PortalUrl = server.Url("localhost", "/landing-error") }, "fixture-secret");
                await Until(() => Task.FromResult(notices.Count > 0), TimeSpan.FromSeconds(10));
                expect(portal.CurrentProblem?.Code == "load-failed" && portal.CurrentProblem.Summary.Contains("HTTP 404"),
                    "a genuine pre-login HTTP 404 retains guidance and the concrete HTTP status");

                var retryUrl = server.Url("127.0.0.1", "/stale");
                var cookieManager = portal.View.CoreWebView2.CookieManager;
                cookieManager.AddOrUpdateCookie(cookieManager.CreateCookie("fixture-stale", "1", "127.0.0.1", "/"));
                await portal.OpenAsync(profile with { PortalUrl = retryUrl }, "fixture-secret");
                await Until(async () => server.StaleCookies.Count >= 2 &&
                    JsonSerializer.Deserialize<int>(await portal.View.CoreWebView2.ExecuteScriptAsync("window.clicks || 0")) == 1,
                    TimeSpan.FromSeconds(25));
                expect(server.StaleCookies.SequenceEqual(new[] { true, false }), "fill recovery opens the original entry once, after removing the stale cookie");
                expect(server.Requests.Count(url => url == "/stale.js") == 2, "fill recovery fetches a fresh copy of the cached script");
                expect(portal.CurrentProblem is null, "successful fill recovery never opens the failure wizard");

                await portal.OpenAsync(profile with { PortalUrl = server.Url("127.0.0.1", "/unfillable") }, "fixture-secret");
                await Until(() => Task.FromResult(server.Requests.Count(url => url == "/unfillable") >= 3), TimeSpan.FromSeconds(75));
                expect(portal.CurrentProblem is null, "a second persistent fill failure reopens the entry again");
                portal.Stop();
                var stoppedCount = server.Requests.Count(url => url == "/unfillable");
                await Task.Delay(PortalRetryPolicy.Cooldown + TimeSpan.FromSeconds(1));
                expect(!portal.IsActive && server.Requests.Count(url => url == "/unfillable") == stoppedCount,
                    "stopping during retry prevents another entry load");
                expect(diagnostics.Any(line => line.Contains("http=404")) &&
                    diagnostics.Any(line => line.Contains("status=missing-fields")) &&
                    diagnostics.Any(line => line.Contains("浏览器数据清理结束 success=True")) &&
                    diagnostics.Any(line => line.Contains("重新打开入口 retry=2")),
                    "real WebView2 logs distinguish HTTP loading errors, browser-data recovery and persistent form failures");
                expect(diagnostics.All(line => !line.Contains("fixture-secret") && !line.Contains("fixture-user") && !line.Contains("127.0.0.1")),
                    "diagnostics omit actual portal addresses and credentials while tracking recovery");
                var srunResult = server.Url("127.0.0.1", "/srun_portal_success?ac_id=live");
                var confirmed = 0;
                portal.Submitted += () => confirmed++;
                await portal.OpenAsync(profile with { PortalUrl = srunResult }, "fixture-secret");
                await Until(() => Task.FromResult(confirmed == 1 && portal.Address == srunResult &&
                    !portal.RequiresInteraction && portal.CurrentProblem is null), TimeSpan.FromSeconds(15));
                expect(server.SrunRecords.SequenceEqual(new[] { "[\"fixture-user\",\"fixture-secret\",\"?ac_id=live\"]" }),
                    "SRun Pro offline status redirects back to its account form, preserves the live query and submits once");
                expect(portal.Address == srunResult && !portal.RequiresInteraction && portal.CurrentProblem is null,
                    "SRun Pro delayed live usage fields confirm authentication on the result page");

                var srunIndex = server.Url("127.0.0.1", "/srun-index");
                var srunIndexSuccess = server.Url("127.0.0.1", "/srun_portal_success?ac_id=1&theme=pro");
                await portal.OpenAsync(profile with { PortalUrl = srunIndex }, "fixture-secret");
                await Until(() => Task.FromResult(portal.Address == srunIndexSuccess && !portal.RequiresInteraction), TimeSpan.FromSeconds(15));
                expect(portal.CurrentProblem is null,
                    "SRun Pro index_1.html meta refresh redirects to login and confirms on success page");

                statuses.Clear();
                var srunReject = server.Url("127.0.0.1", "/srun_portal_pc?ac_id=reject");
                await portal.OpenAsync(profile with { PortalUrl = srunReject }, "fixture-secret");
                await Until(() => Task.FromResult(portal.CurrentProblem is not null), TimeSpan.FromSeconds(10));
                expect(portal.CurrentProblem?.Code == "authentication-rejected" && statuses.Any(s => s.Contains("E2553")) && portal.RequiresInteraction,
                    "SRun Pro confirm rejection dialog surfaces authentication-rejected:E2553 immediately without waiting for timeout");

                portal.Stop();
                expect(!portal.IsActive && !portal.IsAuthenticating, "Stop cancels all redirected work");
            } catch (Exception ex) { failure = ex; }
            finally { portal.Stop(clearView: false); form.Close(); }
        };
        Application.Run(form);
        portal.View.Dispose();
        if (failure is not null) throw new Exception("Native redirect browser test failed.", failure);
        Console.WriteLine("PASS: production WebView2 slow redirect, 12-hop cross-host chain, login popup, second login document and manual mode.");
    }

    private static async Task Until(Func<Task<bool>> ready, TimeSpan timeout)
    {
        var deadline = DateTimeOffset.UtcNow + timeout;
        while (DateTimeOffset.UtcNow < deadline) {
            if (await ready()) return;
            await Task.Delay(100);
        }
        throw new TimeoutException("Native redirect fixture did not finish within " + timeout);
    }

    private sealed class FixtureServer : IDisposable
    {
        private readonly TcpListener listener = new(IPAddress.Loopback, 0);
        private readonly CancellationTokenSource cancellation = new();
        public readonly ConcurrentQueue<string> Requests = new();
        public readonly ConcurrentQueue<string> Records = new();
        public readonly ConcurrentQueue<string> SrunRecords = new();
        public readonly ConcurrentQueue<bool> StaleCookies = new();
        public readonly TaskCompletionSource<bool> ReleaseLandingFailure = new();
        public readonly TaskCompletionSource<bool> ReleaseBackground = new();
        public string Url(string host, string path) => $"http://{host}:{((IPEndPoint)listener.LocalEndpoint).Port}{path}";
        public FixtureServer() { listener.Start(); _ = Serve(); }
        public void Dispose() { cancellation.Cancel(); listener.Stop(); cancellation.Dispose(); }
        private async Task Serve()
        {
            try {
                while (!cancellation.IsCancellationRequested) {
                    var client = await listener.AcceptTcpClientAsync(cancellation.Token);
                    _ = Respond(client);
                }
            } catch (OperationCanceledException) { }
        }
        private async Task Respond(TcpClient client)
        {
            using (client) {
                try {
                    using var stream = client.GetStream();
                    using var reader = new StreamReader(stream, Encoding.UTF8, leaveOpen: true);
                    var first = await reader.ReadLineAsync();
                    if (first is null) return;
                    var target = first.Split(' ')[1];
                    var uri = new Uri(Url("127.0.0.1", target));
                    Requests.Enqueue(target);
                    var length = 0;
                    var staleCookie = false;
                    string? header;
                    while (!string.IsNullOrEmpty(header = await reader.ReadLineAsync())) {
                        if (header.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase)) length = int.Parse(header.Split(':')[1]);
                        if (header.StartsWith("Cookie:", StringComparison.OrdinalIgnoreCase) && header.Contains("fixture-stale=1")) staleCookie = true;
                    }
                    if (length > 0) {
                        var body = new char[length];
                        await reader.ReadBlockAsync(body, 0, length);
                        if (uri.AbsolutePath == "/record") Records.Enqueue(new string(body));
                        if (uri.AbsolutePath == "/srun-record") SrunRecords.Enqueue(new string(body));
                    }
                    var status = "200 OK"; var extra = ""; var html = ""; var contentType = "text/html; charset=utf-8";
                    if (uri.AbsolutePath == "/landing-error") {
                        await ReleaseLandingFailure.Task.WaitAsync(cancellation.Token);
                        status = "404 Not Found"; html = "Landing page unavailable";
                    }
                    else if (uri.AbsolutePath == "/entry") { status = "302 Found"; extra = "Location: " + Url("localhost", "/bounce?step=0") + "\r\n"; }
                    else if (uri.AbsolutePath == "/bounce") {
                        var step = int.Parse(uri.Query.Split('=')[1]);
                        if (step < 11) { status = "302 Found"; extra = "Location: " + Url(step % 2 == 0 ? "127.0.0.1" : "localhost", "/bounce?step=" + (step + 1)) + "\r\n"; }
                        else html = "<p>Waiting for school login</p><script>setTimeout(()=>location.replace(" + JsonSerializer.Serialize(Url("localhost", "/login?ticket=fixture")) + "),31000)</script>";
                    }
                    else if (uri.AbsolutePath == "/fixture-background") {
                        await ReleaseBackground.Task.WaitAsync(cancellation.Token);
                        status = "204 No Content";
                    }
                    else if (uri.AbsolutePath is "/stale" or "/unfillable") {
                        if (uri.AbsolutePath == "/stale") StaleCookies.Enqueue(staleCookie);
                        extra = "Cache-Control: no-store\r\n";
                        html = "<input id=username><input type=password><button id=login type=button>登录</button>"
                            + "<script>window.clicks=0;login.onclick=()=>clicks++;</script>"
                            + (uri.AbsolutePath == "/stale" ? "<script src='/stale.js'></script>"
                                : "<script>username.oninput=()=>{username.value=''};</script>");
                    }
                    else if (uri.AbsolutePath == "/stale.js") {
                        contentType = "application/javascript";
                        extra = "Cache-Control: max-age=3600\r\n";
                        html = staleCookie ? "username.oninput=()=>{username.value=''};" : "void 0;";
                    }
                    else if (uri.AbsolutePath == "/eportal/index.jsp" && uri.Query.Contains("fixture=named-load")) {
                        html = "<img src='/fixture-background'><input id=username><input id=pwd type=password><a id=loginLink onclick='doauthen()'>登录</a><script>window.infoCalls=0;window.serviceCalls=0;window.AuthInterFace={pageInfo(q,cb){infoCalls++;cb({})},getServices(q,cb){serviceCalls++;cb({})},login(record,cb){fetch('/record',{method:'POST',body:JSON.stringify(record)}).then(()=>cb({result:'success'}))}};function fillData(){AuthInterFace.pageInfo('',()=>{})}function getServices(){AuthInterFace.getServices('',()=>{})}function autosize(){}function initPage() { fillData(); getServices(); autosize(); }addEventListener('load',initPage,false);window.doauthen=()=>AuthInterFace.login([username.value,pwd.value],()=>{});</script>";
                    }
                    else if (uri.AbsolutePath == "/eportal/index.jsp") {
                        html = "<input id=username><input id=pwd type=password><a id=loginLink onclick='doauthen()'>登录</a><script>window.typed={};for(const id of ['username','pwd'])document.getElementById(id).onkeyup=()=>typed[id]=document.getElementById(id).value;window.doauthen=()=>{if(!typed.username||!typed.pwd)return;fetch('/record',{method:'POST',body:JSON.stringify([typed.username,typed.pwd])}).then(()=>location.href='/eportal/success.jsp?userIndex=fixture')};</script>";
                    }
                    else if (uri.AbsolutePath == "/srun-index") {
                        html = "<meta http-equiv=\"refresh\" content=\"0;url=/srun_portal_pc?ac_id=1&amp;theme=pro\">";
                    }
                    else if (uri.AbsolutePath == "/srun_portal_pc") {
                        var isReject = uri.Query.Contains("ac_id=reject");
                        var clickHandler = isReject
                            ? "document.querySelector('#srun-reject-dialog').classList.add('active'); document.querySelector('#srun-reject-dialog .section').textContent = 'E2553: Password is error.';"
                            : "fetch('/srun-record', { method:'POST', body:JSON.stringify([value('#username'), value('#password'), location.search]) }).then(() => location.href = '/srun_portal_success' + location.search);";
                        html = $$"""
                            <main id="app"><section class="panel-login">
                              <select id="change-lang"><option value="zh-CN">中文</option></select>
                              <input type="text" id="username"><input type="password" id="password">
                              <input type="checkbox" id="remember">
                              <div class="panel-captcha" style="display:none"><input id="captcha"><div id="captchaImg"></div></div>
                              <button type="button" id="login-account">登录</button>
                            </section></main>
                            <div id="srun-reject-dialog" class="component dialog confirm"><div class="content"><div class="section"></div></div></div>
                            <script>
                              var Portal = class { login() {} };
                              document.querySelector('#login-account').onclick = () => {
                                const value = selector => document.querySelector(selector).value;
                                {{clickHandler}}
                              };
                            </script>
                            """;
                    }
                    else if (uri.AbsolutePath == "/srun_portal_success") {
                        html = """
                            <main id="app"><section class="panel-login">
                              <span class="value" id="username">-</span><span class="value" id="used-time">-</span>
                              <button type="button" id="logout">注销</button>
                            </section></main>
                            """;
                        html += SrunRecords.IsEmpty
                            ? "<script>setTimeout(() => location.replace('/srun_portal_pc' + location.search), 250);</script>"
                            : "<script>setTimeout(() => { document.querySelector('#username').textContent = 'fixture-user'; document.querySelector('#used-time').textContent = '00:01'; }, 600);</script>";
                    }
                    else if (uri.AbsolutePath == "/eportal/success.jsp") { html = "<p>School authentication completed</p>"; }
                    else if (uri.AbsolutePath is "/login" or "/second" or "/manual" or "/manual-next") {
                        var next = uri.AbsolutePath == "/login" ? ".then(()=>window.open(" + JsonSerializer.Serialize(Url("127.0.0.1", "/second")) + ",'_blank'))" : "";
                        html = "<input name=username><input type=password><button id=login type=button>连接</button><script>window.clicks=0;login.onclick=()=>{clicks++;fetch('/record',{method:'POST',body:JSON.stringify([document.querySelector('[name=username]').value,document.querySelector('[type=password]').value])})" + next + "}</script>";
                    }
                    var bytes = Encoding.UTF8.GetBytes(html);
                    await stream.WriteAsync(Encoding.ASCII.GetBytes($"HTTP/1.1 {status}\r\nContent-Type: {contentType}\r\nContent-Length: {bytes.Length}\r\n{extra}Connection: close\r\n\r\n"));
                    await stream.WriteAsync(bytes);
                } catch (IOException) { }
            }
        }
    }
}
