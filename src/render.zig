const std = @import("std");
const api = @import("api");
pub const app = @import("app.zig");
const log = @import("log.zig");
const shm = @import("shm.zig");
const layout = @import("layout.zig");
const capture = @import("capture.zig");
const consts = @import("consts.zig");

const App = app.App;
const Window = app.Window;

fn bufRelease(d: ?*anyopaque, b: ?*api.wl_buffer) callconv(.c) void {
    _ = b;
    const pb: *app.PBuf = @ptrCast(@alignCast(d.?));
    pb.busy = false;
}

pub const buffer_listener = api.wl_buffer_listener{
    .release = bufRelease,
};

const RectF = struct { x: f64, y: f64, w: f64, h: f64 };

fn paintCapture(a: *App, cr: ?*api.cairo_t, w: *Window, dx: f64, dy: f64, dw: f64, dh: f64) ?RectF {
    const c = &w.cap;
    const surface = c.surface orelse return null;
    if (c.w == 0 or c.h == 0) return null;
    const rot = app.isRotated(c.transform);
    const sw: f64 = @floatFromInt(c.w);
    const sh: f64 = @floatFromInt(c.h);
    const f = 1.0 - (1.0 - (consts.RELEVANT_X1 - consts.RELEVANT_X0)) * a.crop;
    var x0: f64 = 0;
    var y0: f64 = 0;
    if (rot) {
        y0 = sh * consts.RELEVANT_X0 * a.crop;
    } else {
        x0 = sw * consts.RELEVANT_X0 * a.crop;
    }
    const vsw: f64 = if (rot) sh else sw;
    const vsh: f64 = if (rot) sw else sh;
    const s = @min(dw / (vsw * f), dh / vsh);
    const iw = vsw * f * s;
    const ih = vsh * s;
    const ox = dx + (dw - iw) / 2.0;
    const oy = dy + (dh - ih) / 2.0;
    if (!c.logged_geom) {
        c.logged_geom = true;
        log.always("kachel {d}x{d} -> bild {d}x{d} in ({d},{d}), quellpixel {d}x{d}, transform {d}", .{
            @as(i32, @intFromFloat(dw)), @as(i32, @intFromFloat(dh)),
            @as(i32, @intFromFloat(iw)), @as(i32, @intFromFloat(ih)),
            @as(i32, @intFromFloat(ox)), @as(i32, @intFromFloat(oy)),
            c.w,                         c.h,
            c.transform,
        });
    }
    // Matrix insurface-pixel -> zielkoordinaten.
    var m: api.cairo_matrix_t = undefined;
    if (c.transform == api.WL_OUTPUT_TRANSFORM_FLIPPED) {
        api.cairo_matrix_init(&m, -s, 0, 0, s, iw, 0);
    } else if (c.transform == api.WL_OUTPUT_TRANSFORM_180) {
        api.cairo_matrix_init(&m, -s, 0, 0, -s, iw, ih);
    } else if (c.transform == api.WL_OUTPUT_TRANSFORM_FLIPPED_180) {
        api.cairo_matrix_init(&m, s, 0, 0, -s, 0, ih);
    } else if (c.transform == api.WL_OUTPUT_TRANSFORM_90) {
        api.cairo_matrix_init(&m, 0, s, -s, 0, iw, 0);
    } else if (c.transform == api.WL_OUTPUT_TRANSFORM_FLIPPED_90) {
        api.cairo_matrix_init(&m, 0, -s, -s, 0, iw, ih);
    } else if (c.transform == api.WL_OUTPUT_TRANSFORM_270) {
        api.cairo_matrix_init(&m, 0, -s, s, 0, 0, ih);
    } else if (c.transform == api.WL_OUTPUT_TRANSFORM_FLIPPED_270) {
        api.cairo_matrix_init(&m, 0, s, s, 0, 0, 0);
    } else {
        api.cairo_matrix_init(&m, s, 0, 0, s, 0, 0);
    }
    api.cairo_save(cr);
    api.cairo_rectangle(cr, ox, oy, iw, ih);
    api.cairo_clip(cr);
    api.cairo_translate(cr, ox, oy);
    api.cairo_transform(cr, &m);
    api.cairo_translate(cr, -x0, -y0);
    api.cairo_set_source_surface(cr, surface, 0, 0);
    if (api.cairo_get_source(cr)) |pat| {
        api.cairo_pattern_set_extend(pat, api.CAIRO_EXTEND_NONE);
        api.cairo_pattern_set_filter(pat, api.CAIRO_FILTER_BILINEAR);
    }
    api.cairo_set_operator(cr, api.CAIRO_OPERATOR_SOURCE);
    api.cairo_paint(cr);
    api.cairo_restore(cr);
    return .{ .x = ox, .y = oy, .w = iw, .h = ih };
}

