//! Files under a build's cache directory, which test programs running at once
//! write and read.
const std = @import("std");
const Io = std.Io;

/// Puts `bytes` at `path` whole, by a rename, making its directories: a reader
/// sees the file before or the file after.
pub fn replace(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

/// Deletes the file at `path`; that none is there is as good. One that stays is
/// read again by a later run, and the log says so. A cancel waits for it.
pub fn forget(io: Io, dir: Io.Dir, path: []const u8) void {
    const before = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(before);
    dir.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| std.log.scoped(.shakedown).warn("{s} stays in the build's cache: {t}", .{ path, e }),
    };
}
