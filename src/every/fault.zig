//! `everyFault`: every single fault at every step of an operation.
//!
//! One clean run records the operation's calls. Then, for each step and
//! each fault that applies to the call made there, a fresh run injects that
//! fault at that step and the caller's `check` judges the result. Every
//! faulted run must make the same calls as the clean run up to its step;
//! one that does not fails the whole as `Nondeterministic`, naming the
//! first record that differed, so a faulted run never silently tests the
//! wrong call. Every run's `io.random` draws from the same seed, so a
//! name drawn from it is the same in every run.
//!
//! A network peer can also say nothing at all, and code that waits on it
//! needs a timeout of its own. Asked to (`EveryFaultOptions.silent_peer`),
//! the sweep makes the peer silent at each read and accept, and the
//! operation must still end.
//!
//! A context that can write its object's state down (`writeState`) has two
//! promises more checked of every call its fault failed: it left the state
//! as it was, and made again on the same object it succeeds.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const io_call = @import("../io_call.zig");
const IoCall = io_call.IoCall;
const IoFault = io_call.IoFault;
const FaultIo = @import("../FaultIo.zig");
const IoTrace = FaultIo.IoTrace;
const Sim = @import("../Sim.zig");

/// One of `count` contiguous ranges of a sweep's points, so a long
/// operation's sweep runs as several tests, each well inside a watchdog:
/// shard `index` takes the points from `points * index / count` up to the
/// next shard's first. `everyFault`'s points are the clean run's steps,
/// `everyCrash`'s its crash points.
pub const Shard = struct {
    index: u32 = 0,
    count: u32 = 1,

    /// The points, numbered from 0 of `points`, this shard explores.
    pub fn range(s: Shard, points: u64) struct { first: u64, end: u64 } {
        return .{ .first = s.boundary(points, s.index), .end = s.boundary(points, s.index + 1) };
    }
    fn boundary(s: Shard, points: u64, at: u32) u64 {
        return points / s.count * at + (points % s.count) * at / s.count;
    }
    /// Whether `index` names one of `count` shards.
    pub fn valid(s: Shard) bool {
        return s.count != 0 and s.index < s.count;
    }
};

/// What `everyFault` tries, and what it keeps when a run fails.
pub const EveryFaultOptions = struct {
    /// Errors tried at every step whose call can return them.
    errors: []const anyerror = &.{ error.InputOutput, error.NoSpaceLeft, error.AccessDenied },
    /// Reads and writes that moved bytes: `short(0)`, which is no progress,
    /// or on a network read the peer's close (and is not tried on a positional
    /// read, where it is the end of the file), and `short(half)`.
    short: bool = true,
    /// `cancel` at every cancelation point. What is canceled is the task
    /// `run` is called on: at a call another task makes, one `run` started,
    /// the call is made and the cancel lands on `run`'s own task, at its next
    /// cancelation point. A run whose cancel could not land, under blocked
    /// cancel protection or for want of a point to land at, is checked as a
    /// clean run.
    cancel: bool = true,
    /// Errors tried as lost answers (`fail_after`): the call is made, then
    /// returns the error, at every step whose call can.
    lost_answers: []const anyerror = &.{},
    /// `fail(OutOfMemory)` at every call through `FaultIo.allocator`.
    alloc: bool = true,
    /// Every run's `io.random` and `randomSecure` draw from a generator
    /// seeded with this, so a name drawn from them is the same name in
    /// every run and the determinism check holds. A run never sees the
    /// base's randomness.
    random_seed: u64 = 0,
    /// A clean run longer than this is refused as `TooManySteps`.
    max_steps: u64 = 100_000,
    /// What a failing run's trace keeps for the report.
    trace: IoTrace.Mode = .{ .last = 64 },
    /// Filled when a run fails, if given. Free with `EveryFaultReport.deinit`.
    diagnostics: ?*EveryFaultReport = null,
    /// The steps this call faults: one of `count` contiguous ranges of the
    /// clean run's steps. Every shard makes the clean run, which each
    /// faulted run is held to.
    shard: Shard = .{},
    /// Each run, the clean one and every faulted one, on a fresh `Sim`
    /// made with these options: the same seed, so the same schedule, and
    /// the run's one fault planned as the simulation's fault part. `setUp`,
    /// `run`, `check` and `tearDown` run inside the simulation's root task,
    /// and the `base` `everyFault` is given is not used. Code that runs
    /// tasks concurrently is then swept in one order its seed draws, the
    /// same order every run, where on a real `Io` the order is the
    /// machine's and a faulted run may part from the clean one for that
    /// alone; other seeds explore other orders. Null runs on `base`.
    sim: ?Sim.Options = null,
    /// Also tries a silent peer, at every network read and accept of the clean
    /// run, and `run` must then end within this much virtual time, counted
    /// from its start: a result or an error, for `check` to judge. Two runs at
    /// a read, `Injected.fault` naming the first call's: `stall`, a peer that
    /// says nothing; and `short(half)`, one that gives half of what it gave
    /// the clean run and nothing after (one byte where the trace does not say
    /// how much that was, as for a read in a `Batch`). One at an accept: no
    /// one connects. Every later read of that connection, or accept on that
    /// listener, waits too, until a cancel or its own timeout ends the wait;
    /// other connections go on, a new one to the same peer included. A run that
    /// waits for ever fails as `error.Deadlock`, one past the bound as
    /// `error.TimeLimit`; neither hangs the test. It needs `sim`, whose time
    /// is virtual: without one the sweep fails as `error.NoVirtualTime`
    /// before a run is made. Null tries none.
    silent_peer: ?Io.Duration = null,
};

