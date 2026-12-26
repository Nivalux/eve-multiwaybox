const std = @import("std");
const api = @import("api");
pub const app = @import("app.zig");
const log = @import("log.zig");
const capture = @import("capture.zig");
const consts = @import("consts.zig");

const App = app.App;
const Window = app.Window;

pub fn winById(a: *App, id: []const u8) ?*Window {
    if (id.len == 0) return null;
    var i: usize = 0;
    while (i < @as(usize, @intCast(a.n_win))) : (i += 1) {
        const w = &a.win[i];
        if (w.used and w.id.len > 0 and std.mem.eql(u8, w.id, id)) return w;
    }
    return null;
}

fn tlClosed(d: ?*anyopaque, h: ?*api.ext_foreign_toplevel_handle_v1) callconv(.c) void {
    const w: *Window = @ptrCast(@alignCast(d.?));
    const a = app.g_app.?;
    app.logMsg(a, "window closed: {s}", .{w.title});
    capture.capClose(w);
    api.ext_foreign_toplevel_handle_v1_destroy(h.?);
    app.freeWinStrings(a.allocator, w);
    w.* = .{};
    w.slot = -1;
    w.cap.fd = -1;
    assignSlots(a);
    app.scheduleDraw(a);
}

fn tlDone(d: ?*anyopaque, h: ?*api.ext_foreign_toplevel_handle_v1) callconv(.c) void {
    _ = h;
    const w: *Window = @ptrCast(@alignCast(d.?));
    const a = app.g_app.?;
    const cand = isCandidate(a, w);
    if (cand != w.candidate) {
        log.always("{s:<9} Titel='{s}' app_id='{s}' id={s}", .{
            if (cand) "VORSCHAU" else "ignorieren", w.title, w.app_id, w.id,
        });
    }
    assignSlots(a);
    app.scheduleDraw(a);
}

fn tlTitle(d: ?*anyopaque, h: ?*api.ext_foreign_toplevel_handle_v1, title: [*c]const u8) callconv(.c) void {
    _ = h;
    const w: *Window = @ptrCast(@alignCast(d.?));
    app.setStr(app.g_app.?.allocator, &w.title, std.mem.sliceTo(title, 0));
}

fn tlAppId(d: ?*anyopaque, h: ?*api.ext_foreign_toplevel_handle_v1, app_id: [*c]const u8) callconv(.c) void {
    _ = h;
    const w: *Window = @ptrCast(@alignCast(d.?));
    app.setStr(app.g_app.?.allocator, &w.app_id, std.mem.sliceTo(app_id, 0));
}

fn tlIdentifier(d: ?*anyopaque, h: ?*api.ext_foreign_toplevel_handle_v1, identifier: [*c]const u8) callconv(.c) void {
    _ = h;
    const w: *Window = @ptrCast(@alignCast(d.?));
    app.setStr(app.g_app.?.allocator, &w.id, std.mem.sliceTo(identifier, 0));
}

pub const handle_listener = api.ext_foreign_toplevel_handle_v1_listener{
    .closed = tlClosed,
    .done = tlDone,
    .title = tlTitle,
    .app_id = tlAppId,
    .identifier = tlIdentifier,
};

fn tlToplevel(d: ?*anyopaque, l: ?*api.ext_foreign_toplevel_list_v1, h: ?*api.ext_foreign_toplevel_handle_v1) callconv(.c) void {
    _ = l;
    const a: *App = @ptrCast(@alignCast(d.?));
    var i: usize = 0;
    while (i < a.win.len) : (i += 1) {
        if (!a.win[i].used) {
            const w = &a.win[i];
            w.* = .{};
            w.used = true;
            w.handle = h;
            w.slot = -1;
            w.cap.fd = -1;
            if (@as(i32, @intCast(i)) >= a.n_win) a.n_win = @intCast(i + 1);
            _ = api.ext_foreign_toplevel_handle_v1_add_listener(h.?, &handle_listener, w);
            return;
        }
    }
    api.ext_foreign_toplevel_handle_v1_destroy(h.?);
}

fn tlFinished(d: ?*anyopaque, l: ?*api.ext_foreign_toplevel_list_v1) callconv(.c) void {
    _ = d;
    _ = l;
}

pub const list_listener = api.ext_foreign_toplevel_list_v1_listener{
    .toplevel = tlToplevel,
    .finished = tlFinished,
};

pub fn isCandidate(a: *const App, w: *const Window) bool {
    if (a.cfg.app_id.len > 0) {
        if (!(w.app_id.len > 0 and app.containsIgnoreCase(w.app_id, a.cfg.app_id))) return false;
    }
    if (!a.cfg.launcher and w.title.len > 0 and app.containsIgnoreCase(w.title, "launcher")) return false;
    if (a.cfg.n_match > 0) {
        for (a.cfg.match[0..a.cfg.n_match]) |m| {
            if (w.title.len > 0 and app.containsIgnoreCase(w.title, m)) return true;
        }
        return false;
    }
    return true;
}

fn winOrder(_: void, l: *Window, r: *Window) bool {
    const wo = std.mem.order(u8, l.workspace, r.workspace);
    if (wo != .eq) return wo == .lt;
    return std.mem.order(u8, l.title, r.title) == .lt;
}

pub fn assignSlots(a: *App) void {
    var order: [consts.MAX_SLOTS * 4]*Window = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < @as(usize, @intCast(a.n_win))) : (i += 1) {
        const w = &a.win[i];
        if (!w.used) continue;
        w.candidate = isCandidate(a, w);
        if (w.candidate and n < order.len) {
            order[n] = w;
            n += 1;
        }
    }
    std.mem.sort(*Window, order[0..n], {}, winOrder);
    var slots: i32 = 0;
    for (order[0..n]) |w| {
        w.slot = if (slots < consts.MAX_SLOTS) slots else -1;
        if (w.slot >= 0) {
            slots += 1;
        } else {
            capture.capClose(w);
        }
    }
    i = 0;
    while (i < @as(usize, @intCast(a.n_win))) : (i += 1) {
        const w = &a.win[i];
        if (!w.used or w.candidate) continue;
        w.slot = -1;
        capture.capClose(w);
    }
    const new_n = @min(slots, @as(i32, @intCast(consts.MAX_SLOTS)));
    if (new_n != a.n_slot) {
        const cols = if (a.cfg.cols > 0) a.cfg.cols else app.pickCols(a, if (new_n > 0) new_n else 1);
        const rows = @divTrunc(new_n + @max(cols, 1) - 1, @max(cols, 1));
        app.logMsg(a, "layout: {d} Client(s) -> {d}x{d}", .{ new_n, cols, rows });
    }
    a.n_slot = new_n;
}
