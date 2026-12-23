//! `Plan(Call, Fault)`: when calls fail, as data.
//!
//! A plan is a list of entries, each a trigger and a fault. A caller asks
//! the plan about every call it makes, in order; the plan takes a step for
//! it and answers with the fault to inject, or null. The call and fault
//! types are the caller's own: `FaultIo` instantiates it for `IoCall` and
//! `IoFault`, and a package with raw calls of its own instantiates it for
//! those, sharing `FaultIo`'s `Steps` so both kinds of call land in one
//! sequence.
const std = @import("std");
const expect = @import("expect.zig");
const Match = @import("match.zig").Match;
const Source = @import("Source.zig");
const Steps = @import("Steps.zig");
const aegis = @import("aegis");

pub fn Plan(comptime Call: type, comptime Fault: type) type {
    return struct {
        /// Private: the entries, owned by the caller.
        entries: []const Entry,
        /// Private: what the plan was made with.
        options: Options,
        /// Private: how many entries fired so far, `options.fired` holding
        /// the first of them.
        fired_count: usize = 0,

        const Self = @This();
        /// The bit of an entry's counter that says its fault was injected.
        /// The rest of it counts matches.
        const injected: u32 = 1 << 31;

        pub const Entry = struct {
            at: At,
            fault: Fault,
            /// How many matches fire. 0 = every match from the first on.
            times: u32 = 1,
        };

        pub const At = union(enum) {
            /// The n-th call (from 1) matching `call` (null = any call) and
            /// `path`, and as many after it as `times` allows. With `after`,
            /// the index of another entry, calls count only once that entry
            /// has fired, from the call after the one it fired for: a fault
            /// sequenced after another, whatever calls a concurrent task
            /// makes before it. An entry whose match went to an entry listed
            /// before it has not fired.
            nth: struct { call: ?Call = null, n: u32, path: Match = .any, after: ?u32 = null },
            /// The call that takes this step: what `everyFault` uses.
            step: u64,
            /// Each matching call fires with this probability, drawn from
            /// the plan's `Source`, until `times` have fired.
            chance: struct { call: ?Call = null, path: Match = .any, per_million: u32 },
        };

        pub const Options = struct {
            steps: *Steps,
            /// Required when an entry is `.chance`.
            source: ?*Source = null,
            /// Caller storage, one counter per entry.
            counters: []u32,
            /// Caller storage for `fired`. Entries that fire past its end
            /// are counted but not listed.
            fired: []Fired = &.{},
        };

        pub const Fired = struct { entry: u32, step: u64 };

        /// `entries` and the storage in `options` must outlive the plan.
        pub fn init(entries: []const Entry, options: Options) Self {
            aegis.assert.invariant(options.counters.len >= entries.len, "options.counters.len >= entries.len");
            for (entries) |entry| {
                if (entry.at == .chance) aegis.assert.invariant(options.source != null, "options.source != null");
                if (entry.at == .nth) aegis.assert.invariant(entry.at.nth.n >= 1, "entry.at.nth.n >= 1");
                if (entry.at == .nth) if (entry.at.nth.after) |after| aegis.assert.invariant(after < entries.len, "after < entries.len");
            }
            var p: Self = .{ .entries = entries, .options = options };
            p.reset();
            return p;
        }

        /// Takes a step, then returns the fault of the first entry that
        /// fires for this call, or null. Every entry the call matches
        /// counts it, fired or not. O(entries).
        pub fn decide(p: *Self, call: Call, subject: ?[]const u8) ?Fault {
            return p.decideAt(p.options.steps.take(), call, subject);
        }

        /// `decide` for a step the caller has already taken.
        pub fn decideAt(p: *Self, step: u64, call: Call, subject: ?[]const u8) ?Fault {
            var chosen: ?usize = null;
            for (p.entries, p.options.counters[0..p.entries.len], 0..) |entry, *counter, i| {
                const fires = switch (entry.at) {
                    .step => |s| fires: {
                        if (s != step) break :fires false;
                        _ = count(counter);
                        break :fires true;
                    },
                    .nth => |nth| fires: {
                        if (!callMatches(nth.call, call) or !nth.path.matches(subject)) break :fires false;
                        if (nth.after) |after| if (!p.hasFired(after)) break :fires false;
                        const matches = count(counter);
                        break :fires matches >= nth.n and (entry.times == 0 or matches - nth.n < entry.times);
                    },
                    .chance => |c| fires: {
                        if (!callMatches(c.call, call) or !c.path.matches(subject)) break :fires false;
                        if (entry.times != 0 and counter.* & ~injected >= entry.times) break :fires false;
                        if (!p.options.source.?.chance(c.per_million)) break :fires false;
                        _ = count(counter);
                        break :fires true;
                    },
                };
                if (fires and chosen == null) chosen = i;
            }
            const i = chosen orelse return null;
            // Marked after every entry was asked, so an entry waiting for
            // this one does not count the call that fired it.
            p.options.counters[i] |= injected;
            if (p.fired_count < p.options.fired.len) {
                p.options.fired[p.fired_count] = .{ .entry = @intCast(i), .step = step };
            }
            p.fired_count += 1;
            return p.entries[i].fault;
        }

        /// Counts a match, and returns how many there were with it.
        fn count(counter: *u32) u32 {
            if (counter.* & ~injected != injected - 1) counter.* += 1;
            return counter.* & ~injected;
        }

        /// Whether entry `index` has fired at least once, in a call before
        /// this one.
        fn hasFired(p: *const Self, index: u32) bool {
            return p.options.counters[index] & injected != 0;
        }

        /// The entries that fired, in order, as far as `Options.fired` holds them.
        pub fn fired(p: *const Self) []const Fired {
            return p.options.fired[0..@min(p.fired_count, p.options.fired.len)];
        }

        /// How many times an entry fired, listed or not.
        pub fn firedCount(p: *const Self) usize {
            return p.fired_count;
        }

        /// Forgets every match and firing. The step counter is the caller's.
        pub fn reset(p: *Self) void {
            @memset(p.options.counters[0..p.entries.len], 0);
            p.fired_count = 0;
        }

        fn callMatches(want: ?Call, call: Call) bool {
            const w = want orelse return true;
            return std.meta.eql(w, call);
        }
    };
}