/// Why `everyFault` failed: a run failed its check (or its `setUp`, or what
/// is asked of a failed call with `writeState`), a faulted run left the
/// clean run's calls, the clean run took more than `max_steps`, or memory
/// ran out.
pub const EveryFaultError = error{ OutOfMemory, Nondeterministic, CheckFailed, TooManySteps };

/// The fault a run injected, and where.
pub const Injected = struct {
    step: u64,
    call: IoCall,
    fault: IoFault,
    /// The peer was silent after it: every later call like it on the same
    /// connection, or listener, stalled (`EveryFaultOptions.silent_peer`).
    silent: bool = false,
};

/// What `everyFault` did: the clean run's steps, the runs made and, when
/// one failed, how.
pub const EveryFaultReport = struct {
    /// Steps in the clean run.
    steps: u64 = 0,
    /// Runs made, the clean one included.
    runs: u64 = 0,
    /// everyCrash: crash points at which the state bound stopped exploration.
    bounded: u64 = 0,
    /// everyCrash: crash states whose recovery is not made again: this point
    /// recovered them, or, for a context with `promised`, an earlier one
    /// that had promised the same.
    repeated: u64 = 0,
    /// everyCrash: crash states recovered again since an earlier point left
    /// them: with `promised`, those met again under a new promise, and
    /// without it, every one met again.
    rejudged: u64 = 0,
    /// everyCrash, for a context with `promised`: crash states of the last
    /// point, after the operation returned, recovered again though an earlier
    /// point recovered them under the same promise. In neither `repeated` nor
    /// `rejudged`.
    last: u64 = 0,
    /// everyCrash, for a context with `class`: the crash states of every
    /// point, each combination of bytes one, before the classes merged them.
    /// Two files of the same bytes that a path may lead to count apart, which
    /// `runs` counts once.
    /// A point past its bound adds those it had come to.
    unmerged: u64 = 0,
    /// everyCrash, for a context with `class`: what the classes made of them.
    classed: u64 = 0,
    /// everyFault: calls a faulted run made as the clean run did, before its
    /// fault's step, that were still waiting when the fault fired, so their
    /// outcomes were not compared (an accept, a read another task waits on).
    excused: u64 = 0,
    /// everyFault: calls of the clean run that never returned, since their
    /// process was killed. They have no record to say what could fail, so no
    /// fault was tried at them. Every shard counts them all.
    untried: u64 = 0,
    /// everyFault, for a context with `writeState`: calls their fault failed
    /// that left the state as it was and succeeded when made again.
    retried: u64 = 0,
    failure: ?Failure = null,
    /// Private: what `failure.trace` was allocated with.
    gpa: ?Allocator = null,

    pub const Failure = struct {
        /// Null when the clean run failed its check, and at a point of
        /// `everyCrash` before a call that never returned, since its process
        /// was killed: no record says which it was.
        injected: ?Injected,
        /// What `check` (or `setUp`) returned, or `error.Nondeterministic`,
        /// or `error.StateChanged`: the call failed and `writeState` wrote
        /// something else than before it.
        err: anyerror,
        /// The failure is the call's made again, with no fault, after the
        /// one `injected` failed: what `run` returned, or what `check`
        /// returned of it.
        retry: bool = false,
        /// For `Nondeterministic`: the first record of the failing run that
        /// the clean run did not have.
        difference: ?u64 = null,
        /// The failing run's trace, one line per record; for
        /// `StateChanged`, then where the two states part.
        trace: []const u8,
    };

    pub fn deinit(r: *EveryFaultReport) void {
        if (r.failure) |f| if (r.gpa) |gpa| gpa.free(f.trace);
        r.* = undefined;
    }
};

