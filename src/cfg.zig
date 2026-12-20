const std = @import("std");
const log = @import("log.zig");
const out = @import("out.zig");
pub const consts = @import("consts.zig");

pub const Config = struct {
    output_name: []const u8 = "",
    app_id: []const u8 = "8500",
    launcher: bool = false,
    match: [consts.MAX_MATCH][]const u8 = undefined,
    n_match: usize = 1,
    cols: i32 = 0,
    fps: i32 = 12,
    gap: i32 = 4,
    margin: i32 = 12,
    width: i32 = 960,
    height: i32 = 540,
    skip_active: bool = false,
    verbose: bool = false,
    list_only: bool = false,
    click_focus: bool = true,
};

pub fn usage(prog: []const u8) void {
    out.print(
        \\usage: {s} [options]
        \\  --output NAME      monitor to size the window for (default: first)
        \\  --cols N           tiles per row (0 = auto)
        \\  --fps N            capture rate per window (default 12)
        \\  --gap N            pixels between tiles (default 4)
        \\  --margin N         pixels around the grid (default 12)
        \\  --match STR        title substring to preview (repeatable, default 'EVE - ')
        \\  --app-id STR       app_id substring to preview (default '8500')
        \\  --launcher         also show the EVE launcher (hidden by default)
        \\  --all              preview every window
        \\  --skip-active      skip capturing the window that is currently shown
        \\  --size WxH         initial window size (default 960x540)
        \\  --no-click-focus   do not focus a client when its tile is clicked
        \\                     (shift+scroll zooms all tiles toward the relevant region, up to 100%)
        \\  --list             print the compositor window list and exit
        \\  -v, --verbose      debug output
        \\
    , .{prog});
}

fn atoi(s: []const u8) i32 {
    return std.fmt.parseInt(i32, s, 10) catch 0;
}

fn parseSize(s: []const u8, cfg: *Config) bool {
    const x = std.mem.indexOfScalar(u8, s, 'x') orelse return false;
    const w = std.fmt.parseInt(i32, s[0..x], 10) catch return false;
    const h = std.fmt.parseInt(i32, s[x + 1 ..], 10) catch return false;
    if (w < 1 or h < 1) return false;
    cfg.width = w;
    cfg.height = h;
    return true;
}

/// Parses argv (including argv[0]); returns null on unknown/invalid arguments.
pub fn parse(alloc: std.mem.Allocator, args: std.process.Args) ?Config {
    var cfg = Config{};
    cfg.match[0] = alloc.dupe(u8, "EVE - ") catch return null;
    cfg.app_id = alloc.dupe(u8, cfg.app_id) catch return null;
    var argv_list = std.ArrayList([:0]const u8).empty;
    defer argv_list.deinit(alloc);
    var ait = std.process.Args.Iterator.init(args);
    while (ait.next()) |arg| {
        argv_list.append(alloc, arg) catch return null;
    }
    const argv = argv_list.items;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const s = std.mem.sliceTo(argv[i], 0);
        const v: ?[]const u8 = if (i + 1 < argv.len) std.mem.sliceTo(argv[i + 1], 0) else null;
        if (std.mem.eql(u8, s, "-h") or std.mem.eql(u8, s, "--help")) {
            usage(std.mem.sliceTo(argv[0], 0));
            std.process.exit(0);
        } else if (std.mem.eql(u8, s, "--")) {
            continue;
        } else if (std.mem.eql(u8, s, "--output")) {
            if (v) |val| {
                cfg.output_name = alloc.dupe(u8, val) catch return null;
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--cols")) {
            if (v) |val| {
                cfg.cols = atoi(val);
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--fps")) {
            if (v) |val| {
                cfg.fps = atoi(val);
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--gap")) {
            if (v) |val| {
                cfg.gap = atoi(val);
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--margin")) {
            if (v) |val| {
                cfg.margin = atoi(val);
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--match")) {
            if (v) |val| {
                if (cfg.n_match < consts.MAX_MATCH) {
                    cfg.match[cfg.n_match] = alloc.dupe(u8, val) catch return null;
                    cfg.n_match += 1;
                }
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--app-id")) {
            if (v) |val| {
                alloc.free(cfg.app_id);
                cfg.app_id = alloc.dupe(u8, val) catch return null;
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--launcher")) {
            cfg.launcher = true;
        } else if (std.mem.eql(u8, s, "--all")) {
            for (cfg.match[0..cfg.n_match]) |m| alloc.free(m);
            cfg.n_match = 0;
            alloc.free(cfg.app_id);
            cfg.app_id = "";
            cfg.launcher = true;
        } else if (std.mem.eql(u8, s, "--skip-active")) {
            cfg.skip_active = true;
        } else if (std.mem.eql(u8, s, "--no-click-focus")) {
            cfg.click_focus = false;
        } else if (std.mem.eql(u8, s, "--size")) {
            if (v) |val| {
                if (!parseSize(val, &cfg)) {
                    log.always("--size erwartet WxH, zum Beispiel --size 1280x720", .{});
                    return null;
                }
                i += 1;
            } else return null;
        } else if (std.mem.eql(u8, s, "--list")) {
            cfg.list_only = true;
        } else if (std.mem.eql(u8, s, "-v") or std.mem.eql(u8, s, "--verbose")) {
            cfg.verbose = true;
        } else {
            log.always("unknown argument: {s}", .{s});
            return null;
        }
    }
    cfg.fps = std.math.clamp(cfg.fps, 1, 60);
    return cfg;
}

pub fn deinit(alloc: std.mem.Allocator, cfg: *Config) void {
    if (cfg.output_name.len > 0) alloc.free(cfg.output_name);
    if (cfg.app_id.len > 0) alloc.free(cfg.app_id);
    for (cfg.match[0..cfg.n_match]) |m| if (m.len > 0) alloc.free(m);
}
