//! `check`: a property run as many seeded cases, its failures shrunk.
//!
//! The body draws what it needs from its `Case`'s source, through `gen` or
//! directly, and fails by returning an error. `check` runs the committed
//! regressions first, then fresh cases, each from its own seed mixed from
//! the run's. On a failure it shrinks the case's tape, replays the minimal
//! tape once more for its notes and its error return trace, prints all of
//! it with the line that replays it, and returns `error.PropertyFailed`.
//!
//! Built for the fuzzer (`zig build test --fuzz`), `check` hands the body
//! to `std.testing.fuzz` instead, with the regressions as its corpus and a
//! source that reads the fuzzer's input; a failure the fuzzer finds prints
//! as a tape the normal run then shrinks. A test that asserts how `check`
//! ran (its cases, its seed, the error it returned) sets `.fuzz = false`:
//! under the fuzzer it would run the fuzzer's inputs instead.
//!
//! In a test, outside the fuzzer, with `std.testing.allocator` as its
//! allocator, `check` gives each case a `std.testing.allocator` and a
//! `std.testing.io` of its own, as preflight's fuzzer gives each input, and
//! a case that leaves any of that allocator's memory live at its end fails
//! the run as `error.Leaked`:
//! memory one case keeps for the next, which the test's own check at its end
//! never sees when the test frees it there. Such a case is reported as it
//! ran, not shrunk, and no case runs after it: what it kept went with its
//! allocator. With `CheckOptions.isolate` it is shrunk, each replay in a new
//! process.
//!
//! Given the test's place (`CheckOptions.src`), a failure's minimal tape is kept
//! for the next run to try first (`kept.zig`), and the cases may run in a
//! process of their own (`CheckOptions.isolate`, `isolate.zig`), where one that
//! panics or hangs is shrunk as one that returns an error is.
const builtin = @import("builtin");
const std = @import("std");
const expect = @import("expect.zig");
const Allocator = std.mem.Allocator;
const Source = @import("Source.zig");
const Tape = Source.Tape;
const aegis = @import("aegis");
const shrinker = @import("shrink.zig");
const target = @import("target.zig");
const corpus = @import("corpus.zig");
const Sim = @import("Sim.zig");
const swarm_mod = @import("swarm.zig");
const points = @import("points.zig");
const crash = @import("crash.zig");
const isolate = @import("isolate.zig");
const kept = @import("kept.zig");
const Shares = @import("Shares.zig");

/// One run of a property's body.
pub const Case = struct {
    /// Every draw of the case comes from here.
    source: *Source,
    /// An arena, emptied after each case.
    gpa: Allocator,
    /// Private: the run this case belongs to.
    runner: *Runner,

    /// Kept, and printed, only for the final, minimal failing case.
    pub fn note(c: *Case, comptime fmt: []const u8, args: anytype) void {
        if (c.runner.live) return aside("    " ++ fmt ++ "\n", args);
        const notes = &(c.runner.notes orelse return);
        notes.print(c.runner.gpa, "    " ++ fmt ++ "\n", args) catch |err| c.runner.unkept(err);
    }

    /// How far this case got toward what `label` names, for `check` to
    /// steer toward: once half of its cases have run, it climbs the case
    /// that scored highest, raising and lowering its choices one at a time
    /// while the score keeps rising. The choices are the property's inputs
    /// and its simulations' schedules, faults and latencies, so a score
    /// steers them all. Give it a gradient: how close, how many, how long.
    /// A score that only says whether a state was reached is flat, and
    /// steers nothing. A label reported more than once in a case keeps its
    /// highest score. `score` is finite, and compared as an f64: exactly for
    /// integers up to 2^53, coarser past them. Under `explore`, `SHAKEDOWN_TAPE`
    /// and the fuzzer, it does nothing.
    pub fn target(c: *Case, score: f64, label: []const u8) void {
        aegis.assert.invariant(std.math.isFinite(score), "a target's score is finite");
        const targets = &(c.runner.targets orelse return);
        targets.observe(score, label) catch |err| c.runner.unkept(err);
    }

    /// This case reached the point `label` names: a state the property was
    /// written to test, a branch of a fake, a fault taken. Each label in
    /// the options' `reach` must be reached by at least one passing case of
    /// the run, or the run fails naming the points no case reached, so a
    /// property cannot pass without testing what it was written for. A label
    /// the options do not name is not kept. It draws nothing, so a case's
    /// tape is the same with it or without it, and a task of the case's
    /// simulations may call it. The options' `shares` count the cases that
    /// reached a label. Under `SHAKEDOWN_TAPE` and the fuzzer, which
    /// run cases one at a time, it does nothing.
    pub fn reached(c: *Case, label: []const u8) void {
        c.runner.mark(label);
    }

    /// A simulation whose every decision comes from this case's source, so
    /// its schedules, faults and timings shrink with the case's inputs. It
    /// is torn down when the case ends. Unless the options name one, it
    /// shares the run's watchdog, so a case starts no thread.
    ///
    /// Under `explore`, its schedule is the bounded one the search takes
    /// apart, whatever the options say.
    pub fn sim(c: *Case, options: Sim.Options) Sim.InitError!*Sim {
        var with = options;
        with.source = c.source;
        if (c.runner.bounded) |bounded| with.schedule = .{ .bounded = bounded };
        if (with.watched_by == null) with.watched_by = &c.runner.watchdog;
        try c.runner.sims.ensureUnusedCapacity(c.runner.gpa, 1);
        const s = try Sim.init(c.gpa, with);
        c.runner.sims.appendAssumeCapacity(s);
        return s;
    }

    /// A simulation as `sim` makes one, with its knobs drawn from this
    /// case's source within `bounds` (`swarm.zig`): network latency, loss,
    /// duplication and reordering, timer lateness, node clock skew, storage
    /// fault rates, spurious wakes, yields, `async` starts, and how many
    /// tasks the test starts. Each knob is off or on and drawn, so the case
    /// shrinks toward `base` with `bounds.tasks.min` tasks. The knobs that
    /// are on go into the case's notes.
    ///
    /// Under `explore` it draws nothing and gives `base`: a search spans
    /// the schedule, and knobs drawn on its chooser would multiply it.
    pub fn swarm(c: *Case, base: Sim.Options, bounds: swarm_mod.Swarm) Sim.InitError!swarm_mod.Swarmed {
        const drawn = if (c.runner.bounded != null) swarm_mod.plain(base, bounds) else swarm_mod.draw(c.source, base, bounds);
        c.note("swarm: {f}", .{drawn.knobs});
        return .{ .sim = try c.sim(drawn.options), .tasks = drawn.knobs.tasks, .knobs = drawn.knobs, .skew = bounds.skew };
    }
};

