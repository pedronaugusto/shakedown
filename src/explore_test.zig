//! `explore` from outside: every run within the bounds, once; preemptions
//! as the bound; orders that differ only in independent steps searched once;
//! a body that depends on something besides its source caught.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const t = std.testing;
const shakedown = @import("shakedown.zig");
const Case = shakedown.Case;

fn explored(comptime body: anytype, ctx: anytype, options: shakedown.ExploreOptions) !shakedown.Exploration {
    return shakedown.explore(t.allocator, ctx, body, options);
}

const Pairs = struct {
    seen: [3][3]u32 = @splat(@splat(0)),

    fn body(p: *Pairs, c: *Case) !void {
        const a = c.source.belowIndex(2);
        const b = c.source.belowIndex(2);
        p.seen[a][b] += 1;
    }
};

test "every choice is made once, depth first" {
    var p: Pairs = .{};
    const result = try explored(Pairs.body, &p, .{});
    try t.expect(result.complete);
    try expect.equal(@as(u64, 9), result.runs);
    for (p.seen) |row| for (row) |count| try expect.equal(@as(u32, 1), count);
}

const Wide = struct {
    fn body(_: void, c: *Case) !void {
        // More alternatives than the search spans: held at the simplest.
        if (c.source.below(1000) != 0) return error.NotHeld;
        _ = c.source.below(1);
    }
};

test "a search that discards every run has checked nothing" {
    const Never = struct {
        fn unsatisfiable(_: void, c: *Case) !void {
            _ = c.source.below(1);
            return error.Unsatisfiable;
        }
        fn long(_: void, c: *Case) !void {
            for (0..10) |_| _ = c.source.below(1);
            return error.Broken;
        }
    };
    try expect.failure(error.Unsatisfiable, explored(Never.unsatisfiable, {}, .{}));
    try expect.failure(error.Unsatisfiable, explored(Never.long, {}, .{ .max_choices = 8 }));
}

test "a search that cut a run at max_choices is not complete, and one whose body turned a run down is" {
    const Some = struct {
        fn long(_: void, c: *Case) !void {
            if (c.source.below(1) == 1) for (0..10) |_| {
                _ = c.source.below(1);
            };
        }
        fn filtered(_: void, c: *Case) !void {
            if (c.source.below(1) == 1) return error.Unsatisfiable;
        }
    };
    try t.expect(!(try explored(Some.long, {}, .{ .max_choices = 8 })).complete);
    try t.expect((try explored(Some.filtered, {}, .{})).complete);
}

test "a choice of more alternatives than max_branch keeps its simplest value" {
    const result = try explored(Wide.body, {}, .{ .max_branch = 16 });
    try expect.equal(@as(u64, 2), result.runs);
    try expect.equal(@as(u64, 1), result.held);
}

/// Two tasks add to a counter by reading it, making a call, and writing it
/// back: an update is lost only if a task is preempted at that call.
const Counter = struct {
    value: u32 = 0,

    fn add(c: *Counter, io: Io) Io.Cancelable!void {
        const seen = c.value;
        try io.checkCancel();
        c.value = seen + 1;
    }

    fn twice(c: *Counter, io: Io) !void {
        var a = try io.concurrent(add, .{ c, io });
        var b = try io.concurrent(add, .{ c, io });
        try a.await(io);
        try b.await(io);
        if (c.value != 2) return error.LostUpdate;
    }

    fn body(_: void, c: *Case) !void {
        var counter: Counter = .{};
        const sim = try c.sim(.{});
        switch (sim.run(twice, .{ &counter, sim.io() })) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
    }
};

test "a lost update that needs a preemption is not there without one, and is found with one" {
    const none = try explored(Counter.body, {}, .{ .preemptions = 0 });
    try t.expect(none.complete);
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, explored(Counter.body, {}, .{ .preemptions = 1, .diagnostics = &report }));
    defer report.deinit();
    try expect.equal(error.LostUpdate, report.err);
}

/// Three tasks, each through a few calls of its own, with a shared result.
const Three = struct {
    order: [12]u8 = undefined,
    len: usize = 0,

    fn work(s: *Three, io: Io, id: u8) Io.Cancelable!void {
        for (0..2) |_| {
            try io.checkCancel();
            s.order[s.len] = id;
            s.len += 1;
        }
    }

    fn all(s: *Three, io: Io) !void {
        var group: Io.Group = .init;
        for (0..3) |i| try group.concurrent(io, work, .{ s, io, @as(u8, @intCast(i)) });
        try group.await(io);
    }

    fn body(orders: *std.StringHashMapUnmanaged(void), c: *Case) !void {
        var s: Three = .{};
        const sim = try c.sim(.{});
        if (sim.run(all, .{ &s, sim.io() }) != .finished) return error.Unexpected;
        const key = try t.allocator.dupe(u8, s.order[0..s.len]);
        const gop = try orders.getOrPut(t.allocator, key);
        if (gop.found_existing) t.allocator.free(key);
    }
};

