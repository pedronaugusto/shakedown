//! Snapshots: what a test printed once, looked at, kept in its source, and
//! compares from then on.
//!
//! ```zig
//! try shakedown.snapshot.value(gpa, @src(), "", tree, .{});
//! ```
//!
//! The first run fails and shows what it got. `shakedown-snapshots` lists what
//! waits, and with `--accept` puts it in the source, in place of the argument
//! after `@src()`. That argument is a string literal, or `@embedFile` of one for a
//! text kept in a file of its own. A test never changes what it expects.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const check = @import("check.zig");
const Pattern = @import("Pattern.zig");
const diff = @import("snapshot/diff.zig");

/// A value that waits to be accepted, as a failing snapshot writes it down.
pub const Pending = @import("snapshot/Pending.zig");
/// Writes what changed between two texts, by lines, as a failing snapshot shows it.
pub const writeDiff = diff.write;

/// A part of a value that is not the same from run to run, compared and kept as
/// `[name]`.
pub const Vary = struct {
    name: []const u8,
    what: union(enum) {
        /// A text the test knows: a temporary directory, an id it was given.
        text: []const u8,
        /// Whatever has this shape, the longest from where it begins.
        pattern: Pattern,
    },
};

pub const Options = struct {
    /// What may vary. The leftmost comes first; of two that begin at one place,
    /// the one named first.
    vary: []const Vary = &.{},
    /// Tells CRLF from LF. They are one line end otherwise, as a checkout may
    /// turn one into the other.
    exact: bool = false,
    /// Reads each `\` of what the test got as `/`, for paths.
    paths: bool = false,
};

pub const Error = error{ SnapshotChanged, OutOfMemory };

/// Fails, showing the difference, unless `got` is `expected`. `src` is `@src()`,
/// written in the call right before `expected`: a function of the test's own may
/// take the two and hand them on. In a loop one call has one place and so one
/// value.
pub fn text(gpa: Allocator, src: std.lang.SourceLocation, expected: []const u8, got: []const u8, options: Options) Error!void {
    var report: Io.Writer.Allocating = .init(gpa);
    defer report.deinit();
    const ci = try check.environment(gpa, "CI");
    defer if (ci) |set| gpa.free(set);
    // Outside a test there is no environment to read and nobody to accept.
    const place: ?Place = if (builtin.is_test) .{ .io = std.testing.io, .dir = .of(.cwd()), .ci = isSet(ci) } else null;
    settle(gpa, place, &report, src, expected, got, options) catch |err| {
        if (err == error.SnapshotChanged) check.say(report.written());
        return err;
    };
}

/// As `text`, of `got` printed as ZON, the fields of a struct of more than two
/// each on its line. A type ZON does not have (an error, a function, an untagged
/// union) is a compile error.
pub fn value(gpa: Allocator, src: std.lang.SourceLocation, expected: []const u8, got: anytype, options: Options) Error!void {
    var printed: Io.Writer.Allocating = .init(gpa);
    defer printed.deinit();
    std.zon.stringify.serialize(got, .{}, &printed.writer) catch return error.OutOfMemory;
    return text(gpa, src, expected, printed.written(), options);
}

/// Where a changed snapshot is written down.
const Place = struct { io: Io, dir: aegis.own.Unowned(Io.Dir), ci: bool };

/// Whether a variable is there and does not say no.
fn isSet(variable: ?[]const u8) bool {
    const said = variable orelse return false;
    return said.len > 0 and !std.mem.eql(u8, said, "false") and !std.mem.eql(u8, said, "0");
}

/// Compares, and says in `report` what changed and what became of it.
fn settle(gpa: Allocator, place: ?Place, report: *Io.Writer.Allocating, src: std.lang.SourceLocation, expected: []const u8, got: []const u8, options: Options) Error!void {
    const want = if (options.exact) try gpa.dupe(u8, expected) else try oneLineEnd(gpa, expected);
    defer gpa.free(want);
    const have = try settled(gpa, got, options);
    defer gpa.free(have);
    if (std.mem.eql(u8, want, have)) {
        if (place) |p| if (!p.ci) Pending.forget(p.io, p.dir.get(), src);
        return;
    }
    const w = &report.writer;
    w.print("the snapshot at {s}:{d}:{d} changed: - is expected, + is what the test got\n", .{ src.file, src.line, src.column }) catch return error.OutOfMemory;
    diff.write(gpa, w, want, have) catch return error.OutOfMemory;
    const p = place orelse return error.SnapshotChanged;
    if (p.ci) return error.SnapshotChanged;
    const kept = if (Pending.keep(gpa, p.io, p.dir.get(), src, expected, have)) true else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    w.writeAll(if (kept)
        "  (`shakedown-snapshots --accept` puts it in the source)\n"
    else
        "  (it could not be written down for shakedown-snapshots to accept)\n") catch return error.OutOfMemory;
    return error.SnapshotChanged;
}

