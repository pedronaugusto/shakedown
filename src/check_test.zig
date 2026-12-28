//! `check` and `gen` from outside: properties that pass, properties that
//! fail and shrink to their minimal case, regressions, notes, filters, the
//! tape as fuzz input, and the edge bias of the generators.
const std = @import("std");
const expect = @import("expect.zig");
const testing = std.testing;
const shakedown = @import("shakedown.zig");
const gen = shakedown.gen;
const Case = shakedown.Case;
const Source = shakedown.Source;

const Commutes = struct {
    cases: u32 = 0,

    fn body(self: *Commutes, c: *Case) !void {
        self.cases += 1;
        const a = gen.int(c.source, i32);
        const b = gen.int(c.source, i32);
        try expect.equal(a +% b, b +% a);
    }
};

test "a property that holds runs every case and passes" {
    var ctx: Commutes = .{};
    try shakedown.check(testing.allocator, &ctx, Commutes.body, .{ .cases = 100, .seed = 1, .fuzz = false });
    try expect.equal(@as(u32, 100), ctx.cases);
}

fn byteList(s: *Source) u8 {
    return gen.int(s, u8);
}

/// Fails once a list of bytes sums to 300: the minimal case is two
/// elements, the larger 255, the other as small as it can be.
fn sumBelow300(_: void, c: *Case) !void {
    const list = try gen.slice(c.source, u8, byteList, c.gpa, .{});
    var sum: u32 = 0;
    for (list) |x| sum += x;
    c.note("list {any} sums to {d}", .{ list, sum });
    if (sum >= 300) return error.SumTooLarge;
}

test "a failing property shrinks to its minimal case, with notes, and returns PropertyFailed" {
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, sumBelow300, .{ .seed = 7, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.SumTooLarge, report.err);
    // Replayed, the minimal tape draws the minimal list.
    var s: Source = try .init(testing.allocator, .{ .replay = report.tape });
    defer s.deinit();
    const list = try gen.slice(&s, u8, byteList, testing.allocator, .{});
    defer testing.allocator.free(list);
    try expect.equal(@as(usize, 2), list.len);
    try expect.equal(@as(u32, 300), @as(u32, list[0]) + list[1]);
    try testing.expect(std.mem.find(u8, report.text, "sums to 300") != null);
    try testing.expect(std.mem.find(u8, report.text, "tape: ") != null);
}

/// Keeps a list of std.testing.allocator from one case to the next, as a
/// test helper that frees it only when the test ends.
const Carried = struct {
    list: std.ArrayList(u8) = .empty,
    cases: u32 = 0,

    fn body(self: *Carried, c: *Case) !void {
        self.cases += 1;
        try self.list.append(testing.allocator, gen.int(c.source, u8));
    }
};

test "a case that keeps std.testing.allocator's memory for the next fails as a leak, as under the fuzzer, at that case" {
    var ctx: Carried = .{};
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, Carried.body, .{ .cases = 20, .seed = 3, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Leaked, report.err);
    // The first case's list was left live: no case ran after it, and it is
    // reported as it ran, with the tape that replays it.
    try expect.equal(@as(u32, 1), ctx.cases);
    try expect.equal(@as(usize, 1), report.tape.len);
    try testing.expect(std.mem.find(u8, report.text, "left 1 allocation of its std.testing.allocator live") != null);
    // The list's memory went with the case's allocator: the test leaves it.
}

/// Frees what it takes from std.testing.allocator before the case ends,
/// and works through `std.testing.io`, the case's own.
fn freesItsOwn(_: void, c: *Case) !void {
    const bytes = try testing.allocator.alloc(u8, @as(usize, gen.int(c.source, u8)) + 1);
    defer testing.allocator.free(bytes);
    var future = testing.io.async(widen, .{bytes.len});
    try expect.equal(@as(u64, bytes.len), future.await(testing.io));
}

fn widen(n: usize) u64 {
    return n;
}

