const std = @import("std");
const api = @import("api");
pub const app = @import("app.zig");
const log = @import("log.zig");
const shm = @import("shm.zig");
const consts = @import("consts.zig");

const App = app.App;
const Window = app.Window;

fn cairoFmtFor(shm_fmt: u32) i32 {
    return if (shm_fmt == @as(u32, api.WL_SHM_FORMAT_ARGB8888))
        api.CAIRO_FORMAT_ARGB32
    else
        api.CAIRO_FORMAT_RGB24;
}

pub fn capDropBuffer(w: *Window) void {
    const c = &w.cap;
    if (c.surface) |s| {
        api.cairo_surface_destroy(s);
        c.surface = null;
    }
    if (c.buffer) |b| {
        api.wl_buffer_destroy(b);
        c.buffer = null;
    }
    if (c.data) |d| {
        const len = @as(usize, c.stride) * @as(usize, c.h);
        std.posix.munmap(@alignCast(d[0..len]));
        c.data = null;
    }
    if (c.fd >= 0) {
        _ = std.os.linux.close(c.fd);
        c.fd = -1;
    }
    c.has_data = false;
    c.ready = false;
}

pub fn capClose(w: *Window) void {
    const c = &w.cap;
    if (c.frame) |f| {
        api.ext_image_copy_capture_frame_v1_destroy(f);
        c.frame = null;
    }
    if (c.session) |s| {
        api.ext_image_copy_capture_session_v1_destroy(s);
        c.session = null;
    }
    if (c.source) |s| {
        api.ext_image_capture_source_v1_destroy(s);
        c.source = null;
    }
    capDropBuffer(w);
    c.ready = false;
    c.have_size = false;
    c.have_fmt = false;
    c.w = 0;
    c.h = 0;
    c.stride = 0;
}

pub fn capOpen(a: *App, w: *Window) void {
    const c = &w.cap;
    if (c.session != null or w.handle == null or a.cap_manager == null or a.toplevel_cap_manager == null) return;
    c.source = api.ext_foreign_toplevel_image_capture_source_manager_v1_create_source(
        a.toplevel_cap_manager.?,
        w.handle.?,
    ) orelse return;
    c.opened_ms = app.nowMs();
    c.session = api.ext_image_copy_capture_manager_v1_create_session(a.cap_manager.?, c.source.?, 0) orelse blk: {
        api.ext_image_capture_source_v1_destroy(c.source.?);
        c.source = null;
        break :blk null;
    };
}

pub fn capMakeBuffer(a: *App, w: *Window) void {
    const c = &w.cap;
    if (!c.have_size or !c.have_fmt) return;
    if (c.req_w == c.w and c.req_h == c.h and c.data != null) {
        c.ready = c.buffer != null and c.surface != null;
        return;
    }
    capDropBuffer(w);
    c.logged_geom = false;
    c.w = c.req_w;
    c.h = c.req_h;
    c.stride = c.w * 4;
    const size: usize = @as(usize, c.stride) * @as(usize, c.h);
    c.fd = -1;
    const mapped = shm.alloc(size) catch {
        app.logMsg(a, "shm alloc failed for {d}x{d}", .{ c.w, c.h });
        return;
    };
    c.data = mapped.data;
    c.fd = mapped.fd;
    const pool = api.wl_shm_create_pool(a.shm.?, c.fd, @intCast(size)) orelse return;
    c.buffer = api.wl_shm_pool_create_buffer(pool, 0, @intCast(c.w), @intCast(c.h), @intCast(c.stride), c.fmt);
    api.wl_shm_pool_destroy(pool);
    c.surface = api.cairo_image_surface_create_for_data(
        c.data.?.ptr,
        cairoFmtFor(c.fmt),
        @intCast(c.w),
        @intCast(c.h),
        @intCast(c.stride),
    );
    c.ready = c.buffer != null and c.surface != null;
    log.always("Bildpuffer {d}x{d} für '{s}'", .{ c.w, c.h, w.title });
}

