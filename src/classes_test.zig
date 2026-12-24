//! The crash states up to a context's classes: the product of what a crash
//! leaves of each file is what the disk could come back in, classes merge
//! only what they name, and a sweep with them passes and fails where the one
//! that recovers every state does.
const std = @import("std");
const t = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown.zig");
const expect = shakedown.expect;
const Source = @import("Source.zig");
const Model = @import("sim/fs/Model.zig");
const ClassedStates = @import("sim/fs/classes.zig").ClassedStates;

const Digests = std.AutoHashMapUnmanaged(u128, void);

/// A disk after a few random calls, barriers among them.
fn drawn(fs: *Model, random: std.Random) !void {
    try fs.write("a", "old");
    try fs.mkdir("d");
    const files = [_][]const u8{ "a", "b", "d/c" };
    // Where time moves a call leaves the times of a file or a directory pending too.
    const moves = random.uintLessThan(u8, 3) == 0;
    // And a barrier may tie the root's own to the names that come after it,
    // which too few of the calls below would come to by themselves.
    if (moves and random.boolean()) {
        fs.at = .fromNanoseconds(1);
        _ = try fs.openOrCreate(0, "b", .default_file, false);
        try fs.flushInode(0, .barrier);
    }
    var steps: u32 = 0;
    while (steps < 8) : (steps += 1) {
        var units: usize = 0;
        for (fs.root.pending.items) |r| units += if (r.op.effect == .write) 2 else 1;
        if (units >= @as(usize, if (moves) 4 else 6)) break;
        if (moves) fs.at = .fromNanoseconds(steps + 1);
        const name = files[random.uintLessThan(usize, files.len)];
        switch (random.uintLessThan(u8, 6)) {
            0, 1 => {
                const id = fs.openOrCreate(0, name, .default_file, false) catch continue;
                _ = fs.put(id, random.uintLessThan(u64, 3), if (random.boolean()) "xy" else "zw") catch continue;
            },
            2 => fs.rename(0, name, 0, files[random.uintLessThan(usize, files.len)], false) catch continue,
            3 => fs.remove(0, name, false) catch continue,
            4 => {
                const id = fs.resolve(0, name, true) catch continue;
                fs.setLength(id, random.uintLessThan(u64, 4)) catch continue;
            },
            else => {
                const id = if (random.uintLessThan(u8, 3) == 0) 0 else fs.resolve(0, name, true) catch continue;
                fs.flushInode(id, if (random.boolean()) .barrier else .writeout) catch continue;
            },
        }
    }
}

/// Whether a barrier orders the root's own times before a name that is pending.
fn tiesRoot(fs: *const Model) bool {
    const pending = fs.root.pending.items;
    for (pending) |times| {
        if (times.ordered == 0 or times.op.effect != .metadata or times.op.effect.metadata.inode != 0) continue;
        for (pending) |name| if (name.op.effect == .entries and times.ordered <= name.op.before) return true;
    }
    return false;
}

/// The digests `states` gives, each once.
fn digests(gpa: std.mem.Allocator, states: anytype) !Digests {
    var found: Digests = .empty;
    errdefer found.deinit(gpa);
    while (try states.next()) |s| {
        s.snap.deinit();
        try t.expect(!(try found.getOrPut(gpa, s.digest)).found_existing);
    }
    try t.expect(!states.bounded);
    return found;
}

fn expectSame(wanted: Digests, found: Digests) !void {
    try expect.equal(wanted.count(), found.count());
    var it = wanted.keyIterator();
    while (it.next()) |digest| try t.expect(found.contains(digest.*));
}

const Alone = struct {
    pub fn class(_: *const @This(), _: []const u8, _: []const u8) !?u64 {
        return null;
    }
};

/// Bytes at `a` are of two classes by their first, those at `d/c` of one, and
/// those at `b` of none.
const Sorted = struct {
    pub fn class(_: *const @This(), path: []const u8, bytes: []const u8) !?u64 {
        if (std.mem.eql(u8, path, "a")) return if (bytes.len > 0 and bytes[0] == 'x') 1 else null;
        if (std.mem.eql(u8, path, "d/c")) return 0;
        try t.expectEqualStrings("b", path);
        return null;
    }
};

