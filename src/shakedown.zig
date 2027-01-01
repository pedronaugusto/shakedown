//! Test doubles and deterministic testing for code written against `std.Io`.
//!
//! A test-only dependency: nothing here belongs in a program's production
//! build.

const std = @import("std");
const every = @import("every.zig");

/// An `Io` that overrides some vtable slots and forwards the rest to a base.
pub const Layer = @import("layer.zig").Layer;
/// The override set of a `Layer`: one optional function per `Io.VTable` slot.
pub const Overrides = @import("layer.zig").Overrides;
/// A manual clock over a base `Io`: time moves only when the test moves it.
pub const Clock = @import("Clock.zig");
/// Allocators for tests: `Counting`, `Quarantine`, `NoResize`, `Unwiped`,
/// `Erased`, `LockProbe` and `Untraced`.
pub const alloc = @import("alloc.zig");
/// A `std.Io.Writer` that counts what reaches it: drains, bytes, and the
/// smallest and largest drain.
pub const CountingWriter = @import("CountingWriter.zig");
/// Test inputs built at compile time: fuzz corpus entries in
/// `std.testing.Smith`'s input format, and repeated text.
pub const corpus = @import("corpus.zig");
/// The one source of random decisions in a test.
pub const Source = @import("Source.zig");
/// The step counter one run's plans and traces share.
pub const Steps = @import("Steps.zig");
/// A test on a call's subject path.
pub const Match = @import("match.zig").Match;
/// When calls fail, as data: entries of a trigger and a fault.
pub const Plan = @import("plan.zig").Plan;
/// The record of what a run did, step by step, with a rolling hash.
pub const Trace = @import("trace.zig").Trace;
/// Every `Io` call `FaultIo` can count, trace and fault.
pub const IoCall = @import("io_call.zig").IoCall;
/// What `FaultIo` can do to a call.
pub const IoFault = @import("io_call.zig").IoFault;
/// Test code a fault (`IoFault.call`) or a simulation (`Sim.at`) runs at its point, recovering its
/// caller's state by `@fieldParentPtr`.
pub const Hook = @import("io_call.zig").Hook;
/// One call through `FaultIo`, as its trace records it.
pub const IoEvent = @import("io_call.zig").IoEvent;
/// `Plan` over `Io` calls.
pub const IoPlan = FaultIo.IoPlan;
/// `Trace` of `Io` calls.
pub const IoTrace = FaultIo.IoTrace;
/// An `Io` that counts, traces and faults every call it forwards.
pub const FaultIo = @import("FaultIo.zig");
/// Every single fault at every step of an operation, with a determinism check.
pub const everyFault = every.fault.everyFault;
/// What `everyFault` tries, and what it keeps when a run fails.
pub const EveryFaultOptions = every.fault.EveryFaultOptions;
/// One of several contiguous ranges of a sweep's points: `EveryFaultOptions.shard`
/// and `EveryCrashOptions.shard`.
pub const Shard = every.fault.Shard;
/// Why `everyFault` failed.
pub const EveryFaultError = every.fault.EveryFaultError;
/// What `everyFault` did, and how a failing run failed.
pub const EveryFaultReport = every.fault.EveryFaultReport;
/// The fault one of `everyFault`'s runs injected, and where.
pub const Injected = every.fault.Injected;
/// Values drawn from a `Source`, a smaller tape a simpler value.
pub const gen = @import("gen.zig");
/// The shape of a text, a small part of the usual regular expressions: texts are
/// drawn of it (`gen.pattern`) and matched against it.
pub const Pattern = @import("Pattern.zig");
/// Sample types with a field of every kind a serializer, a layout or a clone
/// has a case for, for `gen.any` to draw values of.
pub const sample = @import("sample.zig");
/// Assertions over values for tests, as std.testing's, printed without a
/// printer for each type (`expect.equal`, `expect.equalDeep`, `expect.failure`,
/// `expect.equalSlices`), and `expect.wellFormed`, for what they cannot see.
pub const expect = @import("expect.zig");
/// A recorded run's choices and spans.
pub const Tape = Source.Tape;
/// A property run as many seeded cases, its failures shrunk.
pub const check = @import("check.zig").check;
/// One run of a property's body.
pub const Case = @import("check.zig").Case;
/// How `check` runs a property.
pub const CheckOptions = @import("check.zig").CheckOptions;
/// Why `check` failed.
pub const CheckError = @import("check.zig").CheckError;
/// How a property failed: its minimal tape and its report.
pub const CheckReport = @import("check.zig").CheckReport;
/// How often a run's passing cases must reach a label (`CheckOptions.shares`).
pub const Share = @import("Shares.zig").Share;
/// Values printed once, kept in the test's source and compared from then on;
/// `shakedown-snapshots` accepts what changed.
pub const snapshot = @import("snapshot.zig");
/// How `check` runs a property's cases in a process of their own
/// (`CheckOptions.isolate`), where one that panics or hangs is shrunk.
pub const Isolation = @import("isolate.zig").Isolation;
/// A simulation's knobs drawn per case within declared bounds (`Case.swarm`).
pub const Swarm = @import("swarm.zig").Swarm;
/// What `Case.swarm` gives: the simulation, the task count and the knobs drawn.
pub const Swarmed = @import("swarm.zig").Swarmed;
/// What a run saw of one fault point it names (`CheckOptions.points`, `CheckOptions.point_counts`).
pub const PointCount = @import("points.zig").Count;
/// A property run once for every way its choices can go: schedules within a
/// preemption bound, with partial-order reduction.
pub const explore = @import("explore.zig").explore;
/// How `explore` searches.
pub const ExploreOptions = @import("explore.zig").ExploreOptions;
/// What a search did.
pub const Exploration = @import("explore.zig").Exploration;
/// Why `explore` failed.
pub const ExploreError = @import("explore.zig").ExploreError;
/// One simulated `Io` that owns time, tasks and randomness.
pub const Sim = @import("Sim.zig");
/// One call into a `Sim`, as its trace records it.
pub const SimEvent = Sim.Event;
/// A simulated task, as a trace and a report name it.
pub const TaskId = @import("ids.zig").TaskId;
/// Two runs of one seed must make one run.
pub const expectDeterministic = @import("determinism.zig").expectDeterministic;
/// How `expectDeterministic` runs its body.
pub const DeterminismOptions = @import("determinism.zig").DeterminismOptions;
/// Where two runs of one seed parted.
pub const DeterminismReport = @import("determinism.zig").DeterminismReport;
/// Why `expectDeterministic` failed.
pub const DeterminismError = @import("determinism.zig").DeterminismError;
/// What a function costs, in CPU time and in memory held, grows no faster
/// with its input than its bound says.
pub const expectGrowth = @import("growth.zig").expectGrowth;
/// The sizes `expectGrowth` measures and the bounds it holds.
pub const GrowthOptions = @import("growth.zig").GrowthOptions;
/// The two sizes `expectGrowth` compared and what each cost.
pub const GrowthReport = @import("growth.zig").GrowthReport;
/// Why `expectGrowth` failed, besides an error of the function's own.
pub const GrowthError = @import("growth.zig").GrowthError;
/// An `std.Io.Reader` does what std's functions over it count on, over every
/// buffer and from a source at any pace.
pub const expectReader = @import("reader.zig").expectReader;
/// The buffers `expectReader` tries.
pub const ReaderOptions = @import("reader.zig").ReaderOptions;
/// The call a reader got wrong, over which buffer and where in the stream.
pub const ReaderReport = @import("reader.zig").ReaderReport;
/// Why `expectReader` failed, besides an error of the reader's `setUp`.
pub const ReaderError = @import("reader.zig").ReaderError;
/// Every std.Io guarantee as a check, run against any Io.
pub const conformance = @import("conformance.zig");
/// A panic handler that names the simulation a panicking task ran in.
pub const panic = Sim.panic;