fn sessBufferSize(
    d: ?*anyopaque,
    s: ?*api.ext_image_copy_capture_session_v1,
    width: u32,
    height: u32,
) callconv(.c) void {
    _ = s;
    const w: *Window = @ptrCast(@alignCast(d.?));
    // Auch bei gleicher Größe melden: ein Session-Neuaufbau setzt have_size zurück.
    w.cap.have_size = true;
    if (w.cap.req_w == width and w.cap.req_h == height) return;
    w.cap.req_w = width;
    w.cap.req_h = height;
    if (w.cap.w != 0 and (w.cap.w != width or w.cap.h != height)) {
        capDropBuffer(w);
    }
}

fn sessShmFormat(d: ?*anyopaque, s: ?*api.ext_image_copy_capture_session_v1, format: u32) callconv(.c) void {
    _ = s;
    const w: *Window = @ptrCast(@alignCast(d.?));
    if (w.cap.have_fmt) return;
    if (format != @as(u32, api.WL_SHM_FORMAT_ARGB8888) and
        format != @as(u32, api.WL_SHM_FORMAT_XRGB8888)) return;
    w.cap.fmt = format;
    w.cap.have_fmt = true;
}

fn sessDmabufDevice(d: ?*anyopaque, s: ?*api.ext_image_copy_capture_session_v1, dev: ?*api.wl_array) callconv(.c) void {
    _ = d;
    _ = s;
    _ = dev;
}

fn sessDmabufFormat(
    d: ?*anyopaque,
    s: ?*api.ext_image_copy_capture_session_v1,
    f: u32,
    m: ?*api.wl_array,
) callconv(.c) void {
    _ = d;
    _ = s;
    _ = f;
    _ = m;
}

fn sessDone(d: ?*anyopaque, s: ?*api.ext_image_copy_capture_session_v1) callconv(.c) void {
    _ = s;
    const w: *Window = @ptrCast(@alignCast(d.?));
    capMakeBuffer(app.g_app.?, w);
}

fn sessStopped(d: ?*anyopaque, s: ?*api.ext_image_copy_capture_session_v1) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(d.?));
    const a = app.g_app.?;
    app.logMsg(a, "capture session stopped for {s}", .{w.title});
    api.ext_image_copy_capture_session_v1_destroy(s.?);
    w.cap.session = null;
    if (w.cap.source) |src| {
        api.ext_image_capture_source_v1_destroy(src);
        w.cap.source = null;
    }
    capDropBuffer(w);
    w.cap.ready = false;
    w.cap.have_size = false;
    w.cap.have_fmt = false;
    w.cap.backoff_ms = 400;
    w.cap.next_try = app.nowMs() + 400;
}

pub const session_listener = api.ext_image_copy_capture_session_v1_listener{
    .buffer_size = sessBufferSize,
    .shm_format = sessShmFormat,
    .dmabuf_device = sessDmabufDevice,
    .dmabuf_format = sessDmabufFormat,
    .done = sessDone,
    .stopped = sessStopped,
};

fn frameTransform(d: ?*anyopaque, f: ?*api.ext_image_copy_capture_frame_v1, transform: u32) callconv(.c) void {
    _ = f;
    const w: *Window = @ptrCast(@alignCast(d.?));
    w.cap.transform = @intCast(transform);
}

fn frameDamage(
    d: ?*anyopaque,
    f: ?*api.ext_image_copy_capture_frame_v1,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
) callconv(.c) void {
    _ = d;
    _ = f;
    _ = x;
    _ = y;
    _ = w;
    _ = h;
}

fn framePts(
    d: ?*anyopaque,
    f: ?*api.ext_image_copy_capture_frame_v1,
    a: u32,
    b: u32,
    c: u32,
) callconv(.c) void {
    _ = d;
    _ = f;
    _ = a;
    _ = b;
    _ = c;
}

fn frameReady(d: ?*anyopaque, f: ?*api.ext_image_copy_capture_frame_v1) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(d.?));
    api.ext_image_copy_capture_frame_v1_destroy(f.?);
    w.cap.frame = null;
    w.cap.has_data = true;
    w.cap.last_frame = app.nowMs();
    w.cap.watch_ms = w.cap.last_frame;
    w.cap.backoff_ms = 0;
    w.cap.stall_count = 0;
    if (w.cap.surface) |s| {
        api.cairo_surface_mark_dirty(s);
    }
    app.scheduleDraw(app.g_app.?);
}