pub const CheckOptions = struct {
    /// Fresh cases to run. `SHAKEDOWN_CASES` overrides it.
    cases: u32 = 256,
    /// The run's seed; `SHAKEDOWN_SEED` overrides it, and without either
    /// the test runner's seed is used.
    seed: ?u64 = null,
    /// Tapes (as `Tape.format` writes them) run first, every time.
    regressions: []const []const u8 = &.{},
    /// The test the property is in, given as `@src()`. A failing case's minimal
    /// tape is then kept in `.zig-cache/shakedown/failing`, and the next run tries
    /// the tapes kept there first. They are this machine's; one to keep for
    /// everyone goes into `regressions`. With `diagnostics` none is kept or
    /// tried: the caller has the report.
    src: ?std.lang.SourceLocation = null,
    /// Runs the cases in a process of their own, so that one that ends the
    /// process (a panic, a fault) or runs past `Isolation.limit` fails as
    /// `error.Crashed` or `error.Hung` and is shrunk. It needs `src`, the test's own
    /// `@src()`: the test program starts itself again and runs that test from its
    /// start to this `check`, once for each replay, so nothing slow belongs
    /// before it. What the body writes to its context stays in that process.
    /// Where a process cannot be started (WASI, a single-threaded build, the
    /// back ends whose test runner has no server mode) and under the fuzzer, the
    /// cases run in this one.
    isolate: ?isolate.Isolation = null,
    /// Replays the shrinker may make.
    max_shrink_runs: u32 = 5_000,
    /// The most choices a case may draw; a larger one is discarded.
    max_choices: u32 = 1 << 16,
    /// Points the run's passing cases must reach, each at least once: the
    /// labels `Case.reached` marks. The run fails if any is reached by none.
    reach: []const []const u8 = &.{},
    /// How often the fresh cases that pass must reach a label of `Case.reached`,
    /// so that a property is not held to be tested by cases that are nearly all
    /// alike. A share smaller than asked fails the run as `error.ShareTooSmall`.
    /// It is compared as counted, so ask for well less than the generator gives.
    /// `SHAKEDOWN_SHARES=1` prints the shares of a run that passes.
    shares: []const Shares.Share = &.{},
    /// The failures to find before the run ends. Past 1 the run goes on after a
    /// failure, passes over the cases that fail as one it has, and shrinks and
    /// reports each that fails otherwise: with another error, or the same
    /// returned from another place, which a build without error return traces
    /// does not tell apart. With `isolate` the run ends at its first.
    max_failures: u32 = 1,
    /// The fault point sets the run exercises, each `aegis.points.list(E)`: the driver decides
    /// these points in the code under test (`points.zig`), and leaves any other inert.
    points: []const []const aegis.points.Point = &.{},
    /// Whether the run fails when a point of `points` fired in no passing case, as an
    /// unreached point of `reach` fails it.
    points_must_fire: bool = true,
    /// Filled at the end of the run, if given, with one count per point of `points`, in order.
    point_counts: ?[]points.Count = null,
    /// Filled when a case fails, if given, and then nothing is printed.
    /// Free with `CheckReport.deinit`.
    diagnostics: ?*CheckReport = null,
    /// Whether a test binary built for the fuzzer hands the property to it.
    /// False for a test that asserts how `check` ran (its cases, its seed,
    /// the error it returned, its report), which the fuzzer's inputs change.
    fuzz: bool = true,
};

/// How a property failed: its minimal tape, and the report `check` prints.
pub const CheckReport = struct {
    /// What the minimal case returned; `error.Unreached` when every case
    /// passed and a point of `reach` was reached by none, `error.ShareTooSmall`
    /// when one of `shares` was. In a process of its own
    /// (`CheckOptions.isolate`), `error.Crashed` for a case that ended it,
    /// `error.Hung` for one that ran past its limit, and `error.Unisolated` when
    /// that process did not come to the property.
    err: anyerror,
    /// The minimal failing tape; empty for `error.Unreached`.
    tape: []u64,
    /// Replays the shrinker made.
    shrink_runs: u32,
    /// The printed report: origin, tape, notes, error return trace.
    text: []u8,
    /// The run's other failures, when `CheckOptions.max_failures` lets it find
    /// several; freed with this one.
    more: []CheckReport = &.{},
    /// Private: what `tape`, `text` and `more` were allocated with.
    gpa: Allocator,

    pub fn deinit(r: *CheckReport) void {
        for (r.more) |*other| other.deinit();
        r.gpa.free(r.more);
        r.gpa.free(r.tape);
        r.gpa.free(r.text);
        r.* = undefined;
    }
};

/// `PropertyFailed`: a case failed, or no passing case reached a point the
/// options' `reach` names (printed). `Unsatisfiable`: fewer than
/// `cases` valid cases came of ten times as many tries. `InvalidTape`: a
/// regression or `SHAKEDOWN_TAPE` is not a tape.
pub const CheckError = error{ PropertyFailed, OutOfMemory, Unsatisfiable, InvalidTape };

/// Runs `body` on the regressions, then on `cases` fresh cases. A case
/// whose body returns `error.Unsatisfiable`, as a failed `gen.filter`
/// does, is discarded. `SHAKEDOWN_TAPE=<tape>` replays exactly that tape
/// instead, in every property the test binary runs; select one with
/// `-Dtest-filter`. With `std.testing.allocator` as `given`, each case has
/// one of its own, its leaks failing the run (`PerCase`). With the options'
/// `src`, the tapes of failures kept on this machine run before the
/// regressions.
pub fn check(
    given: Allocator,
    ctx: anytype,
    comptime body: fn (@TypeOf(ctx), *Case) anyerror!void,
    options: CheckOptions,
) CheckError!void {
    aegis.assert.invariant(options.max_failures > 0, "a run ends at its first failure at the earliest");
    if (try fuzzed(given, ctx, body, options)) return;
    const Body = Bound(@TypeOf(ctx), body);
    const place: ?kept.Place = if (options.src) |src| .{ .src = src, .property = @typeName(Body) } else null;
    var with = options;
    var hand: ?*isolate.Hand = null;
    if (options.isolate) |isolation| {
        aegis.assert.invariant(options.src != null, "isolate needs src, the test's own @src()");
        aegis.assert.invariant(options.point_counts == null, "isolate gives no point_counts: they are counted in another process");
        if (comptime isolate.supported) switch (try isolate.role(given)) {
            .parent => return isolated(given, options, isolation, place.?),
            .child => |own| {
                hand = own orelse return;
                if (!hand.?.asks(options.src.?)) return;
                with.diagnostics = null;
                with.max_failures = 1;
            },
        };
    }
    var per_case: PerCase = undefined;
    const own = PerCase.applies(given);
    const gpa = if (own) per_case.begin() else given;
    defer if (own) per_case.end();
    var runner: Runner = try .init(gpa, with);
    defer runner.deinit();
    runner.report_gpa = given;
    if (own) runner.per_case = &per_case;
    if (options.diagnostics == null) runner.place = place;
    var bound: Body = .{ .ctx = ctx };
    runner.body = .{ .ctx = &bound, .run = Body.run };
    const h = hand orelse return cases(&runner) catch |err| return runner.ended(err);
    const shared = try h.source();
    runner.source.deinit();
    runner.source = shared;
    runner.hand = h;
    serve(&runner, h);
}

/// Every case of a run: `SHAKEDOWN_TAPE` alone, or the kept tapes, the
/// regressions, then the fresh ones.
fn cases(runner: *Runner) CheckError!void {
    const gpa = runner.gpa;
    const options = runner.options;
    if (try environment(gpa, "SHAKEDOWN_TAPE")) |text| {
        defer gpa.free(text);
        const choices = Tape.parse(gpa, text) catch |err| return invalid(err);
        defer gpa.free(choices);
        return runner.replayOnly(choices);
    }
    runner.targets = .init(gpa);
    const targets = &runner.targets.?;
    if (options.reach.len > 0) runner.reach = try .init(gpa, options.reach);
    if (options.shares.len > 0) runner.shares = try .init(gpa, options.shares);
    if (comptime builtin.is_test) if (runner.place) |place| {
        var tapes = try kept.read(gpa, std.testing.io, .cwd(), place);
        defer tapes.deinit();
        for (tapes.list.items, 0..) |choices, i| try runner.retried(choices, .{ .kept = i });
    };
    for (options.regressions, 0..) |text, i| {
        const choices = Tape.parse(gpa, text) catch |err| return invalid(err);
        defer gpa.free(choices);
        try runner.retried(choices, .{ .regression = i });
    }
    const seed = try seedOf(gpa, options);
    const wanted = (try environmentNumber(gpa, "SHAKEDOWN_CASES")) orelse options.cases;
    var run: Run = .{ .seed = seed, .cases = wanted };
    var climbed = false;
    while (run.valid + run.failing < wanted) {
        if (run.tries >= run.most()) {
            if (runner.failures.items.len > 0) break;
            return error.Unsatisfiable;
        }
        // Half of the cases drawn, the targets reported so far are climbed;
        // the climbs' replays count as cases, and fresh ones fill the rest.
        if (!climbed and run.valid >= wanted / 2 and targets.any()) {
            climbed = true;
            try climbTargets(runner, &run);
            continue;
        }
        const index = run.tries;
        run.tries += 1;
        // Collections grow over the first half of the cases, so the first
        // failure found is a small one when a small one exists.
        runner.source.setGrowth(@intCast(@min(1000, 2000 * (index + 1) / @max(wanted, 1))));
        const origin: Origin = .{ .case = .{ .seed = seed, .index = index, .passed = run.valid } };
        runner.origin = origin;
        switch (try runner.once(.{ .prng = caseSeed(seed, index) })) {
            .pass => {
                run.valid += 1;
                try targets.record(runner.source.tape());
            },
            .discard => {},
            .fail => |err| {
                run.failing += 1;
                try runner.fails(err, origin);
            },
        }
    }
    if (runner.failures.items.len > 0) return error.PropertyFailed;
    try runner.unreached(.{ .check = seed });
    try runner.unshared(seed);
    return runner.unfired(.{ .check = seed });
}

