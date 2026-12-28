//! A value a snapshot got that was not the one expected, waiting to be accepted:
//! the place of the call in the source, what stands there, and what it got.
//!
//! One file a place, `.zig-cache/shakedown/snapshots/<hash of the place>`: a line
//! that names the format, a line of numbers (the place's line and column, then
//! the length of each text), and the texts one after another.
const Pending = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cache = @import("../cache.zig");
const expect = @import("../expect.zig");

/// The directory of the files, from the one a test runs in.
pub const directory = ".zig-cache/shakedown/snapshots";
const format_line = "shakedown snapshot 1\n";
/// The most bytes of a file's second line.
const most_numbers = 7 * 21;

module: []const u8,
/// The source file's path from the directory of its module's root file.
file: []const u8,
/// The function or test the call is in.
fn_name: []const u8,
/// Of the call's `@src()`, both from 1.
line: u32,
column: u32,
/// The value given to the call, as it was given.
expected: []const u8,
/// What to put in its place.
got: []const u8,

/// The name of a place's file in `directory`.
fn name(src: std.lang.SourceLocation) [16]u8 {
    var hash: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ src.module, src.file }) |part| {
        hash.update(part);
        hash.update(&.{0});
    }
    var numbers: [8]u8 = undefined;
    std.mem.writeInt(u32, numbers[0..4], src.line, .little);
    std.mem.writeInt(u32, numbers[4..8], src.column, .little);
    hash.update(&numbers);
    return std.fmt.hex(hash.final());
}

fn path(src: std.lang.SourceLocation) [directory.len + 17]u8 {
    return (directory ++ "/").* ++ name(src);
}

/// Writes down that the call at `src`, given `expected`, got `got`.
pub fn keep(gpa: Allocator, io: Io, dir: Io.Dir, src: std.lang.SourceLocation, expected: []const u8, got: []const u8) !void {
    const p: Pending = .{ .module = src.module, .file = src.file, .fn_name = src.fn_name, .line = src.line, .column = src.column, .expected = expected, .got = got };
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    p.write(&text.writer) catch return error.OutOfMemory;
    try cache.replace(io, dir, &path(src), text.written());
}

/// Nothing waits at `src` any more.
pub fn forget(io: Io, dir: Io.Dir, src: std.lang.SourceLocation) void {
    // glint-ignore: Z026 -- most often there is no file; one that stays is listed as waiting until the test runs again
    dir.deleteFile(io, &path(src)) catch {};
}

fn write(p: Pending, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(format_line);
    try w.print("{d} {d}", .{ p.line, p.column });
    const texts = [_][]const u8{ p.module, p.file, p.fn_name, p.expected, p.got };
    for (texts) |text| try w.print(" {d}", .{text.len});
    try w.writeByte('\n');
    for (texts) |text| try w.writeAll(text);
}

/// Reads a file's bytes, whose texts the result points into.
pub fn parse(bytes: []const u8) error{InvalidSnapshot}!Pending {
    if (!std.mem.startsWith(u8, bytes, format_line)) return error.InvalidSnapshot;
    const rest = bytes[format_line.len..];
    const end = std.mem.findScalar(u8, rest[0..@min(rest.len, most_numbers)], '\n') orelse return error.InvalidSnapshot;
    var numbers = std.mem.splitScalar(u8, rest[0..end], ' ');
    var p: Pending = undefined;
    p.line = try number(u32, &numbers);
    p.column = try number(u32, &numbers);
    var left = rest[end + 1 ..];
    inline for (.{ "module", "file", "fn_name", "expected", "got" }) |field| {
        const len = try number(usize, &numbers);
        if (len > left.len) return error.InvalidSnapshot;
        @field(p, field) = left[0..len];
        left = left[len..];
    }
    if (left.len != 0 or numbers.next() != null) return error.InvalidSnapshot;
    return p;
}

fn number(comptime T: type, numbers: *std.mem.SplitIterator(u8, .scalar)) error{InvalidSnapshot}!T {
    return std.fmt.parseUnsigned(T, numbers.next() orelse "", 10) catch error.InvalidSnapshot;
}

test "a pending snapshot is read as it was written, and nothing less is" {
    const p: Pending = .{ .module = "root", .file = "a/b.zig", .fn_name = "test.a \n b", .line = 12, .column = 4_000_000_000, .expected = "", .got = "x\ny" };
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try p.write(&w);
    const bytes = w.buffered();
    try std.testing.expectEqualStrings("shakedown snapshot 1\n12 4000000000 4 7 10 0 3\nroota/b.zigtest.a \n bx\ny", bytes);
    try expect.equalDeep(p, try parse(bytes));
    for (0..bytes.len) |len| try expect.failure(error.InvalidSnapshot, parse(bytes[0..len]));
    try expect.failure(error.InvalidSnapshot, parse("shakedown snapshot 1\n1 1 0 0 0 0 0\nmore"));
    try expect.failure(error.InvalidSnapshot, parse("shakedown snapshot 1\n1 1 0 0 0 0 0 0\n"));
    try expect.failure(error.InvalidSnapshot, parse("shakedown snapshot 1\n1 1 0 0 0 0 18446744073709551615\n"));
    try expect.failure(error.InvalidSnapshot, parse("shakedown snapshot 1\n-1 1 0 0 0 0 0\n"));
}

test "two places have two files" {
    const here = @src();
    const there = @src();
    try std.testing.expect(!std.mem.eql(u8, &path(here), &path(there)));
    try std.testing.expectEqualStrings(&path(here), &path(here));
}
