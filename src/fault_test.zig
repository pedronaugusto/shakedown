//! `FaultIo` from outside: transparent with no plan, every fault kind on
//! the calls it applies to, paths, traces, allocation and seams.
const builtin = @import("builtin");
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const testing = std.testing;
const shakedown = @import("shakedown.zig");
const FaultIo = shakedown.FaultIo;
const IoPlan = shakedown.IoPlan;

/// A small piece of file work: create, write, sync, rename, read back,
/// list, delete. Returns what it read.
fn fileWork(io: Io, dir: Io.Dir, out: []u8) ![]const u8 {
    var file = try dir.createFile(io, "work.tmp", .{ .read = true });
    try file.writePositionalAll(io, "hello, faults", 0);
    try file.sync(io);
    file.close(io);
    try dir.rename("work.tmp", dir, "work.txt", io);
    const read = try dir.readFile(io, "work.txt", out);
    var listed: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| listed += 1;
    if (listed != 1) return error.Unexpected;
    try dir.deleteFile(io, "work.txt");
    return read;
}

test "with no plan, FaultIo does what its base does and counts every call" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var plain: [64]u8 = undefined;
    const expected = try fileWork(testing.io, tmp.dir, &plain);

    inline for (.{ .off, .all }) |mode| {
        const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = mode });
        defer fio.deinit();
        var through: [64]u8 = undefined;
        try testing.expectEqualStrings(expected, try fileWork(fio.io(), tmp.dir, &through));
        try expect.equal(@as(u64, 1), fio.count(.dirCreateFile));
        try expect.equal(@as(u64, 1), fio.count(.fileSync));
        try expect.equal(@as(u64, 1), fio.count(.dirRename));
        try expect.equal(@as(u64, 1), fio.count(.dirDeleteFile));
        try testing.expect(fio.count(.fileClose) >= 2);
        try testing.expect(fio.steps().peek() >= 8);
        const traced_calls: u64 = if (mode == .off) 0 else fio.steps().peek();
        try expect.equal(traced_calls, fio.trace().len());
    }
}

fn expectFails(comptime call: shakedown.IoCall, err: anyerror, work: anytype) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const plan = [_]IoPlan.Entry{.{ .at = .{ .nth = .{ .call = call, .n = 1 } }, .fault = .{ .fail = err } }};
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    var out: [64]u8 = undefined;
    try expect.failure(err, work(fio.io(), tmp.dir, &out));
    try expect.equal(@as(usize, 1), fio.fired().len);
    const last = fio.trace().records()[fio.trace().records().len - 1].event;
    try expect.equal(call, last.call);
    try expect.equal(shakedown.IoFault.Tag.fail, last.fault.?);
}

test "fail returns the error at the call it names, on slots and operations" {
    try expectFails(.dirCreateFile, error.AccessDenied, fileWork);
    try expectFails(.fileWritePositional, error.NoSpaceLeft, fileWork);
    try expectFails(.fileSync, error.InputOutput, fileWork);
    try expectFails(.dirRename, error.AccessDenied, fileWork);
    try expectFails(.dirRead, error.SystemResources, fileWork);
}

test "a planned cancel that cannot be held for memory is counted as not made, never passed over" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const fio = try FaultIo.init(failing.allocator(), testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .cancel },
    } });
    defer fio.deinit();
    // From here every allocation fails: the cancel cannot be held.
    failing.fail_index = failing.alloc_index;
    try expect.equal(@as(u32, 0), fio.faultsNotMade());
    _ = Io.Dir.cwd().statFile(fio.io(), ".", .{}) catch |err| try testing.expect(err != error.Canceled);
    try expect.equal(@as(u32, 1), fio.faultsNotMade());
}

test "a fault outside the call's error set, or one that cannot apply, is refused" {
    const io = testing.io;
    const gpa = testing.allocator;
    try expect.failure(error.FaultNotInErrorSet, FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = error.NoSpaceLeft } },
    } }));
    try expect.failure(error.FaultNotApplicable, FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .futexWaitUncancelable, .n = 1 } }, .fault = .cancel },
    } }));
    try expect.failure(error.FaultNotApplicable, FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileSync, .n = 1 } }, .fault = .{ .short = 1 } },
    } }));
    try expect.failure(error.FaultNotApplicable, FaultIo.init(gpa, io, .{ .plan = &.{
        .{ .at = .{ .step = 3 }, .fault = .crash },
    } }));
    const fio = try FaultIo.init(gpa, io, .{});
    defer fio.deinit();
    try expect.failure(error.FaultNotInErrorSet, fio.setPlan(&.{
        .{ .at = .{ .nth = .{ .call = .now, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
    }));
}

test "short reads and writes move at most n bytes, and short(0) moves none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "0123456789abcdef" });
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .short = 5 } },
        .{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .{ .short = 0 } },
        .{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 2 } }, .fault = .{ .short = 7 } },
    };
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.openFile(io, "data", .{ .mode = .read_write });
    defer file.close(io);
    var b: [12]u8 = undefined;
    // One buffer: Windows reads only the first of several, short or not.
    try expect.equal(@as(usize, 5), try file.readPositional(io, &.{&b}, 0));
    try testing.expectEqualStrings("01234", b[0..5]);
    try expect.equal(@as(usize, 12), try file.readPositional(io, &.{&b}, 4));
    try expect.equal(@as(usize, 0), try file.writePositional(io, &.{"moves nothing"}, 0));
    // Ten bytes cut to seven. One buffer: Windows writes only the first of
    // several; the cutting of headers, buffers and splats is tested in
    // FaultIo.zig.
    try expect.equal(@as(usize, 7), try file.writePositional(io, &.{"HDabcdxxxx"}, 0));
    var check: [16]u8 = undefined;
    _ = try tmp.dir.readFile(testing.io, "data", &check);
    try testing.expectEqualStrings("HDabcdx789abcdef", &check);
    const records = fio.trace().records();
    try expect.equal(@as(u64, 5), records[1].event.outcome.ok);
}

fn writeStreaming(io: Io, file: Io.File, bytes: []const u8) !usize {
    var data = [_][]const u8{bytes};
    return (try io.operate(.{ .file_write_streaming = .{ .file = file, .data = &data } })).file_write_streaming;
}

fn readStreaming(io: Io, file: Io.File, buffer: []u8) !usize {
    var data = [_][]u8{buffer};
    return (try io.operate(.{ .file_read_streaming = .{ .file = file, .data = &data } })).file_read_streaming;
}

test "a faulted positional read is an error, never the end of the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "0123456789" });
    // A positional read that moves nothing is the end of the file: short(0)
    // there would fake one, so it is refused.
    try expect.failure(error.FaultNotApplicable, FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .short = 0 } },
    } }));
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 2 } }, .fault = .{ .short = 1 } },
    };
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.openFile(io, "data", .{});
    defer file.close(io);
    var b: [16]u8 = undefined;
    try expect.failure(error.InputOutput, file.readPositional(io, &.{&b}, 0));
    try expect.equal(@as(usize, 1), try file.readPositional(io, &.{&b}, 0));
    // Unfaulted: the bytes there, then the real end of the file.
    try expect.equal(@as(usize, 10), try file.readPositional(io, &.{&b}, 0));
    try testing.expectEqualStrings("0123456789", b[0..10]);
    try expect.equal(@as(usize, 0), try file.readPositional(io, &.{&b}, 10));
}

