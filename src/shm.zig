const std = @import("std");

pub const Mapped = struct {
    data: []align(std.heap.page_size_min) u8,
    fd: std.posix.fd_t,
};

/// memfd + ftruncate + shared mmap, wie shm_alloc() in main.c.
/// Der Caller ist für close(fd) verantwortlich (der Compositor dupliziert das fd
/// beim CreatePool ohnehin).
pub fn alloc(size: usize) !Mapped {
    const fd = try std.posix.memfd_create("eve-multiwaybox", std.posix.MFD.CLOEXEC);
    errdefer _ = std.os.linux.close(fd);
    if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(size))) != .SUCCESS) {
        return error.FtruncateFailed;
    }
    const data = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    return .{ .data = data, .fd = fd };
}
