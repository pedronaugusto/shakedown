//! The snapshots that wait to be accepted: listed with what changed, put in the
//! source, or dropped.
//!
//!     shakedown-snapshots [--package dir] [--only text] [--accept | --reject]
//!
//! A test whose snapshot changed writes what it got under
//! `.zig-cache/shakedown/snapshots` of the directory it runs in (the package's,
//! under `zig build test`). `--accept` finds each call in the source by its place,
//! checks that it still expects what the test compared, and writes the new value
//! there; `zig fmt` then lays out a call that was on several lines. `--source`
//! (repeated) names the directories the modules' root files are in, from the
//! package's: `src`, the package itself, `test` and `tests` unless given.
//! `--accept` is refused where `CI` is set.
const std = @import("std");
const Io = std.Io;
const aegis = @import("aegis");
const shakedown = @import("shakedown");
const edit = @import("edit.zig");
const snapshot = shakedown.snapshot;
const Pending = snapshot.Pending;
const expect = shakedown.expect;

const Options = struct {
    package: []const u8 = ".",
    only: []const u8 = "",
    sources: []const []const u8 = &.{ "src", ".", "test", "tests" },
    action: enum { list, accept, reject } = .list,
};

/// The largest file read: a source, an embedded text, or a snapshot of one.
const file_limit: aegis.units.Bytes(u64) = .literal("256MiB");

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buffer);
    const w = &out.interface;
    const code = code: {
        const options = parse(a, try init.minimal.args.toSlice(a)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Usage => {
                try w.writeAll("usage: shakedown-snapshots [--package dir] [--only text] [--source dir]... [--accept | --reject]\n");
                break :code 2;
            },
        };
        if (options.action == .accept and isSet(init.environ_map.get("CI"))) {
            try w.writeAll("shakedown-snapshots: CI is set, where no snapshot is accepted\n");
            break :code 2;
        }
        break :code try run(a, io, w, options);
    };
    try w.flush();
    return code;
}

/// Whether a variable is there and does not say no, as the tests read `CI`.
fn isSet(variable: ?[]const u8) bool {
    const said = variable orelse return false;
    return said.len > 0 and !std.mem.eql(u8, said, "false") and !std.mem.eql(u8, said, "0");
}

fn parse(a: std.mem.Allocator, args: []const [:0]const u8) error{ Usage, OutOfMemory }!Options {
    var o: Options = .{};
    var sources: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--accept") or std.mem.eql(u8, arg, "--reject")) {
            if (o.action != .list) return error.Usage;
            o.action = if (std.mem.eql(u8, arg, "--accept")) .accept else .reject;
            continue;
        }
        i += 1;
        if (i == args.len) return error.Usage;
        if (std.mem.eql(u8, arg, "--package")) {
            o.package = args[i];
        } else if (std.mem.eql(u8, arg, "--only")) {
            o.only = args[i];
        } else if (std.mem.eql(u8, arg, "--source")) {
            try sources.append(a, args[i]);
        } else return error.Usage;
    }
    if (sources.items.len > 0) o.sources = sources.items;
    return o;
}

/// One waiting snapshot and the file it waits in.
const Waiting = struct {
    file: []const u8,
    pending: Pending,

    /// By source file, and in it from the end: an edit moves no place still to
    /// be edited.
    fn before(_: void, a: Waiting, b: Waiting) bool {
        return switch (std.mem.order(u8, a.pending.file, b.pending.file)) {
            .lt => true,
            .gt => false,
            .eq => if (a.pending.line != b.pending.line) a.pending.line > b.pending.line else a.pending.column > b.pending.column,
        };
    }
};