fn labelWorkspace(buf: []u8, ws: []const u8) []const u8 {
    if (ws.len >= 3 and std.ascii.eqlIgnoreCase(ws[0..3], "ws-")) {
        return std.fmt.bufPrint(buf, "#{s}", .{ws[3..]}) catch ws;
    }
    return std.fmt.bufPrint(buf, "{s}", .{ws}) catch ws;
}

fn labelTitle(buf: []u8, title: []const u8) []const u8 {
    var p = title;
    if (p.len >= 6 and std.ascii.eqlIgnoreCase(p[0..6], "EVE - ")) p = p[6..];
    while (p.len > 0 and p[0] == ' ') p = p[1..];
    return std.fmt.bufPrint(buf, "{s}", .{p}) catch p;
}

pub fn draw(a: *App) void {
    if (!a.configured or a.toplevel == null) return;
    var idx: i32 = -1;
    for (0..2) |i| {
        const next = (a.buf_next + i) % 2;
        if (!a.buf[next].busy) {
            idx = @intCast(next);
            break;
        }
    }
    if (idx < 0) {
        // Der Compositor hält unsere Puffer; nach einer Sekunde freigeben zurücksetzen.
        const now = app.nowMs();
        if (a.busy_since == 0) {
            a.busy_since = now;
        } else if (now - a.busy_since > 1000) {
            log.always("panel-puffer seit {d} ms nicht freigegeben — freigabe zurückgesetzt", .{now - a.busy_since});
            a.buf[0].busy = false;
            a.buf[1].busy = false;
            a.busy_since = 0;
        }
        return;
    }
    a.busy_since = 0;
    a.dirty = false;
    const pb = &a.buf[@intCast(idx)];
    const surface = pb.surface orelse return;
    const cr = api.cairo_create(surface) orelse return;
    api.cairo_set_operator(cr, api.CAIRO_OPERATOR_SOURCE);
    api.cairo_set_source_rgb(cr, 0.07, 0.075, 0.09);
    api.cairo_paint(cr);
    api.cairo_set_operator(cr, api.CAIRO_OPERATOR_OVER);

    if (a.n_slot == 0) {
        api.cairo_select_font_face(cr, "sans", api.CAIRO_FONT_SLANT_NORMAL, api.CAIRO_FONT_WEIGHT_NORMAL);
        api.cairo_set_font_size(cr, 18);
        api.cairo_set_source_rgb(cr, 0.75, 0.78, 0.82);
        const mx: f64 = @floatFromInt(a.cfg.margin);
        api.cairo_move_to(cr, mx + 10, mx + 28);
        api.cairo_show_text(cr, "Keine Fenster passen zum Filter.");
        api.cairo_move_to(cr, mx + 10, mx + 54);
        api.cairo_show_text(cr, "Terminal: just list   |   just run -- --all");
    }

    layout.layoutSlots(a);

    var i: i32 = 0;
    while (i < a.n_slot) : (i += 1) {
        var w: ?*Window = null;
        var k: usize = 0;
        while (k < @as(usize, @intCast(a.n_win))) : (k += 1) {
            if (a.win[k].used and a.win[k].slot == i) {
                w = &a.win[k];
                break;
            }
        }
        const win = w orelse continue;
        const rect = layout.tileRect(a, i) orelse continue;
        const rx: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.x)));
        const ry: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.y)));
        const rw: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.w)));
        const rh: f64 = @floatFromInt(@as(i32, @intFromFloat(rect.h)));
        var content = RectF{ .x = rx, .y = ry, .w = rw, .h = rh };
        if (win.cap.has_data) {
            if (paintCapture(a, cr, win, rx, ry, rw, rh)) |ir| content = ir;
        } else {
            api.cairo_set_source_rgb(cr, 0.11, 0.12, 0.15);
            api.cairo_rectangle(cr, content.x, content.y, content.w, content.h);
            api.cairo_fill(cr);
            api.cairo_set_source_rgb(cr, 0.5, 0.52, 0.56);
            api.cairo_select_font_face(cr, "sans", api.CAIRO_FONT_SLANT_NORMAL, api.CAIRO_FONT_WEIGHT_NORMAL);
            api.cairo_set_font_size(cr, 14);
            const msg = if (win.cap.next_try > app.nowMs())
                "Capture neu versuchen …"
            else if (win.has_ipc)
                "warte auf ein Bild vom Compositor"
            else
                "warte auf umbriel-IPC";
            var ex: api.cairo_text_extents_t = undefined;
            api.cairo_text_extents(cr, msg, &ex);
            api.cairo_move_to(cr, content.x + (content.w - ex.width) / 2 - ex.x_bearing, content.y + (content.h - ex.height) / 2 - ex.y_bearing);
            api.cairo_show_text(cr, msg);
        }

        const active = win.active;
        const lw: f64 = if (active) 4.0 else 2.0;
        if (active) {
            api.cairo_set_source_rgb(cr, 0.2, 0.88, 1.0);
        } else if (a.hover == i) {
            api.cairo_set_source_rgb(cr, 0.85, 0.85, 0.9);
        } else {
            api.cairo_set_source_rgb(cr, 0.32, 0.34, 0.38);
        }
        api.cairo_set_line_width(cr, lw);
        api.cairo_rectangle(cr, content.x + lw / 2, content.y + lw / 2, content.w - lw, content.h - lw);
        api.cairo_stroke(cr);

        var label_buf: [513]u8 = undefined;
        var extra_buf: [64]u8 = undefined;
        var ws_buf: [64]u8 = undefined;
        var title_buf: [256]u8 = undefined;
        var extra: []const u8 = "";
        if (win.cap.has_data and win.cap.last_frame != 0 and app.nowMs() - win.cap.last_frame > 2500) {
            extra = std.fmt.bufPrint(&extra_buf, "  [kein neues Bild]", .{}) catch "";
        }
        const ws = labelWorkspace(&ws_buf, win.workspace);
        const title = labelTitle(&title_buf, win.title);
        const label = if (ws.len > 0)
            std.fmt.bufPrint(label_buf[0..512], "{s}  {s}{s}", .{ ws, title, extra }) catch ""
        else
            std.fmt.bufPrint(label_buf[0..512], "{s}{s}", .{ title, extra }) catch "";
        label_buf[label.len] = 0;

        api.cairo_select_font_face(cr, "sans", api.CAIRO_FONT_SLANT_NORMAL, api.CAIRO_FONT_WEIGHT_NORMAL);
        api.cairo_set_font_size(cr, 15);
        var ext: api.cairo_text_extents_t = undefined;
        api.cairo_text_extents(cr, &label_buf, &ext);
        const box_x = content.x + 6;
        const box_y = content.y + 6;
        const box_w = ext.width + 16;
        const box_h = ext.height + 8;
        api.cairo_rectangle(cr, box_x, box_y, box_w, box_h);
        api.cairo_set_source_rgba(cr, 0, 0, 0, 0.55);
        api.cairo_fill(cr);
        if (active) {
            api.cairo_set_source_rgb(cr, 0.2, 0.88, 1.0);
        } else {
            api.cairo_set_source_rgb(cr, 0.88, 0.9, 0.92);
        }
        api.cairo_move_to(cr, box_x + 8, box_y + 4 - ext.y_bearing);
        api.cairo_show_text(cr, &label_buf);
    }

    api.cairo_surface_flush(surface);
    api.wl_surface_attach(a.surface.?, pb.buffer.?, 0, 0);
    api.wl_surface_damage(a.surface.?, 0, 0, a.width, a.height);
    api.wl_surface_commit(a.surface.?);
    pb.busy = true;
    a.buf_next = (@as(usize, @intCast(idx)) + 1) % 2;
}