/// What stands for each file's bytes in `snap`, found without the iterator.
fn standing(gpa: std.mem.Allocator, snap: Model.Snapshot) !Model.Snapshot.Contents {
    var contents: Model.Snapshot.Contents = .empty;
    errdefer contents.deinit(gpa);
    const sorted: Sorted = .{};
    for (snap.root.entries.items) |e| {
        const n = snap.root.nodes.items[e.inode];
        if (n.kind != .file) continue;
        // Half of one rename and half of the next leave a file at two paths.
        var paths: usize = 0;
        for (snap.root.entries.items) |other| paths += @intFromBool(other.inode == e.inode);
        if (paths > 1) continue;
        var buffer: [16]u8 = undefined;
        const bytes = buffer[0..n.live.read(0, &buffer)];
        const class = try sorted.class(if (e.parent == 0) e.name.bytes else "d/c", bytes) orelse continue;
        var h: Model.Snapshot.Digest = .{};
        h.update("class");
        h.update(std.mem.asBytes(&class));
        try contents.put(gpa, e.inode, h.final());
    }
    return contents;
}

/// `digest`, and which inode each path of `snap` leads to.
fn byInode(snap: Model.Snapshot, digest: u128) u128 {
    const entries = snap.root.entries.items;
    var sum: u128 = 0;
    for (entries) |e| {
        // `d` is as deep as the paths of these disks go.
        const reached = e.parent == 0 or for (entries) |above| {
            if (above.parent == 0 and above.inode == e.parent) break true;
        } else false;
        if (!reached) continue;
        var h: Model.Snapshot.Digest = .{};
        h.update(std.mem.asBytes(&e.parent));
        h.update(std.mem.asBytes(&e.inode));
        h.update(e.name.bytes);
        sum +%= h.final(); // The entries come in any order.
    }
    var h: Model.Snapshot.Digest = .{};
    h.update(std.mem.asBytes(&digest));
    h.update(std.mem.asBytes(&sum));
    return h.final();
}

/// Whether a file of `snap` has two paths.
fn hasLinked(snap: Model.Snapshot) bool {
    const entries = snap.root.entries.items;
    for (entries, 0..) |e, i| for (entries[0..i]) |other| if (e.inode == other.inode) return true;
    return false;
}

test "the states of a context that classes no bytes are every state the disk could come back in" {
    const gpa = t.allocator;
    // What the disks were to have among them, counted so that none is tried in name alone.
    var linked: u32 = 0;
    var timed: u32 = 0;
    var tied: u32 = 0;
    var fewer: u32 = 0;
    for (0..200) |seed| for ([_]Model.Durability{ .strict, .ordered_metadata }) |durability| {
        var source: Source = try .init(gpa, .{ .prng = seed });
        defer source.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const fs = try Model.init(gpa, &source, .{ .sector = 2, .durability = durability });
        defer fs.deinit();
        try drawn(fs, prng.random());
        for (fs.root.pending.items) |r| if (r.op.effect == .metadata) {
            timed += 1;
            break;
        };

        tied += @intFromBool(tiesRoot(fs));

        var wanted: Digests = .empty;
        defer wanted.deinit(gpa);
        var apart: Digests = .empty;
        defer apart.deinit(gpa);
        var merged: Digests = .empty;
        defer merged.deinit(gpa);
        var every = try fs.crashStates(std.math.maxInt(u32));
        defer every.deinit();
        while (try every.next()) |snap| {
            defer snap.deinit();
            const digest = try snap.digest();
            try wanted.put(gpa, digest, {});
            try apart.put(gpa, byInode(snap, digest), {});
            linked += @intFromBool(hasLinked(snap));
            var contents = try standing(gpa, snap);
            defer contents.deinit(gpa);
            try merged.put(gpa, try snap.digestAs(&contents), {});
        }

        const alone: Alone = .{};
        var states: ClassedStates(*const Alone) = try .init(fs, &alone, std.math.maxInt(u32));
        defer states.deinit();
        var found = try digests(gpa, &states);
        defer found.deinit(gpa);
        try expectSame(wanted, found);
        // Two inodes with the same bytes at one path are counted apart.
        try expect.equal(@as(u64, apart.count()), states.unmerged);

        const sorted: Sorted = .{};
        var classed: ClassedStates(*const Sorted) = try .init(fs, &sorted, std.math.maxInt(u32));
        defer classed.deinit();
        var kept = try digests(gpa, &classed);
        defer kept.deinit(gpa);
        try expectSame(merged, kept);
        try expect.equal(states.unmerged, classed.unmerged);
        fewer += @intFromBool(kept.count() < found.count());
    };
    for ([_]u32{ linked, timed, tied, fewer }) |met| try t.expect(met > 0);
}

