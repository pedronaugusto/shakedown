//! What a simulation is made with, and what a run ends in.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const Io = std.Io;
const Source = @import("../Source.zig");
const nanoseconds = @import("../nanoseconds.zig");
const ids = @import("../ids.zig");
const io_call = @import("../io_call.zig");
const IoCall = io_call.IoCall;
const Plan = @import("../plan.zig").Plan;
const Trace = @import("../trace.zig").Trace;
const Fs = @import("Fs.zig");
const Net = @import("net/Model.zig");
const Watchdog = @import("Watchdog.zig");
const Processes = @import("programs/Model.zig");

pub const Executor = enum {
    /// The fastest this target has: fibers on x86_64, aarch64 and
    /// riscv64, Windows included; threads otherwise.
    auto,
    fibers,
    threads,
};

/// Which runnable task runs next. Every choice is a draw from the source,
/// made only when two or more tasks can run.
pub const Schedule = union(enum) {
    /// The one that became runnable first. Draws nothing.
    fifo,
    /// Any of them, uniformly.
    random,
    /// Probabilistic concurrency testing: random priorities, the highest
    /// running, and `depth - 1` points, drawn in the first `length` steps,
    /// where the running task drops below every other. Finds a bug of depth
    /// d in one run of about n^(d-1) (Burckhardt et al., ASPLOS 2010).
    pct: struct { depth: u8 = 3, length: u64 = 10_000 },
    /// Any order with at most `preemptions` preemptions: at every call a
    /// task makes while another can run, the source chooses whether it goes
    /// on, and whenever it waits, which runs next. `explore` searches every
    /// such order (CHESS's bound: most bugs need few preemptions); any other
    /// source draws one. Spurious wakes are choices too, at most
    /// `spurious_wakes` of them, and `yield_per_million` does not apply.
    bounded: Bounded,

    pub const Bounded = struct {
        preemptions: u8 = 2,
        spurious_wakes: u8 = 0,
        /// What a search may assume tasks share. `shared`: any two tasks
        /// may share memory, so every order of their steps is searched.
        /// `per_process`: a simulated process, and each node's own tasks,
        /// share memory with no other, as separate machines and address
        /// spaces cannot; steps on different ones are ordered only by what
        /// they pass through `Io` (sockets, pipes, files, waits), and orders
        /// that differ in nothing else are searched once. A test whose tasks
        /// on different nodes or processes write memory of its own (a
        /// history for `linearizable`, a fake program's recorder) shares it.
        memory: enum { shared, per_process } = .shared,
    };
};

/// What `async` and `Group.async` do, among what std allows.
pub const AsyncStart = enum {
    /// Draw, per call: run the function at once, or start a task.
    any,
    /// Run the function at once, before `async` returns.
    eager,
    /// Start a task.
    concurrent,
    /// `Group.async` waits until the group is awaited or canceled, as its
    /// documentation allows; `async` runs the function at once. Finds code
    /// that waits on a group's output before awaiting the group. std's
    /// `Select` promises its functions start, so this deadlocks it.
    deferred,
};

