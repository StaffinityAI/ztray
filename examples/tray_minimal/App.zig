//! Minimal tray-only sample: no window toolkit, no menubar. On Windows a message-only HWND owns the tray icon.
//! The favicon PNG is embedded in the `ztray` package as `ztray.zig_favicon_png`; macOS/Windows use
//! `TrayIconOptions.icon_png`. Linux SNI uses `linux_icon_name`.
//!
//! The main thread blocks in `ztray.waitEvents`. A background thread asks it to swap the icon every
//! two seconds through `ztray.wake`, which is the only ztray call allowed off the UI thread.
const std = @import("std");
const builtin = @import("builtin");

const ztray = @import("ztray");

pub const std_options = std.Options{
    .log_level = .info,
};

const TrayAction = enum(c_int) {
    hello = 1,
    blink = 2,
    quit = 3,
    option_a = 10,
    option_b = 11,
    nested = 20,
};

/// Set by the blink thread, consumed by the UI thread after `waitEvents` returns.
var toggle_requested: std.atomic.Value(bool) = .init(false);
var stop_blinking: std.atomic.Value(bool) = .init(false);

const State = struct {
    blinking: bool = true,
    alternate_icon: bool = false,
    option: TrayAction = .option_a,
};

/// Backing storage for one menu: submenus refer to these arrays, so they must outlive `setTrayMenu`.
const MenuStorage = struct {
    top: [8]ztray.Item = undefined,
    options: [2]ztray.Item = undefined,
    deeper: [1]ztray.Item = undefined,
    nested: [1]ztray.Item = undefined,

    fn build(self: *MenuStorage, state: State) ztray.TrayMenu {
        self.nested = .{.{ .action = .{ .title = "Nested item", .action_id = @backingInt(TrayAction.nested) } }};
        self.deeper = .{.{ .submenu = .{ .title = "Deepest", .items = &self.nested } }};
        self.options = .{
            .{ .action = .{ .title = "Option A", .action_id = @backingInt(TrayAction.option_a), .checked = state.option == .option_a } },
            .{ .action = .{ .title = "Option B", .action_id = @backingInt(TrayAction.option_b), .checked = state.option == .option_b } },
        };
        self.top = .{
            .{ .action = .{ .title = "Say hello", .action_id = @backingInt(TrayAction.hello) } },
            .{ .action = .{ .title = "Blink icon", .action_id = @backingInt(TrayAction.blink), .checked = state.blinking } },
            .separator,
            .{ .submenu = .{ .title = "Options", .items = &self.options } },
            .{ .submenu = .{ .title = "Deeper", .items = &self.deeper } },
            .{ .submenu = .{ .title = "Disabled submenu", .enabled = false, .items = &self.nested } },
            .separator,
            .{ .action = .{ .title = "Quit", .action_id = @backingInt(TrayAction.quit) } },
        };
        return .{ .title = "Tray", .items = &self.top };
    }
};

fn applyMenu(gpa: std.mem.Allocator, state: State) void {
    var storage: MenuStorage = .{};
    ztray.setTrayMenu(gpa, storage.build(state)) catch |err|
        std.log.err("setTrayMenu: {s}", .{@errorName(err)});
}

/// The primary icon, and a visibly different alternate one per platform.
fn icon(alternate: bool) ztray.TrayIcon {
    return switch (builtin.os.tag) {
        .linux => .{ .linux_icon_name = if (alternate) "dialog-information" else "applications-utilities" },
        // Windows: no source loads the stock application icon.
        .windows => if (alternate) .{} else .{ .icon_png = ztray.zig_favicon_png },
        // macOS: the template version renders as a monochrome silhouette.
        else => .{ .icon_png = ztray.zig_favicon_png, .template = alternate },
    };
}

fn blinkThread(io: std.Io) void {
    while (!stop_blinking.load(.acquire)) {
        io.sleep(.fromSeconds(2), .awake) catch return;
        toggle_requested.store(true, .release);
        ztray.wake();
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    ztray.installTrayIcon(gpa, ztray.trayIcon(
        "ztray tray example",
        ztray.zig_favicon_png,
        "applications-utilities",
    )) catch |err| {
        std.log.err("installTrayIcon: {s}", .{@errorName(err)});
        return;
    };
    defer ztray.shutdownTray();

    var state: State = .{};
    applyMenu(gpa, state);

    const blinker = try std.Thread.spawn(.{}, blinkThread, .{io});
    defer {
        stop_blinking.store(true, .release);
        blinker.join();
    }

    std.log.info("Tray running. Use the tray icon menu (right-click on Windows).", .{});

    while (true) {
        ztray.waitEvents(null);

        if (toggle_requested.swap(false, .acq_rel) and state.blinking) {
            state.alternate_icon = !state.alternate_icon;
            ztray.setTrayIcon(gpa, icon(state.alternate_icon)) catch |err|
                std.log.err("setTrayIcon: {s}", .{@errorName(err)});
            ztray.setTrayTooltip(gpa, if (state.alternate_icon) "ztray: alternate icon" else "ztray tray example") catch |err|
                std.log.err("setTrayTooltip: {s}", .{@errorName(err)});
        }

        if (ztray.pollTrayAction(TrayAction)) |action| {
            switch (action) {
                .hello => std.log.info("Hello from tray", .{}),
                .blink => {
                    state.blinking = !state.blinking;
                    applyMenu(gpa, state);
                },
                .option_a, .option_b => {
                    state.option = action;
                    applyMenu(gpa, state);
                },
                .nested => std.log.info("Nested item chosen", .{}),
                .quit => return,
            }
        }
    }
}