fn capNextBackoff(prev: i64) i64 {
    const next = if (prev < 100) 100 else prev * 2;
    return @min(next, 1000);
}

fn frameFailed(d: ?*anyopaque, f: ?*api.ext_image_copy_capture_frame_v1, reason: u32) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(d.?));
    log.always(
        "capture frame abgelehnt ({d}) bei '{s}', neuer versuch in {d} ms",
        .{ reason, w.title, if (w.cap.backoff_ms < 100) 100 else w.cap.backoff_ms * 2 },
    );
    api.ext_image_copy_capture_frame_v1_destroy(f.?);
    w.cap.frame = null;
    w.cap.backoff_ms = capNextBackoff(w.cap.backoff_ms);
    w.cap.next_try = app.nowMs() + w.cap.backoff_ms;
}

pub const frame_listener = api.ext_image_copy_capture_frame_v1_listener{
    .transform = frameTransform,
    .damage = frameDamage,
    .presentation_time = framePts,
    .ready = frameReady,
    .failed = frameFailed,
};

fn capWanted(a: *const App, w: *const Window) bool {
    if (w.slot < 0) return false;
    if (a.cfg.skip_active and w.visible) return false;
    return true;
}

/// Hängende Frame-Anfrage verwerfen. Die Session selbst darf dabei nicht sterben.
fn capUnstick(w: *Window) void {
    const c = &w.cap;
    if (c.frame) |f| {
        api.ext_image_copy_capture_frame_v1_destroy(f);
        c.frame = null;
    }
    c.watch_ms = app.nowMs();
    c.next_try = c.watch_ms + 250;
}

pub fn capStep(a: *App, w: *Window) void {
    const c = &w.cap;
    if (!capWanted(a, w)) {
        if (c.session != null) capClose(w);
        return;
    }
    const now = app.nowMs();
    // Session ohne Bildpuffer: neu aufbauen, sonst bleibt die Kachel leer.
    if (c.session != null and !c.ready and now - c.opened_ms > 1500) {
        c.stall_count += 1;
        if (c.stall_count == 1 or @rem(c.stall_count, 5) == 0) {
            log.always("kein bildpuffer für '{s}' seit {d} ms — versuch {d}", .{
                w.title, now - c.opened_ms, c.stall_count,
            });
        }
        capClose(w);
        c.backoff_ms = 600;
        c.next_try = now + 600;
        c.watch_ms = now;
        return;
    }
    // Kein Frame seit zwei Sekunden: einzelne Anfrage verwerfen und neu anstellen.
    const stale_ref = if (c.last_frame != 0) c.last_frame else c.opened_ms;
    if (c.session != null and c.frame != null and stale_ref != 0 and now - c.watch_ms > 2000) {
        c.stall_count += 1;
        if (c.stall_count == 1 or @rem(c.stall_count, 20) == 0) {
            log.always("kein neues bild von '{s}' seit {d} ms — anfrage {d} verworfen", .{
                w.title, now - stale_ref, c.stall_count,
            });
        }
        capUnstick(w);
        return;
    }
    if (now < c.next_try) return;
    if (c.session == null) {
        capOpen(a, w);
        if (c.session) |s| {
            _ = api.ext_image_copy_capture_session_v1_add_listener(s, &session_listener, w);
        }
        return;
    }
    if (!c.ready or c.buffer == null or c.frame != null) return;
    c.frame = api.ext_image_copy_capture_session_v1_create_frame(c.session.?) orelse return;
    _ = api.ext_image_copy_capture_frame_v1_add_listener(c.frame.?, &frame_listener, w);
    api.ext_image_copy_capture_frame_v1_attach_buffer(c.frame.?, c.buffer.?);
    api.ext_image_copy_capture_frame_v1_damage_buffer(c.frame.?, 0, 0, @intCast(c.w), @intCast(c.h));
    api.ext_image_copy_capture_frame_v1_capture(c.frame.?);
}
