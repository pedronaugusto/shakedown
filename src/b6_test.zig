//! Independent fixtures for stateful traces and concurrent histories.
const std = @import("std");
const expect = @import("expect.zig");
const t = std.testing;
const sd = @import("shakedown.zig");
const lin = sd.linearizable;

pub const Stack = struct {
    pub const State = u8;
    pub const Command = enum { push, pop };
    pub const Response = u8;
    pub const GenerateError = error{};
    pub fn generate(_: std.mem.Allocator, s: *sd.Source, _: State) GenerateError!Command {
        return sd.gen.enumValue(s, Command);
    }
    pub fn precondition(state: State, command: Command) bool {
        return switch (command) {
            .push => state < 8,
            .pop => state > 0,
        };
    }
    pub fn transition(state: State, command: Command) State {
        return switch (command) {
            .push => state + 1,
            .pop => state - 1,
        };
    }
    pub fn postcondition(_: State, _: Command, response: Response, after: State) bool {
        return response == after;
    }
};
pub const StackDriver = struct {
    pub const Error = error{DriverFailed};
    state: u8 = 0,
    calls: u32 = 0,
    broken: bool = false,
    fail: bool = false,
    pub fn run(self: *StackDriver, _: std.Io, command: Stack.Command) Error!u8 {
        if (self.fail) return error.DriverFailed;
        std.debug.assert(Stack.precondition(self.state, command));
        self.calls += 1;
        self.state = Stack.transition(self.state, command);
        return if (self.broken and command == .pop) 99 else self.state;
    }
};
const Sm = sd.Machine(Stack);

fn stackProperty(_: void, c: *sd.Case) !void {
    var driver: StackDriver = .{};
    var machine: Sm = .init(0);
    machine.run(t.io, c.gpa, c.source, &driver, .{ .average_commands = 8, .max_commands = 128 }) catch |err| switch (err) {
        error.LimitExceeded => return error.Unsatisfiable,
        else => return err,
    };
    try expect.equal(driver.state, machine.state);
    try expect.equal(driver.calls, machine.completed);
}
test "B6 Machine property shares Case Source and generator vocabulary" {
    try sd.check(t.allocator, {}, stackProperty, .{ .seed = 123, .cases = 100 });
}

test "B6 Machine command replay validates before side effects and retains failure prefix" {
    var driver: StackDriver = .{};
    var machine: Sm = .init(0);
    try expect.failure(error.InvalidTrace, machine.replay(t.io, &driver, &.{ .push, .pop, .pop }, .{}));
    try expect.equal(@as(u32, 0), driver.calls);
    try expect.failure(error.TraceFull, machine.replay(t.io, &driver, &.{.push}, .{ .trace = &.{} }));
    try expect.failure(error.LimitExceeded, machine.replay(t.io, &driver, &.{.push}, .{ .max_commands = 0 }));
    var trace: [2]Sm.Step = undefined;
    driver.broken = true;
    try expect.failure(error.PostconditionFailed, machine.replay(t.io, &driver, &.{ .push, .pop }, .{ .trace = &trace }));
    try expect.equal(@as(usize, 2), machine.recorded);
    try expect.equal(@as(u64, 1), machine.completed);
    try expect.equal(@as(u8, 1), machine.state);
    try expect.equal(@as(u8, 99), trace[1].response);
}

test "B6 Machine deterministic tape replay and explicit generation exhaustion" {
    const tape = [_]u64{ 999999, 0, 999999, 1, 0 };
    var source = try sd.Source.initRecording(t.allocator, .{ .replay = &tape }, .{});
    defer source.deinit();
    var a: StackDriver = .{};
    var machine: Sm = .init(0);
    try machine.run(t.io, t.allocator, &source, &a, .{});
    try expect.equal(@as(u32, 2), a.calls);
    try expect.equalSlices(u64, &tape, source.tape().choices);
    source.restart(.{ .replay = &tape });
    var b: StackDriver = .{};
    machine = .init(0);
    try machine.run(t.io, t.allocator, &source, &b, .{});
    try expect.equal(a.state, b.state);
    try expect.equal(a.calls, b.calls);
    source.restart(.{ .replay = &.{ 999999, 1 } });
    machine = .init(0);
    try expect.failure(error.Unsatisfiable, machine.run(t.io, t.allocator, &source, &b, .{ .max_tries = 1 }));
    source.restart(.{ .replay = &tape });
    try expect.failure(error.LimitExceeded, machine.run(t.io, t.allocator, &source, &b, .{ .max_commands = 0 }));
    source.restart(.{ .replay = &tape });
    b.fail = true;
    try expect.failure(error.DriverFailed, machine.run(t.io, t.allocator, &source, &b, .{}));
    try expect.equal(@as(u64, 0), machine.completed);
}

