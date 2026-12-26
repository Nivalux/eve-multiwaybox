const std = @import("std");
const api = @import("api");
pub const app = @import("app.zig");
const cfg_mod = @import("cfg.zig");
const log = @import("log.zig");
const out = @import("out.zig");
const layout = @import("layout.zig");
const capture = @import("capture.zig");
const render = @import("render.zig");
const windows = @import("windows.zig");
const ipc = @import("ipc.zig");
const consts = @import("consts.zig");

const App = app.App;
const Window = app.Window;
const OutInfo = app.OutInfo;

const BTN_LEFT: u32 = 0x110;

fn errPrint(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stderr().writer(out.io, &buf);
    w.interface.print(fmt ++ "\n", args) catch {};
    w.interface.flush() catch {};
}

fn fixedToDouble(f: api.wl_fixed_t) f64 {
    return @as(f64, @floatFromInt(f)) / 256.0;
}

fn ifaceEq(iface: [*c]const u8, want: *const api.struct_wl_interface) bool {
    return std.mem.eql(u8, std.mem.span(iface), std.mem.span(want.name));
}

// ---- xdg ----

fn xdgSurfaceConfigure(d: ?*anyopaque, s: ?*api.xdg_surface, serial: u32) callconv(.c) void {
    const a: *App = @ptrCast(@alignCast(d.?));
    api.xdg_surface_ack_configure(s.?, serial);
    if (a.want_w > 0 and a.want_h > 0 and (a.want_w != a.width or a.want_h != a.height)) {
        render.panelResize(a, a.want_w, a.want_h);
    }
}

fn xdgTlConfigure(
    d: ?*anyopaque,
    t: ?*api.xdg_toplevel,
    width: i32,
    height: i32,
    states: ?*api.wl_array,
) callconv(.c) void {
    _ = t;
    _ = states;
    const a: *App = @ptrCast(@alignCast(d.?));
    if (width > 0) a.want_w = width;
    if (height > 0) a.want_h = height;
}

fn xdgTlClose(d: ?*anyopaque, t: ?*api.xdg_toplevel) callconv(.c) void {
    _ = t;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.run = false;
}

fn xdgTlWmCaps(d: ?*anyopaque, t: ?*api.xdg_toplevel, caps: ?*api.wl_array) callconv(.c) void {
    _ = d;
    _ = t;
    _ = caps;
}

pub const xdg_surface_listener = api.xdg_surface_listener{
    .configure = xdgSurfaceConfigure,
};

pub const xdg_toplevel_listener = api.xdg_toplevel_listener{
    .configure = xdgTlConfigure,
    .close = xdgTlClose,
    .wm_capabilities = xdgTlWmCaps,
};

fn wmBasePing(d: ?*anyopaque, wm: ?*api.xdg_wm_base, serial: u32) callconv(.c) void {
    _ = d;
    api.xdg_wm_base_pong(wm.?, serial);
}

pub const wm_base_listener = api.xdg_wm_base_listener{
    .ping = wmBasePing,
};

// ---- output ----

fn outGeometry(
    d: ?*anyopaque,
    o: ?*api.wl_output,
    x: i32,
    y: i32,
    pw: i32,
    ph: i32,
    sub: i32,
    make: [*c]const u8,
    model: [*c]const u8,
    transform: i32,
) callconv(.c) void {
    _ = d;
    _ = o;
    _ = x;
    _ = y;
    _ = pw;
    _ = ph;
    _ = sub;
    _ = make;
    _ = model;
    _ = transform;
}

fn outMode(
    d: ?*anyopaque,
    o: ?*api.wl_output,
    flags: u32,
    width: i32,
    height: i32,
    refresh: i32,
) callconv(.c) void {
    _ = o;
    _ = refresh;
    const oi: *OutInfo = @ptrCast(@alignCast(d.?));
    if (flags & @as(u32, api.WL_OUTPUT_MODE_CURRENT) != 0) {
        oi.width = width;
        oi.height = height;
        oi.got_mode = true;
    }
}

fn outDone(d: ?*anyopaque, o: ?*api.wl_output) callconv(.c) void {
    _ = d;
    _ = o;
}

