/* Build: zig cc -target x86-windows-gnu -O2 -shared GlassButtons.c -o GlassButtons.dll -lcomctl32 -lmsimg32 -lgdi32 -luser32 */
#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0a00
#include <windows.h>
#include <commctrl.h>

#define GLASS_TIMER 0x4742
#define GLASS_SUBCLASS 1
#define SURFACE_SUBCLASS 2
#define SURFACE_COLOR RGB(243, 248, 253)
#define FIELD_COLOR RGB(251, 253, 255)

typedef struct {
    BOOL primary;
    BOOL hovering;
    float hover;
    float press;
} ButtonGlass;

static BOOL high_contrast(void)
{
    HIGHCONTRASTW settings = {sizeof(settings)};
    return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(settings), &settings, 0)
        && (settings.dwFlags & HCF_HIGHCONTRASTON);
}

static BOOL animation_enabled(void)
{
    BOOL enabled = TRUE;
    SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0);
    return enabled;
}

static float approach(float value, BOOL target)
{
    float gap = (target ? 1.0f : 0.0f) - value;
    return gap > -0.04f && gap < 0.04f ? (target ? 1.0f : 0.0f) : value + gap * 0.30f;
}

static void repaint(HWND button, ButtonGlass *state)
{
    if (!animation_enabled() || high_contrast()) {
        KillTimer(button, GLASS_TIMER);
        state->hover = IsWindowEnabled(button) && state->hovering;
        state->press = IsWindowEnabled(button) && (SendMessageW(button, BM_GETSTATE, 0, 0) & BST_PUSHED);
    } else {
        SetTimer(button, GLASS_TIMER, 15, NULL);
    }
    InvalidateRect(button, NULL, FALSE);
}

static COLORREF mix(COLORREF base, COLORREF tint, float amount)
{
    return RGB(
        GetRValue(base) + (GetRValue(tint) - GetRValue(base)) * amount,
        GetGValue(base) + (GetGValue(tint) - GetGValue(base)) * amount,
        GetBValue(base) + (GetBValue(tint) - GetBValue(base)) * amount);
}

static TRIVERTEX vertex(LONG x, LONG y, COLORREF color)
{
    TRIVERTEX value = {x, y, GetRValue(color) * 256, GetGValue(color) * 256, GetBValue(color) * 256, 0};
    return value;
}

