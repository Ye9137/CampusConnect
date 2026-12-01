using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace CampusConnect;

internal sealed partial class MainForm
{
    private const int FrameRadius = 16;
    private const int NonClientCalculateSize = 0x0083;
    private const int NonClientLeftButtonDown = 0x00a1;
    private FormWindowState? lastWindowState;

    protected override CreateParams CreateParams
    {
        get
        {
            const int sizeBox = 0x00040000, systemMenu = 0x00080000;
            const int minimizeBox = 0x00020000, maximizeBox = 0x00010000;
            var parameters = base.CreateParams;
            parameters.Style |= sizeBox | systemMenu | minimizeBox | maximizeBox;
            return parameters;
        }
    }

    protected override void OnLoad(EventArgs e)
    {
        var workArea = Screen.FromHandle(Handle).WorkingArea;
        var margin = LogicalToDeviceUnits(16);
        var available = new Size(Math.Max(1, workArea.Width - 2 * margin), Math.Max(1, workArea.Height - 2 * margin));
        MinimumSize = Fit(LogicalToDeviceUnits(new Size(760, 510)), available);
        var initial = Fit(LogicalToDeviceUnits(new Size(1000, 640)), available);
        MaximizedBounds = workArea;
        Bounds = new Rectangle(workArea.Left + (workArea.Width - initial.Width) / 2,
            workArea.Top + (workArea.Height - initial.Height) / 2, initial.Width, initial.Height);
        base.OnLoad(e);
        UpdateWindowShape();
    }

    private static Size Fit(Size requested, Size available) =>
        new(Math.Min(requested.Width, available.Width), Math.Min(requested.Height, available.Height));

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        ApplyWindowPalette();
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
        {
            const int borderColor = 34;
            var noBorder = unchecked((int)0xfffffffe);
            DwmSetWindowAttribute(Handle, borderColor, in noBorder, sizeof(int));
        }
        UpdateWindowShape();
    }

    protected override void OnResize(EventArgs e)
    {
        base.OnResize(e);
        UpdateWindowShape();
        if (uiReady) PushWindowState();
    }

    private void UpdateWindowShape()
    {
        if (!IsHandleCreated || ClientSize.Width <= 0 || ClientSize.Height <= 0 ||
            WindowState == FormWindowState.Minimized) return;

        var previous = Region;
        if (WindowState == FormWindowState.Maximized)
        {
            Region = null;
        }
        else
        {
            var diameter = LogicalToDeviceUnits(FrameRadius * 2);
            var rounded = CreateRoundRectRgn(0, 0, ClientSize.Width + 1, ClientSize.Height + 1, diameter, diameter);
            if (rounded == IntPtr.Zero) return;
            try { Region = Region.FromHrgn(rounded); }
            finally { DeleteObject(rounded); }
        }
        if (!ReferenceEquals(previous, Region)) previous?.Dispose();
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == NonClientCalculateSize)
        {
            // The WebView draws the whole window, including its title bar.
            m.Result = IntPtr.Zero;
            return;
        }
        base.WndProc(ref m);
        const int systemColorChanged = 0x0015, settingChanged = 0x001a, themeChanged = 0x031a;
        if (m.Msg is systemColorChanged or settingChanged or themeChanged && IsHandleCreated)
            ApplyWindowPalette();
    }

    private void ApplyWindowPalette()
    {
        var dark = Registry.GetValue(
            @"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
            "AppsUseLightTheme", 1) is 0;
        BackColor = SystemInformation.HighContrast ? SystemColors.Window :
            dark ? Color.FromArgb(23, 39, 61) : Color.FromArgb(237, 245, 253);
    }

    private void PushWindowState(bool force = false)
    {
        if (!force && lastWindowState == WindowState) return;
        lastWindowState = WindowState;
        Post(new { kind = "windowState", maximized = WindowState == FormWindowState.Maximized });
    }

    private void ToggleMaximized()
    {
        if (WindowState != FormWindowState.Maximized)
            MaximizedBounds = Screen.FromHandle(Handle).WorkingArea;
        WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized;
        PushWindowState();
    }

    private void MoveOrResizeWindow(string? edge)
    {
        var pointer = Cursor.Position;
        if (WindowState == FormWindowState.Maximized && edge == "title")
        {
            var anchor = Math.Clamp((double)(pointer.X - Left) / Math.Max(1, Width), 0, 1);
            WindowState = FormWindowState.Normal;
            var workArea = Screen.FromPoint(pointer).WorkingArea;
            Location = new Point(pointer.X - (int)(Width * anchor), Math.Max(workArea.Top, pointer.Y - LogicalToDeviceUnits(20)));
        }
        if (WindowState != FormWindowState.Normal) return;

        // These are Win32 hit-test codes for the title bar and sizing edges.
        var hit = edge switch
        {
            "title" => 2,
            "left" => 10, "right" => 11, "top" => 12,
            "top-left" => 13, "top-right" => 14, "bottom" => 15,
            "bottom-left" => 16, "bottom-right" => 17,
            _ => 0
        };
        if (hit == 0) return;
        var coordinates = (pointer.X & 0xffff) | (pointer.Y << 16);
        ReleaseCapture();
        PostMessage(Handle, NonClientLeftButtonDown, new IntPtr(hit), new IntPtr(coordinates));
    }

    private async Task<bool> VerifyWindowButtonAsync(string action, Func<bool> completed)
    {
        await shell.CoreWebView2.ExecuteScriptAsync($"document.querySelector('[data-frame-action={action}]').click()");
        for (var attempt = 0; attempt < 40 && !completed(); attempt++)
            await Task.Delay(50);
        return completed();
    }

    [DllImport("dwmapi.dll", ExactSpelling = true)]
    private static extern int DwmSetWindowAttribute(IntPtr handle, int attribute, in int value, int size);

    [DllImport("gdi32.dll", ExactSpelling = true)]
    private static extern IntPtr CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);

    [DllImport("gdi32.dll", ExactSpelling = true)]
    private static extern bool DeleteObject(IntPtr handle);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern bool ReleaseCapture();

    [DllImport("user32.dll", EntryPoint = "PostMessageW", ExactSpelling = true)]
    private static extern bool PostMessage(IntPtr handle, int message, IntPtr wParam, IntPtr lParam);
}