/// Does what `o` asks and says so to `w`. The exit code: 1 when a snapshot
/// waits, or could not be accepted.
fn run(a: std.mem.Allocator, io: Io, w: *Io.Writer, o: Options) !u8 {
    var package = try Io.Dir.cwd().openDir(io, o.package, .{});
    defer package.close(io);
    var dir = package.openDir(io, Pending.directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try w.writeAll("no snapshot waits\n");
            return 0;
        },
        else => return err,
    };
    defer dir.close(io);
    const waiting = try readAll(a, io, w, dir, o.only);
    var refused: usize = 0;
    for (waiting) |each| {
        const p = each.pending;
        try w.print("{s}:{d}:{d} {f}\n", .{ p.file, p.line, p.column, std.zig.fmtString(p.fn_name) });
        switch (o.action) {
            .list => try snapshot.writeDiff(a, w, p.expected, p.got),
            .reject => {},
            .accept => if (try accept(a, io, package, o.sources, p)) |why| {
                refused += 1;
                try w.print("  not accepted: {s}; run the test again\n", .{why});
            },
        }
        // One that could not be accepted says nothing of the source any more.
        // A test that ran at the same time may have taken it back.
        if (o.action != .list) dir.deleteFile(io, each.file) catch |err| if (err != error.FileNotFound) return err;
    }
    switch (o.action) {
        .list => try w.print("{d} wait: --accept puts them in the source, --reject drops them\n", .{waiting.len}),
        .accept => try w.print("{d} accepted, {d} not\n", .{ waiting.len - refused, refused }),
        .reject => try w.print("{d} dropped\n", .{waiting.len}),
    }
    return @intFromBool(refused > 0 or (o.action == .list and waiting.len > 0));
}

/// The snapshots waiting in `dir` whose place or test holds `only`.
fn readAll(a: std.mem.Allocator, io: Io, w: *Io.Writer, dir: Io.Dir, only: []const u8) ![]Waiting {
    var waiting: std.ArrayList(Waiting) = .empty;
    var files = dir.iterate();
    while (try files.next(io)) |file| {
        if (file.kind != .file) continue;
        const name = try a.dupe(u8, file.name);
        const bytes = aegis.own.readFile(io, dir, name, a, file_limit) catch |err| switch (err) {
            // A test that runs at the same time took it back.
            error.FileNotFound => continue,
            else => return err,
        };
        const pending = Pending.parse(bytes) catch {
            try w.print("{s}/{s} is no snapshot, and is left out\n", .{ Pending.directory, name });
            continue;
        };
        const place = try a.print("{s}:{d} {s}", .{ pending.file, pending.line, pending.fn_name });
        if (std.mem.find(u8, place, only) == null) continue;
        try waiting.append(a, .{ .file = name, .pending = pending });
    }
    std.mem.sort(Waiting, waiting.items, {}, Waiting.before);
    return waiting.items;
}

/// Puts `p` in the first of `sources` that has its call as the test saw it. Why
/// none has, otherwise.
fn accept(a: std.mem.Allocator, io: Io, package: Io.Dir, sources: []const []const u8, p: Pending) !?[]const u8 {
    var why: []const u8 = "its source file is under no --source";
    for (sources) |root| {
        const path = try Io.Dir.path.join(a, &.{ root, p.file });
        const source = try readIn(a, io, package, path) orelse continue;
        switch (try edit.apply(a, try a.dupeSentinel(u8, source, 0), p)) {
            .edited => |text| {
                try replace(io, package, path, text);
                return null;
            },
            .embeds => |name| {
                const beside = try Io.Dir.path.join(a, &.{ Io.Dir.path.dirname(path) orelse ".", name });
                const text = try readIn(a, io, package, beside) orelse {
                    why = "the file it embeds is not there";
                    continue;
                };
                if (!std.mem.eql(u8, text, p.expected)) {
                    why = "the file it embeds is not as the test read it";
                    continue;
                }
                try replace(io, package, beside, p.got);
                return null;
            },
            .refused => |reason| why = reason,
        }
    }
    return why;
}