pub fn panelResize(a: *App, width: i32, height: i32) void {
    if (a.width == width and a.height == height and a.configured) return;
    for (0..2) |i| {
        if (a.buf[i].surface) |s| {
            api.cairo_surface_destroy(s);
            a.buf[i].surface = null;
        }
        if (a.buf[i].buffer) |b| {
            api.wl_buffer_destroy(b);
            a.buf[i].buffer = null;
        }
        a.buf[i].busy = false;
    }
    if (a.pool) |p| {
        api.wl_shm_pool_destroy(p);
        a.pool = null;
    }
    a.width = width;
    a.height = height;
    if (a.width <= 0 or a.height <= 0) return;
    const stride = a.width * 4;
    const size: i32 = stride * a.height * 2;
    const mapped = shm.alloc(@intCast(size)) catch {
        log.always("panel shm failed", .{});
        return;
    };
    const pool = api.wl_shm_create_pool(a.shm.?, mapped.fd, size) orelse {
        _ = std.os.linux.close(mapped.fd);
        return;
    };
    _ = std.os.linux.close(mapped.fd);
    a.pool = pool;
    for (0..2) |i| {
        const pb = &a.buf[i];
        pb.buffer = api.wl_shm_pool_create_buffer(
            pool,
            @intCast(@as(i64, @intCast(i)) * @as(i64, stride) * @as(i64, a.height)),
            a.width,
            a.height,
            stride,
            api.WL_SHM_FORMAT_XRGB8888,
        ) orelse continue;
        _ = api.wl_buffer_add_listener(pb.buffer.?, &buffer_listener, pb);
        const off = @as(usize, @intCast(i)) * @as(usize, @intCast(stride)) * @as(usize, @intCast(a.height));
        pb.surface = api.cairo_image_surface_create_for_data(
            mapped.data[off..].ptr,
            api.CAIRO_FORMAT_RGB24,
            a.width,
            a.height,
            stride,
        );
    }
    a.configured = true;
    a.dirty = true;
    log.always("Fenster {d}x{d}", .{ a.width, a.height });
}