/// Runs the operation `ctx` describes once clean, then once per single
/// fault at each of its steps. `ctx` is
/// a pointer to a struct with:
///
///     fn setUp(ctx, fio: *FaultIo) anyerror!void      fresh state for each run
///     fn run(ctx, io: Io) anyerror!void               the operation under test
///     fn check(ctx, io: Io, result: anyerror!void, injected: ?Injected) anyerror!void
///     fn tearDown(ctx) void
///     fn faultsFor(ctx, record: IoTrace.Record) []const IoFault   optional, for a seam's calls
///     fn writeState(ctx, io: Io, w: *Io.Writer) anyerror!void     optional, the object's state
///
/// `check` gets the run's `Io` and judges what the operation left behind;
/// it fails the whole by returning an error. Its `injected` is the fault
/// the run was given, or null for the clean run and for a cancel that
/// could not land. `check` runs before
/// `tearDown`, and `tearDown` follows every run whose `setUp` succeeded.
/// Allocation is faulted through the allocators `setUp` makes with
/// `fio.allocator`.
///
/// Make every call through the faulted `Io`, and every allocation through
/// `fio.allocator`, inside `run`: a second request, a client's or a server's
/// teardown included. A faulted run is held to the clean run's calls when
/// `run` returns, but the clean run's trace keeps whatever `check` and
/// `tearDown` call through it too, so each of those calls becomes a step
/// whose fault never fires in time and the run is called `Nondeterministic`.
/// Keep what `run` saw in `ctx`, and let `check` judge that; it may make
/// calls of its own on an `Io` no fault reaches.
///
/// With `writeState`, `run` is one call on an object `setUp` made, and only
/// the steps `run` makes are faulted, so `setUp` may make the object with
/// `fio.allocator`. `writeState` writes what a failed call must leave as it
/// was, in any form in which equal states are equal bytes: a list's
/// elements, a file's contents, a version, and not a capacity or a count of
/// attempts. It is written before `run` and again after a `run` its fault
/// failed, and the two must be the same (`error.StateChanged`). `check`
/// judges that run as any other. Then `run` is made again on the same
/// object, with no fault: it must succeed, and `check` judges it as a clean
/// run, its `injected` null. `check` must therefore leave the object as it
/// is. A cancel the failed call put back (`Io.recancel`) is taken before
/// the state is written, as a caller that goes on takes it. A `run` that
/// succeeds in spite of its fault is judged by `check` alone. A call failed
/// by a lost answer (`EveryFaultOptions.lost_answers`) is held to the same,
/// though the step was made: sweep those with a context that has no
/// `writeState` when the call may not undo it.
///
/// Faulted runs are compared with the clean run by step, not by the order
/// calls returned in: a fault that ends a waiting call early (an accept, a
/// read another task waits on) moves its record and nothing else. Up to the
/// fault's step a run makes exactly the clean run's calls, and every call
/// that returned before the fault fired returned as it did; a call still
/// waiting then is excused its outcome and counted in `excused`. So is one
/// that never returns, in either run, because the process that made it was
/// killed.
pub fn everyFault(gpa: Allocator, base: Io, ctx: anytype, options: EveryFaultOptions) EveryFaultError!EveryFaultReport {
    if (!options.shard.valid()) return error.CheckFailed;
    if (options.silent_peer != null and options.sim == null) {
        if (options.diagnostics) |d| d.* = .{ .failure = .{ .injected = null, .err = error.NoVirtualTime, .trace = "" } };
        return error.CheckFailed;
    }
    var report: EveryFaultReport = .{};
    const clean_run = try Run.init(gpa, base, options, &report, .all, &.{});
    defer clean_run.deinit();
    const clean = clean_run.fio;
    var swept: Swept = .{};
    try clean_run.once(gpa, ctx, options, &report, .{ .clean = &swept });
    report.steps = clean.steps().peek();
    if (report.steps > options.max_steps) return error.TooManySteps;

    const records = clean.trace().records();
    const range = options.shard.range(records.len);
    // The clean run's calls by step, for each faulted run to be held to: what
    // returned, and what was begun and never did.
    const by_step = std.mem.concat(gpa, Entry, &.{ clean.trace().entriesKept().?, clean.unreturned() }) catch return error.OutOfMemory;
    defer gpa.free(by_step);
    // Each call has a step of its own.
    std.mem.sortUnstable(Entry, by_step, {}, earlier);
    for (clean.unreturned()) |call| report.untried += @intFromBool(call.step >= swept.first and call.step < swept.end);
    var faults: std.ArrayList(IoFault) = .empty;
    defer faults.deinit(gpa);
    var silent: [2]IoFault = undefined;
    for (records[@intCast(range.first)..@intCast(range.end)]) |record| {
        if (record.step < swept.first or record.step >= swept.end) continue;
        try candidates(gpa, ctx, options, record, &faults);
        for (faults.items) |fault| {
            const injected: Injected = .{ .step = record.step, .call = record.event.call, .fault = fault };
            try inject(gpa, base, ctx, options, &report, .{ .injected = injected, .clean = by_step, .clean_run = clean });
        }
        for (silences(options, record, &silent)) |fault| {
            const injected: Injected = .{ .step = record.step, .call = record.event.call, .fault = fault, .silent = true };
            try inject(gpa, base, ctx, options, &report, .{ .injected = injected, .clean = by_step, .clean_run = clean });
        }
    }
    return report;
}

