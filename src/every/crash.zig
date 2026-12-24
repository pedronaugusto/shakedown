//! Crash before every Io call, and after return; recover every allowed disk image.
const std = @import("std");
const expect = @import("../expect.zig");
const Io = std.Io;
const Sim = @import("../Sim.zig");
const reports = @import("fault.zig");
const Trace = @import("../trace.zig").Trace;
const ClassedStates = @import("../sim/fs/classes.zig").ClassedStates;
const Untraced = @import("../alloc/Untraced.zig");

pub const EveryCrashOptions = struct {
    sim: Sim.Options = .{},
    /// Bound exploration at each crash point; reaching it is reported explicitly.
    /// So is a point that tries 65,536 ways to leave the disk, or sixteen for
    /// each state it may have if those are more, and has not come to the end.
    max_states: u32 = 256,
    max_steps: u64 = 100_000,
    /// Filled with the crash point, the error and the trace on failure: a
    /// recovery's, or, with no crash point, that of `setUp` or of the run
    /// itself. A run the simulation ended is named by how it ended
    /// (`error.Deadlock`, `error.TimeLimit`, `error.Stuck`,
    /// `error.DoubleClose`, `error.Unmodeled`).
    diagnostics: ?*reports.EveryFaultReport = null,
    /// The crash points this call explores: one of `count` contiguous
    /// ranges of them, so a long operation's sweep runs as several tests.
    shard: Shard = .{},
    /// Syncs that lie (`Sim.Fs.Faults.sync_lie_per_million`), explored
    /// rather than drawn: at each crash point, besides the images honest
    /// syncs allow, the images left if the last 1 to `lying_syncs` data or
    /// full syncs of node zero's disk before it lied. An honest sync
    /// persists what earlier lies left on the device, so any set of lies
    /// leaves images among those of the run of last syncs that begins at its
    /// earliest lie: these are all the lies that matter at a point whose
    /// earliest is among its last `lying_syncs` syncs. Each is
    /// one more run of the prefix and at most `max_states` more images
    /// there: a point after `m` syncs is run `1 + min(m, lying_syncs)`
    /// times. 0, the default, explores honest syncs only.
    lying_syncs: u8 = 0,

    /// Shard `index` of `count` explores the points from
    /// `points * index / count` up to the next shard's first. A range keeps
    /// together the points that leave the same states, so a state is
    /// recovered by about one shard; a state two ranges both reach is
    /// recovered in each.
    pub const Shard = reports.Shard;
};
pub const Report = reports.EveryFaultReport;
pub const Error = Sim.InitError || error{ OutOfMemory, Nondeterministic, CheckFailed, TooManySteps, FileSystemDisabled };

