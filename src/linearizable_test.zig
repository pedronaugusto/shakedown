//! Histories by key, and operations that never answered.
const std = @import("std");
const expect = @import("expect.zig");
const sd = @import("shakedown.zig");
const lin = sd.linearizable;
const gen = sd.gen;
const t = std.testing;

/// Registers by name: each holds the last value written to it, 0 at first.
fn Registers(comptime Name: type) type {
    return struct {
        pub const State = u8;
        pub const Input = struct { name: Name, op: union(enum) { write: u8, read } };
        /// What a read gave; null for a write.
        pub const Output = ?u8;

        pub fn key(input: Input) Name {
            return input.name;
        }
        pub fn step(state: State, input: Input, output: Output) ?State {
            return switch (input.op) {
                .write => |value| value,
                .read => if (output.? == state) state else null,
            };
        }
        /// A write without an answer may have been made; a read leaves nothing.
        pub fn unanswered(state: State, input: Input) ?State {
            return switch (input.op) {
                .write => |value| value,
                .read => state,
            };
        }
    };
}

const Named = Registers([]const u8);
const Op = lin.Operation(Named.Input, Named.Output);

fn wrote(from: u64, to: ?u64, name: []const u8, value: u8) Op {
    return .{ .invocation = from, .input = .{ .name = name, .op = .{ .write = value } }, .response = if (to) |at| .{ .at = at, .output = null } else null };
}

fn read(from: u64, to: ?u64, name: []const u8, value: u8) Op {
    return .{ .invocation = from, .input = .{ .name = name, .op = .read }, .response = if (to) |at| .{ .at = at, .output = value } else null };
}

fn expectOrder(expected: []const usize, history: []const Op) !void {
    var result = try lin.check(t.io, t.allocator, Named, 0, history, .{});
    defer result.deinit();
    try expect.equal(.linearizable, result.status);
    try expect.equalSlices(usize, expected, result.order);
}

fn expectStatus(status: lin.Status, limit: ?lin.Limit, history: []const Op, options: lin.Options) !void {
    var result = try lin.check(t.io, t.allocator, Named, 0, history, options);
    defer result.deinit();
    try expect.equal(status, result.status);
    try expect.equal(limit, result.limit);
}

test "each key is ordered by itself, and the witness joins them in time" {
    // b's operations lie between a's, and the read of a saw the later write.
    try expectOrder(&.{ 0, 2, 3, 1 }, &.{ wrote(1, 2, "a", 5), read(7, 8, "a", 5), wrote(3, 4, "b", 6), read(5, 6, "b", 6) });
    // One key's part that nothing explains is enough.
    try expectStatus(.violation, null, &.{ wrote(1, 2, "a", 5), wrote(3, 4, "b", 6), read(5, 6, "b", 5) }, .{});
}

test "keys by text are one when their bytes are" {
    var name = [_]u8{'a'};
    try expectStatus(.violation, null, &.{ wrote(1, 2, "a", 5), read(3, 4, &name, 0) }, .{});
}

test "a write that never answered is seen by a later read, or by none" {
    try expectOrder(&.{ 0, 1 }, &.{ wrote(1, null, "a", 5), read(2, 3, "a", 5) });
    try expectOrder(&.{1}, &.{ wrote(1, null, "a", 5), read(2, 3, "a", 0) });
    // It may take effect after a read that began later, and not be undone.
    try expectOrder(&.{ 1, 0, 2 }, &.{ wrote(1, null, "a", 5), read(2, 3, "a", 0), read(4, 5, "a", 5) });
    try expectStatus(.violation, null, &.{ wrote(1, null, "a", 5), read(2, 3, "a", 5), read(4, 5, "a", 0) }, .{});
    // Nor take effect before it began.
    try expectStatus(.violation, null, &.{ read(1, 2, "a", 5), wrote(3, null, "a", 5) }, .{});
    try expectOrder(&.{}, &.{ wrote(1, null, "a", 5), read(2, null, "a", 0) });
}