/// A fresh run with `faulted`'s fault at its step, and its peer silent from
/// there on when it is to be.
fn inject(gpa: Allocator, base: Io, ctx: anytype, options: EveryFaultOptions, report: *EveryFaultReport, faulted: Faulted) EveryFaultError!void {
    const injected = faulted.injected;
    const mode: IoTrace.Mode = if (options.trace == .off) .{ .last = 1 } else options.trace;
    const run = try Run.init(gpa, base, options, report, mode, &.{.{ .at = .{ .step = injected.step }, .fault = injected.fault }});
    defer run.deinit();
    if (injected.silent) run.fio.silencePeer();
    try run.once(gpa, ctx, options, report, .{ .faulted = faulted });
}

/// One run's `Io`: a `FaultIo` over the base, or the fault part of a fresh
/// simulation (`EveryFaultOptions.sim`), whose root task the run is made in.
const Run = struct {
    fio: *FaultIo,
    sim: ?*Sim,

    fn init(gpa: Allocator, base: Io, options: EveryFaultOptions, report: *EveryFaultReport, mode: IoTrace.Mode, plan: []const FaultIo.IoPlan.Entry) EveryFaultError!Run {
        const sim_options = options.sim orelse {
            const fio = FaultIo.init(gpa, base, .{ .trace = mode, .random_seed = options.random_seed, .plan = plan }) catch |err| return outOfMemory(err);
            return .{ .fio = fio, .sim = null };
        };
        var config = sim_options;
        config.faults = plan;
        config.fault_part = .{ .trace = mode, .random_seed = options.random_seed };
        const sim = Sim.init(gpa, config) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A one-entry plan built from a call's own fault always applies.
            error.FaultNotInErrorSet, error.FaultNotApplicable => unreachable, // unreachable: candidates and silences check every fault
            // The simulation's own options cannot be met: no run is made.
            error.ExecutorUnavailable, error.InvalidLink, error.InvalidSchedule => {
                if (options.diagnostics) |d| d.* = .{ .runs = report.runs, .failure = .{ .injected = null, .err = err, .trace = "" } };
                return error.CheckFailed;
            },
        };
        return .{ .fio = sim.faults().?, .sim = sim };
    }

    fn deinit(r: Run) void {
        if (r.sim) |sim| sim.deinit() else r.fio.deinit();
    }

    /// `once`, in the simulation's root task when there is one, where
    /// `check` is given the simulation's `Io` past its fault part, so its
    /// calls are not steps of the run. A run the
    /// simulation ends otherwise (a deadlock, a stuck task, a call it does
    /// not model) fails the whole as `CheckFailed`, named by its outcome.
    fn once(r: Run, gpa: Allocator, ctx: anytype, options: EveryFaultOptions, report: *EveryFaultReport, kind: Kind) EveryFaultError!void {
        // Held here, past the root task: a run the simulation ends leaves
        // that task where it stands, and none of its `defer`s run.
        var left: Left = .init(gpa);
        defer left.release(ctx);
        const sim = r.sim orelse return onceOn(gpa, ctx, r.fio, r.fio.io(), null, options, report, kind, &left);
        var verdict: EveryFaultError!void = {};
        const Root = struct {
            fn root(g: Allocator, c: @TypeOf(ctx), fio: *FaultIo, on: *Sim, o: EveryFaultOptions, into: *EveryFaultReport, k: Kind, out: *(EveryFaultError!void), l: *Left) void {
                out.* = onceOn(g, c, fio, on.io(), on, o, into, k, l);
            }
        };
        const err = switch (sim.run(Root.root, .{ gpa, ctx, r.fio, sim, options, report, kind, &verdict, &left })) {
            .finished => return verdict,
            .step_limit => return error.TooManySteps,
            else => |outcome| outcomeError(outcome),
        };
        return fail(gpa, options, r.fio, report.*, .{ .injected = if (kind.fault()) |f| f.injected else null, .err = err, .trace = "" });
    }
};