fn distinctOrders(options: shakedown.ExploreOptions) !struct { runs: u64, orders: usize } {
    var orders: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = orders.keyIterator();
        while (it.next()) |k| t.allocator.free(k.*);
        orders.deinit(t.allocator);
    }
    const result = try explored(Three.body, &orders, options);
    try t.expect(result.complete);
    return .{ .runs = result.runs, .orders = orders.count() };
}

test "with shared memory, the reduction searches every order the full search does" {
    for (0..3) |preemptions| {
        const full = try distinctOrders(.{ .preemptions = @intCast(preemptions), .reduction = .none });
        const reduced = try distinctOrders(.{ .preemptions = @intCast(preemptions) });
        try expect.equal(full.orders, reduced.orders);
        try t.expect(reduced.runs <= full.runs);
    }
}

/// Three tasks that wait on one futex, and are woken in the order they
/// came. The second to run may draw a choice, only if it read the flag before
/// the first set it and still queued behind it: one preemption, between the
/// read and the wait, and the third task after both.
const Queued = struct {
    word: u32 = 0,
    flag: bool = false,
    first: ?u8 = null,
    woken: u8 = 0,
    found: bool = false,

    fn wait(q: *Queued, io: Io, id: u8) Io.Cancelable!void {
        try io.futexWait(u32, &q.word, 0);
        if (q.first == null) q.first = id;
        q.woken += 1;
    }

    fn reads(q: *Queued, io: Io, source: *shakedown.Source) Io.Cancelable!void {
        const set = q.flag;
        try q.wait(io, 0);
        if (!set and q.first == 1 and q.woken == 2 and source.below(1) == 1) q.found = true;
    }

    fn sets(q: *Queued, io: Io) Io.Cancelable!void {
        q.flag = true;
        try q.wait(io, 1);
    }

    fn root(q: *Queued, io: Io, source: *shakedown.Source) !void {
        var a = try io.concurrent(reads, .{ q, io, source });
        var b = try io.concurrent(sets, .{ q, io });
        var c = try io.concurrent(wait, .{ q, io, 2 });
        for (0..3) |_| {
            try io.sleep(.fromSeconds(1), .awake);
            io.futexWake(u32, &q.word, 1);
        }
        try a.await(io);
        try b.await(io);
        try c.await(io);
        if (q.found) return error.Found;
    }

    fn body(_: void, c: *Case) !void {
        var q: Queued = .{};
        const sim = try c.sim(.{});
        switch (sim.run(root, .{ &q, sim.io(), c.source })) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
    }
};

test "a choice below an order that needs the last preemption is tried, though its task was tried first before" {
    for ([_]@FieldType(shakedown.ExploreOptions, "reduction"){ .none, .partial_order }) |reduction| {
        var report: shakedown.CheckReport = undefined;
        try expect.failure(error.PropertyFailed, explored(Queued.body, {}, .{ .preemptions = 1, .reduction = reduction, .diagnostics = &report }));
        defer report.deinit();
        try expect.equal(error.Found, report.err);
    }
    try t.expect((try explored(Queued.body, {}, .{ .preemptions = 0 })).complete);
}

