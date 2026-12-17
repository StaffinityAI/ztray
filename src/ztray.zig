//! System tray icon + context menu: macOS NSStatusItem, Win32 Shell_NotifyIcon, Linux StatusNotifierItem.
//!
//! Types (`Item`, `Menu`, `Shortcut`, etc.) are re-exported from **zmenu** — identical types across both modules.
//! Drive native events either with [`pumpEvents`] each frame, or block in [`waitEvents`] and
//! interrupt it from other threads with [`wake`].
//!
//! ## Threading
//!
//! Call `installTrayIcon`, `setTrayMenu`, `setTrayIcon`, `setTrayTooltip`, `pollTrayActionId`,
//! `pumpEvents`, `waitEvents`, and `shutdownTray` on the owning UI thread. The native backends
//! share mutable process-global state and are not safe for concurrent calls. [`wake`] is the
//! only function that may be called from any thread.
const std = @import("std");
const builtin = @import("builtin");

const zmenu = @import("zmenu");

pub const ActionId = zmenu.ActionId;
pub const ShortcutKey = zmenu.ShortcutKey;
pub const Shortcut = zmenu.Shortcut;
pub const Item = zmenu.Item;
pub const Submenu = zmenu.Submenu;
pub const Menu = zmenu.Menu;
pub const TrayMenu = zmenu.Menu;

pub const zig_favicon_png = @embedFile("zig-favicon.png");

pub const TrayIconOptions = struct {
    tooltip: []const u8,
    icon_png: ?[]const u8 = null,
    icon_file: ?[]const u8 = null,
    linux_icon_name: ?[]const u8 = null,
    windows_hwnd: ?*anyopaque = null,
    /// macOS: mark the image as a template so AppKit tints it for light and dark menu bars.
    /// Ignored on Windows and Linux.
    template: bool = false,
};

/// A replacement icon for [`setTrayIcon`]. Sources are tried as in [`TrayIconOptions`]: PNG first,
/// then `icon_file` (macOS image file, Windows `.ico`); Linux uses `linux_icon_name` and/or the PNG.
pub const TrayIcon = struct {
    icon_png: ?[]const u8 = null,
    icon_file: ?[]const u8 = null,
    linux_icon_name: ?[]const u8 = null,
    /// macOS template image; ignored elsewhere.
    template: bool = false,
};

pub const InstallTrayIconError = error{ TrayInstallFailed, TrayAlreadyInstalled, OutOfMemory, InvalidWtf8 };
pub const SetTrayMenuError = error{ OutOfMemory, MenuInstallFailed, ActionIdOutOfRange, DBusUnavailable, InvalidWtf8, MenuTooLarge };
/// `TrayNotInstalled`: no tray icon is installed. `TrayIconFailed`: the icon could not be loaded or
/// decoded; the previous icon stays.
pub const SetTrayIconError = error{ TrayNotInstalled, TrayIconFailed, OutOfMemory, InvalidWtf8 };
pub const SetTrayTooltipError = error{ TrayNotInstalled, OutOfMemory, InvalidWtf8 };

/// Handles pending native events without waiting for new ones (macOS waits up to 50 ms for the
/// first). Call each frame when an external loop drives the application.
pub fn pumpEvents() void {
    switch (builtin.os.tag) {
        .linux => linuxPumpDBus(),
        .macos => macos.pump(),
        .windows => winPumpTray(),
        else => {},
    }
}

/// Blocks until a native event arrives, [`wake`] is called, or `timeout_ms` elapses (`null` waits
/// without limit), then handles every pending native event before returning. Call on the owning UI
/// thread instead of a `pumpEvents` + sleep loop, so an idle tray does not wake the CPU.
///
/// macOS runs the AppKit event loop, which also services run-loop sources and the main dispatch
/// queue. While a tray menu is open, AppKit tracks it in its own loop; a wake is delivered after the
/// menu closes.
pub fn waitEvents(timeout_ms: ?u32) void {
    switch (builtin.os.tag) {
        .macos => macos.waitEvents(timeout_ms),
        .windows => winWaitEvents(timeout_ms),
        .linux => linuxWaitEvents(timeout_ms),
        else => {},
    }
}

/// Makes a current or the next [`waitEvents`] call return. Safe from any thread at any time.
/// Several calls before the loop runs coalesce into one wakeup. macOS and Windows: a no-op before
/// `installTrayIcon` (macOS: before an `NSApplication` exists) and after `shutdownTray`; Linux keeps
/// the wakeup for the next `waitEvents` call.
pub fn wake() void {
    switch (builtin.os.tag) {
        .macos => macos.wake(),
        .windows => winWake(),
        .linux => linuxWake(),
        else => {},
    }
}

/// Replaces the icon of the installed tray without reinstalling it.
pub fn setTrayIcon(allocator: std.mem.Allocator, icon: TrayIcon) SetTrayIconError!void {
    switch (builtin.os.tag) {
        .macos => return macos.setTrayIcon(allocator, icon),
        .windows => return winSetTrayIcon(allocator, icon),
        .linux => return linuxSetTrayIcon(allocator, icon),
        else => return error.TrayNotInstalled,
    }
}

/// Replaces the tooltip (Linux: the StatusNotifierItem `Title` and `ToolTip`). Windows truncates to 127 UTF-16 units.
pub fn setTrayTooltip(allocator: std.mem.Allocator, tooltip: []const u8) SetTrayTooltipError!void {
    switch (builtin.os.tag) {
        .macos => return macos.setTrayTooltip(allocator, tooltip),
        .windows => return winSetTrayTooltip(tooltip),
        .linux => return linuxSetTrayTooltip(allocator, tooltip),
        else => return error.TrayNotInstalled,
    }
}

