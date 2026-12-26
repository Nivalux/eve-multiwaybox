const std = @import("std");
const api = @import("api");
const cfg_mod = @import("cfg.zig");
const log = @import("log.zig");
pub const consts = @import("consts.zig");

pub var g_app: ?*App = null;

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const LayoutKey = struct { w: i32 = 0, h: i32 = 0, n: i32 = 0, cols: i32 = 0, gap: i32 = 0, margin: i32 = 0 };

pub const Layout = struct {
    valid: bool = false,
    key: LayoutKey = .{},
    cols: i32 = 1,
    rows: i32 = 1,
    rects: [consts.MAX_SLOTS]Rect = undefined,
};

pub const Cap = struct {
    source: ?*api.ext_image_capture_source_v1 = null,
    session: ?*api.ext_image_copy_capture_session_v1 = null,
    frame: ?*api.ext_image_copy_capture_frame_v1 = null,
    w: u32 = 0,
    h: u32 = 0,
    stride: u32 = 0,
    fmt: u32 = 0,
    req_w: u32 = 0,
    req_h: u32 = 0,
    have_size: bool = false,
    have_fmt: bool = false,
    ready: bool = false,
    transform: i32 = 0,
    has_data: bool = false,
    logged_geom: bool = false,
    fd: std.posix.fd_t = -1,
    data: ?[]u8 = null,
    buffer: ?*api.wl_buffer = null,
    surface: ?*api.cairo_surface_t = null,
    backoff_ms: i64 = 0,
    next_try: i64 = 0,
    last_frame: i64 = 0,
    opened_ms: i64 = 0,
    watch_ms: i64 = 0,
    stall_count: i32 = 0,
};

pub const PBuf = struct {
    buffer: ?*api.wl_buffer = null,
    surface: ?*api.cairo_surface_t = null,
    busy: bool = false,
};

pub const Window = struct {
    used: bool = false,
    handle: ?*api.ext_foreign_toplevel_handle_v1 = null,
    id: []const u8 = "",
    title: []const u8 = "",
    app_id: []const u8 = "",
    workspace: []const u8 = "",
    win_w: i32 = 0,
    win_h: i32 = 0,
    active: bool = false,
    visible: bool = false,
    has_ipc: bool = false,
    slot: i32 = -1,
    candidate: bool = false,
    cap: Cap = .{},
};

pub const OutInfo = struct {
    wl: ?*api.wl_output = null,
    name: []const u8 = "",
    width: i32 = 0,
    height: i32 = 0,
    scale: i32 = 1,
    got_mode: bool = false,
};

pub const App = struct {
    allocator: std.mem.Allocator,
    cfg: cfg_mod.Config,
    display: ?*api.wl_display = null,
    compositor: ?*api.wl_compositor = null,
    shm: ?*api.wl_shm = null,
    wm_base: ?*api.xdg_wm_base = null,
    toplevel_list: ?*api.ext_foreign_toplevel_list_v1 = null,
    cap_manager: ?*api.ext_image_copy_capture_manager_v1 = null,
    toplevel_cap_manager: ?*api.ext_foreign_toplevel_image_capture_source_manager_v1 = null,
    seat: ?*api.wl_seat = null,
    pointer: ?*api.wl_pointer = null,
    keyboard: ?*api.wl_keyboard = null,
    shift_down: bool = false,
    cursor_theme: ?*api.wl_cursor_theme = null,
    cursor_surface: ?*api.wl_surface = null,
    outputs: std.ArrayList(*OutInfo),
    surface: ?*api.wl_surface = null,
    xdg_surface: ?*api.xdg_surface = null,
    toplevel: ?*api.xdg_toplevel = null,
    want_w: i32 = 0,
    want_h: i32 = 0,
    pool: ?*api.wl_shm_pool = null,
    buf: [2]PBuf = .{ .{}, .{} },
    buf_next: usize = 0,
    width: i32 = 0,
    height: i32 = 0,
    scale: i32 = 1,
    configured: bool = false,
    dirty: bool = false,
    busy_since: i64 = 0,
    win: [consts.MAX_SLOTS * 4]Window = undefined,
    n_win: i32 = 0,
    n_slot: i32 = 0,
    timer_fd: std.posix.fd_t = -1,
    target: ?*OutInfo = null,
    ipc_fd: std.posix.fd_t = -1,
    ipc_rx: [consts.IPC_RX_SIZE]u8 = undefined,
    ipc_len: usize = 0,
    ipc_next_try: i64 = 0,
    ptr_x: f64 = 0,
    ptr_y: f64 = 0,
    hover: i32 = -1,
    ipc_path: []const u8 = "",
    crop: f64 = 0,
    hint_done: bool = false,
    raw_shown: bool = false,
    start_ms: i64 = 0,
    next_snapshot: i64 = 0,
    serial: u32 = 0,
    run: bool = true,
    layout: Layout = .{},
};

