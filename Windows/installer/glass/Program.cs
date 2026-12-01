using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;
using Microsoft.Win32;

namespace CampusConnect.Setup;

internal static class Program
{
    private const int UseNativeWizard = 100;

    [STAThread]
    private static int Main(string[] args)
    {
        if (args.Length != 4 || !long.TryParse(args[3], out var sizeKb) || !File.Exists(args[0]))
            return UseNativeWizard;

        var dllDirectories = (AppContext.GetData("NATIVE_DLL_SEARCH_DIRECTORIES") as string ?? "")
            .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries).Prepend(AppContext.BaseDirectory);
        var loader = dllDirectories.FirstOrDefault(path => File.Exists(Path.Combine(path, "WebView2Loader.dll")));
        if (loader is not null) CoreWebView2Environment.SetLoaderDllFolderPath(loader);

        ApplicationConfiguration.Initialize();
        var scratch = Directory.CreateTempSubdirectory("CampusConnect-Setup-");
        try
        {
            using var wizard = new SetupWindow(args[0], args[1], args[2], sizeKb * 1024, scratch.FullName);
            Application.Run(wizard);
            return wizard.Ready ? wizard.ExitCode : UseNativeWizard;
        }
        finally
        {
            try { scratch.Delete(recursive: true); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}

internal sealed class SetupWindow : Form
{
    private const int CornerRadius = 26;
    private const string Origin = "https://setup.campusconnect.invalid/index.html";
    private const string UninstallKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\CampusConnect.Windows";
    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly WebView2 web = new() { Dock = DockStyle.Fill };
    private readonly string installer, version, architecture, scratch;
    private readonly long payloadBytes;
    private readonly System.Windows.Forms.Timer readiness = new() { Interval = 12000 };
    private bool installing, completed, mustReboot, closing;
    private string? installedAt;

    public bool Ready { get; private set; }
    public int ExitCode { get; private set; }

    public SetupWindow(string installer, string version, string runtime, long payloadBytes, string scratch)
    {
        this.installer = Path.GetFullPath(installer);
        this.version = version;
        architecture = runtime == "win-arm64" ? "Windows ARM64" : "Windows x64";
        this.payloadBytes = payloadBytes;
        this.scratch = scratch;
        Text = "校园 Wi-Fi 小助手 · 安装";
        Icon = Icon.ExtractAssociatedIcon(installer) ?? SystemIcons.Application;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(234, 242, 255);
        web.DefaultBackgroundColor = BackColor;
        Controls.Add(web);
        Opacity = 0;
        readiness.Tick += (_, _) => { readiness.Stop(); if (!Ready) { closing = true; Close(); } };
        Shown += async (_, _) => { readiness.Start(); await InitializeAsync(); };
        FormClosed += (_, _) => readiness.Dispose();
    }

    protected override void OnLoad(EventArgs e)
    {
        var work = Screen.FromPoint(Cursor.Position).WorkingArea;
        var padding = LogicalToDeviceUnits(12);
        var desired = LogicalToDeviceUnits(new Size(880, 550));
        var width = Math.Min(desired.Width, Math.Max(1, work.Width - 2 * padding));
        var height = Math.Min(desired.Height, Math.Max(1, work.Height - 2 * padding));
        Bounds = new Rectangle(work.Left + (work.Width - width) / 2, work.Top + (work.Height - height) / 2, width, height);
        MaximizedBounds = work;
        base.OnLoad(e);
        UpdateWindowShape();
    }

    protected override void OnSizeChanged(EventArgs e)
    {
        base.OnSizeChanged(e);
        UpdateWindowShape();
    }

    private void UpdateWindowShape()
    {
        if (!IsHandleCreated || ClientSize.Width <= 0 || ClientSize.Height <= 0) return;
        var previous = Region;
        if (WindowState == FormWindowState.Maximized)
        {
            Region = null;
        }
        else if (WindowState == FormWindowState.Normal)
        {
            var diameter = LogicalToDeviceUnits(CornerRadius * 2);
            var rounded = CreateRoundRectRgn(0, 0, ClientSize.Width + 1, ClientSize.Height + 1, diameter, diameter);
            if (rounded == IntPtr.Zero) return;
            try { Region = Region.FromHrgn(rounded); }
            finally { DeleteObject(rounded); }
        }
        if (!ReferenceEquals(previous, Region)) previous?.Dispose();
    }

    private void FitContent(JsonElement message)
    {
        if (WindowState != FormWindowState.Normal ||
            !message.TryGetProperty("height", out var height) ||
            !height.TryGetInt32(out var logicalHeight)) return;
        var work = Screen.FromHandle(Handle).WorkingArea;
        var margin = LogicalToDeviceUnits(12);
        var desired = LogicalToDeviceUnits(Math.Clamp(logicalHeight, 360, 960));
        var fitted = Math.Min(desired, Math.Max(1, work.Height - margin * 2));
        if (Math.Abs(fitted - Height) <= LogicalToDeviceUnits(1)) return;
        var top = Math.Clamp(Top + (Height - fitted) / 2, work.Top, work.Bottom - fitted);
        SetBounds(Left, top, Width, fitted);
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        if (!closing && Ready && e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            CancelSetup();
        }
        base.OnFormClosing(e);
    }

    private async Task InitializeAsync()
    {
        try
        {
            var environment = await CoreWebView2Environment.CreateAsync(userDataFolder: Path.Combine(scratch, "web"));
            if (IsDisposed) return;
            await web.EnsureCoreWebView2Async(environment);
            if (IsDisposed) return;
            var core = web.CoreWebView2;
            var settings = core.Settings;
            settings.AreHostObjectsAllowed = false;
            settings.AreDefaultContextMenusEnabled = false;
            settings.AreDevToolsEnabled = false;
            settings.AreBrowserAcceleratorKeysEnabled = false;
            settings.IsZoomControlEnabled = false;
            settings.IsStatusBarEnabled = false;
            settings.IsPasswordAutosaveEnabled = false;
            settings.IsGeneralAutofillEnabled = false;
            core.NavigationStarting += (_, e) => e.Cancel = e.Uri != Origin;
            core.NewWindowRequested += (_, e) => e.Handled = true;
            core.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
            core.DownloadStarting += (_, e) => e.Cancel = true;
            core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
            using var asset = typeof(SetupWindow).Assembly.GetManifestResourceStream("CampusConnect.Setup.Setup.html")
                ?? throw new InvalidOperationException("安装界面资源缺失。");
            using var content = new MemoryStream();
            asset.CopyTo(content);
            var bytes = content.ToArray();
            core.WebResourceRequested += (_, e) =>
            {
                bool local = e.Request.Uri == Origin;
                e.Response = environment.CreateWebResourceResponse(new MemoryStream(local ? bytes : []),
                    local ? 200 : 403, local ? "OK" : "Forbidden",
                    "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff");
            };
            core.WebMessageReceived += async (_, e) =>
            {
                if (e.Source != Origin || e.WebMessageAsJson.Length > 16384) return;
                using var document = JsonDocument.Parse(e.WebMessageAsJson);
                try { await HandleAsync(document.RootElement); }
                catch (Exception ex) when (!IsDisposed)
                {
                    Post(new { kind = "failure", text = ex.Message });
                }
            };
            core.Navigate(Origin);
        }
        catch (Exception) when (!IsDisposed)
        {
            closing = true;
            Close();
        }
    }

    private async Task HandleAsync(JsonElement command)
    {
        switch (Value(command, "command"))
        {
            case "ready":
                if (Ready) break;
                var (path, desktop, startup, menu) = ExistingSettings();
                FitContent(command);
                Ready = true;
                readiness.Stop();
                Post(new { kind = "initial", path, desktop, startup, menu, version, architecture, size = SizeText(payloadBytes) });
                Opacity = 1;
                Activate();
                break;
            case "fit":
                if (Ready) FitContent(command);
                break;
            case "disk":
                ReportDisk(Value(command, "path"));
                break;
            case "browse":
                using (var picker = new FolderBrowserDialog
                {
                    Description = "选择安装位置",
                    UseDescriptionForTitle = true,
                    SelectedPath = Value(command, "path"),
                    ShowNewFolderButton = true
                })
                    if (picker.ShowDialog(this) == DialogResult.OK)
                        Post(new { kind = "directory", path = picker.SelectedPath });
                break;
            case "install":
                if (!installing && !completed)
                    await InstallAsync(Value(command, "path"), HasChecked(command, "desktop"), HasChecked(command, "startup"), HasChecked(command, "menu"));
                break;
            case "cancel": CancelSetup(); break;
            case "finish":
                if (completed) CompleteSetup(HasChecked(command, "run"), HasChecked(command, "reboot"));
                break;
            case "minimize": WindowState = FormWindowState.Minimized; break;
            case "maximize":
                MaximizedBounds = Screen.FromHandle(Handle).WorkingArea;
                WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized;
                Post(new { kind = "windowState", maximized = WindowState == FormWindowState.Maximized });
                break;
            case "drag":
                if (WindowState == FormWindowState.Normal) { ReleaseCapture(); SendMessage(Handle, 0x00a1, 2, 0); }
                break;
        }
    }

    private (string Path, bool Desktop, bool Startup, bool Menu) ExistingSettings()
    {
        using var current = RegistryKey.OpenBaseKey(RegistryHive.CurrentUser, RegistryView.Registry64);
        using var existing = current.OpenSubKey(UninstallKey);
        using var startup = current.OpenSubKey(RunKey);
        var configured = existing?.GetValue("InstallLocation") as string;
        var path = string.IsNullOrWhiteSpace(configured)
            ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "CampusConnect")
            : configured;
        return (path, existing?.GetValue("DesktopShortcut") is not 0, startup?.GetValue("CampusConnect.Windows") is string,
            existing?.GetValue("StartMenuShortcut") is not 0);
    }

    private void ReportDisk(string path)
    {
        try
        {
            var root = Path.GetPathRoot(Path.GetFullPath(path));
            var drive = new DriveInfo(root!);
            var available = drive.AvailableFreeSpace;
            var width = Math.Clamp(Math.Ceiling(100.0 * payloadBytes / Math.Max(1, available)), 1, 100);
            Post(new { kind = "disk", free = SizeText(available), used = width });
        }
        catch (Exception ex) when (ex is ArgumentException or IOException or UnauthorizedAccessException or NotSupportedException)
        {
            Post(new { kind = "disk", free = "—", used = 0 });
        }
    }

    private async Task InstallAsync(string requested, bool desktop, bool startup, bool menu)
    {
        if (!Path.IsPathFullyQualified(requested) || requested.Contains('"'))
            throw new ArgumentException("请选择一个完整的安装路径。");
        var path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(requested));
        var file = Path.Combine(scratch, $"{Guid.NewGuid():N}.progress");
        var options = desktop ? "" : " /NODESKTOP";
        if (!menu) options += " /NOMENU";
        // NSIS treats everything after /D= as the install directory.
        var arguments = $"/S /GLASS /PROGRESS=\"{file}\" /STARTUP={(startup ? 1 : 0)}{options} /D={path}";
        installing = true;
        try
        {
            using var runner = Process.Start(new ProcessStartInfo(installer, arguments) { UseShellExecute = false })
                ?? throw new InvalidOperationException("无法启动安装程序。");
            var sent = 0;
            while (!runner.HasExited)
            {
                sent = ReadProgress(file, sent);
                await Task.Delay(150);
            }
            ReadProgress(file, sent);
            installedAt = Path.Combine(path, "CampusConnect.exe");
            if ((runner.ExitCode is not 0 and not 3010) || !File.Exists(installedAt))
            {
                var message = runner.ExitCode == 2
                    ? "小助手仍在运行。请从系统托盘退出后再安装。"
                    : $"安装未完成（结果 {runner.ExitCode}）。请核对安装位置和系统组件后重试。";
                throw new InvalidOperationException(message);
            }
            mustReboot = runner.ExitCode == 3010;
            completed = true;
            Post(new { kind = "done", reboot = mustReboot, canRun = true });
        }
        finally { installing = false; }
    }

