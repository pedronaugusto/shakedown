//! `everyFault` from outside: a save that survives every single fault passes,
//! and a save that does not, a leak on an error path and a run whose calls
//! depend on state outside its `Io` are each caught. A run that draws a
//! name from `io.random` draws the same name in every run.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const testing = std.testing;
const shakedown = @import("shakedown.zig");
const FaultIo = shakedown.FaultIo;

/// Saves "new" over "old" in `dir/save`, one of four ways.
pub const Save = struct {
    dir: Io.Dir,
    how: How,
    counting: shakedown.alloc.Counting = undefined,
    gpa: std.mem.Allocator = undefined,
    fio: *FaultIo = undefined,
    /// The last buffer a run allocated, for the test to free what leaked.
    kept: ?[]u8 = null,
    /// Runs set up so far.
    runs: u32 = 0,
    /// What this run drew from `io.random`, if it got that far.
    drawn: ?[4]u8 = null,
    /// What the clean run drew.
    first: ?[4]u8 = null,

    pub const How = enum {
        /// Temp file, sync, rename: the old save survives any fault.
        atomic,
        /// Truncates the save, then writes it: a fault loses the old one.
        in_place,
        /// As atomic, but leaks its buffer when the write fails.
        leaky,
        /// As atomic, with a temp name drawn from `io.random`.
        random_name,
        /// As atomic, with a temp name from how many runs came before:
        /// state outside the `Io`, so each run makes different calls.
        counted_name,
    };

    pub fn setUp(s: *Save, fio: *FaultIo) !void {
        try s.dir.writeFile(testing.io, .{ .sub_path = "save", .data = "old" });
        s.dir.deleteFile(testing.io, "save.tmp") catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        s.counting = .init(testing.allocator);
        s.gpa = try fio.allocator(s.counting.allocator());
        s.fio = fio;
        s.drawn = null;
        s.runs += 1;
    }

    pub fn run(s: *Save, io: Io) !void {
        const contents = try s.gpa.dupe(u8, "new");
        s.kept = contents;
        switch (s.how) {
            .atomic, .random_name, .counted_name => {
                defer s.gpa.free(contents);
                var name_buffer: [32]u8 = undefined;
                const name = switch (s.how) {
                    .random_name => name: {
                        var bytes: [4]u8 = undefined;
                        io.random(&bytes);
                        s.drawn = bytes;
                        break :name try std.mem.print(&name_buffer, "save.{x}", .{bytes});
                    },
                    .counted_name => try std.mem.print(&name_buffer, "save.{d}", .{s.runs}),
                    .atomic, .in_place, .leaky => "save.tmp",
                };
                try writeSynced(io, s.dir, name, contents);
                errdefer s.dir.deleteFile(testing.io, name) catch {};
                try s.dir.rename(name, s.dir, "save", io);
            },
            .in_place => {
                defer s.gpa.free(contents);
                try writeSynced(io, s.dir, "save", contents);
            },
            .leaky => {
                try writeSynced(io, s.dir, "save.tmp", contents);
                defer s.gpa.free(contents);
                try s.dir.rename("save.tmp", s.dir, "save", io);
            },
        }
    }

    fn writeSynced(io: Io, dir: Io.Dir, name: []const u8, contents: []const u8) !void {
        const file = try dir.createFile(io, name, .{});
        defer file.close(io);
        try file.writePositionalAll(io, contents, 0);
        try file.sync(io);
    }

    pub fn check(s: *Save, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = io;
        _ = injected;
        var buffer: [16]u8 = undefined;
        const now = try s.dir.readFile(testing.io, "save", &buffer);
        if (result) |_| {
            try testing.expectEqualStrings("new", now);
        } else |_| {
            if (!std.mem.eql(u8, now, "old") and !std.mem.eql(u8, now, "new")) return error.SaveLost;
        }
        if (s.counting.live_bytes != 0) return error.Leaked;
        if (s.drawn) |drawn| {
            const first = s.first orelse drawn;
            s.first = first;
            if (!std.mem.eql(u8, &first, &drawn)) return error.DrawDiffered;
        }
    }

    pub fn tearDown(s: *Save) void {
        _ = s;
    }
};

test "a save through a temp file and a rename survives every single fault" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .atomic };
    const report = try shakedown.everyFault(testing.allocator, testing.io, &save, .{});
    try testing.expect(report.steps >= 6);
    // Several faults at most steps: far more runs than steps.
    try testing.expect(report.runs > 2 * report.steps);
}

test "everyFault's shards fault the clean run's steps between them, each once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .atomic };
    const whole = try shakedown.everyFault(testing.allocator, testing.io, &save, .{});
    // Each shard makes the clean run too; its faulted runs are its own.
    var faulted: u64 = 0;
    for (0..3) |index| {
        const shard: shakedown.Shard = .{ .index = @intCast(index), .count = 3 };
        const part = try shakedown.everyFault(testing.allocator, testing.io, &save, .{ .shard = shard });
        try expect.equal(whole.steps, part.steps);
        try testing.expect(part.runs > 1);
        faulted += part.runs - 1;
    }
    try expect.equal(whole.runs - 1, faulted);
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &save, .{ .shard = .{ .index = 3, .count = 3 } }));
}

test "a save in place is caught losing the old save" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .in_place };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &save, .{ .diagnostics = &report }));
    const failure = report.failure.?;
    try expect.equal(@as(anyerror, error.SaveLost), failure.err);
    // The file was created, so truncated; the write is where the old save dies.
    try expect.equal(shakedown.IoCall.fileWritePositional, failure.injected.?.call);
    try testing.expect(std.mem.find(u8, failure.trace, "fileWritePositional") != null);
}

test "a buffer leaked on an error path is caught by an allocator check" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .leaky };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const result = shakedown.everyFault(testing.allocator, testing.io, &save, .{ .diagnostics = &report });
    // The leak is real: free what the failing run left behind.
    try expect.failure(error.CheckFailed, result);
    try expect.equal(@as(anyerror, error.Leaked), report.failure.?.err);
    try expect.equal(@as(usize, 3), save.counting.live_bytes);
    testing.allocator.free(save.kept.?);
}

test "a run that names its temp file from io.random draws the same name in every run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .random_name };
    const report = try shakedown.everyFault(testing.allocator, testing.io, &save, .{});
    try testing.expect(report.runs > 2 * report.steps);

    // The seed is the options', so another seed draws another name.
    var other: Save = .{ .dir = tmp.dir, .how = .random_name };
    _ = try shakedown.everyFault(testing.allocator, testing.io, &other, .{ .random_seed = 1 });
    try testing.expect(!std.mem.eql(u8, &save.first.?, &other.first.?));
    var again: Save = .{ .dir = tmp.dir, .how = .random_name };
    _ = try shakedown.everyFault(testing.allocator, testing.io, &again, .{ .random_seed = 1 });
    try expect.equalSlices(u8, &other.first.?, &again.first.?);
}