pub const Options = struct {
    /// The node-zero filesystem; null leaves file slots unavailable.
    fs: ?Fs.Options = .{},
    net: ?Net.Options = .{},
    /// The seed of the simulation's own source, unless `source` is given.
    seed: u64 = 0,
    /// Draw every decision from this source instead: a `Case` passes its own,
    /// so the run shrinks with the case.
    source: ?*Source = null,
    executor: Executor = .auto,
    /// Usable stack per task, with an inaccessible guard page below it. On
    /// Windows a megabyte, the system's own default for a thread: std's path
    /// conversion for NT calls holds several 64 KiB buffers at once in a
    /// Debug build, and the code under test calls it from a task. The stack
    /// is reserved, not committed; it grows as it is used.
    stack_size: aegis.units.Bytes(usize) = .fromRaw(if (builtin.target.os.tag == .windows) 1024 * 1024 else 256 * 1024),
    schedule: Schedule = .random,
    /// Strict by default: a test that assumes an order std does not promise
    /// fails, and that is fixed in the test or the code, not here.
    async_start: AsyncStart = .any,
    /// How often a futex wait returns early with no wake, as std allows.
    spurious_wake_per_million: u32 = 10_000,
    /// How often a call that does not block lets another task run first.
    yield_per_million: u32 = 0,
    /// A run that makes more `Io` calls than this ends as `step_limit`.
    max_steps: u64 = 50_000_000,
    /// A run whose time would pass this ends as `time_limit`.
    max_time: Io.Duration = .fromSeconds(30 * 24 * 3600),
    /// Time a task may run without an `Io` call before the run is stuck:
    /// time its thread had a CPU or was blocked in the kernel, not time it
    /// waited for a CPU. Null turns the watchdog off. See `Outcome.stuck`.
    watchdog: ?Io.Duration = .fromSeconds(10),
    /// A watchdog shared with other simulations, which must outlive this
    /// one; null starts one of the simulation's own on its first run.
    watched_by: ?*Watchdog = null,
    /// The clocks' starting instants and resolution.
    clock: Clock = .{},
    /// What the run's trace keeps. Its hash covers every call in any mode.
    trace: Trace(Event).Mode = .{ .window = 256 },
    /// Faults for every call, as `FaultIo` injects them: the outermost part
    /// of the simulation, drawing chances from its source.
    faults: []const Plan(IoCall, io_call.IoFault).Entry = &.{},
    /// What the fault part's own trace keeps and the seed of its
    /// `io.random`, for a caller that reads them (`everyFault`): given, the
    /// fault part is made with no faults planned too, and `Sim.faults`
    /// returns it.
    fault_part: ?FaultPart = null,
    /// Simulated processes: their pipes, and the environment the test's
    /// own process passes to the programs it spawns. Programs are
    /// registered on `Sim.programs()`.
    programs: Processes.Options = .{},

    pub const FaultPart = struct {
        /// What the fault part's trace keeps (`FaultIo.Options.trace`).
        trace: Trace(io_call.IoEvent).Mode = .off,
        /// `io.random` and `randomSecure` from a generator seeded with
        /// this (`FaultIo.Options.random_seed`).
        random_seed: ?u64 = null,
    };

    pub const Clock = struct {
        /// `.real` at the start, in Unix time (2026-01-01T00:00:00Z).
        real: Io.Timestamp = nanoseconds.seconds(1_767_225_600),
        /// `.awake` and `.boot` at the start; the CPU clocks stay here.
        monotonic: Io.Timestamp = nanoseconds.seconds(1),
        resolution: Io.Duration = .fromNanoseconds(1),
        /// How late a timer may fire past its deadline: each timeout's
        /// lateness is drawn from the source when it is armed, from 0 (on
        /// time, the simplest) to this, as a sleeper on a loaded machine
        /// resumes late. Every node's timers, sleeps and timed waits; never a
        /// task of `Sim.at`, which starts on the instant it names.
        late: Io.Duration = .zero,
    };
};

/// A node's clocks against the simulation's (`Node.Options.clock`).
pub const NodeClock = union(enum) {
    /// Off by exactly this skew; by default none, the simulation's own time.
    set: Skew,
    /// Off by a skew drawn from the source when the node is made: each
    /// offset and the drift uniformly up to these, either way, 0 the
    /// simplest. Steps as `Skew` says.
    drawn: Skew,

    pub const Skew = struct {
        /// How far the node's `.real` reads from the simulation's: ahead,
        /// behind when negative. Wall clocks of two machines disagree.
        real: Io.Duration = .zero,
        /// How far its `.awake` and `.boot` read from the simulation's: a
        /// machine that booted earlier, or later when negative. Code that
        /// compares one machine's monotonic time with another's is wrong,
        /// and this shows it.
        monotonic: Io.Duration = .zero,
        /// How much faster its clocks run than the simulation's, in parts
        /// per million: slower when negative. A quartz crystal is off by
        /// tens; NTP slews by up to 500. Within ±2^19, so a node's clocks
        /// always run forward.
        drift_ppm: i20 = 0,
        /// At each read of the node's `.real` (`Io.Clock.real.now`), the
        /// chance in a million that the wall clock first steps, as NTP or an
        /// operator steps it: by a drawn amount of up to `step_max`, forward
        /// or back. Its monotonic clocks never step.
        step_per_million: u32 = 0,
        step_max: Io.Duration = .zero,
    };
};

/// One call into the simulation, as its trace records it.
pub const Event = struct {
    call: IoCall,
    /// The task that made it; `outside` for calls from outside any task.
    task: ids.TaskId,
    /// The Io namespace used by this call. Task IDs remain global.
    node: Net.NodeId = .fromRaw(0),
    /// A digest of the choices drawn during the call, if any were.
    decision: ?u64 = null,
    /// A digest of what the call returned.
    outcome: u64 = 0,

    pub fn format(e: Event, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{t} task {d} node {d} -> {x}", .{ e.call, e.task.raw(), e.node.raw(), e.outcome });
        if (e.decision) |d| try w.print(" [drew {x}]", .{d});
        if (e.call == .processReplace) switch (e.outcome) {
            replaced.in_cwd => try w.writeAll(" [cwd taken]"),
            replaced.in_place => try w.writeAll(" [cwd not taken]"),
            else => {},
        };
    }
};