const TestCall = enum { open, read, sync };
const TestPlan = Plan(TestCall, u8);

test "nth fires on the n-th matching call, and as many after it as times says" {
    var steps: Steps = .init();
    var counters: [2]u32 = undefined;
    var fired: [8]TestPlan.Fired = undefined;
    const entries = [_]TestPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .read, .n = 2 } }, .fault = 1, .times = 2 },
        .{ .at = .{ .nth = .{ .call = .sync, .n = 1, .path = .{ .suffix = ".lock" } } }, .fault = 2, .times = 0 },
    };
    var plan: TestPlan = .init(&entries, .{ .steps = &steps, .counters = &counters, .fired = &fired });
    try expect.equal(@as(?u8, null), plan.decide(.read, "a"));
    try expect.equal(@as(?u8, 1), plan.decide(.read, "a"));
    try expect.equal(@as(?u8, null), plan.decide(.open, "a"));
    try expect.equal(@as(?u8, 1), plan.decide(.read, "b"));
    try expect.equal(@as(?u8, null), plan.decide(.read, "a"));
    try expect.equal(@as(?u8, null), plan.decide(.sync, "x"));
    try expect.equal(@as(?u8, 2), plan.decide(.sync, "x.lock"));
    try expect.equal(@as(?u8, 2), plan.decide(.sync, "y.lock"));
    try expect.equalSlices(TestPlan.Fired, &.{
        .{ .entry = 0, .step = 1 }, .{ .entry = 0, .step = 3 }, .{ .entry = 1, .step = 6 }, .{ .entry = 1, .step = 7 },
    }, plan.fired());
    plan.reset();
    try expect.equal(@as(usize, 0), plan.fired().len);
    try expect.equal(@as(?u8, null), plan.decide(.read, "a"));
}

test "an entry after another counts its calls only once that one has fired" {
    var steps: Steps = .init();
    var counters: [2]u32 = undefined;
    var fired: [4]TestPlan.Fired = undefined;
    const entries = [_]TestPlan.Entry{
        .{ .at = .{ .nth = .{ .call = .read, .n = 2 } }, .fault = 1 },
        .{ .at = .{ .nth = .{ .call = .sync, .n = 1, .after = 0 } }, .fault = 2 },
    };
    var plan: TestPlan = .init(&entries, .{ .steps = &steps, .counters = &counters, .fired = &fired });
    // A sync before the second read is not the one the plan means.
    try expect.equal(@as(?u8, null), plan.decide(.sync, null));
    try expect.equal(@as(?u8, null), plan.decide(.read, null));
    try expect.equal(@as(?u8, null), plan.decide(.sync, null));
    try expect.equal(@as(?u8, 1), plan.decide(.read, null));
    try expect.equal(@as(?u8, 2), plan.decide(.sync, null));
    try expect.equalSlices(TestPlan.Fired, &.{ .{ .entry = 0, .step = 3 }, .{ .entry = 1, .step = 4 } }, plan.fired());
}