fn outScale(d: ?*anyopaque, o: ?*api.wl_output, factor: i32) callconv(.c) void {
    _ = o;
    const oi: *OutInfo = @ptrCast(@alignCast(d.?));
    oi.scale = factor;
}

fn outName(d: ?*anyopaque, o: ?*api.wl_output, name: [*c]const u8) callconv(.c) void {
    _ = o;
    const oi: *OutInfo = @ptrCast(@alignCast(d.?));
    app.setStr(app.g_app.?.allocator, &oi.name, std.mem.sliceTo(name, 0));
}

fn outDesc(d: ?*anyopaque, o: ?*api.wl_output, description: [*c]const u8) callconv(.c) void {
    _ = d;
    _ = o;
    _ = description;
}

pub const output_listener = api.wl_output_listener{
    .geometry = outGeometry,
    .mode = outMode,
    .done = outDone,
    .scale = outScale,
    .name = outName,
    .description = outDesc,
};

// ---- keyboard ----

fn kbMods(
    d: ?*anyopaque,
    k: ?*api.wl_keyboard,
    serial: u32,
    dep: u32,
    lat: u32,
    lck: u32,
    group: u32,
) callconv(.c) void {
    _ = k;
    _ = serial;
    _ = lat;
    _ = lck;
    _ = group;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.shift_down = (dep & 0x1) != 0;
}

fn kbKeymap(d: ?*anyopaque, k: ?*api.wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    _ = d;
    _ = k;
    _ = format;
    _ = size;
    _ = std.os.linux.close(@intCast(fd));
}

fn kbEnter(
    d: ?*anyopaque,
    k: ?*api.wl_keyboard,
    serial: u32,
    surface: ?*api.wl_surface,
    keys: ?*api.wl_array,
) callconv(.c) void {
    _ = d;
    _ = k;
    _ = serial;
    _ = surface;
    _ = keys;
}

fn kbKey(
    d: ?*anyopaque,
    k: ?*api.wl_keyboard,
    serial: u32,
    time: u32,
    key: u32,
    state: u32,
) callconv(.c) void {
    _ = d;
    _ = k;
    _ = serial;
    _ = time;
    _ = key;
    _ = state;
}

fn kbRepeatInfo(d: ?*anyopaque, k: ?*api.wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    _ = d;
    _ = k;
    _ = rate;
    _ = delay;
}

fn kbLeave(d: ?*anyopaque, k: ?*api.wl_keyboard, serial: u32, surface: ?*api.wl_surface) callconv(.c) void {
    _ = k;
    _ = serial;
    _ = surface;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.shift_down = false;
}

pub const keyboard_listener = api.wl_keyboard_listener{
    .keymap = kbKeymap,
    .enter = kbEnter,
    .leave = kbLeave,
    .key = kbKey,
    .modifiers = kbMods,
    .repeat_info = kbRepeatInfo,
};

// ---- seat ----

fn seatCaps(d: ?*anyopaque, seat: ?*api.wl_seat, caps: u32) callconv(.c) void {
    const a: *App = @ptrCast(@alignCast(d.?));
    if (caps & @as(u32, api.WL_SEAT_CAPABILITY_POINTER) != 0 and a.pointer == null) {
        a.pointer = api.wl_seat_get_pointer(seat.?);
        _ = api.wl_pointer_add_listener(a.pointer.?, &pointer_listener, a);
    }
    if (caps & @as(u32, api.WL_SEAT_CAPABILITY_KEYBOARD) != 0 and a.keyboard == null) {
        a.keyboard = api.wl_seat_get_keyboard(seat.?);
        _ = api.wl_keyboard_add_listener(a.keyboard.?, &keyboard_listener, a);
    }
}

fn seatName(d: ?*anyopaque, seat: ?*api.wl_seat, name: [*c]const u8) callconv(.c) void {
    _ = d;
    _ = seat;
    _ = name;
}

pub const seat_listener = api.wl_seat_listener{
    .capabilities = seatCaps,
    .name = seatName,
};

// ---- pointer ----