test "a run whose calls depend on state outside its Io is refused as nondeterministic" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .counted_name };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    try expect.failure(error.Nondeterministic, shakedown.everyFault(testing.allocator, testing.io, &save, .{ .diagnostics = &report }));
    try testing.expect(report.failure.?.difference != null);
    // The report shows the clean run's side of the difference after the
    // faulted run's records.
    try testing.expect(std.mem.find(u8, report.failure.?.trace, "the clean run, steps ") != null);
}

const Raw = enum { barrier };

/// A seam that makes one raw call between two `Io` calls.
pub const Seam = struct {
    fio: *FaultIo = undefined,
    raw_failures: u32 = 0,

    pub fn setUp(s: *Seam, fio: *FaultIo) !void {
        s.fio = fio;
    }

    pub fn run(s: *Seam, io: Io) !void {
        _ = Io.Timestamp.now(io, .awake);
        const begun = s.fio.beginForeign(Raw, .barrier, "journal");
        if (begun.fault) |fault| {
            s.fio.endForeign(begun, .{ .err = fault.fail });
            return fault.fail;
        }
        s.fio.endForeign(begun, .{ .ok = 0 });
        try io.sleep(.zero, .awake);
    }

    pub fn check(s: *Seam, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = io;
        const at = injected orelse return result;
        if (at.call == .foreign) {
            try expect.failure(error.InputOutput, result);
            s.raw_failures += 1;
        }
    }

    pub fn tearDown(s: *Seam) void {
        _ = s;
    }

    pub fn faultsFor(s: *Seam, record: shakedown.IoTrace.Record) []const shakedown.IoFault {
        _ = s;
        _ = record;
        return &.{.{ .fail = error.InputOutput }};
    }
};

test "a seam's raw calls are faulted with the Io calls around them" {
    var seam: Seam = .{};
    const report = try shakedown.everyFault(testing.allocator, testing.io, &seam, .{});
    try expect.equal(@as(u64, 3), report.steps);
    try expect.equal(@as(u32, 1), seam.raw_failures);
}

test "a clean run longer than max_steps is refused" {
    var seam: Seam = .{};
    try expect.failure(error.TooManySteps, shakedown.everyFault(testing.allocator, testing.io, &seam, .{ .max_steps = 2 }));
}

/// Records the order of its hooks, and frees in `tearDown` what `check`
/// reads.
pub const Ordered = struct {
    log: [256]u8 = undefined,
    len: usize = 0,
    /// Owned between `setUp` and `tearDown`.
    scratch: ?[]u8 = null,
    fail_check: bool = false,

    fn note(o: *Ordered, c: u8) void {
        o.log[o.len] = c;
        o.len += 1;
    }

    pub fn setUp(o: *Ordered, fio: *FaultIo) !void {
        _ = fio;
        o.note('s');
        o.scratch = try testing.allocator.dupe(u8, "state");
    }

    pub fn run(o: *Ordered, io: Io) !void {
        o.note('r');
        try io.sleep(.zero, .awake);
    }

    pub fn check(o: *Ordered, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = io;
        o.note('c');
        // The clean run passes; the one faulted run is the cancel of its sleep.
        if (injected == null) try result else try expect.failure(error.Canceled, result);
        const scratch = o.scratch orelse return error.TornDown;
        try testing.expectEqualStrings("state", scratch);
        if (o.fail_check) return error.Judged;
    }

    pub fn tearDown(o: *Ordered) void {
        o.note('t');
        testing.allocator.free(o.scratch.?);
        o.scratch = null;
    }
};

test "check judges a run before its tearDown, on passing and failing runs" {
    var ordered: Ordered = .{};
    const report = try shakedown.everyFault(testing.allocator, testing.io, &ordered, .{ .short = false });
    // One clean run, then one run per fault of the one sleep.
    try expect.equal(@as(u64, 1), report.steps);
    try expect.equal(@as(u64, 2), report.runs);
    try testing.expectEqualStrings("srctsrct", ordered.log[0..ordered.len]);

    var failing: Ordered = .{ .fail_check = true };
    var failed: shakedown.EveryFaultReport = .{};
    defer failed.deinit();
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &failing, .{ .diagnostics = &failed }));
    try expect.equal(@as(anyerror, error.Judged), failed.failure.?.err);
    try testing.expectEqualStrings("srct", failing.log[0..failing.len]);
}

/// Writes a file with cancel protection blocked, as code does that must
/// not be interrupted halfway, then sleeps where a cancel may land.
pub const Protected = struct {
    dir: Io.Dir,
    /// Runs whose fault landed, and runs given none.
    faulted: u32 = 0,
    clean: u32 = 0,

    pub fn setUp(p: *Protected, fio: *FaultIo) !void {
        _ = p;
        _ = fio;
    }

    pub fn run(p: *Protected, io: Io) !void {
        const was = io.swapCancelProtection(.blocked);
        {
            defer _ = io.swapCancelProtection(was);
            p.dir.writeFile(io, .{ .sub_path = "whole", .data = "written whole" }) catch |err| switch (err) {
                error.Canceled => unreachable, // unreachable: cancel protection is blocked
                else => |e| return e,
            };
        }
        try io.sleep(.zero, .awake);
    }

    pub fn check(p: *Protected, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = io;
        const fault = injected orelse {
            p.clean += 1;
            return result;
        };
        p.faulted += 1;
        // Only cancels are tried, and one that lands is the run's error.
        try testing.expect(fault.fault == .cancel);
        try expect.failure(error.Canceled, result);
    }

    pub fn tearDown(p: *Protected) void {
        _ = p;
    }
};

test "a cancel the protection keeps out is no fault, and its run is checked as a clean one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var protected: Protected = .{ .dir = tmp.dir };
    const report = try shakedown.everyFault(testing.allocator, testing.io, &protected, .{ .errors = &.{}, .short = false });
    // Every cancelation point was tried; only the sleep's landed. The clean
    // run, and each one inside the protection, were checked as clean.
    try expect.equal(report.runs, protected.faulted + protected.clean);
    try testing.expect(protected.clean > 1);
    try expect.equal(@as(u32, 1), protected.faulted);
}