pub fn installTrayIcon(allocator: std.mem.Allocator, options: TrayIconOptions) InstallTrayIconError!void {
    switch (builtin.os.tag) {
        .macos => return macos.installTrayIcon(allocator, options.tooltip, options.icon_file, options.icon_png, options.template),
        .windows => return winInstallTrayIcon(allocator, @ptrCast(options.windows_hwnd orelse null), options.tooltip, options.icon_file, options.icon_png),
        .linux => {
            if (options.linux_icon_name == null and options.icon_file != null) {
                std.log.debug("ztray: icon_file ignored on Linux; set linux_icon_name for Freedesktop icon name", .{});
            }
            return linuxInstallTrayIcon(allocator, options.tooltip, options.linux_icon_name, options.icon_png);
        },
        else => return error.TrayInstallFailed,
    }
}

pub fn setTrayMenu(allocator: std.mem.Allocator, menu: TrayMenu) SetTrayMenuError!void {
    try zmenu.validateMenu(menu);
    switch (builtin.os.tag) {
        .macos => return macos.setTrayMenu(allocator, menu),
        .windows => return winSetTrayMenu(allocator, menu),
        .linux => return linuxSetTrayMenu(allocator, menu),
        else => return error.MenuInstallFailed,
    }
}

/// Returns and clears the last tray action id, or null if none.
///
/// The tray retains one pending action. If multiple actions occur before polling,
/// the latest action replaces earlier unpolled actions.
pub fn pollTrayActionId() ?ActionId {
    const id: c_int = switch (builtin.os.tag) {
        .macos => macos.pollTrayActionId(),
        .windows => winPollTrayActionId(),
        .linux => linuxPollTrayActionId(),
        else => -1,
    };
    if (id < 0) return null;
    return id;
}

pub fn pollTrayAction(comptime T: type) ?T {
    const id = pollTrayActionId() orelse return null;
    return std.enums.fromInt(T, id);
}

pub fn shutdownTray() void {
    switch (builtin.os.tag) {
        .macos => macos.shutdown(),
        .windows => winShutdownTray(),
        .linux => linuxShutdownTray(),
        else => {},
    }
}

/// Whether the desktop shows the installed tray icon. Linux: `false` when no
/// `org.kde.StatusNotifierWatcher` owns the session bus name, as on stock GNOME;
/// the icon then exists but nothing displays it. `null` before
/// `installTrayIcon` succeeds or while the asynchronous query is pending; keep
/// calling `pumpEvents`. macOS and Windows always display it.
pub fn trayHostAvailable() ?bool {
    return switch (builtin.os.tag) {
        .linux => switch (ztray_linux_tray_host_state()) {
            0 => false,
            1 => true,
            else => null,
        },
        .macos, .windows => true,
        else => null,
    };
}

pub fn trayIcon(tooltip: []const u8, icon_png: []const u8, linux_icon_name: []const u8) TrayIconOptions {
    return .{
        .tooltip = tooltip,
        .icon_png = if (builtin.os.tag == .linux) null else icon_png,
        .linux_icon_name = if (builtin.os.tag == .linux) linux_icon_name else null,
    };
}

pub const windows = struct {
    pub const tray_action_id_max: u16 = 0xFFFF - 0x7580;
};

// ── macOS tray ────────────────────────────────────────────────────────────────

const macos = struct {
    extern fn ZTrayMacOSTrayInstall(tooltip: [*:0]const u8, icon_path_utf8_or_null: ?[*:0]const u8, png_bytes: ?[*]const u8, png_len: usize, template_image: bool) bool;
    extern fn ZTrayMacOSTraySetIcon(icon_path_utf8_or_null: ?[*:0]const u8, png_bytes: ?[*]const u8, png_len: usize, template_image: bool) bool;
    extern fn ZTrayMacOSTraySetTooltip(tooltip: [*:0]const u8) bool;
    extern fn ZTrayMacOSTrayBeginMenuUpdate() bool;
    extern fn ZTrayMacOSTrayCommitMenuUpdate() bool;
    extern fn ZTrayMacOSTrayCancelMenuUpdate() void;
    extern fn ZTrayMacOSTrayAddItem(title: [*:0]const u8, action_id: c_int, key: [*:0]const u8, modifiers: u32, enabled: bool, checked: bool) callconv(.c) bool;
    extern fn ZTrayMacOSTrayAddSeparator() callconv(.c) bool;
    extern fn ZTrayMacOSTrayBeginSubmenu(title: [*:0]const u8, enabled: bool) callconv(.c) bool;
    extern fn ZTrayMacOSTrayEndSubmenu() callconv(.c) bool;
    extern fn ZTrayMacOSTrayPollAction() c_int;
    extern fn ZTrayMacOSTrayShutdown() void;
    extern fn ZTrayMacOSPumpEventsTimeoutMs(ms: c_uint) void;
    extern fn ZTrayMacOSWaitEvents(timeout_ms: c_longlong) void;
    extern fn ZTrayMacOSWake() void;

    var active: std.atomic.Value(bool) = .init(false);

    const tray_builder: zmenu.internal.macos_menu.MenuBuilder = .{
        .add_item = ZTrayMacOSTrayAddItem,
        .add_separator = ZTrayMacOSTrayAddSeparator,
        .begin_submenu = ZTrayMacOSTrayBeginSubmenu,
        .end_submenu = ZTrayMacOSTrayEndSubmenu,
    };

    pub fn installTrayIcon(allocator: std.mem.Allocator, tooltip: []const u8, icon_file: ?[]const u8, icon_png: ?[]const u8, template: bool) InstallTrayIconError!void {
        if (@This().active.swap(true, .acq_rel)) return error.TrayAlreadyInstalled;
        errdefer _ = @This().active.store(false, .release);

        const tip_z = try allocator.dupeSentinel(u8, tooltip, 0);
        defer allocator.free(tip_z);
        const icon_z: ?[:0]u8 = if (icon_file) |p| try allocator.dupeSentinel(u8, p, 0) else null;
        defer if (icon_z) |z| allocator.free(z);
        const png = icon_png orelse "";
        const png_ptr: ?[*]const u8 = if (png.len > 0) png.ptr else null;

        if (!ZTrayMacOSTrayInstall(tip_z.ptr, if (icon_z) |z| z.ptr else null, png_ptr, png.len, template)) {
            _ = @This().active.store(false, .release);
            return error.TrayInstallFailed;
        }
    }

    pub fn setTrayIcon(allocator: std.mem.Allocator, icon: TrayIcon) SetTrayIconError!void {
        if (!@This().active.load(.acquire)) return error.TrayNotInstalled;
        const icon_z: ?[:0]u8 = if (icon.icon_file) |p| try allocator.dupeSentinel(u8, p, 0) else null;
        defer if (icon_z) |z| allocator.free(z);
        const png = icon.icon_png orelse "";
        if (!ZTrayMacOSTraySetIcon(if (icon_z) |z| z.ptr else null, if (png.len > 0) png.ptr else null, png.len, icon.template))
            return error.TrayIconFailed;
    }

    pub fn setTrayTooltip(allocator: std.mem.Allocator, tooltip: []const u8) SetTrayTooltipError!void {
        if (!@This().active.load(.acquire)) return error.TrayNotInstalled;
        const tip_z = try allocator.dupeSentinel(u8, tooltip, 0);
        defer allocator.free(tip_z);
        if (!ZTrayMacOSTraySetTooltip(tip_z.ptr)) return error.TrayNotInstalled;
    }

    pub fn setTrayMenu(allocator: std.mem.Allocator, menu: TrayMenu) SetTrayMenuError!void {
        if (!@This().active.load(.acquire)) return error.MenuInstallFailed;
        if (!ZTrayMacOSTrayBeginMenuUpdate()) return error.MenuInstallFailed;
        errdefer ZTrayMacOSTrayCancelMenuUpdate();
        try zmenu.internal.macos_menu.addItems(allocator, menu.items, tray_builder);
        if (!ZTrayMacOSTrayCommitMenuUpdate()) return error.MenuInstallFailed;
    }

    pub fn shutdown() void {
        if (!@This().active.swap(false, .acq_rel)) return;
        ZTrayMacOSTrayShutdown();
    }

    pub fn pollTrayActionId() c_int {
        return ZTrayMacOSTrayPollAction();
    }
    pub fn pump() void {
        ZTrayMacOSPumpEventsTimeoutMs(50);
    }
    pub fn waitEvents(timeout_ms: ?u32) void {
        ZTrayMacOSWaitEvents(if (timeout_ms) |t| t else -1);
    }
    pub fn wake() void {
        ZTrayMacOSWake();
    }
};

