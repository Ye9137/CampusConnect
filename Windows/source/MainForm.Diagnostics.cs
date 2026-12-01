using System.Text;
using System.Text.RegularExpressions;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace CampusConnect;

internal sealed class DiagnosticLog
{
    internal const int LogLimit = 8000;
    private static readonly Regex LogAddress = new("https?://[^\\s<>\"'，。；（）]+", RegexOptions.IgnoreCase);
    private readonly Guid sessionId = Guid.NewGuid();
    private readonly DateTimeOffset started = DateTimeOffset.Now;
    private readonly long startedAt = Stopwatch.GetTimestamp();
    private readonly object sync = new();
    private readonly Queue<string> diagnostics = new();
    private string? lastDiagnostic;
    private long sequence;
    internal void Append(string message, params string?[] privateValues)
    {
        if (string.IsNullOrWhiteSpace(message)) return;
        var text = LogAddress.Replace(message, "[网址已隐藏]");
        foreach (var value in privateValues.Where(value => !string.IsNullOrEmpty(value)).OrderByDescending(value => value!.Length))
            text = text.Replace(value!, "[已隐藏]", StringComparison.OrdinalIgnoreCase);
        text = text.ReplaceLineEndings(" ").Trim();
        lock (sync) {
            if (text == lastDiagnostic) return;
            lastDiagnostic = text;
            Add("状态", text);
        }
    }

    internal void Event(string area, string details)
    {
        lock (sync) Add(area, details);
    }

    private void Add(string area, string details)
    {
        if (diagnostics.Count == LogLimit) diagnostics.Dequeue();
        diagnostics.Enqueue($"[{DateTimeOffset.Now:yyyy-MM-ddTHH:mm:ss.fffzzz}] #{++sequence:D6} +{(long)Stopwatch.GetElapsedTime(startedAt).TotalMilliseconds}ms [{area}] {details}");
    }

    internal static string ErrorDetails(Exception error)
    {
        var details = new StringBuilder();
        for (Exception? current = error; current is not null && details.Length < 550; current = current.InnerException) {
            if (details.Length != 0) details.Append(" -> ");
            details.Append(current.GetType().Name).Append($"(HRESULT=0x{current.HResult:X8}");
            if (current is System.ComponentModel.Win32Exception native) details.Append($", NativeError={native.NativeErrorCode}");
            if (current is System.Net.Http.HttpRequestException http) details.Append($", HttpError={http.HttpRequestError}");
            if (current is System.Net.Sockets.SocketException socket) details.Append($", SocketError={socket.SocketErrorCode}");
            details.Append(')');
        }
        var frames = new StackTrace(error, false).GetFrames().Take(10).Select(frame => frame.GetMethod())
            .Where(method => method?.DeclaringType is not null)
            .Select(method => $"{method!.DeclaringType!.FullName}.{method.Name}");
        var path = string.Join(" → ", frames);
        if (path.Length > 0) details.Append(" 调用位置=").Append(path);
        return details.ToString();
    }

    internal static string PortalCode(string? value) => value switch {
        "submitted" or "already-submitted" or "authenticated" or "awaiting-authentication" or "not-submitted" or
        "waiting-ready" or "waiting-submit" or "waiting-agreement" or "missing-fields" or "missing-service" or
        "missing-submit" or "invalid-selector" or "wrong-origin" or "manual-required" or "agreement-required" or
        "service-required" or "filled" or "captcha-required" or "captcha-stale" or
        "submission-unconfirmed" or "authentication-request-failed" => value,
        _ when PortalProblem.IsAuthenticationRejected(value) => "authentication-rejected",
        null => "no-result",
        _ => "unrecognized"
    };

    internal async Task SaveAsync(string destination)
    {
        var contents = new StringBuilder()
            .AppendLine($"CampusConnect {Application.ProductVersion} · Windows")
            .AppendLine($"系统 {Environment.OSVersion.Version} · OS {RuntimeInformation.OSArchitecture} · 进程 {RuntimeInformation.ProcessArchitecture} · .NET {Environment.Version}")
            .AppendLine($"会话 {sessionId:N}")
            .AppendLine($"会话开始 {started:yyyy-MM-ddTHH:mm:ss.fffzzz}")
            .AppendLine($"导出时间 {DateTimeOffset.Now:yyyy-MM-ddTHH:mm:ss.fffzzz}");
        lock (sync) {
            contents.AppendLine($"事件总数 {sequence} · 保留 {diagnostics.Count} · 已轮替 {sequence - diagnostics.Count}").AppendLine();
            foreach (var line in diagnostics) contents.AppendLine(line);
        }
        var temp = Path.Combine(Path.GetDirectoryName(destination)!, $".{Guid.NewGuid():N}.log.tmp");
        try {
            await File.WriteAllTextAsync(temp, contents.ToString(), Encoding.UTF8).ConfigureAwait(false);
            File.Move(temp, destination, overwrite: true);
        } finally { File.Delete(temp); }
    }
}

internal sealed partial class MainForm
{
    private readonly DiagnosticLog diagnostics = new();
    private bool exportingLog;

    private void AppendDiagnostic(string message) => diagnostics.Append(message, savedPassword, saved.Username,
        backupWifi?.Password, backupWifi?.Profile.Username, saved.Ssid, BackupSsid, currentSsid,
        saved.EthernetName, saved.BroadbandName, saved.ServiceOption, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));

    private void Trace(string area, string message) => diagnostics.Event(area, message);
    private void TraceProbe(string message) => Trace("联网探测", message);
    private void TraceError(string area, Exception error) => Trace(area, DiagnosticLog.ErrorDetails(error));

    private async Task ExportLogAsync()
    {
        if (exportingLog) return;
        exportingLog = true;
        try {
            using var picker = new SaveFileDialog {
                Title = "导出诊断日志", Filter = "文本文件 (*.txt)|*.txt", DefaultExt = "txt",
                FileName = $"CampusConnect-log-{DateTime.Now:yyyyMMdd-HHmmss}.txt"
            };
            if (picker.ShowDialog(this) != DialogResult.OK) return;

            await diagnostics.SaveAsync(picker.FileName);
            Record("日志已导出。");
        } finally { exportingLog = false; }
    }
}