pub fn nowMs() i64 {
    var ts: std.posix.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @as(i64, @divTrunc(ts.nsec, 1_000_000));
}

pub fn scheduleDraw(a: *App) void {
    a.dirty = true;
}

pub fn logMsg(a: ?*const App, comptime fmt: []const u8, args: anytype) void {
    if (a) |app| {
        if (!app.cfg.verbose) return;
    }
    log.always(fmt, args);
}

pub fn dupStr(alloc: std.mem.Allocator, s: []const u8) []const u8 {
    return alloc.dupe(u8, s) catch "";
}

pub fn setStr(alloc: std.mem.Allocator, dst: *[]const u8, s: []const u8) void {
    if (dst.len > 0) alloc.free(dst.*);
    dst.* = if (s.len > 0) dupStr(alloc, s) else "";
}

pub fn freeWinStrings(alloc: std.mem.Allocator, w: *Window) void {
    if (w.id.len > 0) alloc.free(w.id);
    if (w.title.len > 0) alloc.free(w.title);
    if (w.app_id.len > 0) alloc.free(w.app_id);
    if (w.workspace.len > 0) alloc.free(w.workspace);
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn isRotated(transform: i32) bool {
    return transform == api.WL_OUTPUT_TRANSFORM_90 or
        transform == api.WL_OUTPUT_TRANSFORM_270 or
        transform == api.WL_OUTPUT_TRANSFORM_FLIPPED_90 or
        transform == api.WL_OUTPUT_TRANSFORM_FLIPPED_270;
}

pub fn cropFactor(a: *const App) f64 {
    return 1.0 - (1.0 - (consts.RELEVANT_X1 - consts.RELEVANT_X0)) * a.crop;
}

pub fn effAspect(a: *const App) f64 {
    const f = cropFactor(a);
    for (a.win) |w| {
        if (w.used and w.slot >= 0) {
            var ar: f64 = 0;
            if (w.cap.w > 0 and w.cap.h > 0) {
                ar = @as(f64, @floatFromInt(w.cap.w)) / @as(f64, @floatFromInt(w.cap.h));
            } else if (w.win_w > 0 and w.win_h > 0) {
                ar = @as(f64, @floatFromInt(w.win_w)) / @as(f64, @floatFromInt(w.win_h));
            }
            if (ar > 0) {
                if (isRotated(w.cap.transform)) ar = 1.0 / ar;
                return ar * f;
            }
        }
    }
    return 16.0 / 9.0 * f;
}

pub fn pickCols(a: *const App, n: i32) i32 {
    const area_w = @as(f64, @floatFromInt(a.width)) - 2.0 * @as(f64, @floatFromInt(a.cfg.margin));
    const area_h = @as(f64, @floatFromInt(a.height)) - 2.0 * @as(f64, @floatFromInt(a.cfg.margin));
    const ar = effAspect(a);
    if (ar <= 0) return 1;
    const gap = @as(f64, @floatFromInt(a.cfg.gap));
    var best: i32 = 1;
    var best_left: f64 = 1e18;
    var cols: i32 = 1;
    while (cols <= n) : (cols += 1) {
        const rows = @divTrunc(n + cols - 1, cols);
        const slot_w = (area_w - @as(f64, @floatFromInt(cols - 1)) * gap) / @as(f64, @floatFromInt(cols));
        const slot_h = (area_h - @as(f64, @floatFromInt(rows - 1)) * gap) / @as(f64, @floatFromInt(rows));
        if (slot_w <= 1 or slot_h <= 1) continue;
        const cw = @min(slot_w, slot_h * ar);
        const ch = cw / ar;
        const grid_w = @as(f64, @floatFromInt(cols)) * cw + @as(f64, @floatFromInt(cols - 1)) * gap;
        const grid_h = @as(f64, @floatFromInt(rows)) * ch + @as(f64, @floatFromInt(rows - 1)) * gap;
        const left = area_w * area_h - grid_w * grid_h;
        if (left < best_left) {
            best_left = left;
            best = cols;
        }
    }
    return best;
}
