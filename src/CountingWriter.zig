//! An `Io.Writer` that counts what reaches it: how many drains, how many
//! bytes, and the smallest and the largest drain.
//!
//! A drain is what a real sink pays for, a system call or a packet, so it
//! shows what the bytes alone do not: code that hands finished output on in
//! small pieces writes the right bytes, in many drains. Over a buffer of no
//! bytes every write is a drain, and the counts are the writes the code
//! makes. Over the buffer its caller would give it, they are what the sink
//! sees, each flush of the code's own included.
//!
//! The counts are plain fields, read directly. What is still in the buffer
//! has not reached the writer: flush before reading them.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;

const CountingWriter = @This();

/// What code under test is given: `&counting.writer`. The `CountingWriter`
/// must not move while it is in use.
writer: Io.Writer,
/// Drains that carried bytes. One that carried none is not counted: std
/// makes them to move its buffer's contents.
drains: u64 = 0,
/// Bytes that reached the writer, over every drain.
bytes: u64 = 0,
/// The least bytes one drain carried; 0 before the first. An output's last
/// drain is what was left over, so this is small for good code too.
smallest: usize = 0,
/// The most bytes one drain carried; 0 before the first.
largest: usize = 0,
/// Private: the bytes, with `Bytes.keep`; read them with `written`.
kept: ?Io.Writer.Allocating,

/// What becomes of the bytes.
pub const Bytes = union(enum) {
    discard,
    /// Kept in memory of this allocator, for `written`. A drain it has no
    /// memory for is `error.WriteFailed`, and counts as none.
    keep: std.mem.Allocator,
};

/// `buffer` is the writer's own, and may have no bytes. A function that
/// needs its writer to have some, as `Io.Writer.sendFileAll` does, says so.
pub fn init(buffer: []u8, bytes: Bytes) CountingWriter {
    return .{
        .writer = .{ .vtable = &vtable, .buffer = buffer },
        .kept = switch (bytes) {
            .discard => null,
            .keep => |gpa| Io.Writer.Allocating.init(gpa),
        },
    };
}

/// Frees the bytes kept; `buffer` is the caller's.
pub fn deinit(c: *CountingWriter) void {
    if (c.kept) |*kept| kept.deinit();
    c.* = undefined;
}

/// Every byte that reached the writer, in order, until the next one does.
/// Empty with `Bytes.discard`.
pub fn written(c: *CountingWriter) []const u8 {
    return if (c.kept) |*kept| kept.written() else &.{};
}

const vtable: Io.Writer.VTable = .{ .drain = drain };

fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    const c: *CountingWriter = @alignCast(@fieldParentPtr("writer", w)); // the vtable is only ever a CountingWriter's
    const taken = Io.Writer.countSplat(data, splat);
    const size = w.end + taken;
    if (size == 0) return 0;
    if (c.kept) |*kept| {
        kept.ensureUnusedCapacity(size) catch |err| switch (err) {
            error.OutOfMemory => return error.WriteFailed,
        };
        try kept.writer.writeAll(w.buffered());
        _ = try kept.writer.writeSplat(data, splat); // whole: it fits
    }
    w.end = 0;
    c.smallest = if (c.drains == 0) size else @min(c.smallest, size);
    c.largest = @max(c.largest, size);
    c.drains += 1;
    c.bytes += size;
    return taken;
}

test "with no buffer every write is a drain, and a repeated piece is one" {
    var counting: CountingWriter = .init(&.{}, .{ .keep = std.testing.allocator });
    defer counting.deinit();
    const w = &counting.writer;
    try w.writeAll("head");
    try w.splatByteAll('.', 10);
    try w.writeAll("");
    try std.testing.expectEqualStrings("head..........", counting.written());
    try expect.equal(@as(u64, 2), counting.drains);
    try expect.equal(@as(u64, 14), counting.bytes);
    try expect.equal(@as(usize, 4), counting.smallest);
    try expect.equal(@as(usize, 10), counting.largest);
}

test "a drain is the buffer and what did not fit in it, and a flush of nothing is none" {
    var buffer: [4]u8 = undefined;
    var counting: CountingWriter = .init(&buffer, .{ .keep = std.testing.allocator });
    defer counting.deinit();
    const w = &counting.writer;
    try w.writeAll("abc");
    try expect.equal(@as(u64, 0), counting.drains);
    try w.writeAll("defg");
    try expect.equal(@as(u64, 1), counting.drains);
    try expect.equal(@as(usize, 7), counting.smallest);
    try w.flush();
    try expect.equal(@as(u64, 1), counting.drains);
    try w.writeAll("h");
    try w.flush();
    try w.flush();
    try expect.equal(@as(u64, 2), counting.drains);
    try expect.equal(@as(usize, 1), counting.smallest);
    try expect.equal(@as(usize, 7), counting.largest);
    try std.testing.expectEqualStrings("abcdefgh", counting.written());
}

test "bytes discarded are counted, and bytes there is no memory to keep are not" {
    var discarding: CountingWriter = .init(&.{}, .discard);
    defer discarding.deinit();
    _ = try discarding.writer.writeSplat(&.{ "ab", "cde" }, 3);
    try expect.equal(@as(u64, 1), discarding.drains);
    try expect.equal(@as(u64, 11), discarding.bytes);
    try expect.equal(@as(usize, 0), discarding.written().len);

    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var keeping: CountingWriter = .init(&.{}, .{ .keep = failing.allocator() });
    defer keeping.deinit();
    try expect.failure(error.WriteFailed, keeping.writer.writeAll("lost"));
    try expect.equal(@as(u64, 0), keeping.drains);
    try expect.equal(@as(u64, 0), keeping.bytes);
}

/// How `rows` hands its output on: a write for each row, or for each cell
/// and each mark between them, then with a flush after each row.
const How = enum { whole, pieces, flushed };

/// Three rows of two cells.
fn rows(w: *Io.Writer, how: How) Io.Writer.Error!void {
    for ([_][2][]const u8{ .{ "a", "1" }, .{ "b", "2" }, .{ "c", "3" } }) |row| {
        if (how == .whole) {
            var data = [_][]const u8{ row[0], ",", row[1], "\n" };
            try w.writeVecAll(&data);
            continue;
        }
        try w.writeAll(row[0]);
        try w.writeAll(",");
        try w.writeAll(row[1]);
        try w.writeAll("\n");
        if (how == .flushed) try w.flush();
    }
}

test "output handed on in small pieces shows in the drains, where its bytes are the same" {
    var buffer: [64]u8 = undefined;
    for ([_]struct { how: How, buffer: []u8, drains: u64 }{
        .{ .how = .whole, .buffer = &.{}, .drains = 3 },
        .{ .how = .pieces, .buffer = &.{}, .drains = 12 },
        .{ .how = .pieces, .buffer = &buffer, .drains = 1 },
        .{ .how = .flushed, .buffer = &buffer, .drains = 3 },
    }) |case| {
        var counting: CountingWriter = .init(case.buffer, .{ .keep = std.testing.allocator });
        defer counting.deinit();
        try rows(&counting.writer, case.how);
        try counting.writer.flush();
        try std.testing.expectEqualStrings("a,1\nb,2\nc,3\n", counting.written());
        try expect.equal(case.drains, counting.drains);
    }
}