/// ctx: setUp(ctx, sim), run(ctx, io), recover(ctx, io, gpa),
/// check(ctx, io, gpa), optionally tearDown(ctx), promised(ctx) and
/// class(ctx, path, bytes). A crash abandons tasks
/// without executing defers; own application heap state in ctx and release
/// it in tearDown. What `run` allocates comes from `sim.allocator()`, taken
/// in setUp.
///
/// Every run's simulation has memory of its own over `gpa`, counted and
/// without a stack trace per allocation (`alloc.Untraced`): the clean run's,
/// and each crash point's, which its recoveries share since a recovery
/// restores the point's storage. `recover` and `check` are handed `gpa`, an
/// allocator of the recovery's own, of the same kind: what they allocate
/// they free. A leak in any of them fails the sweep (`error.CheckFailed`,
/// the report's failure `error.Leaked` at its point), after the leaking run
/// is made again on traced allocators, whose report names each leaked block.
/// Recovery runs on a fresh scheduler with the crashed storage. The returned
/// bounded count makes an incomplete exploration visible to the caller.
/// A point recovers each state it can leave once (the same tree,
/// `Sim.Fs.Snapshot.digest`), and a later point that can leave it too
/// recovers it again: what `check` compares it with may have changed. The
/// old file is a state to accept while a write is under way, and a loss
/// once the write has returned.
///
/// A context that declares `promised(ctx) u64` says what that is: a number
/// that differs wherever `check` would judge one storage differently, such
/// as how many writes have returned. It is asked where the run stopped. A
/// state is then recovered once for each number, by the first point to leave
/// it, and counted in `repeated` at every other. A point with the storage
/// and the number of the one before it (a call between them that changed
/// nothing on disk or in the journal) leaves the same states, so they are
/// not drawn again: they are counted in `repeated` as drawing them would
/// have counted them. A number that leaves out something `check` compares
/// hides what depends on it. One for a check that looks at the storage alone
/// is a constant.
///
/// The last point, after `run` returned, recovers every state it can leave
/// whatever the number says: all the run had to promise is promised there, so
/// a number that leaves out a returned call fails there when its loss is still
/// possible at the end. What only a point in the middle could lose is not
/// found so. `last` counts the recoveries this adds. Of a sweep in shards, the
/// last shard makes them.
///
/// A context that declares `class(ctx, path, bytes) !?u64` says which bytes of
/// a file come to the same for `recover` and `check`: those one number is
/// returned for, and bytes with null like no others. It is for a file that is
/// checked before it is believed and made again when it is refused (an index, a
/// cache with a checksum), which a crash can leave torn in more ways than a
/// sweep can recover: all that is refused is one class. A point then recovers
/// one state for each combination of classes with the rest of the disk, in
/// place of one for each combination of bytes, so `max_states` bounds those. Which
/// bytes a file may hold, a whole older version among them, is still what the
/// disk could leave, and is found for each file in full before it is classed.
/// A class is a claim: `recover` and `check` do the same whichever of its bytes
/// they find. The number depends on the path, the bytes and what `promised`
/// returns, and on nothing else of the context's: a state is not recovered
/// again at a later point where all three are the same. A file cut short and one with a hole are two classes where one is
/// written over and the other replaced, and a file that is absent is none. The
/// function is called outside the simulation, with a path relative to the
/// working directory. An error from it fails the sweep. A file with two paths
/// or an unreadable sector is not classed. `unmerged` counts the states before
/// the classes and `classed` those after: a class that takes in too much shows
/// as few states out of many.
///
/// `rejudged` counts the states recovered again since an earlier point left
/// them.
pub fn everyCrash(gpa: std.mem.Allocator, ctx: anytype, options: EveryCrashOptions) Error!Report {
    return (try sweepAll(gpa, ctx, options, true)).report;
}

/// `everyCrash`, and how many of the runs its points made had the previous
/// point's storage and drew no state; with `skip` false every point draws
/// its states (the tests' reference).
const Swept = struct { report: Report, skipped: u32 };

fn sweepAll(gpa: std.mem.Allocator, ctx: anytype, options: EveryCrashOptions, skip: bool) Error!Swept {
    if (options.sim.fs == null) return error.FileSystemDisabled;
    if (options.max_states == 0) return error.CheckFailed;
    if (!options.shard.valid()) return error.CheckFailed;
    var config = options.sim;
    config.max_steps = options.max_steps;
    config.trace = .all;
    // The clean run's memory lasts the sweep: its trace is every point's baseline.
    var memory: Memory = .init(gpa, false);
    const swept = sweepFrom(gpa, memory.allocator(), ctx, options, config, skip);
    const leaks = memory.deinit();
    const done = try swept;
    if (leaks == 0) return done;
    var loud: Memory = .init(gpa, true);
    if (cleanRun(gpa, loud.allocator(), ctx, unreported(options), config)) |again| again.deinit() else |err| Untraced.rerunFailed(err);
    _ = loud.deinit();
    return leaked(gpa, options, done.report, null);
}

/// The options for a run made again, to name what leaked: the report is of
/// the leak, so nothing else fills it.
fn unreported(options: EveryCrashOptions) EveryCrashOptions {
    var quiet = options;
    quiet.diagnostics = null;
    return quiet;
}

/// The clean run, on `a`: the simulation it returns holds its trace. The
/// report of one that failed is `gpa`'s.
fn cleanRun(gpa: std.mem.Allocator, a: std.mem.Allocator, ctx: anytype, options: EveryCrashOptions, config: Sim.Options) Error!*Sim {
    const clean = try Sim.init(a, config);
    errdefer clean.deinit();
    try setup(gpa, ctx, options, clean, .{});
    defer teardown(ctx);
    const err = switch (clean.run(Root(@TypeOf(ctx)).run, .{ clean.io(), ctx })) {
        .finished => return clean,
        .step_limit => return error.TooManySteps,
        else => |outcome| reports.outcomeError(outcome),
    };
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return fail(gpa, options, clean, .{ .steps = clean.steps(), .runs = 1 }, null, err);
}

