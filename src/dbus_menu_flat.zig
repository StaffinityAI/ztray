//! Flattens zmenu items into the parent-linked rows that `linux_dbus_menu.c` serves over
//! com.canonical.dbusmenu. Pure Zig with no D-Bus access, so it is unit-tested on every host.
const std = @import("std");

const types = @import("types.zig");

/// Mirrors `ZTrayLinuxItem` in `linux_dbus_menu.c`.
pub const Row = extern struct {
    id: i32,
    parent_id: i32,
    action_id: i32,
    flags: u32,
    shortcut_modifiers: u8,
    shortcut_key: u8,
    label: [*:0]const u8,
};

pub const FLAG_SEPARATOR: u32 = 1;
pub const FLAG_SUBMENU: u32 = 2;
pub const FLAG_DISABLED: u32 = 4;
pub const FLAG_CHECKED: u32 = 8;

/// `ZTRAY_MAX_ITEMS` in `linux_dbus_menu.c`, including the synthetic root.
pub const max_rows = 512;

pub const Error = error{ OutOfMemory, ActionIdOutOfRange, MenuTooLarge };

pub const Rows = std.ArrayList(Row);

/// Frees every label and the list itself.
pub fn deinit(allocator: std.mem.Allocator, rows: *Rows) void {
    for (rows.items) |row| allocator.free(std.mem.span(row.label));
    rows.deinit(allocator);
}

fn push(allocator: std.mem.Allocator, rows: *Rows, row: Row, label: []const u8) Error!void {
    if (rows.items.len >= max_rows) return error.MenuTooLarge;
    try rows.ensureUnusedCapacity(allocator, 1);
    var owned = row;
    owned.label = (try allocator.dupeSentinel(u8, label, 0)).ptr;
    rows.appendAssumeCapacity(owned);
}

/// Appends the synthetic DBusMenu root (id 0) and sets `next_id` to 1.
pub fn appendRoot(allocator: std.mem.Allocator, rows: *Rows, next_id: *i32) Error!void {
    try push(allocator, rows, .{ .id = 0, .parent_id = -1, .action_id = -1, .flags = FLAG_SUBMENU, .shortcut_modifiers = 0, .shortcut_key = 0, .label = undefined }, "");
    next_id.* = 1;
}

/// Appends `items` (recursively, depth first) as children of `parent_id`.
pub fn appendItems(allocator: std.mem.Allocator, rows: *Rows, parent_id: i32, items: []const types.Item, next_id: *i32) Error!void {
    for (items) |item| {
        const id = next_id.*;
        switch (item) {
            .separator => {
                try push(allocator, rows, .{ .id = id, .parent_id = parent_id, .action_id = -1, .flags = FLAG_SEPARATOR, .shortcut_modifiers = 0, .shortcut_key = 0, .label = undefined }, "");
                next_id.* += 1;
            },
            .action => |a| {
                if (a.action_id < 0) return error.ActionIdOutOfRange;
                var flags: u32 = 0;
                if (!a.enabled) flags |= FLAG_DISABLED;
                if (a.checked) flags |= FLAG_CHECKED;
                try push(allocator, rows, .{
                    .id = id,
                    .parent_id = parent_id,
                    .action_id = a.action_id,
                    .flags = flags,
                    .shortcut_modifiers = if (a.shortcut) |sc| @intCast(types.modifierMask(sc)) else 0,
                    .shortcut_key = if (a.shortcut) |sc| sc.key.keyEquivalentByte() else 0,
                    .label = undefined,
                }, a.title);
                next_id.* += 1;
            },
            .submenu => |sub| {
                var flags: u32 = FLAG_SUBMENU;
                if (!sub.enabled) flags |= FLAG_DISABLED;
                try push(allocator, rows, .{ .id = id, .parent_id = parent_id, .action_id = -1, .flags = flags, .shortcut_modifiers = 0, .shortcut_key = 0, .label = undefined }, sub.title);
                next_id.* += 1;
                try appendItems(allocator, rows, id, sub.items, next_id);
            },
        }
    }
}

/// Appends one submenu header (`menu.title`) under `parent_id`, then its items.
pub fn appendMenuAsChildOf(allocator: std.mem.Allocator, rows: *Rows, parent_id: i32, menu: types.Menu, next_id: *i32) Error!void {
    try appendItems(allocator, rows, parent_id, &.{.{ .submenu = .{ .title = menu.title, .items = menu.items } }}, next_id);
}

