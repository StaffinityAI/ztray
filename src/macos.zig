const std = @import("std");

const types = @import("types.zig");

extern fn ZTrayMacOSBeginMainMenu() bool;
extern fn ZTrayMacOSBeginMenu(title: [*:0]const u8) bool;
extern fn ZTrayMacOSBeginSubmenu(title: [*:0]const u8, enabled: bool) bool;
extern fn ZTrayMacOSEndSubmenu() bool;
extern fn ZTrayMacOSAddItem(
    title: [*:0]const u8,
    action_id: c_int,
    key: [*:0]const u8,
    modifiers: u32,
    enabled: bool,
    checked: bool,
) bool;
extern fn ZTrayMacOSAddSeparator() bool;
extern fn ZTrayMacOSEndMenu() bool;
extern fn ZTrayMacOSEndMainMenu() bool;
extern fn ZTrayMacOSPollAction() c_int;

extern fn ZTrayMacOSPumpEventsTimeoutMs(ms: c_uint) void;

var macos_menu_installed: std.atomic.Value(bool) = .init(false);

/// The AppKit builder calls for one menu tree; the main menu and the tray share the item walk.
pub const MenuBuilder = struct {
    add_item: *const fn ([*:0]const u8, c_int, [*:0]const u8, u32, bool, bool) callconv(.c) bool,
    add_separator: *const fn () callconv(.c) bool,
    begin_submenu: *const fn ([*:0]const u8, bool) callconv(.c) bool,
    end_submenu: *const fn () callconv(.c) bool,
};

/// Adds `items` to the builder's current menu, descending into submenus.
pub fn addItems(allocator: std.mem.Allocator, items: []const types.Item, builder: MenuBuilder) error{ MenuInstallFailed, OutOfMemory }!void {
    for (items) |item| {
        switch (item) {
            .separator => {
                if (!builder.add_separator()) return error.MenuInstallFailed;
            },
            .action => |action| {
                const item_title = try allocator.dupeSentinel(u8, action.title, 0);
                defer allocator.free(item_title);

                var key_buf: [2]u8 = undefined;
                const key_empty = [_:0]u8{0};
                const key_z: [*:0]const u8 = if (action.shortcut) |shortcut| blk: {
                    key_buf[0] = shortcut.key.keyEquivalentByte();
                    key_buf[1] = 0;
                    break :blk key_buf[0..1 :0];
                } else key_empty[0..0 :0];

                const modifiers = if (action.shortcut) |shortcut| types.modifierMask(shortcut) else 0;
                if (!builder.add_item(item_title.ptr, action.action_id, key_z, modifiers, action.enabled, action.checked))
                    return error.MenuInstallFailed;
            },
            .submenu => |sub| {
                const title = try allocator.dupeSentinel(u8, sub.title, 0);
                defer allocator.free(title);
                if (!builder.begin_submenu(title.ptr, sub.enabled)) return error.MenuInstallFailed;
                try addItems(allocator, sub.items, builder);
                if (!builder.end_submenu()) return error.MenuInstallFailed;
            },
        }
    }
}

const main_menu_builder: MenuBuilder = .{
    .add_item = ZTrayMacOSAddItem,
    .add_separator = ZTrayMacOSAddSeparator,
    .begin_submenu = ZTrayMacOSBeginSubmenu,
    .end_submenu = ZTrayMacOSEndSubmenu,
};

pub fn installMainMenu(allocator: std.mem.Allocator, menu_bar: types.MenuBar) error{ MenuAlreadyInstalled, MenuInstallFailed, OutOfMemory }!void {
    if (macos_menu_installed.swap(true, .acq_rel)) return error.MenuAlreadyInstalled;
    errdefer _ = macos_menu_installed.store(false, .release);
    if (!ZTrayMacOSBeginMainMenu()) return error.MenuInstallFailed;

    for (menu_bar.menus) |menu| {
        const title = try allocator.dupeSentinel(u8, menu.title, 0);
        defer allocator.free(title);
        if (!ZTrayMacOSBeginMenu(title.ptr)) return error.MenuInstallFailed;
        try addItems(allocator, menu.items, main_menu_builder);
        if (!ZTrayMacOSEndMenu()) return error.MenuInstallFailed;
    }

    if (!ZTrayMacOSEndMainMenu()) return error.MenuInstallFailed;
}

pub fn pollActionId() c_int {
    return ZTrayMacOSPollAction();
}

pub fn pumpTrayEventsDarwin() void {
    ZTrayMacOSPumpEventsTimeoutMs(50);
}