/// Hands its work to a helper and, when the helper says it was canceled, puts
/// the cancel back for its own caller, as code does that was canceled itself.
/// Then it sleeps, or asks nothing more.
const Helped = struct {
    /// Whether it sleeps after the helper is done.
    sleeps: bool,
    /// Runs whose helper was canceled.
    helper_canceled: u32 = 0,
    faulted: u32 = 0,
    clean: u32 = 0,

    pub fn setUp(_: *Helped, _: *FaultIo) !void {}

    pub fn run(h: *Helped, io: Io) !void {
        var helper = try io.concurrent(Io.sleep, .{ io, .fromMilliseconds(1), .awake });
        helper.await(io) catch |err| switch (err) {
            error.Canceled => {
                h.helper_canceled += 1;
                io.recancel();
                return err;
            },
        };
        if (!h.sleeps) return;
        io.sleep(.fromMilliseconds(1), .awake) catch |err| switch (err) {
            // The cancel is this task's own, so it can be put back.
            error.Canceled => {
                io.recancel();
                return io.checkCancel();
            },
        };
    }

    pub fn check(h: *Helped, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        const fault = injected orelse {
            h.clean += 1;
            return result;
        };
        h.faulted += 1;
        try testing.expect(fault.fault == .cancel);
        try expect.failure(error.Canceled, result);
    }

    pub fn tearDown(_: *Helped) void {}

    fn sweep(h: *Helped, report: *shakedown.EveryFaultReport) shakedown.EveryFaultError!shakedown.EveryFaultReport {
        return shakedown.everyFault(testing.allocator, testing.io, h, .{
            .errors = &.{},
            .short = false,
            .alloc = false,
            .diagnostics = report,
            .sim = .{ .schedule = .fifo, .watchdog = null },
        });
    }
};

test "a cancel planned at a helper's call lands on the task that runs the operation, which can put it back" {
    for (0..2) |_| {
        var report: shakedown.EveryFaultReport = .{};
        defer report.deinit();
        var helped: Helped = .{ .sleeps = true };
        const done = try helped.sweep(&report);
        // The helper's sleep and the task's own were each tried, and each
        // cancel landed at the task's.
        try expect.equal(@as(u64, 3), done.runs);
        try expect.equal(@as(u32, 0), helped.helper_canceled);
        try expect.equal(@as(u32, 2), helped.faulted);
        try expect.equal(@as(u32, 1), helped.clean);
    }
}

test "a cancel planned at a helper's call that meets no cancelation point after is no fault" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var helped: Helped = .{ .sleeps = false };
    const done = try helped.sweep(&report);
    try expect.equal(@as(u64, 2), done.runs);
    try expect.equal(@as(u32, 0), helped.helper_canceled);
    try expect.equal(@as(u32, 0), helped.faulted);
    try expect.equal(@as(u32, 2), helped.clean);
}

test "lost answers are tried where asked, and a save through a rename survives them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save: Save = .{ .dir = tmp.dir, .how = .atomic };
    const without = try shakedown.everyFault(testing.allocator, testing.io, &save, .{});
    const with = try shakedown.everyFault(testing.allocator, testing.io, &save, .{ .lost_answers = &.{error.InputOutput} });
    // The write and the sync can lose their answer with InputOutput.
    try expect.equal(without.runs + 2, with.runs);
}

/// Reads a whole file positionally: every faulted run either fails or reads
/// it all, since a short positional read is followed by another.
pub const PositionalRead = struct {
    dir: Io.Dir,

    pub fn setUp(p: *PositionalRead, fio: *FaultIo) !void {
        _ = fio;
        try p.dir.writeFile(testing.io, .{ .sub_path = "whole", .data = "read to the end" });
    }

    pub fn run(p: *PositionalRead, io: Io) !void {
        const file = try p.dir.openFile(io, "whole", .{});
        defer file.close(io);
        var buffer: [32]u8 = undefined;
        const n = try file.readPositionalAll(io, &buffer, 0);
        if (!std.mem.eql(u8, buffer[0..n], "read to the end")) return error.ShortFile;
    }

    pub fn check(p: *PositionalRead, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = p;
        _ = io;
        if (result) |_| {} else |err| {
            if (err == error.ShortFile) return err;
            if (injected == null) return err;
        }
    }

    pub fn tearDown(p: *PositionalRead) void {
        _ = p;
    }
};

test "no fault makes a positional read end before the end of the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var read: PositionalRead = .{ .dir = tmp.dir };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    _ = try shakedown.everyFault(testing.allocator, testing.io, &read, .{ .diagnostics = &report });
}

// What a call owes its caller on an error, when FaultIo answers in its place.

/// A simulation's root task ran to its end.
fn simFinished(outcome: shakedown.Sim.Outcome) !void {
    switch (outcome) {
        .finished => {},
        .failed => |err| return err,
        else => {
            std.debug.print("{t}\n", .{outcome});
            return error.TestUnexpectedResult;
        },
    }
}

test "a lookup failed in place of the call closes its queue, as the call would" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const server = try sim.node("server", .{ .addresses = &.{try Io.net.IpAddress.parseIp4("10.0.0.2", 80)} });
    try sim.net().dns("server.test", server);
    const Work = struct {
        fn run(base: Io) !void {
            const fio = try FaultIo.init(testing.allocator, base, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .netLookup, .n = 1 } }, .fault = .{ .fail = error.NameServerFailure } }} });
            defer fio.deinit();
            var buffer: [4]Io.net.HostName.LookupResult = undefined;
            var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buffer);
            try expect.failure(error.NameServerFailure, Io.net.HostName.lookup(try .init("server.test"), fio.io(), &queue, .{ .port = 80 }));
            // A reader of the queue is told it ended, where it waited forever.
            try expect.failure(error.Closed, queue.getOne(base));
        }
    };
    try simFinished(sim.run(Work.run, .{sim.io()}));
}

test "a group's await canceled in place of the call returns once every member has run" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const Work = struct {
        fn member(io: Io, ran: *bool) void {
            io.sleep(.fromSeconds(1), .awake) catch |err| switch (err) {
                // The group's cancel reached it: it ends here.
                error.Canceled => {},
            };
            ran.* = true;
        }

        fn run(base: Io) !void {
            const fio = try FaultIo.init(testing.allocator, base, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .groupAwait, .n = 1 } }, .fault = .cancel }} });
            defer fio.deinit();
            const io = fio.io();
            var ran = false;
            var group: Io.Group = .init;
            try group.concurrent(io, member, .{ io, &ran });
            try expect.failure(error.Canceled, group.await(io));
            try testing.expect(ran);
        }
    };
    try simFinished(sim.run(Work.run, .{sim.io()}));
}