test "the limits on operations and memory are each part's, the steps the whole history's" {
    const history = [_]Op{ wrote(1, 2, "a", 1), wrote(3, 4, "a", 2), wrote(5, 6, "b", 1), wrote(7, 8, "b", 2) };
    try expectStatus(.linearizable, null, &history, .{ .max_operations = 2 });
    try expectStatus(.unknown, .operations, &history, .{ .max_operations = 1 });
    // Each part takes three steps: its first, then the first again and the second.
    try expectStatus(.linearizable, null, &history, .{ .max_steps = 6 });
    try expectStatus(.unknown, .search, &history, .{ .max_steps = 5 });
    try expectStatus(.unknown, .memory, &history, .{ .max_bytes = 0 });
    // What one part proves is not lost to another that is too long.
    const broken = [_]Op{ wrote(1, 2, "a", 1), wrote(3, 4, "a", 2), read(5, 6, "b", 1) };
    try expectStatus(.violation, null, &broken, .{ .max_operations = 1 });
}

/// The same two registers as one object: what the parts must agree with.
const Pair = struct {
    const One = Registers(u1);
    pub const State = [2]u8;
    pub const Input = One.Input;
    pub const Output = One.Output;

    pub fn step(state: State, input: Input, output: Output) ?State {
        return with(state, input, One.step(state[input.name], input, output));
    }
    pub fn unanswered(state: State, input: Input) ?State {
        return with(state, input, One.unanswered(state[input.name], input));
    }
    fn with(state: State, input: Input, register: ?u8) ?State {
        var after = state;
        after[input.name] = register orelse return null;
        return after;
    }
};

fn agrees(_: void, c: *sd.Case) !void {
    const s = c.source;
    const Operation = lin.Operation(Pair.Input, Pair.Output);
    var history: [7]Operation = undefined;
    const n = gen.intRange(s, usize, 1, history.len);
    for (history[0..n]) |*op| {
        const from = gen.intRange(s, u64, 0, 12);
        const reads = gen.boolean(s);
        const value = gen.intRange(s, u8, 0, 2);
        op.* = .{
            .invocation = from,
            .input = .{ .name = gen.intRange(s, u1, 0, 1), .op = if (reads) .read else .{ .write = value } },
            .response = if (gen.intRange(s, u8, 0, 4) == 4) null else .{ .at = from + gen.intRange(s, u64, 0, 6), .output = if (reads) value else null },
        };
    }
    var whole = try lin.check(t.io, c.gpa, Pair, .{ 0, 0 }, history[0..n], .{});
    defer whole.deinit();
    var parts = try lin.check(t.io, c.gpa, Pair.One, 0, history[0..n], .{});
    defer parts.deinit();
    try expect.equal(whole.status, parts.status);
    c.reached(@tagName(parts.status));
    if (parts.status != .linearizable) return;
    // The joined witness is an order of the pair, true to time, with every answer.
    var state: Pair.State = .{ 0, 0 };
    var placed: [history.len]bool = @splat(false);
    for (parts.order) |index| {
        const op = history[index];
        for (history[0..n], placed[0..n]) |other, done| {
            if (!done) if (other.response) |response| try t.expect(response.at >= op.invocation);
        }
        try t.expect(!placed[index]);
        placed[index] = true;
        state = (if (op.response) |response| Pair.step(state, op.input, response.output) else Pair.unanswered(state, op.input)).?;
    }
    for (history[0..n], placed[0..n]) |op, done| try t.expect(done or op.response == null);
}

test "a history by its keys and the same one whole have one answer" {
    try sd.check(t.allocator, {}, agrees, .{ .cases = 1000, .reach = &.{ "linearizable", "violation" } });
}

test "memory running out while a history is divided leaves nothing behind" {
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var result = try lin.check(t.io, gpa, Named, 0, &.{ wrote(1, 2, "a", 5), wrote(3, null, "b", 6), read(5, 6, "b", 6) }, .{});
            result.deinit();
        }
    }.run, .{});
}