// ── Windows tray ──────────────────────────────────────────────────────────────

const HWND = ?*anyopaque;
const HMENU = ?*anyopaque;
const HICON = ?*anyopaque;
const HINSTANCE = ?*anyopaque;
const UINT = u32;
const UINT_PTR = usize;
const DWORD = u32;
const DWORD_PTR = usize;
const WPARAM = usize;
const LPARAM = isize;
const LRESULT = isize;
const BOOL = c_int;
const WCHAR = u16;

const MF_STRING: UINT = 0x0000;
const MF_SEPARATOR: UINT = 0x0800;
const MF_GRAYED: UINT = 0x0001;
const MF_CHECKED: UINT = 0x0008;
const MF_POPUP: UINT = 0x0010;
const WM_NULL: UINT = 0x0000;
const WM_COMMAND: UINT = 0x0111;
const WM_USER: UINT = 0x0400;
const NIN_SELECT: UINT = WM_USER;
const WM_LBUTTONUP: UINT = 0x0202;
const WM_RBUTTONUP: UINT = 0x0205;
const WM_CONTEXTMENU: UINT = 0x007B;
const WM_APP: UINT = 0x8000;
const WS_POPUP: DWORD = 0x80000000;
const WS_EX_TOOLWINDOW: DWORD = 0x00000080;

const NIF_MESSAGE: UINT = 0x00000001;
const NIF_ICON: UINT = 0x00000002;
const NIF_TIP: UINT = 0x00000004;
const NIF_SHOWTIP: UINT = 0x00000080;
const NIM_ADD: DWORD = 0x00000000;
const NIM_MODIFY: DWORD = 0x00000001;
const NIM_DELETE: DWORD = 0x00000002;
const NIM_SETVERSION: DWORD = 0x00000004;
const NOTIFYICON_VERSION_4: UINT = 4;

const tray_command_base: u16 = 0x7580;
const tray_subclass_id: UINT_PTR = 0x5A545254;

var win_tray_pending_action_id: std.atomic.Value(c_int) = .init(-1);
var win_tray_icon_installed: std.atomic.Value(bool) = .init(false);
var win_tray_hwnd: HWND = null;
var win_tray_hwnd_owned: bool = false;
var win_tray_popup_menu: HMENU = null;
var win_tray_callback_msg: UINT = WM_APP + 80;
var win_tray_nid: UINT = 1;
var win_tray_icon_handle: HICON = null;
var win_tray_icon_destroy: bool = false;
var win_tray_v4: bool = false;
/// `win_tray_hwnd` as an integer, readable from any thread by `wake`; 0 without a tray.
var win_tray_wake_hwnd: std.atomic.Value(usize) = .init(0);
var win_tray_wake_pending: std.atomic.Value(bool) = .init(false);
const win_tray_wake_msg: UINT = WM_APP + 81;
const INFINITE: DWORD = 0xFFFFFFFF;
const QS_ALLINPUT: DWORD = 0x04FF;
const MWMO_INPUTAVAILABLE: DWORD = 0x0004;

const IMAGE_ICON: UINT = 1;
const LR_DEFAULTSIZE: UINT = 0x0040;
const LR_LOADFROMFILE: UINT = 0x0010;
const IDI_APPLICATION: UINT_PTR = 32512;
const ERROR_CLASS_ALREADY_EXISTS: DWORD = 1410;

