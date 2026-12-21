//! `expectGrowth`: what a function costs grows no faster with the size of
//! its input than it is said to.
//!
//! It runs the function on an input of size `n` and on one `multiple` times
//! as large, and compares the two costs, never a cost with a number: the
//! same test holds in every build, on a slow machine and on a fast one. Two
//! costs are compared, each with a bound of its own: the CPU time of the
//! calling thread, and the most bytes the function held allocated at once.
//!
//! The time is the thread's own, not the wall clock's, which counts the
//! turns of everything else a loaded machine runs. Each size's is the least
//! of several runs, the sizes taken in turn, so what slows the machine for a
//! while slows both. Three things keep work within its bound from failing:
//!
//! - The room. A bound's next power costs `multiple` times more on the large
//!   input. The limit stands halfway to it, as factors go: the bound's own
//!   growth times the square root of `multiple`. With a multiple of 16,
//!   linear work costs 16 times as much, quadratic 256, and the limit is 64:
//!   four times either way, for caches, for a core slower than the other
//!   run's, for a capacity that doubles, and for a logarithm on top, which it
//!   therefore does not see.
//! - The floor. A clock may step by a few milliseconds and a run be
//!   interrupted, so a fixed cost a run may show for no work is added to the
//!   limit.
//! - The size. A floor hides a fast function's growth, so `n` is doubled
//!   until the small input's own cost makes the limit at least as large as
//!   the floor: the floor then at most doubles the limit, which with a
//!   multiple of 16 is still no more than half the next power's cost. A
//!   function too cheap for that at the largest size allowed is
//!   `error.Unmeasurable`, never a pass.
//!
//! What it cannot see: work given to other threads, memory taken from another
//! allocator than the one `run` works on, and growth that only another input
//! brings out. The input is the test's to choose: the construct a parser
//! searches to the end for, repeated, not a plain text made longer.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Counting = @import("alloc/Counting.zig");
const nanoseconds = @import("nanoseconds.zig");
const os_thread = @import("sim/os_thread.zig");

/// The sizes measured, the bounds held, and what is kept of a failure.
pub const GrowthOptions = struct {
    /// The small input's size, in whatever `setUp` counts: bytes, items,
    /// levels. Large enough that the work that depends on it is most of the
    /// run's: a fixed cost hides the growth beside it.
    n: usize = 1 << 12,
    /// The large input is this many times the small one, 4 at the least. The
    /// room on either side of the limit is its square root, so below 16 a
    /// cost one power past its bound may lie within the floor and pass.
    multiple: usize = 16,
    /// What the thread's CPU time may grow by; null does not hold it to any.
    time: ?Bound = .linear,
    /// What the most bytes held at once may grow by; null holds them to none.
    memory: ?Bound = .linear,
    /// Runs on each size; the least cost of them is the size's.
    samples: u32 = 5,
    /// How often `n` may be doubled until the small input's time can be
    /// compared. With `time` null it never is.
    max_doublings: u32 = 6,
    /// Filled when the growth is refused or cannot be measured, if given,
    /// and then nothing is printed.
    diagnostics: ?*GrowthReport = null,

    /// How a cost may grow with the size n. A logarithm more is within the
    /// room each bound leaves: n log n work passes as `linear`.
    pub const Bound = enum(u2) {
        /// Not at all.
        constant,
        /// As n.
        linear,
        /// As n².
        quadratic,
        /// As n³.
        cubic,
    };
};

/// `GrowthExceeded`: a cost grew faster than its bound (reported).
/// `Unmeasurable`: the function is too cheap at the largest size allowed to
/// say anything of its time, or this `Io` has no CPU clock for a thread.
/// `InvalidOptions`: no size, no samples, a multiple below 4, sizes past a
/// `usize`, or no bound to hold.
pub const GrowthError = error{ GrowthExceeded, Unmeasurable, InvalidOptions };

