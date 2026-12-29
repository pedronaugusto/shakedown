//! The simulation's tasks where a cancel, a wake and a start meet: each as
//! std's threaded Io has it, whatever the order.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const t = std.testing;
const shakedown = @import("shakedown.zig");
const Sim = shakedown.Sim;
const FaultIo = shakedown.FaultIo;

const quiet: Sim.Options = .{ .schedule = .fifo, .watchdog = null, .spurious_wake_per_million = 0 };

/// Waits until it is canceled, and says that it was.
fn forever(io: Io, canceled: *bool) Io.Cancelable!void {
    var never: Io.Event = .unset;
    never.wait(io) catch |err| {
        canceled.* = true;
        return err;
    };
}

/// Two tasks wait for a mutex; the holder unlocks it once the first is
/// canceled and before that one has run.
const Handover = struct {
    mutex: Io.Mutex = .init,
    canceled: Io.Event = .unset,
    first_got: bool = false,
    second_got: bool = false,

    fn wait(h: *Handover, io: Io, got: *bool) Io.Cancelable!void {
        try h.mutex.lock(io);
        got.* = true;
        h.mutex.unlock(io);
    }

    fn cancelFirst(h: *Handover, io: Io, first: *Io.Future(Io.Cancelable!void)) void {
        // The holder is ready before the canceled one is.
        h.canceled.set(io);
        first.cancel(io) catch {}; // the waiter's own flag says whether it got the lock
    }

    fn hold(h: *Handover, io: Io) !void {
        try h.mutex.lock(io);
        var first = try io.concurrent(wait, .{ h, io, &h.first_got });
        var second = try io.concurrent(wait, .{ h, io, &h.second_got });
        try io.sleep(.fromMilliseconds(1), .awake);
        var canceler = try io.concurrent(cancelFirst, .{ h, io, &first });
        try h.canceled.wait(io);
        h.mutex.unlock(io);
        canceler.await(io);
        try second.await(io);
    }
};

test "a wake goes to a task still waiting, past one a cancel has ended the wait of" {
    const sim = try Sim.init(t.allocator, quiet);
    defer sim.deinit();
    var h: Handover = .{};
    try expect.equal(Sim.Outcome.finished, sim.run(Handover.hold, .{ &h, sim.io() }));
    try t.expect(!h.first_got and h.second_got);
}

const EarlyCancel = struct {
    fn awaits(io: Io, canceled: *bool) !void {
        var child = try io.concurrent(forever, .{ io, canceled });
        try child.await(io);
    }

    fn joins(io: Io, canceled: *bool) !void {
        var group: Io.Group = .init;
        try group.concurrent(io, adds, .{ io, &group, canceled });
        try group.await(io);
    }

    /// Adds a member without passing a cancelation point.
    fn adds(io: Io, group: *Io.Group, canceled: *bool) Io.Cancelable!void {
        group.concurrent(io, forever, .{ io, canceled }) catch unreachable; // unreachable: the simulation has a task for it
    }

    fn future(io: Io, comptime f: anytype, canceled: *bool) !void {
        var parent = try io.concurrent(f, .{ io, canceled });
        // Before the task has run, so before it waits.
        try expect.failure(error.Canceled, parent.cancel(io));
    }

    fn canceledGroup(io: Io, canceled: *bool) !void {
        var g: Io.Group = .init;
        try g.concurrent(io, adds, .{ io, &g, canceled });
        g.cancel(io);
    }
};

test "a cancel requested before a task awaits another passes to the awaited one" {
    const sim = try Sim.init(t.allocator, quiet);
    defer sim.deinit();
    var canceled = false;
    const Root = struct {
        fn run(io: Io, flag: *bool) !void {
            try EarlyCancel.future(io, EarlyCancel.awaits, flag);
        }
    };
    try expect.equal(Sim.Outcome.finished, sim.run(Root.run, .{ sim.io(), &canceled }));
    try t.expect(canceled);
}