test "the write-file calls' reader errors are never injected in place of the call" {
    for ([_]shakedown.IoCall{ .netWriteFile, .fileWriteFileStreaming, .fileWriteFilePositional }) |call| {
        for ([_]anyerror{ error.ReadFailed, error.EndOfStream }) |err| {
            try expect.failure(error.FaultNotInErrorSet, FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = call, .n = 1 } }, .fault = .{ .fail = err } }} }));
        }
    }
    // The call's own errors still are.
    const fio = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{.{ .at = .{ .nth = .{ .call = .netWriteFile, .n = 1 } }, .fault = .{ .fail = error.ConnectionResetByPeer } }} });
    fio.deinit();
}

// The determinism check compares by step.

/// A task waits long on a sleep while the root makes three short ones, then
/// cancels it: its call returns last, after calls made after it.
pub const Waiting = struct {
    pub fn setUp(_: *Waiting, _: *FaultIo) !void {}

    fn wait(io: Io) Io.Cancelable!void {
        try io.sleep(.fromSeconds(10), .awake);
    }

    pub fn run(_: *Waiting, io: Io) !void {
        var long = try io.concurrent(wait, .{io});
        defer long.cancel(io) catch {};
        for (0..3) |_| try io.sleep(.fromMilliseconds(1), .awake);
    }

    pub fn check(_: *Waiting, _: Io, result: anyerror!void, _: ?shakedown.Injected) !void {
        result catch |err| if (err != error.Canceled) return err;
    }

    pub fn tearDown(_: *Waiting) void {}
};

test "a fault that ends a waiting call early moves its record, and is no nondeterminism" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const Work = struct {
        fn run(base: Io) !void {
            var waiting: Waiting = .{};
            var report = try shakedown.everyFault(testing.allocator, base, &waiting, .{ .errors = &.{}, .short = false, .alloc = false });
            defer report.deinit();
            // A fault on a short sleep fired while the long one waited: its outcome was excused.
            try testing.expect(report.excused > 0);
            try testing.expect(report.runs > 3);
        }
    };
    try simFinished(sim.run(Work.run, .{sim.io()}));
}

/// Writes as many bytes as runs came before, then syncs: a call that returns
/// before a later fault returns differently in each run.
pub const Growing = struct {
    dir: Io.Dir,
    runs: usize = 0,

    pub fn setUp(g: *Growing, _: *FaultIo) !void {
        g.runs += 1;
    }

    pub fn run(g: *Growing, io: Io) !void {
        const file = try g.dir.createFile(io, "growing", .{ .read = true });
        defer file.close(io);
        const bytes = "abcdefghijklmnopqrstuvwxyz";
        try file.writePositionalAll(io, bytes[0..@min(g.runs, bytes.len)], 0);
        try file.sync(io);
    }

    pub fn check(_: *Growing, _: Io, _: anyerror!void, _: ?shakedown.Injected) !void {}

    pub fn tearDown(_: *Growing) void {}
};

test "a call that returned before the fault fired, differently from the clean run, is still nondeterminism" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var growing: Growing = .{ .dir = tmp.dir };
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    try expect.failure(error.Nondeterministic, shakedown.everyFault(testing.allocator, testing.io, &growing, .{ .diagnostics = &report, .short = false, .alloc = false }));
    try testing.expect(report.failure.?.difference != null);
}

/// A group's member waits long on a sleep while the root makes short ones,
/// then awaits the group: a cancel in place of the await goes to the member,
/// whose sleep returns `Canceled` as the fault's own consequence.
pub const Members = struct {
    pub fn setUp(_: *Members, _: *FaultIo) !void {}

    fn member(io: Io) void {
        io.sleep(.fromSeconds(10), .awake) catch |err| switch (err) {
            error.Canceled => {},
        };
    }

    pub fn run(_: *Members, io: Io) !void {
        var group: Io.Group = .init;
        defer group.cancel(io);
        try group.concurrent(io, member, .{io});
        for (0..2) |_| try io.sleep(.fromMilliseconds(1), .awake);
        try group.await(io);
    }

    pub fn check(_: *Members, _: Io, result: anyerror!void, _: ?shakedown.Injected) !void {
        result catch |err| if (err != error.Canceled) return err;
    }

    pub fn tearDown(_: *Members) void {}
};

test "a group's await canceled in place of the call: what its members return for the cancel follows the fault, and is no nondeterminism" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const Work = struct {
        fn run(base: Io) !void {
            var members: Members = .{};
            var report: shakedown.EveryFaultReport = .{};
            defer report.deinit();
            var done = shakedown.everyFault(testing.allocator, base, &members, .{ .errors = &.{}, .short = false, .alloc = false, .diagnostics = &report }) catch |err| {
                if (report.failure) |f| std.debug.print("{t} at {any}, first difference {any}\n{s}\n", .{ f.err, f.injected, f.difference, f.trace });
                return err;
            };
            defer done.deinit();
            // The member's sleep, still waiting when the await's cancel fired, was excused.
            try testing.expect(done.excused > 0);
        }
    };
    try simFinished(sim.run(Work.run, .{sim.io()}));
}

/// Two tasks append a line each to `log`, each by reading it and writing it
/// back a line longer: a task that runs between the other's read and write
/// loses that one's line. What a run leaves depends on the order its tasks
/// ran in, and nothing else.
const Appends = struct {
    /// Whether `check` holds a run without a fault to both lines.
    strict: bool,
    /// What each run left in `log`, in the order the runs were made.
    logs: std.ArrayList([]u8) = .empty,

    pub fn setUp(_: *Appends, fio: *FaultIo) !void {
        try shakedown.Sim.fsOf(fio.io()).?.write("log", "");
    }

    pub fn run(_: *Appends, io: Io) !void {
        var other = try io.concurrent(append, .{ io, "a" });
        const ours = append(io, "b");
        const theirs = other.await(io);
        try ours;
        try theirs;
    }

    fn append(io: Io, line: []const u8) !void {
        const file = try Io.Dir.cwd().openFile(io, "log", .{ .mode = .read_write });
        defer file.close(io);
        var bytes: [8]u8 = undefined;
        const len = try file.readPositional(io, &.{&bytes}, 0);
        @memcpy(bytes[len..][0..line.len], line);
        try file.writePositionalAll(io, bytes[0 .. len + line.len], 0);
    }

    pub fn check(a: *Appends, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        const log = try shakedown.Sim.fsOf(io).?.read(testing.allocator, "log");
        a.logs.append(testing.allocator, log) catch |err| {
            testing.allocator.free(log);
            return err;
        };
        if (injected != null) return;
        try result;
        if (a.strict and log.len != 2) return error.LostLine;
    }

    pub fn tearDown(_: *Appends) void {}

    fn deinit(a: *Appends) void {
        for (a.logs.items) |log| testing.allocator.free(log);
        a.logs.deinit(testing.allocator);
    }

    /// The sweep on a fresh simulation of `seed` for each run.
    fn sweep(a: *Appends, seed: u64, report: *shakedown.EveryFaultReport) shakedown.EveryFaultError!shakedown.EveryFaultReport {
        return shakedown.everyFault(testing.allocator, testing.io, a, .{
            .alloc = false,
            .diagnostics = report,
            .sim = .{ .seed = seed, .schedule = .random, .yield_per_million = 500_000, .watchdog = null },
        });
    }
};

