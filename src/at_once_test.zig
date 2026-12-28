//! A machine's commands run at once: every order looked at, a lost update found,
//! and no command drawn where some order forbids it.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const t = std.testing;
const sd = @import("shakedown.zig");
const Case = sd.Case;

/// A counter: `add` gives the count after it, `take` too, and only takes what is there.
const Tally = struct {
    pub const State = u8;
    pub const Command = enum { add, take };
    pub const Response = u8;
    pub const GenerateError = error{};
    pub fn generate(_: std.mem.Allocator, s: *sd.Source, _: State) GenerateError!Command {
        return sd.gen.enumValue(s, Command);
    }
    pub fn precondition(state: State, command: Command) bool {
        return command == .add or state > 0;
    }
    pub fn transition(state: State, command: Command) State {
        return if (command == .add) state + 1 else state - 1;
    }
    pub fn postcondition(_: State, _: Command, response: Response, after: State) bool {
        return response == after;
    }
};
const Machine = sd.Machine(Tally);

const Driver = struct {
    pub const Error = Io.Cancelable || error{Empty};
    count: u8 = 0,
    mutex: Io.Mutex = .init,
    /// Whether the count is read and written back under the lock.
    locked: bool,

    pub fn run(d: *Driver, io: Io, command: Tally.Command) Error!u8 {
        if (d.locked) try d.mutex.lock(io);
        defer if (d.locked) d.mutex.unlock(io);
        const seen = d.count;
        try io.checkCancel();
        if (command == .take and seen == 0) return error.Empty;
        d.count = Tally.transition(seen, command);
        return d.count;
    }
};

fn finished(outcome: anytype) !void {
    switch (outcome) {
        .finished => {},
        .failed => |err| return err,
        else => return error.Unexpected,
    }
}

const Pair = struct {
    fn run(io: Io, gpa: std.mem.Allocator, driver: *Driver) !void {
        var machine: Machine = .init(0);
        try machine.replayConcurrently(io, gpa, driver, &.{ &.{ .add, .take }, &.{.add} }, .{});
    }

    fn body(locked: bool, c: *Case) !void {
        var driver: Driver = .{ .locked = locked };
        const sim = try c.sim(.{});
        try finished(sim.run(run, .{ sim.io(), t.allocator, &driver }));
    }
};

test "commands under a lock have an order in every schedule, and a lost update has none" {
    const result = try sd.explore(t.allocator, true, Pair.body, .{ .preemptions = 1 });
    try t.expect(result.complete);
    try t.expect(result.runs > 1);
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.explore(t.allocator, false, Pair.body, .{ .preemptions = 1, .diagnostics = &report }));
    defer report.deinit();
    try expect.equal(error.NotLinearizable, report.err);
}

const Drawn = struct {
    fn run(io: Io, c: *Case, driver: *Driver, trace: []Machine.Operation, machine: *Machine) !void {
        try machine.run(io, c.gpa, c.source, driver, .{ .average_commands = 2 });
        try machine.concurrently(io, c.gpa, c.source, driver, .{ .branches = 3, .trace = trace });
    }

    fn body(locked: bool, c: *Case) !void {
        var driver: Driver = .{ .locked = locked };
        // A command waits for nothing but the lock: with no yields each task
        // would run all of its own before the next began, and none at once.
        const sim = try c.sim(.{ .yield_per_million = 250_000 });
        var trace: [8]Machine.Operation = undefined;
        var machine: Machine = .init(0);
        // `take` of an empty counter is the driver's error: none was drawn where
        // an order has it.
        try finished(sim.run(run, .{ sim.io(), c, &driver, &trace, &machine }));
        for (trace[0..machine.recorded]) |operation| {
            try t.expect(operation.response.?.at > operation.invocation);
            for (trace[0..machine.recorded]) |other| {
                if (other.invocation > operation.invocation and other.invocation < operation.response.?.at) c.reached("two at once");
            }
        }
    }
};

test "drawn commands run at once pass under a lock, and find the lost update without one" {
    try sd.check(t.allocator, true, Drawn.body, .{ .seed = 1, .cases = 200, .reach = &.{"two at once"}, .fuzz = false });
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, false, Drawn.body, .{ .seed = 1, .cases = 2000, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    // Without the lock a take may also find the counter empty that an add filled.
    try t.expect(report.err == error.NotLinearizable or report.err == error.Empty);
}

test "commands some order forbids, and more than the bounds, are refused before any runs" {
    var driver: Driver = .{ .locked = true };
    var machine: Machine = .init(0);
    // The take may come first.
    try expect.failure(error.InvalidTrace, machine.replayConcurrently(t.io, t.allocator, &driver, &.{ &.{.add}, &.{.take} }, .{}));
    try expect.failure(error.LimitExceeded, machine.replayConcurrently(t.io, t.allocator, &driver, &.{&.{ .add, .add }}, .{ .max_commands = 1 }));
    try expect.failure(error.LimitExceeded, machine.replayConcurrently(t.io, t.allocator, &driver, &@as([9][]const Tally.Command, @splat(&.{})), .{}));
    try expect.failure(error.TraceFull, machine.replayConcurrently(t.io, t.allocator, &driver, &.{&.{.add}}, .{ .trace = &.{} }));
    try expect.equal(0, driver.count);
    // From a counter that holds one, either order is allowed.
    machine = .init(1);
    driver.count = 1;
    try machine.replayConcurrently(t.io, t.allocator, &driver, &.{ &.{.add}, &.{.take} }, .{});
    try expect.equal(1, driver.count);
    try expect.equal(2, machine.recorded);
    try expect.equal(1, machine.state);
    try machine.replayConcurrently(t.io, t.allocator, &driver, &.{}, .{});
    // A search with no room gives no answer, which is no pass.
    try expect.failure(error.LimitExceeded, machine.replayConcurrently(t.io, t.allocator, &driver, &.{&.{.add}}, .{ .search = .{ .max_steps = 0 } }));
}