extern fn ztray_win32_icon_from_png(data: [*]const u8, len: c_int) callconv(.c) HICON;

extern "user32" fn CreatePopupMenu() callconv(.winapi) HMENU;
extern "user32" fn AppendMenuW(hMenu: HMENU, uFlags: UINT, uIDNewItem: UINT_PTR, lpNewItem: ?[*:0]const u16) callconv(.winapi) BOOL;
extern "user32" fn DestroyMenu(hMenu: HMENU) callconv(.winapi) BOOL;
extern "user32" fn DestroyWindow(hWnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn DefWindowProcW(hWnd: HWND, uMsg: UINT, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) LRESULT;
extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(DWORD, [*:0]const WCHAR, [*:0]const WCHAR, DWORD, i32, i32, i32, i32, HWND, HMENU, HINSTANCE, ?*anyopaque) callconv(.winapi) HWND;
extern "user32" fn GetModuleHandleW(?[*:0]const WCHAR) callconv(.winapi) HINSTANCE;
extern "user32" fn TrackPopupMenu(hMenu: HMENU, uFlags: UINT, x: i32, y: i32, nReserved: i32, hWnd: HWND, prcRect: ?*const anyopaque) callconv(.winapi) BOOL;
extern "user32" fn SetForegroundWindow(hWnd: HWND) callconv(.winapi) BOOL;
extern "user32" fn PostMessageW(hWnd: HWND, uMsg: UINT, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) BOOL;
extern "user32" fn LoadIconW(hInstance: HINSTANCE, lpIconName: UINT_PTR) callconv(.winapi) HICON;
extern "user32" fn LoadImageW(hInstance: HINSTANCE, name: UINT_PTR, t: UINT, cx: i32, cy: i32, fu: UINT) callconv(.winapi) HICON;
extern "user32" fn DestroyIcon(hIcon: HICON) callconv(.winapi) BOOL;
extern "user32" fn PeekMessageW(lpMsg: *WinMSG, hWnd: HWND, min: UINT, max: UINT, remove: UINT) callconv(.winapi) BOOL;
extern "user32" fn TranslateMessage(lpMsg: *const WinMSG) callconv(.winapi) BOOL;
extern "user32" fn DispatchMessageW(lpMsg: *const WinMSG) callconv(.winapi) LRESULT;
extern "user32" fn GetCursorPos(lpPoint: *WinPOINT) callconv(.winapi) BOOL;
extern "user32" fn MsgWaitForMultipleObjectsEx(nCount: DWORD, pHandles: ?*const ?*anyopaque, dwMilliseconds: DWORD, dwWakeMask: DWORD, dwFlags: DWORD) callconv(.winapi) DWORD;

extern "shell32" fn Shell_NotifyIconW(dwMessage: DWORD, lpData: *NOTIFYICONDATAW) callconv(.winapi) BOOL;

extern "comctl32" fn SetWindowSubclass(hWnd: HWND, pfnSubclass: *const fn (HWND, UINT, WPARAM, LPARAM, UINT_PTR, DWORD_PTR) callconv(.winapi) LRESULT, uIdSubclass: UINT_PTR, dwRefData: DWORD_PTR) callconv(.winapi) BOOL;
extern "comctl32" fn RemoveWindowSubclass(hWnd: HWND, pfnSubclass: *const fn (HWND, UINT, WPARAM, LPARAM, UINT_PTR, DWORD_PTR) callconv(.winapi) LRESULT, uIdSubclass: UINT_PTR) callconv(.winapi) BOOL;
extern "comctl32" fn DefSubclassProc(hWnd: HWND, uMsg: UINT, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) LRESULT;

extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

const WNDCLASSEXW = extern struct {
    cbSize: UINT = @sizeOf(WNDCLASSEXW),
    style: UINT = 0,
    lpfnWndProc: *const fn (HWND, UINT, WPARAM, LPARAM) callconv(.winapi) LRESULT,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: HINSTANCE,
    hIcon: HICON = null,
    hCursor: HICON = null,
    hbrBackground: HBRUSH = null,
    lpszMenuName: ?[*:0]const WCHAR = null,
    lpszClassName: [*:0]const WCHAR,
    hIconSm: HICON = null,
};

const HBRUSH = ?*anyopaque;

const NOTIFYICONDATAW = extern struct {
    cbSize: DWORD,
    hWnd: HWND,
    uID: UINT,
    uFlags: UINT,
    uCallbackMessage: UINT,
    hIcon: HICON,
    szTip: [128]WCHAR,
    dwState: DWORD = 0,
    dwStateMask: DWORD = 0,
    szInfo: [256]WCHAR = @splat(0),
    uVersion: UINT = 0,
    szInfoTitle: [64]WCHAR = @splat(0),
    dwInfoFlags: DWORD = 0,
    guidItem: [16]u8 = @splat(0),
    hBalloonIcon: HICON = null,
};

const WinPOINT = extern struct { x: i32, y: i32 };
const WinMSG = extern struct { hwnd: HWND, message: UINT, wParam: WPARAM, lParam: LPARAM, time: DWORD, pt: WinPOINT };

const TPM_RIGHTBUTTON: UINT = 0x0002;
const TPM_BOTTOMALIGN: UINT = 0x0020;
const TPM_NONOTIFY: UINT = 0x0080;
const TPM_RETURNCMD: UINT = 0x0100;
const PM_REMOVE: UINT = 0x0001;

const tray_window_class = std.unicode.utf8ToUtf16LeStringLiteral("ZTrayMsgOnlyTray");

fn winRegisterTrayClass(hinst: HINSTANCE) !void {
    const wc = WNDCLASSEXW{
        .lpfnWndProc = DefWindowProcW,
        .hInstance = hinst,
        .lpszClassName = tray_window_class[0.. :0].ptr,
    };
    if (RegisterClassExW(&wc) == 0 and GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return error.TrayInstallFailed;
}

fn winCreateMessageWindow() !HWND {
    const hinst = GetModuleHandleW(null) orelse return error.TrayInstallFailed;
    try winRegisterTrayClass(hinst);
    const title = std.unicode.utf8ToUtf16LeStringLiteral("");
    return CreateWindowExW(WS_EX_TOOLWINDOW, tray_window_class[0.. :0].ptr, title[0.. :0].ptr, WS_POPUP, 0, 0, 0, 0, null, null, hinst, null) orelse return error.TrayInstallFailed;
}

fn winFillTip(out: *[128]WCHAR, tooltip: []const u8) void {
    @memset(std.mem.sliceAsBytes(out)[0..], 0);
    const n = std.unicode.wtf8ToWtf16Le(out[0..127], tooltip) catch {
        out[0] = 0;
        return;
    };
    out[n] = 0;
}

fn winLoadTrayIcon(allocator: std.mem.Allocator, icon_png: ?[]const u8, icon_file: ?[]const u8) !struct { icon: HICON, destroy: bool } {
    if (icon_png) |png| if (png.len > 0) {
        if (png.len > @as(usize, @intCast(std.math.maxInt(c_int)))) return error.TrayInstallFailed;
        const h = ztray_win32_icon_from_png(@ptrCast(png.ptr), @intCast(png.len));
        if (h == null) return error.TrayInstallFailed;
        return .{ .icon = h, .destroy = true };
    };
    if (icon_file) |path| if (path.len > 0) {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, path);
        defer allocator.free(wide);
        const h = LoadImageW(null, @intFromPtr(wide.ptr), IMAGE_ICON, 0, 0, LR_LOADFROMFILE | LR_DEFAULTSIZE) orelse return error.TrayInstallFailed;
        return .{ .icon = h, .destroy = true };
    };
    const h = LoadIconW(null, IDI_APPLICATION) orelse return error.TrayInstallFailed;
    return .{ .icon = h, .destroy = false };
}

fn winInstallTrayIcon(allocator: std.mem.Allocator, host_hwnd: HWND, tooltip: []const u8, icon_file: ?[]const u8, icon_png: ?[]const u8) InstallTrayIconError!void {
    if (win_tray_icon_installed.swap(true, .acq_rel)) return error.TrayAlreadyInstalled;

    win_tray_hwnd = host_hwnd orelse winCreateMessageWindow() catch |err| {
        _ = win_tray_icon_installed.store(false, .release);
        return err;
    };
    win_tray_hwnd_owned = (host_hwnd == null);

    if (SetWindowSubclass(win_tray_hwnd, winTraySubclassProc, tray_subclass_id, 0) == 0) {
        if (win_tray_hwnd_owned) _ = DestroyWindow(win_tray_hwnd);
        win_tray_hwnd = null;
        _ = win_tray_icon_installed.store(false, .release);
        return error.TrayInstallFailed;
    }

    const loaded = winLoadTrayIcon(allocator, icon_png, icon_file) catch |err| {
        _ = RemoveWindowSubclass(win_tray_hwnd, winTraySubclassProc, tray_subclass_id);
        if (win_tray_hwnd_owned) _ = DestroyWindow(win_tray_hwnd);
        win_tray_hwnd = null;
        _ = win_tray_icon_installed.store(false, .release);
        return err;
    };

    var nid: NOTIFYICONDATAW = .{ .cbSize = @sizeOf(NOTIFYICONDATAW), .hWnd = win_tray_hwnd, .uID = win_tray_nid, .uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP, .uCallbackMessage = win_tray_callback_msg, .hIcon = loaded.icon, .szTip = undefined };
    winFillTip(&nid.szTip, tooltip);

    if (Shell_NotifyIconW(NIM_ADD, &nid) == 0) {
        if (loaded.destroy) _ = DestroyIcon(loaded.icon);
        _ = RemoveWindowSubclass(win_tray_hwnd, winTraySubclassProc, tray_subclass_id);
        if (win_tray_hwnd_owned) _ = DestroyWindow(win_tray_hwnd);
        win_tray_hwnd = null;
        _ = win_tray_icon_installed.store(false, .release);
        return error.TrayInstallFailed;
    }

    win_tray_icon_handle = loaded.icon;
    win_tray_icon_destroy = loaded.destroy;
    nid.uVersion = NOTIFYICON_VERSION_4;
    win_tray_v4 = Shell_NotifyIconW(NIM_SETVERSION, &nid) != 0;
    win_tray_wake_hwnd.store(@intFromPtr(win_tray_hwnd), .release);
}

fn winSetTrayIcon(allocator: std.mem.Allocator, icon: TrayIcon) SetTrayIconError!void {
    if (!win_tray_icon_installed.load(.acquire) or win_tray_hwnd == null) return error.TrayNotInstalled;
    const loaded = winLoadTrayIcon(allocator, icon.icon_png, icon.icon_file) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidWtf8 => error.InvalidWtf8,
        else => error.TrayIconFailed,
    };
    var nid: NOTIFYICONDATAW = .{ .cbSize = @sizeOf(NOTIFYICONDATAW), .hWnd = win_tray_hwnd, .uID = win_tray_nid, .uFlags = NIF_ICON, .uCallbackMessage = 0, .hIcon = loaded.icon, .szTip = @splat(0) };
    if (Shell_NotifyIconW(NIM_MODIFY, &nid) == 0) {
        if (loaded.destroy) _ = DestroyIcon(loaded.icon);
        return error.TrayIconFailed;
    }
    if (win_tray_icon_destroy) {
        if (win_tray_icon_handle) |old| _ = DestroyIcon(old);
    }
    win_tray_icon_handle = loaded.icon;
    win_tray_icon_destroy = loaded.destroy;
}

