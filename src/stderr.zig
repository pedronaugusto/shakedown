//! Lines written to standard error at once, past the log: what a failed test or a
//! case that may end its process says.
const std = @import("std");
const Io = std.Io;

/// Why standard error took no line.
pub const Error = Io.File.Writer.Error;

/// Writes `fmt` whole before it returns.
pub fn print(comptime fmt: []const u8, args: anytype) Error!void {
    var buffer: [256]u8 = undefined;
    const locked = std.debug.lockStderr(&buffer);
    defer std.debug.unlockStderr();
    return end(locked.file_writer, locked.file_writer.interface.print(fmt, args));
}

/// Ends what was written to the locked `writer`: what is still in its buffer goes
/// out here, as `unlockStderr` tells nobody when it cannot.
pub fn end(writer: *Io.File.Writer, result: Io.Writer.Error!void) Error!void {
    result catch return cause(writer);
    writer.interface.flush() catch return cause(writer);
}

fn cause(writer: *const Io.File.Writer) Error {
    return writer.err orelse error.Unexpected;
}

/// Says in the log that `what` is missing on standard error. The program's log
/// function decides where that goes.
pub fn missing(what: []const u8, err: Error) void {
    std.log.scoped(.shakedown).warn("{s} not written to standard error: {t}", .{ what, err });
}

test "a line that is not written says why, whether it was refused at once or at the end" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "read", .data = "" });
    const file = try tmp.dir.openFile(io, "read", .{});
    defer file.close(io);
    inline for (.{ 0, 64 }) |room| {
        var buffer: [room]u8 = undefined;
        // Opened to be read, the file takes no line.
        var refuses = file.writerStreaming(io, &buffer);
        if (end(&refuses, refuses.interface.writeAll("a line\n"))) |_| return error.TestUnexpectedResult else |err| {
            try std.testing.expectEqual(refuses.err.?, err);
        }
    }
}