/// The sweep after a clean run on `clean_memory`; the points' memory is
/// their own, over `gpa`.
fn sweepFrom(gpa: std.mem.Allocator, clean_memory: std.mem.Allocator, ctx: anytype, options: EveryCrashOptions, config: Sim.Options, skip: bool) Error!Swept {
    const clean = try cleanRun(gpa, clean_memory, ctx, options, config);
    defer clean.deinit();
    // One run of a point per lie count: the honest one, then 1 to `lying_syncs` lies.
    const runs_per_point = @as(usize, options.lying_syncs) + 1;
    const prior = try gpa.alloc(?Sweep.Seen, runs_per_point);
    defer gpa.free(prior);
    const current = try gpa.alloc(?Sweep.Seen, runs_per_point);
    defer gpa.free(current);
    @memset(prior, null);
    var sweep: Sweep = .{ .gpa = gpa, .options = options, .config = config, .baseline = clean.trace().records(), .report = .{ .steps = clean.steps(), .runs = 1 }, .prior = prior, .current = current, .skip = skip };
    defer sweep.recovered.deinit(gpa);
    defer sweep.earlier.deinit(gpa);
    defer sweep.met.deinit(gpa);
    // The first point is before call 1; the last is after the root returned.
    const points = options.shard.range(sweep.report.steps + 1);
    for (@intCast(points.first)..@intCast(points.end)) |point| {
        @memset(sweep.current, null);
        if (comptime !promises(@TypeOf(ctx))) {
            sweep.recovered.clearRetainingCapacity();
        } else if (sweep.isLast(point)) {
            std.mem.swap(std.AutoHashMapUnmanaged(Sweep.State, void), &sweep.earlier, &sweep.recovered);
        }
        const syncs = try sweep.point(ctx, point, null, 0);
        for (1..@as(usize, @min(syncs, options.lying_syncs)) + 1) |lies| _ = try sweep.point(ctx, point, @intCast(syncs - lies), lies);
        std.mem.swap([]?Sweep.Seen, &sweep.prior, &sweep.current);
    }
    return .{ .report = sweep.report, .skipped = sweep.skipped };
}

fn Root(comptime Ctx: type) type {
    return struct {
        fn run(io: Io, context: Ctx) !void {
            try context.run(io);
        }
        fn recover(io: Io, context: Ctx, gpa: std.mem.Allocator) !void {
            try context.recover(io, gpa);
            try context.check(io, gpa);
        }
    };
}

/// A run's memory: counted without a stack trace per allocation, or traced
/// when a leak is being named.
const Memory = union(enum) {
    quiet: Untraced,
    loud: std.heap.SafeAllocator,

    fn init(backing: std.mem.Allocator, loud: bool) Memory {
        return if (loud) .{ .loud = Untraced.traced(backing) } else .{ .quiet = .init(backing) };
    }

    /// The allocator. `m` must not move while it is in use.
    fn allocator(m: *Memory) std.mem.Allocator {
        return switch (m.*) {
            .quiet => |*q| q.allocator(),
            .loud => |*l| l.allocator(),
        };
    }

    /// The blocks still live, freed; a traced one logs each with the stack
    /// it was allocated from.
    fn deinit(m: *Memory) usize {
        return switch (m.*) {
            .quiet => |*q| q.deinit(),
            .loud => |*l| l.deinit(),
        };
    }
};

/// A sweep that leaked fails with `error.Leaked` at the leaking point,
/// `null` for the clean run.
fn leaked(gpa: std.mem.Allocator, options: EveryCrashOptions, report: Report, injected: ?reports.Injected) Error {
    const diagnostics = options.diagnostics orelse return error.CheckFailed;
    const trace = gpa.dupe(u8, "a leak: the traced run's report names each leaked block\n") catch return error.OutOfMemory;
    diagnostics.* = report;
    diagnostics.failure = .{ .injected = injected, .err = error.Leaked, .trace = trace };
    diagnostics.gpa = gpa;
    return error.CheckFailed;
}

