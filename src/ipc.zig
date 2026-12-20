const std = @import("std");
const api = @import("api");
pub const app = @import("app.zig");
const log = @import("log.zig");
const out = @import("out.zig");
const cfg = @import("cfg.zig");
const windows = @import("windows.zig");
const capture = @import("capture.zig");
const render = @import("render.zig");
const consts = @import("consts.zig");

const App = app.App;
const Window = app.Window;

pub fn ipcPath(alloc: std.mem.Allocator, environ: std.process.Environ) ?[]const u8 {
    if (environ.getPosix("UMBRIEL_SOCKET")) |p| {
        if (p.len > 0) return alloc.dupe(u8, p) catch null;
    }
    const rt = environ.getPosix("XDG_RUNTIME_DIR") orelse return null;
    const disp = environ.getPosix("WAYLAND_DISPLAY") orelse return null;
    return std.fmt.allocPrint(alloc, "{s}/umbriel-{s}.sock", .{ rt, disp }) catch null;
}

fn sockFlags(nonblock: bool) u32 {
    const SOCK = std.os.linux.SOCK;
    var flags: u32 = SOCK.STREAM | SOCK.CLOEXEC;
    if (nonblock) flags |= SOCK.NONBLOCK;
    return flags;
}

pub fn ipcOpen(path: []const u8, nonblock: bool, timeout_ms: i32) !std.posix.fd_t {
    const rc = std.os.linux.socket(std.os.linux.AF.UNIX, sockFlags(nonblock), 0);
    const err = std.os.linux.errno(rc);
    if (err != .SUCCESS) return error.IpcConnectFailed;
    const fd: std.posix.fd_t = @intCast(rc);
    errdefer _ = std.os.linux.close(fd);
    var addr: std.os.linux.sockaddr.un = .{ .path = undefined };
    @memset(&addr.path, 0);
    if (path.len >= addr.path.len) return error.NameTooLong;
    @memcpy(addr.path[0..path.len], path);
    if (std.os.linux.errno(std.os.linux.connect(fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.un))) != .SUCCESS) {
        return error.IpcConnectFailed;
    }
    if (timeout_ms > 0) {
        const tv = std.posix.timeval{
            .sec = @divTrunc(timeout_ms, 1000),
            .usec = @as(i64, @rem(timeout_ms, 1000)) * 1000,
        };
        const bytes = std.mem.asBytes(&tv);
        try std.posix.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.RCVTIMEO, bytes);
        try std.posix.setsockopt(fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.SNDTIMEO, bytes);
    }
    return fd;
}

fn ipcOneshot(a: *App, json_text: []const u8) void {
    if (a.ipc_path.len == 0) return;
    const fd = ipcOpen(a.ipc_path, false, 500) catch |err| {
        app.logMsg(a, "ipc oneshot: {s}", .{@errorName(err)});
        return;
    };
    if (std.os.linux.errno(std.os.linux.write(fd, json_text.ptr, json_text.len)) != .SUCCESS) {
        app.logMsg(a, "ipc oneshot: write fehlgeschlagen", .{});
    }
    _ = std.os.linux.close(fd);
}

fn ipcSend(a: *App, text: []const u8) void {
    if (a.ipc_fd < 0) return;
    if (std.os.linux.errno(std.os.linux.write(a.ipc_fd, text.ptr, text.len)) != .SUCCESS) {
        app.logMsg(a, "ipc write failed", .{});
    }
}

pub fn ipcAsk(
    alloc: std.mem.Allocator,
    path: []const u8,
    cmd: []const u8,
    show_raw: bool,
) ?std.json.Parsed(std.json.Value) {
    const fd = ipcOpen(path, false, 2000) catch |err| {
        log.always("{s}: {s}", .{ path, @errorName(err) });
        return null;
    };
    defer _ = std.os.linux.close(fd);
    if (std.os.linux.errno(std.os.linux.write(fd, cmd.ptr, cmd.len)) != .SUCCESS) {
        log.always("schreiben nach {s} fehlgeschlagen", .{path});
        return null;
    }
    const raw = alloc.alloc(u8, consts.IPC_RX_SIZE) catch return null;
    defer alloc.free(raw);
    var len: usize = 0;
    while (len + 1 < raw.len) {
        const n = std.posix.read(fd, raw[len .. raw.len - 1]) catch 0;
        if (n == 0) break;
        len += n;
        if (std.mem.indexOfScalar(u8, raw[0..len], '\n')) |nl| {
            const line = raw[0..nl];
            if (show_raw) {
                if (line.len > 300) {
                    log.always("antwort: {s} …", .{line[0..300]});
                } else {
                    log.always("antwort: {s}", .{line});
                }
            }
            const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
            return parsed;
        }
    }
    return null;
}

fn numVal(v: ?std.json.Value) f64 {
    const vv = v orelse return 0;
    return switch (vv) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch 0,
        else => 0,
    };
}

fn isNumber(v: ?std.json.Value) bool {
    if (v) |vv| return switch (vv) {
        .integer, .float, .number_string => true,
        else => false,
    };
    return false;
}

