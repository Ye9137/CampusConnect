using System.Net.NetworkInformation;
using System.Net;
using System.Net.Http.Headers;
using System.Diagnostics;

namespace CampusConnect;

internal enum PortalProbeState { Clear, Captive, Unknown }
internal sealed record PortalProbe(PortalProbeState State, string? PortalUrl = null);
internal sealed record ConnectivityObservation(InternetStatus Status, PortalProbe Portal);

internal static class Connectivity
{
    internal static string DiagnosticFinding(ConnectivityObservation observation, bool checkPortal) => observation switch {
        { Portal.State: PortalProbeState.Captive } => "HTTP 已确认校园认证拦截，检查认证环节及学校返回结果。",
        { Status: InternetStatus.Online, Portal.State: PortalProbeState.Clear } => "ICMP 可达且 HTTP 返回预期内容，本轮未检测到认证拦截。",
        { Status: InternetStatus.Online } => checkPortal
            ? "ICMP 可达；HTTP 暂无明确结论，参照 HTTP 错误码继续定位。"
            : "ICMP 可达；当前认证方式跳过网页认证探测。",
        { Portal.State: PortalProbeState.Clear } => "HTTP 已收到预期内容；ICMP 不通，检查 ICMP 策略、系统路由或代理。",
        _ => "本轮未取得联网证据；对照接口状态、ICMP 和 HTTP 的错误码与耗时。"
    };

    private static readonly Uri ProbeAddress = new("http://www.msftconnecttest.com/connecttest.txt");
    private static readonly HttpClient ProbeClient = new(new HttpClientHandler {
        UseProxy = false, AllowAutoRedirect = false,
        AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli
    }) { Timeout = Timeout.InfiniteTimeSpan };
    private static readonly Uri EntryProbeAddress = new("http://www.baidu.com/");
    private static readonly HttpClient EntryProbeClient = new(new HttpClientHandler {
        UseProxy = false, AllowAutoRedirect = false, UseCookies = false,
        AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli
    }) { Timeout = Timeout.InfiniteTimeSpan };

    public static async Task<InternetStatus> CheckAsync(Guid? interfaceId)
        => (await InspectAsync(interfaceId)).Status;

    public static async Task<ConnectivityObservation> InspectAsync(Guid? interfaceId, bool checkPortal = true, Action<string>? diagnostic = null)
    {
        var unknown = new PortalProbe(PortalProbeState.Unknown);
        if (interfaceId is null) { diagnostic?.Invoke("跳过探测：没有可用接口"); return new(InternetStatus.Unavailable, unknown); }
        try {
            if (!NetworkInterface.GetAllNetworkInterfaces().Any(n =>
                Guid.TryParse(n.Id, out var id) && id == interfaceId && n.OperationalStatus == OperationalStatus.Up)) {
                diagnostic?.Invoke("跳过探测：接口已断开");
                return new(InternetStatus.Unavailable, unknown);
            }
            // Both probes use the system route. A campus gateway may allow ICMP
            // before login, so an explicit captive HTTP result overrides ping.
            using var ping = new Ping();
            return await CheckWithPortalAsync(
                async () => {
                    var started = Stopwatch.GetTimestamp();
                    try {
                        var reply = await ping.SendPingAsync("www.baidu.com", 3000);
                        diagnostic?.Invoke($"ICMP status={reply.Status} rttMs={reply.RoundtripTime} elapsedMs={ElapsedMs(started)}");
                        return reply.Status;
                    } catch (Exception ex) {
                        diagnostic?.Invoke($"ICMP 失败 {ProbeError(ex)} elapsedMs={ElapsedMs(started)}");
                        throw;
                    }
                },
                checkPortal ? () => ProbePortalAsync(diagnostic) : () => Task.FromResult(unknown));
        } catch (NetworkInformationException ex) {
            diagnostic?.Invoke($"读取接口失败 {ProbeError(ex)} nativeError={ex.ErrorCode}");
            return new(InternetStatus.Unavailable, unknown);
        }
    }