fn ptrEnter(
    d: ?*anyopaque,
    p: ?*api.wl_pointer,
    serial: u32,
    surface: ?*api.wl_surface,
    sx: api.wl_fixed_t,
    sy: api.wl_fixed_t,
) callconv(.c) void {
    _ = p;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.serial = serial;
    if (surface != a.surface) return;
    ensureCursor(a);
    applyCursor(a, "left_ptr");
    a.ptr_x = fixedToDouble(sx);
    a.ptr_y = fixedToDouble(sy);
    slotAt(a, a.ptr_x, a.ptr_y);
}

fn ptrLeave(d: ?*anyopaque, p: ?*api.wl_pointer, serial: u32, surface: ?*api.wl_surface) callconv(.c) void {
    _ = p;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.serial = serial;
    if (surface != a.surface) return;
    if (a.hover != -1) {
        a.hover = -1;
        a.dirty = true;
    }
}

fn ptrMotion(d: ?*anyopaque, p: ?*api.wl_pointer, time: u32, sx: api.wl_fixed_t, sy: api.wl_fixed_t) callconv(.c) void {
    _ = p;
    _ = time;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.ptr_x = fixedToDouble(sx);
    a.ptr_y = fixedToDouble(sy);
    slotAt(a, a.ptr_x, a.ptr_y);
}

fn ptrButton(
    d: ?*anyopaque,
    p: ?*api.wl_pointer,
    serial: u32,
    time: u32,
    button: u32,
    state: u32,
) callconv(.c) void {
    _ = p;
    _ = time;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.serial = serial;
    if (button != BTN_LEFT) return;
    if (state != @as(u32, api.WL_POINTER_BUTTON_STATE_PRESSED)) return;
    if (a.hover < 0) {
        if (a.toplevel != null and a.seat != null) {
            api.xdg_toplevel_move(a.toplevel.?, a.seat.?, serial);
        }
        return;
    }
    var k: usize = 0;
    while (k < @as(usize, @intCast(a.n_win))) : (k += 1) {
        const w = &a.win[k];
        if (w.used and w.slot == a.hover) {
            app.logMsg(a, "focus {s}", .{w.title});
            ipc.ipcFocus(a, w);
            break;
        }
    }
}

fn ptrAxis(d: ?*anyopaque, p: ?*api.wl_pointer, t: u32, axis: u32, v: api.wl_fixed_t) callconv(.c) void {
    _ = p;
    _ = t;
    const a: *App = @ptrCast(@alignCast(d.?));
    if (axis != @as(u32, api.WL_POINTER_AXIS_VERTICAL_SCROLL) or !a.shift_down) return;
    const delta = fixedToDouble(v);
    if (delta == 0) return;
    var step = -delta * 0.05;
    if (step > 0.05) step = 0.05;
    if (step < -0.05) step = -0.05;
    var c = a.crop + step;
    if (c < 0) c = 0;
    if (c > consts.CROP_MAX) c = consts.CROP_MAX;
    if (c != a.crop) {
        a.crop = c;
        a.dirty = true;
        app.logMsg(a, "crop global: {d:.0}%", .{c * 100});
    }
}

fn ptrFrame(d: ?*anyopaque, p: ?*api.wl_pointer) callconv(.c) void {
    _ = d;
    _ = p;
}

fn ptrAxisStop(d: ?*anyopaque, p: ?*api.wl_pointer, t: u32, axis: u32) callconv(.c) void {
    _ = d;
    _ = p;
    _ = t;
    _ = axis;
}

fn ptrAxisDiscrete(d: ?*anyopaque, p: ?*api.wl_pointer, axis: u32, v: i32) callconv(.c) void {
    _ = d;
    _ = p;
    _ = axis;
    _ = v;
}

fn ptrAxisSource(d: ?*anyopaque, p: ?*api.wl_pointer, src: u32) callconv(.c) void {
    _ = d;
    _ = p;
    _ = src;
}

fn ptrAxisValue120(d: ?*anyopaque, p: ?*api.wl_pointer, axis: u32, v: i32) callconv(.c) void {
    _ = d;
    _ = p;
    _ = axis;
    _ = v;
}

fn ptrAxisRelDir(d: ?*anyopaque, p: ?*api.wl_pointer, axis: u32, dir: u32) callconv(.c) void {
    _ = d;
    _ = p;
    _ = axis;
    _ = dir;
}