test "on a simulation, every run of a sweep of concurrent tasks takes its seed's order, and other seeds take other orders" {
    var orders: std.StringHashMapUnmanaged(void) = .empty;
    defer orders.deinit(testing.allocator);
    var keep: Appends = .{ .strict = false };
    defer keep.deinit();
    for (0..32) |seed| {
        var appends: Appends = .{ .strict = false };
        defer appends.deinit();
        var report: shakedown.EveryFaultReport = .{};
        defer report.deinit();
        var done = appends.sweep(seed, &report) catch |err| {
            if (report.failure) |f| std.debug.print("seed {d}: {t} at {any}, first difference {any}\n{s}\n", .{ seed, f.err, f.injected, f.difference, f.trace });
            return err;
        };
        defer done.deinit();
        try testing.expect(done.runs > 1);
        // The clean run's log, which the seed's order alone decided.
        const clean = appends.logs.items[0];
        try keep.logs.append(testing.allocator, try testing.allocator.dupe(u8, clean));
        try orders.put(testing.allocator, keep.logs.items[keep.logs.items.len - 1], {});
    }
    // Both lines in either order, or one lost: more than one order was run.
    try testing.expect(orders.count() > 1);
}

test "on a simulation, an order that loses a line is found by some seed, as the clean run's failure" {
    var found = false;
    var passed = false;
    for (0..64) |seed| {
        var appends: Appends = .{ .strict = true };
        defer appends.deinit();
        var report: shakedown.EveryFaultReport = .{};
        defer report.deinit();
        if (appends.sweep(seed, &report)) |done| {
            var kept = done;
            kept.deinit();
            passed = true;
        } else |err| {
            try expect.equal(error.CheckFailed, err);
            const f = report.failure.?;
            try expect.equal(error.LostLine, f.err);
            try expect.equal(@as(?shakedown.Injected, null), f.injected);
            found = true;
        }
        if (found and passed) break;
    }
    try testing.expect(found and passed);
}

test "on a simulation, a sweep repeats under the same seed, run for run" {
    var first: Appends = .{ .strict = false };
    defer first.deinit();
    var second: Appends = .{ .strict = false };
    defer second.deinit();
    var reports: [2]shakedown.EveryFaultReport = .{ .{}, .{} };
    defer for (&reports) |*r| r.deinit();
    var a = try first.sweep(7, &reports[0]);
    defer a.deinit();
    var b = try second.sweep(7, &reports[1]);
    defer b.deinit();
    try expect.equal(a.steps, b.steps);
    try expect.equal(a.runs, b.runs);
    try expect.equal(first.logs.items.len, second.logs.items.len);
    for (first.logs.items, second.logs.items) |x, y| try testing.expectEqualStrings(x, y);
}

// The state a failed call leaves, and the call made again.

/// Two lists that hold an entry each per `run`, made by `setUp` with one.
const Pair = struct {
    how: How,
    gpa: std.mem.Allocator = undefined,
    names: std.ArrayList(u8) = .empty,
    sizes: std.ArrayList(u32) = .empty,
    /// What a failed call may leave behind and `writeState` does not write.
    begun: bool = false,

    const How = enum {
        /// Makes room in both lists, then adds: a call adds twice or fails.
        whole,
        /// Adds to one list, then to the other, which may have no room.
        halfway,
        /// As whole, but notes first that it began, and refuses a second
        /// call until one ends.
        latched,
        /// As whole, but notes first that it is done, and a call made again
        /// does nothing.
        forgetful,
    };

    pub fn setUp(p: *Pair, fio: *FaultIo) !void {
        p.* = .{ .how = p.how, .gpa = try fio.allocator(testing.allocator) };
        errdefer p.tearDown();
        // Room for the first entry alone, so the next must be made.
        try p.names.ensureTotalCapacityPrecise(p.gpa, 1);
        try p.sizes.ensureTotalCapacityPrecise(p.gpa, 1);
        p.names.appendAssumeCapacity('a');
        p.sizes.appendAssumeCapacity(1);
    }

    pub fn run(p: *Pair, io: Io) !void {
        _ = io;
        switch (p.how) {
            .whole => try p.add(),
            .halfway => {
                try p.names.append(p.gpa, 'b');
                try p.sizes.append(p.gpa, 2);
            },
            .latched => {
                if (p.begun) return error.Busy;
                p.begun = true;
                try p.add();
                p.begun = false;
            },
            .forgetful => {
                if (p.begun) return;
                p.begun = true;
                try p.add();
            },
        }
    }

    fn add(p: *Pair) !void {
        try p.names.ensureUnusedCapacity(p.gpa, 1);
        try p.sizes.ensureUnusedCapacity(p.gpa, 1);
        p.names.appendAssumeCapacity('b');
        p.sizes.appendAssumeCapacity(2);
    }

    pub fn writeState(p: *Pair, io: Io, w: *Io.Writer) !void {
        _ = io;
        try w.print("names {s} sizes {any}", .{ p.names.items, p.sizes.items });
    }

    pub fn check(p: *Pair, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        _ = io;
        result catch |err| {
            if (injected == null) return err;
            return;
        };
        if (p.names.items.len != 2 or p.sizes.items.len != 2) return error.NotAdded;
    }

    pub fn tearDown(p: *Pair) void {
        p.names.deinit(p.gpa);
        p.sizes.deinit(p.gpa);
    }
};

test "a call that fails whole leaves the state as it was and succeeds made again, at every fault" {
    var pair: Pair = .{ .how = .whole };
    const report = try shakedown.everyFault(testing.allocator, testing.io, &pair, .{});
    // One allocation for each list: `setUp`'s own are not faulted.
    try expect.equal(@as(u64, 3), report.runs);
    try expect.equal(@as(u64, 2), report.retried);
}

