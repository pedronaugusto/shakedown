//! `expectGrowth` from outside: work within its bound passes, in time and in
//! memory, work past it fails naming which, and a function whose time cannot
//! be read is refused, not passed.
const std = @import("std");
const expect = @import("expect.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const shakedown = @import("shakedown.zig");

/// Reads its input once, or once for each of its bytes.
const Reads = struct {
    each: bool,
    input: []u8 = &.{},
    /// Every step waits for the last, so no build skips or widens the loop.
    sum: u64 = 0,

    pub fn setUp(r: *Reads, gpa: Allocator, n: usize) !void {
        r.input = try gpa.alloc(u8, n);
        @memset(r.input, 'x');
    }

    pub fn run(r: *Reads, gpa: Allocator) !void {
        _ = gpa;
        const times: usize = if (r.each) r.input.len else 1;
        for (0..times) |_| {
            for (r.input) |byte| r.sum = r.sum *% 31 +% byte;
        }
        std.mem.doNotOptimizeAway(r.sum);
    }

    pub fn tearDown(r: *Reads, gpa: Allocator) void {
        gpa.free(r.input);
    }
};

test "a function that reads its input once is linear, and its sizes grow until its time can be read" {
    var once: Reads = .{ .each = false };
    const report = try shakedown.expectGrowth(testing.allocator, testing.io, &once, .{ .n = 1 << 14 });
    try expect.equal(report.small * 16, report.large);
    try testing.expect(report.small >= 1 << 14);
    try testing.expect(report.time.?.small > 0);
    // It allocates nothing of its own: its input is `setUp`'s.
    try expect.equal(@as(u64, 0), report.memory.?.large);
    try testing.expect(report.exceeded == null);
}

test "a function that reads its input once for each byte is past linear, and within quadratic" {
    var each: Reads = .{ .each = true };
    var report: shakedown.GrowthReport = .{};
    try expect.failure(error.GrowthExceeded, shakedown.expectGrowth(testing.allocator, testing.io, &each, .{ .n = 1 << 7, .diagnostics = &report }));
    try testing.expect(report.exceeded.? == .time);
    try testing.expect(report.time.?.large > report.time.?.limit);
    _ = try shakedown.expectGrowth(testing.allocator, testing.io, &each, .{ .n = 1 << 7, .time = .quadratic });
}

/// Holds memory of its own: n bytes at once, n bytes n times one after
/// another, or n times n at once.
const Holds = struct {
    how: enum { once, in_turn, all },
    n: usize = 0,

    pub fn setUp(h: *Holds, gpa: Allocator, n: usize) !void {
        _ = gpa;
        h.n = n;
    }

    pub fn run(h: *Holds, gpa: Allocator) !void {
        const times: usize = if (h.how == .in_turn) h.n else 1;
        const bytes: usize = if (h.how == .all) h.n * h.n else h.n;
        for (0..times) |_| gpa.free(try gpa.alloc(u8, bytes));
    }

    pub fn tearDown(h: *Holds, gpa: Allocator) void {
        _ = .{ h, gpa };
    }
};

test "memory is held to the most bytes live at once, not to the bytes allocated over the run" {
    const options: shakedown.GrowthOptions = .{ .n = 64, .time = null, .samples = 1 };
    var once: Holds = .{ .how = .once };
    const linear = try shakedown.expectGrowth(testing.allocator, testing.io, &once, options);
    try expect.equal(@as(u64, 64), linear.memory.?.small);
    try expect.equal(@as(u64, 1024), linear.memory.?.large);
    try testing.expect(linear.time == null);
    var in_turn: Holds = .{ .how = .in_turn };
    _ = try shakedown.expectGrowth(testing.allocator, testing.io, &in_turn, options);

    var all: Holds = .{ .how = .all };
    var report: shakedown.GrowthReport = .{};
    var reported = options;
    reported.diagnostics = &report;
    try expect.failure(error.GrowthExceeded, shakedown.expectGrowth(testing.allocator, testing.io, &all, reported));
    try testing.expect(report.exceeded.? == .memory);
    try expect.equal(@as(u64, 1 << 20), report.memory.?.large);
}

/// Does nothing, or fails, and counts what was set up and not torn down.
const Idle = struct {
    fails: bool = false,
    up: u32 = 0,
    runs: u32 = 0,

    pub fn setUp(i: *Idle, _: Allocator, _: usize) !void {
        i.up += 1;
    }

    pub fn run(i: *Idle, _: Allocator) !void {
        i.runs += 1;
        if (i.fails) return error.Refused;
    }

    pub fn tearDown(i: *Idle, _: Allocator) void {
        i.up -= 1;
    }
};

test "a function too cheap to read at the largest size allowed is unmeasurable, not a pass" {
    var idle: Idle = .{};
    var report: shakedown.GrowthReport = .{};
    try expect.failure(error.Unmeasurable, shakedown.expectGrowth(testing.allocator, testing.io, &idle, .{ .n = 3, .max_doublings = 2, .samples = 2, .diagnostics = &report }));
    try expect.equal(@as(usize, 12), report.small);
    // Three small sizes, 3, 6 and 12, each run twice beside its large one.
    try expect.equal(@as(u32, 12), idle.runs);
    try expect.equal(@as(u32, 0), idle.up);
}

test "a run's own error comes through, its tearDown made, and options that compare nothing are refused" {
    var refused: Idle = .{ .fails = true };
    try expect.failure(error.Refused, shakedown.expectGrowth(testing.allocator, testing.io, &refused, .{}));
    try expect.equal(@as(u32, 0), refused.up);

    var idle: Idle = .{};
    for ([_]shakedown.GrowthOptions{
        .{ .n = 0 },
        .{ .samples = 0 },
        .{ .multiple = 3 },
        .{ .time = null, .memory = null },
        .{ .n = std.math.maxInt(usize) / 8 },
    }) |options| try expect.failure(error.InvalidOptions, shakedown.expectGrowth(testing.allocator, testing.io, &idle, options));
    try expect.equal(@as(u32, 0), idle.runs);
}