fn ptrWarp(d: ?*anyopaque, p: ?*api.wl_pointer, x: api.wl_fixed_t, y: api.wl_fixed_t) callconv(.c) void {
    _ = p;
    const a: *App = @ptrCast(@alignCast(d.?));
    a.ptr_x = fixedToDouble(x);
    a.ptr_y = fixedToDouble(y);
    slotAt(a, a.ptr_x, a.ptr_y);
}

pub const pointer_listener = api.wl_pointer_listener{
    .enter = ptrEnter,
    .leave = ptrLeave,
    .motion = ptrMotion,
    .button = ptrButton,
    .axis = ptrAxis,
    .frame = ptrFrame,
    .axis_source = ptrAxisSource,
    .axis_stop = ptrAxisStop,
    .axis_discrete = ptrAxisDiscrete,
    .axis_value120 = ptrAxisValue120,
    .axis_relative_direction = ptrAxisRelDir,
    .warp = ptrWarp,
};

// ---- registry ----

fn registryGlobal(d: ?*anyopaque, registry: ?*api.wl_registry, name: u32, iface: [*c]const u8, version: u32) callconv(.c) void {
    _ = version;
    const a: *App = @ptrCast(@alignCast(d.?));
    if (ifaceEq(iface, &api.wl_compositor_interface)) {
        a.compositor = @ptrCast(api.wl_registry_bind(registry.?, name, &api.wl_compositor_interface, 4));
    } else if (ifaceEq(iface, &api.wl_shm_interface)) {
        a.shm = @ptrCast(api.wl_registry_bind(registry.?, name, &api.wl_shm_interface, 1));
    } else if (ifaceEq(iface, &api.wl_seat_interface)) {
        a.seat = @ptrCast(api.wl_registry_bind(registry.?, name, &api.wl_seat_interface, 5));
        _ = api.wl_seat_add_listener(a.seat.?, &seat_listener, a);
    } else if (ifaceEq(iface, &api.xdg_wm_base_interface)) {
        a.wm_base = @ptrCast(api.wl_registry_bind(registry.?, name, &api.xdg_wm_base_interface, 1));
        _ = api.xdg_wm_base_add_listener(a.wm_base.?, &wm_base_listener, a);
    } else if (ifaceEq(iface, &api.ext_foreign_toplevel_list_v1_interface)) {
        a.toplevel_list = @ptrCast(api.wl_registry_bind(registry.?, name, &api.ext_foreign_toplevel_list_v1_interface, 1));
        _ = api.ext_foreign_toplevel_list_v1_add_listener(a.toplevel_list.?, &windows.list_listener, a);
    } else if (ifaceEq(iface, &api.ext_image_copy_capture_manager_v1_interface)) {
        a.cap_manager = @ptrCast(api.wl_registry_bind(registry.?, name, &api.ext_image_copy_capture_manager_v1_interface, 1));
    } else if (ifaceEq(iface, &api.ext_foreign_toplevel_image_capture_source_manager_v1_interface)) {
        a.toplevel_cap_manager = @ptrCast(api.wl_registry_bind(registry.?, name, &api.ext_foreign_toplevel_image_capture_source_manager_v1_interface, 1));
    } else if (ifaceEq(iface, &api.wl_output_interface)) {
        const oi = a.allocator.create(OutInfo) catch return;
        oi.* = .{};
        oi.wl = @ptrCast(api.wl_registry_bind(registry.?, name, &api.wl_output_interface, 4));
        oi.scale = 1;
        _ = api.wl_output_add_listener(oi.wl.?, &output_listener, oi);
        a.outputs.append(a.allocator, oi) catch {};
    }
}

fn registryGlobalRemove(d: ?*anyopaque, registry: ?*api.wl_registry, name: u32) callconv(.c) void {
    _ = d;
    _ = registry;
    _ = name;
}

pub const registry_listener = api.wl_registry_listener{
    .global = registryGlobal,
    .global_remove = registryGlobalRemove,
};

// ---- hover / cursor ----

