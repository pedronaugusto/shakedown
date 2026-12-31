//! The failing cases of a property, kept between runs on this machine.
//!
//! One file a property, `.zig-cache/shakedown/failing/<hash of the place>`: a line
//! that names the test, then a tape a line as `Tape.format` writes it, the newest
//! first. A line goes into `CheckOptions.regressions` as it stands. The file is a
//! cache: what cannot be read is as if it were not there, and what cannot be
//! written is not kept. It is replaced whole, by a rename, so test programs that run
//! at once never read a part of one.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const cache = @import("cache.zig");
const Source = @import("Source.zig");
const Tape = Source.Tape;
const expect = @import("expect.zig");

/// Where the files are, from the directory a test runs in, as `std.testing.tmpDir`'s are.
const directory = ".zig-cache/shakedown/failing";
/// The tapes kept for a property; a newer one pushes the oldest out.
const most = 16;
/// The longest file that is read.
const file_limit: aegis.units.Bytes(u64) = .literal("16MiB");

/// The property whose cases are kept.
pub const Place = struct {
    /// The test, from `@src()`.
    src: std.lang.SourceLocation,
    /// The property's own name in it: a test may check several.
    property: []const u8,

    fn path(p: Place, buffer: *[directory.len + 17]u8) []const u8 {
        var hash: std.hash.Wyhash = .init(0);
        for ([_][]const u8{ p.src.module, p.src.file, p.src.fn_name, p.property }) |part| {
            hash.update(part);
            hash.update(&.{0});
        }
        buffer[0..directory.len].* = directory.*;
        buffer[directory.len] = '/';
        buffer[directory.len + 1 ..].* = std.fmt.hex(hash.final());
        return buffer;
    }
};

/// The tapes kept for a property, the newest first.
pub const Tapes = struct {
    gpa: Allocator,
    list: std.ArrayList([]u64) = .empty,

    pub fn deinit(t: *Tapes) void {
        for (t.list.items) |choices| t.gpa.free(choices);
        t.list.deinit(t.gpa);
        t.* = undefined;
    }
};

/// The tapes kept for `place` under `dir`; none where there is no file to
/// read. A line that is no tape is left out.
pub fn read(gpa: Allocator, io: Io, dir: Io.Dir, place: Place) Allocator.Error!Tapes {
    var tapes: Tapes = .{ .gpa = gpa };
    errdefer tapes.deinit();
    var buffer: [directory.len + 17]u8 = undefined;
    const text = aegis.own.readFile(io, dir, place.path(&buffer), gpa, file_limit) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // The cache cannot be read: the run goes on with the cases it has.
        else => return tapes,
    };
    defer gpa.free(text);
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (line[0] == '#' or tapes.list.items.len == most) continue;
        const choices = Tape.parse(gpa, line) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidTape => continue,
        };
        errdefer gpa.free(choices);
        try tapes.list.append(gpa, choices);
    }
    return tapes;
}

/// Keeps `choices` as the newest failing tape of `place`, and says whether the next
/// run finds it there: the cache may refuse it. An empty tape, which fails whatever
/// is drawn, is found again without being kept.
pub fn add(gpa: Allocator, io: Io, dir: Io.Dir, place: Place, choices: []const u64) Allocator.Error!bool {
    if (choices.len == 0) return false;
    // A canceled read would take the older tapes for gone.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    var before = try read(gpa, io, dir, place);
    defer before.deinit();
    var text: Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    writeAll(&text.writer, place, choices, before.list.items) catch return error.OutOfMemory;
    var buffer: [directory.len + 17]u8 = undefined;
    cache.replace(io, dir, place.path(&buffer), text.written()) catch |err| {
        std.log.scoped(.shakedown).warn("the failing case is not kept for the next run: {t}", .{err});
        return false;
    };
    return true;
}

/// Keeps nothing for `place` any more.
pub fn forget(io: Io, dir: Io.Dir, place: Place) void {
    var buffer: [directory.len + 17]u8 = undefined;
    cache.forget(io, dir, place.path(&buffer));
}

fn writeAll(w: *Io.Writer, place: Place, newest: []const u64, before: []const []const u64) Io.Writer.Error!void {
    try w.print("# {s} {f}\n{f}\n", .{ place.src.file, std.zig.fmtString(place.src.fn_name), Tape{ .choices = newest } });
    var count: usize = 1;
    for (before) |choices| {
        if (count == most) break;
        if (std.mem.eql(u64, choices, newest)) continue;
        try w.print("{f}\n", .{Tape{ .choices = choices }});
        count += 1;
    }
}

fn placeOf(property: []const u8) Place {
    return .{ .src = @src(), .property = property };
}

test "the newest tape is first, none is twice, and the oldest of too many goes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const place = placeOf("numbers");
    var none = try read(gpa, io, tmp.dir, place);
    defer none.deinit();
    try expect.equal(0, none.list.items.len);
    for (0..most + 2) |i| try std.testing.expect(try add(gpa, io, tmp.dir, place, &.{ i, 7 }));
    try std.testing.expect(try add(gpa, io, tmp.dir, place, &.{ 9, 7 }));
    try std.testing.expect(!try add(gpa, io, tmp.dir, place, &.{}));
    var tapes = try read(gpa, io, tmp.dir, place);
    defer tapes.deinit();
    try expect.equal(most, tapes.list.items.len);
    try expect.equalSlices(u64, &.{ 9, 7 }, tapes.list.items[0]);
    try expect.equalSlices(u64, &.{ most + 1, 7 }, tapes.list.items[1]);
    for (tapes.list.items[1..]) |choices| try std.testing.expect(choices[0] != 9);
    // Another property of the same test has its own.
    var other = try read(gpa, io, tmp.dir, placeOf("letters"));
    defer other.deinit();
    try expect.equal(0, other.list.items.len);
}

test "a file someone edited gives the tapes that are left in it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const place = placeOf("edited");
    var buffer: [directory.len + 17]u8 = undefined;
    try cache.replace(io, tmp.dir, place.path(&buffer), "# a note\r\n1:ff\r\n\r\nno tape\n1::2\n3\n");
    var tapes = try read(std.testing.allocator, io, tmp.dir, place);
    defer tapes.deinit();
    try expect.equal(2, tapes.list.items.len);
    try expect.equalSlices(u64, &.{ 1, 0xff }, tapes.list.items[0]);
    try expect.equalSlices(u64, &.{3}, tapes.list.items[1]);
}

test "a tape the cache has no place for is not called kept" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // A file where the cache's directory would be made.
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cache", .data = "" });
    try std.testing.expect(!try add(std.testing.allocator, io, tmp.dir, placeOf("refused"), &.{ 1, 2 }));
}

fn keepsAndReads(gpa: Allocator, dir: Io.Dir) !void {
    const io = std.testing.io;
    try std.testing.expect(try add(gpa, io, dir, placeOf("memory"), &.{ 1, 2 }));
    var tapes = try read(gpa, io, dir, placeOf("memory"));
    defer tapes.deinit();
}

test "keeping a tape leaves nothing behind when memory runs out" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The first call makes the file, so every call after it reads one.
    try keepsAndReads(std.testing.allocator, tmp.dir);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, keepsAndReads, .{tmp.dir});
}