test "a case that frees what it takes from std.testing.allocator passes, its own Io joined before the check" {
    try shakedown.check(testing.allocator, {}, freesItsOwn, .{ .cases = 50, .seed = 4, .fuzz = false });
}

/// A case that runs its work in an `Io.Group` on `std.testing.io`, as a
/// parallel decoder under test does: each task frees itself on its worker
/// after the group's await has returned.
fn groupOnTestingIo(_: void, c: *Case) !void {
    const tasks = gen.intRange(c.source, usize, 1, 8);
    var sums: [8]u64 = @splat(0);
    var group: std.Io.Group = .init;
    for (sums[0..tasks], 0..) |*sum, i| group.async(testing.io, addUp, .{ sum, i });
    try group.await(testing.io);
    for (sums[0..tasks], 0..) |sum, i| try expect.equal(@as(u64, i * (i + 1) / 2), sum);
}

fn addUp(sum: *u64, n: usize) void {
    for (0..n + 1) |k| sum.* += k;
}

test "a case whose group runs on std.testing.io passes: the case's own Io is ended, its tasks freed, before its leaks are counted" {
    try shakedown.check(testing.allocator, {}, groupOnTestingIo, .{ .cases = 400, .seed = 5, .fuzz = false });
    // The test has an Io again once the cases are done.
    var group: std.Io.Group = .init;
    var sum: u64 = 0;
    group.async(testing.io, addUp, .{ &sum, 3 });
    try group.await(testing.io);
    try expect.equal(@as(u64, 6), sum);
}

test "a regression runs first and fails at once, and a fixed one passes" {
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, sumBelow300, .{ .seed = 7, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.print("{f}", .{shakedown.Tape{ .choices = report.tape }});

    var again: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, sumBelow300, .{ .regressions = &.{text.written()}, .cases = 0, .diagnostics = &again, .fuzz = false }));
    defer again.deinit();
    try expect.equalSlices(u64, report.tape, again.tape);
    try testing.expect(std.mem.find(u8, again.text, "regression 0") != null);

    try expect.failure(error.InvalidTape, shakedown.check(testing.allocator, {}, sumBelow300, .{ .regressions = &.{"not a tape"}, .fuzz = false }));
}

fn neverEven(s: *Source) u8 {
    return gen.int(s, u8) | 1;
}

fn isEven(x: u8) bool {
    return x % 2 == 0;
}

fn wantsEven(_: void, c: *Case) !void {
    _ = try gen.filter(c.source, u8, neverEven, isEven, 10);
}

test "a filter nothing passes makes the property unsatisfiable" {
    try expect.failure(error.Unsatisfiable, shakedown.check(testing.allocator, {}, wantsEven, .{ .cases = 10, .fuzz = false }));
}

test "a tape as fuzz input draws the same choices under Smith" {
    var recording: Source = try .initRecording(testing.allocator, .{ .prng = 11 }, .{});
    defer recording.deinit();
    var drawn: [32]u64 = undefined;
    for (&drawn, 0..) |*d, i| d.* = recording.below(@as(u64, 1) << @intCast((i * 2) % 64));
    const input = try shakedown.corpus.fromTape(testing.allocator, recording.tape().choices);
    defer testing.allocator.free(input);
    var smith: std.testing.Smith = .{ .in = input };
    var fuzzed: Source = try .init(testing.allocator, .{ .smith = &smith });
    defer fuzzed.deinit();
    for (drawn, 0..) |d, i| try expect.equal(d, fuzzed.below(@as(u64, 1) << @intCast((i * 2) % 64)));
}