/// Nodes that each work through calls on their own disk, then send one
/// message to a collector: only the order the messages arrive in matters.
const Nodes = struct {
    const port = 7000;

    fn worker(io: Io, id: u8, collector: Io.net.IpAddress) !void {
        const dir = Io.Dir.cwd();
        for (0..2) |i| {
            var name: [8]u8 = undefined;
            try dir.writeFile(io, .{ .sub_path = try std.mem.print(&name, "f{d}", .{i}), .data = "x" });
        }
        // The collector may not listen yet: a search finds that order.
        var stream = while (true) break collector.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
            error.ConnectionRefused => {
                try io.sleep(.fromMilliseconds(1), .awake);
                continue;
            },
            else => return err,
        };
        defer stream.close(io);
        var buffer: [8]u8 = undefined;
        var w = stream.writer(io, &buffer);
        try w.interface.writeByte(id);
        try w.interface.flush();
    }

    fn collect(io: Io, listen: Io.net.IpAddress, out: *[2]u8) !void {
        var server = try listen.listen(io, .{});
        defer server.deinit(io);
        for (out) |*slot| {
            var stream = try server.accept(io);
            defer stream.close(io);
            var buffer: [8]u8 = undefined;
            var r = stream.reader(io, &buffer);
            slot.* = try r.interface.takeByte();
        }
    }

    fn body(firsts: *[2]u32, c: *Case) !void {
        const sim = try c.sim(.{});
        const address: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 9 }, .port = port } };
        const collector = try sim.node("collector", .{ .addresses = &.{address} });
        const a = try sim.node("a", .{});
        const b = try sim.node("b", .{});
        var out: [2]u8 = undefined;
        try collector.restart(collect, .{ collector.io(), address, &out });
        try a.restart(worker, .{ a.io(), 0, address });
        try b.restart(worker, .{ b.io(), 1, address });
        const Root = struct {
            fn run(io: Io) !void {
                try io.sleep(.fromSeconds(60), .awake);
            }
        };
        switch (sim.run(Root.run, .{sim.io()})) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
        firsts[out[0]] += 1;
    }
};

test "nodes that share no memory: steps on different nodes are searched in one order unless they meet" {
    var shared: [2]u32 = @splat(0);
    const full = try explored(Nodes.body, &shared, .{ .preemptions = 1, .max_runs = 100_000 });
    var isolated: [2]u32 = @splat(0);
    const reduced = try explored(Nodes.body, &isolated, .{ .preemptions = 1, .memory = .per_process });
    try t.expect(full.complete and reduced.complete);
    // Either worker's message can arrive first, in both searches.
    try t.expect(shared[0] > 0 and shared[1] > 0);
    try t.expect(isolated[0] > 0 and isolated[1] > 0);
    try t.expect(reduced.runs * 3 < full.runs);
}

/// Nodes that share no memory, each sending the collector its number in one
/// datagram: which comes first is up to the schedule alone.
const Senders = struct {
    /// Who came first, over the search.
    firsts: [2]u32 = @splat(0),
    /// 0 sends in a task that a node's own task starts and awaits.
    nested: bool,
    /// Fails a run in which this one came first and a choice was 1.
    failing: ?u8 = null,

    const Address = Io.net.IpAddress;

    fn at(node: u8, port: u16) Address {
        return .{ .ip4 = .{ .bytes = .{ 10, 0, 1, node }, .port = port } };
    }

    fn send(io: Io, id: u8) !void {
        const socket = try at(id, 1).bind(io, .{ .mode = .dgram });
        defer socket.close(io);
        try socket.send(io, &at(9, 1), &.{id});
    }

    fn nest(io: Io, id: u8) !void {
        var task = try io.concurrent(send, .{ io, id });
        try task.await(io);
    }

    fn collect(io: Io, socket: Io.net.Socket, first: *?u8) !void {
        var buffer: [1]u8 = undefined;
        for (0..2) |_| {
            const message = try socket.receive(io, &buffer);
            if (first.* == null) first.* = message.data[0];
        }
    }

    fn body(s: *Senders, c: *Case) !void {
        const sim = try c.sim(.{});
        const collector = try sim.node("collector", .{ .addresses = &.{at(9, 0)} });
        const one = try sim.node("one", .{ .addresses = &.{at(1, 0)} });
        const zero = try sim.node("zero", .{ .addresses = &.{at(0, 0)} });
        const socket = try at(9, 1).bind(collector.io(), .{ .mode = .dgram });
        var first: ?u8 = null;
        try collector.restart(collect, .{ collector.io(), socket, &first });
        try one.restart(send, .{ one.io(), 1 });
        if (s.nested) try zero.restart(nest, .{ zero.io(), 0 }) else try zero.restart(send, .{ zero.io(), 0 });
        const Root = struct {
            fn run(io: Io) !void {
                try io.sleep(.fromSeconds(1), .awake);
            }
        };
        switch (sim.run(Root.run, .{sim.io()})) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
        s.firsts[first.?] += 1;
        if (s.failing) |id| if (first.? == id and c.source.below(1) == 1) return error.Found;
    }
};