test "operations are faulted one by one through operate" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "streaming bytes" });
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .{ .short = 0 } },
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 2 } }, .fault = .{ .short = 3 } },
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 3 } }, .fault = .{ .fail = error.InputOutput } },
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 4 } }, .fault = .cancel },
    };
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.openFile(io, "data", .{});
    defer file.close(io);
    var buffer: [32]u8 = undefined;
    // A streaming read that moves nothing is not the end of the stream.
    try expect.equal(@as(usize, 0), try readStreaming(io, file, &buffer));
    try expect.equal(@as(usize, 3), try readStreaming(io, file, &buffer));
    try testing.expectEqualStrings("str", buffer[0..3]);
    try expect.failure(error.InputOutput, readStreaming(io, file, &buffer));
    try expect.failure(error.Canceled, readStreaming(io, file, &buffer));
    try expect.equal(@as(usize, 12), try readStreaming(io, file, &buffer));
    try expect.equal(@as(u64, 5), fio.count(.file_read_streaming));
}

test "over std's Io.failing, which has no cancelation, a plan's faults and cancels land and the rest is the base's" {
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } },
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel },
    };
    const fio = try FaultIo.init(testing.allocator, Io.failing, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    const io = fio.io();
    const cwd = Io.Dir.cwd();
    try expect.failure(error.AccessDenied, cwd.openFile(io, "any", .{}));
    try expect.failure(error.FileNotFound, cwd.openFile(io, "any", .{}));
    try expect.failure(error.Canceled, io.sleep(.fromSeconds(60), .awake));
    try io.sleep(.fromSeconds(60), .awake);
    try expect.equal(@as(usize, 4), fio.trace().records().len);
}

test "cancel lands at a cancelation point, and a concurrent call can be refused" {
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel },
        .{ .at = .{ .nth = .{ .call = .concurrent, .n = 1 } }, .fault = .{ .fail = error.ConcurrencyUnavailable } },
    };
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan });
    defer fio.deinit();
    const io = fio.io();
    try expect.failure(error.Canceled, io.sleep(.fromSeconds(60), .awake));
    try expect.failure(error.ConcurrencyUnavailable, io.concurrent(Io.sleep, .{ io, .zero, .awake }));
    var task = try io.concurrent(Io.sleep, .{ io, .zero, .awake });
    try task.await(io);
    try expect.equal(@as(u64, 2), fio.count(.concurrent));
}

/// A stat whose result is not kept. A task's result aligned past 8 bytes, as
/// `File.Stat` is, overruns its allocation in 0.17's `Threaded`, so the
/// tasks here return nothing.
fn statFile(io: Io, file: Io.File) Io.File.StatError!void {
    _ = try file.stat(io);
}

test "a delay sleeps on the base, which a Clock makes virtual" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    const plan = [_]IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .fileStat, .n = 1 } }, .fault = .{ .delay = .fromSeconds(30) } }};
    const fio = try FaultIo.init(testing.allocator, clock.io(), .{ .plan = &plan });
    defer fio.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Readable: Windows will not stat a file opened only for writing.
    const file = try tmp.dir.createFile(testing.io, "f", .{ .read = true });
    defer file.close(testing.io);
    var task = try fio.io().concurrent(statFile, .{ fio.io(), file });
    try clock.awaitArmed(1, .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } });
    try expect.equal(@as(?Io.Duration, .fromSeconds(30)), clock.advanceToNext());
    _ = try task.await(fio.io());
}

const Probe = struct {
    calls: u32 = 0,
    hook: shakedown.Hook = .{ .run = hit },
    fn hit(hook: *shakedown.Hook, io: Io) void {
        const p: *Probe = @fieldParentPtr("hook", hook);
        p.calls += 1;
        _ = Io.Timestamp.now(io, .awake);
    }
};

test "a callback runs at its point, on the base, then the call is made" {
    var probe: Probe = .{};
    const plan = [_]IoPlan.Entry{.{
        .at = .{ .nth = .{ .call = .dirCreateFile, .n = 1, .path = .{ .suffix = ".lock" } } },
        .fault = .{ .call = .{ .hook = &probe.hook } },
        .times = 0,
    }};
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan });
    defer fio.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = fio.io();
    (try tmp.dir.createFile(io, "a.lock", .{})).close(io);
    (try tmp.dir.createFile(io, "b.txt", .{})).close(io);
    (try tmp.dir.createFile(io, "c.lock", .{})).close(io);
    try expect.equal(@as(u32, 2), probe.calls);
    // The callback's own call went to the base: nothing here counted it.
    try expect.equal(@as(u64, 0), fio.count(.now));
}

test "paths follow opened directories, created files and renames" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .fileSync, .n = 1, .path = .{ .exact = "repo/objects/pack.idx" } } }, .fault = .{ .fail = error.InputOutput } },
        .{ .at = .{ .nth = .{ .call = .dirRename, .n = 1, .path = .{ .suffix = "/HEAD" } } }, .fault = .{ .fail = error.AccessDenied } },
    };
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    const io = fio.io();
    try tmp.dir.createDirPath(testing.io, "repo/objects");
    var repo = try tmp.dir.openDir(io, "repo", .{});
    defer repo.close(io);
    var objects = try repo.openDir(io, "objects", .{});
    defer objects.close(io);
    const other = try objects.createFile(io, "other.idx", .{});
    try other.sync(io);
    other.close(io);
    const idx = try objects.createFile(io, "pack.idx", .{});
    try expect.failure(error.InputOutput, idx.sync(io));
    idx.close(io);
    (try repo.createFile(io, "HEAD.lock", .{})).close(io);
    try expect.failure(error.AccessDenied, repo.rename("HEAD.lock", repo, "HEAD", io));
    var saw_path = false;
    for (fio.trace().records()) |r| {
        if (r.event.call == .fileClose) {
            if (r.event.subject.path) |p| saw_path = saw_path or std.mem.eql(u8, p, "repo/objects/other.idx");
        }
    }
    try testing.expect(saw_path);
}

fn traced(gpa: std.mem.Allocator, dir: Io.Dir) !u64 {
    const fio = try FaultIo.init(gpa, testing.io, .{ .trace = .{ .last = 8 }, .random_seed = 7 });
    defer fio.deinit();
    var out: [64]u8 = undefined;
    _ = try fileWork(fio.io(), dir, &out);
    var bytes: [8]u8 = undefined;
    fio.io().random(&bytes);
    return fio.trace().hash();
}

test "one task's trace hash is the same run after run" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const first = try traced(testing.allocator, tmp.dir);
    for (0..100) |_| try expect.equal(first, try traced(testing.allocator, tmp.dir));
}

test "seeded randomness repeats, and differs between seeds" {
    var draws: [3][16]u8 = undefined;
    for (&draws, [_]u64{ 1, 1, 2 }) |*d, seed| {
        const fio = try FaultIo.init(testing.allocator, testing.io, .{ .random_seed = seed });
        defer fio.deinit();
        fio.io().random(d[0..8]);
        try fio.io().randomSecure(d[8..]);
    }
    try expect.equalSlices(u8, &draws[0], &draws[1]);
    try testing.expect(!std.mem.eql(u8, &draws[0], &draws[2]));
}