/// A stack whose own count drifts from the model's once it is `drifts` deep,
/// which no response shows.
const Watched = struct {
    pub const Error = error{Drifted};
    inner: StackDriver = .{},
    drifts: u8,
    looked: u32 = 0,
    pub fn run(self: *Watched, io: std.Io, command: Stack.Command) Error!u8 {
        return self.inner.run(io, command) catch return error.Drifted;
    }
    pub fn invariant(self: *Watched, _: std.Io, state: Stack.State) Error!void {
        self.looked += 1;
        if (state >= self.drifts) return error.Drifted;
    }
};

test "Machine asks a driver's invariant before the first command and after each" {
    var machine: Sm = .init(0);
    var held: Watched = .{ .drifts = 9 };
    try machine.replay(t.io, &held, &.{ .push, .push, .pop }, .{});
    try expect.equal(4, held.looked);
    machine = .init(0);
    var broken: Watched = .{ .drifts = 2 };
    try expect.failure(error.Drifted, machine.replay(t.io, &broken, &.{ .push, .push, .pop }, .{}));
    // The second push ran and answered as the model says; the state stays before it.
    try expect.equal(3, broken.looked);
    try expect.equal(2, broken.inner.calls);
    try expect.equal(2, machine.recorded);
    try expect.equal(1, machine.completed);
    try expect.equal(1, machine.state);
    // One that is wrong from the start runs no command.
    machine = .init(0);
    var never: Watched = .{ .drifts = 0 };
    try expect.failure(error.Drifted, machine.replay(t.io, &never, &.{.push}, .{}));
    try expect.equal(0, never.inner.calls);
}

fn driftsAtTwo(_: void, c: *sd.Case) !void {
    var driver: Watched = .{ .drifts = 2 };
    var machine: Sm = .init(0);
    machine.run(t.io, c.gpa, c.source, &driver, .{ .average_commands = 8, .max_commands = 128 }) catch |err| switch (err) {
        error.LimitExceeded => return error.Unsatisfiable,
        else => return err,
    };
}

test "Machine a broken invariant shrinks to the commands that break it" {
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, driftsAtTwo, .{ .seed = 1, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Drifted, report.err);
    var source = try sd.Source.init(t.allocator, .{ .replay = report.tape });
    defer source.deinit();
    var driver: Watched = .{ .drifts = 2 };
    var machine: Sm = .init(0);
    try expect.failure(error.Drifted, machine.run(t.io, t.allocator, &source, &driver, .{}));
    try expect.equal(2, driver.inner.calls);
}

const Shrinking = struct {
    calls: u32 = 0,
    fn body(self: *Shrinking, c: *sd.Case) !void {
        var driver: StackDriver = .{ .broken = true };
        var machine: Sm = .init(0);
        defer self.calls = driver.calls;
        try machine.run(t.io, c.gpa, c.source, &driver, .{ .max_tries = 1 });
    }
};
test "B6 Machine shrinking preserves prerequisite commands and same failure" {
    var ctx: Shrinking = .{};
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, &ctx, Shrinking.body, .{
        .regressions = &.{"f423f:0:f423f:1:0"},
        .cases = 0,
        .diagnostics = &report,
        .fuzz = false,
    }));
    defer report.deinit();
    try expect.equal(error.PostconditionFailed, report.err);
    try expect.equal(@as(u32, 2), ctx.calls);
    try t.expect(report.shrink_runs > 0);
    var source = try sd.Source.init(t.allocator, .{ .replay = report.tape });
    defer source.deinit();
    var driver: StackDriver = .{ .broken = true };
    var machine: Sm = .init(0);
    try expect.failure(error.PostconditionFailed, machine.run(t.io, t.allocator, &source, &driver, .{ .max_tries = 1 }));
    try expect.equal(@as(u32, 2), driver.calls);
}

test "B6 Machine tape capacity exhaustion discards rather than passes" {
    var source = try sd.Source.initRecording(t.allocator, .{ .replay = &.{ 999999, 0 } }, .{ .max_choices = 1 });
    defer source.deinit();
    var driver: StackDriver = .{};
    var machine: Sm = .init(0);
    try expect.failure(error.Unsatisfiable, machine.run(t.io, t.allocator, &source, &driver, .{}));
    try expect.equal(@as(u32, 0), driver.calls);
}