test "with separate memories, a choice made after either order is tried in both" {
    for ([_]u8{ 0, 1 }) |failing| {
        for ([_]@FieldType(shakedown.ExploreOptions, "memory"){ .shared, .per_process }) |memory| {
            var senders: Senders = .{ .nested = false, .failing = failing };
            var report: shakedown.CheckReport = undefined;
            try expect.failure(error.PropertyFailed, explored(Senders.body, &senders, .{ .preemptions = 0, .memory = memory, .diagnostics = &report }));
            defer report.deinit();
            try expect.equal(error.Found, report.err);
        }
    }
}

test "with separate memories, a task that is yet to start when another is chosen is still tried first" {
    var full: Senders = .{ .nested = true };
    try t.expect((try explored(Senders.body, &full, .{ .preemptions = 0, .reduction = .none })).complete);
    var reduced: Senders = .{ .nested = true };
    try t.expect((try explored(Senders.body, &reduced, .{ .preemptions = 0, .memory = .per_process })).complete);
    for (full.firsts, reduced.firsts) |by_all, by_some| {
        try t.expect(by_all > 0);
        try t.expect(by_some > 0);
    }
}

var drift: u64 = 0;

const Drifting = struct {
    fn body(_: void, c: *Case) !void {
        // A choice whose alternatives depend on a run before: not a function
        // of the source.
        drift += 1;
        _ = c.source.below(1 + drift % 2);
        _ = c.source.below(1);
    }
};

test "a body whose choices change between runs of one tape is reported" {
    drift = 0;
    try expect.failure(error.Nondeterministic, explored(Drifting.body, {}, .{}));
}

test "a run that ends before the choice it was to change, or is offered another number of too many, is reported" {
    const Once = struct {
        fn ends(runs: *u32, c: *Case) !void {
            runs.* += 1;
            if (runs.* == 1) _ = c.source.below(1);
        }
        fn held(runs: *u32, c: *Case) !void {
            runs.* += 1;
            _ = c.source.below(1000 + runs.*);
            _ = c.source.below(1);
        }
    };
    var runs: u32 = 0;
    try expect.failure(error.Nondeterministic, explored(Once.ends, &runs, .{}));
    runs = 0;
    try expect.failure(error.Nondeterministic, explored(Once.held, &runs, .{}));
}

/// A simulated process and its parent, each with work of its own, meeting
/// at the pipe: under `per_process`, their own steps are not interleaved.
const Piped = struct {
    fn child(init: std.process.Init) !void {
        for (0..3) |_| try init.io.checkCancel();
        try Io.File.stdout().writeStreamingAll(init.io, "done");
    }

    fn parent(io: Io) !void {
        var c = try std.process.spawn(io, .{ .argv = &.{"child"}, .stdout = .pipe });
        for (0..3) |_| try io.checkCancel();
        var buffer: [8]u8 = undefined;
        var r = c.stdout.?.reader(io, &buffer);
        var got: [4]u8 = undefined;
        try r.interface.readSliceAll(&got);
        if (!std.mem.eql(u8, &got, "done")) return error.Garbled;
        _ = try c.wait(io);
    }

    fn body(_: void, c: *Case) !void {
        const sim = try c.sim(.{});
        try sim.programs().register("child", child, .{});
        switch (sim.run(parent, .{sim.io()})) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
    }
};

test "a process and its parent are searched as separate memories" {
    const full = try explored(Piped.body, {}, .{ .preemptions = 2 });
    const reduced = try explored(Piped.body, {}, .{ .preemptions = 2, .memory = .per_process });
    try t.expect(full.complete and reduced.complete);
    try t.expect(reduced.runs < full.runs);
}

/// A poll that may leave its operation for later, each time: unbounded but
/// for the delay bound.
const Polls = struct {
    fn body(longest: *u32, c: *Case) !void {
        var polls: u32 = 1;
        while (c.source.below(1) == 1) polls += 1;
        longest.* = @max(longest.*, polls);
    }
};

test "the delay bound makes a body that can always wait once more finite" {
    var longest: u32 = 0;
    const result = try explored(Polls.body, &longest, .{ .max_deviations = 3 });
    try t.expect(result.complete);
    try expect.equal(@as(u64, 4), result.runs);
    try expect.equal(@as(u32, 4), longest);
}