fn slotAt(a: *App, x: f64, y: f64) void {
    var hit: i32 = -1;
    var i: i32 = 0;
    while (i < a.n_slot) : (i += 1) {
        const rect = layout.tileRect(a, i) orelse continue;
        const tx: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.x)));
        const ty: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.y)));
        const tw: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.w)));
        const th: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.h)));
        if (x >= tx and x < tx + tw and y >= ty and y < ty + th) {
            var found = false;
            var k: usize = 0;
            while (k < @as(usize, @intCast(a.n_win))) : (k += 1) {
                if (a.win[k].used and a.win[k].slot == i) {
                    found = true;
                }
            }
            if (found) {
                hit = i;
                break;
            }
        }
    }
    if (hit != a.hover) {
        a.hover = hit;
        a.dirty = true;
    }
}

fn ensureCursor(a: *App) void {
    if (a.cursor_theme != null or a.shm == null) return;
    a.cursor_theme = api.wl_cursor_theme_load(null, 24, a.shm.?);
    a.cursor_surface = api.wl_compositor_create_surface(a.compositor.?);
}

fn applyCursor(a: *App, name: [*:0]const u8) void {
    if (a.pointer == null or a.cursor_theme == null) return;
    const raw = api.wl_cursor_theme_get_cursor(a.cursor_theme.?, name);
    if (raw == null) return;
    const cursor: *api.struct_wl_cursor = @ptrCast(raw);
    if (cursor.images[0] == null) return;
    const img: *api.struct_wl_cursor_image = @ptrCast(cursor.images[0]);
    const b = api.wl_cursor_image_get_buffer(img) orelse return;
    api.wl_surface_attach(a.cursor_surface.?, b, 0, 0);
    api.wl_surface_damage(a.cursor_surface.?, 0, 0, @intCast(img.width), @intCast(img.height));
    api.wl_surface_commit(a.cursor_surface.?);
    api.wl_pointer_set_cursor(a.pointer.?, a.serial, a.cursor_surface, @intCast(img.hotspot_x), @intCast(img.hotspot_y));
}

// ---- tick ----

fn handleTick(a: *App) void {
    var drops: u64 = 0;
    while ((std.posix.read(a.timer_fd, std.mem.asBytes(&drops)) catch 0) > 0) {}
    ipc.ipcConnect(a);
    var i: usize = 0;
    while (i < @as(usize, @intCast(a.n_win))) : (i += 1) {
        if (a.win[i].used) {
            capture.capStep(a, &a.win[i]);
        }
    }
    if (a.dirty) {
        render.draw(a);
    }
    if (app.nowMs() >= a.next_snapshot) {
        const interval: i64 = if (a.n_win > 0) 4000 else 1500;
        a.next_snapshot = app.nowMs() + interval;
        ipc.ipcSnapshot(a);
    }
    if (!a.hint_done and a.configured and a.n_slot == 0 and app.nowMs() > a.start_ms + 2000) {
        var known: i32 = 0;
        var k: usize = 0;
        while (k < @as(usize, @intCast(a.n_win))) : (k += 1) {
            if (a.win[k].used) known += 1;
        }
        a.hint_done = true;
        log.always("Keine Kacheln: {d} Fenster bekannt, aber keins passt zum Filter.", .{known});
        log.always(
            "'eve-multiwaybox --list' zeigt Titel und app_id; '--all' zeigt jedes Fenster als Kachel.",
            .{},
        );
    }
}

// ---- run ----