const Register = struct {
    pub const State = u8;
    pub const Input = union(enum) { write: u8, read };
    pub const Output = u8;
    pub fn step(state: State, input: Input, output: Output) ?State {
        return switch (input) {
            .write => |value| if (output == value) value else null,
            .read => if (output == state) state else null,
        };
    }
};
const Op = lin.Operation(Register.Input, Register.Output);
fn expectStatus(comptime Model: type, initial: Model.State, history: []const lin.Operation(Model.Input, Model.Output), status: lin.Status, options: lin.Options) !void {
    var result = try lin.check(t.io, t.allocator, Model, initial, history, options);
    defer result.deinit();
    try expect.equal(status, result.status);
    if (status == .linearizable) {
        try expect.equal(history.len, result.order.len);
        var state = initial;
        var used: [256]bool = @splat(false);
        for (result.order) |index| {
            try t.expect(!used[index]);
            used[index] = true;
            for (history, 0..) |other, j| {
                if (other.response.?.at < history[index].invocation) try t.expect(used[j]);
            }
            state = Model.step(state, history[index].input, history[index].response.?.output) orelse return error.InvalidWitness;
        }
    } else try expect.equal(@as(usize, 0), result.order.len);
}

test "B6 linearizable overlap differs from must happen before including equal times" {
    var history = [_]Op{
        .{ .invocation = 1, .input = .{ .write = 1 }, .response = .{ .at = 4, .output = 1 } },
        .{ .invocation = 2, .input = .read, .response = .{ .at = 3, .output = 0 } },
    };
    try expectStatus(Register, 0, &history, .linearizable, .{});
    history[1].invocation = 4;
    history[1].response.?.at = 5;
    try expectStatus(Register, 0, &history, .linearizable, .{});
    history[1].invocation = 5;
    try expectStatus(Register, 0, &history, .violation, .{});
    history[1].response.?.output = 1;
    try expectStatus(Register, 0, &history, .linearizable, .{});
    history[0].response.?.output = 2;
    try expectStatus(Register, 0, &history, .violation, .{});
}

test "B6 linearizable incomplete invalid and bounded search are honest outcomes" {
    const history = [_]Op{.{ .invocation = 1, .input = .{ .write = 1 }, .response = .{ .at = 2, .output = 1 } }};
    try expectStatus(Register, 0, &history, .unknown, .{ .max_operations = 0 });
    try expectStatus(Register, 0, &history, .unknown, .{ .max_bytes = 0 });
    try expectStatus(Register, 0, &history, .unknown, .{ .max_steps = 0 });
    try expectStatus(Register, 0, &history, .linearizable, .{ .max_steps = 1 });
    try expectStatus(Register, 0, &.{}, .linearizable, .{ .max_steps = 0, .max_bytes = 0 });
    try expectStatus(Register, 0, &.{.{ .invocation = 0, .input = .read }}, .unknown, .{});
    try expect.failure(error.InvalidHistory, lin.check(t.io, t.allocator, Register, 0, &.{
        .{ .invocation = 2, .input = .read, .response = .{ .at = 1, .output = 0 } },
    }, .{}));
    const reject = [_]Op{.{ .invocation = 0, .input = .read, .response = .{ .at = 1, .output = 1 } }};
    try expectStatus(Register, 0, &reject, .violation, .{ .max_steps = 1 });
}

// Append sequence and reader cursor fixture, inspired by journal contracts.
// This is independent code: it is not evidence of consumer adoption.
const Journal = struct {
    pub const State = u32;
    pub const Input = enum { append, read };
    pub const Output = u32;
    pub fn step(state: State, input: Input, output: Output) ?State {
        const next = state + @intFromBool(input == .append);
        return if (output == next) next else null;
    }
};
// Prepared records become visible only when remembered; a lookup sees one
// complete revision. An independent fixed-value ledger fixture.
const Ledger = struct {
    pub const State = [2]u8;
    pub const Input = union(enum) { remember: struct { id: u1, revision: u8 }, get: u1 };
    pub const Output = u8;
    pub fn step(state: State, input: Input, output: Output) ?State {
        var next = state;
        switch (input) {
            .remember => |record| {
                if (output != record.revision) return null;
                next[record.id] = record.revision;
            },
            .get => |id| if (output != state[id]) return null,
        }
        return next;
    }
};