/// What a `processReplace` that started its program returned, as its record
/// has it: whether `options.cwd`, when it names a directory, was taken.
pub const replaced = struct {
    pub const no_cwd: u64 = 0;
    pub const in_cwd: u64 = 1;
    pub const in_place: u64 = 2;
};

/// A task the run ended with: where it came from and what it waited on.
pub const TaskReport = struct {
    id: ids.TaskId,
    node: Net.NodeId = .fromRaw(0),
    /// The return address of the call that started it.
    spawned_at: usize,
    waiting: Waiting,
    /// The task's frames, innermost first, from the call it made into the
    /// simulation outward.
    stack: [16]usize = @splat(0),
    len: u8 = 0,

    pub const Waiting = union(enum) {
        /// A futex wait on this address: a mutex, condition, event, queue.
        futex: usize,
        /// A sleep until this instant, or for ever.
        sleep: ?Io.Clock.Timestamp,
        /// An `await` or `cancel` of this task.
        task: ids.TaskId,
        /// A group's `await` or `cancel`.
        group,
        /// A wait for this simulated process to end.
        process: u32,
        /// A group member that was never started: its group was never
        /// awaited or canceled.
        unstarted,
        /// Running, or ready to run.
        none,
    };

    /// The report with its frames resolved to source lines.
    pub fn format(r: TaskReport, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("task {d}, started at 0x{x}, ", .{ r.id.raw(), r.spawned_at });
        switch (r.waiting) {
            .futex => |address| try w.print("waiting on the futex at 0x{x}", .{address}),
            .sleep => |until| if (until) |at| {
                try w.print("sleeping until {d} ns on {t}", .{ at.raw, at.clock });
            } else try w.writeAll("sleeping for ever"),
            .task => |id| try w.print("waiting for task {d}", .{id.raw()}),
            .group => try w.writeAll("waiting for its group"),
            .process => |pid| try w.print("waiting for process {d}", .{pid}),
            .unstarted => try w.writeAll("never started: its group was never awaited"),
            .none => try w.writeAll("running"),
        }
        if (r.len == 0) return w.writeByte('\n');
        var copy = r.stack;
        try w.print("{f}", .{std.debug.FormatStackTrace{ .stack_trace = .{ .return_addresses = copy[0..r.len], .skipped = .unknown } }});
    }
};

/// How a run ended.
pub const Outcome = union(enum) {
    /// Every task ended, the root without an error.
    finished,
    /// The root returned this error.
    failed: anyerror,
    /// Every task is waiting and no timer is armed. Valid until the
    /// simulation is torn down.
    deadlock: []const TaskReport,
    /// The run made `Options.max_steps` calls.
    step_limit,
    /// The run's time would pass `Options.max_time`.
    time_limit,
    /// The watchdog found this task running for `Options.watchdog` without
    /// an `Io` call, and it then made one. A task that never makes one again
    /// cannot be stopped: once it could run another watchdog time, the
    /// process is aborted, with the report printed first.
    stuck: TaskReport,
    /// A task closed a handle it had already closed: a pipe end, a file, a
    /// directory, a socket or a simulated process's standard handle. A real
    /// system may have handed the number to whatever opened next, so the
    /// second close shuts that instead. The task's report, its stack where it
    /// closed.
    double_close: TaskReport,
    /// A task made a call the simulation does not model: a device control
    /// it has no meaning for, an operation no part of it answers, a network
    /// call in a run without a network. A real system would have answered
    /// it, so a plausible error in its place would only hide the gap.
    unmodeled: Unmodeled,
};

/// What `Outcome.unmodeled` names: the task, the call, and for a device
/// control its control code.
pub const Unmodeled = struct {
    report: TaskReport,
    call: IoCall,
    /// A `device_io_control`'s code, as the system numbers it; null for
    /// any other call.
    code: ?u32 = null,
    /// What part of the simulation was missing, in words.
    why: []const u8,

    pub fn format(u: Unmodeled, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("unmodeled {t}", .{u.call});
        if (u.code) |code| try w.print(" 0x{x}", .{code});
        try w.print(": {s}\n", .{u.why});
    }
};