fn readIn(a: std.mem.Allocator, io: Io, dir: Io.Dir, path: []const u8) !?[]const u8 {
    return aegis.own.readFile(io, dir, path, a, file_limit) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Writes a source file whole, by a rename, with the permissions it had.
fn replace(io: Io, dir: Io.Dir, path: []const u8, bytes: []const u8) !void {
    const stat = try dir.statFile(io, path, .{});
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = stat.permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

test {
    _ = edit;
}

test "the arguments: one action, and a value for each other flag" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try parse(a, &.{ "x", "--package", "../p", "--accept", "--source", "lib", "--source", "t", "--only", "net" });
    try expect.equal(.accept, o.action);
    try std.testing.expectEqualStrings("../p", o.package);
    try std.testing.expectEqualStrings("net", o.only);
    try expect.equal(2, o.sources.len);
    try expect.equal(4, (try parse(a, &.{"x"})).sources.len);
    try expect.failure(error.Usage, parse(a, &.{ "x", "--accept", "--reject" }));
    try expect.failure(error.Usage, parse(a, &.{ "x", "--only" }));
    try expect.failure(error.Usage, parse(a, &.{ "x", "--yes", "1" }));
}

/// A package in a temporary directory, with a source of two snapshots and one
/// embedded, all waiting.
const Package = struct {
    arena: std.heap.ArenaAllocator,
    tmp: aegis.own.OwnedIo(std.testing.TmpDir, cleanTmp),

    const source =
        \\test "x" {
        \\    try text(@src(), "one", got);
        \\    try text(@src(), "two", got);
        \\    try text(@src(), @embedFile("three.txt"), got);
        \\}
        \\
    ;

    fn init() !Package {
        const io = std.testing.io;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        errdefer arena.deinit();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "src/net");
        try tmp.dir.writeFile(io, .{ .sub_path = "src/net/x.zig", .data = source });
        try tmp.dir.writeFile(io, .{ .sub_path = "src/net/three.txt", .data = "three" });
        for ([_][2][]const u8{ .{ "one", "1\n1" }, .{ "two", "2" }, .{ "three", "3" } }, 2..) |texts, line| {
            try Pending.keep(arena.allocator(), io, tmp.dir, .{ .module = "root", .file = "net/x.zig", .fn_name = "test.x", .line = @intCast(line), .column = 14 }, texts[0], texts[1]);
        }
        return .{ .arena = arena, .tmp = .init(tmp) };
    }

    fn deinit(p: *Package) void {
        p.tmp.deinit(std.testing.io);
        p.arena.deinit();
    }

    fn cleanTmp(tmp: *std.testing.TmpDir, _: Io) void {
        tmp.cleanup();
    }

    /// Runs the program on the package: its exit code and what it said.
    fn go(p: *Package, options: Options) !struct { u8, []const u8 } {
        const a = p.arena.allocator();
        var o = options;
        o.package = try Io.Dir.path.join(a, &.{ ".zig-cache", "tmp", &p.tmp.borrow().sub_path });
        var out: Io.Writer.Allocating = .init(a);
        const code = try run(a, std.testing.io, &out.writer, o);
        return .{ code, out.written() };
    }

    fn file(p: *Package, path: []const u8) ![]const u8 {
        return (try readIn(p.arena.allocator(), std.testing.io, p.tmp.borrow().dir, path)).?;
    }
};

test "listing shows each difference and changes nothing; rejecting drops them" {
    var p: Package = try .init();
    defer p.deinit();
    const code, const said = try p.go(.{});
    try expect.equal(1, code);
    try std.testing.expect(std.mem.find(u8, said, "net/x.zig:3:14 test.x\n    1       - two\n          1 + 2\n") != null);
    try std.testing.expectEqualStrings(Package.source, try p.file("src/net/x.zig"));
    try expect.equal(0, (try p.go(.{ .action = .reject }))[0]);
    try std.testing.expectEqualStrings(Package.source, try p.file("src/net/x.zig"));
    try expect.equal(0, (try p.go(.{}))[0]);
}

test "accepting writes every value in its place, the embedded one in its file" {
    var p: Package = try .init();
    defer p.deinit();
    const code, const said = try p.go(.{ .action = .accept });
    try std.testing.expect(std.mem.endsWith(u8, said, "3 accepted, 0 not\n"));
    try expect.equal(0, code);
    try std.testing.expectEqualStrings(
        \\test "x" {
        \\    try text(@src(),
        \\        \\1
        \\        \\1
        \\    , got);
        \\    try text(@src(), "2", got);
        \\    try text(@src(), @embedFile("three.txt"), got);
        \\}
        \\
    , try p.file("src/net/x.zig"));
    try std.testing.expectEqualStrings("3", try p.file("src/net/three.txt"));
}

test "a source that changed since the test ran is left alone, and says so" {
    var p: Package = try .init();
    defer p.deinit();
    try p.tmp.borrow().dir.writeFile(std.testing.io, .{ .sub_path = "src/net/three.txt", .data = "mine" });
    const code, const said = try p.go(.{ .action = .accept, .only = "x.zig:4" });
    try expect.equal(1, code);
    try std.testing.expect(std.mem.find(u8, said, "not accepted") != null);
    try std.testing.expectEqualStrings("mine", try p.file("src/net/three.txt"));
    try std.testing.expectEqualStrings(Package.source, try p.file("src/net/x.zig"));
}