/// Tasks that draw choices of their own between calls, with spurious wakes
/// allowed: data choices made below schedule choices, the shape whose first
/// steps a search records after deeper choices were made.
const Mixed = struct {
    mutex: Io.Mutex = .init,
    seen: u32 = 0,

    fn work(m: *Mixed, io: Io, source: *shakedown.Source) Io.Cancelable!void {
        try m.mutex.lock(io);
        defer m.mutex.unlock(io);
        if (source.below(1) == 1) try io.checkCancel();
        m.seen += 1;
    }

    fn all(m: *Mixed, io: Io, source: *shakedown.Source) !void {
        var group: Io.Group = .init;
        for (0..3) |_| try group.concurrent(io, work, .{ m, io, source });
        try group.await(io);
        if (m.seen != 3) return error.Lost;
    }

    fn body(_: void, c: *Case) !void {
        var m: Mixed = .{};
        const sim = try c.sim(.{});
        switch (sim.run(all, .{ &m, sim.io(), c.source })) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
    }
};

test "a search through choices drawn under schedule choices completes" {
    const reduced = try explored(Mixed.body, {}, .{ .spurious_wakes = 1 });
    const full = try explored(Mixed.body, {}, .{ .spurious_wakes = 1, .reduction = .none });
    try t.expect(reduced.complete and full.complete);
    try t.expect(reduced.runs <= full.runs);
}

/// `Counter` with the lost update as a point to reach rather than a
/// failure: a search with a preemption reaches it, one without does not.
const LostUpdate = struct {
    fn body(_: void, c: *Case) !void {
        var counter: Counter = .{};
        const sim = try c.sim(.{});
        switch (sim.run(Counter.twice, .{ &counter, sim.io() })) {
            .finished => {},
            .failed => |err| if (err == error.LostUpdate) c.reached("a lost update") else return err,
            else => return error.Unexpected,
        }
    }
};

test "a point one interleaving reaches is reached by the search, and one no run reaches fails it" {
    const found = try explored(LostUpdate.body, {}, .{ .preemptions = 1, .reach = &.{"a lost update"} });
    try t.expect(found.complete);
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, explored(LostUpdate.body, {}, .{ .preemptions = 0, .reach = &.{"a lost update"}, .diagnostics = &report }));
    defer report.deinit();
    try expect.equal(error.Unreached, report.err);
    try t.expect(std.mem.find(u8, report.text, "a complete search") != null);
    try t.expect(std.mem.find(u8, report.text, "    a lost update\n") != null);
}

/// A root that sends two messages to a dispatcher, which starts a worker on the first; the
/// worker posts its result to the same queue. The dispatcher takes the result before the second
/// message only if the root stops between its two sends, where it makes no `Io` call: a put with
/// no getter waiting, and the queue's lock taken uncontended, are atomics alone. The points are
/// the ends of the calls that make another task ready: the spawn (so the dispatcher waits first),
/// the first put's wake (taken under the queue's lock, so the dispatcher then waits on the lock),
/// and the unlock's wake. Three preemptions, the worker chosen at a wait.
const Handoff = struct {
    const Item = enum { first, second, done };

    fn worker(q: *Io.Queue(Item), io: Io) (Io.Cancelable || Io.QueueClosedError)!void {
        try q.putOne(io, .done);
    }

    fn dispatcher(q: *Io.Queue(Item), io: Io, done_first: *bool) !void {
        var task: ?Io.Future((Io.Cancelable || Io.QueueClosedError)!void) = null;
        defer if (task) |*each| each.cancel(io) catch {};
        var taken: u8 = 0;
        while (taken < 3) : (taken += 1) switch (try q.getOne(io)) {
            .first => task = try io.concurrent(worker, .{ q, io }),
            .second => {},
            .done => if (taken == 1) {
                done_first.* = true;
            },
        };
    }

    fn root(io: Io, done_first: *bool) !void {
        var storage: [4]Item = undefined;
        var q: Io.Queue(Item) = .init(&storage);
        var serving = try io.concurrent(dispatcher, .{ &q, io, done_first });
        try q.putOne(io, .first);
        try q.putOne(io, .second);
        try serving.await(io);
    }

    fn body(_: void, c: *Case) !void {
        var done_first = false;
        const sim = try c.sim(.{});
        switch (sim.run(root, .{ sim.io(), &done_first })) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
        if (done_first) c.reached("the worker's result before the second message");
    }
};

test "a task a call makes ready may run before the caller's next step, though that step makes no Io call" {
    const point = "the worker's result before the second message";
    const found = try explored(Handoff.body, {}, .{ .preemptions = 3, .reach = &.{point} });
    try t.expect(found.complete);
    // Two preemptions are one short.
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, explored(Handoff.body, {}, .{ .preemptions = 2, .reach = &.{point}, .diagnostics = &report }));
    defer report.deinit();
    try expect.equal(error.Unreached, report.err);
}
