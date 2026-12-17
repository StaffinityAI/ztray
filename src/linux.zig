const std = @import("std");

const types = @import("types.zig");
const flat = @import("dbus_menu_flat.zig");

pub const LinuxItemC = flat.Row;

extern fn ztray_linux_appmenu_registrar_has_owner() c_int;

extern fn ztray_linux_dbus_init() c_int;
extern fn ztray_linux_dbus_shutdown() void;
extern fn ztray_linux_dbus_set_items(items: [*]const LinuxItemC, n: c_int) c_int;
extern fn ztray_linux_dbus_dispatch() void;
extern fn ztray_linux_dbus_take_pending() c_int;

var menu_installed: std.atomic.Value(bool) = .init(false);

/// Session D-Bus `NameHasOwner` for `com.canonical.AppMenu.Registrar`. `false` means no global AppMenu host (typical DVUI in-app menubar fallback). `null` while the asynchronous query is pending, unavailable, or stubbed.
pub fn appMenuRegistrarHasOwner() ?bool {
    return switch (ztray_linux_appmenu_registrar_has_owner()) {
        0 => false,
        1 => true,
        else => null,
    };
}

pub fn installMainMenu(allocator: std.mem.Allocator, menu_bar: types.MenuBar) error{ DBusUnavailable, OutOfMemory, ActionIdOutOfRange, MenuAlreadyInstalled, MenuTooLarge }!void {
    if (menu_installed.load(.acquire)) return error.MenuAlreadyInstalled;

    var rows: flat.Rows = .empty;
    defer flat.deinit(allocator, &rows);

    var next_id: i32 = undefined;
    try flat.appendRoot(allocator, &rows, &next_id);
    for (menu_bar.menus) |menu| {
        try flat.appendMenuAsChildOf(allocator, &rows, 0, menu, &next_id);
    }

    if (ztray_linux_dbus_init() == 0) return error.DBusUnavailable;
    errdefer ztray_linux_dbus_shutdown();

    if (ztray_linux_dbus_set_items(rows.items.ptr, @intCast(rows.items.len)) == 0) return error.DBusUnavailable;

    menu_installed.store(true, .release);
}

pub fn pollActionId() c_int {
    ztray_linux_dbus_dispatch();
    return ztray_linux_dbus_take_pending();
}

pub fn pumpLinuxDBus() void {
    ztray_linux_dbus_dispatch();
}

test {
    _ = flat;
}