/// `bytes` with each CRLF as LF.
fn oneLineEnd(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(gpa, bytes.len);
    defer out.deinit(gpa);
    for (bytes, 0..) |byte, i| {
        if (byte == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        out.appendAssumeCapacity(byte);
    }
    return out.toOwnedSlice(gpa);
}

/// What is compared and kept of what a test got.
fn settled(gpa: Allocator, got: []const u8, options: Options) Allocator.Error![]u8 {
    const plain = if (options.exact) try gpa.dupe(u8, got) else try oneLineEnd(gpa, got);
    defer gpa.free(plain);
    if (options.paths) slashed(plain);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var at: usize = 0;
    while (at < plain.len) {
        const found = for (options.vary) |vary| {
            const len = switch (vary.what) {
                .text => |known| startsWith(plain[at..], known, options.paths),
                .pattern => |pattern| pattern.prefix(plain[at..]) orelse 0,
            };
            if (len > 0) break .{ vary.name, len };
        } else {
            try out.append(gpa, plain[at]);
            at += 1;
            continue;
        };
        try out.print(gpa, "[{s}]", .{found[0]});
        at += found[1];
    }
    return out.toOwnedSlice(gpa);
}

fn slashed(bytes: []u8) void {
    std.mem.replaceScalar(u8, bytes, '\\', '/');
}

/// The length of `known` when `bytes` begin with it, `\` read as `/` in it where
/// `paths` had it so in `bytes`; 0 when they do not.
fn startsWith(bytes: []const u8, known: []const u8, paths: bool) usize {
    if (known.len > bytes.len) return 0;
    for (bytes[0..known.len], known) |have, want| {
        if (have != if (paths and want == '\\') '/' else want) return 0;
    }
    return known.len;
}

const expect = @import("expect.zig");
const t = std.testing;

fn expectSettled(expected: []const u8, got: []const u8, options: Options) !void {
    const have = try settled(t.allocator, got, options);
    defer t.allocator.free(have);
    try t.expectEqualStrings(expected, have);
}

test "line ends and separators are one where they are asked to be" {
    try expectSettled("a\nb\rc", "a\r\nb\rc", .{});
    try expectSettled("a\r\nb", "a\r\nb", .{ .exact = true });
    try expectSettled("a\\b", "a\\b", .{});
    try expectSettled("a/b", "a\\b", .{ .paths = true });
}

test "what varies is kept by its name: the leftmost, then the first named, the longest of a pattern" {
    const number = comptime Pattern.compile("[0-9]{1,20}");
    try expectSettled("[tmp]/log at [time]", "C:\\t\\1/log at 1754", .{
        .paths = true,
        .vary = &.{ .{ .name = "tmp", .what = .{ .text = "C:\\t\\1" } }, .{ .name = "time", .what = .{ .pattern = number } } },
    });
    try expectSettled("[a][b]", "1x1", .{ .vary = &.{ .{ .name = "a", .what = .{ .text = "1x" } }, .{ .name = "b", .what = .{ .pattern = number } } } });
    // The empty text is nowhere.
    try expectSettled("ab", "ab", .{ .vary = &.{.{ .name = "none", .what = .{ .text = "" } }} });
}

test "a value is compared as ZON" {
    const Point = struct { x: u32, y: u32, name: []const u8 };
    try value(t.allocator, @src(),
        \\.{
        \\    .x = 3,
        \\    .y = 4,
        \\    .name = "a\nb",
        \\}
    , Point{ .x = 3, .y = 4, .name = "a\nb" }, .{});
    try value(t.allocator, @src(), ".{ 1, 2 }", [2]u8{ 1, 2 }, .{});
}

fn settleIn(dir: Io.Dir, ci: bool, src: std.lang.SourceLocation, expected: []const u8, got: []const u8) ![]u8 {
    var report: Io.Writer.Allocating = .init(t.allocator);
    defer report.deinit();
    settle(t.allocator, .{ .io = t.io, .dir = .of(dir), .ci = ci }, &report, src, expected, got, .{}) catch |err| {
        if (err != error.SnapshotChanged) return err;
        return report.toOwnedSlice();
    };
    try t.expectEqualStrings("", report.written());
    return report.toOwnedSlice();
}

test "a changed value waits to be accepted until the test passes, and on CI does not" {
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const src = @src();

    const quiet = try settleIn(tmp.dir, true, src, "old", "new");
    defer t.allocator.free(quiet);
    try t.expect(std.mem.find(u8, quiet, "- old\n") != null and std.mem.find(u8, quiet, "+ new\n") != null);
    try expect.failure(error.FileNotFound, tmp.dir.access(io, Pending.directory, .{}));

    const said = try settleIn(tmp.dir, false, src, "old", "new\r\n");
    defer t.allocator.free(said);
    try t.expect(std.mem.find(u8, said, "--accept") != null);
    var waiting = try tmp.dir.openDir(io, Pending.directory, .{ .iterate = true });
    defer waiting.close(io);
    var files = waiting.iterate();
    const bytes = try aegis.own.readFile(io, waiting, (try files.next(io)).?.name, t.allocator, .literal("1MiB"));
    defer t.allocator.free(bytes);
    const pending = try Pending.parse(bytes);
    try t.expectEqualStrings("old", pending.expected);
    try t.expectEqualStrings("new\n", pending.got);
    try t.expectEqualStrings(src.file, pending.file);
    try expect.equal(src.line, pending.line);

    const passed = try settleIn(tmp.dir, false, src, "new\r\n", "new\n");
    defer t.allocator.free(passed);
    try t.expectEqualStrings("", passed);
    var left = waiting.iterate();
    try expect.equal(null, if (try left.next(io)) |file| file.kind else null);
}

test "memory running out is said, and leaves nothing behind" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(gpa: Allocator, dir: Io.Dir) !void {
            var report: Io.Writer.Allocating = .init(gpa);
            defer report.deinit();
            settle(gpa, .{ .io = t.io, .dir = .of(dir), .ci = false }, &report, @src(), "a\nb", "a\nc", .{ .vary = &.{.{ .name = "n", .what = .{ .text = "c" } }} }) catch |err| {
                if (err != error.SnapshotChanged) return err;
            };
        }
    }.run, .{tmp.dir});
}