fn winSetTrayTooltip(tooltip: []const u8) SetTrayTooltipError!void {
    if (!win_tray_icon_installed.load(.acquire) or win_tray_hwnd == null) return error.TrayNotInstalled;
    var nid: NOTIFYICONDATAW = .{ .cbSize = @sizeOf(NOTIFYICONDATAW), .hWnd = win_tray_hwnd, .uID = win_tray_nid, .uFlags = NIF_TIP | (if (win_tray_v4) NIF_SHOWTIP else 0), .uCallbackMessage = 0, .hIcon = null, .szTip = undefined };
    winFillTip(&nid.szTip, tooltip);
    if (Shell_NotifyIconW(NIM_MODIFY, &nid) == 0) return error.TrayNotInstalled;
}

fn winAppendTrayItems(allocator: std.mem.Allocator, popup: HMENU, items: []const Item) SetTrayMenuError!void {
    for (items) |item| {
        switch (item) {
            .separator => {
                if (AppendMenuW(popup, MF_SEPARATOR, 0, null) == 0) return error.MenuInstallFailed;
            },
            .action => |action| {
                if (action.action_id < 0) return error.ActionIdOutOfRange;
                if (@as(u32, @intCast(action.action_id)) > 0xFFFF - tray_command_base) return error.ActionIdOutOfRange;
                const label = try winItemLabel(allocator, action);
                defer allocator.free(label);
                var flags: UINT = MF_STRING;
                if (!action.enabled) flags |= MF_GRAYED;
                if (action.checked) flags |= MF_CHECKED;
                const cmd: UINT_PTR = @as(UINT_PTR, tray_command_base) + @as(u16, @intCast(action.action_id));
                if (AppendMenuW(popup, flags, cmd, label.ptr) == 0) return error.MenuInstallFailed;
            },
            .submenu => |sub| {
                const child = CreatePopupMenu() orelse return error.MenuInstallFailed;
                var appended = false;
                defer if (!appended) {
                    _ = DestroyMenu(child);
                };
                try winAppendTrayItems(allocator, child, sub.items);
                const label = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, sub.title);
                defer allocator.free(label);
                const flags: UINT = if (sub.enabled) MF_POPUP else MF_POPUP | MF_GRAYED;
                if (AppendMenuW(popup, flags, @intFromPtr(child), label.ptr) == 0) return error.MenuInstallFailed;
                appended = true; // the parent menu now owns and destroys `child`
            },
        }
    }
}