/// The failure of a sweep of `how` that must fail its check, into `report`.
fn pairFails(how: Pair.How, report: *shakedown.EveryFaultReport) !shakedown.EveryFaultReport.Failure {
    var pair: Pair = .{ .how = how };
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &pair, .{ .diagnostics = report }));
    return report.failure.?;
}

test "a call that fails halfway is caught by the state it leaves" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    const failure = try pairFails(.halfway, &report);
    try expect.equal(@as(anyerror, error.StateChanged), failure.err);
    try testing.expect(!failure.retry);
    try expect.equal(shakedown.IoCall.alloc, failure.injected.?.call);
    // The first list's room was refused in the run before, with nothing added yet.
    try expect.equal(@as(u64, 1), report.retried);
    try testing.expect(std.mem.find(u8, failure.trace, "before \"names a sizes") != null);
    try testing.expect(std.mem.find(u8, failure.trace, "after  \"names ab sizes") != null);
}

test "a call that cannot be made again after a failure is caught, and so is one that then does nothing" {
    var latched: shakedown.EveryFaultReport = .{};
    defer latched.deinit();
    const busy = try pairFails(.latched, &latched);
    try expect.equal(@as(anyerror, error.Busy), busy.err);
    try testing.expect(busy.retry);

    var forgetful: shakedown.EveryFaultReport = .{};
    defer forgetful.deinit();
    const skipped = try pairFails(.forgetful, &forgetful);
    // The second call succeeded, and `check` judged what it left.
    try expect.equal(@as(anyerror, error.NotAdded), skipped.err);
    try testing.expect(skipped.retry);
}

/// Replaces a file on a simulated disk. Its state is what the file holds.
const Replace = struct {
    in_place: bool,

    pub fn setUp(_: *Replace, fio: *FaultIo) !void {
        try shakedown.Sim.fsOf(fio.io()).?.write("save", "old");
    }

    pub fn run(r: *Replace, io: Io) !void {
        const dir = Io.Dir.cwd();
        const name = if (r.in_place) "save" else "save.tmp";
        {
            const file = try dir.createFile(io, name, .{});
            defer file.close(io);
            try file.writePositionalAll(io, "new", 0);
            try file.sync(io);
        }
        if (!r.in_place) try dir.rename(name, dir, "save", io);
    }

    pub fn writeState(_: *Replace, io: Io, w: *Io.Writer) !void {
        const held = try shakedown.Sim.fsOf(io).?.read(testing.allocator, "save");
        defer testing.allocator.free(held);
        try w.writeAll(held);
    }

    pub fn check(_: *Replace, io: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        result catch |err| {
            if (injected == null) return err;
            return;
        };
        const held = try shakedown.Sim.fsOf(io).?.read(testing.allocator, "save");
        defer testing.allocator.free(held);
        try testing.expectEqualStrings("new", held);
    }

    pub fn tearDown(_: *Replace) void {}
};

test "on a simulation, a file's contents are a state: replaced by a rename it stands every fault, written in place it does not" {
    const sim: shakedown.Sim.Options = .{ .schedule = .fifo, .watchdog = null };
    var whole: Replace = .{ .in_place = false };
    const report = try shakedown.everyFault(testing.allocator, testing.io, &whole, .{ .sim = sim });
    try testing.expect(report.retried > 4);

    var in_place: Replace = .{ .in_place = true };
    var failed: shakedown.EveryFaultReport = .{};
    defer failed.deinit();
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &in_place, .{ .sim = sim, .diagnostics = &failed }));
    try expect.equal(@as(anyerror, error.StateChanged), failed.failure.?.err);
}

/// Sleeps, and puts a cancel back for its caller before it fails.
const PutsBack = struct {
    canceled: u32 = 0,

    pub fn setUp(_: *PutsBack, _: *FaultIo) !void {}

    pub fn run(p: *PutsBack, io: Io) !void {
        io.sleep(.zero, .awake) catch |err| switch (err) {
            error.Canceled => {
                p.canceled += 1;
                io.recancel();
                return error.Interrupted;
            },
        };
    }

    pub fn writeState(_: *PutsBack, _: Io, _: *Io.Writer) !void {}

    pub fn check(_: *PutsBack, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        if (injected == null) try result else try expect.failure(error.Interrupted, result);
    }

    pub fn tearDown(_: *PutsBack) void {}
};

test "a cancel the failed call puts back does not cancel the call made again" {
    var puts_back: PutsBack = .{};
    const report = try shakedown.everyFault(testing.allocator, testing.io, &puts_back, .{});
    try expect.equal(@as(u64, 1), report.retried);
    try expect.equal(@as(u32, 1), puts_back.canceled);
}

// A peer that falls silent.

/// Asks the other end of a connection and reads the four bytes it answers.
const Asks = struct {
    how: How,
    timeouts: u32 = 0,

    const How = enum {
        /// Gives each read a second, and fails when one takes longer.
        gives_up,
        /// Gives each read a second, and asks once more, on a new connection,
        /// when one takes longer.
        asks_anew,
        /// Waits for each read as long as it takes.
        waits,
        /// Gives each read an hour.
        waits_long,
        /// Gives each read a second, and makes it again when it takes longer.
        never_gives_up,
    };

    pub fn setUp(_: *Asks, _: *FaultIo) !void {}

    pub fn run(a: *Asks, io: Io) !void {
        a.ask(io) catch |err| {
            if (a.how != .asks_anew or err != error.Timeout) return err;
            try a.ask(io);
        };
    }

    fn ask(a: *Asks, io: Io) !void {
        const pair = try Io.net.Socket.createPair(io, .{});
        const near: Io.net.Stream = .{ .socket = pair[0] };
        defer near.close(io);
        var far = try io.concurrent(answer, .{ io, Io.net.Stream{ .socket = pair[1] } });
        defer far.cancel(io) catch {}; // an answer cut off is the asker's to judge
        try write(io, near, "ping");
        const patience: Io.Timeout = switch (a.how) {
            .gives_up, .asks_anew, .never_gives_up => .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } },
            .waits => .none,
            .waits_long => .{ .duration = .{ .raw = .fromSeconds(3600), .clock = .awake } },
        };
        var reply: [4]u8 = undefined;
        var len: usize = 0;
        while (len < reply.len) {
            const n = readWithin(io, near, reply[len..], patience) catch |err| {
                if (err != error.Timeout) return err;
                a.timeouts += 1;
                if (a.how == .never_gives_up) continue;
                return err;
            };
            if (n == 0) return error.Closed;
            len += n;
        }
        try testing.expectEqualStrings("pong", &reply);
    }

    fn answer(io: Io, far: Io.net.Stream) !void {
        defer far.close(io);
        var request: [4]u8 = undefined;
        var len: usize = 0;
        while (len < request.len) {
            var data = [_][]u8{request[len..]};
            const n = try far.read(io, &data);
            if (n == 0) return error.Closed;
            len += n;
        }
        try write(io, far, "pong");
    }

    fn write(io: Io, stream: Io.net.Stream, bytes: []const u8) !void {
        const n = try (try io.operate(.{ .net_write = .{ .socket_handle = stream.socket.handle, .header = bytes, .data = &.{} } })).net_write;
        try expect.equal(bytes.len, n);
    }

    fn readWithin(io: Io, stream: Io.net.Stream, buffer: []u8, patience: Io.Timeout) !usize {
        var data = [_][]u8{buffer};
        var storage: [1]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        defer batch.cancel(io);
        batch.addAt(0, .{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } });
        try batch.awaitConcurrent(io, patience);
        return (try batch.next().?.result.net_read).data_len;
    }

    pub fn check(a: *Asks, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        const fault = injected orelse return result;
        try testing.expect(fault.silent and fault.call == .net_read);
        if (a.how == .asks_anew) return result;
        try expect.failure(error.Timeout, result);
    }

    pub fn tearDown(_: *Asks) void {}

    /// The sweep with silent peers alone, `run` given `within`.
    fn sweep(a: *Asks, within: ?Io.Duration, report: *shakedown.EveryFaultReport) shakedown.EveryFaultError!shakedown.EveryFaultReport {
        return shakedown.everyFault(testing.allocator, testing.io, a, .{
            .errors = &.{},
            .short = false,
            .cancel = false,
            .alloc = false,
            .diagnostics = report,
            .sim = .{ .schedule = .fifo, .watchdog = null },
            .silent_peer = within,
        });
    }
};