/// How a run that did not finish ended, as a report's error.
pub fn outcomeError(outcome: Sim.Outcome) anyerror {
    return switch (outcome) {
        .finished => unreachable, // unreachable: asked of a run that did not finish
        .failed => |err| err,
        .step_limit => error.TooManySteps,
        .deadlock => error.Deadlock,
        .time_limit => error.TimeLimit,
        .stuck => error.Stuck,
        .double_close => error.DoubleClose,
        .unmodeled => error.Unmodeled,
    };
}

/// What a run holds until it is over, however it ends.
const Left = struct {
    /// `setUp` succeeded, and `tearDown` was not called yet.
    torn_down: bool = true,
    /// The object's state before the run's call, and after.
    before: Io.Writer.Allocating,
    after: Io.Writer.Allocating,

    fn init(gpa: Allocator) Left {
        return .{ .before = .init(gpa), .after = .init(gpa) };
    }
    fn tearDown(l: *Left, ctx: anytype) void {
        if (l.torn_down) return;
        l.torn_down = true;
        ctx.tearDown();
    }
    fn release(l: *Left, ctx: anytype) void {
        l.tearDown(ctx);
        l.before.deinit();
        l.after.deinit();
    }
};

const Entry = IoTrace.Entry;

fn earlier(_: void, a: Entry, b: Entry) bool {
    return a.step < b.step;
}

/// A faulted run: its fault, the clean run's calls, by step, it must make up
/// to it, and the clean run itself, whose records a `Nondeterministic`
/// report shows beside the faulted run's.
const Faulted = struct { injected: Injected, clean: []const Entry, clean_run: *FaultIo };

/// The steps a sweep faults, from `first` up to `end`: all of them, or, for
/// a context with `writeState`, those the clean run's `run` made.
const Swept = struct { first: u64 = 0, end: u64 = std.math.maxInt(u64) };

/// Which run is made: the clean one, which says what the sweep faults, or
/// one with a fault.
const Kind = union(enum) {
    clean: *Swept,
    faulted: Faulted,

    fn fault(k: Kind) ?Faulted {
        return switch (k) {
            .clean => null,
            .faulted => |f| f,
        };
    }
};

/// Whether a context writes its object's state down.
fn writesState(comptime Ctx: type) bool {
    return @hasDecl(@typeInfo(Ctx).pointer.child, "writeState");
}