fn winSetTrayMenu(allocator: std.mem.Allocator, menu: TrayMenu) SetTrayMenuError!void {
    if (win_tray_hwnd == null) return error.MenuInstallFailed;
    const popup = CreatePopupMenu() orelse return error.MenuInstallFailed;
    errdefer _ = DestroyMenu(popup);
    try winAppendTrayItems(allocator, popup, menu.items);
    const old = win_tray_popup_menu;
    win_tray_popup_menu = popup;
    if (old) |old_popup| _ = DestroyMenu(old_popup);
}

fn winItemLabel(allocator: std.mem.Allocator, action: Item.ActionItem) ![:0]u16 {
    const label: []const u8 = blk: {
        if (action.shortcut) |sc| {
            if (action.shortcut_display) |d| break :blk try std.fmt.allocPrint(allocator, "{s}\t{s}", .{ action.title, d });
            const fmt = try zmenu.formatWindowsShortcut(allocator, sc);
            defer allocator.free(fmt);
            break :blk try std.fmt.allocPrint(allocator, "{s}\t{s}", .{ action.title, fmt });
        } else break :blk try allocator.dupe(u8, action.title);
    };
    defer allocator.free(label);
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, label);
}

fn winShutdownTray() void {
    if (!win_tray_icon_installed.swap(false, .acq_rel)) return;
    win_tray_wake_hwnd.store(0, .release);
    if (win_tray_hwnd) |hwnd| {
        var nid: NOTIFYICONDATAW = .{ .cbSize = @sizeOf(NOTIFYICONDATAW), .hWnd = hwnd, .uID = win_tray_nid, .uFlags = 0, .uCallbackMessage = 0, .hIcon = null, .szTip = @splat(0) };
        _ = Shell_NotifyIconW(NIM_DELETE, &nid);
        if (win_tray_icon_destroy) {
            if (win_tray_icon_handle) |hi| _ = DestroyIcon(hi);
            win_tray_icon_handle = null;
            win_tray_icon_destroy = false;
        }
        _ = RemoveWindowSubclass(hwnd, winTraySubclassProc, tray_subclass_id);
        if (win_tray_popup_menu) |m| {
            _ = DestroyMenu(m);
            win_tray_popup_menu = null;
        }
        if (win_tray_hwnd_owned) _ = DestroyWindow(hwnd);
        win_tray_hwnd = null;
        win_tray_hwnd_owned = false;
    }
    win_tray_v4 = false;
    _ = win_tray_pending_action_id.store(-1, .release);
}

fn winPollTrayActionId() c_int {
    return win_tray_pending_action_id.swap(-1, .acq_rel);
}

fn winPumpTray() void {
    if (!win_tray_icon_installed.load(.acquire)) return;
    winDrainMessages();
}

fn winDrainMessages() void {
    var msg: WinMSG = undefined;
    while (PeekMessageW(&msg, null, 0, 0, PM_REMOVE) != 0) {
        _ = TranslateMessage(&msg);
        _ = DispatchMessageW(&msg);
    }
}

fn winWaitEvents(timeout_ms: ?u32) void {
    // MWMO_INPUTAVAILABLE also returns for messages that arrived before the call but were not removed.
    _ = MsgWaitForMultipleObjectsEx(0, null, if (timeout_ms) |t| @min(t, INFINITE - 1) else INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    winDrainMessages();
}

fn winWake() void {
    const hwnd = win_tray_wake_hwnd.load(.acquire);
    if (hwnd == 0) return;
    if (win_tray_wake_pending.swap(true, .acq_rel)) return;
    if (PostMessageW(@ptrFromInt(hwnd), win_tray_wake_msg, 0, 0) == 0) win_tray_wake_pending.store(false, .release);
}

/// Extracts `LOWORD(lParam)` from a Windows tray callback message.
/// Under `NOTIFYICON_VERSION_4`, Windows packs `(uID << 16) | event` into `lParam`.
fn winTrayEventFromLParam(lparam: LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(lparam)));
}