test "B6 independent journal readers writers and ledger revisions detect violations" {
    const JOp = lin.Operation(Journal.Input, Journal.Output);
    var journal = [_]JOp{
        .{ .invocation = 0, .input = .append, .response = .{ .at = 4, .output = 1 } },
        .{ .invocation = 1, .input = .append, .response = .{ .at = 3, .output = 2 } },
        .{ .invocation = 5, .input = .read, .response = .{ .at = 6, .output = 2 } },
    };
    try expectStatus(Journal, 0, &journal, .linearizable, .{});
    journal[2].response.?.output = 1;
    try expectStatus(Journal, 0, &journal, .violation, .{});
    const LOp = lin.Operation(Ledger.Input, Ledger.Output);
    var ledger = [_]LOp{
        .{ .invocation = 0, .input = .{ .remember = .{ .id = 0, .revision = 7 } }, .response = .{ .at = 4, .output = 7 } },
        .{ .invocation = 1, .input = .{ .get = 0 }, .response = .{ .at = 3, .output = 0 } },
        .{ .invocation = 5, .input = .{ .get = 0 }, .response = .{ .at = 6, .output = 7 } },
    };
    try expectStatus(Ledger, .{ 0, 0 }, &ledger, .linearizable, .{});
    ledger[2].response.?.output = 0;
    try expectStatus(Ledger, .{ 0, 0 }, &ledger, .violation, .{});
}

// Independent exhaustive permutations: enumerate whole orders first, then
// check every pair's real-time ordering and replay. No eligibility pruning.
fn oracle(history: []const Op, order: []usize, depth: usize) bool {
    if (depth == history.len) {
        for (order, 0..) |index, i| for (order[i + 1 ..]) |later| {
            if (history[later].response.?.at < history[index].invocation) return false;
        };
        var state: u8 = 0;
        for (order) |index| state = Register.step(state, history[index].input, history[index].response.?.output) orelse return false;
        return true;
    }
    for (0..history.len) |index| {
        var duplicate = false;
        for (order[0..depth]) |before| if (before == index) {
            duplicate = true;
        };
        if (duplicate) continue;
        order[depth] = index;
        if (oracle(history, order, depth + 1)) return true;
    }
    return false;
}
fn historyProperty(_: void, c: *sd.Case) !void {
    var history: [5]Op = undefined;
    for (&history) |*op| {
        const invocation = c.source.below(8);
        op.* = .{
            .invocation = invocation,
            .input = if (sd.gen.boolean(c.source)) .{ .write = @intCast(c.source.below(2)) } else .read,
            .response = .{ .at = invocation + c.source.below(5), .output = @intCast(c.source.below(2)) },
        };
    }
    var order: [5]usize = undefined;
    const expected: lin.Status = if (oracle(&history, &order, 0)) .linearizable else .violation;
    try expectStatus(Register, 0, &history, expected, .{});
    try expectStatus(Register, 0, &history, expected, .{ .max_cache_entries = 1 });
    try expectStatus(Register, 0, &history, expected, .{ .max_cache_entries = 0 });
}
test "B6 linearizable matches independent exhaustive oracle over seeded histories" {
    try sd.check(t.allocator, {}, historyProperty, .{ .seed = 52, .cases = 400 });
}

fn allocationWork(gpa: std.mem.Allocator) !void {
    var no_resize: sd.alloc.NoResize = .init(gpa);
    const history = [_]Op{
        .{ .invocation = 0, .input = .{ .write = 1 }, .response = .{ .at = 4, .output = 1 } },
        .{ .invocation = 1, .input = .read, .response = .{ .at = 3, .output = 0 } },
    };
    var result = try lin.check(t.io, no_resize.allocator(), Register, 0, &history, .{});
    defer result.deinit();
    try expect.equal(lin.Status.linearizable, result.status);
}
test "B6 linearizable allocation failure releases every workspace and witness" {
    try t.checkAllAllocationFailures(t.allocator, allocationWork, .{});
}