/// One run: set up, run, check, tear down. `check` judges the run before
/// `tearDown` releases what it left, and `tearDown` follows every run whose
/// `setUp` succeeded, the failing ones included. With `writeState`, a run its
/// fault failed is held to the state before it, then made again. `sim` is the
/// simulation it is made on, if it is, and `left` what the caller releases.
fn onceOn(gpa: Allocator, ctx: anytype, fio: *FaultIo, io: Io, sim: ?*Sim, options: EveryFaultOptions, report: *EveryFaultReport, kind: Kind, left: *Left) EveryFaultError!void {
    const stated = comptime writesState(@TypeOf(ctx));
    const judged = if (sim) |s| s.unfaultedIo() else io;
    const faulted = kind.fault();
    const silent = if (faulted) |f| f.injected.silent else false;
    if (faulted != null) fio.claimCancels();
    report.runs += 1;
    ctx.setUp(fio) catch |err| {
        if (options.diagnostics) |d| d.* = .{ .runs = report.runs, .failure = .{ .injected = null, .err = err, .trace = "" } };
        return error.CheckFailed;
    };
    left.torn_down = false;
    defer left.tearDown(ctx);
    // Every run writes the state before its call, the clean one too: what
    // `writeState` calls takes steps, the same in each.
    if (stated) {
        try stateOf(gpa, ctx, fio, judged, options, report.*, if (faulted) |f| f.injected else null, &left.before);
        switch (kind) {
            .clean => |swept| swept.first = fio.steps().peek(),
            .faulted => {},
        }
    }
    if (silent) sim.?.boundTime(options.silent_peer); // `everyFault` refuses a silent peer without a simulation
    const result = ctx.run(io);
    if (silent) sim.?.boundTime(null);
    const carried = fio.releaseCancels();
    if (stated) switch (kind) {
        .clean => |swept| swept.end = fio.steps().peek(),
        .faulted => {},
    };
    // A planned fault that could not be held for memory was not made: the
    // run proves nothing of it, and passing it would count it covered.
    if (fio.faultsNotMade() != 0) return error.OutOfMemory;
    var injected = if (faulted) |f| f.injected else null;
    if (faulted) |f| {
        if (divergence(f.clean, fio, f.injected, &report.excused)) |at| {
            return failWith(gpa, options, fio, f.clean_run, "", report.*, .{ .injected = injected, .err = error.Nondeterministic, .difference = at, .trace = "" });
        }
        const made = switch (carried) {
            .none => landed(f.clean, fio, f.injected.step),
            .waiting => false,
            .landed => true,
        };
        if (!made) injected = null;
        // The peer is heard again: what follows the call has no fault.
        if (silent) fio.setPlan(&.{}) catch |err| return outOfMemory(err);
    }
    // What the fault failed, and `writeState` lets be judged further.
    const failed = if (stated) injected != null and std.meta.isError(result) else false;
    if (stated) if (failed) {
        fio.takeRearmed();
        try stateOf(gpa, ctx, fio, judged, options, report.*, injected, &left.after);
        if (!std.mem.eql(u8, left.before.written(), left.after.written())) {
            return stateChanged(gpa, options, fio, report.*, injected.?, left.before.written(), left.after.written());
        }
    };
    ctx.check(judged, result, injected) catch |err| {
        return fail(gpa, options, fio, report.*, .{ .injected = injected, .err = err, .trace = "" });
    };
    if (!failed) return;
    ctx.run(io) catch |err| {
        return fail(gpa, options, fio, report.*, .{ .injected = injected, .err = err, .retry = true, .trace = "" });
    };
    ctx.check(judged, {}, null) catch |err| {
        return fail(gpa, options, fio, report.*, .{ .injected = injected, .err = err, .retry = true, .trace = "" });
    };
    report.retried += 1;
}

/// The object's state now, as the context writes it, into `into`.
fn stateOf(gpa: Allocator, ctx: anytype, fio: *FaultIo, judged: Io, options: EveryFaultOptions, report: EveryFaultReport, injected: ?Injected, into: *Io.Writer.Allocating) EveryFaultError!void {
    ctx.writeState(judged, &into.writer) catch |err| {
        // The writer fails for memory alone.
        if (err == error.WriteFailed) return error.OutOfMemory;
        return fail(gpa, options, fio, report, .{ .injected = injected, .err = err, .trace = "" });
    };
}

/// How many bytes of a state a report shows before the first that differs,
/// and from it on.
const state_shown = .{ .before = 32, .after = 64 };