test "the root's own times are told apart where a barrier ties them to its names" {
    const gpa = t.allocator;
    var source: Source = try .init(gpa, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(gpa, &source, .{ .sector = 2 });
    defer fs.deinit();
    fs.at = .fromNanoseconds(1);
    _ = try fs.openOrCreate(0, "b", .default_file, false);
    try fs.flushInode(0, .barrier);
    _ = try fs.openOrCreate(0, "c", .default_file, false);
    const alone: Alone = .{};
    var states: ClassedStates(*const Alone) = try .init(fs, &alone, 64);
    defer states.deinit();
    var found = try digests(gpa, &states);
    defer found.deinit(gpa);
    // The first name and the root's times, either, both or neither, and the
    // second name once both are there.
    try expect.equal(@as(u32, 5), found.count());
    try expect.equal(@as(u64, 5), states.unmerged);
}

test "a file with two paths, or with a sector that cannot be read, is not classed" {
    const gpa = t.allocator;
    const One = struct {
        pub fn class(_: *const @This(), _: []const u8, _: []const u8) !?u64 {
            return 0;
        }
    };
    const Damage = enum { none, linked, unreadable };
    for ([_]Damage{ .none, .linked, .unreadable }) |damage| {
        var source: Source = try .init(gpa, .{ .prng = 0 });
        defer source.deinit();
        const fs = try Model.init(gpa, &source, .{ .sector = 2 });
        defer fs.deinit();
        try fs.write("a", "oldold");
        if (damage == .linked) try fs.link(try fs.resolve(0, "a", true), 0, "b");
        try fs.flushInode(0, .full);
        if (damage == .unreadable) try fs.failReads("a", 4, 2);
        _ = try fs.put(try fs.resolve(0, "a", true), 0, "new!");
        const one: One = .{};
        var states: ClassedStates(*const One) = try .init(fs, &one, 64);
        defer states.deinit();
        var found = try digests(gpa, &states);
        defer found.deinit(gpa);
        try expect.equal(@as(u32, if (damage == .none) 1 else 4), found.count());
        try expect.equal(@as(u64, 4), states.unmerged);
    }
}

test "a tree in which a bad sector was written again is one of its own, though its bytes are the same" {
    const gpa = t.allocator;
    var source: Source = try .init(gpa, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(gpa, &source, .{ .sector = 2 });
    defer fs.deinit();
    try fs.write("a", "okok");
    try fs.failReads("a", 0, 2);
    const id = try fs.resolve(0, "a", true);
    _ = try fs.put(id, 0, "ok");
    try fs.flushInode(id, .barrier);
    // The name waits for the write, so what they leave is one group's.
    _ = try fs.openOrCreate(0, "repaired", .default_file, true);

    var wanted: Digests = .empty;
    defer wanted.deinit(gpa);
    var every = try fs.crashStates(64);
    defer every.deinit();
    while (try every.next()) |snap| {
        defer snap.deinit();
        try wanted.put(gpa, try snap.digest(), {});
    }
    try expect.equal(@as(u32, 3), wanted.count());
    const alone: Alone = .{};
    var states: ClassedStates(*const Alone) = try .init(fs, &alone, 64);
    defer states.deinit();
    var found = try digests(gpa, &states);
    defer found.deinit(gpa);
    try expectSame(wanted, found);
}

/// A disk with one write pending, of so many sectors, whose file is of one
/// class whatever it holds.
const Rewritten = struct {
    fs: *Model = undefined,
    source: Source = undefined,

    pub fn class(_: *const Rewritten, _: []const u8, _: []const u8) !?u64 {
        return 0;
    }
    fn setUp(s: *Rewritten, gpa: std.mem.Allocator, sectors: u32) !void {
        s.source = try .init(gpa, .{ .prng = 0 });
        errdefer s.source.deinit();
        s.fs = try Model.init(gpa, &s.source, .{});
        errdefer s.fs.deinit();
        try s.fs.write("index", "");
        var bytes: [16 * 512]u8 = undefined;
        for (&bytes, 0..) |*b, i| b.* = @intCast(1 + i / 512);
        _ = try s.fs.put(try s.fs.resolve(0, "index", true), 0, bytes[0 .. sectors * 512]);
    }
    fn deinit(s: *Rewritten) void {
        s.fs.deinit();
        s.source.deinit();
    }
};

test "outcomes of one class are not held, however many there are" {
    const sectors = 12;
    var counting: shakedown.alloc.Counting = .init(t.allocator);
    const gpa = counting.allocator();
    var ctx: Rewritten = .{};
    try ctx.setUp(gpa, sectors);
    defer ctx.deinit();
    var states: ClassedStates(*const Rewritten) = try .init(ctx.fs, &ctx, 257);
    defer states.deinit();
    var found = try digests(gpa, &states);
    defer found.deinit(gpa);
    try expect.equal(@as(u32, 1), found.count());
    try expect.equal(@as(u64, 1 << sectors), states.unmerged);
    // Each has a page of its own: all of them at once are past this.
    try t.expect(counting.peak_bytes < (1 << sectors) * 4096);
}

/// As many states as asked for, a power of two: every one that a crash may
/// leave of one write.
const Enumerated = struct {
    ctx: Rewritten = .{},

    pub fn setUp(s: *Enumerated, gpa: std.mem.Allocator, n: usize) !void {
        try s.ctx.setUp(gpa, std.math.log2_int(usize, n));
    }
    pub fn run(s: *Enumerated, _: std.mem.Allocator) !void {
        var states = try s.ctx.fs.crashStates(std.math.maxInt(u32));
        defer states.deinit();
        while (try states.next()) |snap| snap.deinit();
    }
    pub fn tearDown(s: *Enumerated, _: std.mem.Allocator) void {
        s.ctx.deinit();
    }
};

test "the states of a crash cost in proportion to their number" {
    var ctx: Enumerated = .{};
    _ = try shakedown.expectGrowth(t.allocator, t.io, &ctx, .{ .n = 1 << 9, .samples = 2, .max_doublings = 0 });
}

/// A log of numbered lines beside an index of it that says how long the log
/// was and whether that much was synced, with a check byte. An open believes
/// an index that is whole and of the log's length, and one that says synced
/// without reading the log; any other it makes again.
const Indexed = struct {
    mistake: Mistake = .none,
    fs: *shakedown.Sim.Fs = undefined,
    /// The lines `run` has been told are on the disk.
    acknowledged: usize = 0,
    /// Lines that may be gone though they were: a cut has begun.
    cut: bool = false,

    const Mistake = enum {
        none,
        /// The log is cut before its index is removed, and no sync covers the removal.
        cut_first,
        /// The index says its log was synced, and it was not.
        unsynced,
    };
    const line_len = 4;
    const seal_len = 6;

    fn seal(length: u8, synced: bool, chain: u8) [seal_len]u8 {
        const body = [_]u8{ 'i', length, @intFromBool(synced), chain, 'x' };
        return body ++ [_]u8{sum(&body)};
    }
    fn sum(bytes: []const u8) u8 {
        var total: u8 = 0x5a;
        for (bytes) |b| total = std.math.rotl(u8, total, 1) ^ b;
        return total;
    }
    fn believed(bytes: []const u8) bool {
        return bytes.len == seal_len and bytes[0] == 'i' and sum(bytes[0 .. seal_len - 1]) == bytes[seal_len - 1];
    }
    fn line(n: usize, version: u8) [line_len]u8 {
        return .{ 'l', '0' + @as(u8, @intCast(n)), version, '\n' }; // safe: a run writes fewer than ten lines.
    }

    pub fn setUp(s: *@This(), sim: *shakedown.Sim) !void {
        s.fs = sim.fs();
        s.acknowledged = 0;
        s.cut = false;
        try sim.fs().write("log", "");
    }
    pub fn run(s: *@This(), io: Io) !void {
        const cwd = Io.Dir.cwd();
        const log = try cwd.createFile(io, "log", .{ .read = true, .truncate = false });
        defer log.close(io);
        for (0..3) |n| try log.writePositionalAll(io, &line(n, 'a'), n * line_len);
        if (s.mistake != .unsynced) try log.sync(io);
        if (s.mistake != .unsynced) s.acknowledged = 3;
        try writeIndex(io, 3 * line_len, true, 'a');
        if (s.mistake == .unsynced) return;
        // A cut to one line and two others in place of those it took: the
        // index of the first three describes a log as long as this one.
        s.cut = true;
        if (s.mistake != .cut_first) try s.dropIndex(io, true);
        try log.setLength(io, line_len);
        try log.sync(io);
        if (s.mistake == .cut_first) try s.dropIndex(io, false);
        s.acknowledged = 1;
        for (1..3) |n| try log.writePositionalAll(io, &line(n, 'b'), n * line_len);
        try log.sync(io);
        s.cut = false;
        s.acknowledged = 3;
        try writeIndex(io, 3 * line_len, true, 'b');
    }
    /// No sync: an index is made again when it is not believed.
    fn writeIndex(io: Io, length: u8, synced: bool, chain: u8) !void {
        const file = try Io.Dir.cwd().createFile(io, "log.index", .{ .truncate = true });
        defer file.close(io);
        const bytes = seal(length, synced, chain);
        try file.writePositionalAll(io, bytes[0..3], 0);
        try file.writePositionalAll(io, bytes[3..], 3);
    }
    fn dropIndex(s: *@This(), io: Io, synced: bool) !void {
        const cwd = Io.Dir.cwd();
        try cwd.deleteFile(io, "log.index");
        if (!synced) return;
        try s.fs.flushDir(cwd.handle, .full);
    }

    pub fn recover(_: *@This(), io: Io, gpa: std.mem.Allocator) !void {
        const cwd = Io.Dir.cwd();
        const log = try cwd.readFileAlloc(io, "log", gpa, .limited(64));
        defer gpa.free(log);
        const index: ?[]u8 = cwd.readFileAlloc(io, "log.index", gpa, .limited(64)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        defer if (index) |bytes| gpa.free(bytes);
        if (index) |bytes| if (believed(bytes) and bytes[1] == log.len and bytes[2] == 1) return;
        const whole = wholeLines(log);
        const file = try cwd.createFile(io, "log", .{ .truncate = false });
        defer file.close(io);
        try file.setLength(io, whole * line_len);
        try file.sync(io);
        const chain: u8 = if (whole == 0) 0 else log[(whole - 1) * line_len + 2];
        try writeIndex(io, @intCast(whole * line_len), true, chain); // safe: the log is at most three lines.
    }
    fn wholeLines(log: []const u8) usize {
        var n: usize = 0;
        while ((n + 1) * line_len <= log.len) : (n += 1) {
            const at = log[n * line_len ..][0..line_len];
            if (at[0] != 'l' or at[1] != '0' + n or at[3] != '\n') break;
        }
        return n;
    }

    pub fn check(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
        const cwd = Io.Dir.cwd();
        const log = try cwd.readFileAlloc(io, "log", gpa, .limited(64));
        defer gpa.free(log);
        const whole = wholeLines(log);
        if (whole * line_len != log.len) return error.HoleInLog;
        const kept = if (s.cut) @min(s.acknowledged, 1) else s.acknowledged;
        if (whole < kept) return error.LineLost;
        const index = try cwd.readFileAlloc(io, "log.index", gpa, .limited(64));
        defer gpa.free(index);
        if (!believed(index) or index[1] != log.len) return error.IndexNotMade;
        // What a lookup by the index would answer the last line is.
        if (whole > 0 and index[3] != log[log.len - 2]) return error.IndexOfOtherLines;
    }
};

/// `Indexed`, all it refuses one class.
const Classed = struct {
    under: Indexed = .{},

    pub fn setUp(s: *@This(), sim: *shakedown.Sim) !void {
        try s.under.setUp(sim);
    }
    pub fn run(s: *@This(), io: Io) !void {
        try s.under.run(io);
    }
    pub fn recover(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
        try s.under.recover(io, gpa);
    }
    pub fn check(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
        try s.under.check(io, gpa);
    }
    pub fn class(_: *const @This(), path: []const u8, bytes: []const u8) !?u64 {
        if (!std.mem.eql(u8, path, "log.index")) return null;
        return if (Indexed.believed(bytes)) null else 0;
    }
};

const sweep: shakedown.EveryCrashOptions = .{ .sim = .{ .watchdog = null, .fs = .{ .sector = 4 } }, .max_states = 4096 };

/// What a crash before call `point + 1` comes to, worked out from the calls. A
/// close is two of them: it wakes who waits for the file's lock.
fn verdict(mistake: Indexed.Mistake, point: u64) ?anyerror {
    return switch (mistake) {
        .none => null,
        // Calls 14 and 15 write the two lines and 16 syncs them; the index of
        // the lines before is back wherever its removal, call 13, is lost.
        .cut_first => switch (point) {
            0...14 => null,
            // It is believed over the second line alone, before both.
            15 => error.HoleInLog,
            else => error.IndexOfOtherLines,
        },
        // The index is whole once call 7 has written its end.
        .unsynced => if (point < 7) null else error.HoleInLog,
    };
}

test "a sweep with classes passes and fails at the crash points the sweep of every state does" {
    for ([_]Indexed.Mistake{ .none, .cut_first, .unsynced }) |mistake| {
        var counted: Indexed = .{ .mistake = mistake };
        // The first point is before the first call; the last is after the run returned.
        const points = try stepsOf(&counted) + 1;
        try expect.equal(@as(u32, switch (mistake) {
            .none => 25,
            .cut_first => 24,
            .unsynced => 12,
        }), points);
        var unmerged: u64 = 0;
        var merged: u64 = 0;
        for (0..points) |point| {
            var every_report: shakedown.EveryFaultReport = .{};
            defer every_report.deinit();
            var classed_report: shakedown.EveryFaultReport = .{};
            defer classed_report.deinit();
            var one = sweep;
            one.shard = .{ .index = @intCast(point), .count = points };
            var every: Indexed = .{ .mistake = mistake };
            var classed: Classed = .{ .under = .{ .mistake = mistake } };
            one.diagnostics = &every_report;
            const a = shakedown.everyCrash(t.allocator, &every, one);
            one.diagnostics = &classed_report;
            const b = shakedown.everyCrash(t.allocator, &classed, one);
            if (verdict(mistake, point)) |wanted| {
                try expect.failure(error.CheckFailed, a);
                try expect.failure(error.CheckFailed, b);
                for ([_]*const shakedown.EveryFaultReport{ &every_report, &classed_report }) |report| {
                    try expect.equal(wanted, report.failure.?.err);
                    const at: ?u64 = if (report.failure.?.injected) |injected| injected.step else null;
                    try expect.equal(@as(?u64, if (point + 1 < points) point + 1 else null), at);
                }
                continue;
            }
            const report = try a;
            const with = try b;
            try expect.equal(@as(u64, points), report.steps + 1);
            try expect.equal(@as(u64, 0), report.bounded);
            try expect.equal(@as(u64, 0), with.bounded);
            // The clean run is one of `runs`. No point that passes leaves two
            // files of the same bytes for one path, which `unmerged` tells apart.
            try expect.equal(report.runs - 1, with.unmerged);
            try expect.equal(with.runs - 1, with.classed);
            unmerged += with.unmerged;
            merged += with.classed;
        }
        // By hand, each point's: the first lines and their sync, their index,
        // its removal and the cut and the other lines, and the index of those.
        // An index is not there, refused or whole.
        if (mistake == .none) {
            const lines = 1 + 1 + 2 + 4 + 8 + 1;
            const cut = 1 + 2 + 1 + 2 + 4 + 1;
            try expect.equal(@as(u64, lines + (2 + 3 + 4 * 9) + cut + (2 + 3 + 5 * 9)), unmerged);
            try expect.equal(@as(u64, lines + (2 + 2 + 4 * 3) + cut + (2 + 2 + 5 * 3)), merged);
        }
    }
}

test "a sweep with classes and promises counts every point's states, and those past the bound" {
    const Promised = struct {
        under: Classed = .{},
        pub fn setUp(s: *@This(), sim: *shakedown.Sim) !void {
            try s.under.setUp(sim);
        }
        pub fn run(s: *@This(), io: Io) !void {
            try s.under.run(io);
        }
        pub fn recover(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
            try s.under.recover(io, gpa);
        }
        pub fn check(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
            try s.under.check(io, gpa);
        }
        pub fn class(s: *const @This(), path: []const u8, bytes: []const u8) !?u64 {
            return s.under.class(path, bytes);
        }
        pub fn promised(s: *const @This()) u64 {
            return s.under.under.acknowledged * 2 + @intFromBool(s.under.under.cut);
        }
    };
    var ctx: Promised = .{};
    const report = try shakedown.everyCrash(t.allocator, &ctx, sweep);
    // As the sweep of each point by itself counts them.
    try expect.equal(@as(u64, 119), report.unmerged);
    try expect.equal(@as(u64, 63), report.classed);
    try expect.equal(report.classed, report.runs - 1 + report.repeated);
    try t.expect(report.repeated > 0);
    try expect.equal(@as(u64, 0), report.bounded);

    var faulty: Promised = .{ .under = .{ .under = .{ .mistake = .cut_first } } };
    try expectFound(&faulty, sweep, error.HoleInLog, 16);

    // Twelve points have more than two states.
    var two = sweep;
    two.max_states = 2;
    var short: Classed = .{};
    try expect.equal(@as(u64, 12), (try shakedown.everyCrash(t.allocator, &short, two)).bounded);
}

/// The calls a clean run of `ctx` makes.
fn stepsOf(ctx: *Indexed) !u32 {
    const sim = try shakedown.Sim.init(t.allocator, sweep.sim);
    defer sim.deinit();
    try ctx.setUp(sim);
    const Root = struct {
        fn run(io: Io, s: *Indexed) !void {
            try s.run(io);
        }
    };
    try expect.equal(.finished, std.meta.activeTag(sim.run(Root.run, .{ sim.io(), ctx })));
    return @intCast(sim.steps()); // safe: a run is a few dozen calls.
}

test "a sweep with classes finds an index of the lines a cut took, back beside those written since" {
    var ctx: Classed = .{ .under = .{ .mistake = .cut_first } };
    // Before the new lines' sync one of them alone may be there, under an
    // index that is believed; that is found first.
    try expectFound(&ctx, sweep, error.HoleInLog, 16);
    // After it they all are, and what is wrong is the index alone.
    var synced = sweep;
    synced.shard = .{ .index = 16, .count = 24 };
    try expectFound(&ctx, synced, error.IndexOfOtherLines, 17);
}

test "a sweep with classes finds an index that says its log was synced when it was not" {
    var ctx: Classed = .{ .under = .{ .mistake = .unsynced } };
    try expectFound(&ctx, sweep, error.HoleInLog, 8);
}

/// Sweeps `ctx`, which must fail as `wanted` first at the crash before call `step`.
fn expectFound(ctx: anytype, options: shakedown.EveryCrashOptions, wanted: anyerror, step: u64) !void {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var told = options;
    told.diagnostics = &report;
    try expect.failure(error.CheckFailed, shakedown.everyCrash(t.allocator, ctx, told));
    try expect.equal(wanted, report.failure.?.err);
    try expect.equal(step, report.failure.?.injected.?.step);
}

test "an error from the class function fails the sweep at its crash point" {
    const Erring = struct {
        under: Indexed = .{},
        pub fn setUp(s: *@This(), sim: *shakedown.Sim) !void {
            try s.under.setUp(sim);
        }
        pub fn run(s: *@This(), io: Io) !void {
            try s.under.run(io);
        }
        pub fn recover(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
            try s.under.recover(io, gpa);
        }
        pub fn check(s: *@This(), io: Io, gpa: std.mem.Allocator) !void {
            try s.under.check(io, gpa);
        }
        pub fn class(_: *const @This(), path: []const u8, bytes: []const u8) !?u64 {
            if (!std.mem.eql(u8, path, "log.index")) return null;
            return if (Indexed.believed(bytes)) error.CannotTell else 0;
        }
    };
    var ctx: Erring = .{};
    // The index is whole on some disk once its second write, call 8, is made.
    try expectFound(&ctx, sweep, error.CannotTell, 9);
}