test "a seeded draw of any length is the start of a longer one" {
    var long: [64]u8 = undefined;
    {
        const fio = try FaultIo.init(testing.allocator, testing.io, .{ .random_seed = 3 });
        defer fio.deinit();
        fio.io().random(&long);
    }
    for ([_]usize{ 1, 7, 8, 9, 13, 63 }) |len| {
        const fio = try FaultIo.init(testing.allocator, testing.io, .{ .random_seed = 3 });
        defer fio.deinit();
        var short: [64]u8 = undefined;
        fio.io().random(short[0..len]);
        try expect.equalSlices(u8, long[0..len], short[0..len]);
    }
    // Not one byte repeated over the whole draw: every byte was filled.
    var seen: std.bit_set.Static(256) = .empty;
    for (long) |b| seen.set(b);
    try testing.expect(seen.count() > 32);
}

test "allocations go through the same plan, trace and counts" {
    const plan = [_]IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .alloc, .n = 3 } }, .fault = .{ .fail = error.OutOfMemory } }};
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    const gpa = try fio.allocator(testing.allocator);
    const a = try gpa.alloc(u8, 10);
    defer gpa.free(a);
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    try expect.failure(error.OutOfMemory, gpa.alloc(u8, 10));
    try expect.equal(@as(u64, 3), fio.count(.alloc));
    const last = fio.trace().records()[fio.trace().records().len - 1].event;
    try expect.equal(shakedown.IoCall.alloc, last.call);
    try expect.equal(@as(anyerror, error.OutOfMemory), last.outcome.err);
}

test "a resize or remap is refused without asking the child, so a growth is the same in every run" {
    // A child that would do both in place: a fixed buffer grows and shrinks
    // its last block where it lies.
    var buffer: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var counting: shakedown.alloc.Counting = .init(fixed.allocator());
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = .all });
    defer fio.deinit();
    const gpa = try fio.allocator(counting.allocator());
    var block = try gpa.alloc(u8, 79);
    // Asked directly, the child grows it and gives the growth back.
    try testing.expect(fixed.allocator().resize(block, 100));
    try testing.expect(fixed.allocator().resize(block.ptr[0..100], 79));
    // Through the shim, shrinking and growing in place are both refused; the
    // child is asked neither.
    try testing.expect(!gpa.resize(block, 64));
    try testing.expect(gpa.remap(block, 188) == null);
    try expect.equal(@as(u64, 0), counting.resizes + counting.remaps);
    // A growth is then an allocation, a copy and a free.
    block = try gpa.realloc(block, 188);
    defer gpa.free(block);
    try expect.equal(@as(usize, 188), block.len);
    try expect.equal(@as(u64, 2), counting.allocations);
    // Each refusal took its step and is in the trace, as a refusal no fault made.
    try expect.equal(@as(u64, 1), fio.count(.resize));
    try expect.equal(@as(u64, 2), fio.count(.remap));
    var refusals: usize = 0;
    for (fio.trace().records()) |r| {
        if (r.event.call != .resize and r.event.call != .remap) continue;
        try expect.equal(@as(anyerror, error.OutOfMemory), r.event.outcome.err);
        try testing.expect(r.event.fault == null);
        refusals += 1;
    }
    try expect.equal(@as(usize, 3), refusals);
}

test "allocator is one shim per child, and refuses with OutOfMemory when it cannot make one" {
    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    const fio = try FaultIo.init(counting.allocator(), testing.io, .{});
    defer fio.deinit();
    const first = try fio.allocator(testing.allocator);
    const made = counting.allocations;
    // Asking again for the same child, in a loop, makes nothing new.
    for (0..100) |_| {
        const again = try fio.allocator(testing.allocator);
        try testing.expect(again.ptr == first.ptr and again.vtable == first.vtable);
    }
    try expect.equal(made, counting.allocations);
    // Another child is another shim.
    var other: shakedown.alloc.Counting = .init(testing.allocator);
    const second = try fio.allocator(other.allocator());
    try testing.expect(second.ptr != first.ptr);
    const bytes = try second.alloc(u8, 4);
    second.free(bytes);
    try expect.equal(@as(u64, 1), other.allocations);

    // With nothing left to allocate from, the shim is refused, not a panic.
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const tight = try FaultIo.init(failing.allocator(), testing.io, .{});
    defer tight.deinit();
    failing.fail_index = failing.alloc_index;
    try expect.failure(error.OutOfMemory, tight.allocator(testing.allocator));
}

const Raw = enum { barrier, rename_noreplace };

test "a seam's calls share the step sequence and the plan" {
    const plan = [_]IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .foreign, .n = 2 } }, .fault = .{ .fail = error.InputOutput } }};
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    _ = Io.Timestamp.now(fio.io(), .awake);
    const first = fio.beginForeign(Raw, .barrier, "a/b");
    try expect.equal(@as(?shakedown.IoFault, null), first.fault);
    fio.endForeign(first, .{ .ok = 0 });
    const second = fio.beginForeign(Raw, .rename_noreplace, "a/c");
    try expect.equal(@as(anyerror, error.InputOutput), second.fault.?.fail);
    fio.endForeign(second, .{ .err = error.InputOutput });
    fio.recordForeign(Raw, .barrier, null, .{ .ok = 0 });

    // A seam's own plan over its own call type, on the same steps.
    var counters: [1]u32 = undefined;
    const RawPlan = shakedown.Plan(Raw, anyerror);
    var raw_plan: RawPlan = .init(&.{.{ .at = .{ .step = 4 }, .fault = error.NoSpaceLeft }}, .{ .steps = fio.steps(), .counters = &counters });
    try expect.equal(@as(?anyerror, error.NoSpaceLeft), raw_plan.decide(.barrier, null));

    const records = fio.trace().records();
    try expect.equal(@as(usize, 4), records.len);
    for (records, 0..) |r, step| try expect.equal(@as(u64, step), r.step);
    try expect.equal(@as(u32, @backingInt(Raw.rename_noreplace)), records[2].event.foreign.?.call);
    try expect.equal(@as(u64, 3), fio.count(.foreign));
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try fio.trace().format(&text.writer);
    try testing.expect(std.mem.find(u8, text.written(), "rename_noreplace") == null);
    try testing.expect(std.mem.find(u8, text.written(), "fault_test.Raw#1 a/c -> error.InputOutput [fail]") != null);
}

test "a layer over FaultIo forwards to it, as airlock's hooked Io does" {
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileSync, .n = 1 } }, .fault = .{ .fail = error.InputOutput } },
    } });
    defer fio.deinit();
    var hooked: Hooked = .init(fio.io(), .{});
    const io = hooked.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "x", .{});
    defer file.close(io);
    try expect.failure(error.InputOutput, file.sync(io));
    try expect.equal(@as(u32, 1), hooked.state.syncs);
    try expect.equal(@as(u64, 1), fio.count(.dirCreateFile));
}