test "a member added to a group after the group was canceled is canceled too" {
    const Root = struct {
        fn joined(io: Io, flag: *bool) !void {
            try EarlyCancel.future(io, EarlyCancel.joins, flag);
        }
    };
    inline for (.{ EarlyCancel.canceledGroup, Root.joined }) |root| {
        const sim = try Sim.init(t.allocator, quiet);
        defer sim.deinit();
        var canceled = false;
        try expect.equal(Sim.Outcome.finished, sim.run(root, .{ sim.io(), &canceled }));
        try t.expect(canceled);
    }
}

const Deferred = struct {
    fn mark(ran: *bool) void {
        ran.* = true;
    }

    fn add(io: Io, group: *Io.Group, ran: *bool) void {
        group.async(io, mark, .{ran});
    }

    fn root(io: Io, ran: *bool) !void {
        var group: Io.Group = .init;
        group.async(io, add, .{ io, &group, ran });
        try group.await(io);
    }
};

test "a deferred member that a member adds while the group is awaited runs" {
    var options = quiet;
    options.async_start = .deferred;
    const sim = try Sim.init(t.allocator, options);
    defer sim.deinit();
    var ran = false;
    try expect.equal(Sim.Outcome.finished, sim.run(Deferred.root, .{ sim.io(), &ran }));
    try t.expect(ran);
}

test "a group that was awaited on another Io is awaited and canceled in a simulation" {
    const Root = struct {
        fn run(io: Io, awaited: *Io.Group, canceled: *Io.Group, ran: *[2]bool) !void {
            awaited.async(io, Deferred.mark, .{&ran[0]});
            try awaited.await(io);
            canceled.async(io, Deferred.mark, .{&ran[1]});
            canceled.cancel(io);
        }
    };
    var groups: [2]Io.Group = @splat(.init);
    var ran: [2]bool = @splat(false);
    for (&groups, &ran) |*group, *flag| {
        group.async(t.io, Deferred.mark, .{flag});
        try group.await(t.io);
    }
    // An empty group's state is the implementation's to leave as it was.
    for (&groups) |*group| group.state = std.math.maxInt(usize);
    ran = @splat(false);
    const sim = try Sim.init(t.allocator, quiet);
    defer sim.deinit();
    try expect.equal(Sim.Outcome.finished, sim.run(Root.run, .{ sim.io(), &groups[0], &groups[1], &ran }));
    try t.expect(ran[0] and ran[1]);
}

test "the test's own task is on no node, whichever node's Io the test called last" {
    const sim = try Sim.init(t.allocator, quiet);
    defer sim.deinit();
    const b = try sim.node("b", .{});
    try Io.Dir.cwd().createDirPath(b.io(), "data");
    const Root = struct {
        fn idle() void {}

        fn run(s: *Sim, node: *Sim.Node) !void {
            node.kill();
            try node.restart(idle, .{});
            try s.io().sleep(.fromMilliseconds(1), .awake);
        }
    };
    try expect.equal(Sim.Outcome.finished, sim.run(Root.run, .{ sim, b }));
}

const Setup = struct {
    done: bool = false,
    seen: ?bool = null,

    fn child(s: *Setup) void {
        s.seen = s.done;
    }

    fn root(s: *Setup, io: Io) !void {
        var task = try io.concurrent(child, .{s});
        for (0..10) |_| _ = Io.Timestamp.now(io, .awake);
        s.done = true;
        task.await(io);
    }
};

test "under pct a task of a higher priority runs as soon as it is ready, with no change point" {
    var early: u32 = 0;
    const seeds = 200;
    for (0..seeds) |seed| {
        const sim = try Sim.init(t.allocator, .{ .seed = seed, .schedule = .{ .pct = .{ .depth = 1 } }, .watchdog = null });
        defer sim.deinit();
        var s: Setup = .{};
        try expect.equal(Sim.Outcome.finished, sim.run(Setup.root, .{ &s, sim.io() }));
        early += @intFromBool(!s.seen.?);
    }
    // About half the seeds rank the child above its parent.
    try t.expect(early > seeds / 4 and early < seeds * 3 / 4);
}