/// A child's side of a request: runs what the parent asks for and answers it.
/// What `check` returns then is the test's to go on with, and the parent's to
/// take no notice of.
fn serve(runner: *Runner, h: *isolate.Hand) void {
    const request = h.request();
    if (request == .run) {
        cases(runner) catch |err| {
            if (!h.answered()) h.answer(.ended, err);
            return;
        };
        return h.answer(.passed, null);
    }
    if (request == .report) {
        runner.live = true;
        runner.notes = .empty;
    }
    runner.origin = .replay;
    const outcome = runner.once(.{ .replay = h.choices() }) catch |err| return h.answer(.ended, err);
    switch (outcome) {
        .pass => h.answer(.passed, null),
        .discard => h.answer(.discarded, null),
        .fail => |err| {
            if (request == .report) runner.traceAside();
            h.answer(.failed, err);
        },
    }
}

/// The run with its cases in another process: this one asks for them, and
/// shrinks what fails.
fn isolated(given: Allocator, options: CheckOptions, isolation: isolate.Isolation, place: kept.Place) CheckError!void {
    if (comptime !isolate.supported) unreachable;
    var child: isolate.Parent = undefined;
    child.init(given, place.src, isolation, options.max_choices) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return unisolated(given, options, "what it shares with this one was not made", err, ""),
    };
    defer child.deinit();
    const first = try child.ask(.run, &.{});
    switch (first) {
        .passed, .discarded => {
            // The one thing a passing run says is said by the test's own process.
            const said = if (options.shares.len > 0) try child.said(given) else return;
            defer given.free(said);
            if (try environment(given, "SHAKEDOWN_SHARES")) |set| {
                given.free(set);
                say(said);
            }
            return;
        },
        .ended => |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsatisfiable => return error.Unsatisfiable,
            error.InvalidTape => return error.InvalidTape,
            else => {
                const said = try child.said(given);
                defer given.free(said);
                return conclude(given, given, options.diagnostics, .{ .err = err, .text = said });
            },
        },
        .lost => {
            const said = try child.said(given);
            defer given.free(said);
            return unisolated(given, options, child.why, child.cause, said);
        },
        .failed, .died, .hung => {},
    }
    const origin = try given.dupe(u8, child.origin());
    defer given.free(origin);
    var again: Again = .{ .child = &child, .first = first, .until = isolate.awake(std.testing.io).saturatingAdd(child.waits.shrink_for) };
    const result = try shrinker.shrink(given, try child.tape(), .{ .ctx = &again, .run = Again.run }, options.max_shrink_runs);
    defer given.free(result.choices);
    const last = try child.ask(.report, result.choices);
    const said = try child.said(given);
    defer given.free(said);
    var text: std.Io.Writer.Allocating = .init(given);
    defer text.deinit();
    printIsolated(&text.writer, .{ .origin = origin, .first = first, .last = last, .limit = isolation.limit, .choices = result.choices, .runs = again.runs, .said = said, .is_kept = options.diagnostics == null }) catch return error.OutOfMemory;
    if (options.diagnostics == null) try kept.add(given, std.testing.io, .cwd(), place, result.choices);
    const err = switch (first) {
        .failed => |err| err,
        .hung => error.Hung,
        else => error.Crashed,
    };
    return conclude(given, given, options.diagnostics, .{ .err = err, .choices = result.choices, .shrink_runs = again.runs, .text = text.written() });
}

/// A run in another process that did not come to the property fails: a check
/// that did not check is no pass.
fn unisolated(given: Allocator, options: CheckOptions, why: []const u8, cause: ?anyerror, said: []const u8) CheckError {
    var text: std.Io.Writer.Allocating = .init(given);
    defer text.deinit();
    const w = &text.writer;
    w.print("shakedown: the property's own process did not run it: {s}", .{why}) catch return error.OutOfMemory;
    if (cause) |err| w.print(" (error.{t})", .{err}) catch return error.OutOfMemory;
    w.writeAll(": error.Unisolated\n") catch return error.OutOfMemory;
    if (said.len > 0) w.print("  that process wrote:\n{s}\n", .{said}) catch return error.OutOfMemory;
    return conclude(given, given, options.diagnostics, .{ .err = error.Unisolated, .text = text.written() });
}

/// The shrinker's replay in another process: fails the same way when the
/// child's case ends as the first did. Once the time to shrink is over, no
/// candidate is tried.
const Again = struct {
    child: *isolate.Parent,
    first: isolate.Answer,
    until: isolate.Reading,
    runs: u32 = 0,

    fn run(ctx: *anyopaque, choices: []const u64) Allocator.Error!shrinker.Verdict {
        const self: *Again = @ptrCast(@alignCast(ctx)); // `shrink` hands back the context `isolated` gave it
        if (isolate.awake(self.child.io).compare(self.until) != .lt) return .other;
        self.runs += 1;
        const answer = try self.child.ask(.replay, choices);
        return if (answer.same(self.first)) .{ .fails = try self.child.tape() } else .other;
    }
};

/// What the report of a failure in another process says.
const IsolatedFailure = struct {
    origin: []const u8,
    first: isolate.Answer,
    /// What the minimal case came to when it ran for the report.
    last: isolate.Answer,
    limit: std.Io.Duration,
    choices: []const u64,
    runs: u32,
    said: []const u8,
    is_kept: bool,
};

fn printIsolated(w: *std.Io.Writer, f: IsolatedFailure) std.Io.Writer.Error!void {
    try w.writeAll(f.origin);
    if (f.runs > 0) try w.print(", shrunk in {d} runs", .{f.runs});
    switch (f.first) {
        .failed => |err| try w.print(": error.{t}\n", .{err}),
        .hung => try w.print(": error.Hung\n  the case ran past its limit of {f}, and its process was ended\n", .{f.limit}),
        .died => |died| {
            try w.writeAll(": error.Crashed\n  the case ended its process");
            if (died.term) |term| try w.print(", which {f}", .{term});
            try w.writeByte('\n');
        },
        .passed, .discarded, .ended, .lost => {},
    }
    try printTape(w, f.choices, f.is_kept);
    if (!f.last.same(f.first)) try w.writeAll("  the replay did not fail the same way again: the property depends on something outside its source\n");
    if (f.said.len > 0) try w.print("  its process wrote:\n{s}\n", .{f.said});
}

/// Where a `check` stands: the cases that passed, the runs tried.
const Run = struct {
    seed: u64,
    cases: u64,
    valid: u64 = 0,
    /// The cases that failed, in a run that goes on past a failure.
    failing: u64 = 0,
    tries: u64 = 0,

    /// The most runs a check may try: ten for every case it needs.
    fn most(r: *const Run) u64 {
        return r.cases * 10;
    }

    /// The replays a climb may still make.
    fn left(r: *const Run) u32 {
        return std.math.lossyCast(u32, @min(r.cases -| (r.valid + r.failing), r.most() -| r.tries));
    }
};

/// Climbs each label's best case in turn, round after round while one
/// rises, until the budget is spent. A climb's replay that fails the
/// property is shrunk and reported as any failure.
fn climbTargets(runner: *Runner, run: *Run) CheckError!void {
    const targets = &runner.targets.?;
    while (true) {
        var rose = false;
        for (0..targets.labels.items.len) |label| {
            const best = &(targets.best.items[label] orelse continue);
            var budget = run.left();
            if (budget == 0) return;
            var climbing: Climbing = .{ .runner = runner, .run = run, .label = label };
            switch (try target.climb(runner.gpa, best, .{ .ctx = &climbing, .run = Climbing.replay }, &budget)) {
                .failed => {
                    run.failing += 1;
                    return runner.fails(climbing.failure.?, climbing.origin());
                },
                .improved => rose = true,
                .flat => {},
                .spent => return,
            }
        }
        if (!rose) return;
    }
}