/// The base of a `FaultIo` whose test waits for a count: at each of its own
/// steps `FaultIo` calls the base, and the first time a stat is counted
/// there, another task makes one too.
const Beside = struct {
    fio: ?*FaultIo = null,
    /// What the other task's stat returned.
    other: ?anyerror!void = null,

    const Over = shakedown.Layer(@This(), .{ .swapCancelProtection = swap });

    fn swap(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const over = Over.of(userdata);
        const beside = &over.state;
        if (beside.fio) |fio| if (fio.count(.dirStatFile) == 1) {
            beside.fio = null;
            const made: anyerror!void = if (Io.Dir.cwd().statFile(fio.io(), ".", .{})) |_| {} else |err| err;
            beside.other = made;
        };
        return over.base.vtable.swapCancelProtection(over.base.userdata, new);
    }
};

test "a call is counted once its fault is decided, so one made by whoever waited for the count is a later one to the plan" {
    var base: Beside.Over = .init(testing.io, .{});
    const fio = try FaultIo.init(testing.allocator, base.io(), .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .dirStatFile, .n = 1 } }, .fault = .{ .fail = error.AccessDenied } },
    } });
    defer fio.deinit();
    base.state.fio = fio;
    try expect.failure(error.AccessDenied, Io.Dir.cwd().statFile(fio.io(), ".", .{}));
    try (base.state.other orelse return error.NeverCounted);
    try expect.equal(@as(u64, 2), fio.count(.dirStatFile));
}

const Hooked = shakedown.Layer(struct { syncs: u32 = 0 }, .{ .fileSync = hookedSync });

/// As airlock's production `hookedSync`: a std-level sync goes through to
/// the base, here a `FaultIo`, after the hook has seen it.
fn hookedSync(userdata: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
    const l = Hooked.of(userdata);
    l.state.syncs += 1;
    return file.sync(l.base);
}

test "every vtable slot is wrapped, so no call reaches the base unseen" {
    inline for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
        const ours: *const anyopaque = @ptrCast(@field(FaultIo.vtable, name));
        const theirs: *const anyopaque = @ptrCast(@field(testing.io.vtable.*, name));
        try testing.expect(ours != theirs);
    }
    const fio = try FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    try testing.expect(fio.io().vtable == &FaultIo.vtable);
}

test "with no plan and no trace, calls allocate nothing" {
    var counting: shakedown.alloc.Counting = .init(testing.allocator);
    const fio = try FaultIo.init(counting.allocator(), testing.io, .{ .track_paths = false });
    defer fio.deinit();
    const warm = counting.allocations;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var out: [64]u8 = undefined;
    for (0..10) |_| _ = try fileWork(fio.io(), tmp.dir, &out);
    try expect.equal(warm, counting.allocations);
    try testing.expect(fio.count(.dirCreateFile) == 10);
}

test "a lost answer makes the call, then fails it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const plan = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .{ .fail_after = error.InputOutput } },
        .{ .at = .{ .nth = .{ .call = .file_write_streaming, .n = 1 } }, .fault = .{ .fail_after = error.NoSpaceLeft } },
        .{ .at = .{ .nth = .{ .call = .dirRename, .n = 1 } }, .fault = .{ .fail_after = error.AccessDenied } },
    };
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &plan, .trace = .all });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.createFile(io, "a", .{ .read = true });
    try expect.failure(error.NoSpaceLeft, writeStreaming(io, file, "written"));
    try expect.failure(error.InputOutput, file.writePositional(io, &.{" too"}, 7));
    file.close(io);
    try expect.failure(error.AccessDenied, tmp.dir.rename("a", tmp.dir, "b", io));
    // Every one of them happened.
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("written too", try tmp.dir.readFile(testing.io, "b", &buffer));
    var lost: usize = 0;
    for (fio.trace().records()) |r| if (r.event.fault) |tag| {
        try expect.equal(shakedown.IoFault.Tag.fail_after, tag);
        try testing.expect(r.event.outcome == .err);
        lost += 1;
    };
    try expect.equal(@as(usize, 3), lost);
    // Nothing is left to release when it is refused: an open, a lock, a task.
    try expect.failure(error.FaultNotApplicable, fio.setPlan(&.{
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail_after = error.AccessDenied } },
    }));
}

/// Writes through every cancel point it meets, with cancel protection
/// blocked around the first write and not around the second: on a task of
/// its own, since a task is what has a protection to block.
fn writeProtected(io: Io, file: Io.File) !void {
    const was = io.swapCancelProtection(.blocked);
    file.writePositionalAll(io, "kept", 0) catch |err| switch (err) {
        error.Canceled => return error.TestUnexpectedResult,
        else => return err,
    };
    _ = io.swapCancelProtection(was);
    try expect.failure(error.Canceled, file.writePositionalAll(io, "lost", 4));
}

test "a cancel lands only where cancel protection lets one land" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = .all, .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileWritePositional, .n = 1 } }, .fault = .cancel, .times = 0 },
    } });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.createFile(testing.io, "f", .{ .read = true });
    defer file.close(testing.io);
    var task = try io.concurrent(writeProtected, .{ io, file });
    try task.await(io);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(testing.io, "f", &buffer));
    // The trace says which write a cancel landed on: the second only.
    var landed: [2]bool = undefined;
    var writes: usize = 0;
    for (fio.trace().records()) |r| if (r.event.call == .fileWritePositional) {
        landed[writes] = r.event.fault != null;
        writes += 1;
    };
    try expect.equal(@as(usize, 2), writes);
    try expect.equal([2]bool{ false, true }, landed);
}

/// Takes a cancel at a sleep, re-arms it as std's own `Queue` does when it
/// reports progress first, and meets it again at the next point the
/// protection lets it land.
fn recancelAfterFault(io: Io) !void {
    try expect.failure(error.Canceled, io.sleep(.fromSeconds(60), .awake));
    io.recancel();
    const was = io.swapCancelProtection(.blocked);
    try io.checkCancel();
    _ = io.swapCancelProtection(was);
    try expect.failure(error.Canceled, io.checkCancel());
    // Delivered: it does not land twice.
    try io.checkCancel();
}

test "recancel re-arms a cancel the plan landed" {
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel },
    } });
    defer fio.deinit();
    const io = fio.io();
    var task = try io.concurrent(recancelAfterFault, .{io});
    try task.await(io);
    try expect.equal(@as(u64, 1), fio.count(.recancel));
}