const Chosen = struct {
    started: bool = false,

    fn program(_: std.process.Init) !void {}

    fn root(c: *Chosen, io: Io, node: Io) !void {
        c.started = true;
        var child = try std.process.spawn(node, .{ .argv = &.{"program"} });
        try io.checkCancel();
        _ = try child.wait(node);
    }
};

test "a node killed between steps takes a process that was chosen to run next, and the run goes on" {
    for (0..32) |seed| {
        const sim = try Sim.init(t.allocator, .{ .seed = seed, .schedule = .{ .bounded = .{} }, .watchdog = null });
        defer sim.deinit();
        const b = try sim.node("b", .{});
        try sim.programs().register("program", Chosen.program, .{});
        var c: Chosen = .{};
        try sim.start(Chosen.root, .{ &c, sim.io(), b.io() });
        var killed = false;
        const outcome = while (true) {
            if (sim.step()) |o| break o;
            if (c.started and !killed) {
                b.kill();
                killed = true;
            }
        };
        try expect.equal(Sim.Outcome.finished, outcome);
        try t.expect(killed);
    }
}

/// Two tasks that each block their cancels, the second while the first sleeps.
const Apart = struct {
    first_was: ?Io.CancelProtection = null,
    second_was: ?Io.CancelProtection = null,

    fn first(a: *Apart, io: Io) Io.Cancelable!void {
        a.first_was = io.swapCancelProtection(.blocked);
        try io.sleep(.fromMilliseconds(1), .awake);
    }

    fn second(a: *Apart, io: Io) void {
        a.second_was = io.swapCancelProtection(.blocked);
    }

    fn root(a: *Apart, io: Io) !void {
        var one = try io.concurrent(first, .{ a, io });
        var two = try io.concurrent(second, .{ a, io });
        two.await(io);
        try one.await(io);
    }
};

test "a FaultIo laid over a simulation keeps the cancel protection of each simulated task apart, and takes no step of its own" {
    var steps: [2]u64 = undefined;
    for (&steps, [_]bool{ false, true }) |*made, laid| {
        const sim = try Sim.init(t.allocator, quiet);
        defer sim.deinit();
        const fio = try FaultIo.init(t.allocator, sim.io(), .{});
        defer fio.deinit();
        var a: Apart = .{};
        try expect.equal(Sim.Outcome.finished, sim.run(Apart.root, .{ &a, if (laid) fio.io() else sim.io() }));
        try expect.equal(@as(?Io.CancelProtection, .unblocked), a.first_was);
        try expect.equal(@as(?Io.CancelProtection, .unblocked), a.second_was);
        made.* = sim.steps();
    }
    try expect.equal(steps[0], steps[1]);
}

/// Starts tasks through a `FaultIo` of its own, as a seam does.
const Seamed = struct {
    fio: ?*FaultIo = null,

    fn nothing() void {}

    pub fn setUp(s: *Seamed, sim: *Sim) !void {
        s.fio = try FaultIo.init(t.allocator, sim.io(), .{});
    }
    pub fn run(s: *Seamed, _: Io) !void {
        const io = s.fio.?.io();
        for (0..2) |_| {
            var task = try io.concurrent(nothing, .{});
            task.await(io);
        }
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = "f", .data = "x" });
    }
    pub fn tearDown(s: *Seamed) void {
        if (s.fio) |f| f.deinit();
        s.fio = null;
    }
    pub fn recover(_: *Seamed, _: Io, _: std.mem.Allocator) !void {}
    pub fn check(_: *Seamed, _: Io, _: std.mem.Allocator) !void {}
};

test "a run cut where it starts a task through a FaultIo leaves nothing for the runs after it" {
    var s: Seamed = .{};
    const report = try shakedown.everyCrash(t.allocator, &s, .{ .sim = .{ .watchdog = null } });
    try t.expect(report.steps > 4);
}