fn run(a: *App) void {
    const ns: i64 = 1_000_000_000 / @max(a.cfg.fps, 1);
    const its = std.os.linux.itimerspec{
        .it_interval = .{ .sec = @divTrunc(ns, 1_000_000_000), .nsec = @rem(ns, 1_000_000_000) },
        .it_value = .{ .sec = @divTrunc(ns, 1_000_000_000), .nsec = @rem(ns, 1_000_000_000) },
    };
    const tfd = std.os.linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    if (std.os.linux.errno(tfd) != .SUCCESS) {
        errPrint("timerfd failed", .{});
        return;
    }
    a.timer_fd = @intCast(tfd);
    _ = std.os.linux.timerfd_settime(a.timer_fd, std.mem.zeroes(std.os.linux.TFD.TIMER), &its, null);

    a.display = api.wl_display_connect(null);
    if (a.display == null) {
        errPrint("cannot connect to wayland compositor", .{});
        return;
    }
    const registry = api.wl_display_get_registry(a.display.?);
    _ = api.wl_registry_add_listener(registry, &registry_listener, a);
    _ = api.wl_display_roundtrip(a.display.?);
    _ = api.wl_display_roundtrip(a.display.?);

    if (a.compositor == null or a.shm == null or a.wm_base == null) {
        errPrint("missing compositor interface (compositor/shm/xdg-shell)", .{});
        return;
    }
    if (a.toplevel_cap_manager == null) {
        errPrint("compositor lacks ext_foreign_toplevel_image_capture_source_manager_v1", .{});
        return;
    }
    if (a.cap_manager == null) {
        errPrint("compositor lacks ext_image_copy_capture_manager_v1", .{});
        return;
    }

    var target: ?*OutInfo = null;
    for (a.outputs.items) |oi| {
        if (a.cfg.output_name.len > 0 and std.mem.eql(u8, oi.name, a.cfg.output_name)) {
            target = oi;
            break;
        }
        if (target == null) target = oi;
    }
    const target_out = target orelse {
        errPrint("no outputs found", .{});
        return;
    };
    if (a.cfg.output_name.len > 0 and !std.mem.eql(u8, target_out.name, a.cfg.output_name)) {
        var list = std.ArrayList(u8).empty;
        defer list.deinit(a.allocator);
        list.print(a.allocator, "output '{s}' not found, available:", .{a.cfg.output_name}) catch return;
        for (a.outputs.items) |oi| {
            list.print(a.allocator, " {s}", .{if (oi.name.len > 0) oi.name else "(unnamed)"}) catch {};
        }
        errPrint("{s}", .{list.items});
        return;
    }
    a.target = target_out;
    a.scale = if (target_out.scale > 0) target_out.scale else 1;
    log.always("Vorschau-Fenster auf Monitor '{s}' ({d}x{d})", .{ target_out.name, target_out.width, target_out.height });
    if (a.cfg.n_match > 0 and a.cfg.app_id.len > 0) {
        log.always(
            "Filter: app_id enthält '{s}' und Titel enthält '{s}'{s}{s}",
            .{
                a.cfg.app_id,
                a.cfg.match[0],
                if (a.cfg.n_match > 1) " (u. a.)" else "",
                if (a.cfg.launcher) "" else ", Launcher ohne Kachel",
            },
        );
    } else if (a.cfg.app_id.len > 0) {
        log.always(
            "Filter: app_id enthält '{s}'{s}",
            .{ a.cfg.app_id, if (a.cfg.launcher) "" else ", Launcher ohne Kachel" },
        );
    } else if (a.cfg.n_match > 0) {
        log.always(
            "Filter: Titel enthält '{s}'{s}",
            .{ a.cfg.match[0], if (a.cfg.n_match > 1) " (u. a.)" else "" },
        );
    } else {
        log.always("Filter: alle Fenster", .{});
    }
    {
        var list = std.ArrayList(u8).empty;
        defer list.deinit(a.allocator);
        list.appendSlice(a.allocator, "Monitore:") catch {};
        for (a.outputs.items) |oi| {
            list.print(a.allocator, " {s}({d}x{d})", .{ if (oi.name.len > 0) oi.name else "(ohne Namen)", oi.width, oi.height }) catch {};
        }
        errPrint("{s}", .{list.items});
    }

    a.surface = api.wl_compositor_create_surface(a.compositor.?);
    a.xdg_surface = api.xdg_wm_base_get_xdg_surface(a.wm_base.?, a.surface.?);
    _ = api.xdg_surface_add_listener(a.xdg_surface.?, &xdg_surface_listener, a);
    a.toplevel = api.xdg_surface_get_toplevel(a.xdg_surface.?);
    _ = api.xdg_toplevel_add_listener(a.toplevel.?, &xdg_toplevel_listener, a);
    api.xdg_toplevel_set_app_id(a.toplevel.?, "eve-multiwaybox");
    api.xdg_toplevel_set_title(a.toplevel.?, "EVE Multiwaybox");
    api.xdg_toplevel_set_min_size(a.toplevel.?, 320, 180);
    a.want_w = a.cfg.width;
    a.want_h = a.cfg.height;
    render.panelResize(a, a.cfg.width, a.cfg.height);
    api.wl_surface_commit(a.surface.?);

    if (a.toplevel_list == null) {
        errPrint("Compositor bietet keine ext_foreign_toplevel_list_v1", .{});
    }

    ipc.ipcConnect(a);
    ipc.ipcSnapshot(a);
    a.start_ms = app.nowMs();
    a.next_snapshot = a.start_ms + 2000;
    const wl_fd = api.wl_display_get_fd(a.display.?);

    while (a.run) {
        while (api.wl_display_prepare_read(a.display.?) != 0) {
            _ = api.wl_display_dispatch_pending(a.display.?);
        }
        if (api.wl_display_flush(a.display.?) < 0) {
            api.wl_display_cancel_read(a.display.?);
            errPrint("wayland flush failed", .{});
            break;
        }
        var p: [3]std.posix.pollfd = undefined;
        var n: usize = 0;
        p[n] = .{ .fd = wl_fd, .events = std.os.linux.POLL.IN };
        n += 1;
        p[n] = .{ .fd = a.timer_fd, .events = std.os.linux.POLL.IN };
        n += 1;
        if (a.ipc_fd >= 0) {
            p[n] = .{ .fd = a.ipc_fd, .events = std.os.linux.POLL.IN };
            n += 1;
        }
        const ready = std.posix.poll(p[0..n], 100) catch {
            api.wl_display_cancel_read(a.display.?);
            break;
        };
        _ = ready;
        if (p[0].revents != 0) {
            _ = api.wl_display_read_events(a.display.?);
        } else {
            api.wl_display_cancel_read(a.display.?);
        }
        if (api.wl_display_dispatch_pending(a.display.?) < 0) {
            errPrint("wayland connection lost", .{});
            break;
        }
        if (p[1].revents != 0) {
            handleTick(a);
        }
        if (n > 2 and p[2].revents != 0) {
            if ((p[2].revents & std.os.linux.POLL.HUP) != 0 or (p[2].revents & std.os.linux.POLL.ERR) != 0) {
                _ = std.os.linux.close(a.ipc_fd);
                a.ipc_fd = -1;
                a.ipc_next_try = app.nowMs() + 3000;
            } else {
                ipc.ipcDrain(a);
            }
        }
    }
}