const Cancel = struct {
    calls: usize = 0,
    after: usize,
    fn checkCancel(ctx: ?*anyopaque) std.Io.Cancelable!void {
        const self: *Cancel = @ptrCast(@alignCast(ctx.?)); // safe: Layer pairs this callback with Cancel state
        self.calls += 1;
        if (self.calls >= self.after) return error.Canceled;
    }
};
test "B6 checker and Machine honor cancellation before and during work" {
    const Layer = sd.Layer(Cancel, .{ .checkCancel = Cancel.checkCancel });
    var layer: Layer = .init(t.io, .{ .after = 1 });
    const history = [_]Op{.{ .invocation = 0, .input = .read, .response = .{ .at = 1, .output = 0 } }};
    try expect.failure(error.Canceled, lin.check(layer.io(), t.allocator, Register, 0, &history, .{}));
    layer.state = .{ .after = 3 };
    try expect.failure(error.Canceled, lin.check(layer.io(), t.allocator, Register, 0, &history, .{}));
    layer.state = .{ .after = 1 };
    var driver: StackDriver = .{};
    var machine: Sm = .init(0);
    try expect.failure(error.Canceled, machine.replay(layer.io(), &driver, &.{.push}, .{}));
    try expect.equal(@as(u32, 0), driver.calls);
    layer.state = .{ .after = 3 };
    try expect.failure(error.Canceled, machine.replay(layer.io(), &driver, &.{ .push, .pop }, .{}));
    try expect.equal(@as(u32, 0), driver.calls);
}

test "B6 memoization prunes ambiguous histories without changing bounded verdicts" {
    var history: [9]Op = undefined;
    for (&history) |*op| op.* = .{ .invocation = 0, .input = .read, .response = .{ .at = 10, .output = 0 } };
    history[8].response.?.output = 1;
    var cached = try lin.check(t.io, t.allocator, Register, 0, &history, .{ .max_steps = 3000 });
    defer cached.deinit();
    try expect.equal(lin.Status.violation, cached.status);
    try t.expect(cached.cache_hits > 0);
    var bounded = try lin.check(t.io, t.allocator, Register, 0, &history, .{ .max_steps = 3000, .max_cache_entries = 0 });
    defer bounded.deinit();
    try expect.equal(lin.Status.unknown, bounded.status);
    try expect.equal(lin.Limit.search, bounded.limit.?);
    try expect.equal(@as(u64, 3000), bounded.steps);
}

const Bytes = struct {
    pub const State = usize;
    pub const Command = []const u8;
    pub const Response = usize;
    pub const GenerateError = error{OutOfMemory};
    fn element(source: *sd.Source) u8 {
        return sd.gen.int(source, u8);
    }
    pub fn generate(gpa: std.mem.Allocator, source: *sd.Source, _: State) GenerateError!Command {
        return sd.gen.slice(source, u8, element, gpa, .{ .min_len = 16, .max_len = 16 });
    }
    pub fn precondition(_: State, command: Command) bool {
        return command.len == 16;
    }
    pub fn transition(state: State, command: Command) State {
        return state + command.len;
    }
    pub fn postcondition(_: State, command: Command, response: Response, _: State) bool {
        return command.len == response;
    }
};
pub const BytesDriver = struct {
    pub const Error = error{};
    pub fn run(_: *BytesDriver, _: std.Io, command: Bytes.Command) Error!usize {
        return command.len;
    }
};
fn generatedAllocationWork(gpa: std.mem.Allocator) !void {
    var no_resize: sd.alloc.NoResize = .init(gpa);
    var arena: std.heap.ArenaAllocator = .init(no_resize.allocator());
    defer arena.deinit();
    // more, 16 byte draws, stop: fixed shape independent of allocation failure.
    var choices: [18]u64 = @splat(0);
    choices[0] = 999999;
    var source = try sd.Source.init(gpa, .{ .replay = &choices });
    defer source.deinit();
    var driver: BytesDriver = .{};
    var machine: sd.Machine(Bytes) = .init(0);
    try machine.run(t.io, arena.allocator(), &source, &driver, .{});
    try expect.equal(@as(usize, 16), machine.state);
    try expect.equal(@as(u64, 1), machine.completed);
}
test "B6 Machine generated arguments use explicit arena and finite allocation errors" {
    try t.checkAllAllocationFailures(t.allocator, generatedAllocationWork, .{});
}

pub const ExhaustingDriver = struct {
    pub const Error = error{};
    source: *sd.Source,
    pub fn run(self: *ExhaustingDriver, _: std.Io, _: Stack.Command) Error!u8 {
        _ = self.source.below(255);
        return 99;
    }
};
test "B6 Machine driver choice exhaustion discards an apparent postcondition failure" {
    var source = try sd.Source.initRecording(t.allocator, .{ .replay = &.{ 999999, 0, 0 } }, .{ .max_choices = 2 });
    defer source.deinit();
    var driver: ExhaustingDriver = .{ .source = &source };
    var machine: Sm = .init(0);
    try expect.failure(error.Unsatisfiable, machine.run(t.io, t.allocator, &source, &driver, .{}));
}