fn stateChanged(gpa: Allocator, options: EveryFaultOptions, fio: *FaultIo, report: EveryFaultReport, injected: Injected, before: []const u8, after: []const u8) EveryFaultError {
    const at = std.mem.findDiff(u8, before, after).?; // the states are not equal
    const from = at -| state_shown.before;
    var note: Io.Writer.Allocating = .init(gpa);
    defer note.deinit();
    note.writer.print("the state before the call and after it part at byte {d}; from byte {d}:\n  before \"{f}\"\n  after  \"{f}\"\n", .{
        at,
        from,
        std.zig.fmtString(before[from..@min(at + state_shown.after, before.len)]),
        std.zig.fmtString(after[from..@min(at + state_shown.after, after.len)]),
    }) catch return error.OutOfMemory;
    return failWith(gpa, options, fio, null, note.written(), report, .{ .injected = injected, .err = error.StateChanged, .trace = "" });
}

/// Whether the faulted run's fault did something at its step: a cancel
/// under blocked protection did not, and its record is the clean run's. One
/// planned at another task's call is asked of `FaultIo.releaseCancels`.
fn landed(clean: []const Entry, faulted: *FaultIo, step: u64) bool {
    const ours = atStep(clean, step) orelse return true;
    for (faulted.trace().entriesKept() orelse return true) |e| if (e.step == step) return e.whole != ours.whole;
    return true;
}

/// The clean run's entry at `step`, from its entries sorted by step.
fn atStep(by_step: []const Entry, step: u64) ?Entry {
    const at: usize = @intCast(atStepIndex(by_step, step));
    return if (at < by_step.len and by_step[at].step == step) by_step[at] else null;
}

/// The faults to try at `record`'s step, into `faults`, in place of what it
/// held.
fn candidates(gpa: Allocator, ctx: anytype, options: EveryFaultOptions, record: IoTrace.Record, faults: *std.ArrayList(IoFault)) Allocator.Error!void {
    const call = record.event.call;
    faults.clearRetainingCapacity();
    if (call == .foreign) {
        const Ctx = @typeInfo(@TypeOf(ctx)).pointer.child;
        if (!@hasDecl(Ctx, "faultsFor")) return;
        for (ctx.faultsFor(record)) |fault| {
            if (fault.fits(.foreign)) try faults.append(gpa, fault);
        }
        return;
    }
    // A resize or remap through `FaultIo.allocator` is refused already, so
    // failing one would rerun the clean run.
    if (call == .resize or call == .remap) return;
    if (call == .alloc) {
        if (options.alloc) try faults.append(gpa, .{ .fail = error.OutOfMemory });
        return;
    }
    for (options.errors) |err| {
        if (io_call.canFail(call, err)) try faults.append(gpa, .{ .fail = err });
    }
    for (options.lost_answers) |err| {
        const fault: IoFault = .{ .fail_after = err };
        if (fault.fits(call)) try faults.append(gpa, fault);
    }
    if (options.cancel and io_call.cancelable(call)) try faults.append(gpa, .cancel);
    if (options.short and io_call.shortable(call)) switch (record.event.outcome) {
        .ok => |moved| if (moved > 0) {
            // No progress, or a peer that closed; never a false end of a file.
            const none: IoFault = .{ .short = 0 };
            if (none.fits(call)) try faults.append(gpa, none);
            if (moved > 1) try faults.append(gpa, .{ .short = @intCast(@min(moved / 2, std.math.maxInt(u32))) });
        },
        .err => {},
    };
}

/// The ways a peer falls silent at `record`'s call, into `buffer`: saying
/// nothing, and saying half of what it said. A read in a `Batch` is recorded
/// before it is made, so its bytes are not known.
fn silences(options: EveryFaultOptions, record: IoTrace.Record, buffer: *[2]IoFault) []const IoFault {
    if (options.silent_peer == null) return &.{};
    const call = record.event.call;
    switch (call) {
        .net_read, .net_receive, .netAccept => {},
        else => return &.{},
    }
    buffer[0] = .stall;
    // A datagram comes whole or not at all, as a connection does.
    if (call != .net_read or record.event.outcome == .err) return buffer[0..1];
    buffer[1] = .{ .short = @intCast(std.math.clamp(record.event.outcome.ok / 2, 1, std.math.maxInt(u32))) }; // safe: clamped
    return buffer[0..2];
}