const Sweep = struct {
    gpa: std.mem.Allocator,
    options: EveryCrashOptions,
    config: Sim.Options,
    baseline: []const Trace(Sim.Event).Record,
    report: Report,
    /// The states recovered so far: this point's, and with `promised` those
    /// of every point.
    recovered: std.AutoHashMapUnmanaged(State, void) = .empty,
    /// At the last point, with `promised`: what the points before it recovered.
    earlier: std.AutoHashMapUnmanaged(State, void) = .empty,
    /// Every storage recovered so far, whatever was promised.
    met: std.AutoHashMapUnmanaged(u128, void) = .empty,
    /// What the previous point's run of each lie count left, and this point's.
    prior: []?Seen,
    current: []?Seen,
    /// Runs whose storage was the previous point's, which drew no state.
    skipped: u32 = 0,
    /// Whether such a run draws no state.
    skip: bool,

    /// A disk image, and what the run that left it had promised.
    const State = struct { storage: u128, promised: u64 };

    /// A run's storage (`Model.stateDigest`), what it had promised, how many
    /// states it drew, and whether it reached `max_states`.
    const Seen = struct { storage: u128, promised: u64, states: u32, unmerged: u64, bounded: bool };

    /// Runs the operation to `point` and recovers each image its disk may
    /// crash to, its syncs from `lie_from` on lying, the point's run `slot`
    /// (its lie count). Returns how many data or full syncs the prefix made.
    /// The point's simulations, and each recovery's `recover` and `check`,
    /// have memory of their own; a leak in any runs the point again traced,
    /// every state recovered, and fails it.
    fn point(sweep: *Sweep, ctx: anytype, at: usize, lie_from: ?u32, slot: usize) Error!u32 {
        var memory: Memory = .init(sweep.gpa, false);
        var leaks: usize = 0;
        const ran = sweep.pointOn(ctx, at, lie_from, slot, memory.allocator(), false, &leaks);
        leaks += memory.deinit();
        const syncs = try ran;
        if (leaks == 0) return syncs;
        var loud: Memory = .init(sweep.gpa, true);
        var again: usize = 0;
        if (sweep.pointOn(ctx, at, lie_from, slot, loud.allocator(), true, &again)) |_| {} else |err| Untraced.rerunFailed(err);
        _ = loud.deinit();
        return leaked(sweep.gpa, sweep.options, sweep.report, sweep.injectedAt(at));
    }

    /// Counts a point's states before the classes and after, for a context with classes.
    fn merged(sweep: *Sweep, comptime Ctx: type, unmerged: u64, states: u32) void {
        if (comptime !classes(Ctx)) return;
        sweep.report.unmerged +|= unmerged;
        sweep.report.classed += states;
    }

    /// Whether the point `at` is the one after the root returned.
    fn isLast(sweep: *const Sweep, at: usize) bool {
        // Not where the records end: a call whose process was killed has a
        // step and no record.
        return at == sweep.report.steps;
    }

    /// The crash before the call at step `at + 1`, or none after the root returned.
    fn injectedAt(sweep: *const Sweep, at: usize) ?reports.Injected {
        // The records are in the order their calls returned, which another
        // task's waiting call parts from the order they were made in.
        for (sweep.baseline) |record| if (record.step == at + 1) return .{ .step = at + 1, .call = record.event.call, .fault = .crash };
        return null;
    }

    /// `point` on `a`, adding the recoveries' leaks to `leaks`. `loud`, to
    /// name a leak: every state is recovered, none skipped as seen before,
    /// on traced allocators.
    fn pointOn(sweep: *Sweep, ctx: anytype, at: usize, lie_from: ?u32, slot: usize, a: std.mem.Allocator, loud: bool, leaks: *usize) Error!u32 {
        const options = if (loud) unreported(sweep.options) else sweep.options;
        var config = sweep.config;
        config.max_steps = at;
        const stopped = try Sim.init(a, config);
        defer stopped.deinit();
        stopped.fs().model.lie_from = lie_from;
        try setup(sweep.gpa, ctx, options, stopped, sweep.report);
        defer teardown(ctx);
        const outcome = stopped.run(Root(@TypeOf(ctx)).run, .{ stopped.io(), ctx });
        if (outcome != .step_limit and outcome != .finished) {
            return fail(sweep.gpa, options, stopped, sweep.report, sweep.injectedAt(at), reports.outcomeError(outcome));
        }
        const prefix = stopped.trace().records();
        if (prefix.len > sweep.baseline.len) return error.Nondeterministic;
        for (prefix, sweep.baseline[0..prefix.len]) |actual, expected| {
            if (!std.meta.eql(actual.event, expected.event)) return error.Nondeterministic;
        }
        // The point's states share the files none of them changed.
        var images: Sim.Fs.ImageDigests = .init(a);
        defer images.deinit();
        const storage = try stopped.fs().model.stateDigest(&images);
        const syncs = stopped.fs().model.syncs;
        const promised: u64 = if (comptime promises(@TypeOf(ctx))) ctx.promised() else 0;
        // The previous point's storage and promise: the same crash states,
        // each recovered or found repeated there, so each is a repeat here.
        // Where nothing says what was promised, no point repeats another, and
        // the last one recovers its states whatever was said.
        if (comptime promises(@TypeOf(ctx))) if (sweep.skip and !loud and !sweep.isLast(at)) if (sweep.prior[slot]) |seen| if (seen.storage == storage and seen.promised == promised) {
            sweep.report.repeated += seen.states;
            sweep.merged(@TypeOf(ctx), seen.unmerged, seen.states);
            if (seen.bounded) sweep.report.bounded += 1;
            sweep.current[slot] = seen;
            sweep.skipped += 1;
            return syncs;
        };
        var states: States(@TypeOf(ctx)) = try .init(stopped.fs().model, ctx, &images, options.max_states +| 1);
        defer states.deinit();
        var count: u32 = 0;
        var bounded = false;
        while (states.next() catch |err| return switch (@as(anyerror, err)) {
            error.OutOfMemory => error.OutOfMemory,
            else => |e| fail(sweep.gpa, options, stopped, sweep.report, sweep.injectedAt(at), e),
        }) |found| {
            const snap = found.snap;
            defer snap.deinit();
            if (count == options.max_states) {
                sweep.report.bounded += 1;
                bounded = true;
                break;
            }
            count += 1;
            const digest = found.digest;
            if (!loud) {
                const state: State = .{ .storage = digest, .promised = promised };
                if ((try sweep.recovered.getOrPut(sweep.gpa, state)).found_existing) {
                    sweep.report.repeated += 1;
                    continue;
                }
                const met = (try sweep.met.getOrPut(sweep.gpa, digest)).found_existing;
                if (sweep.earlier.contains(state)) {
                    sweep.report.last += 1;
                } else if (met) sweep.report.rejudged += 1;
            }
            var recovery_options = options.sim;
            recovery_options.faults = &.{};
            const recovery = try Sim.init(a, recovery_options);
            defer recovery.deinit();
            recovery.fs().restore(snap);
            var own: Memory = .init(sweep.gpa, loud);
            const recovered = recovery.run(Root(@TypeOf(ctx)).recover, .{ recovery.io(), ctx, own.allocator() });
            leaks.* += own.deinit();
            sweep.report.runs += 1;
            if (recovered != .finished) {
                return fail(sweep.gpa, options, recovery, sweep.report, sweep.injectedAt(at), reports.outcomeError(recovered));
            }
        }
        if (states.bounded and !bounded) {
            sweep.report.bounded += 1;
            bounded = true;
        }
        sweep.merged(@TypeOf(ctx), states.unmerged, count);
        sweep.current[slot] = .{ .storage = storage, .promised = promised, .states = count, .unmerged = states.unmerged, .bounded = bounded };
        return syncs;
    }
};
/// Whether the context says what its `check` compares a state with.
fn promises(comptime Ctx: type) bool {
    return @hasDecl(@typeInfo(Ctx).pointer.child, "promised");
}
/// Whether the context says which bytes of a file come to the same.
fn classes(comptime Ctx: type) bool {
    return @hasDecl(@typeInfo(Ctx).pointer.child, "class");
}
/// A point's states and their identities: up to the context's classes, or
/// every one the disk could come back in.
fn States(comptime Ctx: type) type {
    if (classes(Ctx)) return ClassedStates(Ctx);
    return struct {
        states: Sim.Fs.CrashStateIterator,
        images: *Sim.Fs.ImageDigests,
        unmerged: u64 = 0,
        bounded: bool = false,

        fn init(fs: @FieldType(Sim.Fs, "model"), _: Ctx, images: *Sim.Fs.ImageDigests, limit: u32) error{OutOfMemory}!@This() {
            return .{ .states = try fs.crashStates(limit), .images = images };
        }
        fn deinit(s: *@This()) void {
            s.states.deinit();
        }
        fn next(s: *@This()) error{OutOfMemory}!?struct { snap: Sim.Fs.Snapshot, digest: u128 } {
            const snap = try s.states.next() orelse {
                s.bounded = s.states.bounded;
                return null;
            };
            errdefer snap.deinit();
            return .{ .snap = snap, .digest = try snap.digest(s.images) };
        }
    };
}
fn setup(gpa: std.mem.Allocator, ctx: anytype, options: EveryCrashOptions, sim: *Sim, report: Report) Error!void {
    ctx.setUp(sim) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return fail(gpa, options, sim, report, null, err);
    };
}
fn teardown(ctx: anytype) void {
    if (@hasDecl(@typeInfo(@TypeOf(ctx)).pointer.child, "tearDown")) ctx.tearDown();
}