/// Returns whether a tray callback `lParam` should open the popup menu.
/// Under `NOTIFYICON_VERSION_4`, Windows sends `WM_RBUTTONUP` immediately before
/// `WM_CONTEXTMENU`, so v4 mode triggers only on `WM_CONTEXTMENU` and `NIN_SELECT`.
fn winTrayShouldShowPopup(lparam: LPARAM, v4: bool) bool {
    const event: UINT = winTrayEventFromLParam(lparam);
    if (v4) {
        return event == WM_CONTEXTMENU or event == NIN_SELECT;
    }
    return event == WM_RBUTTONUP or event == WM_CONTEXTMENU or event == WM_LBUTTONUP;
}

fn winTraySubclassProc(hWnd: HWND, uMsg: UINT, wParam: WPARAM, lParam: LPARAM, uIdSubclass: UINT_PTR, dwRefData: DWORD_PTR) callconv(.winapi) LRESULT {
    _ = uIdSubclass;
    _ = dwRefData;
    if (uMsg == win_tray_wake_msg) {
        win_tray_wake_pending.store(false, .release);
        return 0;
    }
    if (uMsg == win_tray_callback_msg) {
        if (winTrayShouldShowPopup(lParam, win_tray_v4)) {
            if (win_tray_popup_menu) |popup| {
                var pt: WinPOINT = undefined;
                if (GetCursorPos(&pt) != 0) {
                    _ = SetForegroundWindow(hWnd);
                    const chosen = TrackPopupMenu(
                        popup,
                        TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_NONOTIFY | TPM_RETURNCMD,
                        pt.x,
                        pt.y,
                        0,
                        hWnd,
                        null,
                    );
                    _ = PostMessageW(hWnd, WM_NULL, 0, 0);
                    if (chosen >= @as(c_int, tray_command_base) and chosen <= 0xFFFF) {
                        win_tray_pending_action_id.store(chosen - @as(c_int, tray_command_base), .release);
                    }
                }
            }
            return 0;
        }
    }
    if (uMsg == WM_COMMAND) {
        const command: u16 = @truncate(wParam);
        if (command >= tray_command_base) {
            win_tray_pending_action_id.store(@intCast(command - tray_command_base), .release);
            return 0;
        }
    }
    return DefSubclassProc(hWnd, uMsg, wParam, lParam);
}

// ── Linux tray ────────────────────────────────────────────────────────────────

const linux_flat = zmenu.internal.dbus_menu_flat;

extern fn ztray_linux_tray_install(tooltip: [*:0]const u8, icon_name_or_null: ?[*:0]const u8, icon_png: ?[*]const u8, icon_png_len: c_int) c_int;
extern fn ztray_linux_tray_shutdown() void;
extern fn ztray_linux_tray_set_items(items: [*]const linux_flat.Row, n: c_int) c_int;
extern fn ztray_linux_tray_set_icon(icon_name_or_null: ?[*:0]const u8, icon_png: ?[*]const u8, icon_png_len: c_int) c_int;
extern fn ztray_linux_tray_set_tooltip(tooltip: [*:0]const u8) c_int;
extern fn ztray_linux_tray_take_pending() c_int;
extern fn ztray_linux_dbus_dispatch() void;
extern fn ztray_linux_dbus_fd() c_int;
extern fn ztray_linux_tray_host_state() c_int;

var linux_tray_active: std.atomic.Value(bool) = .init(false);

fn linuxInstallTrayIcon(allocator: std.mem.Allocator, tooltip: []const u8, icon_name: ?[]const u8, icon_png: ?[]const u8) InstallTrayIconError!void {
    if (icon_png) |png| if (png.len > @as(usize, @intCast(std.math.maxInt(c_int)))) return error.TrayInstallFailed;
    if (linux_tray_active.swap(true, .acq_rel)) return error.TrayAlreadyInstalled;
    errdefer _ = linux_tray_active.store(false, .release);
    const tip_z = try allocator.dupeSentinel(u8, tooltip, 0);
    defer allocator.free(tip_z);
    const icon_z: ?[:0]u8 = if (icon_name) |n| try allocator.dupeSentinel(u8, n, 0) else null;
    defer if (icon_z) |z| allocator.free(z);
    const png = icon_png orelse "";
    if (ztray_linux_tray_install(
        tip_z.ptr,
        if (icon_z) |z| z.ptr else null,
        if (png.len > 0) png.ptr else null,
        @intCast(png.len),
    ) == 0) {
        _ = linux_tray_active.store(false, .release);
        return error.TrayInstallFailed;
    }
}

fn linuxSetTrayIcon(allocator: std.mem.Allocator, icon: TrayIcon) SetTrayIconError!void {
    if (!linux_tray_active.load(.acquire)) return error.TrayNotInstalled;
    const png = icon.icon_png orelse "";
    if (png.len > @as(usize, @intCast(std.math.maxInt(c_int)))) return error.TrayIconFailed;
    const icon_z: ?[:0]u8 = if (icon.linux_icon_name) |n| try allocator.dupeSentinel(u8, n, 0) else null;
    defer if (icon_z) |z| allocator.free(z);
    if (ztray_linux_tray_set_icon(if (icon_z) |z| z.ptr else null, if (png.len > 0) png.ptr else null, @intCast(png.len)) == 0)
        return error.TrayIconFailed;
}

fn linuxSetTrayTooltip(allocator: std.mem.Allocator, tooltip: []const u8) SetTrayTooltipError!void {
    if (!linux_tray_active.load(.acquire)) return error.TrayNotInstalled;
    const tip_z = try allocator.dupeSentinel(u8, tooltip, 0);
    defer allocator.free(tip_z);
    if (ztray_linux_tray_set_tooltip(tip_z.ptr) == 0) return error.OutOfMemory;
}