/// An allocator that, as a Debug allocator on Darwin does through std's
/// unwinder, meets a cancelation point of the calling task at each
/// allocation, and drops the `Canceled` it gets there.
const CancelTaking = struct {
    child: std.mem.Allocator,
    base: Io,

    fn allocator(c: *CancelTaking) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const c: *CancelTaking = @ptrCast(@alignCast(ctx));
        c.base.checkCancel() catch {};
        return c.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const c: *CancelTaking = @ptrCast(@alignCast(ctx));
        return c.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const c: *CancelTaking = @ptrCast(@alignCast(ctx));
        return c.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const c: *CancelTaking = @ptrCast(@alignCast(ctx));
        c.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Takes its group's cancel, puts it back, then makes the first call the
/// `FaultIo` records, so the record allocates; says whether the next
/// cancelation point still meets the cancel.
fn recordWithCancelPending(base: Io, fio: *FaultIo, kept: *bool) void {
    var never: Io.Event = .unset;
    never.wait(base) catch {};
    base.recancel();
    _ = Io.Clock.awake.now(fio.io());
    kept.* = if (base.checkCancel()) |_| false else |_| true;
}

test "a call's record keeps a cancel pending for the task, though an allocation it makes meets a cancelation point" {
    var taking: CancelTaking = .{ .child = testing.allocator, .base = testing.io };
    const fio = try FaultIo.init(taking.allocator(), testing.io, .{ .trace = .all });
    defer fio.deinit();
    var kept = false;
    var group: Io.Group = .init;
    group.concurrent(testing.io, recordWithCancelPending, .{ testing.io, fio, &kept }) catch return error.SkipZigTest;
    group.cancel(testing.io);
    try testing.expect(kept);
    try expect.equal(@as(usize, 1), fio.trace().records().len);
}

/// Puts two items in a queue with room for one: the first goes in, then
/// the wait for room takes a cancel, and the put reports its progress and
/// re-arms the cancel.
fn putTwo(io: Io, queue: *Io.Queue(u8)) !void {
    try expect.equal(@as(usize, 1), try queue.put(io, &.{ 1, 2 }, 2));
    try expect.failure(error.Canceled, io.checkCancel());
}

test "std's Queue re-arms a cancel the plan landed in its wait" {
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .futexWait, .n = 1 } }, .fault = .cancel },
    } });
    defer fio.deinit();
    const io = fio.io();
    var room: [1]u8 = undefined;
    var queue: Io.Queue(u8) = .init(&room);
    var task = try io.concurrent(putTwo, .{ io, &queue });
    try task.await(io);
    try expect.equal(@as(u8, 1), try queue.getOne(io));
}

fn waitOnce(io: Io, word: *const std.atomic.Value(u32)) Io.Cancelable!void {
    try io.futexWait(u32, &word.raw, 0);
}

test "a spurious wake returns a futex wait at once, with no one waking it" {
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = .all, .plan = &.{
        .{ .at = .{ .nth = .{ .call = .futexWait, .n = 1 } }, .fault = .spurious_wake },
        .{ .at = .{ .nth = .{ .call = .futexWaitUncancelable, .n = 1 } }, .fault = .spurious_wake },
    } });
    defer fio.deinit();
    const io = fio.io();
    const word: std.atomic.Value(u32) = .init(0);
    try waitOnce(io, &word);
    io.futexWaitUncancelable(u32, &word.raw, 0);
    try expect.equal(@as(u64, 1), fio.count(.futexWait));
    try expect.equal(shakedown.IoFault.Tag.spurious_wake, fio.trace().records()[0].event.fault.?);
    try expect.failure(error.FaultNotApplicable, fio.setPlan(&.{
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .spurious_wake },
    }));
}

/// Waits on a word no one wakes until `deadline`, looking at the clock
/// after every wake, as a wait loop that tolerates spurious wakes does.
fn waitUntil(io: Io, deadline: Io.Timestamp) Io.Cancelable!void {
    const word: u32 = 0;
    while (Io.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        try io.futexWaitTimeout(u32, &word, 0, .{ .deadline = .{ .raw = deadline, .clock = .awake } });
    }
}

/// Each wait wakes spuriously ten milliseconds of the clock later: as a
/// wait loop under a busy scheduler sees it.
const Late = struct {
    clock: *shakedown.Clock,
    hook: shakedown.Hook = .{ .run = pass },

    fn pass(hook: *shakedown.Hook, _: Io) void {
        const late: *Late = @fieldParentPtr("hook", hook);
        late.clock.advance(.fromMilliseconds(10));
    }
};

test "a callback runs, then what it leads to happens to the call" {
    var clock: shakedown.Clock = .init(testing.io, .{});
    var late: Late = .{ .clock = &clock };
    const fio = try FaultIo.init(testing.allocator, clock.io(), .{ .plan = &.{.{
        .at = .{ .nth = .{ .call = .futexWait, .n = 1 } },
        .fault = .{ .call = .{ .hook = &late.hook, .then = &.spurious_wake } },
        .times = 0,
    }} });
    defer fio.deinit();
    const io = fio.io();
    const start = clock.read(.awake);
    try waitUntil(io, start.addDuration(.fromMilliseconds(30)));
    try expect.equal(@as(u64, 3), fio.count(.futexWait));
    try expect.equal(Io.Duration.fromMilliseconds(30), start.durationTo(clock.read(.awake)));

    // A callback that also fails the call: it sees the moment, then the
    // call is refused.
    var probe: Probe = .{};
    try fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .concurrent, .n = 1 } },
        .fault = .{ .call = .{ .hook = &probe.hook, .then = &.{ .fail = error.ConcurrencyUnavailable } } },
    }});
    try expect.failure(error.ConcurrencyUnavailable, io.concurrent(Io.sleep, .{ io, .zero, .awake }));
    try expect.equal(@as(u32, 1), probe.calls);
    // What it leads to is checked with the plan.
    try expect.failure(error.FaultNotInErrorSet, fio.setPlan(&.{.{
        .at = .{ .nth = .{ .call = .concurrent, .n = 1 } },
        .fault = .{ .call = .{ .hook = &probe.hook, .then = &.{ .fail = error.InputOutput } } },
    }}));
}

fn readStalled(io: Io, file: Io.File) !void {
    var buffer: [8]u8 = undefined;
    _ = try file.readPositional(io, &.{&buffer}, 0);
}

test "a stalled call waits until a cancel ends it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "ready" });
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .fileReadPositional, .n = 1 } }, .fault = .stall },
    } });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.openFile(testing.io, "data", .{});
    defer file.close(testing.io);
    var task = try io.concurrent(readStalled, .{ io, file });
    try expect.failure(error.Canceled, task.cancel(io));
    try expect.failure(error.FaultNotApplicable, fio.setPlan(&.{
        .{ .at = .{ .nth = .{ .call = .fileClose, .n = 1 } }, .fault = .stall },
    }));
}

/// A batch of reads of `file`, one per buffer, awaited once.
fn readBatch(io: Io, file: Io.File, buffers: [][4]u8, results: []anyerror!usize) !void {
    var storage: [4]Io.Operation.Storage = undefined;
    var datas: [4][1][]u8 = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    for (buffers, 0..) |*b, i| {
        datas[i] = .{b};
        batch.addAt(@intCast(i), .{ .file_read_streaming = .{ .file = file, .data = &datas[i] } });
    }
    var left = buffers.len;
    while (left > 0) {
        try batch.awaitAsync(io);
        while (batch.next()) |done| {
            results[done.index] = done.result.file_read_streaming;
            left -= 1;
        }
    }
}

