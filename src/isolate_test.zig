//! A failing case kept for the next run, and cases run in a process of their own:
//! panics, hangs and errors shrunk there, and what is promised when it cannot be.
//!
//! A test with `isolate` runs in the child too, up to its `check`, which gives it
//! nothing to assert there: what follows the check fails or passes in the child
//! and nobody asks.
//!
//! A case that ends its process costs a new one, and most of them print a trace, so
//! the tapes given begin near the least that fails.
const std = @import("std");
const expect = @import("expect.zig");
const sd = @import("shakedown.zig");
const isolate = @import("isolate.zig");
const kept = @import("kept.zig");
const gen = sd.gen;
const t = std.testing;

/// Long enough for any machine that runs these tests.
const patient: sd.Isolation = .{ .limit = .fromSeconds(60) };

/// What the check failed with, and the number its minimal tape draws.
fn minimal(report: *const sd.CheckReport) !u32 {
    var s: sd.Source = try .init(t.allocator, .{ .replay = report.tape });
    defer s.deinit();
    return gen.intRange(&s, u32, 0, 1000);
}

fn panics(_: void, c: *sd.Case) !void {
    const n = gen.intRange(c.source, u32, 0, 1000);
    c.note("n = {d}", .{n});
    if (n >= 37) std.debug.panic("{d} is too many", .{n});
}

test "a case that panics is shrunk, and its notes and message are in the report" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, panics, .{ .seed = 1, .src = @src(), .isolate = patient, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Crashed, report.err);
    try expect.equal(37, try minimal(&report));
    try t.expect(report.shrink_runs > 0);
    for ([_][]const u8{ "the case ended its process", "n = 37", "37 is too many", "tape: " }) |part| {
        try t.expect(std.mem.find(u8, report.text, part) != null);
    }
}

fn hangs(_: void, c: *sd.Case) !void {
    const n = gen.intRange(c.source, u32, 0, 1000);
    if (n < 5) return;
    var spin: u32 = 0;
    while (true) std.mem.doNotOptimizeAway(blk: {
        spin +%= 1;
        break :blk &spin;
    });
}

test "a case that never ends is ended at its limit and shrunk" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, hangs, .{
        // One case, near the least that hangs: each hang costs its limit.
        .regressions = &.{"7"},
        .cases = 0,
        .src = @src(),
        .isolate = .{ .limit = .fromSeconds(1), .shrink_for = .fromSeconds(20) },
        .diagnostics = &report,
        .fuzz = false,
    }));
    defer report.deinit();
    try expect.equal(error.Hung, report.err);
    // On a machine too loaded to finish shrinking it is still a case that hangs.
    try t.expect(try minimal(&report) >= 5);
    try t.expect(std.mem.find(u8, report.text, "ran past its limit") != null);
}

/// Panics on large numbers and returns an error on the others past 10.
fn failsTwoWays(_: void, c: *sd.Case) !void {
    const n = gen.intRange(c.source, u32, 0, 1000);
    if (n > 500) @panic("far too many");
    if (n > 10) return error.TooMany;
}

/// `failsTwoWays` on the one tape given, fails as `err` and shrinks to `least`.
fn expectWay(src: std.lang.SourceLocation, tape: []const u8, err: anyerror, least: u32) !void {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, failsTwoWays, .{ .regressions = &.{tape}, .cases = 0, .src = src, .isolate = patient, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(err, report.err);
    try expect.equal(least, try minimal(&report));
}

test "a crash does not shrink into another failure" {
    try expectWay(@src(), "1f8", error.Crashed, 501);
}

test "an error does not shrink into a crash" {
    try expectWay(@src(), "190", error.TooMany, 11);
}

fn keeps(_: void, c: *sd.Case) !void {
    if (gen.intRange(c.source, u32, 0, 1000) >= 10) _ = try t.allocator.create(u32);
}

test "a case that leaves memory live is shrunk, which it is not in the test's own process" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, keeps, .{ .regressions = &.{"19"}, .cases = 0, .src = @src(), .isolate = patient, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Leaked, report.err);
    try expect.equal(10, try minimal(&report));
}