    private static long ElapsedMs(long start) => (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds;
    private static string ProbeError(Exception error)
    {
        var details = $"type={error.GetType().Name} hresult=0x{error.HResult:X8}";
        if (error is HttpRequestException http) details += $" httpError={http.HttpRequestError}";
        if (error.InnerException is System.Net.Sockets.SocketException socket) details += $" socketError={socket.SocketErrorCode}";
        return details;
    }

    internal static async Task<ConnectivityObservation> CheckWithPortalAsync(
        Func<Task<IPStatus>> ping, Func<Task<PortalProbe>> portal, TimeSpan? timeout = null)
    {
        var pingTask = CheckWithPingAsync(ping, timeout);
        async Task<PortalProbe> ReadPortal() {
            try { return await portal().WaitAsync(timeout ?? TimeSpan.FromSeconds(5)); }
            catch { return new(PortalProbeState.Unknown); }
        }
        var portalTask = ReadPortal();
        await Task.WhenAll(pingTask, portalTask);
        var result = await portalTask;
        return new(result.State == PortalProbeState.Captive ? InternetStatus.Unavailable : await pingTask, result);
    }

    internal static PortalProbe ClassifyPortalResponse(int status, Uri address, Uri? location, string body)
    {
        if (status is 301 or 302 or 303 or 307 or 308) {
            Uri? destination = location is null ? null : location.IsAbsoluteUri ? location : new Uri(address, location);
            var url = destination is not null && CampusProfile.Origin(destination.AbsoluteUri) is not null
                ? destination.AbsoluteUri : null;
            return new(PortalProbeState.Captive, url);
        }
        if (status == 511) return new(PortalProbeState.Captive);
        if (status != 200) return new(PortalProbeState.Unknown);
        return new(body.Trim() == "Microsoft Connect Test" ? PortalProbeState.Clear : PortalProbeState.Captive);
    }

    internal static async Task<PortalProbe> ProbePortalAsync(Action<string>? diagnostic = null)
    {
        var started = Stopwatch.GetTimestamp();
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(4));
        try {
            using var request = new HttpRequestMessage(HttpMethod.Get, ProbeAddress);
            request.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true, NoStore = true };
            using var response = await ProbeClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token);
            string body = "";
            if (response.StatusCode == HttpStatusCode.OK) {
                await using var content = await response.Content.ReadAsStreamAsync(timeout.Token);
                var bytes = new byte[512]; var size = 0;
                while (size < bytes.Length) {
                    var count = await content.ReadAsync(bytes.AsMemory(size), timeout.Token);
                    if (count == 0) break;
                    size += count;
                }
                body = System.Text.Encoding.UTF8.GetString(bytes, 0, size);
            }
            var result = ClassifyPortalResponse((int)response.StatusCode, ProbeAddress, response.Headers.Location, body);
            diagnostic?.Invoke($"HTTP Microsoft 探测 status={(int)response.StatusCode} classification={result.State} redirect={response.Headers.Location is not null} elapsedMs={ElapsedMs(started)}");
            return result;
        } catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or IOException) {
            diagnostic?.Invoke($"HTTP Microsoft 探测失败 {ProbeError(ex)} elapsedMs={ElapsedMs(started)}");
            return new(PortalProbeState.Unknown);
        }
    }

    internal static bool IsPublicProbeHost(Uri uri)
    {
        var host = uri.IdnHost.TrimEnd('.');
        return new[] { "baidu.com", "msftconnecttest.com", "msftncsi.com", "hao123.com", "msn.cn", "msn.com" }.Any(domain =>
            host.Equals(domain, StringComparison.OrdinalIgnoreCase) ||
            host.EndsWith("." + domain, StringComparison.OrdinalIgnoreCase));
    }

    internal static bool IsUsablePortalEntry(string? address)
    {
        if (address is null || CampusProfile.Origin(address) is null) return false;
        var uri = new Uri(address, UriKind.Absolute);
        // Public probe services can redirect HTTP to their own HTTPS site.
        // That redirect is not evidence of a campus authentication entry.
        if (IsPublicProbeHost(uri)) return false;
        if (DrcomPortal.IsStatusAddress(address) || DrcomPortal.IsUsageAddress(address) || uri.AbsolutePath.Equals("/F.htm", StringComparison.OrdinalIgnoreCase)) return false;
        if (IsSrunSuccessAddress(address)) return false;
        if (!IsEportalAddress(uri)) return true;
        var path = uri.AbsolutePath.TrimEnd('/');
        return !path.EndsWith("/success.jsp", StringComparison.OrdinalIgnoreCase)
            && !path.Contains("redirectortosuccess", StringComparison.OrdinalIgnoreCase)
            && !(path.EndsWith("/index.jsp", StringComparison.OrdinalIgnoreCase) && uri.Query.Length <= 1);
    }

    internal static bool IsSrunSuccessAddress(string? address)
        => Uri.TryCreate(address, UriKind.Absolute, out var uri) &&
            uri.AbsolutePath.TrimEnd('/') is "/srun_portal_success" or "/srun_portal_success_mobile";

    private static bool IsEportalAddress(Uri address)
        => address.AbsolutePath.StartsWith("/eportal/", StringComparison.OrdinalIgnoreCase)
            || address.AbsolutePath.Equals("/eportal", StringComparison.OrdinalIgnoreCase);

    public static Task<string?> DiscoverPortalEntryAsync(string savedEntry, string? observedEntry, Action<string>? diagnostic = null)
        => DiscoverPortalEntryAsync(savedEntry, observedEntry,
            (request, token) => EntryProbeClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token), diagnostic: diagnostic);

    // Only discover the gateway's current entry; never send credentials or invent
    // userip/wlanuserip or wired/wireless parameters from a previous session.
    internal static async Task<string?> DiscoverPortalEntryAsync(string savedEntry, string? observedEntry,
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> send, TimeSpan? timeout = null, Action<string>? diagnostic = null)
    {
        if (IsUsablePortalEntry(observedEntry)) { diagnostic?.Invoke("入口探测：沿用本轮 HTTP 探测发现的认证入口"); return observedEntry; }
        var probes = new List<Uri> { EntryProbeAddress };
        if (CampusProfile.Origin(savedEntry) is { } origin &&
            (IsEportalAddress(new Uri(savedEntry, UriKind.Absolute)) || DrcomPortal.IsUsageAddress(savedEntry)))
            probes.Add(new Uri(origin + "/"));
        foreach (var address in probes) {
            var started = Stopwatch.GetTimestamp();
            var source = address == EntryProbeAddress ? "baidu" : "configured-gateway";
            using var deadline = new CancellationTokenSource(timeout ?? TimeSpan.FromSeconds(4));
            try {
                using var request = new HttpRequestMessage(HttpMethod.Get, address);
                request.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true, NoStore = true };
                using var response = await send(request, deadline.Token).WaitAsync(deadline.Token);
                var location = response.Headers.Location;
                var candidate = (int)response.StatusCode is (301 or 302 or 303 or 307 or 308) && location is not null
                    ? (location.IsAbsoluteUri ? location : new Uri(address, location)).AbsoluteUri : null;
                var accepted = IsUsablePortalEntry(candidate);
                diagnostic?.Invoke($"HTTP 入口探测 source={source} status={(int)response.StatusCode} redirect={location is not null} accepted={accepted} elapsedMs={ElapsedMs(started)}");
                if (accepted) return candidate;
            } catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or IOException or UriFormatException) {
                diagnostic?.Invoke($"HTTP 入口探测失败 source={source} {ProbeError(ex)} elapsedMs={ElapsedMs(started)}");
                // A probe can be unavailable independently of the campus gateway.
                // Continue to the configured ePortal origin; callers decide how to
                // handle absence instead of receiving the stale saved entry.
            }
        }
        diagnostic?.Invoke("入口探测结束：未找到可用的新入口");
        return null;
    }

    internal static async Task<InternetStatus> CheckWithPingAsync(Func<Task<IPStatus>> send, TimeSpan? timeout = null)
    {
        try {
            var status = await send().WaitAsync(timeout ?? TimeSpan.FromSeconds(4));
            return status == IPStatus.Success ? InternetStatus.Online : InternetStatus.Unavailable;
        } catch (Exception ex) when (ex is PingException or TimeoutException or OperationCanceledException or
                                    System.Net.Sockets.SocketException or InvalidOperationException) {
            return InternetStatus.Unavailable;
        }
    }
}

