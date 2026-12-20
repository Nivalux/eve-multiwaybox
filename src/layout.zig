const std = @import("std");
const zclay = @import("zclay");
pub const app = @import("app.zig");
pub const consts = @import("consts.zig");

pub const TileRect = app.Rect;

fn errorHandler(data: zclay.ErrorData) callconv(.c) void {
    const msg = data.error_text.chars[0..@intCast(data.error_text.length)];
    app.logMsg(null, "clay layout error: {s}", .{msg});
}

var clay_mem: []u8 = &.{};

pub fn init(alloc: std.mem.Allocator) !void {
    clay_mem = try alloc.alloc(u8, zclay.minMemorySize());
    _ = zclay.initialize(zclay.Arena.init(clay_mem), .{ .w = 0, .h = 0 }, .{ .error_handler_function = errorHandler }) orelse return error.OutOfMemory;
}

pub fn deinit(alloc: std.mem.Allocator) void {
    if (clay_mem.len > 0) alloc.free(clay_mem);
    clay_mem = &.{};
}

/// Grid-Layout über clay: Zeilen gleicher Kacheln im Margin-Bereich.
/// Entspricht tile_rect() in main.c — Kacheln haben feste Größe, die letzte
/// Zeile darf weniger Kacheln enthalten.
pub fn layoutSlots(a: *app.App) void {
    const cfg = a.cfg;
    const n = a.n_slot;
    const n_eff: i32 = if (n > 0) n else 1;

    var cols: i32 = if (cfg.cols > 0) cfg.cols else app.pickCols(a, n_eff);
    cols = std.math.clamp(cols, 1, n_eff);
    const rows: i32 = @divTrunc(n_eff + cols - 1, cols);

    const area_w = @as(f32, @floatFromInt(a.width)) - 2.0 * @as(f32, @floatFromInt(cfg.margin));
    const area_h = @as(f32, @floatFromInt(a.height)) - 2.0 * @as(f32, @floatFromInt(cfg.margin));
    const gap: f32 = @floatFromInt(cfg.gap);
    const ar: f32 = @floatCast(app.effAspect(a));
    const slot_w = (area_w - @as(f32, @floatFromInt(cols - 1)) * gap) / @as(f32, @floatFromInt(cols));
    const slot_h = (area_h - @as(f32, @floatFromInt(rows - 1)) * gap) / @as(f32, @floatFromInt(rows));
    const tw = @min(slot_w, slot_h * ar);
    const th = tw / ar;
    const grid_w = @as(f32, @floatFromInt(cols)) * tw + @as(f32, @floatFromInt(cols - 1)) * gap;
    const grid_h = @as(f32, @floatFromInt(rows)) * th + @as(f32, @floatFromInt(rows - 1)) * gap;
    const pad_x = cfg.margin + @as(i32, @intFromFloat(@max(@as(f32, 0), (area_w - grid_w) / 2)));
    const pad_y = cfg.margin + @as(i32, @intFromFloat(@max(@as(f32, 0), (area_h - grid_h) / 2)));

    a.layout.cols = cols;
    a.layout.rows = rows;
    a.layout.valid = false;
    if (a.width <= 0 or a.height <= 0 or n <= 0 or tw <= 0 or th <= 0 or ar <= 0) return;

    zclay.setLayoutDimensions(.{
        .w = @floatFromInt(a.width),
        .h = @floatFromInt(a.height),
    });
    zclay.beginLayout();

    zclay.UI()(.{
        .id = zclay.ElementId.ID("wall"),
        .layout = .{
            .sizing = .grow,
            .padding = .{
                .left = @intCast(@min(pad_x, 65000)),
                .right = @intCast(@min(pad_x, 65000)),
                .top = @intCast(@min(pad_y, 65000)),
                .bottom = @intCast(@min(pad_y, 65000)),
            },
            .direction = .top_to_bottom,
            .child_gap = @intCast(cfg.gap),
        },
    })({
        var r: i32 = 0;
        while (r < rows) : (r += 1) {
            zclay.UI()(.{
                .id = zclay.ElementId.IDI("row", @intCast(r)),
                .layout = .{
                    .direction = .left_to_right,
                    .child_gap = @intCast(cfg.gap),
                },
            })({
                var c: i32 = 0;
                while (c < cols) : (c += 1) {
                    const idx = r * cols + c;
                    if (idx >= n) break;
                    zclay.UI()(.{
                        .id = zclay.ElementId.IDI("tile", @intCast(idx)),
                        .layout = .{
                            .sizing = .{
                                .w = zclay.SizingAxis.fixed(tw),
                                .h = zclay.SizingAxis.fixed(th),
                            },
                        },
                    })({});
                }
            });
        }
    });

    _ = zclay.endLayout();

    var i: i32 = 0;
    while (i < n) : (i += 1) {
        const data = zclay.getElementData(zclay.ElementId.IDI("tile", @intCast(i)));
        if (!data.found) continue;
        a.layout.rects[@intCast(i)] = .{
            .x = data.bounding_box.x,
            .y = data.bounding_box.y,
            .w = data.bounding_box.width,
            .h = data.bounding_box.height,
        };
    }
    a.layout.valid = true;
}

/// Kachel-Rechteck für Slot-Index, oder null wenn das Layout noch nicht gilt.
pub fn tileRect(a: *const app.App, idx: i32) ?TileRect {
    if (idx < 0 or idx >= a.n_slot) return null;
    if (!a.layout.valid) return null;
    return a.layout.rects[@intCast(idx)];
}