/// A climb's replay: the candidate tape, its draws past the end fresh from
/// the run's seed, counted as a case.
const Climbing = struct {
    runner: *Runner,
    run: *Run,
    label: usize,
    runs: u64 = 0,
    failure: ?anyerror = null,

    fn origin(c: *const Climbing) Origin {
        return .{ .targeted = .{ .label = c.runner.targets.?.labels.items[c.label], .run = c.runs, .passed = c.run.valid } };
    }

    fn replay(ctx: *anyopaque, choices: []const u64) Allocator.Error!target.Ran {
        const self: *Climbing = @ptrCast(@alignCast(ctx)); // `climbTargets` pairs this function with its own Climbing
        const r = self.runner;
        const index = self.run.tries;
        self.run.tries += 1;
        self.runs += 1;
        r.origin = self.origin();
        switch (try r.once(.{ .extend = .{ .choices = choices, .seed = caseSeed(self.run.seed, index) } })) {
            .fail => |err| {
                self.failure = err;
                return .failed;
            },
            .discard => return .{ .ran = .{ .score = null, .tape = r.source.tape() } },
            .pass => {
                self.run.valid += 1;
                const targets = &r.targets.?;
                try targets.record(r.source.tape());
                return .{ .ran = .{ .score = targets.reported(self.label), .tape = r.source.tape() } };
            },
        }
    }
};

pub fn invalid(err: Tape.ParseError) CheckError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidTape => error.InvalidTape,
    };
}