/// The two sizes compared and what each cost.
pub const GrowthReport = struct {
    /// The sizes: `GrowthOptions.n`, doubled as often as its time needed,
    /// and `multiple` times that.
    small: usize = 0,
    large: usize = 0,
    /// CPU time: nanoseconds, or on Windows processor cycles, which it counts
    /// by thread where its clock is too coarse. Null when not held.
    time: ?Cost = null,
    /// The most bytes `run` held at once, past those `setUp` left it. Null
    /// when not held.
    memory: ?Cost = null,
    /// The cost that grew faster than its bound; the time when both did.
    exceeded: ?enum { time, memory } = null,

    /// What the small and the large input cost, and the most the large one
    /// may.
    pub const Cost = struct { small: u64, large: u64, limit: u64 };

    pub fn format(r: GrowthReport, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("sizes {d} and {d}", .{ r.small, r.large });
        if (r.time) |t| try w.print("; CPU {s} {d} and {d}, at most {d}", .{ if (os_thread.counts_cycles) "cycles" else "ns", t.small, t.large, t.limit });
        if (r.memory) |m| try w.print("; peak bytes {d} and {d}, at most {d}", .{ m.small, m.large, m.limit });
        if (r.exceeded) |which| try w.print("; the {s} grew faster than its bound", .{switch (which) {
            .time => "CPU time",
            .memory => "memory",
        }});
    }
};

/// Holds the function `ctx` describes to its bounds. `ctx` is a pointer to a
/// struct with:
///
///     fn setUp(ctx, gpa: Allocator, n: usize) !void   an input of size n
///     fn run(ctx, gpa: Allocator) !void               the function on it, once
///     fn tearDown(ctx, gpa: Allocator) void           frees what both left
///
/// Only `run` is measured, and only its allocations on `gpa`, which counts
/// over the allocator given here. Each run has an input of its own, so `run`
/// may use it up, and `tearDown` follows every run whose `setUp` succeeded.
/// An error of `setUp` or `run` is returned as it is: a `run` whose function
/// refuses its input for a reason of its own returns nothing.
///
/// `io` must be a real one, as `std.testing.io` is: a simulation's time is
/// not what its code costs. Returns the sizes compared and their costs.
pub fn expectGrowth(gpa: Allocator, io: Io, ctx: anytype, options: GrowthOptions) anyerror!GrowthReport {
    if (options.n == 0 or options.samples == 0 or options.multiple < 4 or (options.time == null and options.memory == null)) return error.InvalidOptions;
    var small = options.n;
    var doublings: u32 = 0;
    while (true) : (doublings += 1) {
        const large = std.math.mul(usize, small, options.multiple) catch return if (doublings == 0) error.InvalidOptions else error.Unmeasurable;
        const costs = try measure(gpa, io, ctx, small, large, options.samples);
        const report = judge(options, small, large, costs);
        if (report.exceeded != null) {
            tell(options, report, "expectGrowth");
            return error.GrowthExceeded;
        }
        const bound = options.time orelse return report;
        if (allowance(bound, options.multiple, costs[0].time) >= time_floor) return report;
        if (doublings == options.max_doublings) {
            tell(options, report, "expectGrowth: too cheap for its time to be compared");
            return error.Unmeasurable;
        }
        small = std.math.mul(usize, small, 2) catch return error.Unmeasurable;
    }
}

/// A run's CPU time, in nanoseconds or cycles, and the most bytes it held.
const Spent = struct { time: u64, memory: u64 };

/// What a run may show for no work at all: a few steps of a coarse CPU
/// clock and an interruption's cost, 5 ms, or about as much in cycles.
const time_floor: f64 = if (os_thread.counts_cycles) 10_000_000 else 5_000_000;

/// Bytes that grow by less than a page are not growth.
const memory_floor: f64 = 4096;

/// The least cost of each size over `samples` runs, taken in turn.
fn measure(gpa: Allocator, io: Io, ctx: anytype, small: usize, large: usize, samples: u32) anyerror![2]Spent {
    var least: [2]Spent = @splat(.{ .time = std.math.maxInt(u64), .memory = std.math.maxInt(u64) });
    for (0..samples) |_| for ([2]usize{ small, large }, &least) |n, *cost| {
        const spent = try once(gpa, io, ctx, n);
        cost.time = @min(cost.time, spent.time);
        cost.memory = @min(cost.memory, spent.memory);
    };
    return least;
}

fn once(gpa: Allocator, io: Io, ctx: anytype, n: usize) anyerror!Spent {
    var counting: Counting = .init(gpa);
    const counted = counting.allocator();
    try ctx.setUp(counted, n);
    defer ctx.tearDown(counted);
    counting.resetPeak();
    const held = counting.live_bytes;
    const start = try Reading.now(io);
    try ctx.run(counted);
    const end = try Reading.now(io);
    return .{ .time = start.to(end), .memory = counting.peak_bytes - held };
}