test "integers lean on their edges, and every width shows up" {
    var s: Source = try .init(testing.allocator, .{ .prng = 5 });
    defer s.deinit();
    var zeros: u32 = 0;
    var maxes: u32 = 0;
    var small: u32 = 0;
    var large: u32 = 0;
    const n = 100_000;
    for (0..n) |_| {
        const x = gen.int(&s, u32);
        zeros += @intFromBool(x == 0);
        maxes += @intFromBool(x == std.math.maxInt(u32));
        small += @intFromBool(x < 256);
        large += @intFromBool(x >= 1 << 24);
    }
    // An edge draw is 3 in 16, and u32 has 25 edges, so 0 and the maximum
    // each come about 0.75% of the time, where a uniform u32 would show
    // neither at all.
    try testing.expect(zeros > n / 200 and zeros < n * 3 / 200);
    try testing.expect(maxes > n / 200 and maxes < n * 3 / 200);
    // The rest draw one of three widths (8, 16, 32 bits): with the small
    // edges, about a third of all values fall below 256.
    try testing.expect(small > n / 4 and small < n * 2 / 5);
    try testing.expect(large > n / 5);
}

test "a seed draws the same cases every time" {
    var first: Commutes = .{};
    try shakedown.check(testing.allocator, &first, Commutes.body, .{ .cases = 5, .seed = 99, .fuzz = false });
    var second: Commutes = .{};
    try shakedown.check(testing.allocator, &second, Commutes.body, .{ .cases = 5, .seed = 99, .fuzz = false });
    try expect.equal(first.cases, second.cases);
}

const SimCases = struct {
    cases: u32 = 0,

    fn body(self: *SimCases, c: *Case) !void {
        const sim = try c.sim(.{});
        try expect.equal(shakedown.Sim.Outcome.finished, sim.run(nothing, .{sim.io()}));
        // The run's watchdog watches it: it started no thread of its own.
        try testing.expect(sim.own_watchdog.started() == null);
        try testing.expect(sim.watched_by != null);
        self.cases += 1;
    }

    fn nothing(_: std.Io) void {}
};

test "every case's simulation shares the run's one watchdog" {
    var ctx: SimCases = .{};
    try shakedown.check(testing.allocator, &ctx, SimCases.body, .{ .cases = 20, .seed = 3, .fuzz = false });
    try expect.equal(@as(u32, 20), ctx.cases);
}

fn groupWork(_: void, c: *Case) !void {
    const n = gen.intRange(c.source, usize, 1, 8);
    const io = testing.io;
    var sums: [8]u64 = @splat(0);
    var group: std.Io.Group = .init;
    for (sums[0..n], 0..) |*sum, i| group.async(io, struct {
        fn add(out: *u64, k: usize) void {
            out.* = k * k;
        }
    }.add, .{ sum, i });
    try group.await(io);
    for (sums[0..n], 0..) |sum, i| try expect.equal(i * i, sum);
}

test "a case's Io runs its group's tasks, and under the fuzzer they end with the input" {
    try shakedown.check(testing.allocator, {}, groupWork, .{ .cases = 64 });
}

/// Draws a digit and marks what it reached: below five, and, never, past
/// a hundred.
const Digits = struct {
    cases: u32 = 0,

    fn body(self: *Digits, c: *Case) !void {
        self.cases += 1;
        const digit = c.source.below(9);
        if (digit < 5) c.reached("a digit below five");
        if (digit > 100) c.reached("a digit past a hundred");
        c.reached("a label no option names");
    }
};

test "a point no passing case reaches fails the run, naming it, after every case ran" {
    var ctx: Digits = .{};
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, Digits.body, .{
        .cases = 50,
        .seed = 4,
        .reach = &.{ "a digit below five", "a digit past a hundred" },
        .diagnostics = &report,
        .fuzz = false,
    }));
    defer report.deinit();
    try expect.equal(@as(u32, 50), ctx.cases);
    try expect.equal(error.Unreached, report.err);
    try expect.equal(@as(usize, 0), report.tape.len);
    try testing.expect(std.mem.find(u8, report.text, "1 of 2 points") != null);
    try testing.expect(std.mem.find(u8, report.text, "never reached:\n    a digit past a hundred\n") != null);
    try testing.expect(std.mem.find(u8, report.text, "below five") == null);

    // The same seed reports the same way.
    var again: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, Digits.body, .{
        .cases = 50,
        .seed = 4,
        .reach = &.{ "a digit below five", "a digit past a hundred" },
        .diagnostics = &again,
        .fuzz = false,
    }));
    defer again.deinit();
    try testing.expectEqualStrings(report.text, again.text);
}