fn isTrue(v: ?std.json.Value) bool {
    if (v) |vv| return vv == .bool and vv.bool;
    return false;
}

fn objGet(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(key);
}

fn jsonStr(o: std.json.Value, key: []const u8, buf: []u8) []const u8 {
    const v = objGet(o, key) orelse return "";
    switch (v) {
        .integer => |i| return std.fmt.bufPrint(buf, "{d}", .{i}) catch return "",
        .float => |f| return std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(f))}) catch return "",
        .string => |s| return std.fmt.bufPrint(buf, "{s}", .{s}) catch return "",
        else => return "",
    }
}

fn printUnexpected(root: std.json.Value, what: []const u8) void {
    const text = std.json.Stringify.valueAlloc(std.heap.page_allocator, root, .{}) catch "<unprintable>";
    log.always("{s}: unerwartete Antwort: {s}", .{ what, text });
}

fn printJsonArray(root: std.json.Value, what: []const u8) void {
    const ok = objGet(root, "ok") orelse {
        printUnexpected(root, what);
        return;
    };
    if (ok != .array) {
        printUnexpected(root, what);
        return;
    }
    if (std.mem.eql(u8, what, "outputs")) {
        out.print("Monitore (--output NAME):\n", .{});
        for (ok.array.items) |e| {
            var nb: [64]u8 = undefined;
            var wb: [32]u8 = undefined;
            var size_buf: [32]u8 = undefined;
            var size_str: []const u8 = "";
            if (objGet(e, "logical_size")) |size| {
                if (size == .object) {
                    const w = numVal(size.object.get("width"));
                    const h = numVal(size.object.get("height"));
                    size_str = std.fmt.bufPrint(&size_buf, "{d}x{d}", .{ w, h }) catch "";
                }
            }
            if (objGet(e, "active_workspace")) |ws| {
                if (ws == .object) {
                    _ = jsonStr(ws, "name", &wb);
                } else if (ws == .string) {
                    _ = std.fmt.bufPrint(&wb, "{s}", .{ws.string}) catch {};
                }
            }
            out.print("  {s:<14} {s:<11} aktiv_ws={s:<4} enabled={s}\n", .{
                jsonStr(e, "name", &nb),                            size_str, wb,
                if (isTrue(objGet(e, "enabled"))) "ja" else "nein",
            });
        }
        return;
    }
    out.print(
        \\
        \\Fenster:
        \\
    , .{});
    out.print(
        "{s:<8} {s:<18} {s:<28} {s:<10} {s:<6} {s:<4} {s:<4}\n",
        .{ "id", "app_id", "title", "output", "ws", "vis", "act" },
    );
    for (ok.array.items) |e| {
        var idb: [64]u8 = undefined;
        var ab: [128]u8 = undefined;
        var tb: [256]u8 = undefined;
        var wb: [32]u8 = undefined;
        var ob: [64]u8 = undefined;
        out.print("{s:<8} {s:<18} {s:<28} {s:<10} {s:<6} {s:<4} {s:<4}\n", .{
            jsonStr(e, "id", &idb),
            jsonStr(e, "app_id", &ab),
            jsonStr(e, "title", &tb),
            jsonStr(e, "output", &ob),
            jsonStr(e, "workspace", &wb),
            if (isTrue(objGet(e, "visible"))) "ja" else "nein",
            if (isTrue(objGet(e, "active"))) "ja" else "nein",
        });
    }
}

pub fn listWindows(alloc: std.mem.Allocator, path: []const u8, n_match: usize) u8 {
    out.print("umbriel-IPC: {s}\n", .{path});
    if (ipcAsk(alloc, path, "{\"cmd\":\"outputs\"}\n", false)) |p| {
        printJsonArray(p.value, "outputs");
        p.deinit();
    } else {
        out.print("outputs: keine Antwort\n", .{});
    }
    if (ipcAsk(alloc, path, "{\"cmd\":\"windows\"}\n", true)) |p| {
        printJsonArray(p.value, "windows");
        p.deinit();
    } else {
        out.print("windows: keine Antwort\n", .{});
    }
    if (n_match > 0) {
        out.print(
            \\\n
            \\Vorschau (gleiche Regeln wie das Tool):
            \\
        , .{});
    }
    return 0;
}

fn ipcApplyEntry(a: *App, e: std.json.Value) bool {
    const id = objGet(e, "id") orelse return false;
    if (id != .string) return false;
    const w = windows.winById(a, id.string) orelse return false;
    if (objGet(e, "title")) |t| {
        if (t == .string and !std.mem.eql(u8, w.title, t.string)) {
            app.setStr(a.allocator, &w.title, t.string);
        }
    }
    if (objGet(e, "app_id")) |t| {
        if (t == .string and !std.mem.eql(u8, w.app_id, t.string)) {
            app.setStr(a.allocator, &w.app_id, t.string);
        }
    }
    if (objGet(e, "workspace")) |t| {
        if (t == .string and !std.mem.eql(u8, w.workspace, t.string)) {
            app.setStr(a.allocator, &w.workspace, t.string);
        }
    }
    w.active = isTrue(objGet(e, "active"));
    w.visible = isTrue(objGet(e, "visible"));
    const ww = objGet(e, "w");
    const hh = objGet(e, "h");
    if (isNumber(ww) and isNumber(hh)) {
        w.win_w = @intFromFloat(numVal(ww.?));
        w.win_h = @intFromFloat(numVal(hh.?));
    }
    w.has_ipc = true;
    return true;
}