fn linuxSetTrayMenu(allocator: std.mem.Allocator, menu: TrayMenu) SetTrayMenuError!void {
    if (!linux_tray_active.load(.acquire)) return error.MenuInstallFailed;
    var rows: linux_flat.Rows = .empty;
    defer linux_flat.deinit(allocator, &rows);

    // A tray menu opens directly with its items, as on macOS and Windows;
    // a submenu named after menu.title would add a level hosts show as one
    // lone entry.
    var next_id: i32 = undefined;
    try linux_flat.appendRoot(allocator, &rows, &next_id);
    try linux_flat.appendItems(allocator, &rows, 0, menu.items, &next_id);
    if (ztray_linux_tray_set_items(rows.items.ptr, @intCast(rows.items.len)) == 0) return error.DBusUnavailable;
}

fn linuxShutdownTray() void {
    if (!linux_tray_active.swap(false, .acq_rel)) return;
    ztray_linux_tray_shutdown();
}

fn linuxPollTrayActionId() c_int {
    ztray_linux_dbus_dispatch();
    return ztray_linux_tray_take_pending();
}

fn linuxPumpDBus() void {
    ztray_linux_dbus_dispatch();
}

/// eventfd written by `wake`, created on first use by whichever thread gets there first.
var linux_wake_fd: std.atomic.Value(i32) = .init(-1);

fn linuxWakeFd() i32 {
    const current = linux_wake_fd.load(.acquire);
    if (current >= 0) return current;
    const linux = std.os.linux;
    const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: i32 = @intCast(rc);
    if (linux_wake_fd.cmpxchgStrong(-1, fd, .acq_rel, .acquire)) |winner| {
        _ = linux.close(fd);
        return winner;
    }
    return fd;
}

fn linuxWake() void {
    const fd = linuxWakeFd();
    if (fd < 0) return;
    const one: u64 = 1;
    // A full counter (EAGAIN) already guarantees a pending wakeup.
    _ = std.os.linux.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
}

fn linuxWaitEvents(timeout_ms: ?u32) void {
    const linux = std.os.linux;
    // Write replies and signals queued since the last call before sleeping.
    ztray_linux_dbus_dispatch();

    var fds: [2]linux.pollfd = undefined;
    var n: usize = 0;
    const wake_fd = linuxWakeFd();
    if (wake_fd >= 0) {
        fds[n] = .{ .fd = wake_fd, .events = linux.POLL.IN };
        n += 1;
    }
    const bus_fd = ztray_linux_dbus_fd();
    if (bus_fd >= 0) {
        fds[n] = .{ .fd = bus_fd, .events = linux.POLL.IN };
        n += 1;
    }
    const timeout: i32 = if (timeout_ms) |t| @intCast(@min(t, std.math.maxInt(i32))) else -1;
    _ = linux.poll(&fds, @intCast(n), timeout);

    if (wake_fd >= 0) {
        var counter: u64 = 0;
        _ = linux.read(wake_fd, std.mem.asBytes(&counter), @sizeOf(u64));
    }
    ztray_linux_dbus_dispatch();
}

test "winTrayEventFromLParam extracts LOWORD from NOTIFYICON_VERSION_4 lParam" {
    const uid: usize = 1;
    const context_menu: LPARAM = @bitCast((uid << 16) | WM_CONTEXTMENU);
    const rbutton_up: LPARAM = @bitCast((uid << 16) | WM_RBUTTONUP);
    const nin_select: LPARAM = @bitCast((uid << 16) | NIN_SELECT);
    const legacy_rbutton_up: LPARAM = @bitCast(@as(usize, WM_RBUTTONUP));

    try std.testing.expectEqual(@as(u16, @intCast(WM_CONTEXTMENU)), winTrayEventFromLParam(context_menu));
    try std.testing.expectEqual(@as(u16, @intCast(WM_RBUTTONUP)), winTrayEventFromLParam(rbutton_up));
    try std.testing.expectEqual(@as(u16, @intCast(NIN_SELECT)), winTrayEventFromLParam(nin_select));
    try std.testing.expectEqual(@as(u16, @intCast(WM_RBUTTONUP)), winTrayEventFromLParam(legacy_rbutton_up));
}

test "winTrayShouldShowPopup handles NOTIFYICON_VERSION_4 without double-triggering WM_RBUTTONUP" {
    const uid: usize = 1;
    const v4_context_menu: LPARAM = @bitCast((uid << 16) | WM_CONTEXTMENU);
    const v4_rbutton_up: LPARAM = @bitCast((uid << 16) | WM_RBUTTONUP);
    const v4_lbutton_up: LPARAM = @bitCast((uid << 16) | WM_LBUTTONUP);
    const v4_nin_select: LPARAM = @bitCast((uid << 16) | NIN_SELECT);

    try std.testing.expect(winTrayShouldShowPopup(v4_context_menu, true));
    try std.testing.expect(winTrayShouldShowPopup(v4_nin_select, true));
    try std.testing.expect(!winTrayShouldShowPopup(v4_rbutton_up, true));
    try std.testing.expect(!winTrayShouldShowPopup(v4_lbutton_up, true));

    // Legacy fallback (when NIM_SETVERSION failed)
    try std.testing.expect(winTrayShouldShowPopup(@bitCast(@as(usize, WM_RBUTTONUP)), false));
    try std.testing.expect(winTrayShouldShowPopup(@bitCast(@as(usize, WM_CONTEXTMENU)), false));
    try std.testing.expect(winTrayShouldShowPopup(@bitCast(@as(usize, WM_LBUTTONUP)), false));
    try std.testing.expect(!winTrayShouldShowPopup(@bitCast(@as(usize, NIN_SELECT)), false));
}