/// Where a faulted run parted from the clean run before its fault, as the
/// index of its first record that differs, or null when it did not. The
/// fault must have fired at its step. Up to it the faulted run makes exactly
/// the clean run's calls: a call at every step the clean run made one, the
/// same call with the same arguments. A call that returned before the fault
/// fired returned as it did in the clean run. Only a call still waiting when
/// the fault fired, which the fault may end another way, is excused its
/// outcome, and counted in `excused`: one the fault led to be dropped, as the
/// call of a process killed for it, has no record at all. Records are compared
/// by step, not by position: a call returns when it returns, so a fault that
/// ends a waiting call early moves its record, and nothing else.
fn divergence(clean: []const Entry, faulted: *FaultIo, injected: Injected, excused: *u64) ?u64 {
    const step = injected.step;
    const theirs = faulted.trace().entriesKept() orelse return 0;
    const fired = faulted.fired();
    if (fired.len == 0 or fired[0].step != step) return theirs.len;
    // What returned before the fault's own record had returned when it fired,
    // unless the fault is a stall, whose record comes when the stall ends.
    const fault_at: u64 = if (injected.fault == .stall) faulted.returnedBefore() else for (theirs, 0..) |e, i| {
        if (e.step == step) break i;
    } else theirs.len;
    var made: u64 = 0;
    var waiting: u64 = 0;
    for (theirs, 0..) |e, i| {
        if (e.step >= step) continue;
        const ours = atStep(clean, e.step) orelse return i;
        if (ours.call != e.call) return i;
        if (i < fault_at) {
            if (ours.whole != e.whole) return i;
        } else waiting += 1;
        made += 1;
    }
    for (faulted.unreturned()) |e| {
        if (e.step >= step) continue;
        const ours = atStep(clean, e.step) orelse return theirs.len;
        if (ours.call != e.call) return theirs.len;
        waiting += 1;
        made += 1;
    }
    // Every call the clean run made before the step, the faulted run made too.
    const before = atStepIndex(clean, step);
    if (made != before) return theirs.len;
    excused.* += waiting;
    return null;
}

/// How many of the clean run's entries come before `step`.
fn atStepIndex(by_step: []const Entry, step: u64) u64 {
    var lo: usize = 0;
    var hi: usize = by_step.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (by_step[mid].step < step) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn fail(gpa: Allocator, options: EveryFaultOptions, fio: *FaultIo, report: EveryFaultReport, failure: EveryFaultReport.Failure) EveryFaultError {
    return failWith(gpa, options, fio, null, "", report, failure);
}

/// `fail`, with `note` after the trace. For a `Nondeterministic` run the
/// clean run's records from a little before the first difference to a
/// little past the fault's step come last: the two sides of the difference,
/// where the faulted run's alone named one.
fn failWith(gpa: Allocator, options: EveryFaultOptions, fio: *FaultIo, clean: ?*FaultIo, note: []const u8, report: EveryFaultReport, failure: EveryFaultReport.Failure) EveryFaultError {
    const err: EveryFaultError = if (failure.err == error.Nondeterministic) error.Nondeterministic else error.CheckFailed;
    const diagnostics = options.diagnostics orelse return err;
    var text: Io.Writer.Allocating = .init(gpa);
    errdefer text.deinit();
    fio.trace().format(&text.writer) catch return error.OutOfMemory;
    text.writer.writeAll(note) catch return error.OutOfMemory;
    if (clean) |run| if (failure.difference) |at| if (failure.injected) |injected| {
        const theirs = fio.trace().entriesKept() orelse &.{};
        var from: u64 = injected.step;
        for (theirs[@min(at, theirs.len)..]) |e| from = @min(from, e.step);
        from -|= 4;
        const to = injected.step +| 4;
        text.writer.print("the clean run, steps {d} to {d}, as they returned:\n", .{ from, to }) catch return error.OutOfMemory;
        for (run.trace().records()) |r| if (r.step >= from and r.step <= to) {
            text.writer.print("{d:>6} {d:>3} {f}\n", .{ r.step, r.task.raw(), r.event }) catch return error.OutOfMemory;
        };
    };
    var kept = failure;
    kept.trace = text.toOwnedSlice() catch return error.OutOfMemory;
    diagnostics.* = report;
    diagnostics.failure = kept;
    diagnostics.gpa = gpa;
    return err;
}

fn outOfMemory(err: FaultIo.InitError) EveryFaultError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // A one-entry plan built from a call's own fault always applies.
        error.FaultNotInErrorSet, error.FaultNotApplicable => unreachable, // unreachable: candidates and silences check every fault
    };
}