test "an entry after another counts from the call after the one that fired it, in either order" {
    for ([_][2]TestPlan.Entry{
        .{
            .{ .at = .{ .nth = .{ .call = .read, .n = 1 } }, .fault = 1 },
            .{ .at = .{ .nth = .{ .call = .read, .n = 1, .after = 0 } }, .fault = 2 },
        },
        .{
            .{ .at = .{ .nth = .{ .call = .read, .n = 1, .after = 1 } }, .fault = 2 },
            .{ .at = .{ .nth = .{ .call = .read, .n = 1 } }, .fault = 1 },
        },
    }) |entries| {
        var steps: Steps = .init();
        var counters: [2]u32 = undefined;
        var plan: TestPlan = .init(&entries, .{ .steps = &steps, .counters = &counters });
        try expect.equal(@as(?u8, 1), plan.decide(.read, null));
        try expect.equal(@as(?u8, 2), plan.decide(.read, null));
        try expect.equal(@as(?u8, null), plan.decide(.read, null));
    }
}

test "an entry whose match went to an earlier entry has not fired for the one after it" {
    var steps: Steps = .init();
    var counters: [3]u32 = undefined;
    const entries = [_]TestPlan.Entry{
        .{ .at = .{ .step = 0 }, .fault = 1 },
        .{ .at = .{ .nth = .{ .call = .read, .n = 1 } }, .fault = 2, .times = 2 },
        .{ .at = .{ .nth = .{ .call = .sync, .n = 1, .after = 1 } }, .fault = 3 },
    };
    var plan: TestPlan = .init(&entries, .{ .steps = &steps, .counters = &counters });
    try expect.equal(@as(?u8, 1), plan.decide(.read, null));
    try expect.equal(@as(?u8, null), plan.decide(.sync, null));
    try expect.equal(@as(?u8, 2), plan.decide(.read, null));
    try expect.equal(@as(?u8, 3), plan.decide(.sync, null));
}

test "a step entry fires at exactly its step, and the first firing entry wins" {
    var steps: Steps = .init();
    var counters: [2]u32 = undefined;
    const entries = [_]TestPlan.Entry{
        .{ .at = .{ .step = 2 }, .fault = 7 },
        .{ .at = .{ .nth = .{ .n = 3 } }, .fault = 8 },
    };
    var plan: TestPlan = .init(&entries, .{ .steps = &steps, .counters = &counters });
    try expect.equal(@as(?u8, null), plan.decide(.open, null));
    try expect.equal(@as(?u8, null), plan.decide(.read, null));
    // Step 2 is also the third call: the first entry's fault is the one
    // injected and listed, and the second entry's match is spent.
    try expect.equal(@as(?u8, 7), plan.decide(.sync, null));
    try expect.equal(@as(usize, 1), plan.firedCount());
    try expect.equal(@as(?u8, null), plan.decide(.sync, null));
}

test "chance entries draw from the source, so a seed repeats them" {
    var outcomes: [2][64]bool = undefined;
    for (&outcomes) |*run| {
        var source: Source = try .init(std.testing.allocator, .{ .prng = 99 });
        defer source.deinit();
        var steps: Steps = .init();
        var counters: [1]u32 = undefined;
        const entries = [_]TestPlan.Entry{.{ .at = .{ .chance = .{ .call = .read, .per_million = 300_000 } }, .fault = 3, .times = 0 }};
        var plan: TestPlan = .init(&entries, .{ .steps = &steps, .counters = &counters, .source = &source });
        for (run) |*o| o.* = plan.decide(.read, null) != null;
    }
    try expect.equalSlices(bool, &outcomes[0], &outcomes[1]);
    const hits = std.mem.count(bool, &outcomes[0], &.{true});
    try std.testing.expect(hits > 5 and hits < 40);
}

test "a plan with a seam's own call type shares the step sequence" {
    const Raw = enum { barrier, rename };
    var steps: Steps = .init();
    var counters: [1]u32 = undefined;
    const RawPlan = Plan(Raw, anyerror);
    const entries = [_]RawPlan.Entry{.{ .at = .{ .step = 1 }, .fault = error.InputOutput }};
    var plan: RawPlan = .init(&entries, .{ .steps = &steps, .counters = &counters });
    _ = steps.take(); // a call made elsewhere takes step 0
    try expect.equal(@as(?anyerror, error.InputOutput), plan.decide(.barrier, null));
}