    private int ReadProgress(string file, int sent)
    {
        try
        {
            if (!File.Exists(file)) return sent;
            using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var reader = new StreamReader(stream, Encoding.Unicode);
            var lines = reader.ReadToEnd().Split('\n');
            for (; sent < lines.Length - 1; sent++)
            {
                var line = lines[sent].TrimEnd('\r');
                var split = line.IndexOf('\t');
                if (split > 0 && int.TryParse(line.AsSpan(0, split), out var progress))
                    Post(new { kind = "progress", percent = Math.Clamp(progress, 0, 100), text = line[(split + 1)..] });
            }
        }
        catch (IOException) { }
        return sent;
    }

    private void CancelSetup()
    {
        if (installing) return;
        if (completed || MessageBox.Show(this, "确定要关闭安装向导吗？", Text, MessageBoxButtons.YesNo,
            MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.Yes)
        {
            closing = true;
            Close();
        }
    }

    private void CompleteSetup(bool run, bool reboot)
    {
        if (reboot && mustReboot)
            Process.Start(new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "shutdown.exe"), "/r /t 0") { CreateNoWindow = true });
        else if (run && installedAt is not null && !mustReboot)
        {
            var launch = new ProcessStartInfo(installedAt) { UseShellExecute = true, WorkingDirectory = Path.GetDirectoryName(installedAt)! };
            Process.Start(launch);
        }
        ExitCode = mustReboot && !reboot ? 3010 : 0;
        closing = true;
        Close();
    }

    private void Post(object message)
    {
        if (!IsDisposed) web.CoreWebView2?.PostWebMessageAsJson(JsonSerializer.Serialize(message, Json));
    }

    private static string Value(JsonElement item, string property) =>
        item.TryGetProperty(property, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString()! : "";

    private static bool HasChecked(JsonElement item, string property) =>
        item.TryGetProperty(property, out var value) && value.ValueKind == JsonValueKind.True;

    private static string SizeText(long bytes) => bytes >= 1024L * 1024 * 1024
        ? $"{bytes / (1024.0 * 1024 * 1024):F1} GB"
        : $"{bytes / (1024.0 * 1024):F0} MB";

    [DllImport("gdi32.dll", ExactSpelling = true)]
    private static extern IntPtr CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);

    [DllImport("gdi32.dll", ExactSpelling = true)]
    private static extern bool DeleteObject(IntPtr handle);

    [DllImport("user32.dll")]
    private static extern bool ReleaseCapture();
    [DllImport("user32.dll")]
    private static extern IntPtr SendMessage(IntPtr handle, uint message, IntPtr wParam, IntPtr lParam);
}