internal sealed record NetworkLink(Guid Id, string Name, NetworkInterfaceType Type, OperationalStatus Status);

// Ethernet link detection must work before DHCP / PPPoE / 802.1X has supplied an IP address.
internal static class CampusNetwork
{
    internal static bool IsWiredInterface(NetworkInterfaceType type, OperationalStatus status)
        => status == OperationalStatus.Up && type is NetworkInterfaceType.Ethernet
            or NetworkInterfaceType.GigabitEthernet or NetworkInterfaceType.FastEthernetFx
            or NetworkInterfaceType.FastEthernetT;
    public static IReadOnlyList<NetworkLink> ReadLinks()
    {
        try {
            return NetworkInterface.GetAllNetworkInterfaces().Where(n => Guid.TryParse(n.Id, out _))
                .Select(n => new NetworkLink(Guid.Parse(n.Id), n.Name, n.NetworkInterfaceType, n.OperationalStatus)).ToArray();
        } catch (NetworkInformationException) { return []; }
    }
    internal static NetworkLink? SelectEthernet(string preferred, IEnumerable<NetworkLink> links)
        => links.FirstOrDefault(n => IsWiredInterface(n.Type, n.Status)
            && (string.IsNullOrEmpty(preferred) || n.Name.Equals(preferred, StringComparison.OrdinalIgnoreCase)));
    internal static NetworkLink? SelectPpp(string name, IEnumerable<NetworkLink> links)
        => links.FirstOrDefault(n => n.Type == NetworkInterfaceType.Ppp && n.Status == OperationalStatus.Up
            && !string.IsNullOrWhiteSpace(name) && n.Name.Equals(name, StringComparison.OrdinalIgnoreCase));
    public static Guid? ReadWiredInterface() => SelectEthernet("", ReadLinks())?.Id;
    public static NetworkLink? ReadPhysicalLink(CampusProfile profile) => SelectEthernet(profile.WiredAuth == "pppoe" ? "" : profile.EthernetName, ReadLinks());
    public static Guid? ReadWiredInterface(CampusProfile profile)
    {
        var links = ReadLinks();
        var ethernet = SelectEthernet(profile.WiredAuth == "pppoe" ? "" : profile.EthernetName, links);
        return ethernet is null ? null : profile.WiredAuth == "pppoe" ? SelectPpp(profile.BroadbandName, links)?.Id : ethernet.Id;
    }
    public static Task<bool> IsAvailableAsync(CampusProfile profile)
        => IsAvailableAsync(profile, () => ReadWiredInterface(profile), WifiService.ReadCurrentAsync);
    internal static async Task<bool> IsAvailableAsync(CampusProfile profile,
        Func<Guid?> readWired, Func<string?, Task<string?>> readWifi)
        => profile.IsWired ? readWired() is not null
            : profile.MatchesNetwork(await readWifi(profile.Ssid), false);
    public static Task<Guid?> ReadInterfaceAsync(CampusProfile profile)
        => profile.IsWired ? Task.FromResult(ReadWiredInterface(profile)) : WifiService.ReadInterfaceAsync(profile.Ssid);
}