test "flattened menu preserves shortcut metadata" {
    const allocator = std.testing.allocator;
    var rows: Rows = .empty;
    defer deinit(allocator, &rows);

    const menu: types.Menu = .{
        .title = "File",
        .items = &.{.{ .action = .{
            .title = "Open",
            .action_id = 7,
            .shortcut = .{ .key = .o, .primary = true, .shift = true },
        } }},
    };
    var next_id: i32 = undefined;
    try appendRoot(allocator, &rows, &next_id);
    try appendMenuAsChildOf(allocator, &rows, 0, menu, &next_id);

    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    try std.testing.expectEqual(@as(u8, 'o'), rows.items[2].shortcut_key);
    try std.testing.expectEqual(@as(u8, @intCast(types.modifierMask(.{ .key = .o, .primary = true, .shift = true }))), rows.items[2].shortcut_modifiers);
}

test "nested submenus link children to their header and carry flags" {
    const allocator = std.testing.allocator;
    var rows: Rows = .empty;
    defer deinit(allocator, &rows);

    const items: []const types.Item = &.{
        .{ .action = .{ .title = "Top", .action_id = 1, .checked = true } },
        .{ .submenu = .{ .title = "Mic", .enabled = false, .items = &.{
            .{ .action = .{ .title = "Built-in", .action_id = 2 } },
            .{ .submenu = .{ .title = "More", .items = &.{
                .{ .action = .{ .title = "USB", .action_id = 3, .enabled = false } },
            } } },
        } } },
        .separator,
    };
    var next_id: i32 = undefined;
    try appendRoot(allocator, &rows, &next_id);
    try appendItems(allocator, &rows, 0, items, &next_id);

    // root, Top, Mic, Built-in, More, USB, separator
    try std.testing.expectEqual(@as(usize, 7), rows.items.len);
    try std.testing.expectEqual(FLAG_CHECKED, rows.items[1].flags);
    try std.testing.expectEqual(FLAG_SUBMENU | FLAG_DISABLED, rows.items[2].flags);
    try std.testing.expectEqualStrings("Mic", std.mem.span(rows.items[2].label));
    try std.testing.expectEqual(rows.items[2].id, rows.items[3].parent_id);
    try std.testing.expectEqual(rows.items[2].id, rows.items[4].parent_id);
    try std.testing.expectEqual(rows.items[4].id, rows.items[5].parent_id);
    try std.testing.expectEqual(FLAG_DISABLED, rows.items[5].flags);
    try std.testing.expectEqual(@as(i32, 0), rows.items[6].parent_id);
    try std.testing.expectEqual(FLAG_SEPARATOR, rows.items[6].flags);
    for (rows.items[1..], 1..) |row, i| try std.testing.expectEqual(@as(i32, @intCast(i)), row.id);
}

test "negative action ID inside a submenu is rejected" {
    const allocator = std.testing.allocator;
    var rows: Rows = .empty;
    defer deinit(allocator, &rows);
    var next_id: i32 = undefined;
    try appendRoot(allocator, &rows, &next_id);
    try std.testing.expectError(error.ActionIdOutOfRange, appendItems(allocator, &rows, 0, &.{.{ .submenu = .{ .title = "S", .items = &.{
        .{ .action = .{ .title = "Bad", .action_id = -1 } },
    } } }}, &next_id));
}

test "nested items count toward the row limit" {
    const allocator = std.testing.allocator;
    var rows: Rows = .empty;
    defer deinit(allocator, &rows);

    var leaves: [max_rows - 2]types.Item = undefined;
    for (&leaves, 0..) |*leaf, i| leaf.* = .{ .action = .{ .title = "x", .action_id = @intCast(i) } };

    // root + header + (max_rows - 2) leaves = max_rows: fits exactly.
    var next_id: i32 = undefined;
    try appendRoot(allocator, &rows, &next_id);
    try appendItems(allocator, &rows, 0, &.{.{ .submenu = .{ .title = "S", .items = &leaves } }}, &next_id);
    try std.testing.expectEqual(@as(usize, max_rows), rows.items.len);

    // One more nested leaf does not.
    try std.testing.expectError(error.MenuTooLarge, appendItems(allocator, &rows, 0, &.{.{ .submenu = .{ .title = "T", .items = &.{} } }}, &next_id));
}