/// Fails the sweep, with `err` and `sim`'s trace in the report.
fn fail(gpa: std.mem.Allocator, options: EveryCrashOptions, sim: *Sim, report: Report, injected: ?reports.Injected, err: anyerror) Error {
    const diagnostics = options.diagnostics orelse return error.CheckFailed;
    var writer: Io.Writer.Allocating = .init(gpa);
    errdefer writer.deinit();
    sim.trace().format(&writer.writer) catch return error.OutOfMemory;
    const trace = writer.toOwnedSlice() catch return error.OutOfMemory;
    diagnostics.* = report;
    diagnostics.failure = .{ .injected = injected, .err = err, .trace = trace };
    diagnostics.gpa = gpa;
    return error.CheckFailed;
}

const testing = std.testing;

test "a crash point whose storage is the previous point's draws no state, and the report is the one drawing them gives" {
    // A durable replace with calls between its steps that touch no file: each
    // point after one of them has the storage of the point before it.
    const Quiet = struct {
        recovered: u64 = 0,
        pub fn setUp(_: *@This(), sim: *Sim) !void {
            try sim.fs().write("dest", "old");
        }
        pub fn run(_: *@This(), io: Io) !void {
            const cwd = Io.Dir.cwd();
            const file = try cwd.createFile(io, "temp", .{});
            defer file.close(io);
            try file.writePositionalAll(io, "new", 0);
            for (0..4) |_| _ = Io.Clock.Timestamp.now(io, .awake);
            try file.sync(io);
            for (0..4) |_| _ = Io.Clock.Timestamp.now(io, .awake);
            try cwd.rename("temp", cwd, "dest", io);
        }
        pub fn recover(ctx: *@This(), _: Io, _: std.mem.Allocator) !void {
            ctx.recovered += 1;
        }
        pub fn promised(_: *const @This()) u64 {
            return 0;
        }
        /// Every state passes: what is compared is the sweep's report, and a lying sync may leave
        /// either file's bytes behind.
        pub fn check(_: *@This(), _: Io, _: std.mem.Allocator) !void {}
    };
    for ([_]u8{ 0, 2 }) |lying_syncs| {
        const options: EveryCrashOptions = .{ .sim = .{ .watchdog = null }, .max_states = 64, .lying_syncs = lying_syncs };
        var drawing: Quiet = .{};
        const reference = try sweepAll(testing.allocator, &drawing, options, false);
        try expect.equal(@as(u32, 0), reference.skipped);
        var skipping: Quiet = .{};
        const swept = try sweepAll(testing.allocator, &skipping, options, true);
        // The clock reads change nothing stored: at least each one's point after the first of a run of them.
        try testing.expect(swept.skipped >= 6);
        try expect.equal(reference.report, swept.report);
        try expect.equal(drawing.recovered, skipping.recovered);
    }
}