test "what the test does after its check in that process is not in the report, and undoes nothing" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    // `check` returns nothing there, so only that process comes to the panic.
    expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, failsTwoWays, .{ .regressions = &.{"c"}, .cases = 0, .src = @src(), .isolate = patient, .diagnostics = &report, .fuzz = false })) catch @panic("after the check");
    defer report.deinit();
    try expect.equal(error.TooMany, report.err);
    try expect.equal(11, try minimal(&report));
    try t.expect(std.mem.find(u8, report.text, "after the check") == null);
    try t.expect(std.mem.find(u8, report.text, "is answered") == null);
}

test "a limit may be the longest a duration holds" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, failsTwoWays, .{ .regressions = &.{"1f8"}, .cases = 0, .src = @src(), .isolate = .{ .limit = .max, .shrink_for = .max, .start = .max }, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(501, try minimal(&report));
}

fn holds(_: void, c: *sd.Case) !void {
    if (gen.intRange(c.source, u32, 0, 1000) > 1000) return error.OutOfRange;
}

test "a property that holds passes in a process of its own, and so does the next" {
    try sd.check(t.allocator, {}, holds, .{ .src = @src(), .isolate = patient });
    for (0..2) |_| try sd.check(t.allocator, {}, holds, .{ .cases = 8, .src = @src(), .isolate = patient });
}

fn never(_: void, _: *sd.Case) !void {
    return error.Unsatisfiable;
}

test "a run with too few valid cases says so from its own process" {
    if (!isolate.supported) return error.SkipZigTest;
    try expect.failure(error.Unsatisfiable, sd.check(t.allocator, {}, never, .{ .cases = 4, .src = @src(), .isolate = patient, .fuzz = false }));
}

test "a point no case reached fails the run from its own process" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, holds, .{ .cases = 4, .reach = &.{"nowhere"}, .src = @src(), .isolate = patient, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Unreached, report.err);
    try t.expect(std.mem.find(u8, report.text, "nowhere") != null);
}

/// A place that is no test: the child cannot find it.
fn elsewhere() std.lang.SourceLocation {
    return @src();
}

test "a property its own process never comes to fails, and does not pass unchecked" {
    if (!isolate.supported) return error.SkipZigTest;
    var report: sd.CheckReport = undefined;
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, {}, holds, .{ .src = elsewhere(), .isolate = patient, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try expect.equal(error.Unisolated, report.err);
    try t.expect(std.mem.find(u8, report.text, "@src()") != null);
}

const Counting = struct {
    ran: u32 = 0,
    first: u32 = 0,
    fails_from: u32,

    fn body(self: *Counting, c: *sd.Case) !void {
        const n = gen.intRange(c.source, u32, 0, 1000);
        if (self.ran == 0) self.first = n;
        self.ran += 1;
        if (n >= self.fails_from) return error.TooMany;
    }
};

test "a failure is tried first on the next run, and passes once it is mended" {
    // What an earlier run of this test kept is not this one's.
    const src = @src();
    const place: kept.Place = .{ .src = src, .property = @typeName(@import("check.zig").Bound(*Counting, Counting.body)) };
    defer kept.forget(t.io, .cwd(), place);
    kept.forget(t.io, .cwd(), place);
    var broken: Counting = .{ .fails_from = 300 };
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, &broken, Counting.body, .{ .seed = 3, .src = src, .fuzz = false }));
    // Another seed, and the case that failed comes before any of its own.
    var still: Counting = .{ .fails_from = 300 };
    try expect.failure(error.PropertyFailed, sd.check(t.allocator, &still, Counting.body, .{ .seed = 4, .src = src, .fuzz = false }));
    try expect.equal(300, still.first);
    var mended: Counting = .{ .fails_from = 1001 };
    try sd.check(t.allocator, &mended, Counting.body, .{ .seed = 5, .cases = 10, .src = src, .fuzz = false });
    try expect.equal(300, mended.first);
    // The kept one is no fresh case: the run has its ten beside it.
    try expect.equal(11, mended.ran);
    // Without the place nothing is tried first.
    var unplaced: Counting = .{ .fails_from = 1001 };
    try sd.check(t.allocator, &unplaced, Counting.body, .{ .seed = 5, .cases = 10, .fuzz = false });
    try expect.equal(10, unplaced.ran);
}