test "a batch's operations are calls, each counted and decided once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "0123456789abcdef" });
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = .all, .plan = &.{
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 2 } }, .fault = .{ .fail = error.InputOutput } },
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 3 } }, .fault = .{ .short = 1 } },
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 4 } }, .fault = .{ .fail_after = error.InputOutput } },
    } });
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.openFile(testing.io, "data", .{});
    defer file.close(testing.io);
    var buffers: [4][4]u8 = undefined;
    var results: [4]anyerror!usize = undefined;
    try readBatch(io, file, &buffers, &results);
    try expect.equal(@as(u64, 4), fio.count(.file_read_streaming));
    try expect.equal(@as(usize, 4), try results[0]);
    try expect.failure(error.InputOutput, results[1]);
    try expect.equal(@as(usize, 1), try results[2]);
    try expect.failure(error.InputOutput, results[3]);
    try expect.equal(@as(u64, 1), fio.count(.batchCancel));
    // Five bytes were read: four, then one; the lost answer read its four.
    var rest: [16]u8 = undefined;
    try expect.equal(@as(usize, 7), try file.readStreaming(testing.io, &.{&rest}));
}

/// A wait on a read that never answers, with a deadline: what a terminal's
/// input pump does when no one types.
fn waitSilent(io: Io, file: Io.File, timeout: Io.Timeout) !void {
    var buffer: [8]u8 = undefined;
    var data = [_][]u8{&buffer};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, .{ .file_read_streaming = .{ .file = file, .data = &data } });
    try batch.awaitConcurrent(io, timeout);
}

test "a stalled batched read is kept from the base, and the await times out on the clock" {
    var clock: shakedown.Clock = .init(testing.io, .{ .advance = .{ .auto = .{} } });
    const fio = try FaultIo.init(testing.allocator, clock.io(), .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .stall, .times = 0 },
    } });
    defer fio.deinit();
    const io = fio.io();
    // No descriptor: the read never reaches the system.
    const nothing: Io.File = .{ .handle = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1, .flags = .{ .nonblocking = false } };
    const start = clock.read(.awake);
    try expect.failure(error.Timeout, waitSilent(io, nothing, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } }));
    try expect.equal(Io.Duration.fromMilliseconds(20), start.durationTo(clock.read(.awake)));
    try expect.equal(@as(u64, 1), fio.count(.file_read_streaming));
    try expect.equal(@as(u64, 1), fio.count(.batchAwaitConcurrent));
    try expect.equal(@as(u64, 1), fio.count(.batchCancel));
}

/// A base that keeps what it has begun as pending, and completes one
/// operation of a batch at each await.
const Pending = struct {
    awaits: u32 = 0,

    const Over = shakedown.Layer(@This(), .{ .batchAwaitConcurrent = awaitOne, .batchCancel = cancelAll });

    fn awaitOne(userdata: ?*anyopaque, b: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
        Over.of(userdata).state.awaits += 1;
        while (b.submitted.head != .none) {
            const index = b.submitted.head;
            const submission = b.storage[index.toIndex()].submission;
            b.submitted.head = submission.node.next;
            if (b.submitted.head == .none) b.submitted.tail = .none;
            const last = b.pending.tail;
            b.storage[index.toIndex()] = .{ .pending = .{ .node = .{ .prev = last, .next = .none }, .tag = .file_read_streaming, .userdata = undefined } };
            if (last == .none) b.pending.head = index else b.storage[last.toIndex()].pending.node.next = index;
            b.pending.tail = index;
        }
        const index = b.pending.head;
        if (index == .none) return error.Timeout;
        take(b, index);
        b.storage[index.toIndex()] = .{ .completion = .{ .node = .{ .next = .none }, .result = .{ .file_read_streaming = 1 } } };
        b.completed = .{ .head = index, .tail = index };
    }
    fn cancelAll(_: ?*anyopaque, b: *Io.Batch) void {
        while (b.pending.head != .none) {
            const index = b.pending.head;
            take(b, index);
            const last = b.unused.tail;
            b.storage[index.toIndex()] = .{ .unused = .{ .prev = last, .next = .none } };
            if (last == .none) b.unused.head = index else b.storage[last.toIndex()].unused.next = index;
            b.unused.tail = index;
        }
    }
    /// Takes the first pending operation off the list.
    fn take(b: *Io.Batch, index: Io.Operation.OptionalIndex) void {
        const next = b.storage[index.toIndex()].pending.node.next;
        b.pending.head = next;
        if (next == .none) b.pending.tail = .none else b.storage[next.toIndex()].pending.node.prev = .none;
    }
};

test "an await goes to the base for what it holds as pending, though another operation is silent" {
    var base: Pending.Over = .init(testing.io, .{});
    const fio = try FaultIo.init(testing.allocator, base.io(), .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .stall },
    } });
    defer fio.deinit();
    const io = fio.io();
    const file: Io.File = .{ .handle = if (builtin.target.os.tag == .windows) std.os.windows.INVALID_HANDLE_VALUE else -1, .flags = .{ .nonblocking = false } };
    var bytes: [3][1]u8 = undefined;
    var data: [3][1][]u8 = undefined;
    var storage: [3]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    for (0..3) |i| {
        data[i] = .{&bytes[i]};
        batch.addAt(@intCast(i), .{ .file_read_streaming = .{ .file = file, .data = &data[i] } });
    }
    const wait: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } };
    for (1..3) |i| {
        try batch.awaitConcurrent(io, wait);
        try expect.equal(@as(u32, @intCast(i)), batch.next().?.index);
    }
    try expect.equal(@as(u32, 2), base.state.awaits);
    // Only the silent one is left: that is waited out, on the clock.
    try expect.failure(error.Timeout, batch.awaitConcurrent(io, wait));
    try expect.equal(@as(u32, 2), base.state.awaits);
}

/// Starts a task on a pool whose places were all taken until an await that has
/// returned. A worker gives its place back after it completed the task, so the
/// pool may refuse for a moment yet.
fn startAfter(io: Io, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Io.Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
    while (true) {
        return io.concurrent(function, args) catch |err| switch (err) {
            error.ConcurrencyUnavailable => {
                std.Thread.yield() catch std.atomic.spinLoopHint();
                continue;
            },
        };
    }
}

test "a cancel a task re-armed and the protection it set end with the task, not with its thread" {
    if (builtin.single_threaded) return error.SkipZigTest; // one thread runs no concurrent task
    var threaded: Io.Threaded = .init(testing.allocator, .{ .async_limit = .limited(1), .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const fio = try FaultIo.init(testing.allocator, threaded.io(), .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel },
    } });
    defer fio.deinit();
    const io = fio.io();
    const Task = struct {
        fn rearms(on: Io, thread: *std.Thread.Id) bool {
            thread.* = std.Thread.getCurrentId();
            on.sleep(.fromNanoseconds(1), .awake) catch {
                on.recancel();
                return true;
            };
            return false;
        }
        fn blocks(on: Io, thread: *std.Thread.Id) void {
            thread.* = std.Thread.getCurrentId();
            _ = on.swapCancelProtection(.blocked);
        }
        fn asks(on: Io, thread: *std.Thread.Id, room: [2048]u8) Io.Cancelable!u8 {
            thread.* = std.Thread.getCurrentId();
            try on.checkCancel();
            return room[2047];
        }
    };
    var first: std.Thread.Id = undefined;
    var second: std.Thread.Id = undefined;
    var one = try io.concurrent(Task.rearms, .{ io, &first });
    try testing.expect(one.await(io));
    // A context past the room on the stack comes whole too.
    var two = startAfter(io, Task.asks, .{ io, &second, @as([2048]u8, @splat(7)) });
    try expect.equal(@as(u8, 7), try two.await(io));
    try expect.equal(first, second);
    var three = startAfter(io, Task.blocks, .{ io, &second });
    three.await(io);
    try expect.equal(first, second);
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel }});
    var four = startAfter(io, Task.rearms, .{ io, &second });
    try testing.expect(four.await(io));
    try expect.equal(first, second);
}