fn ipcApplyRoot(a: *App, root: std.json.Value) void {
    var arr: ?std.json.Array = null;
    if (root == .object) {
        if (objGet(root, "event")) |ev| {
            if (ev == .string and std.mem.eql(u8, ev.string, "windows")) {
                if (objGet(root, "data")) |d| {
                    if (d == .array) arr = d.array;
                }
            }
        }
        if (arr == null) {
            if (objGet(root, "ok")) |ok| {
                if (ok == .array) arr = ok.array;
            }
        }
    }
    const items = if (arr) |*ar| ar.items else {
        if (objGet(root, "err")) |e| {
            if (e == .string) log.always("meldung von umbriel: {s}", .{e.string});
        }
        return;
    };
    var known: i32 = 0;
    var hits: i32 = 0;
    for (items) |e| {
        known += 1;
        if (ipcApplyEntry(a, e)) hits += 1;
    }
    app.logMsg(a, "ipc: {d} fenster ubernommen ({d} neu/gaendert)", .{ known, hits });
    windows.assignSlots(a);
    app.scheduleDraw(a);
}

fn ipcHandleLine(a: *App, line: []const u8) void {
    if (!a.raw_shown and line.len > 0) {
        a.raw_shown = true;
        const trunc = if (line.len > 240) line[0..240] else line;
        log.always("erste IPC-Nachricht: {s}", .{trunc});
    }
    const parsed = std.json.parseFromSlice(std.json.Value, a.allocator, line, .{}) catch return;
    defer parsed.deinit();
    ipcApplyRoot(a, parsed.value);
}

pub fn ipcSnapshot(a: *App) void {
    if (a.ipc_path.len == 0) return;
    const parsed = ipcAsk(a.allocator, a.ipc_path, "{\"cmd\":\"windows\"}\n", false) orelse {
        app.logMsg(a, "ipc: keine Antwort auf 'windows'", .{});
        return;
    };
    defer parsed.deinit();
    ipcApplyRoot(a, parsed.value);
}

pub fn ipcDrain(a: *App) void {
    while (true) {
        var space = consts.IPC_RX_SIZE - a.ipc_len - 1;
        if (space == 0) {
            a.ipc_len = 0;
            space = consts.IPC_RX_SIZE - 1;
        }
        const n = std.posix.read(a.ipc_fd, a.ipc_rx[a.ipc_len .. a.ipc_len + space]) catch |err| {
            if (err == error.WouldBlock) return;
            log.always("umbriel-IPC Verbindung verloren ({s}), neuer Versuch in 3 s", .{@errorName(err)});
            _ = std.os.linux.close(a.ipc_fd);
            a.ipc_fd = -1;
            a.ipc_next_try = app.nowMs() + 3000;
            a.ipc_len = 0;
            return;
        };
        if (n == 0) {
            log.always("umbriel-IPC vom Compositor geschlossen, neuer Versuch in 3 s", .{});
            _ = std.os.linux.close(a.ipc_fd);
            a.ipc_fd = -1;
            a.ipc_next_try = app.nowMs() + 3000;
            a.ipc_len = 0;
            return;
        }
        a.ipc_len += n;
        a.ipc_rx[a.ipc_len] = 0;
        while (std.mem.indexOfScalar(u8, a.ipc_rx[0..a.ipc_len], '\n')) |nl| {
            a.ipc_rx[nl] = 0;
            ipcHandleLine(a, a.ipc_rx[0..nl]);
            const used = nl + 1;
            std.mem.copyForwards(u8, a.ipc_rx[0 .. a.ipc_len - used], a.ipc_rx[used..a.ipc_len]);
            a.ipc_len -= used;
        }
    }
}

pub fn ipcConnect(a: *App) void {
    if (a.ipc_fd >= 0 or app.nowMs() < a.ipc_next_try) return;
    a.ipc_next_try = app.nowMs() + 3000;
    if (a.ipc_path.len == 0) return;
    const fd = ipcOpen(a.ipc_path, true, 0) catch |err| {
        log.always("umbriel-IPC nicht erreichbar ({s}): {s}", .{ a.ipc_path, @errorName(err) });
        return;
    };
    a.ipc_fd = fd;
    a.ipc_len = 0;
    log.always("umbriel-IPC verbunden: {s}", .{a.ipc_path});
    ipcSend(a, "{\"cmd\":\"subscribe\",\"events\":[\"windows\"]}\n");
}

pub fn ipcFocus(a: *App, w: *const Window) void {
    if (!a.cfg.click_focus or w.id.len == 0) return;
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "{{\"cmd\":\"action\",\"action\":\"window-focus\",\"window\":\"{s}\"}}\n",
        .{w.id},
    ) catch return;
    ipcOneshot(a, msg);
}