static void paint(HWND button, HDC screen, const ButtonGlass *state)
{
    RECT rect;
    GetClientRect(button, &rect);
    if (rect.right < 2 || rect.bottom < 2) return;
    HDC dc = CreateCompatibleDC(screen);
    HBITMAP bitmap = dc ? CreateCompatibleBitmap(screen, rect.right, rect.bottom) : NULL;
    if (!bitmap) {
        if (dc) DeleteDC(dc);
        return;
    }
    HGDIOBJ old_bitmap = SelectObject(dc, bitmap);
    HWND parent = GetParent(button);
    int dpi = GetDpiForWindow(button);
    int scale = MulDiv(1, dpi, 96);
    int corner = MulDiv(12, dpi, 96);
    int border_width = max(1, scale);
    BOOL enabled = IsWindowEnabled(button);
    BOOL primary = enabled && state->primary;
    LRESULT ui_state = SendMessageW(button, WM_QUERYUISTATE, 0, 0);

    HBRUSH backdrop = (HBRUSH)SendMessageW(parent, WM_CTLCOLORBTN, (WPARAM)dc, (LPARAM)button);
    FillRect(dc, &rect, backdrop ? backdrop : GetSysColorBrush(COLOR_BTNFACE));

    COLORREF top = primary ? RGB(79, 132, 244) : enabled ? RGB(255, 255, 255) : RGB(241, 244, 248);
    COLORREF bottom = primary ? RGB(38, 81, 199) : enabled ? RGB(227, 237, 251) : RGB(226, 231, 239);
    if (enabled) {
        top = mix(top, primary ? RGB(107, 156, 255) : RGB(245, 252, 255), state->hover);
        bottom = mix(bottom, primary ? RGB(49, 100, 221) : RGB(205, 227, 253), state->hover);
        top = mix(top, primary ? RGB(44, 92, 208) : RGB(208, 226, 248), state->press);
        bottom = mix(bottom, primary ? RGB(29, 62, 164) : RGB(188, 211, 244), state->press);
    }
    COLORREF edge = primary ? RGB(33, 77, 188) : enabled ? RGB(149, 174, 211) : RGB(199, 208, 222);
    COLORREF text = primary ? RGB(255, 255, 255) : enabled ? RGB(21, 43, 70) : RGB(92, 109, 133);

    HRGN outline = CreateRoundRectRgn(0, 0, rect.right, rect.bottom, corner, corner);
    SelectClipRgn(dc, outline);
    TRIVERTEX palette[] = {
        vertex(0, 0, top),
        vertex(rect.right, rect.bottom, bottom),
    };
    GRADIENT_RECT gradient = {0, 1};
    GradientFill(dc, palette, 2, &gradient, 1, GRADIENT_FILL_RECT_V);
    SelectClipRgn(dc, NULL);
    HBRUSH outline_brush = CreateSolidBrush(edge);
    FrameRgn(dc, outline, outline_brush, border_width, border_width);
    DeleteObject(outline_brush);
    DeleteObject(outline);

    if (enabled && GetFocus() == button && !(ui_state & UISF_HIDEFOCUS)) {
        int inset = MulDiv(3, dpi, 96);
        HRGN focus = CreateRoundRectRgn(inset, inset, rect.right - inset, rect.bottom - inset, corner, corner);
        HBRUSH focus_brush = CreateSolidBrush(primary ? RGB(220, 235, 255) : RGB(39, 89, 207));
        FrameRgn(dc, focus, focus_brush, border_width, border_width);
        DeleteObject(focus_brush);
        DeleteObject(focus);
    }

    WCHAR label[256];
    GetWindowTextW(button, label, ARRAYSIZE(label));
    HFONT font = (HFONT)SendMessageW(button, WM_GETFONT, 0, 0);
    HGDIOBJ old_font = font ? SelectObject(dc, font) : NULL;
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, text);
    RECT label_rect = rect;
    InflateRect(&label_rect, -MulDiv(5, dpi, 96), 0);
    if (state->press > 0.5f) OffsetRect(&label_rect, 0, border_width);
    DrawTextW(dc, label, -1, &label_rect, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS |
        ((ui_state & UISF_HIDEACCEL) ? DT_HIDEPREFIX : 0));
    if (old_font) SelectObject(dc, old_font);

    BitBlt(screen, 0, 0, rect.right, rect.bottom, dc, 0, 0, SRCCOPY);
    SelectObject(dc, old_bitmap);
    DeleteObject(bitmap);
    DeleteDC(dc);
}

static LRESULT CALLBACK handle_button(HWND button, UINT message, WPARAM wparam, LPARAM lparam,
    UINT_PTR id, DWORD_PTR context)
{
    ButtonGlass *state = (ButtonGlass *)context;
    switch (message) {
    case WM_NCDESTROY:
        KillTimer(button, GLASS_TIMER);
        RemoveWindowSubclass(button, handle_button, id);
        HeapFree(GetProcessHeap(), 0, state);
        return DefSubclassProc(button, message, wparam, lparam);
    case WM_ERASEBKGND:
        if (!high_contrast()) return 1;
        break;
    case WM_PAINT:
        if (!high_contrast()) {
            PAINTSTRUCT frame;
            HDC dc = BeginPaint(button, &frame);
            paint(button, dc, state);
            EndPaint(button, &frame);
            return 0;
        }
        break;
    case WM_PRINTCLIENT:
        if (!high_contrast()) {
            paint(button, (HDC)wparam, state);
            return 0;
        }
        break;
    case WM_MOUSEMOVE:
        if (!state->hovering) {
            TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, button, 0};
            state->hovering = TrackMouseEvent(&track);
            repaint(button, state);
        }
        break;
    case WM_MOUSELEAVE:
        state->hovering = FALSE;
        repaint(button, state);
        break;
    case WM_TIMER:
        if (wparam == GLASS_TIMER) {
            BOOL enabled = IsWindowEnabled(button);
            BOOL hover = enabled && state->hovering;
            BOOL press = enabled && (SendMessageW(button, BM_GETSTATE, 0, 0) & BST_PUSHED);
            state->hover = approach(state->hover, hover);
            state->press = approach(state->press, press);
            if (state->hover == hover && state->press == press) KillTimer(button, GLASS_TIMER);
            InvalidateRect(button, NULL, FALSE);
            return 0;
        }
        break;
    case BM_SETSTATE:
    case WM_ENABLE:
    case WM_SETFOCUS:
    case WM_KILLFOCUS:
    case WM_SETTEXT:
    case WM_UPDATEUISTATE:
    case WM_SETTINGCHANGE: {
        LRESULT result = DefSubclassProc(button, message, wparam, lparam);
        repaint(button, state);
        return result;
    }
    }
    return DefSubclassProc(button, message, wparam, lparam);
}