/// A base with one thread, which runs a task it was asked to start while it
/// starts the next, or at an await.
const Later = struct {
    tasks: [2]Task = undefined,
    count: usize = 0,

    const Over = shakedown.Layer(@This(), .{ .concurrent = concurrent, .await = awaitTask });
    const Task = struct {
        context: [2048]u8 align(16),
        result: [16]u8 align(16),
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
        ran: bool,
    };

    fn concurrent(userdata: ?*anyopaque, _: usize, _: std.mem.Alignment, context: []const u8, _: std.mem.Alignment, start: *const fn (context: *const anyopaque, result: *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
        const l = &Over.of(userdata).state;
        l.runAll();
        const task = &l.tasks[l.count];
        l.count += 1;
        task.start = start;
        task.ran = false;
        @memcpy(task.context[0..context.len], context);
        return @ptrCast(task);
    }
    fn awaitTask(userdata: ?*anyopaque, future: *Io.AnyFuture, result: []u8, _: std.mem.Alignment) void {
        Over.of(userdata).state.runAll();
        const task: *const Task = @ptrCast(@alignCast(future)); // safe: `concurrent` returned a Task
        @memcpy(result, task.result[0..result.len]);
    }
    fn runAll(l: *Later) void {
        for (l.tasks[0..l.count]) |*task| if (!task.ran) {
            task.ran = true;
            task.start(&task.context, &task.result);
        };
    }
};

test "a task that begins while another is being started on its thread is a task of its own" {
    var base: Later.Over = .init(testing.io, .{});
    const fio = try FaultIo.init(testing.allocator, base.io(), .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .sleep, .n = 1 } }, .fault = .cancel },
    } });
    defer fio.deinit();
    const io = fio.io();
    const Task = struct {
        fn rearms(on: Io) bool {
            on.sleep(.fromNanoseconds(1), .awake) catch {
                on.recancel();
                return true;
            };
            return false;
        }
        fn nothing() void {}
    };
    var one = try io.concurrent(Task.rearms, .{io});
    var two = try io.concurrent(Task.nothing, .{});
    // The first has run, and the cancel it re-armed ended with it.
    try testing.expect(base.state.tasks[0].ran);
    try io.checkCancel();
    two.await(io);
    try testing.expect(one.await(io));
}

test "an operation still pending at a second await is not counted again, and one called off is forgotten" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // a pipe read is not a pollable batch operation there
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "ready" });
    const fio = try FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    const file = try tmp.dir.openFile(testing.io, "data", .{});
    defer file.close(testing.io);
    const fds = try Io.Threaded.pipe2(.{});
    const silent: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer silent.close(testing.io);
    defer (Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } }).close(testing.io);
    var ready: [8]u8 = undefined;
    var never: [8]u8 = undefined;
    var ready_data = [_][]u8{&ready};
    var never_data = [_][]u8{&never};
    var storage: [2]Io.Operation.Storage = undefined;
    const now: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
    for (0..2) |round| {
        // The same batch, made again where it was.
        var batch: Io.Batch = .init(&storage);
        batch.addAt(0, .{ .file_read_streaming = .{ .file = silent, .data = &never_data } });
        batch.addAt(1, .{ .file_read_streaming = .{ .file = file, .data = &ready_data } });
        try batch.awaitConcurrent(io, .none);
        try expect.equal(@as(u32, 1), batch.next().?.index);
        try expect.failure(error.Timeout, batch.awaitConcurrent(io, now));
        batch.cancel(io);
        try expect.equal(@as(u64, 2 * (round + 1)), fio.count(.file_read_streaming));
    }
}

test "an operation tried again after its timeout is an operation of its own, wherever its batch lay" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // a file opened as this one is not a pollable batch operation there
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "ready" });
    const file = try tmp.dir.openFile(testing.io, "data", .{});
    defer file.close(testing.io);
    var clock: shakedown.Clock = .init(testing.io, .{ .advance = .{ .auto = .{} } });
    const fio = try FaultIo.init(testing.allocator, clock.io(), .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .stall },
        .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 3 } }, .fault = .{ .fail = error.InputOutput } },
    } });
    defer fio.deinit();
    const io = fio.io();
    var buffer: [8]u8 = undefined;
    var data = [_][]u8{&buffer};
    // std's `operateTimeout` leaves its batch uncanceled when its time runs
    // out, and makes the next one where that was.
    var answers: [3]anyerror!usize = undefined;
    for (&answers) |*answer| answer.* = if (io.operateTimeout(
        .{ .file_read_streaming = .{ .file = file, .data = &data } },
        .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } },
    )) |result| result.file_read_streaming else |err| err;
    try expect.failure(error.Timeout, answers[0]);
    try expect.equal(@as(usize, 5), try answers[1]);
    try expect.failure(error.InputOutput, answers[2]);
    try expect.equal(@as(u64, 3), fio.count(.file_read_streaming));
}

test "a datagram a batch sends without a wait is complete, and submitted no more" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // std begins no send there within an await
    const fio = try FaultIo.init(testing.allocator, testing.io, .{});
    defer fio.deinit();
    const io = fio.io();
    const here: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const socket = try here.bind(testing.io, .{ .mode = .dgram });
    defer socket.close(testing.io);
    const soon: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
    var messages: [2][1]Io.net.OutgoingMessage = undefined;
    for (&messages) |*m| m[0] = .{ .address = &socket.address, .data_ptr = "ping", .data_len = 4 };
    // Alone, as `operateTimeout` sends it.
    const alone = (try io.operateTimeout(.{ .net_send = .{ .socket_handle = socket.handle, .messages = &messages[0], .flags = .{} } }, soon)).net_send;
    try expect.equal(null, alone[0]);
    try expect.equal(@as(usize, 1), alone[1]);
    // Two in one batch, which then holds nothing more.
    var storage: [2]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    for (&messages, 0..) |*m, i| {
        m[0].data_len = 4;
        batch.addAt(@intCast(i), .{ .net_send = .{ .socket_handle = socket.handle, .messages = m, .flags = .{} } });
    }
    try batch.awaitConcurrent(io, soon);
    for (0..2) |i| {
        const completion = batch.next().?;
        try expect.equal(@as(u32, @intCast(i)), completion.index);
        try expect.equal(@as(usize, 1), completion.result.net_send[1]);
    }
    try expect.equal(null, batch.next());
    try expect.equal(.none, batch.submitted.head);
    try expect.equal(.none, batch.pending.head);
    try expect.equal(@as(u64, 3), fio.count(.net_send));
}

