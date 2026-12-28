//! Files under a build's cache directory, which test programs running at once
//! write and read.
const Io = @import("std").Io;

/// Puts `bytes` at `path` whole, by a rename, making its directories: a reader
/// sees the file before or the file after.
pub fn replace(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}
