const std = @import("std");

const Protocol = struct {
    xml: []const u8,
    header: []const u8,
    source: []const u8,
};

const protocols = [_]Protocol{
    .{
        .xml = "staging/ext-image-capture-source/ext-image-capture-source-v1.xml",
        .header = "ext-image-capture-source-v1-client-protocol.h",
        .source = "ext-image-capture-source-v1-protocol.c",
    },
    .{
        .xml = "staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml",
        .header = "ext-image-copy-capture-v1-client-protocol.h",
        .source = "ext-image-copy-capture-v1-protocol.c",
    },
    .{
        .xml = "staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml",
        .header = "ext-foreign-toplevel-list-v1-client-protocol.h",
        .source = "ext-foreign-toplevel-list-v1-protocol.c",
    },
    .{
        .xml = "stable/xdg-shell/xdg-shell.xml",
        .header = "xdg-shell-client-protocol.h",
        .source = "xdg-shell-protocol.c",
    },
};

fn protocolsDir(b: *std.Build) []const u8 {
    if (b.graph.environ_map.get("WAYLAND_PROTOCOLS_DIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    if (std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ "pkg-config", "--variable=pkgdatadir", "wayland-protocols" },
    })) |res| {
        var dir = std.mem.trim(u8, res.stdout, " \n\r\t");
        while (dir.len > 1 and dir[0] == '/' and dir[1] == '/') dir = dir[1..];
        if (dir.len > 0) return dir;
    } else |_| {}
    if (findInNixStore(b)) |dir| return dir;
    @panic("wayland-protocols nicht gefunden — WAYLAND_PROTOCOLS_DIR setzen oder ins Dev-Shell (nix-shell shell.nix)");
}

fn findInNixStore(b: *std.Build) ?[]const u8 {
    const alloc = b.allocator;
    const io = b.graph.io;
    var dir = std.Io.Dir.openDirAbsolute(io, "/nix/store", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return null) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, "wayland-protocols")) continue;
        const candidate = std.fmt.allocPrint(alloc, "/nix/store/{s}/share/wayland-protocols", .{entry.name}) catch continue;
        std.Io.Dir.accessAbsolute(io, candidate, .{}) catch continue;
        return candidate;
    }
    return null;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const scanner = b.findProgram(.{ .names = &.{"wayland-scanner"} }) orelse {
        std.debug.print("error: wayland-scanner nicht gefunden — bitte ins Dev-Shell (nix-shell shell.nix)\n", .{});
        std.process.exit(1);
    };

    const dir = protocolsDir(b);
    var header_dirs: [protocols.len]std.Build.LazyPath = undefined;
    var protocol_sources: [protocols.len]std.Build.LazyPath = undefined;
    for (protocols, 0..) |p, i| {
        const xml = b.fmt("{s}/{s}", .{ dir, p.xml });
        const h_step = b.addSystemCommand(&.{ scanner, "client-header" });
        h_step.addFileArg(.{ .cwd_relative = xml });
        header_dirs[i] = std.Build.LazyPath.dirname(h_step.addOutputFileArg(p.header));
        const c_step = b.addSystemCommand(&.{ scanner, "private-code" });
        c_step.addFileArg(.{ .cwd_relative = xml });
        protocol_sources[i] = c_step.addOutputFileArg(p.source);
    }

    const wl = b.addTranslateC(.{
        .root_source_file = b.path("src/api.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for (header_dirs) |d| wl.addIncludePath(d);
    wl.linkSystemLibrary("wayland-client", .{});
    wl.linkSystemLibrary("wayland-cursor", .{});
    wl.linkSystemLibrary("cairo", .{});
    const api = wl.createModule();

    const zclay_dep = b.dependency("zclay", .{ .target = target, .optimize = optimize });

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_module.addImport("api", api);
    root_module.addImport("zclay", zclay_dep.module("zclay"));
    for (protocol_sources) |src| root_module.addCSourceFile(.{ .file = src });
    for (header_dirs) |d| root_module.addIncludePath(d);
    root_module.linkSystemLibrary("wayland-client", .{});
    root_module.linkSystemLibrary("wayland-cursor", .{});
    root_module.linkSystemLibrary("cairo", .{});

    const exe = b.addExecutable(.{ .name = "eve-multiwaybox", .root_module = root_module });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Zeigt die Preview-Wall (Argumente z. B. -- --cols 2)").dependOn(&run_cmd.step);

    const desktop = b.addInstallFile(
        b.path("data/eve-multiwaybox.desktop"),
        "share/applications/eve-multiwaybox.desktop",
    );
    b.getInstallStep().dependOn(&desktop.step);

    const fmt_step = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src") } });
    b.step("fmt", "Formatiert den Quellcode").dependOn(&fmt_step.step);
    const fmt_check = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("src") },
        .check = true,
    });
    b.step("fmt-check", "Prüft die Formatierung").dependOn(&fmt_check.step);

    const tests = b.addTest(.{ .root_module = root_module });
    b.step("test", "Runs unit tests").dependOn(&b.addRunArtifact(tests).step);
}