/// Recover every reachable disk state before each call and after return.
pub const everyCrash = every.crash.everyCrash;
/// What `everyCrash` tries, and what it keeps when a run fails.
pub const EveryCrashOptions = every.crash.EveryCrashOptions;
/// Why `everyCrash` failed.
pub const EveryCrashError = every.crash.Error;

/// Named benchmark workloads, resolution-aware measurement and run comparison.
pub const bench = @import("bench.zig");
/// Timing-leak tests: whether an operation's time depends on its secret input (dudect).
pub const leak = @import("leak.zig");
/// Tasks a test started, reaped on its way out: `reap` and `Result`.
pub const tasks = @import("tasks.zig");

/// Stateful command generation, replay and postcondition checking.
pub const Machine = @import("Machine.zig").Machine;
/// Bounded model-based checking of concurrent operation histories.
pub const linearizable = @import("linearizable.zig");

/// What glint replaces in a program that imports shakedown: std's fuzz entry
/// point, by `check`.
pub const lint_rules = .{
    .version = 2,
    .rules = .{
        .{ .id = .SD001, .name = "std's fuzz", .kind = .ban, .reads = .replaces, .default = true, .purpose = "std.testing.fuzz tries new inputs only in a build that fuzzes: shakedown's check draws them in every run, gives the fuzzer the same property and shrinks what fails" },
    },
    .replaces = .{
        .{ .rule = .SD001, .decl = std.testing.fuzz, .with = check, .why = "without the fuzzer std's fuzz runs its corpus and an empty input; check draws new cases in every run, shrinks a failure and prints the tape that replays it" },
    },
};

test "lint_rules names declarations that are there" {
    _ = lint_rules;
}