/// The seed of case `index`: SplitMix64 of the two. A case replays exactly
/// from its tape, which the report prints.
pub fn caseSeed(seed: u64, index: u64) u64 {
    var x = seed +% index *% 0x9e37_79b9_7f4a_7c15;
    x = (x ^ (x >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    x = (x ^ (x >> 27)) *% 0x94d0_49bb_1331_11eb;
    return x ^ (x >> 31);
}

fn seedOf(gpa: Allocator, options: CheckOptions) CheckError!u64 {
    if (try environmentNumber(gpa, "SHAKEDOWN_SEED")) |seed| return seed;
    return options.seed orelse std.testing.random_seed;
}

/// A variable of the test binary's environment; null outside tests.
pub fn environment(gpa: Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
    if (!builtin.is_test) return null;
    return std.testing.environ.getAlloc(gpa, name) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn environmentNumber(gpa: Allocator, name: []const u8) CheckError!?u64 {
    const text = (try environment(gpa, name)) orelse return null;
    defer gpa.free(text);
    return std.fmt.parseUnsigned(u64, std.mem.trim(u8, text, " \t\r\n"), 0) catch error.InvalidTape;
}

/// The body with its context, behind one function pointer.
pub fn Bound(comptime Ctx: type, comptime body: fn (Ctx, *Case) anyerror!void) type {
    return struct {
        ctx: Ctx,

        const Self = @This();

        pub fn run(erased: *anyopaque, c: *Case) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(erased)); // `Runner.body` pairs this function with a pointer to its own struct
            return body(self.ctx, c);
        }
    };
}

pub const Outcome = union(enum) { pass, discard, fail: anyerror };

/// Where a failure came from, for the report.
pub const Origin = union(enum) {
    /// A tape kept from an earlier run, the newest 0.
    kept: usize,
    regression: usize,
    case: struct { seed: u64, index: u64, passed: u64 },
    replay,
    /// The run of `explore` that failed, counted from 1.
    explored: u64,
    /// A replay of the climb toward `label`'s highest score, counted from 1.
    targeted: struct { label: []const u8, run: u64, passed: u64 },

    pub fn format(origin: Origin, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (origin) {
            .kept => |i| try w.print("shakedown: property failed on tape {d} kept from an earlier run", .{i}),
            .regression => |i| try w.print("shakedown: property failed on regression {d}", .{i}),
            .case => |c| try w.print("shakedown: property failed after {d} passing cases (seed 0x{x}, case {d})", .{ c.passed, c.seed, c.index }),
            .replay => try w.writeAll("shakedown: property failed on SHAKEDOWN_TAPE"),
            .explored => |run| try w.print("shakedown: property failed on run {d} of the search", .{run}),
            .targeted => |t| try w.print("shakedown: property failed after {d} passing cases, on run {d} of the climb toward the highest \"{s}\"", .{ t.passed, t.run, t.label }),
        }
    }
};

/// How a run that reached every case's end ran, for the report of the
/// points it never reached.
pub const Ran = union(enum) {
    /// `check`'s cases, from this seed.
    check: u64,
    /// `explore`'s runs, and whether its search was complete.
    explore: struct { complete: bool },
};

/// The points the options name to reach (`CheckOptions.reach`), borrowed:
/// which the current case reached, and which any passing case has.
pub const Reach = struct {
    gpa: Allocator,
    labels: []const []const u8,
    /// Per label: reached by the current case.
    case: []bool,
    /// Per label: reached by a passing case.
    ever: []bool,
    /// The passing cases so far.
    cases: u64 = 0,

    pub fn init(gpa: Allocator, labels: []const []const u8) Allocator.Error!Reach {
        const case = try gpa.alloc(bool, labels.len);
        errdefer gpa.free(case);
        const ever = try gpa.alloc(bool, labels.len);
        @memset(case, false);
        @memset(ever, false);
        return .{ .gpa = gpa, .labels = labels, .case = case, .ever = ever };
    }

    pub fn deinit(r: *Reach) void {
        r.gpa.free(r.case);
        r.gpa.free(r.ever);
        r.* = undefined;
    }

    fn startCase(r: *Reach) void {
        @memset(r.case, false);
    }

    fn mark(r: *Reach, label: []const u8) void {
        for (r.labels, r.case) |have, *reached| if (std.mem.eql(u8, have, label)) {
            reached.* = true;
        };
    }

    /// The current case passed: what it reached counts.
    fn passed(r: *Reach) void {
        for (r.case, r.ever) |now, *ever| ever.* = ever.* or now;
        r.cases += 1;
    }

    fn all(r: *const Reach) bool {
        return std.mem.allEqual(bool, r.ever, true);
    }

    fn print(r: *const Reach, w: *std.Io.Writer, ran: Ran) std.Io.Writer.Error!void {
        var missed: usize = 0;
        for (r.ever) |ever| missed += @intFromBool(!ever);
        try w.print("shakedown: {d} of {d} points to reach were reached by no passing case", .{ missed, r.labels.len });
        switch (ran) {
            .check => |seed| try w.print(", in {d} passing cases (seed 0x{x})", .{ r.cases, seed }),
            .explore => |e| try w.print(", in {d} passing runs of {s} search", .{ r.cases, if (e.complete) "a complete" else "an incomplete" }),
        }
        try w.writeAll(": error.Unreached\n  never reached:\n");
        for (r.labels, r.ever) |label, ever| if (!ever) try w.print("    {s}\n", .{label});
    }
};

/// The state of one `check` or `explore`: the recording source and the
/// arena every case reuses, and the notes of the final run.
pub const Runner = struct {
    gpa: Allocator,
    /// What a report is the caller's to free with: the allocator given,
    /// where `gpa` may be the test's allocator set aside (`PerCase`).
    report_gpa: Allocator,
    options: CheckOptions,
    source: Source,
    arena: std.heap.ArenaAllocator,
    body: struct { ctx: *anyopaque, run: *const fn (*anyopaque, *Case) anyerror!void } = undefined,
    sims: std.ArrayList(*Sim) = .empty,
    /// The one watchdog every case's simulations share.
    watchdog: Sim.Watchdog = .init(),
    notes: ?std.ArrayList(u8) = null,
    /// Under `explore`: the schedule every case's simulations take.
    bounded: ?Sim.Schedule.Bounded = null,
    /// Under `check`'s own cases: the scores they reported (`Case.target`).
    targets: ?target.Targets = null,
    /// Under `check` and `explore`, when the options name points to reach:
    /// which the current case reached, and which a passing case has.
    reach: ?Reach = null,
    /// Under `check`, when the options ask for shares.
    shares: ?Shares = null,
    /// The failures found, when the options let a run find several, and the
    /// reports of those after the first.
    failures: std.ArrayList(Failure) = .empty,
    more: std.ArrayList(CheckReport) = .empty,
    /// Where the last failing case's error was first returned; 0 where no trace says.
    returned_from: usize = 0,
    /// The fault point driver and its counts, when the options name points (not under
    /// `explore`, whose options name none).
    points: ?points.Points = null,
    /// A note or a score the current case could not keep, out of memory:
    /// the case ends as `error.OutOfMemory`, as the run's own allocations do.
    out_of_memory: bool = false,
    /// Whether the test runner handed `check`'s fuzz function an input of its
    /// own: it does not fuzz.
    probed: bool = false,
    /// Each case's own `std.testing.allocator` and `Io`, when `check` gives
    /// them.
    per_case: ?*PerCase = null,
    /// The case that left memory of its allocator live at its end: the run
    /// stops there, and no case runs after it.
    leaked: ?Leaked = null,
    /// The property's place, when its failures are kept.
    place: ?kept.Place = null,
    /// Where the case to run comes from: what `failed` is told should it fail.
    origin: Origin = .replay,
    /// The parent's requests, when this process runs the cases of another.
    hand: ?*isolate.Hand = null,
    /// Whether notes go to standard error as they are made: a child's, whose
    /// case may end the process.
    live: bool = false,
    /// Whether the cases are the shrinker's replays of a failure.
    shrinking: bool = false,
    /// The final run's error return trace, taken before the error is
    /// handled and its frames are let go.
    trace: [32]usize = undefined,
    trace_len: usize = 0,

    pub fn init(gpa: Allocator, options: CheckOptions) error{OutOfMemory}!Runner {
        var source: Source = try .initRecording(gpa, .{ .prng = 0 }, .{ .max_choices = options.max_choices });
        errdefer source.deinit();
        const driver: ?points.Points = if (options.points.len == 0) null else try .init(gpa, options.points);
        return .{
            .gpa = gpa,
            .report_gpa = gpa,
            .options = options,
            .source = source,
            .arena = .init(gpa),
            .points = driver,
        };
    }

    fn keepTrace(r: *Runner) void {
        const t = @errorReturnTrace() orelse return;
        const n = @min(t.index, t.instruction_addresses.len, r.trace.len);
        @memcpy(r.trace[0..n], t.instruction_addresses[0..n]);
        r.trace_len = n;
    }

    pub fn deinit(r: *Runner) void {
        r.source.deinit();
        r.arena.deinit();
        r.sims.deinit(r.gpa);
        r.watchdog.deinit();
        if (r.notes) |*n| n.deinit(r.gpa);
        if (r.targets) |*t| t.deinit();
        if (r.reach) |*reach| reach.deinit();
        if (r.shares) |*shares| shares.deinit();
        r.failures.deinit(r.gpa);
        for (r.more.items) |*report_| r.drop(report_);
        r.more.deinit(r.gpa);
        if (r.points) |*p| p.deinit();
        if (r.leaked) |l| r.gpa.free(l.choices);
        r.* = undefined;
    }

    /// Frees a report the caller is not to have. While the run lasts
    /// `report_gpa` may be another allocator than the one it was made with
    /// (`PerCase`).
    fn drop(r: *Runner, report_: *CheckReport) void {
        report_.gpa = r.gpa;
        report_.deinit();
    }

    /// A note or a score `Case` could not keep: the case goes on, and
    /// `once` fails as `error.OutOfMemory` when it ends.
    fn unkept(r: *Runner, err: Allocator.Error) void {
        switch (err) {
            error.OutOfMemory => r.out_of_memory = true,
        }
    }

    /// One case from `backend`. Its tape stays in `r.source` until the next.
    pub fn once(r: *Runner, backend: Source.Backend) error{OutOfMemory}!Outcome {
        // A case left memory live: it went with the case's allocator, and the
        // body may still hold it, so nothing runs the body again.
        if (r.leaked != null) return .discard;
        r.out_of_memory = false;
        if (r.hand) |h| h.begin(&r.source, r.origin);
        defer if (r.hand) |h| h.end();
        r.source.restart(backend);
        _ = r.arena.reset(.retain_capacity);
        if (r.targets) |*t| t.startCase();
        if (r.reach) |*reach| reach.startCase();
        if (r.shares) |*shares| shares.startCase();
        var c: Case = .{ .source = &r.source, .gpa = r.arena.allocator(), .runner = r };
        if (@errorReturnTrace()) |t| t.index = 0;
        if (r.points) |*p| p.start(&r.source, &r.sims);
        if (r.per_case) |p| p.open();
        // A case that ends the process (a panic) prints this tape on its way out.
        // A child's parent reads the tape itself.
        const outer = if (r.hand == null) crash.enter(&r.source) else null;
        const result = r.body.run(r.body.ctx, &c);
        if (r.hand == null) crash.leave(outer);
        const passed = if (result) |_| !r.source.overrun() else |_| false;
        if (r.points) |*p| {
            p.end(passed);
            if (passed) if (r.reach != null or r.shares != null) {
                var fired: std.ArrayList([]const u8) = .empty;
                defer fired.deinit(r.gpa);
                // Out of memory, the case still ends: its simulations, and its
                // own allocator, are let go before `once` fails.
                p.firedLabels(&fired, r.gpa) catch |err| r.unkept(err);
                for (fired.items) |label| r.mark(label);
            };
        }
        if (r.options.max_failures > 1) {
            r.returned_from = 0;
            if (result) |_| {} else |_| if (@errorReturnTrace()) |t| if (t.index > 0 and t.instruction_addresses.len > 0) {
                r.returned_from = t.instruction_addresses[0];
            };
        }
        if (r.notes != null) if (result) |_| {} else |_| r.keepTrace();
        for (r.sims.items) |s| s.deinit();
        r.sims.clearRetainingCapacity();
        if (r.per_case) |p| {
            // The leaks are logged, each with where it was made, unless the
            // report is the caller's to read.
            const leaks = p.close(r.options.diagnostics == null);
            if (leaks != 0) {
                const choices = try r.gpa.dupe(u64, r.source.tape().choices);
                r.leaked = .{ .count = leaks, .returned = if (result) |_| null else |err| err, .choices = choices, .shrinking = r.shrinking };
                return .{ .fail = error.Leaked };
            }
        }
        if (r.out_of_memory) return error.OutOfMemory;
        if (r.source.overrun()) return .discard;
        result catch |err| return switch (err) {
            error.Unsatisfiable => .discard,
            else => .{ .fail = err },
        };
        if (r.reach) |*reach| reach.passed();
        // Kept tapes, climbs and the shrinker's replays are no sample of what is drawn.
        if (r.shares) |*shares| if (r.origin == .case and !r.shrinking) shares.passed();
        return .pass;
    }

    /// The current case reached `label`.
    fn mark(r: *Runner, label: []const u8) void {
        if (r.reach) |*reach| reach.mark(label);
        if (r.shares) |*shares| shares.mark(label);
    }

    /// A case failed: shrinks and reports it unless it is a failure the run has.
    /// Returns when the run is to go on.
    fn fails(r: *Runner, err: anyerror, origin: Origin) CheckError!void {
        if (r.options.max_failures == 1) return r.failed(err, origin);
        const failure: Failure = .{ .err = err, .at = r.returned_from };
        for (r.failures.items) |known| if (std.meta.eql(known, failure)) return;
        const first = r.failures.items.len == 0;
        // The first report is the caller's, and the others are its `more`.
        const out = r.options.diagnostics;
        defer r.options.diagnostics = out;
        var other: CheckReport = undefined;
        if (out != null and !first) {
            try r.more.ensureUnusedCapacity(r.gpa, 1);
            r.options.diagnostics = &other;
        }
        try r.failures.ensureUnusedCapacity(r.gpa, 1);
        const how = r.failed(err, origin);
        if (how != error.PropertyFailed) return how;
        r.failures.appendAssumeCapacity(failure);
        if (out != null and !first) r.more.appendAssumeCapacity(other);
        if (r.leaked != null or r.failures.items.len == r.options.max_failures) return how;
        if (r.notes) |*notes| notes.deinit(r.gpa);
        r.notes = null;
        r.trace_len = 0;
    }

    /// How a run that ends with `err` leaves `diagnostics`: with every failure
    /// it found, or, where it ends otherwise, with nothing to free.
    fn ended(r: *Runner, err: CheckError) CheckError {
        const out = r.options.diagnostics orelse return err;
        if (r.failures.items.len == 0) return err;
        if (err != error.PropertyFailed) {
            r.drop(out);
            return err;
        }
        out.more = r.more.toOwnedSlice(r.gpa) catch |no_memory| {
            r.drop(out);
            return no_memory;
        };
        return err;
    }

    /// Every case passed: fails the run when a share is smaller than asked, and
    /// prints the shares when the environment asks.
    fn unshared(r: *Runner, seed: u64) CheckError!void {
        const shares = &(r.shares orelse return);
        const missed = shares.missed();
        const asked = try environment(r.gpa, "SHAKEDOWN_SHARES");
        defer if (asked) |set| r.gpa.free(set);
        if (missed == 0 and asked == null) return;
        var text: std.Io.Writer.Allocating = .init(r.gpa);
        defer text.deinit();
        const w = &text.writer;
        if (missed > 0) w.print("shakedown: {d} of {d} shares are smaller than asked (seed 0x{x}): error.ShareTooSmall\n", .{ missed, shares.wanted.len, seed }) catch return error.OutOfMemory;
        shares.print(w) catch return error.OutOfMemory;
        if (missed > 0) return r.runFailed(&text, error.ShareTooSmall);
        say(text.written());
    }

    /// A tape of an earlier failure, run before the fresh cases.
    fn retried(r: *Runner, choices: []const u64, origin: Origin) CheckError!void {
        r.origin = origin;
        switch (try r.once(.{ .replay = choices })) {
            .fail => |err| return r.fails(err, origin),
            .pass => try r.targets.?.record(r.source.tape()),
            .discard => {},
        }
    }

    /// The final run's error return trace, on standard error.
    fn traceAside(r: *Runner) void {
        if (r.trace_len == 0) return;
        const t: std.lang.StackTrace = .{ .instruction_addresses = r.trace[0..r.trace_len], .index = r.trace_len };
        var buffer: [256]u8 = undefined;
        const stderr = std.debug.lockStderr(&buffer).terminal();
        defer std.debug.unlockStderr();
        // glint-ignore: Z026 -- the report goes without a trace that is not written
        std.debug.writeErrorReturnTrace(&t, stderr) catch {};
    }

    /// Every case passed: the counts go to `point_counts`, and the run fails,
    /// reported as a case's failure is, when a fault point it names fired in no
    /// passing case (unless `points_must_fire` is false).
    pub fn unfired(r: *Runner, ran: Ran) CheckError!void {
        const p = &(r.points orelse return);
        if (r.options.point_counts) |out| @memcpy(out[0..p.counts.len], p.counts);
        if (!r.options.points_must_fire or p.allFired()) return;
        var text: std.Io.Writer.Allocating = .init(r.gpa);
        defer text.deinit();
        var missed: usize = 0;
        for (p.counts) |count| missed += @intFromBool(count.fired_passing == 0);
        text.writer.print("shakedown: {d} of {d} fault points fired in no passing case", .{ missed, p.counts.len }) catch return error.OutOfMemory;
        switch (ran) {
            .check => |seed| text.writer.print(" (seed 0x{x})", .{seed}) catch return error.OutOfMemory,
            .explore => {},
        }
        text.writer.writeAll(": error.Unfired\n") catch return error.OutOfMemory;
        p.print(&text.writer) catch return error.OutOfMemory;
        return r.runFailed(&text, error.Unfired);
    }

    /// Every case passed: the run fails, reported as a case's failure is,
    /// when a point the options name to reach was reached by none.
    pub fn unreached(r: *Runner, ran: Ran) CheckError!void {
        const reach = &(r.reach orelse return);
        if (reach.all()) return;
        var text: std.Io.Writer.Allocating = .init(r.gpa);
        defer text.deinit();
        reach.print(&text.writer, ran) catch return error.OutOfMemory;
        return r.runFailed(&text, error.Unreached);
    }

    /// A run whose every case passed fails with `err`, its report `text`: printed, or kept in
    /// the options' diagnostics with an empty tape.
    fn runFailed(r: *Runner, text: *std.Io.Writer.Allocating, err: anyerror) CheckError!void {
        if (r.hand) |h| {
            // The parent reads the report off this process's standard error.
            say(text.written());
            h.answer(.ended, err);
            return error.PropertyFailed;
        }
        return conclude(r.gpa, r.report_gpa, r.options.diagnostics, .{ .err = err, .text = text.written() });
    }

    pub fn replayOnly(r: *Runner, choices: []const u64) CheckError!void {
        switch (try r.once(.{ .replay = choices })) {
            .pass => return,
            .discard => return error.Unsatisfiable,
            // A tape the fuzzer found is long: it is shrunk as any failure.
            .fail => |err| return r.failed(err, .replay),
        }
    }

    /// Shrinks the failing case in `r.source`, then reports it.
    pub fn failed(r: *Runner, err: anyerror, origin: Origin) CheckError {
        if (r.hand) |h| {
            // The parent has the tape, and shrinks it.
            h.answer(.failed, err);
            return error.PropertyFailed;
        }
        if (r.leaked) |leak| return r.leakReport(leak, origin);
        const first = r.source.tape();
        const choices = r.gpa.dupe(u64, first.choices) catch return error.OutOfMemory;
        defer r.gpa.free(choices);
        const spans = r.gpa.dupe(Tape.Span, first.spans) catch return error.OutOfMemory;
        defer r.gpa.free(spans);
        const bounds = r.gpa.dupe(u64, first.bounds) catch return error.OutOfMemory;
        defer r.gpa.free(bounds);
        var same: Same = .{ .runner = r, .err = err, .at = if (r.options.max_failures > 1) r.returned_from else null };
        r.shrinking = true;
        const result = shrinker.shrink(r.gpa, .{ .choices = choices, .bounds = bounds, .spans = spans }, .{ .ctx = &same, .run = Same.run }, r.options.max_shrink_runs) catch return error.OutOfMemory;
        r.shrinking = false;
        defer r.gpa.free(result.choices);
        if (r.leaked) |leak| return r.leakReport(leak, origin);
        return r.report(err, origin, result.choices, result.runs);
    }

    /// Replays the minimal tape once more, keeping its notes and its error
    /// return trace, and reports the failure: into `diagnostics` when the
    /// options name one, to stderr otherwise.
    fn report(r: *Runner, err: anyerror, origin: Origin, choices: []const u64, shrink_runs: u32) CheckError {
        r.notes = .empty;
        r.trace_len = 0;
        const outcome = r.once(.{ .replay = choices }) catch return error.OutOfMemory;
        if (r.leaked) |leak| return r.leakReport(leak, origin);
        var text: std.Io.Writer.Allocating = .init(r.gpa);
        defer text.deinit();
        print(&text.writer, err, origin, choices, shrink_runs, outcome, r.notes.?.items, r.place != null) catch return error.OutOfMemory;
        if (r.targets) |*t| printTargets(&text.writer, t) catch return error.OutOfMemory;
        if (r.trace_len > 0) {
            const t: std.lang.StackTrace = .{ .instruction_addresses = r.trace[0..r.trace_len], .index = r.trace_len };
            std.debug.writeErrorReturnTrace(&t, .{ .writer = &text.writer, .mode = .no_color }) catch return error.OutOfMemory;
        }
        r.keep(choices) catch return error.OutOfMemory;
        return conclude(r.gpa, r.report_gpa, r.options.diagnostics, .{ .err = err, .choices = choices, .shrink_runs = shrink_runs, .text = text.written() });
    }

    /// Keeps a failing tape for the next run to try first, where the property has a place.
    fn keep(r: *Runner, choices: []const u64) error{OutOfMemory}!void {
        if (comptime !builtin.is_test) return;
        try kept.add(r.gpa, std.testing.io, .cwd(), r.place orelse return, choices);
    }

    /// A case left memory of its allocator live at its end: reported as it
    /// ran, not shrunk, into `diagnostics` when the options name one, to
    /// the log otherwise.
    fn leakReport(r: *Runner, leak: Leaked, origin: Origin) CheckError {
        var text: std.Io.Writer.Allocating = .init(r.gpa);
        defer text.deinit();
        printLeak(&text.writer, leak, origin, r.options.diagnostics == null) catch return error.OutOfMemory;
        r.keep(leak.choices) catch return error.OutOfMemory;
        return conclude(r.gpa, r.report_gpa, r.options.diagnostics, .{ .err = error.Leaked, .choices = leak.choices, .text = text.written() });
    }
};

/// What makes two failures of a run one.
const Failure = struct { err: anyerror, at: usize };

/// How a run failed, before the caller has it.
const Conclusion = struct {
    err: anyerror,
    choices: []const u64 = &.{},
    shrink_runs: u32 = 0,
    text: []const u8,
};

/// Ends a run that failed: its report printed, or kept in `diagnostics`, for
/// the caller to free with `report_gpa`.
fn conclude(gpa: Allocator, report_gpa: Allocator, diagnostics: ?*CheckReport, c: Conclusion) CheckError {
    const out = diagnostics orelse {
        say(c.text);
        return error.PropertyFailed;
    };
    const tape = gpa.dupe(u64, c.choices) catch return error.OutOfMemory;
    const text = gpa.dupe(u8, c.text) catch {
        gpa.free(tape);
        return error.OutOfMemory;
    };
    out.* = .{ .err = c.err, .tape = tape, .shrink_runs = c.shrink_runs, .text = text, .gpa = report_gpa };
    return error.PropertyFailed;
}

/// A case that left memory of its own `std.testing.allocator` live at its
/// end (`PerCase`).
pub const Leaked = struct {
    /// The allocations left.
    count: usize,
    /// What the case returned, if it failed.
    returned: ?anyerror,
    /// Its tape, which replays it.
    choices: []u64,
    /// Whether it was the shrinker's replay of another failure.
    shrinking: bool,
};

/// In a test, outside the fuzzer: each case's own `std.testing.allocator`
/// and `std.testing.io`, as preflight's fuzzing runner gives each input its
/// own, so a case that leaves memory for the next fails as a leak here too,
/// where the test's check at its end sees only what the test left. The Io
/// is the case's as well because it allocates from `std.testing.allocator`
/// and outlives what it runs: a task of an `Io.Group` wakes its awaiter and
/// only then frees itself on its worker, so the test's own Io could still
/// hold a case's task when the case's leaks are counted. A case's Io is
/// ended, its threads joined, first. The test's allocator is set aside while
/// the cases run, and `check`'s own bookkeeping allocates from it; between
/// cases `std.testing.allocator` is one that is never checked, with an Io
/// over it. The test's Io ends when `check` begins, so a task the test
/// started on it must have ended by then, as under the fuzzer, and the test
/// has a fresh one when `check` returns. Each allocator of the run has a
/// canary of its own, so memory one of them made and another frees panics.
/// It applies when `check` is given `std.testing.allocator` itself: an
/// allocator over it would carry `check`'s bookkeeping into the case's.
pub const PerCase = struct {
    /// The test's allocator, set aside; the test's again when the run ends.
    held: std.heap.SafeAllocator,
    /// `std.testing.allocator` between cases.
    idle: std.heap.SafeAllocator,
    /// What each `std.testing.io` of the run is made with, the test's own.
    argv0: std.Io.Threaded.Argv0,
    environ: std.process.Environ,

    const case_canary: u32 = 0x5ca5_e000;
    const idle_canary: u32 = 0x1d1e_0000;

    fn applies(given: Allocator) bool {
        return if (comptime builtin.is_test) given.ptr == std.testing.allocator.ptr else false;
    }

    /// Ends the test's Io and sets its allocator aside; returns the
    /// allocator for `check`'s own use.
    fn begin(p: *PerCase) Allocator {
        // `applies` holds only in a test.
        if (comptime !builtin.is_test) unreachable;
        p.argv0 = std.testing.io_instance.argv0;
        p.environ = std.testing.io_instance.environ.process_environ;
        std.testing.io_instance.deinit();
        p.held = std.testing.allocator_instance;
        std.testing.allocator_instance = p.fresh(idle_canary);
        p.renew();
        return p.held.allocator();
    }

    /// The test's allocator is `std.testing.allocator` again, with a fresh
    /// `std.testing.io` over it.
    fn end(p: *PerCase) void {
        if (comptime !builtin.is_test) unreachable;
        std.testing.io_instance.deinit();
        std.testing.allocator_instance = p.held;
        p.renew();
        p.* = undefined;
    }

    /// A `std.testing.io` over the current `std.testing.allocator`.
    fn renew(p: *const PerCase) void {
        std.testing.io_instance = .init(std.testing.allocator, .{ .argv0 = p.argv0, .environ = p.environ });
    }

    /// An allocator made as the test's is, with its own canary.
    fn fresh(p: *const PerCase, canary: u32) std.heap.SafeAllocator {
        const h = &p.held;
        return .init(h.backing, .{
            .stack_trace_frames = h.stack_trace_size -| 1,
            .check_write_after_free = h.check_write_after_free,
            .canary = h.canary ^ canary,
            .bucket_size_log2 = h.bucket_size_log2,
            .block_size_log2 = h.block_size_log2,
        });
    }

    /// A case begins with a `std.testing.allocator` and a `std.testing.io`
    /// of its own.
    fn open(p: *PerCase) void {
        if (comptime !builtin.is_test) unreachable;
        std.testing.io_instance.deinit();
        p.idle = std.testing.allocator_instance;
        std.testing.allocator_instance = p.fresh(case_canary);
        p.renew();
    }

    /// The case ended: its Io ended, its threads joined, then its allocator
    /// checked and let go. Returns the allocations it left live, logged when
    /// `log` is set.
    fn close(p: *PerCase, log: bool) usize {
        if (comptime !builtin.is_test) unreachable;
        std.testing.io_instance.deinit();
        const leaks = std.testing.allocator_instance.deinitLog(log);
        std.testing.allocator_instance = p.idle;
        p.renew();
        return leaks;
    }
};

/// A failure's report, with no diagnostics to keep it, goes through
/// `std.log`, scope `.shakedown`, as a warning: the program's log function
/// decides where it goes and what a refused write means, and a test that
/// expects the failure is not failed by the log. The error still fails a
/// test that does not.
pub fn say(text: []const u8) void {
    std.log.scoped(.shakedown).warn("{s}", .{std.mem.trimEnd(u8, text, "\n")});
}

/// Written to standard error at once: what a case says whose process may end.
fn aside(comptime fmt: []const u8, args: anytype) void {
    var buffer: [256]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    // glint-ignore: Z026 -- a note is lost where standard error is, and the case fails or passes without it
    stderr.writer.print(fmt, args) catch {};
}

/// The tape, and what may be done with it.
fn printTape(w: *std.Io.Writer, choices: []const u64, is_kept: bool) std.Io.Writer.Error!void {
    try w.print("  tape: {f}\n  (SHAKEDOWN_TAPE=<tape> replays it; {s}add it to .regressions to keep it{s})\n", .{ Tape{ .choices = choices }, if (is_kept) "the next run here tries it first; " else "", if (is_kept) " for every machine" else "" });
}

fn print(w: *std.Io.Writer, err: anyerror, origin: Origin, choices: []const u64, shrink_runs: u32, outcome: Outcome, notes: []const u8, is_kept: bool) std.Io.Writer.Error!void {
    try w.print("{f}", .{origin});
    if (shrink_runs > 0) try w.print(", shrunk in {d} runs", .{shrink_runs});
    try w.print(": error.{t}\n", .{err});
    try printTape(w, choices, is_kept);
    if (notes.len > 0) try w.print("  notes:\n{s}", .{notes});
    switch (outcome) {
        .fail => |again| if (again != err) try w.print("  the replay failed with error.{t} instead\n", .{again}),
        .pass, .discard => try w.writeAll("  the replay did not fail again: the property depends on something outside its source\n"),
    }
}

/// A case that left memory live: where it came from, what it left, and its tape.
fn printLeak(w: *std.Io.Writer, leak: Leaked, origin: Origin, logged: bool) std.Io.Writer.Error!void {
    try w.print("{f}", .{origin});
    if (leak.shrinking) try w.writeAll(", on a replay while shrinking that failure");
    try w.writeAll(": error.Leaked\n");
    try w.print("  the case left {d} allocation{s} of its std.testing.allocator live at its end{s}: memory one case keeps for the next, which the fuzzer, giving each input an allocator of its own, fails as a leak\n", .{ leak.count, if (leak.count == 1) "" else "s", if (logged) ", logged above with where each was made" else "" });
    if (leak.returned) |err| try w.print("  the case returned error.{t}\n", .{err});
    try w.print("  tape: {f}\n  (SHAKEDOWN_TAPE=<tape> replays it; it is not shrunk, and no case ran after it: what it kept went with its allocator, and nothing may touch it after)\n", .{Tape{ .choices = leak.choices }});
}

/// The highest score each label reached in a passing case.
fn printTargets(w: *std.Io.Writer, targets: *const target.Targets) std.Io.Writer.Error!void {
    if (!targets.any()) return;
    try w.writeAll("  targets, the highest score a passing case reached:\n");
    for (targets.labels.items, targets.best.items) |label, best| {
        const b = best orelse continue;
        try w.print("    {s}: {d}\n", .{ label, b.score });
    }
}

/// The shrinker's replay: fails the same way when the body returns the
/// same error.
const Same = struct {
    runner: *Runner,
    err: anyerror,
    /// Where it must be returned from, when the run tells failures apart by it.
    at: ?usize,

    fn run(ctx: *anyopaque, choices: []const u64) Allocator.Error!shrinker.Verdict {
        const self: *Same = @ptrCast(@alignCast(ctx)); // `shrink` hands back the context `failed` gave it
        const outcome = try self.runner.once(.{ .replay = choices });
        return switch (outcome) {
            .fail => |err| if (err == self.err and (self.at == null or self.at == self.runner.returned_from)) .{ .fails = self.runner.source.tape() } else .other,
            .pass, .discard => .other,
        };
    }
};

/// Whether the test runner fuzzes: one that does not calls the fuzz test's
/// function with its corpus inputs, as bytes, before `std.testing.fuzz`
/// returns. Whether a build fuzzes is the test's module's to know
/// (`builtin.fuzz` there), not this one's, which a dependency's build
/// compiles without the flag.
const fuzz_capable = isolate.served;

/// The property under the fuzzer, each input one case, when the runner
/// fuzzes; false, having run nothing, when it does not or the check is not
/// the fuzzer's.
fn fuzzed(
    gpa: Allocator,
    ctx: anytype,
    comptime body: fn (@TypeOf(ctx), *Case) anyerror!void,
    options: CheckOptions,
) CheckError!bool {
    if (!fuzz_capable or !builtin.is_test or !options.fuzz) return false;
    var inputs: std.ArrayList([]const u8) = .empty;
    defer {
        for (inputs.items) |input| gpa.free(input);
        inputs.deinit(gpa);
    }
    for (options.regressions) |text| {
        const choices = Tape.parse(gpa, text) catch |err| return invalid(err);
        defer gpa.free(choices);
        const input = try corpus.fromTape(gpa, choices);
        errdefer gpa.free(input);
        try inputs.append(gpa, input);
    }
    // The runner outlives every input, its arena and tape growing as the
    // inputs ask: it allocates from the page allocator, not the test's, whose
    // leak check after each input would count what it keeps for the next.
    var runner: Runner = try .init(std.heap.page_allocator, options);
    defer runner.deinit();
    const Body = Bound(@TypeOf(ctx), body);
    var bound: Body = .{ .ctx = ctx };
    runner.body = .{ .ctx = &bound, .run = Body.run };
    std.testing.fuzz(&runner, fuzzOne, .{ .corpus = inputs.items }) catch return error.PropertyFailed;
    return !runner.probed;
}

fn fuzzOne(r: *Runner, smith: *std.testing.Smith) anyerror!void {
    // A runner that is not fuzzing hands each corpus input over itself, as
    // bytes; the fuzzer's inputs come from the fuzzer (`in` null). The
    // regressions run as `check`'s own first cases.
    if (smith.in != null) {
        r.probed = true;
        return;
    }
    return fuzzInput(r, .{ .smith = smith });
}

/// One input of the fuzzer's as one case. The test runner makes a
/// `std.testing.allocator` for each input and checks it when the input
/// returns, but keeps one `std.testing.io` for all of them, and a task of an
/// `Io.Group` wakes its awaiter and only then frees itself on its worker,
/// through that `Io` into whichever input's allocator is current. Each
/// input's `std.testing.io` is its own instead, as a case's is outside the
/// fuzzer (`PerCase`): made as the input begins, and ended, its threads
/// joined, before the input returns.
fn fuzzInput(r: *Runner, backend: Source.Backend) anyerror!void {
    renewTestingIo();
    defer renewTestingIo();
    // A runner of its own per input: the test runner checks for leaks after
    // each input, and the shared one keeps its arena and tape between cases.
    var own: Runner = try .init(r.gpa, r.options);
    defer own.deinit();
    own.body = r.body;
    switch (try own.once(backend)) {
        .pass, .discard => {},
        .fail => |err| {
            var buffer: [256]u8 = undefined;
            const stderr = std.debug.lockStderr(&buffer).terminal();
            defer std.debug.unlockStderr();
            try stderr.writer.print("shakedown: the fuzzer found error.{t}; shrink it with SHAKEDOWN_TAPE={f}\n", .{ err, own.source.tape() });
            return err;
        },
    }
}

/// `std.testing.io` ended, its threads joined and their tasks freed, and made
/// again over `std.testing.allocator`, holding nothing of it.
fn renewTestingIo() void {
    if (comptime !builtin.is_test) unreachable;
    const argv0 = std.testing.io_instance.argv0;
    const environ = std.testing.io_instance.environ.process_environ;
    std.testing.io_instance.deinit();
    std.testing.io_instance = .init(std.testing.allocator, .{ .argv0 = argv0, .environ = environ });
}

test "an input of the fuzzer's ends std.testing.io with it: no thread of it is left to free a task into the input's allocator after its check" {
    // As the fuzzer's test runner runs each input: an allocator of the
    // input's own, checked as the input returns, under the one
    // `std.testing.io` the run keeps. A body that awaits its tasks on that
    // `Io` still has their workers free them after the await; before each
    // input ended its `Io`, a worker could free into an allocator already
    // checked, and the next input's leak check failed or a free panicked.
    const held = std.testing.allocator_instance;
    defer std.testing.allocator_instance = held;
    var runner: Runner = try .init(std.heap.page_allocator, .{});
    defer runner.deinit();
    const Body = Bound(void, runsTasks);
    var bound: Body = .{ .ctx = {} };
    runner.body = .{ .ctx = &bound, .run = Body.run };
    for (0..4) |seed| {
        std.testing.allocator_instance = .init(std.heap.page_allocator, .{});
        try fuzzInput(&runner, .{ .prng = seed });
        try std.testing.expect(std.testing.io_instance.worker_threads.load(.acquire) == null);
        try expect.equal(0, std.testing.allocator_instance.deinit());
    }
}

/// Runs tasks on `std.testing.io`'s threads (`concurrent`, so each has a
/// thread of the `Io`'s), each task's memory from `std.testing.allocator`.
fn runsTasks(_: void, c: *Case) !void {
    var sums: [8]u64 = @splat(0);
    const n = @import("gen.zig").intRange(c.source, usize, 1, 8);
    var group: std.Io.Group = .init;
    for (sums[0..n], 0..) |*sum, i| try group.concurrent(std.testing.io, struct {
        fn square(out: *u64, k: usize) void {
            out.* = k * k;
        }
    }.square, .{ sum, i });
    try group.await(std.testing.io);
    for (sums[0..n], 0..) |sum, i| try expect.equal(i * i, sum);
}

test "case seeds differ by index and repeat by seed" {
    try expect.equal(caseSeed(7, 3), caseSeed(7, 3));
    try std.testing.expect(caseSeed(7, 3) != caseSeed(7, 4));
    try std.testing.expect(caseSeed(7, 3) != caseSeed(8, 3));
}