test "code that times out its reads ends within its bound, whichever read its peer falls silent at" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var asks: Asks = .{ .how = .gives_up };
    const done = try asks.sweep(.fromSeconds(5), &report);
    // One read on each side: the peer silent there, and after half.
    try expect.equal(@as(u64, 5), done.runs);
    try expect.equal(@as(u32, 4), asks.timeouts);
}

test "a peer is silent on its own connection alone, so code that asks again on a new one is answered" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var asks: Asks = .{ .how = .asks_anew };
    const done = try asks.sweep(.fromSeconds(5), &report);
    try expect.equal(@as(u64, 5), done.runs);
    try expect.equal(@as(u32, 4), asks.timeouts);
}

/// Waits for an event nobody sets, on an object it must give back.
const Abandoned = struct {
    held: ?[]u8 = null,
    set_up: u32 = 0,
    torn_down: u32 = 0,

    pub fn setUp(a: *Abandoned, _: *FaultIo) !void {
        a.held = try testing.allocator.alloc(u8, 16);
        a.set_up += 1;
    }
    pub fn run(_: *Abandoned, io: Io) !void {
        try io.sleep(.fromNanoseconds(1), .awake);
        var never: Io.Event = .unset;
        try never.wait(io);
    }
    pub fn writeState(_: *Abandoned, _: Io, w: *Io.Writer) !void {
        try w.writeAll("a state that takes memory");
    }
    pub fn check(_: *Abandoned, _: Io, _: anyerror!void, _: ?shakedown.Injected) !void {}
    pub fn tearDown(a: *Abandoned) void {
        testing.allocator.free(a.held.?);
        a.held = null;
        a.torn_down += 1;
    }
};

test "a run the simulation ends is torn down as any other" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var ctx: Abandoned = .{};
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &ctx, .{ .diagnostics = &report, .sim = .{ .watchdog = null } }));
    try expect.equal(@as(anyerror, error.Deadlock), report.failure.?.err);
    try expect.equal(@as(u32, 1), ctx.set_up);
    try expect.equal(@as(u32, 1), ctx.torn_down);
}

test "code that waits for its peer without end is found, and so is code that waits past its bound" {
    for ([_]struct { how: Asks.How, err: anyerror }{
        .{ .how = .waits, .err = error.Deadlock },
        .{ .how = .waits_long, .err = error.TimeLimit },
        .{ .how = .never_gives_up, .err = error.TimeLimit },
    }) |case| {
        var report: shakedown.EveryFaultReport = .{};
        defer report.deinit();
        var asks: Asks = .{ .how = case.how };
        try expect.failure(error.CheckFailed, asks.sweep(.fromSeconds(5), &report));
        const failure = report.failure.?;
        try expect.equal(case.err, failure.err);
        try testing.expect(failure.injected.?.silent);
        try testing.expect(failure.injected.?.fault == .stall);
        try expect.equal(shakedown.IoCall.net_read, failure.injected.?.call);
    }
}

test "a silent peer is tried where asked for, and only on a simulation" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var asks: Asks = .{ .how = .waits };
    const done = try asks.sweep(null, &report);
    try expect.equal(@as(u64, 1), done.runs);
    var on_base: shakedown.EveryFaultReport = .{};
    defer on_base.deinit();
    try expect.failure(error.CheckFailed, shakedown.everyFault(testing.allocator, testing.io, &asks, .{ .silent_peer = .fromSeconds(5), .diagnostics = &on_base }));
    try expect.equal(error.NoVirtualTime, on_base.failure.?.err);
    try expect.equal(@as(u64, 0), on_base.runs);
}

/// Takes one connection, or gives up after a second: the accept runs beside
/// a sleep, which ends before the silent accept is called off.
const Takes = struct {
    const Raced = union(enum) { gave_up: Io.Cancelable!void, taken: Io.net.Server.AcceptError!Io.net.Stream };

    pub fn setUp(_: *Takes, _: *FaultIo) !void {}

    pub fn run(_: *Takes, io: Io) !void {
        const address = try Io.net.IpAddress.parseIp4("127.0.0.1", 80);
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        const client = try address.connect(io, .{ .mode = .stream });
        defer client.close(io);
        var buffer: [2]Raced = undefined;
        var race: Io.Select(Raced) = .init(io, &buffer);
        defer while (race.cancel()) |late| switch (late) {
            .gave_up => {},
            .taken => |taken| if (taken) |stream| stream.close(io) else |_| {}, // called off
        };
        try race.concurrent(.gave_up, Io.sleep, .{ io, .fromSeconds(1), .awake });
        try race.concurrent(.taken, Io.net.Server.accept, .{ &server, io });
        switch (try race.await()) {
            .gave_up => |slept| {
                try slept;
                return error.Timeout;
            },
            .taken => |taken| {
                const stream = try taken;
                stream.close(io);
            },
        }
    }

    pub fn check(_: *Takes, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        const fault = injected orelse return result;
        try testing.expect(fault.silent and fault.call == .netAccept and fault.fault == .stall);
        try expect.failure(error.Timeout, result);
    }

    pub fn tearDown(_: *Takes) void {}
};