test "every point reached passes, and a label the options do not name is not kept" {
    var ctx: Digits = .{};
    try shakedown.check(testing.allocator, &ctx, Digits.body, .{ .cases = 50, .seed = 4, .reach = &.{"a digit below five"}, .fuzz = false });
    // With no points named, marking costs nothing and fails nothing.
    try shakedown.check(testing.allocator, &ctx, Digits.body, .{ .cases = 50, .seed = 4, .fuzz = false });
}

/// Marks a point only in cases it then discards: a discarded case's points
/// do not count.
fn reachesThenDiscards(_: void, c: *Case) !void {
    if (c.source.below(1) == 1) {
        c.reached("only discarded");
        return error.Unsatisfiable;
    }
}

test "a point reached only by discarded cases is not reached" {
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, reachesThenDiscards, .{ .cases = 40, .seed = 2, .reach = &.{"only discarded"}, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Unreached, report.err);
}

/// A simulated task marks the point: a waiter woken by a timeout rather
/// than by its signal, which happens only when the signaller sleeps long.
const TimedOut = struct {
    fn waiter(c: *Case, io: std.Io, event: *std.Io.Event) !void {
        event.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => c.reached("the waiter timed out"),
            else => |e| return e,
        };
    }

    fn main(c: *Case, io: std.Io, delay: u64) !void {
        var event: std.Io.Event = .unset;
        var task = try io.concurrent(waiter, .{ c, io, &event });
        try io.sleep(.fromMilliseconds(@intCast(delay)), .awake);
        event.set(io);
        try task.await(io);
    }

    fn body(_: void, c: *Case) !void {
        const delay = c.source.below(9);
        const sim = try c.sim(.{});
        switch (sim.run(main, .{ c, sim.io(), delay })) {
            .finished => {},
            .failed => |err| return err,
            else => return error.Unexpected,
        }
    }
};

test "a simulated task marks a point, and the run counts it" {
    try shakedown.check(testing.allocator, {}, TimedOut.body, .{ .cases = 30, .seed = 6, .reach = &.{"the waiter timed out"}, .fuzz = false });
}

/// `sumBelow300` with a point: a list of three elements or more.
fn sumBelow300Reaching(_: void, c: *Case) !void {
    const list = try gen.slice(c.source, u8, byteList, c.gpa, .{});
    if (list.len >= 3) c.reached("a long list");
    var sum: u32 = 0;
    for (list) |x| sum += x;
    if (sum >= 300) return error.SumTooLarge;
}

test "a failing case found with points to reach shrinks as without them and replays to the same failure" {
    var plain: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, sumBelow300, .{ .seed = 7, .diagnostics = &plain, .fuzz = false }));
    defer plain.deinit();
    var reaching: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, sumBelow300Reaching, .{ .seed = 7, .reach = &.{"a long list"}, .diagnostics = &reaching, .fuzz = false }));
    defer reaching.deinit();
    // Marking draws nothing: the same cases, the same minimal tape.
    try expect.equal(error.SumTooLarge, reaching.err);
    try expect.equalSlices(u64, plain.tape, reaching.tape);
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.print("{f}", .{shakedown.Tape{ .choices = reaching.tape }});
    var replayed: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, {}, sumBelow300Reaching, .{ .regressions = &.{text.written()}, .cases = 0, .reach = &.{"a long list"}, .diagnostics = &replayed, .fuzz = false }));
    defer replayed.deinit();
    try expect.equal(error.SumTooLarge, replayed.err);
    try expect.equalSlices(u64, reaching.tape, replayed.tape);
}