pub fn main(init: std.process.Init) !void {
    out.io = init.io;
    const alloc = init.gpa;

    var cfg = cfg_mod.parse(alloc, init.minimal.args) orelse std.process.exit(1);

    if (cfg.list_only) {
        cfg_mod.usage(std.mem.sliceTo(init.minimal.args.vector[0], 0));
        const path = ipc.ipcPath(alloc, init.minimal.environ) orelse {
            errPrint("no ipc socket path", .{});
            std.process.exit(1);
        };
        const rc: u8 = @intCast(ipc.listWindows(alloc, path, cfg.n_match));
        cfg_mod.deinit(alloc, &cfg);
        alloc.free(path);
        std.process.exit(rc);
    }

    try layout.init(alloc);

    const a = try alloc.create(App);
    a.* = .{ .allocator = alloc, .cfg = cfg, .outputs = .empty };
    for (&a.win) |*w| w.* = .{};
    app.g_app = a;
    a.ipc_path = ipc.ipcPath(alloc, init.minimal.environ) orelse "";

    run(a);
    cleanup(a);
}

fn cleanup(a: *App) void {
    const alloc = a.allocator;
    for (&a.win) |*w| {
        capture.capClose(w);
        app.freeWinStrings(alloc, w);
    }
    for (a.outputs.items) |oi| {
        if (oi.name.len > 0) alloc.free(oi.name);
        alloc.destroy(oi);
    }
    a.outputs.deinit(alloc);
    if (a.ipc_path.len > 0) alloc.free(a.ipc_path);
    cfg_mod.deinit(alloc, &a.cfg);
    layout.deinit(alloc);
    alloc.destroy(a);
}