static LRESULT CALLBACK handle_surface(HWND window, UINT message, WPARAM wparam, LPARAM lparam,
    UINT_PTR id, DWORD_PTR context)
{
    (void)context;
    if (message == WM_NCDESTROY) {
        RemoveWindowSubclass(window, handle_surface, id);
        return DefSubclassProc(window, message, wparam, lparam);
    }
    if (high_contrast()) return DefSubclassProc(window, message, wparam, lparam);

    static HBRUSH surface;
    static HBRUSH field;
    if (!surface) surface = CreateSolidBrush(SURFACE_COLOR);
    if (!field) field = CreateSolidBrush(FIELD_COLOR);
    switch (message) {
    case WM_ERASEBKGND: {
        RECT rect;
        GetClientRect(window, &rect);
        FillRect((HDC)wparam, &rect, surface);
        return 1;
    }
    case WM_CTLCOLORSTATIC:
    case WM_CTLCOLORBTN:
    case WM_CTLCOLORDLG:
    case WM_CTLCOLORLISTBOX:
    case WM_CTLCOLOREDIT:
        DefSubclassProc(window, message, wparam, lparam);
        SetBkColor((HDC)wparam, message == WM_CTLCOLOREDIT ? FIELD_COLOR : SURFACE_COLOR);
        return (LRESULT)(message == WM_CTLCOLOREDIT ? field : surface);
    }
    return DefSubclassProc(window, message, wparam, lparam);
}

static BOOL CALLBACK attach_button(HWND button, LPARAM wizard)
{
    WCHAR name[16];
    GetClassNameW(button, name, ARRAYSIZE(name));
    if (lstrcmpW(name, L"#32770") == 0) {
        SetWindowSubclass(button, handle_surface, SURFACE_SUBCLASS, 0);
        InvalidateRect(button, NULL, TRUE);
        return TRUE;
    }
    DWORD style = GetWindowLongW(button, GWL_STYLE) & BS_TYPEMASK;
    DWORD_PTR existing;
    if (lstrcmpiW(name, L"Button") || (style != BS_PUSHBUTTON && style != BS_DEFPUSHBUTTON)
        || GetWindowSubclass(button, handle_button, GLASS_SUBCLASS, &existing))
        return TRUE;

    ButtonGlass *state = HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(*state));
    if (!state) return TRUE;
    state->primary = GetParent(button) == (HWND)wizard && GetDlgCtrlID(button) == IDOK;
    if (!SetWindowSubclass(button, handle_button, GLASS_SUBCLASS, (DWORD_PTR)state)) {
        HeapFree(GetProcessHeap(), 0, state);
        return TRUE;
    }
    InvalidateRect(button, NULL, FALSE);
    return TRUE;
}

__declspec(dllexport) void Apply(HWND wizard, int string_size, WCHAR *variables, void *stack, void *extra)
{
    (void)string_size;
    (void)variables;
    (void)stack;
    (void)extra;
    if (wizard) {
        SetWindowSubclass(wizard, handle_surface, SURFACE_SUBCLASS, 0);
        EnumChildWindows(wizard, attach_button, (LPARAM)wizard);
        RedrawWindow(wizard, NULL, NULL, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN);
    }
}