/// What the calling thread has had of a processor so far.
const Reading = struct {
    at: if (os_thread.counts_cycles) u64 else nanoseconds.Reading(Io.Clock.cpu_thread),

    fn now(io: Io) error{Unmeasurable}!Reading {
        if (os_thread.counts_cycles) return .{ .at = os_thread.cycles() orelse return error.Unmeasurable };
        return .{ .at = nanoseconds.reading(Io.Clock.cpu_thread, Io.Timestamp.now(io, .cpu_thread)) };
    }

    fn to(start: Reading, end: Reading) u64 {
        if (os_thread.counts_cycles) return end.at -| start.at;
        return @intCast(@max(0, start.at.saturatingDurationTo(end.at).raw())); // safe: not below 0
    }
};

/// The most the large input may cost for the small one's `cost`, before the
/// floor: the bound's growth over `multiple`, and halfway to the next power.
fn allowance(bound: GrowthOptions.Bound, multiple: usize, cost: u64) f64 {
    const m: f64 = @floatFromInt(multiple);
    const growth: f64 = switch (bound) {
        .constant => 1,
        .linear => m,
        .quadratic => m * m,
        .cubic => m * m * m,
    };
    return @as(f64, @floatFromInt(cost)) * growth * @sqrt(m);
}

fn costOf(bound: GrowthOptions.Bound, multiple: usize, floor: f64, small: u64, large: u64) GrowthReport.Cost {
    const limit = allowance(bound, multiple, small) + floor;
    return .{ .small = small, .large = large, .limit = std.math.lossyCast(u64, limit) };
}

fn judge(options: GrowthOptions, small: usize, large: usize, costs: [2]Spent) GrowthReport {
    var report: GrowthReport = .{ .small = small, .large = large };
    if (options.memory) |bound| {
        report.memory = costOf(bound, options.multiple, memory_floor, costs[0].memory, costs[1].memory);
        if (costs[1].memory > report.memory.?.limit) report.exceeded = .memory;
    }
    if (options.time) |bound| {
        report.time = costOf(bound, options.multiple, time_floor, costs[0].time, costs[1].time);
        if (costs[1].time > report.time.?.limit) report.exceeded = .time;
    }
    return report;
}

/// The report into the options' diagnostics, or, with none, through
/// `std.log`, as a failed property's report goes (`check`).
fn tell(options: GrowthOptions, report: GrowthReport, what: []const u8) void {
    if (options.diagnostics) |d| {
        d.* = report;
        return;
    }
    std.log.scoped(.shakedown).warn("{s}: {f}", .{ what, report });
}

test "the limit stands four times above linear growth and four below quadratic, the floor aside" {
    const linear: GrowthOptions = .{ .memory = null };
    const ms = 1_000_000;
    // The floor is 5 ms or 10 million cycles: far below these.
    try std.testing.expect(judge(linear, 1, 16, .{ .{ .time = 100 * ms, .memory = 0 }, .{ .time = 1600 * ms, .memory = 0 } }).exceeded == null);
    try std.testing.expect(judge(linear, 1, 16, .{ .{ .time = 100 * ms, .memory = 0 }, .{ .time = 6400 * ms, .memory = 0 } }).exceeded == null);
    try std.testing.expect(judge(linear, 1, 16, .{ .{ .time = 100 * ms, .memory = 0 }, .{ .time = 25600 * ms, .memory = 0 } }).exceeded.? == .time);
    try std.testing.expect(judge(.{ .time = .quadratic, .memory = null }, 1, 16, .{ .{ .time = 100 * ms, .memory = 0 }, .{ .time = 25600 * ms, .memory = 0 } }).exceeded == null);
    // A step of a coarse clock on work too short to read is no growth.
    try std.testing.expect(judge(linear, 1, 16, .{ .{ .time = 0, .memory = 0 }, .{ .time = 4 * ms, .memory = 0 } }).exceeded == null);
}

test "memory has a bound of its own, and a report names what grew and by how much" {
    const report = judge(.{ .time = null }, 64, 1024, .{ .{ .time = 0, .memory = 4096 }, .{ .time = 0, .memory = 1 << 20 } });
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try w.print("{f}", .{report});
    try std.testing.expectEqualStrings("sizes 64 and 1024; peak bytes 4096 and 1048576, at most 266240; the memory grew faster than its bound", w.buffered());
}