test "a share smaller than asked fails the run, and the table says by how much" {
    var ctx: Digits = .{};
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, Digits.body, .{
        .cases = 200,
        .seed = 4,
        // Half of the digits are below five: far from nine in ten, and from one.
        .shares = &.{ .{ .label = "a digit below five", .at_least = 90 }, .{ .label = "a label no option names", .at_least = 100 } },
        .diagnostics = &report,
        .fuzz = false,
    }));
    defer report.deinit();
    try expect.equal(error.ShareTooSmall, report.err);
    try expect.equal(200, ctx.cases);
    for ([_][]const u8{ "1 of 2 shares", "shares of 200 passing cases", "a digit below five, less than 90%", "100.0% a label no option names\n" }) |part| {
        try testing.expect(std.mem.find(u8, report.text, part) != null);
    }
    try shakedown.check(testing.allocator, &ctx, Digits.body, .{ .cases = 200, .seed = 4, .shares = &.{.{ .label = "a digit below five", .at_least = 10 }}, .fuzz = false });
    // A tape is no sample: with no fresh case there is no share.
    try shakedown.check(testing.allocator, &ctx, Digits.body, .{ .cases = 0, .regressions = &.{"9"}, .shares = &.{.{ .label = "a digit below five", .at_least = 100 }}, .fuzz = false });
}

/// Fails in three ways, two of them the same error from two places.
const ThreeWays = struct {
    cases: u32 = 0,

    fn body(self: *ThreeWays, c: *Case) !void {
        self.cases += 1;
        const n = gen.intRange(c.source, u32, 0, 999);
        if (n >= 900) return error.Large;
        if (n >= 700 and n < 800) return error.Middling;
        if (n >= 500 and n < 600) return error.Middling;
    }
};

test "a run finds several failures, each shrunk and told once" {
    var ctx: ThreeWays = .{};
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, ThreeWays.body, .{ .cases = 400, .seed = 1, .max_failures = 10, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    var least: std.ArrayList(u64) = .empty;
    defer least.deinit(testing.allocator);
    try least.appendSlice(testing.allocator, report.tape);
    for (report.more) |other| try least.appendSlice(testing.allocator, other.tape);
    std.mem.sort(u64, least.items, {}, std.sort.asc(u64));
    // Without error return traces the two places are one failure.
    if (@errorReturnTrace() != null) {
        try expect.equalSlices(u64, &.{ 500, 700, 900 }, least.items);
    } else {
        try expect.equal(2, least.items.len);
        try expect.equal(900, least.items[1]);
    }
}

test "a run ends at the number of failures asked for, the first by default" {
    var ctx: ThreeWays = .{};
    var report: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, ThreeWays.body, .{ .cases = 400, .seed = 1, .max_failures = 2, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(1, report.more.len);
    var one: shakedown.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, shakedown.check(testing.allocator, &ctx, ThreeWays.body, .{ .cases = 400, .seed = 1, .diagnostics = &one, .fuzz = false }));
    defer one.deinit();
    try expect.equal(0, one.more.len);
    try expect.equal(report.err, one.err);
    // Both begin with the same case. A run that finds several holds each to the
    // place it was returned from while it shrinks; one that finds a single
    // failure takes the least that returns its error. Without error return traces
    // the two places are one failure.
    const least: u64 = if (@errorReturnTrace() != null) 700 else 500;
    try expect.equalSlices(u64, &.{least}, report.tape);
    try expect.equalSlices(u64, &.{500}, one.tape);
}

test "a run that found failures and ends otherwise gives nothing to free" {
    var ctx: ThreeWays = .{};
    var report: shakedown.CheckReport = undefined;
    // Two failures are kept, then a tape that is none ends the run.
    try expect.failure(error.InvalidTape, shakedown.check(testing.allocator, &ctx, ThreeWays.body, .{ .regressions = &.{ "384", "2bc", "x" }, .max_failures = 3, .diagnostics = &report, .fuzz = false }));
}

test "a run with several failures and no memory left gives nothing to free" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ctx: ThreeWays = .{};
            var report: shakedown.CheckReport = undefined;
            shakedown.check(gpa, &ctx, ThreeWays.body, .{ .cases = 30, .seed = 1, .max_failures = 3, .max_shrink_runs = 5, .diagnostics = &report, .fuzz = false }) catch |err| {
                if (err != error.PropertyFailed) return err;
                report.deinit();
            };
        }
    }.run, .{});
}