test "an accept no one connects to is called off by a sleep beside it, which is no nondeterminism" {
    var report: shakedown.EveryFaultReport = .{};
    defer report.deinit();
    var takes: Takes = .{};
    const done = shakedown.everyFault(testing.allocator, testing.io, &takes, .{
        .errors = &.{},
        .short = false,
        .cancel = false,
        .alloc = false,
        .diagnostics = &report,
        .sim = .{ .schedule = .fifo, .watchdog = null },
        .silent_peer = .fromSeconds(5),
    }) catch |err| {
        if (report.failure) |f| std.debug.print("{t} at {any}, first difference {any}\n{s}\n", .{ f.err, f.injected, f.difference, f.trace });
        return err;
    };
    try expect.equal(@as(u64, 2), done.runs);
    // The sleep's end, where the clean run canceled it, was excused.
    try testing.expect(done.excused > 0);
}

/// One call on a connection `setUp` made: takes the greeting, or fails and
/// leaves it to be taken. It holds the call made again to a peer heard again.
const Greeted = struct {
    pair: ?[2]Io.net.Socket = null,
    io: Io = undefined,
    greeted: bool = false,

    pub fn setUp(g: *Greeted, fio: *FaultIo) !void {
        g.io = fio.io();
        g.greeted = false;
        g.pair = try Io.net.Socket.createPair(g.io, .{});
        try Asks.write(g.io, .{ .socket = g.pair.?[1] }, "hi");
    }

    pub fn run(g: *Greeted, io: Io) !void {
        var greeting: [2]u8 = undefined;
        const patience: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } };
        const n = try Asks.readWithin(io, .{ .socket = g.pair.?[0] }, &greeting, patience);
        if (n > 0) g.greeted = true;
    }

    pub fn writeState(g: *Greeted, _: Io, w: *Io.Writer) !void {
        try w.print("greeted {}", .{g.greeted});
    }

    pub fn check(g: *Greeted, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        if (result) |_| try testing.expect(g.greeted) else |err| if (injected == null or err != error.Timeout) return err;
    }

    pub fn tearDown(g: *Greeted) void {
        for (g.pair.?) |socket| socket.close(g.io);
    }
};

test "a call that timed out on a silent peer is made again with the peer heard" {
    var greeted: Greeted = .{};
    const done = try shakedown.everyFault(testing.allocator, testing.io, &greeted, .{
        .errors = &.{},
        .short = false,
        .cancel = false,
        .alloc = false,
        .sim = .{ .schedule = .fifo, .watchdog = null },
        .silent_peer = .fromSeconds(1),
    });
    // Silent at once, the call fails and is made again; after half, it is greeted.
    try expect.equal(@as(u64, 3), done.runs);
    try expect.equal(@as(u64, 1), done.retried);
}

/// Runs a program that reads its input to the end, and kills it on every
/// error, as code that starts processes does.
const Feeding = struct {
    ending: Ending,

    const Ending = enum {
        /// The reader is given its input, and waited for.
        fed,
        /// The reader is killed as it waits, unless the sleep before that is
        /// cut short.
        killed,
    };

    fn read(init: std.process.Init) !void {
        var buffer: [16]u8 = undefined;
        var r = Io.File.stdin().reader(init.io, &buffer);
        _ = try r.interface.discardRemaining();
    }

    pub fn setUp(_: *Feeding, fio: *FaultIo) !void {
        var programs = shakedown.Sim.programsOf(fio.io()).?;
        try programs.register("reader", read, .{});
    }

    pub fn run(f: *Feeding, io: Io) !void {
        var child = try std.process.spawn(io, .{ .argv = &.{"reader"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
        errdefer child.kill(io);
        // The reader waits for its input by the end of this.
        try io.sleep(.fromMilliseconds(1), .awake);
        switch (f.ending) {
            .fed => try child.stdin.?.writeStreamingAll(io, "line\n"),
            .killed => if (io.sleep(.fromMilliseconds(1), .awake)) |_| return child.kill(io) else |_| {},
        }
        child.stdin.?.close(io);
        child.stdin = null;
        _ = try child.wait(io);
    }

    pub fn check(_: *Feeding, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        if (injected == null) try result;
    }

    pub fn tearDown(_: *Feeding) void {}
};

test "a process killed in a call for the fault, or in the clean run alone, made the clean run's calls all the same" {
    for ([_]Feeding.Ending{ .fed, .killed }) |ending| {
        var feeding: Feeding = .{ .ending = ending };
        var report: shakedown.EveryFaultReport = .{};
        defer report.deinit();
        const done = shakedown.everyFault(testing.allocator, testing.io, &feeding, .{
            .sim = .{ .schedule = .fifo, .watchdog = null },
            .diagnostics = &report,
        }) catch |err| {
            if (report.failure) |failure| std.debug.print("{t} failed at {any}: {t}\n{s}", .{ ending, failure.injected, failure.err, failure.trace });
            return err;
        };
        try testing.expect(done.excused > 0);
        // Killed in the clean run, the reader leaves a call no fault is tried at, and the report says so.
        try testing.expect((done.untried > 0) == (ending == .killed));
    }
}

/// A seam whose one raw call can fail in more ways than most.
const Fragile = struct {
    fio: *FaultIo = undefined,
    const faults: [40]shakedown.IoFault = @splat(.{ .fail = error.InputOutput });

    pub fn setUp(s: *Fragile, fio: *FaultIo) !void {
        s.fio = fio;
    }

    pub fn run(s: *Fragile, _: Io) !void {
        const begun = s.fio.beginForeign(Raw, .barrier, "journal");
        s.fio.endForeign(begun, if (begun.fault) |fault| .{ .err = fault.fail } else .{ .ok = 0 });
    }

    pub fn check(_: *Fragile, _: Io, result: anyerror!void, _: ?shakedown.Injected) !void {
        try result;
    }

    pub fn tearDown(_: *Fragile) void {}

    pub fn faultsFor(_: *Fragile, _: shakedown.IoTrace.Record) []const shakedown.IoFault {
        return &faults;
    }
};

test "every fault a context names for a call is tried, however many" {
    var fragile: Fragile = .{};
    const report = try shakedown.everyFault(testing.allocator, testing.io, &fragile, .{});
    try expect.equal(@as(u64, 1 + Fragile.faults.len), report.runs);
}