test "a batch's operation the base lets go as it refuses a wait is submitted no more, and the ones after it are" {
    // What std's Threaded does on Windows, on every system: it begins the
    // first operation, cannot wait for it, and gives it back as unused while
    // the batch still names it as submitted.
    const Refusing = struct {
        fn await_(_: ?*anyopaque, b: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
            const index = b.submitted.head;
            const last = b.unused.tail;
            b.storage[index.toIndex()] = .{ .unused = .{ .prev = last, .next = .none } };
            switch (last) {
                .none => b.unused.head = index,
                else => b.storage[last.toIndex()].unused.next = index,
            }
            b.unused.tail = index;
            return error.ConcurrencyUnavailable;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.batchAwaitConcurrent = Refusing.await_;
    const fio = try FaultIo.init(testing.allocator, .{ .userdata = testing.io.userdata, .vtable = &vtable }, .{});
    defer fio.deinit();
    const io = fio.io();
    const here: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const socket = try here.bind(testing.io, .{ .mode = .dgram });
    defer socket.close(testing.io);
    const soon: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
    var messages: [3][1]Io.net.OutgoingMessage = undefined;
    for (&messages) |*m| m[0] = .{ .address = &socket.address, .data_ptr = "ping", .data_len = 4 };
    // Alone, as `operateTimeout` makes it.
    try expect.failure(error.ConcurrencyUnavailable, io.operateTimeout(.{ .net_send = .{ .socket_handle = socket.handle, .messages = &messages[0], .flags = .{} } }, soon));
    var storage: [3]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    for (&messages, 0..) |*m, i| batch.addAt(@intCast(i), .{ .net_send = .{ .socket_handle = socket.handle, .messages = m, .flags = .{} } });
    // Each wait lets one go, in their order, and the batch holds the rest.
    for (1..4) |gone| {
        try expect.failure(error.ConcurrencyUnavailable, batch.awaitConcurrent(io, soon));
        var free: usize = 0;
        var unused = batch.unused.head;
        while (unused != .none) : (unused = storage[unused.toIndex()].unused.next) free += 1;
        try expect.equal(gone, free);
        try expect.equal(.none, batch.submitted.head);
    }
    try expect.equal(.none, batch.pending.head);
    try testing.expect(batch.next() == null);
    // Each index is free to be used again.
    batch.addAt(1, .{ .net_send = .{ .socket_handle = socket.handle, .messages = &messages[1], .flags = .{} } });
    try batch.awaitAsync(io);
    try expect.equal(@as(u32, 1), batch.next().?.index);
}

test "a cancel planned on a batched operation is recorded only where it lands" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "ready" });
    const file = try tmp.dir.openFile(testing.io, "data", .{});
    defer file.close(testing.io);
    for ([_]Io.CancelProtection{ .blocked, .unblocked }) |protection| {
        const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = .all, .plan = &.{
            .{ .at = .{ .nth = .{ .call = .file_read_streaming, .n = 1 } }, .fault = .cancel },
        } });
        defer fio.deinit();
        const io = fio.io();
        const was = io.swapCancelProtection(protection);
        var buffers: [1][4]u8 = undefined;
        var results: [1]anyerror!usize = undefined;
        const read = readBatch(io, file, &buffers, &results);
        _ = io.swapCancelProtection(was);
        switch (protection) {
            .blocked => {
                try read;
                try expect.equal(@as(usize, 4), try results[0]);
            },
            .unblocked => try expect.failure(error.Canceled, read),
        }
        const marked = for (fio.trace().records()) |r| {
            if (r.event.call == .file_read_streaming) break r.event.fault != null;
        } else return error.NotRecorded;
        try expect.equal(protection == .unblocked, marked);
    }
}

test "a batch await whose answer is lost has made its operations, and next gives them" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // a file opened as this one is not a pollable batch operation there
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "data", .data = "ready" });
    const file = try tmp.dir.openFile(testing.io, "data", .{});
    defer file.close(testing.io);
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .trace = .all, .plan = &.{
        .{ .at = .{ .nth = .{ .call = .batchAwaitConcurrent, .n = 1 } }, .fault = .{ .fail_after = error.Timeout } },
    } });
    defer fio.deinit();
    const io = fio.io();
    var buffer: [8]u8 = undefined;
    var data = [_][]u8{&buffer};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, .{ .file_read_streaming = .{ .file = file, .data = &data } });
    try expect.failure(error.Timeout, batch.awaitConcurrent(io, .none));
    try expect.equal(@as(usize, 5), try batch.next().?.result.file_read_streaming);
    for (fio.trace().records()) |r| if (r.event.call == .batchAwaitConcurrent) {
        try expect.equal(@as(anyerror, error.Timeout), r.event.outcome.err);
    };
}

test "a planned Canceled is a cancel: under blocked protection it does not land, on a seam's raw call or FaultIo's own" {
    const entries = [_]IoPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .foreign, .n = 1 } }, .fault = .{ .fail = error.Canceled } },
        .{ .at = .{ .nth = .{ .call = .foreign, .n = 2 } }, .fault = .{ .fail = error.Canceled } },
        .{ .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } }, .fault = .{ .fail = error.Canceled } },
        .{ .at = .{ .nth = .{ .call = .checkCancel, .n = 2 } }, .fault = .{ .fail = error.Canceled } },
    };
    const f = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &entries, .trace = .all });
    defer f.deinit();
    const io = f.io();
    // Blocked: the seam's call is made, as an unlink a cleanup blocks its cancels around is,
    // and the own call too.
    const was = io.swapCancelProtection(.blocked);
    const blocked = f.beginForeign(Raw, .barrier, "leftover");
    try expect.equal(@as(?shakedown.IoFault, null), blocked.fault);
    f.endForeign(blocked, .{ .ok = 0 });
    try io.checkCancel();
    try expect.equal(Io.CancelProtection.blocked, io.swapCancelProtection(was));
    // Unblocked: each lands.
    const unblocked = f.beginForeign(Raw, .barrier, "leftover");
    try expect.equal(@as(anyerror, error.Canceled), unblocked.fault.?.fail);
    f.endForeign(unblocked, .{ .err = error.Canceled });
    try expect.failure(error.Canceled, io.checkCancel());
    // The trace marks a fault only where one landed.
    var marked: [4]bool = undefined;
    var calls: usize = 0;
    for (f.trace().records()) |r| if (r.event.call == .foreign or r.event.call == .checkCancel) {
        marked[calls] = r.event.fault != null;
        calls += 1;
    };
    try expect.equal(@as(usize, 4), calls);
    try expect.equal([4]bool{ false, false, true, true }, marked);
}

test "a cancel planned under blocked protection does not land, on a thread no task of the base runs on" {
    // std's `Threaded` keeps no protection for the test's own thread, so
    // FaultIo keeps what each task set through it.
    const entries = [_]IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .checkCancel, .n = 1 } }, .fault = .cancel }};
    const f = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &entries });
    defer f.deinit();
    const io = f.io();
    const was = io.swapCancelProtection(.blocked);
    try io.checkCancel();
    try expect.equal(Io.CancelProtection.blocked, io.swapCancelProtection(was));
    // The second asks after protection is lifted, and nothing was planned there.
    try io.checkCancel();
}
