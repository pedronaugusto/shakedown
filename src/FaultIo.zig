//! `FaultIo`: an `Io` that counts, traces and faults every call the code
//! under test makes, and forwards it to a base `Io`.
//!
//! Every vtable slot is wrapped, and so is every `operate` operation, by
//! code generated from `Io.VTable` and `Io.Operation` at compile time. A
//! call takes a step from the run's `Steps`, is counted, and, when a plan
//! or a trace asks for it, is decided and recorded. With an empty plan and
//! the trace off a call costs a step, a count and one bit test on its way
//! to the base.
//!
//! A plan's faults are checked against the calls they name when the plan
//! is set, so a plan that asks for an error a call cannot return is
//! refused rather than ignored. An entry that names no call, or names a
//! step, fires on whatever call it lands on; if its fault cannot apply to
//! that call, it does nothing.
//!
//! The operations of a `Batch` are calls too: each is counted, stepped,
//! decided and recorded once, when the first await after its submission
//! sees it, whichever await completes it.
//!
//! A cancel `FaultIo` lands is held for its task, as a base holds its own,
//! so `recancel` re-arms it for the task's next cancelation point. A task
//! is the thread it runs on, as on std's `Threaded`; over a simulation,
//! whatever wraps it, it is the simulation's own.
//!
//! `FaultIo` is safe to use from several tasks at once. Decisions and
//! records are taken under a lock, never across the forwarded call. A
//! `FaultIo` must not move, which `init` guarantees by allocating it.
const std = @import("std");
const expect = @import("expect.zig");
const asking = @import("asking.zig");
const aegis = @import("aegis");
const wide = @import("wide.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const io_call = @import("io_call.zig");
const IoCall = io_call.IoCall;
const IoFault = io_call.IoFault;
const IoEvent = io_call.IoEvent;
const Plan = @import("plan.zig").Plan;
const Trace = @import("trace.zig").Trace;
const Source = @import("Source.zig");
const Steps = @import("Steps.zig");

const FaultIo = @This();

pub const IoPlan = Plan(IoCall, IoFault);
pub const IoTrace = Trace(IoEvent);

/// Private: the allocator everything here comes from.
gpa: Allocator,
/// Private: where every call goes.
base: Io,
/// Private: what `init` was given.
options: Options,
/// Private: the plan, the trace, the path table, `random`, the cancels
/// held and the batches' states, behind the lock that guards them.
locked: aegis.BlockingGuarded(Locked),
steps_: Steps = .init(),
counts: [io_call.call_count]wide.Atomic(CallCount) = @splat(.init(.fromRaw(0))),
/// Private: the calls that leave the fast path, read there without the
/// lock: what `watched` names, and what a cancel this `FaultIo` holds
/// needs.
watching: Watching = .{},
/// Private: how many of the cancels held are re-armed, read without the
/// lock at a cancelation point.
rearmed: aegis.Atomic(Rearmed) = .init(.fromRaw(0)),
/// Private: the calling task, and whether its cancel protection is
/// blocked. Over a simulation, `init` takes them from it. Over any other
/// base a task goes by its thread, so where a base runs several on one
/// thread they share what a cancel landed here or a protection set here
/// says; and a task the base runs at once on the thread that starts it,
/// before that call returns, counts as part of the task that started it.
tasks: Tasks = .{},
/// Private: how many batches have a state, read without the lock.
batch_count: aegis.Atomic(BatchCount) = .init(.fromRaw(0)),
/// Private: the state the last batch lookup found, read without the lock.
last_batch: aegis.Atomic(?*Batched) = .init(null),
/// Private: planned faults, or the batch states they need, that could not
/// be held for memory and so were not made (`faultsNotMade`).
unmade_faults: aegis.Atomic(Unmade) = .init(.fromRaw(0)),

/// Times a call was made.
const CallCount = aegis.units.Count(IoCall, u64);
/// Cancels held and re-armed.
const Rearmed = aegis.units.Count(Held, u32);
/// Batches with a state.
const BatchCount = aegis.units.Count(Batched, usize);
const Unmade = aegis.units.Count(enum { faults }, u32);

/// A peer that says nothing more: every call like the one it fell silent at,
/// on the same handle.
const Silence = union(enum) {
    off,
    /// Begins with the next planned fault that lands.
    awaited,
    on: struct { call: IoCall, handle: i64 },

    fn covers(s: Silence, call: IoCall, handle: i64) bool {
        return switch (s) {
            .off, .awaited => false,
            .on => |peer| peer.call == call and peer.handle == handle,
        };
    }
};

/// What the lock guards.
const Locked = struct {
    trace: IoTrace,
    /// The plan and its storage, all owned.
    plan: IoPlan,
    entries: []IoPlan.Entry = &.{},
    counters: []u32 = &.{},
    fired_storage: []IoPlan.Fired = &.{},
    /// The calls begun that have no record yet, of a trace that keeps its
    /// entries: those in progress, and those of tasks that ended where they
    /// stood.
    begun: std.ArrayList(IoTrace.Entry) = .empty,
    /// How many calls the trace held when the plan's first entry fired.
    returned_before: u64 = 0,
    /// Whose calls stall, unplanned: after `silencePeer`, the peer of the
    /// next call a planned fault lands on.
    silence: Silence = .off,
    /// What the plan, the trace, the paths and the seed need watched.
    watched: Calls = .empty,
    /// The calls the plan may fire on.
    planned: Calls = .empty,
    /// Open handle to the path it was opened by.
    paths: std.AutoHashMapUnmanaged(i64, []const u8) = .empty,
    path_arena: std.heap.ArenaAllocator,
    /// Handles opened whose path could not be stored, out of memory.
    unnamed: usize = 0,
    /// `io.random` under `random_seed`, and the draws of `.chance` entries
    /// when `Options.source` is null.
    random: Source,
    /// One shim per child `allocator` was given.
    shims: std.ArrayList(*AllocatorShim) = .empty,
    /// The tasks holding a cancel this `FaultIo` landed, theirs to re-arm
    /// with `recancel`.
    cancels: std.ArrayList(Held) = .empty,
    /// The one task planned cancels are for, whichever task makes the call
    /// one is planned at, and how far one that came to another's call has
    /// got; null, each is the calling task's (`claimCancels`).
    claimed_by: ?u64 = null,
    carried: Carried = .none,
    /// The cancel protection each task set through this `FaultIo`. A base
    /// need not keep one for a thread no task of its runs on (std's
    /// `Threaded` keeps none for a test's own thread), and a cancel planned
    /// under protection must not land there either.
    protections: std.AutoHashMapUnmanaged(u64, Io.CancelProtection) = .empty,
    /// What is known of each batch an await has seen, the states no batch
    /// needs and how many states there are.
    batches: std.AutoHashMapUnmanaged(*Io.Batch, *Batched) = .empty,
    spare_batches: std.ArrayList(*Batched) = .empty,
    batch_states: usize = 0,
    /// The calls that start a task the base has not returned from, and how
    /// many there have been.
    starts: std.ArrayList(Start) = .empty,
    started: u64 = 0,

    /// One of them, by its number, and the thread that made it.
    const Start = struct { call: u64, thread: u64 };

    /// `handle` was opened by `path`.
    fn setPath(s: *Locked, gpa: Allocator, handle: i64, path: []const u8) error{OutOfMemory}!void {
        const copy = try s.path_arena.allocator().dupe(u8, path);
        try s.paths.put(gpa, handle, copy);
    }

    fn deinit(s: *Locked, gpa: Allocator) void {
        s.trace.deinit();
        s.begun.deinit(gpa);
        s.paths.deinit(gpa);
        s.path_arena.deinit();
        s.random.deinit();
        gpa.free(s.entries);
        gpa.free(s.counters);
        gpa.free(s.fired_storage);
        for (s.shims.items) |shim_| gpa.destroy(shim_);
        s.shims.deinit(gpa);
        s.cancels.deinit(gpa);
        s.protections.deinit(gpa);
        s.starts.deinit(gpa);
        var it = s.batches.valueIterator();
        while (it.next()) |b| b.*.destroy(gpa);
        s.batches.deinit(gpa);
        for (s.spare_batches.items) |b| b.destroy(gpa);
        s.spare_batches.deinit(gpa);
    }
};

pub const Options = struct {
    plan: []const IoPlan.Entry = &.{},
    /// Counts are always kept, whatever the trace keeps. Off, it hashes
    /// nothing either.
    trace: IoTrace.Mode = .off,
    /// Keep a table from open handle to the path it was opened by, so
    /// records and `Match` see paths for handle calls too.
    track_paths: bool = true,
    /// `io.random` and `randomSecure` from a generator seeded with this.
    random_seed: ?u64 = null,
    /// Draws for `.chance` entries; without one they come from a
    /// generator seeded with `random_seed`, or 0.
    source: ?*Source = null,
};

pub const InitError = error{ OutOfMemory, FaultNotInErrorSet, FaultNotApplicable };

/// The vtable every `FaultIo` hands out: `io.vtable == &FaultIo.vtable`
/// tells whether an `Io` is one.
pub const vtable: Io.VTable = blk: {
    var table: Io.VTable = undefined;
    for (@typeInfo(Io.VTable).@"struct".field_names) |name| @field(table, name) = shim(name);
    break :blk table;
};

pub fn init(gpa: Allocator, base: Io, options: Options) InitError!*FaultIo {
    const f = try gpa.create(FaultIo);
    errdefer gpa.destroy(f);
    const random: Source = try .init(gpa, .{ .prng = options.random_seed orelse 0 });
    f.* = .{
        .gpa = gpa,
        .base = base,
        .options = options,
        .locked = .init(.{
            .trace = .init(gpa, options.trace),
            .plan = .init(&.{}, .{ .steps = &f.steps_, .counters = &.{} }),
            .path_arena = .init(gpa),
            .random = random,
        }),
    };
    errdefer f.locked.teardown().deinit(gpa);
    // A simulation's tasks share a thread, and a call through the base
    // would be one of the task's, taking a step and leaving a record.
    if (asking.ask(base) != null) f.tasks = .{ .id = simulatedTask, .blocked = simulatedBlocked, .protect = leaveProtection };
    try f.setPlan(options.plan);
    return f;
}

pub fn deinit(f: *FaultIo) void {
    const gpa = f.gpa;
    // The owner ends here: no call is in flight, and teardown asserts the
    // lock is free.
    f.locked.teardown().deinit(gpa);
    gpa.destroy(f);
}

/// The lock, taken with the calling task's cancels blocked on the base
/// until it is released: what is done under it, the trace's and the
/// tables' allocations among it, is this `FaultIo`'s own bookkeeping and no
/// cancelation point of the task's. A Debug allocator on Darwin captures a
/// stack at each allocation, and std's unwinder takes its own lock as a
/// cancelation point of the calling task and unwinds by frame pointers on
/// the `Canceled` it gets there: a cancel pending for the task would be
/// taken there and dropped, and the task's waits after it would never be
/// canceled.
fn acquire(f: *FaultIo) Bookkeeping {
    const protection = f.tasks.protect(f.base, .blocked);
    return .{ .guard = f.locked.acquireUncancelable(f.base), .protection = protection, .protect = f.tasks.protect };
}

/// The lock held, and the cancel protection to put back on release.
const Bookkeeping = struct {
    guard: aegis.BlockingGuarded(Locked).Guard,
    protection: Io.CancelProtection,
    protect: @FieldType(Tasks, "protect"),

    fn value(b: *const Bookkeeping) *Locked {
        return b.guard.value();
    }

    fn deinit(b: *Bookkeeping, base: Io) void {
        b.guard.deinit(base);
        _ = b.protect(base, b.protection);
    }
};

/// The `Io` to hand the code under test.
pub fn io(f: *FaultIo) Io {
    return .{ .userdata = f, .vtable = &vtable };
}

fn hasCrash(fault: IoFault) bool {
    return switch (fault) {
        .crash => true,
        .call => |c| if (c.then) |then| hasCrash(then.*) else false,
        else => false,
    };
}

/// Replaces the plan and forgets the old one's matches. Not to be called
/// while calls are in flight.
pub fn setPlan(f: *FaultIo, entries: []const IoPlan.Entry) InitError!void {
    var planned: Calls = .empty;
    for (entries) |entry| {
        if (hasCrash(entry.fault) and f.tasks.on_crash == null) return error.FaultNotApplicable;
        const call = switch (entry.at) {
            .step => null,
            .nth => |nth| nth.call,
            .chance => |c| c.call,
        };
        if (call) |c| {
            if (entry.fault != .crash) try entry.fault.check(c);
            planned.insert(c);
        } else {
            planned = .full;
        }
    }
    const owned = try f.gpa.dupe(IoPlan.Entry, entries);
    errdefer f.gpa.free(owned);
    const counters = try f.gpa.alloc(u32, entries.len);
    errdefer f.gpa.free(counters);
    const fired_list = try f.gpa.alloc(IoPlan.Fired, @min(entries.len * 4 + 16, 4096));
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    f.gpa.free(s.entries);
    f.gpa.free(s.counters);
    f.gpa.free(s.fired_storage);
    s.entries = owned;
    s.counters = counters;
    s.fired_storage = fired_list;
    s.plan = .init(owned, .{
        .steps = &f.steps_,
        .source = f.options.source orelse &s.random,
        .counters = counters,
        .fired = fired_list,
    });
    s.silence = .off;
    s.planned = planned;
    s.watched = planned;
    if (f.options.trace != .off) s.watched = .full;
    if (f.options.track_paths) s.watched.setUnion(path_calls);
    if (f.options.random_seed != null) {
        s.watched.insert(.random);
        s.watched.insert(.randomSecure);
    }
    f.watch(s);
}

/// A set of calls, a bit per call.
const Calls = struct {
    words: [word_count]u64 = @splat(0),

    const word_count = (io_call.call_count + 63) / 64;

    const empty: Calls = .{};

    const full: Calls = blk: {
        var all: Calls = .{};
        for (0..io_call.call_count) |i| all.words[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        break :blk all;
    };

    fn of(comptime names: []const []const u8) Calls {
        var set: Calls = .{};
        for (names) |name| set.insert(@field(IoCall, name));
        return set;
    }

    fn insert(c: *Calls, call: IoCall) void {
        const i: usize = @backingInt(call);
        c.words[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    fn contains(c: Calls, call: IoCall) bool {
        const i: usize = @backingInt(call);
        return c.words[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
    }

    fn setUnion(c: *Calls, other: Calls) void {
        for (&c.words, other.words) |*word, more| word.* |= more;
    }
};

/// `Calls` each call reads without the lock: one load per call.
pub const Watching = struct {
    calls: [io_call.call_count]aegis.Atomic(Watch) = @splat(.init(.passed)),

    const Watch = enum(u8) { passed, watched };

    inline fn contains(w: *const Watching, call: IoCall) bool {
        return w.calls[@backingInt(call)].load(.monotonic) == .watched;
    }

    fn set(w: *Watching, calls: Calls) void {
        for (std.enums.values(IoCall)) |call| w.calls[@backingInt(call)].store(if (calls.contains(call)) .watched else .passed, .monotonic);
    }
};

/// Every cancelation point: where a re-armed cancel may land.
const cancelation_points: Calls = blk: {
    @setEvalBranchQuota(10_000);
    var set: Calls = .empty;
    for (std.enums.values(IoCall)) |call| if (io_call.cancelable(call)) set.insert(call);
    break :blk set;
};

/// Sets what leaves the fast path: `watched`, `recancel` while a task holds
/// a cancel landed here, and every cancelation point while one is re-armed.
/// Under the lock.
fn watch(f: *FaultIo, s: *const Locked) void {
    var calls = s.watched;
    if (s.cancels.items.len > 0) calls.insert(.recancel);
    if (!f.rearmed.load(.monotonic).eql(.fromRaw(0))) calls.setUnion(cancelation_points);
    f.watching.set(calls);
}

/// How many times `call` was made. A call is counted once its fault is
/// decided, so a call made by whoever saw the count is a later one to the
/// plan: a test may wait for a count and then let another task make the same
/// call. The call itself may still be under way.
pub fn count(f: *const FaultIo, call: IoCall) u64 {
    return f.counts[@backingInt(call)].load(.monotonic).raw();
}

/// Counts `call`: under the lock, once the plan has decided it, where the
/// plan is asked.
fn counted(f: *FaultIo, call: IoCall) void {
    _ = f.counts[@backingInt(call)].fetchAddWrapping(.fromRaw(1), .monotonic);
}

/// The step of a call nothing is asked about, counted.
fn unwatched(f: *FaultIo, call: IoCall) u64 {
    const step = f.steps_.take();
    f.counted(call);
    return step;
}

/// The trace, to read with no call in flight.
pub fn trace(f: *FaultIo) *IoTrace {
    var held = f.acquire();
    defer held.deinit(f.base);
    return &held.value().trace;
}

/// How many planned faults were not made because what they need (a held
/// cancel, a cut's buffers, a batch's state, the note of a call begun) could
/// not be had for memory: a run with any is no proof of the fault it was
/// planned for, and `everyFault` fails it with `error.OutOfMemory`.
pub fn faultsNotMade(f: *FaultIo) u32 {
    return f.unmade_faults.load(.monotonic).raw();
}

fn notMade(f: *FaultIo) void {
    _ = f.unmade_faults.fetchAddWrapping(.fromRaw(1), .monotonic);
}

/// How many handles were opened, paths tracked, whose path could not be
/// stored, out of memory: their calls carry no path, and an entry that
/// matches by path misses them.
pub fn unnamed(f: *FaultIo) usize {
    var held = f.acquire();
    defer held.deinit(f.base);
    return held.value().unnamed;
}

/// The run's step counter. A seam's own plan shares it, so its calls and
/// these interleave into one sequence.
pub fn steps(f: *FaultIo) *Steps {
    return &f.steps_;
}

/// The plan's entries that fired, in order, with the step of each. A fault
/// that could not apply where it fired (a step entry on a call it does not
/// fit, a cancel under blocked protection) is listed and did nothing: the
/// trace records what each call was given.
pub fn fired(f: *FaultIo) []const IoPlan.Fired {
    var held = f.acquire();
    defer held.deinit(f.base);
    return held.value().plan.fired();
}

/// Internal: from the next planned fault on, its peer is silent: every later
/// call like the one it lands on, on the same handle, stalls. For a
/// `FaultIo` that traces, which sees every call; `setPlan` ends it.
pub fn silencePeer(f: *FaultIo) void {
    var held = f.acquire();
    defer held.deinit(f.base);
    held.value().silence = .awaited;
}

/// Internal: how many calls had returned, and were in the trace, when the
/// plan's first entry fired. A stalled call's own record comes when a cancel
/// ends it, after whatever returned meanwhile.
pub fn returnedBefore(f: *FaultIo) u64 {
    var held = f.acquire();
    defer held.deinit(f.base);
    return held.value().returned_before;
}

/// Internal: the calls begun that have no record in the trace, for one that
/// keeps its entries, in no order: those still waiting, and those of a
/// killed process, whose tasks end where they stand. Their `whole` is 0,
/// which is no record's hash but by chance.
pub fn unreturned(f: *FaultIo) []const IoTrace.Entry {
    var held = f.acquire();
    defer held.deinit(f.base);
    return held.value().begun.items;
}

/// Forgets counts, steps, the trace and the plan's matches; keeps the plan
/// and the path table.
pub fn reset(f: *FaultIo) void {
    for (&f.counts) |*c| c.store(.fromRaw(0), .monotonic);
    f.steps_.reset();
    var held = f.acquire();
    defer held.deinit(f.base);
    held.value().trace.clear();
    held.value().begun.clearRetainingCapacity();
    held.value().plan.reset();
}

// Seams.

/// A seam's raw call, begun: its step, and the fault the plan has for it.
pub const Foreign = struct {
    step: u64,
    fault: ?IoFault,
    event: IoEvent,
};

/// Takes a step for a seam's raw call and asks the plan about it, as
/// `.foreign` with `path` as its subject. The seam injects the fault
/// itself (`fail` as its own error, say), makes or skips the call, then
/// hands the outcome to `endForeign`. A planned `Canceled` comes only
/// where a cancel lands: never to a task whose protection is blocked.
pub fn beginForeign(f: *FaultIo, comptime Call: type, call: Call, path: ?[]const u8) Foreign {
    const event: IoEvent = .{
        .call = .foreign,
        .subject = .{ .path = path },
        .foreign = .{ .domain = @typeName(Call), .call = foreignIndex(Call, call) },
    };
    const step = f.steps_.take();
    var fault: ?IoFault = locked: {
        var held = f.acquire();
        defer held.deinit(f.base);
        defer f.counted(.foreign);
        const s = held.value();
        f.begin(s, step, event);
        if (!s.planned.contains(.foreign)) break :locked null;
        break :locked s.plan.decideAt(step, .foreign, path);
    };
    if (fault) |x| x.check(.foreign) catch {
        fault = null;
    };
    // A planned `Canceled` is a cancel: under blocked protection it does not land, and the
    // call is made, as `cancel` leaves one of `FaultIo`'s own calls.
    if (fault) |x| if (x == .fail and x.fail == error.Canceled and !f.land()) {
        fault = null;
    };
    return .{ .step = step, .fault = fault, .event = event };
}

/// Records the outcome of a call `beginForeign` began.
pub fn endForeign(f: *FaultIo, begun: Foreign, outcome: IoEvent.Outcome) void {
    var event = begun.event;
    event.outcome = outcome;
    if (begun.fault) |x| event.fault = x;
    f.record(begun.step, event);
}

/// A seam's raw call that already happened, into the same step sequence
/// and trace. The plan is not asked: use `beginForeign` for a call a plan
/// may fault.
pub fn recordForeign(f: *FaultIo, comptime Call: type, call: Call, path: ?[]const u8, outcome: IoEvent.Outcome) void {
    const step = f.unwatched(.foreign);
    f.record(step, .{
        .call = .foreign,
        .subject = .{ .path = path },
        .outcome = outcome,
        .foreign = .{ .domain = @typeName(Call), .call = foreignIndex(Call, call) },
    });
}

fn foreignIndex(comptime Call: type, call: Call) u32 {
    return switch (@typeInfo(Call)) {
        .@"enum" => @backingInt(call),
        .@"union" => @backingInt(std.meta.activeTag(call)),
        .int => @intCast(call),
        else => @compileError("a foreign call is an enum, a tagged union or an integer"),
    };
}

// Allocation.

const AllocatorShim = struct {
    fio: *FaultIo,
    child: Allocator,
};

/// `child`, with every allocation, resize and remap counted, stepped,
/// traced and planned as `.alloc`, `.resize` and `.remap`. A `fail` fault
/// is a refusal. A resize or remap is always refused, without asking the
/// child: whether one fits in place depends on what the child held before
/// the run, so each growth is an allocation and a copy, the same in every
/// run. Lives as long as the `FaultIo`. The first call for a
/// child makes its shim; every later call for an equal child returns the
/// same allocator and allocates nothing.
pub fn allocator(f: *FaultIo, child: Allocator) Allocator.Error!Allocator {
    var held = f.acquire();
    defer held.deinit(f.base);
    const shims = &held.value().shims;
    for (shims.items) |s| {
        if (s.child.ptr == child.ptr and s.child.vtable == child.vtable) return .{ .ptr = s, .vtable = &allocator_vtable };
    }
    try shims.ensureUnusedCapacity(f.gpa, 1);
    const s = try f.gpa.create(AllocatorShim);
    s.* = .{ .fio = f, .child = child };
    shims.appendAssumeCapacity(s);
    return .{ .ptr = s, .vtable = &allocator_vtable };
}

const allocator_vtable: Allocator.VTable = .{
    .alloc = shimAlloc,
    .resize = shimResize,
    .remap = shimRemap,
    .free = shimFree,
};

fn shimOf(ptr: *anyopaque) *AllocatorShim {
    return @ptrCast(@alignCast(ptr)); // the vtable is only ever paired with an AllocatorShim
}

fn shimAlloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const s = shimOf(ptr);
    const f = s.fio;
    if (!f.watching.contains(.alloc)) {
        _ = f.unwatched(.alloc);
        return s.child.rawAlloc(len, alignment, ret_addr);
    }
    const d = f.decide(.alloc, .{});
    if (refused(f.preludeAnywhere(d.fault))) {
        f.record(d.step, .{ .call = .alloc, .outcome = .{ .err = error.OutOfMemory }, .fault = d.fault.? });
        return null;
    }
    const result = s.child.rawAlloc(len, alignment, ret_addr);
    f.record(d.step, .{
        .call = .alloc,
        .outcome = if (result != null) .{ .ok = len } else .{ .err = error.OutOfMemory },
        .fault = if (d.fault) |x| x else null,
    });
    return result;
}

// A resize or remap is refused, every time, and the child is never asked.
// Whether a child can grow or move a block in place depends on what it has
// held before the run (`std.testing.allocator` fills its buckets in order,
// so the same growth fits in one run and not in the next), so the answer
// would not be a function of the run's steps: a run and its faulted rerun
// would part at a call no fault touched (uplink's riscv64 TLS sweeps,
// release run 43875177668: a remap the clean run had in place, refused in
// the faulted run). Refused, every growth is an allocation and a copy in
// every run, as over `alloc.NoResize`. The call still takes its step and is
// traced, so a plan's positions and a trace stay where they were.

fn shimResize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = .{ memory, alignment, new_len, ret_addr };
    shimOf(ptr).fio.refuseInPlace(.resize);
    return false;
}

fn shimRemap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = .{ memory, alignment, new_len, ret_addr };
    shimOf(ptr).fio.refuseInPlace(.remap);
    return null;
}

/// A resize's or remap's step, count and record: refused, a planned delay
/// or callback still run first.
fn refuseInPlace(f: *FaultIo, call: IoCall) void {
    if (!f.watching.contains(call)) {
        _ = f.unwatched(call);
        return;
    }
    const d = f.decide(call, .{});
    _ = f.preludeAnywhere(d.fault);
    f.record(d.step, .{ .call = call, .outcome = .{ .err = error.OutOfMemory }, .fault = if (d.fault) |x| x else null });
}

/// Whether what is left of an allocation's fault refuses it: the one
/// fault an allocation can be given besides a delay or a callback.
fn refused(fault: ?IoFault) bool {
    const x = fault orelse return false;
    return x == .fail;
}

fn shimFree(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    shimOf(ptr).child.rawFree(memory, alignment, ret_addr);
}

// The shared slow path.

const Decision = struct { step: u64, fault: ?IoFault };

/// Takes the call's step, asks the plan about it and counts it, under the
/// lock so that steps, plan counters and counts move together.
fn decide(f: *FaultIo, call: IoCall, subject: IoEvent.Subject) Decision {
    var held = f.acquire();
    defer held.deinit(f.base);
    return f.decideLocked(held.value(), call, subject);
}

fn decideLocked(f: *FaultIo, s: *Locked, call: IoCall, subject: IoEvent.Subject) Decision {
    const step = f.steps_.take();
    defer f.counted(call);
    f.begin(s, step, .{ .call = call, .subject = subject });
    if (s.silence.covers(call, subject.handle)) return .{ .step = step, .fault = .stall };
    if (!s.planned.contains(call)) return .{ .step = step, .fault = null };
    const fault = s.plan.decideAt(step, call, subject.path) orelse return .{ .step = step, .fault = null };
    if (s.plan.firedCount() == 1) s.returned_before = s.trace.len();
    fault.check(call) catch return .{ .step = step, .fault = null };
    if (s.silence == .awaited) s.silence = .{ .on = .{ .call = call, .handle = subject.handle } };
    return .{ .step = step, .fault = fault };
}

/// Notes a call begun, until `record` has its outcome. Under the lock.
fn begin(f: *FaultIo, s: *Locked, step: u64, event: IoEvent) void {
    if (s.trace.entriesKept() == null) return;
    const entry: IoTrace.Entry = .{ .step = step, .call = IoTrace.callHash(.{ .step = step, .event = event }), .whole = 0 };
    s.begun.append(f.gpa, entry) catch f.notMade();
}

/// What a fault does before the call, a delay aside: its callback runs,
/// then what it leads to. Returns what is left to do to the call itself
/// (null to make it), or the delay, which its caller sleeps: a cancel ends
/// a delay at a cancelation point (`prelude`) and is put back elsewhere
/// (`preludeAnywhere`).
fn ahead(f: *FaultIo, fault: ?IoFault) Ahead {
    var next = fault;
    while (next) |x| switch (x) {
        .call => |c| {
            c.hook.run(c.hook, f.base);
            next = if (c.then) |then| then.* else null;
        },
        .delay => |d| return .{ .delay = d },
        .crash => {
            f.tasks.on_crash.?(f.base);
            return .{ .left = null };
        },
        // A planned `Canceled` is a cancel, which lands only where the task's protection
        // lets one (`land`): std promises no `Canceled` under blocked protection.
        .fail => |err| return .{ .left = if (err == error.Canceled) .cancel else x },
        .fail_after, .short, .cancel, .spurious_wake, .stall => return .{ .left = x },
    };
    return .{ .left = null };
}

const Ahead = union(enum) { left: ?IoFault, delay: @FieldType(IoFault, "delay") };

/// Whether `fault` plans a cancel: `cancel`, or a `fail` of `Canceled`, which is one.
fn plansCancel(fault: IoFault) bool {
    return switch (fault) {
        .cancel => true,
        .fail => |err| err == error.Canceled,
        else => false,
    };
}

/// What a fault does before the call: a callback, then what it leads to,
/// or a delay. Returns what is left to do to the call itself, or null to
/// make it. A delay canceled at a cancelation point returns
/// `error.Canceled`; elsewhere the cancel is put back for the next one.
fn prelude(f: *FaultIo, fault: ?IoFault, cancelation_point: bool) Io.Cancelable!?IoFault {
    if (!cancelation_point) return f.preludeAnywhere(fault);
    switch (f.ahead(fault)) {
        .left => |x| return x,
        .delay => |d| {
            try f.delay(d);
            return null;
        },
    }
}

/// `prelude` for a call that is no cancelation point: a canceled delay puts
/// the cancel back for the next one, so nothing is returned.
fn preludeAnywhere(f: *FaultIo, fault: ?IoFault) ?IoFault {
    switch (f.ahead(fault)) {
        .left => |x| return x,
        .delay => |d| {
            f.delay(d) catch f.base.vtable.recancel(f.base.userdata);
            return null;
        },
    }
}

/// A delay fault's sleep, on the base's awake clock.
fn delay(f: *FaultIo, d: @FieldType(IoFault, "delay")) Io.Cancelable!void {
    return f.base.vtable.sleep(f.base.userdata, .{ .duration = .{ .raw = d, .clock = .awake } });
}

fn record(f: *FaultIo, step: u64, event: IoEvent) void {
    if (f.options.trace == .off) return;
    const at = f.base.vtable.now(f.base.userdata, .awake);
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    s.trace.keep(.{ .step = step, .at = at, .event = event });
    // Most calls return before another begins.
    var i = s.begun.items.len;
    while (i > 0) {
        i -= 1;
        if (s.begun.items[i].step != step) continue;
        _ = s.begun.swapRemove(i);
        break;
    }
}

// The generated vtable.

/// The wrapper for slot `name`: one template per parameter count, the
/// largest slot (`async`) having seven.
fn shim(comptime name: []const u8) @FieldType(Io.VTable, name) {
    const info = @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn";
    const ret = info.return_type.?;
    const params = info.param_types;
    return switch (params.len) {
        1 => &struct {
            fn f(u: ?*anyopaque) ret {
                return intercept(name, u, .{});
            }
        }.f,
        2 => &struct {
            fn f(u: ?*anyopaque, a: params[1].?) ret {
                return intercept(name, u, .{a});
            }
        }.f,
        3 => &struct {
            fn f(u: ?*anyopaque, a: params[1].?, c: params[2].?) ret {
                return intercept(name, u, .{ a, c });
            }
        }.f,
        4 => &struct {
            fn f(u: ?*anyopaque, a: params[1].?, c: params[2].?, d: params[3].?) ret {
                return intercept(name, u, .{ a, c, d });
            }
        }.f,
        5 => &struct {
            fn f(u: ?*anyopaque, a: params[1].?, c: params[2].?, d: params[3].?, e: params[4].?) ret {
                return intercept(name, u, .{ a, c, d, e });
            }
        }.f,
        6 => &struct {
            fn f(u: ?*anyopaque, a: params[1].?, c: params[2].?, d: params[3].?, e: params[4].?, g: params[5].?) ret {
                return intercept(name, u, .{ a, c, d, e, g });
            }
        }.f,
        7 => &struct {
            fn f(u: ?*anyopaque, a: params[1].?, c: params[2].?, d: params[3].?, e: params[4].?, g: params[5].?, h: params[6].?) ret {
                return intercept(name, u, .{ a, c, d, e, g, h });
            }
        }.f,
        else => @compileError("Io.VTable." ++ name ++ " has more parameters than FaultIo wraps"),
    };
}

fn Return(comptime name: []const u8) type {
    return @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn".return_type.?;
}

fn of(userdata: ?*anyopaque) *FaultIo {
    return @ptrCast(@alignCast(userdata.?)); // every Io a FaultIo hands out carries the FaultIo itself
}

fn forward(f: *FaultIo, comptime name: []const u8, args: anytype) Return(name) {
    if (comptime spawns(name)) if (f.tasks.id == &threadOf) return f.spawn(name, args);
    return @call(.auto, @field(f.base.vtable, name), .{f.base.userdata} ++ args);
}

fn intercept(comptime name: []const u8, userdata: ?*anyopaque, args: anytype) Return(name) {
    const f = of(userdata);
    if (comptime std.mem.eql(u8, name, "swapCancelProtection")) return f.swapProtection(f.passOn(name, args), args[0]);
    return f.passOn(name, args);
}

/// A task's protection, as it set it here; the base's answer otherwise.
fn swapProtection(f: *FaultIo, base_old: Io.CancelProtection, new: Io.CancelProtection) Io.CancelProtection {
    const task = f.tasks.id(f.base);
    var held = f.acquire();
    defer held.deinit(f.base);
    const slot = held.value().protections.getOrPut(f.gpa, task) catch return base_old;
    const old = if (slot.found_existing) slot.value_ptr.* else base_old;
    slot.value_ptr.* = new;
    return old;
}

/// Whether `task` blocked its cancels here. Under the lock.
fn blockedHereLocked(s: *const Locked, task: u64) bool {
    return if (s.protections.get(task)) |p| p == .blocked else false;
}

fn passOn(f: *FaultIo, comptime name: []const u8, args: anytype) Return(name) {
    if (comptime std.mem.eql(u8, name, "operate")) return f.operate(args[0]);
    if (comptime std.mem.eql(u8, name, "batchAwaitAsync")) return f.batchAwait(false, args[0], .none);
    if (comptime std.mem.eql(u8, name, "batchAwaitConcurrent")) return f.batchAwait(true, args[0], args[1]);
    if (comptime std.mem.eql(u8, name, "batchCancel")) return f.batchCancel(args[0]);
    // Not a call of the code under test: no step, no count.
    if (comptime std.mem.eql(u8, name, "futexWake")) if (asking.asked(args[0])) return f.forward(name, args);
    const call = comptime @field(IoCall, name);
    if (!f.watching.contains(call)) {
        _ = f.unwatched(call);
        return f.forward(name, args);
    }
    return f.slow(name, args);
}

noinline fn slow(f: *FaultIo, comptime name: []const u8, args: anytype) Return(name) {
    const call = comptime @field(IoCall, name);
    const R = Return(name);
    const cancelation_point = comptime io_call.cancelable(call);
    var path_buffer: [path_capacity]u8 = undefined;
    // One lock for the subject's path and the decision, and for seeded
    // randomness given no fault.
    const subject, const d, const drawn = locked: {
        var held = f.acquire();
        defer held.deinit(f.base);
        const s = held.value();
        const subject = f.subjectOf(s, name, args, &path_buffer);
        const d = f.decideLocked(s, call, subject);
        if (comptime std.mem.eql(u8, name, "random")) if (d.fault == null and f.options.random_seed != null) {
            fillRandomLocked(s, args[0]);
            break :locked .{ subject, d, true };
        };
        break :locked .{ subject, d, false };
    };
    if (drawn) {
        f.record(d.step, .{ .call = call, .subject = subject });
        return;
    }
    var event: IoEvent = .{ .call = call, .subject = subject, .fault = if (d.fault) |x| x else null };
    const fault = f.prelude(d.fault, cancelation_point) catch |err| return f.unmade(name, args, d.step, &event, err);
    // What replaces the call.
    if (fault) |x| switch (x) {
        .fail => |err| return f.unmade(name, args, d.step, &event, err),
        .cancel => if (cancelation_point) {
            if (f.land()) return f.unmade(name, args, d.step, &event, error.Canceled);
            if (plansCancel(d.fault.?)) event.fault = null;
        },
        .stall => if (cancelation_point) return f.unmade(name, args, d.step, &event, f.stall()),
        .spurious_wake => if (comptime call == .futexWait or call == .futexWaitUncancelable) {
            f.record(d.step, event);
            return;
        },
        .fail_after, .short, .delay, .call, .crash => {},
    };
    // A cancel re-armed for this task lands where the base would deliver it.
    if (cancelation_point and f.rearmedLands()) return f.unmade(name, args, d.step, &event, error.Canceled);
    if (comptime call == .recancel) if (f.rearm()) {
        f.record(d.step, event);
        return;
    };
    // What changes the call.
    if (fault) |x| switch (x) {
        .short => |n| if (comptime cutsSlot(name)) {
            const result = f.cutSlot(name, args, n);
            event.outcome = outcomeOf(R, result);
            f.record(d.step, event);
            return result;
        },
        .fail_after => |err| if (comptime io_call.failSet(call) != null) {
            const result = f.forward(name, args);
            if (succeeded(R, result)) return f.failed(name, d.step, &event, err);
            event.outcome = outcomeOf(R, result);
            f.record(d.step, event);
            return result;
        },
        .fail, .cancel, .stall, .spurious_wake, .delay, .call, .crash => {},
    };
    if (comptime closes(name)) f.forget(name, args);
    if (comptime std.mem.eql(u8, name, "random") or std.mem.eql(u8, name, "randomSecure")) {
        if (f.options.random_seed != null) {
            f.fillRandom(args[0]);
            f.record(d.step, event);
            return;
        }
    }
    const result = f.forward(name, args);
    if (comptime opens(name)) f.remember(name, result, subject.path);
    event.outcome = outcomeOf(R, result);
    f.record(d.step, event);
    return result;
}

/// Fails slot `name` with `err` in place of the call, giving the caller what
/// the slot's own error path would have: a call that was not made still
/// keeps its contract. The fault is recorded first: what the owed part sets
/// off (a group's members canceled, their calls returning `Canceled`)
/// follows the fault, and its records come after the fault's, where the
/// determinism check excuses a call that was waiting when it fired.
fn unmade(f: *FaultIo, comptime name: []const u8, args: anytype, step: u64, event: *IoEvent, err: anyerror) Return(name) {
    event.outcome = .{ .err = err };
    f.record(step, event.*);
    f.owed(name, args);
    return answer(name, err);
}

/// What slot `name` owes its caller on every return, an error included, when
/// FaultIo answers in its place. `netLookup` closes `resolved` before it
/// returns, even on error (`HostName.lookup`), or a reader of the queue waits
/// forever. `groupAwait` returns, `Canceled` included, only once every task
/// of the group has run (`Group.await`): a cancel that reached the waiting
/// task goes to the members, and they are waited for. Every other slot owes
/// nothing on an error: a handle it would hand back is not made, a batch
/// stays the caller's to cancel (`Batch.cancel`), an out-buffer is not read
/// past an error, and the write-file slots' `ReadFailed` and `EndOfStream`,
/// answered by the file reader's own state, are never injected
/// (`io_call.canFail`).
fn owed(f: *FaultIo, comptime name: []const u8, args: anytype) void {
    if (comptime std.mem.eql(u8, name, "netLookup")) args[1].close(f.base);
    if (comptime std.mem.eql(u8, name, "groupAwait")) f.base.vtable.groupCancel(f.base.userdata, args[0], args[1]);
}

/// Records `err` as the outcome of slot `name` and returns it as the slot's
/// return type gives it.
fn failed(f: *FaultIo, comptime name: []const u8, step: u64, event: *IoEvent, err: anyerror) Return(name) {
    event.outcome = .{ .err = err };
    f.record(step, event.*);
    return answer(name, err);
}

/// `err` as slot `name`'s return type gives it.
fn answer(comptime name: []const u8, err: anyerror) Return(name) {
    if (comptime io_call.failSet(@field(IoCall, name))) |E| return failAs(Return(name), E, err);
    unreachable; // unreachable: only a call that can fail is failed, as setPlan and decide check
}

fn succeeded(comptime R: type, result: R) bool {
    return switch (@typeInfo(R)) {
        .error_union => if (result) |_| true else |_| false,
        else => true,
    };
}

/// `buffer` from the seeded source, eight bytes a draw.
fn fillRandom(f: *FaultIo, buffer: []u8) void {
    var held = f.acquire();
    defer held.deinit(f.base);
    fillRandomLocked(held.value(), buffer);
}

fn fillRandomLocked(s: *Locked, buffer: []u8) void {
    var rest = buffer;
    while (rest.len > 0) {
        const word: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, s.random.below(std.math.maxInt(u64))));
        const n = @min(rest.len, 8);
        @memcpy(rest[0..n], word[0..n]);
        rest = rest[n..];
    }
}

/// `err`, as the slot's return type gives it.
fn failAs(comptime R: type, comptime E: type, err: anyerror) R {
    if (E == anyerror) return err;
    const names = @typeInfo(E).error_set.error_names orelse return err;
    inline for (names) |n| {
        if (err == @field(anyerror, n)) return @field(E, n);
    }
    unreachable; // unreachable: setPlan and decide checked the error against the set
}

fn outcomeOf(comptime R: type, result: R) IoEvent.Outcome {
    switch (@typeInfo(R)) {
        .error_union => |u| {
            const value = result catch |err| return .{ .err = err };
            return .{ .ok = bytesOf(u.payload, value) };
        },
        .error_set => return .{ .err = result },
        else => return .{ .ok = bytesOf(R, result) },
    }
}

fn bytesOf(comptime T: type, value: T) u64 {
    if (T == usize) return value;
    if (T == Io.net.Stream.ReadResult) return value.data_len;
    return 0;
}

// Operations.

fn operate(f: *FaultIo, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    switch (operation) {
        inline else => |op, tag| {
            const call = comptime @field(IoCall, @tagName(tag));
            if (!f.watching.contains(call)) {
                _ = f.unwatched(call);
                return f.base.vtable.operate(f.base.userdata, operation);
            }
            return f.operateSlow(tag, op);
        },
    }
}

noinline fn operateSlow(f: *FaultIo, comptime tag: Io.Operation.Tag, op: @FieldType(Io.Operation, @tagName(tag))) Io.Cancelable!Io.Operation.Result {
    const call = comptime @field(IoCall, @tagName(tag));
    const op_type = @FieldType(Io.Operation, @tagName(tag));
    var event: IoEvent = .{ .call = call, .subject = .{ .handle = operationHandle(op_type, op) } };
    const d = locked: {
        var held = f.acquire();
        defer held.deinit(f.base);
        event.subject.path = f.pathOf(held.value(), event.subject.handle);
        break :locked f.decideLocked(held.value(), call, event.subject);
    };
    if (d.fault) |x| event.fault = x;
    const fault = f.prelude(d.fault, true) catch |err| return f.operationFailed(d.step, &event, err);
    if (fault) |x| switch (x) {
        .cancel => {
            if (f.land()) return f.operationFailed(d.step, &event, error.Canceled);
            if (plansCancel(d.fault.?)) event.fault = null;
        },
        .fail => |err| {
            event.outcome = .{ .err = err };
            f.record(d.step, event);
            return failedOperation(tag, err);
        },
        .stall => return f.operationFailed(d.step, &event, f.stall()),
        .fail_after, .short, .spurious_wake, .delay, .call, .crash => {},
    };
    if (f.rearmedLands()) return f.operationFailed(d.step, &event, error.Canceled);
    if (fault) |x| switch (x) {
        .short => |n| if (comptime shortOperation(tag)) {
            const result = f.shortOperate(tag, op, n) catch |err| return f.operationFailed(d.step, &event, err);
            event.outcome = operationOutcome(tag, result);
            f.record(d.step, event);
            return result;
        },
        .fail_after => |err| {
            const result = f.base.vtable.operate(f.base.userdata, @unionInit(Io.Operation, @tagName(tag), op)) catch |e| return f.operationFailed(d.step, &event, e);
            event.outcome = operationOutcome(tag, result);
            if (event.outcome == .ok) {
                event.outcome = .{ .err = err };
                f.record(d.step, event);
                return failedOperation(tag, err);
            }
            f.record(d.step, event);
            return result;
        },
        .fail, .cancel, .stall, .spurious_wake, .delay, .call, .crash => {},
    };
    const result = f.base.vtable.operate(f.base.userdata, @unionInit(Io.Operation, @tagName(tag), op)) catch |err| {
        return f.operationFailed(d.step, &event, err);
    };
    event.outcome = operationOutcome(tag, result);
    f.record(d.step, event);
    return result;
}

/// An operation that did not happen: `operate`'s own `error.Canceled`.
fn operationFailed(f: *FaultIo, step: u64, event: *IoEvent, err: Io.Cancelable) Io.Cancelable {
    event.outcome = .{ .err = err };
    f.record(step, event.*);
    return err;
}

fn operationHandle(comptime Op: type, op: Op) i64 {
    if (Op == noreturn) return -1;
    if (@hasField(Op, "file")) return handleId(op.file.handle);
    if (@hasField(Op, "socket_handle")) return handleId(op.socket_handle);
    return -1;
}

/// An operation's result carrying `err`.
fn failedOperation(comptime tag: Io.Operation.Tag, err: anyerror) Io.Operation.Result {
    const result_type = @FieldType(Io.Operation.Result, @tagName(tag));
    switch (@typeInfo(result_type)) {
        .error_union => |u| return @unionInit(Io.Operation.Result, @tagName(tag), failAs(result_type, u.error_set, err)),
        .@"struct" => |s| {
            if (s.field_types.len == 2 and comptime std.mem.eql(u8, s.field_names[0], "0")) switch (@typeInfo(s.field_types[0])) {
                .optional => |o| if (@typeInfo(o.child) == .error_set) {
                    return @unionInit(Io.Operation.Result, @tagName(tag), .{ failAs(o.child, o.child, err), 0 });
                },
                else => {},
            };
            unreachable; // unreachable: decide checked the error against the operation's set
        },
        else => unreachable, // unreachable: decide checked the error against the operation's set
    }
}

fn operationOutcome(comptime tag: Io.Operation.Tag, result: Io.Operation.Result) IoEvent.Outcome {
    const value = @field(result, @tagName(tag));
    const R = @TypeOf(value);
    switch (@typeInfo(R)) {
        .error_union => |u| {
            const ok = value catch |err| return .{ .err = err };
            return .{ .ok = bytesOf(u.payload, ok) };
        },
        .@"struct" => |s| {
            if (s.field_types.len == 2 and comptime std.mem.eql(u8, s.field_names[0], "0") and s.field_types[1] == usize) {
                if (@typeInfo(s.field_types[0]) == .optional) {
                    if (value[0]) |err| return .{ .err = err };
                }
                return .{ .ok = value[1] };
            }
            return .{ .ok = 0 };
        },
        else => return .{ .ok = 0 },
    }
}

// Cancels.

/// A task holding a cancel this `FaultIo` landed, and whether `recancel`
/// re-armed it.
/// A cancel landed on `task`; null when the task has ended, the entry free
/// for another.
const Held = struct { task: ?u64, rearmed: bool = false };

/// Whether `name` starts a task.
fn spawns(comptime name: []const u8) bool {
    for ([_][]const u8{ "async", "concurrent", "groupAsync", "groupConcurrent" }) |slot| if (std.mem.eql(u8, name, slot)) return true;
    return false;
}

/// Starts a task that leaves nothing of its own with its thread. The base's
/// next task there is another, and a base clears its own cancelation then.
/// Only where a task is its thread; a base that names its tasks never gives
/// two one name.
fn spawn(f: *FaultIo, comptime name: []const u8, args: anytype) Return(name) {
    const context_at = comptime if (std.mem.startsWith(u8, name, "group")) 1 else 2;
    const context: []const u8 = args[context_at];
    const alignment: std.mem.Alignment = args[context_at + 1];
    const Start = @TypeOf(args[args.len - 1]);
    const Header = struct {
        f: *FaultIo,
        start: Start,
        offset: usize,
        call: u64,

        fn parts(raw: *const anyopaque) struct { *const @This(), *const anyopaque } {
            const h: *const @This() = @ptrCast(@alignCast(raw)); // safe: `spawn` gave the base a header, at its alignment, ahead of the context
            const bytes: [*]const u8 = @ptrCast(raw);
            return .{ h, bytes + h.offset };
        }
        fn run(raw: *const anyopaque) void {
            const h, const own = parts(raw);
            const own_task = !h.f.startsInline(h.call);
            defer if (own_task) h.f.ended();
            h.start(own);
        }
        fn runInto(raw: *const anyopaque, result: *anyopaque) void {
            const h, const own = parts(raw);
            const own_task = !h.f.startsInline(h.call);
            defer if (own_task) h.f.ended();
            h.start(own, result);
        }
    };
    const whole = alignment.max(.of(Header));
    const offset = alignment.forward(@sizeOf(Header));
    // The base copies the context before it returns, so this is its only
    // use. A context with no room here takes the heap's, and one with none
    // there either starts as it is.
    var room: [1024]u8 align(16) = undefined;
    const len = offset + context.len;
    var held: ?[]u8 = null;
    const call = begin: {
        var lock = f.acquire();
        defer lock.deinit(f.base);
        const s = lock.value();
        s.starts.ensureUnusedCapacity(f.gpa, 1) catch break :begin null;
        if (len > room.len or whole.compare(.gt, .@"16")) held = (f.gpa.rawAlloc(len, whole, @returnAddress()) orelse break :begin null)[0..len];
        s.started += 1;
        s.starts.appendAssumeCapacity(.{ .call = s.started, .thread = threadOf(f.base) });
        break :begin s.started;
    } orelse return @call(.auto, @field(f.base.vtable, name), .{f.base.userdata} ++ args);
    defer {
        var lock = f.acquire();
        defer lock.deinit(f.base);
        const starts = &lock.value().starts;
        for (starts.items, 0..) |s, i| if (s.call == call) {
            _ = starts.swapRemove(i);
            break;
        };
        if (held) |bytes| f.gpa.rawFree(bytes, whole, @returnAddress());
    }
    const bytes = held orelse room[0..len];
    const header: *Header = @ptrCast(@alignCast(bytes.ptr)); // safe: both places are aligned for a header
    header.* = .{ .f = f, .start = args[args.len - 1], .offset = offset, .call = call };
    @memcpy(bytes[offset..], context);
    var own = args;
    own[context_at] = bytes;
    own[context_at + 1] = whole;
    own[args.len - 1] = if (comptime context_at == 1) Header.run else Header.runInto;
    return @call(.auto, @field(f.base.vtable, name), .{f.base.userdata} ++ own);
}

/// Whether the task that starts now, asked for by `call`, runs at once and
/// as part of the task that asked for it: on its thread, the base not yet
/// back from the call.
fn startsInline(f: *FaultIo, call: u64) bool {
    var held = f.acquire();
    defer held.deinit(f.base);
    for (held.value().starts.items) |s| if (s.call == call) return s.thread == threadOf(f.base);
    return false;
}

/// The calling task ends: a cancel it held or re-armed, and the protection
/// it set, end with it.
fn ended(f: *FaultIo) void {
    const task = f.tasks.id(f.base);
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    _ = s.protections.remove(task);
    for (s.cancels.items) |*h| if (h.task == task) {
        const rearmed = h.rearmed;
        h.* = .{ .task = null };
        if (rearmed) f.disarmOne(s);
    };
}

/// How a `FaultIo` sees the calling task.
pub const Tasks = struct {
    /// Internal: installed only by a Sim with an Fs.
    on_crash: ?*const fn (base: Io) void = null,
    /// Which task is calling: its thread, by default.
    id: *const fn (base: Io) u64 = threadOf,
    /// Whether the calling task's cancel protection is blocked: asked of
    /// the base, by default, and put back as it was.
    blocked: *const fn (base: Io) bool = askBase,
    /// Sets the calling task's cancel protection around this `FaultIo`'s
    /// own bookkeeping and returns what it was: through the base, by
    /// default. A base that knows its tasks sets it in place, where a call
    /// through it would be one of the task's own.
    protect: *const fn (base: Io, new: Io.CancelProtection) Io.CancelProtection = protectOnBase,
};

fn protectOnBase(base: Io, new: Io.CancelProtection) Io.CancelProtection {
    if (!cancelable(base)) return .unblocked;
    return base.vtable.swapCancelProtection(base.userdata, new);
}

/// Whether the base has cancelation at all. std's `Io.failing` has none: its
/// `swapCancelProtection` and `checkCancel` are unreachable, so no cancel of
/// its can be pending, and there is no protection to set or to ask.
fn cancelable(base: Io) bool {
    return base.vtable.swapCancelProtection != &Io.unreachableSwapCancelProtection;
}

fn threadOf(_: Io) u64 {
    return std.Thread.getCurrentId();
}

/// A simulation's calling task. Asked of it at each call: `io` is all these
/// are given, and what wraps the simulation may be any `Io`.
fn simulatedTask(base: Io) u64 {
    const s = asking.ask(base).?; // safe: `init` found one beneath this base
    return s.task(s.context);
}

fn simulatedBlocked(base: Io) bool {
    const s = asking.ask(base).?; // safe: `init` found one beneath this base
    return s.blocked(s.context);
}

/// Nothing to set around the bookkeeping: a simulated task's cancel is the
/// simulation's, which no allocator's stack capture reaches (std's unwinder
/// waits on its debug `Io`).
fn leaveProtection(_: Io, _: Io.CancelProtection) Io.CancelProtection {
    return .unblocked;
}

fn askBase(base: Io) bool {
    if (!cancelable(base)) return false;
    const was = base.vtable.swapCancelProtection(base.userdata, .blocked);
    _ = base.vtable.swapCancelProtection(base.userdata, was);
    return was == .blocked;
}

/// Lands a planned cancel on the calling task, unless its protection is
/// blocked or the cancel is another's (`claimCancels`), and holds it for
/// `recancel`. Returns whether it landed.
fn land(f: *FaultIo) bool {
    const task = f.tasks.id(f.base);
    if (f.carry(task)) return false;
    if (f.tasks.blocked(f.base)) return false;
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    if (blockedHereLocked(s, task)) return false;
    for (s.cancels.items) |*h| if (h.task == task) {
        if (h.rearmed) {
            h.rearmed = false;
            f.disarmOne(s);
        }
        return true;
    };
    for (s.cancels.items) |*h| if (h.task == null) {
        h.* = .{ .task = task };
        return true;
    };
    // A cancel that could not be held could not be re-armed: it does not land.
    s.cancels.append(f.gpa, .{ .task = task }) catch {
        f.notMade();
        return false;
    };
    if (s.cancels.items.len == 1) f.watch(s);
    return true;
}

/// At `recancel`: re-arms the cancel the calling task holds from this
/// `FaultIo`. Returns false when it holds none, and the base's is the one
/// to re-arm.
fn rearm(f: *FaultIo) bool {
    const task = f.tasks.id(f.base);
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    for (s.cancels.items) |*h| if (h.task == task and !h.rearmed) {
        h.rearmed = true;
        if (f.rearmed.fetchAddWrapping(.fromRaw(1), .monotonic).eql(.fromRaw(0))) f.watch(s);
        return true;
    };
    return false;
}

/// One re-armed cancel fewer: the last one stops watching every
/// cancelation point. Under the lock.
fn disarmOne(f: *FaultIo, s: *const Locked) void {
    if (f.rearmed.fetchSubWrapping(.fromRaw(1), .monotonic).eql(.fromRaw(1))) f.watch(s);
}

/// At a cancelation point: whether the calling task's re-armed cancel
/// lands here, unless its protection is blocked.
fn rearmedLands(f: *FaultIo) bool {
    if (f.rearmed.load(.monotonic).eql(.fromRaw(0))) return false;
    const task = f.tasks.id(f.base);
    const index = index: {
        var held = f.acquire();
        defer held.deinit(f.base);
        for (held.value().cancels.items, 0..) |h, i| if (h.task == task and h.rearmed) break :index i;
        return false;
    };
    if (f.tasks.blocked(f.base)) return false;
    // Only the task itself changes its entry, its end included, and entries
    // are never removed, so its index still holds it.
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    if (blockedHereLocked(s, task)) return false;
    s.cancels.items[index].rearmed = false;
    f.disarmOne(s);
    if (s.carried == .waiting and s.claimed_by == task) s.carried = .landed;
    return true;
}

/// What became of a cancel planned at a call another task made, for the task
/// that claimed it.
pub const Carried = enum {
    /// None was.
    none,
    /// The task has met no cancelation point since.
    waiting,
    /// It landed on the task.
    landed,
};

/// Internal: from here on a planned cancel is the calling task's. A call
/// another task makes where one is planned is made, and the cancel lands on
/// this task at its next cancelation point: what cancels an operation cancels
/// the task that runs it, and never a helper that task started, which would
/// tell its caller of a cancel nobody asked for. Until `releaseCancels`.
pub fn claimCancels(f: *FaultIo) void {
    const task = f.tasks.id(f.base);
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    s.claimed_by = task;
    s.carried = .none;
}

/// Internal: ends `claimCancels`, and calls off a cancel that has not landed.
/// Returns what became of one planned at another task's call.
pub fn releaseCancels(f: *FaultIo) Carried {
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    const task = s.claimed_by orelse return .none;
    const carried = s.carried;
    s.claimed_by = null;
    s.carried = .none;
    if (carried == .waiting) for (s.cancels.items) |*h| if (h.task == task and h.rearmed) {
        h.* = .{ .task = null };
        f.disarmOne(s);
    };
    return carried;
}

/// Whether a cancel planned at a call of `task`'s is another's, who claimed
/// it: then it waits for that one as a re-armed cancel does.
fn carry(f: *FaultIo, task: u64) bool {
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    const to = s.claimed_by orelse return false;
    if (to == task) return false;
    const entry = for (s.cancels.items) |*h| {
        if (h.task == to) break h;
    } else for (s.cancels.items) |*h| {
        if (h.task == null) break h;
    } else room: {
        s.cancels.append(f.gpa, .{ .task = null }) catch {
            f.notMade();
            return true;
        };
        break :room &s.cancels.items[s.cancels.items.len - 1];
    };
    const armed = entry.task == to and entry.rearmed;
    entry.* = .{ .task = to, .rearmed = true };
    if (!armed) _ = f.rearmed.fetchAddWrapping(.fromRaw(1), .monotonic);
    s.carried = .waiting;
    f.watch(s);
    return true;
}

/// Internal: takes the cancel the calling task re-armed here, if it did, as
/// a cancelation point would, with no call and no step.
pub fn takeRearmed(f: *FaultIo) void {
    _ = f.rearmedLands();
}

/// A stalled call's wait: on the base, until a cancel ends it.
fn stall(f: *FaultIo) Io.Cancelable {
    if (f.rearmedLands()) return error.Canceled;
    const never: aegis.Atomic(enum(u32) { never }) = .init(.never);
    while (true) never.wait(f.base, .never) catch return error.Canceled;
}

// Batches.

/// How many batches keep their state once canceled, so that one made again
/// at the same place finds its own.
const kept_batches = 16;

/// What `FaultIo` knows of one batch: per operation, by its index in the
/// batch's storage, what an await's decision left to do to it.
///
/// An operation is decided by the first await that finds it submitted. One
/// that an await leaves submitted is put among the batch's pending ones
/// until the next (`hold`, `restore`), as a base keeps what it has begun, so
/// whatever is submitted when an await starts has not been decided. An
/// address cannot tell: a batch given up without a cancel, as std's
/// `operateTimeout` gives up its own when its time runs out, leaves its
/// place to the next one.
///
/// Only the task using a batch reads or changes its state, as only one
/// task uses a batch at a time. A state is never freed before the
/// `FaultIo`: one its batch no longer needs is kept for another, so a task
/// that finds it through `last` may read which batch it is for at any time.
const Batched = struct {
    /// The batch it is for, null while it is spare. Set under the lock.
    batch: aegis.Atomic(?*Io.Batch) = .init(null),
    storage: []Io.Operation.Storage,
    ops: []Op,
    /// A short operation's cut buffers, alive until it completes: made the
    /// first time an index is cut, and kept with the state.
    cuts: []?*Buffers,

    const Op = struct {
        /// Kept from the base until the batch is canceled.
        stalled: bool = false,
        /// A lost answer, given when the operation completes.
        after: ?anyerror = null,
        /// The operation itself, while it waits between two awaits.
        held: ?Io.Operation = null,
        /// Its step, its path and what the plan gave it.
        step: u64 = 0,
        path: ?[]const u8 = null,
        fault: ?IoFault = null,
        /// Submitted when the base's wait began, and what was after it then.
        submitted: bool = false,
        next: Io.Operation.OptionalIndex = .none,
    };

    const Buffers = union { reads: [max_vectors][]u8, writes: [max_vectors][]const u8 };

    fn fits(state: *const Batched, b: *Io.Batch) bool {
        return state.storage.ptr == b.storage.ptr and state.ops.len == b.storage.len;
    }

    /// Takes the state for `b`, every operation undecided.
    fn adopt(state: *Batched, b: *Io.Batch) void {
        state.storage = b.storage;
        @memset(state.ops, .{});
        state.batch.store(b, .release);
    }

    fn destroy(state: *Batched, gpa: Allocator) void {
        for (state.cuts) |cut| if (cut) |buffers| gpa.destroy(buffers);
        gpa.free(state.cuts);
        gpa.free(state.ops);
        gpa.destroy(state);
    }
};

/// The state of `b`, made on its first await when `make` says so; null
/// when it cannot be had, and the batch's operations then reach the base
/// undecided. The state the last lookup found is had without the lock.
fn batchOf(f: *FaultIo, b: *Io.Batch, make: bool) ?*Batched {
    if (f.last_batch.load(.acquire)) |last| {
        // `last` may be another task's batch's, or spare; it is this
        // batch's only if it says so, and then only this task changes it.
        if (last.batch.load(.acquire) == b and last.fits(b)) return last;
    }
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    const state = (if (make) f.batchEntry(s, b) else s.batches.get(b)) orelse return null;
    // Without `make` it may be the state of another batch that was here.
    if (!state.fits(b)) return null;
    f.last_batch.store(state, .release);
    return state;
}

/// Under the lock.
fn batchEntry(f: *FaultIo, s: *Locked, b: *Io.Batch) ?*Batched {
    const entry = s.batches.getOrPut(f.gpa, b) catch {
        f.notMade();
        return null;
    };
    if (entry.found_existing) {
        const state = entry.value_ptr.*;
        if (state.fits(b)) return state;
        // Another batch where one that was never canceled was.
        f.retire(s, state);
        const replacement = f.spareFor(s, b) orelse {
            s.batches.removeByPtr(entry.key_ptr);
            f.countBatches(s);
            return null;
        };
        replacement.adopt(b);
        entry.value_ptr.* = replacement;
        return replacement;
    }
    const state = f.spareFor(s, b) orelse {
        s.batches.removeByPtr(entry.key_ptr);
        return null;
    };
    state.adopt(b);
    entry.value_ptr.* = state;
    f.countBatches(s);
    return state;
}

/// Publishes how many batches have a state. Under the lock.
fn countBatches(f: *FaultIo, s: *const Locked) void {
    f.batch_count.store(.fromRaw(s.batches.count()), .monotonic);
}

/// A spare state that fits `b`, or a new one. Under the lock.
fn spareFor(f: *FaultIo, s: *Locked, b: *Io.Batch) ?*Batched {
    for (s.spare_batches.items, 0..) |spare, i| {
        if (spare.ops.len == b.storage.len) return s.spare_batches.swapRemove(i);
    }
    // A state cannot be freed while the `FaultIo` lives, so there is room
    // for every one among the spares before it is made.
    s.spare_batches.ensureTotalCapacity(f.gpa, s.batch_states + 1) catch {
        f.notMade();
        return null;
    };
    const state = f.gpa.create(Batched) catch {
        f.notMade();
        return null;
    };
    const ops = f.gpa.alloc(Batched.Op, b.storage.len) catch {
        f.gpa.destroy(state);
        f.notMade();
        return null;
    };
    const cuts = f.gpa.alloc(?*Batched.Buffers, b.storage.len) catch {
        f.gpa.free(ops);
        f.gpa.destroy(state);
        f.notMade();
        return null;
    };
    @memset(cuts, null);
    state.* = .{ .storage = b.storage, .ops = ops, .cuts = cuts };
    s.batch_states += 1;
    return state;
}

/// Puts a state no batch needs among the spares. Under the lock.
fn retire(f: *FaultIo, s: *Locked, state: *Batched) void {
    state.batch.store(null, .release);
    if (f.last_batch.load(.monotonic) == state) f.last_batch.store(null, .release);
    // Room was made for every state when it was made.
    s.spare_batches.appendAssumeCapacity(state);
}

fn AwaitError(comptime concurrent: bool) type {
    return if (concurrent) Io.Batch.AwaitConcurrentError else Io.Cancelable;
}

/// An await: each operation the batch holds that no await has seen is a
/// call, decided in submission order; then the await, itself a call,
/// waits on the base for what the base may complete. A cancel that lands on
/// an operation is the await's, whatever was planned for the await itself.
fn batchAwait(f: *FaultIo, comptime concurrent: bool, b: *Io.Batch, timeout: Io.Timeout) AwaitError(concurrent)!void {
    const call: IoCall = if (concurrent) .batchAwaitConcurrent else .batchAwaitAsync;
    const state = f.batchOf(b, true);
    defer if (state) |s| hold(b, s);
    const work = if (state) |s| f.takeOperations(b, s) else false;
    const d: Decision = if (f.watching.contains(call)) f.decide(call, .{}) else .{ .step = f.unwatched(call), .fault = null };
    var event: IoEvent = .{ .call = call, .fault = if (d.fault) |x| x else null };
    if (work and f.applyOperations(b, state.?)) {
        if (d.fault) |x| if (!plansCancel(x)) {
            event.fault = null;
        };
        return f.awaitFailed(concurrent, d.step, &event, error.Canceled);
    }
    const fault = f.prelude(d.fault, true) catch |err| return f.awaitFailed(concurrent, d.step, &event, err);
    if (fault) |x| switch (x) {
        .fail => |err| return f.awaitFailed(concurrent, d.step, &event, err),
        .cancel => {
            if (f.land()) return f.awaitFailed(concurrent, d.step, &event, error.Canceled);
            if (plansCancel(d.fault.?)) event.fault = null;
        },
        .stall => return f.awaitFailed(concurrent, d.step, &event, f.stall()),
        .fail_after, .short, .spurious_wake, .delay, .call, .crash => {},
    };
    if (f.rearmedLands()) return f.awaitFailed(concurrent, d.step, &event, error.Canceled);
    if (state) |s| restore(b, s);
    const result = f.awaitBase(concurrent, b, state, timeout);
    if (state) |s| finished(b, s);
    if (result) |_| {
        // What completed stays in the batch, for `next` to give.
        if (fault) |x| if (x == .fail_after) return f.awaitFailed(concurrent, d.step, &event, x.fail_after);
    } else |err| event.outcome = .{ .err = err };
    f.record(d.step, event);
    return result;
}

fn awaitFailed(f: *FaultIo, comptime concurrent: bool, step: u64, event: *IoEvent, err: anyerror) AwaitError(concurrent) {
    event.outcome = .{ .err = err };
    f.record(step, event.*);
    const E = AwaitError(concurrent);
    return failAs(E, E, err);
}

/// Counts, steps and decides each submitted operation, as if it were
/// operated alone: none has been decided, since `hold` leaves none
/// submitted that was. Returns whether any of them needs
/// `applyOperations`: a fault, or a record to make.
fn takeOperations(f: *FaultIo, b: *Io.Batch, state: *Batched) bool {
    var work = false;
    var index = b.submitted.head;
    while (index != .none) {
        const i = index.toIndex();
        const submission = &b.storage[i].submission;
        index = submission.node.next;
        const op = &state.ops[i];
        switch (submission.operation) {
            inline else => |o, tag| {
                const call = comptime @field(IoCall, @tagName(tag));
                op.* = .{};
                if (f.watching.contains(call)) {
                    const handle = operationHandle(@TypeOf(o), o);
                    var held = f.acquire();
                    defer held.deinit(f.base);
                    op.path = f.pathOf(held.value(), handle);
                    const d = f.decideLocked(held.value(), call, .{ .handle = handle, .path = op.path });
                    op.step = d.step;
                    op.fault = d.fault;
                    work = true;
                } else op.step = f.unwatched(call);
            },
        }
    }
    return work;
}

/// What this await's decisions do to its operations, and their records. A
/// failure or a short read of nothing completes an operation here;
/// anything else leaves it for the base, or keeps it from the base.
/// Returns whether a cancel planned on one landed: on the await, since a
/// batched operation has no `Canceled` of its own.
fn applyOperations(f: *FaultIo, b: *Io.Batch, state: *Batched) bool {
    var lands = false;
    var previous: Io.Operation.OptionalIndex = .none;
    var index = b.submitted.head;
    while (index != .none) {
        const i = index.toIndex();
        const next = b.storage[i].submission.node.next;
        switch (f.applyOperation(&b.storage[i], &state.ops[i], &state.cuts[i])) {
            .submitted => previous = index,
            .cancel => {
                lands = true;
                previous = index;
            },
            .completed => |result| {
                unlinkSubmitted(b, previous, index);
                appendCompleted(b, index, result);
            },
        }
        index = next;
    }
    return lands;
}

const Applied = union(enum) { submitted, cancel, completed: Io.Operation.Result };

fn applyOperation(f: *FaultIo, storage: *Io.Operation.Storage, op: *Batched.Op, cut: *?*Batched.Buffers) Applied {
    switch (storage.submission.operation) {
        inline else => |o, tag| {
            const call = comptime @field(IoCall, @tagName(tag));
            var event: IoEvent = .{
                .call = call,
                .subject = .{ .handle = operationHandle(@TypeOf(o), o), .path = op.path },
                .fault = if (op.fault) |x| x else null,
            };
            defer f.record(op.step, event);
            const fault = f.preludeAnywhere(op.fault) orelse return .submitted;
            switch (fault) {
                .cancel => {
                    if (f.land()) return .cancel;
                    if (plansCancel(op.fault.?)) event.fault = null;
                },
                .fail => |err| {
                    event.outcome = .{ .err = err };
                    return .{ .completed = failedOperation(tag, err) };
                },
                .fail_after => |err| op.after = err,
                .stall => op.stalled = true,
                .short => |n| if (comptime shortOperation(tag)) {
                    if (n == 0) return .{ .completed = noProgress(tag) };
                    const buffers = cut.* orelse made: {
                        // A cut that cannot be held is not made: the
                        // operation moves what it would have.
                        const made = f.gpa.create(Batched.Buffers) catch {
                            f.notMade();
                            return .submitted;
                        };
                        cut.* = made;
                        break :made made;
                    };
                    storage.submission.operation = cutOperation(tag, o, n, buffers);
                },
                .spurious_wake, .delay, .call, .crash => {},
            }
            return .submitted;
        },
    }
}

/// The wait itself. Stalled operations are kept from the base and put
/// back after; an await with nothing the base could complete waits out its
/// timeout, or until canceled, as an await on silent operations does.
fn awaitBase(f: *FaultIo, comptime concurrent: bool, b: *Io.Batch, state: ?*Batched, timeout: Io.Timeout) AwaitError(concurrent)!void {
    var kept: Io.Operation.List = .empty;
    if (state) |s| keepStalled(b, s, &kept);
    defer putBack(b, &kept);
    const completed = b.completed.head != .none;
    // A base may keep what it has begun as pending, where others leave it
    // submitted.
    if (b.submitted.head == .none and b.pending.head == .none and kept.head != .none) {
        if (completed) return;
        if (!concurrent or timeout == .none) return f.stall();
        try f.base.vtable.sleep(f.base.userdata, timeout);
        return error.Timeout;
    }
    if (!concurrent) {
        // What a fault completed is enough; the rest waits for the next
        // await.
        if (completed) return;
        return f.base.vtable.batchAwaitAsync(f.base.userdata, b);
    }
    if (completed) {
        f.baseConcurrent(b, state, .{ .duration = .{ .raw = .zero, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            else => return err,
        };
        return;
    }
    return f.baseConcurrent(b, state, timeout);
}

/// The base's `batchAwaitConcurrent`. std's Threaded completes a datagram
/// sent or received without a wait and leaves it named by the batch's
/// submissions, so what is submitted after is read from what was before.
fn baseConcurrent(f: *FaultIo, b: *Io.Batch, state: ?*Batched, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const s = state orelse return f.base.vtable.batchAwaitConcurrent(f.base.userdata, b, timeout);
    const first = b.submitted.head;
    var index = first;
    while (index != .none) {
        const op = &s.ops[index.toIndex()];
        op.submitted = true;
        op.next = b.storage[index.toIndex()].submission.node.next;
        index = op.next;
    }
    defer keepSubmitted(b, s, first);
    return f.base.vtable.batchAwaitConcurrent(f.base.userdata, b, timeout);
}

/// Makes the batch's submissions those of the ones from `first` on that the
/// base neither completed, nor keeps as pending, nor let go, in their order.
/// std's Threaded on Windows lets an operation go when it cannot wait for it
/// (`error.ConcurrencyUnavailable`), and leaves it named as submitted.
fn keepSubmitted(b: *Io.Batch, state: *Batched, first: Io.Operation.OptionalIndex) void {
    var completed = b.completed.head;
    while (completed != .none) : (completed = b.storage[completed.toIndex()].completion.node.next) state.ops[completed.toIndex()].submitted = false;
    var pending = b.pending.head;
    while (pending != .none) : (pending = b.storage[pending.toIndex()].pending.node.next) state.ops[pending.toIndex()].submitted = false;
    var unused = b.unused.head;
    while (unused != .none) : (unused = b.storage[unused.toIndex()].unused.next) state.ops[unused.toIndex()].submitted = false;
    b.submitted = .empty;
    var index = first;
    while (index != .none) : (index = state.ops[index.toIndex()].next) {
        const op = &state.ops[index.toIndex()];
        if (!op.submitted) continue;
        op.submitted = false;
        b.storage[index.toIndex()].submission.node.next = .none;
        switch (b.submitted.tail) {
            .none => b.submitted.head = index,
            else => |tail| b.storage[tail.toIndex()].submission.node.next = index,
        }
        b.submitted.tail = index;
    }
}

/// Puts what an await leaves submitted among the batch's pending
/// operations, where the next await finds it decided.
fn hold(b: *Io.Batch, state: *Batched) void {
    var index = b.submitted.head;
    while (index != .none) {
        const storage = &b.storage[index.toIndex()];
        const submission = storage.submission;
        state.ops[index.toIndex()].held = submission.operation;
        const last = b.pending.tail;
        storage.* = .{ .pending = .{ .node = .{ .prev = last, .next = .none }, .tag = submission.operation, .userdata = undefined } };
        switch (last) {
            .none => b.pending.head = index,
            else => b.storage[last.toIndex()].pending.node.next = index,
        }
        b.pending.tail = index;
        index = submission.node.next;
    }
    b.submitted = .empty;
}

/// Submits again, ahead of what is submitted now, what `hold` put among the
/// pending operations.
fn restore(b: *Io.Batch, state: *Batched) void {
    var held = takeHeld(b, state);
    putBack(b, &held);
}

/// Takes what `hold` put among the pending operations off them, as
/// submissions in their order. The others there are the base's.
fn takeHeld(b: *Io.Batch, state: *Batched) Io.Operation.List {
    var taken: Io.Operation.List = .empty;
    var index = b.pending.head;
    while (index != .none) {
        const storage = &b.storage[index.toIndex()];
        const node = storage.pending.node;
        const op = &state.ops[index.toIndex()];
        if (op.held) |operation| {
            op.held = null;
            switch (node.prev) {
                .none => b.pending.head = node.next,
                else => |prev| b.storage[prev.toIndex()].pending.node.next = node.next,
            }
            switch (node.next) {
                .none => b.pending.tail = node.prev,
                else => |next| b.storage[next.toIndex()].pending.node.prev = node.prev,
            }
            storage.* = .{ .submission = .{ .node = .{ .next = .none }, .operation = operation } };
            switch (taken.tail) {
                .none => taken.head = index,
                else => |tail| b.storage[tail.toIndex()].submission.node.next = index,
            }
            taken.tail = index;
        }
        index = node.next;
    }
    return taken;
}

/// The completions, each given what its decision left for it.
fn finished(b: *Io.Batch, state: *Batched) void {
    var index = b.completed.head;
    while (index != .none) {
        const i = index.toIndex();
        const completion = &b.storage[i].completion;
        const op = &state.ops[i];
        if (op.after) |err| completion.result = lostAnswer(completion.result, err);
        op.* = .{};
        index = completion.node.next;
    }
}

/// Calls off what `hold` kept, as `Io.Batch.cancel` does what is submitted.
fn callOff(b: *Io.Batch, state: *Batched) void {
    var index = takeHeld(b, state).head;
    while (index != .none) {
        const storage = &b.storage[index.toIndex()];
        const next = storage.submission.node.next;
        const last = b.unused.tail;
        storage.* = .{ .unused = .{ .prev = last, .next = .none } };
        switch (last) {
            .none => b.unused.head = index,
            else => b.storage[last.toIndex()].unused.next = index,
        }
        b.unused.tail = index;
        index = next;
    }
}

/// A batch's cancel, a call of its own; then the lost answers of what
/// completed meanwhile.
fn batchCancel(f: *FaultIo, b: *Io.Batch) void {
    const state = if (f.batch_count.load(.monotonic).eql(.fromRaw(0))) null else f.batchOf(b, false);
    if (state) |s| callOff(b, s);
    if (!f.watching.contains(.batchCancel)) {
        _ = f.unwatched(.batchCancel);
        f.base.vtable.batchCancel(f.base.userdata, b);
    } else {
        const d = f.decide(.batchCancel, .{});
        _ = f.preludeAnywhere(d.fault);
        f.base.vtable.batchCancel(f.base.userdata, b);
        f.record(d.step, .{ .call = .batchCancel, .fault = if (d.fault) |x| x else null });
    }
    // What completed while it was called off may owe a lost answer.
    finished(b, state orelse return);
    // Past the states kept, the batch's goes now: it may be gone for good.
    if (f.batch_count.load(.monotonic).compare(.fromRaw(kept_batches)) != .gt) return;
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    if (s.batches.fetchRemove(b)) |entry| f.retire(s, entry.value);
    f.countBatches(s);
}

fn lostAnswer(result: Io.Operation.Result, err: anyerror) Io.Operation.Result {
    switch (result) {
        inline else => |_, tag| {
            if (operationOutcome(tag, result) == .ok) return failedOperation(tag, err);
            return result;
        },
    }
}

fn unlinkSubmitted(b: *Io.Batch, previous: Io.Operation.OptionalIndex, index: Io.Operation.OptionalIndex) void {
    const next = b.storage[index.toIndex()].submission.node.next;
    switch (previous) {
        .none => b.submitted.head = next,
        else => b.storage[previous.toIndex()].submission.node.next = next,
    }
    if (b.submitted.tail == index) b.submitted.tail = previous;
}

fn appendCompleted(b: *Io.Batch, index: Io.Operation.OptionalIndex, result: Io.Operation.Result) void {
    switch (b.completed.tail) {
        .none => b.completed.head = index,
        else => |tail| b.storage[tail.toIndex()].completion.node.next = index,
    }
    b.storage[index.toIndex()] = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
    b.completed.tail = index;
}

/// Moves the stalled operations out of the submitted list into `kept`, in
/// order.
fn keepStalled(b: *Io.Batch, state: *Batched, kept: *Io.Operation.List) void {
    var previous: Io.Operation.OptionalIndex = .none;
    var index = b.submitted.head;
    while (index != .none) {
        const next = b.storage[index.toIndex()].submission.node.next;
        if (state.ops[index.toIndex()].stalled) {
            unlinkSubmitted(b, previous, index);
            b.storage[index.toIndex()].submission.node.next = .none;
            switch (kept.tail) {
                .none => kept.head = index,
                else => |tail| b.storage[tail.toIndex()].submission.node.next = index,
            }
            kept.tail = index;
        } else previous = index;
        index = next;
    }
}

/// Puts the kept operations back at the head of the submitted list.
fn putBack(b: *Io.Batch, kept: *Io.Operation.List) void {
    if (kept.head == .none) return;
    b.storage[kept.tail.toIndex()].submission.node.next = b.submitted.head;
    if (b.submitted.head == .none) b.submitted.tail = kept.tail;
    b.submitted.head = kept.head;
}

// Short reads and writes.

/// The most buffers a short call passes on; past them it moves less,
/// which a short call may.
const max_vectors = 16;

fn cutsSlot(comptime name: []const u8) bool {
    inline for (.{ "fileReadPositional", "fileWritePositional", "fileWriteFileStreaming", "fileWriteFilePositional", "netWriteFile" }) |n| {
        if (comptime std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn shortOperation(comptime tag: Io.Operation.Tag) bool {
    return switch (tag) {
        .file_read_streaming, .file_write_streaming, .net_read, .net_write => true,
        else => false,
    };
}

fn cutSlot(f: *FaultIo, comptime name: []const u8, args: anytype, n: u32) Return(name) {
    if (n == 0) return 0;
    if (comptime std.mem.eql(u8, name, "fileReadPositional")) {
        var storage: [max_vectors][]u8 = undefined;
        return f.forward(name, .{ args[0], cutReads([]u8, args[1], n, &storage), args[2] });
    } else if (comptime std.mem.eql(u8, name, "fileWritePositional")) {
        var storage: [max_vectors][]const u8 = undefined;
        const cut = cutWrite(args[1], args[2], args[3], n, &storage);
        return f.forward(name, .{ args[0], cut.header, cut.data, cut.splat, args[4] });
    } else {
        // header, reader, limit, ...: the header and the limit share n.
        const header = args[1][0..@min(args[1].len, n)];
        const limit = args[3].min(.limited(n - header.len));
        if (comptime std.mem.eql(u8, name, "fileWriteFilePositional")) {
            return f.forward(name, .{ args[0], header, args[2], limit, args[4] });
        }
        return f.forward(name, .{ args[0], header, args[2], limit });
    }
}

fn shortOperate(f: *FaultIo, comptime tag: Io.Operation.Tag, op: @FieldType(Io.Operation, @tagName(tag)), n: u32) Io.Cancelable!Io.Operation.Result {
    if (n == 0) return noProgress(tag);
    var buffers: Batched.Buffers = undefined;
    return f.base.vtable.operate(f.base.userdata, cutOperation(tag, op, n, &buffers));
}

/// What a read or write that moved nothing returns. For a network read it is
/// also what the peer's close returns, and std's `net.Stream.Reader` takes it
/// for the end of the stream; elsewhere it is no progress.
fn noProgress(comptime tag: Io.Operation.Tag) Io.Operation.Result {
    if (tag == .net_read) return @unionInit(Io.Operation.Result, "net_read", .{ .data_len = 0 });
    return @unionInit(Io.Operation.Result, @tagName(tag), 0);
}

/// The operation cut to at most `n` bytes, its buffers in `buffers`.
fn cutOperation(comptime tag: Io.Operation.Tag, op: @FieldType(Io.Operation, @tagName(tag)), n: u32, buffers: *Batched.Buffers) Io.Operation {
    var cut = op;
    switch (tag) {
        .file_read_streaming, .net_read => {
            buffers.* = .{ .reads = undefined };
            cut.data = cutReads([]u8, op.data, n, &buffers.reads);
        },
        .file_write_streaming, .net_write => {
            buffers.* = .{ .writes = undefined };
            const c = cutWrite(op.header, op.data, op.splat, n, &buffers.writes);
            cut.header = c.header;
            cut.data = c.data;
            cut.splat = c.splat;
        },
        else => unreachable, // unreachable: shortOperation admits only these
    }
    return @unionInit(Io.Operation, @tagName(tag), cut);
}

/// The first `n` bytes of `data`, as buffers.
fn cutReads(comptime B: type, data: []const B, n: usize, storage: *[max_vectors]B) []B {
    if (data.len == 0) return storage[0..0];
    var left = n;
    var len: usize = 0;
    for (data) |buffer| {
        if (left == 0 or len == max_vectors) break;
        const take = @min(buffer.len, left);
        storage[len] = buffer[0..take];
        len += 1;
        left -= take;
    }
    if (len == 0) {
        storage[0] = data[0][0..0];
        len = 1;
    }
    return storage[0..len];
}

const Cut = struct { header: []const u8, data: []const []const u8, splat: usize };

/// At most `n` bytes of the write `header`, `data` with its last buffer
/// repeated `splat` times, as a write of the same shape.
fn cutWrite(header: []const u8, data: []const []const u8, splat: usize, n: usize, storage: *[max_vectors][]const u8) Cut {
    if (n <= header.len) {
        storage[0] = "";
        return .{ .header = header[0..n], .data = storage[0..1], .splat = 1 };
    }
    var left = n - header.len;
    var len: usize = 0;
    const last = data.len - 1;
    for (data[0..last]) |buffer| {
        if (left == 0 or len == max_vectors - 1) break;
        const take = @min(buffer.len, left);
        storage[len] = buffer[0..take];
        len += 1;
        left -= take;
    }
    const pattern = data[last];
    var out_splat: usize = 1;
    if (left == 0 or len < last or pattern.len == 0) {
        storage[len] = "";
    } else if (pattern.len <= left) {
        storage[len] = pattern;
        out_splat = @min(splat, left / pattern.len);
    } else {
        storage[len] = if (splat == 0) "" else pattern[0..left];
    }
    return .{ .header = header, .data = storage[0 .. len + 1], .splat = if (splat == 0) 0 else out_splat };
}

// Paths.

const path_capacity = 4096;

/// The calls whose results or arguments change the path table.
const path_calls: Calls = .of(&.{ "dirOpenDir", "dirCreateDirPathOpen", "dirCreateFile", "dirOpenFile", "dirCreateFileAtomic", "fileClose", "dirClose" });

fn opens(comptime name: []const u8) bool {
    inline for (.{ "dirOpenDir", "dirCreateDirPathOpen", "dirCreateFile", "dirOpenFile", "dirCreateFileAtomic" }) |n| {
        if (comptime std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn closes(comptime name: []const u8) bool {
    return comptime std.mem.eql(u8, name, "fileClose") or std.mem.eql(u8, name, "dirClose");
}

fn handleId(handle: anytype) i64 {
    return switch (@typeInfo(@TypeOf(handle))) {
        .pointer, .optional => @bitCast(@as(u64, @intFromPtr(handle))), // safe: a handle's value, kept as a number
        .int => @intCast(handle),
        else => @compileError("a handle is a pointer or an integer"),
    };
}

/// The handle and path of a call: `(dir, sub_path)` slots join the dir's
/// known path to the sub path; a rename, link or symlink names its
/// destination; handle slots look their handle up. Under the lock.
fn subjectOf(f: *FaultIo, s: *const Locked, comptime name: []const u8, args: anytype, buffer: *[path_capacity]u8) IoEvent.Subject {
    const Args = @TypeOf(args);
    const fields = @typeInfo(Args).@"struct".field_types;
    if (fields.len == 0) return .{};
    const Dir = Io.Dir;
    const File = Io.File;
    if (fields[0] == Dir) {
        const dir: Dir = args[0];
        // A rename or hard link names its destination: (old_dir, old, new_dir, new).
        if (fields.len >= 4 and fields[2] == Dir and fields[3] == []const u8) {
            return f.joined(s, args[2], args[3], buffer);
        }
        // A symlink names the link: (dir, target, link, flags).
        if (comptime std.mem.eql(u8, name, "dirSymLink")) return f.joined(s, dir, args[2], buffer);
        if (fields.len >= 2 and fields[1] == []const u8) return f.joined(s, dir, args[1], buffer);
        return f.known(s, handleId(dir.handle));
    }
    if (fields[0] == File) return f.known(s, handleId(args[0].handle));
    if (fields[0] == []const File) return if (args[0].len > 0) f.known(s, handleId(args[0][0].handle)) else .{};
    if (fields[0] == []const Dir) return if (args[0].len > 0) f.known(s, handleId(args[0][0].handle)) else .{};
    if (fields[0] == *Dir.Reader) return f.known(s, handleId(args[0].dir.handle));
    if (fields[0] == *File.MemoryMap) return f.known(s, handleId(args[0].file.handle));
    if (fields[0] == Io.net.Socket.Handle and !std.mem.startsWith(u8, name, "dir") and std.mem.startsWith(u8, name, "net")) {
        return f.known(s, handleId(args[0]));
    }
    return .{};
}

/// The path `handle` was opened by, when paths are tracked. Under the lock.
fn pathOf(f: *const FaultIo, s: *const Locked, handle: i64) ?[]const u8 {
    if (!f.options.track_paths or handle == -1) return null;
    return s.paths.get(handle);
}

fn known(f: *const FaultIo, s: *const Locked, handle: i64) IoEvent.Subject {
    if (!f.options.track_paths) return .{ .handle = handle };
    return .{ .handle = handle, .path = s.paths.get(handle) };
}

fn joined(f: *const FaultIo, s: *const Locked, dir: Io.Dir, sub_path: []const u8, buffer: *[path_capacity]u8) IoEvent.Subject {
    const handle = handleId(dir.handle);
    if (!f.options.track_paths) return .{ .handle = handle, .path = sub_path };
    if (Io.Dir.path.isAbsolute(sub_path) or dir.handle == Io.Dir.cwd().handle) return .{ .handle = handle, .path = sub_path };
    const p = s.paths.get(handle) orelse return .{ .handle = handle, .path = sub_path };
    if (p.len + 1 + sub_path.len > buffer.len) return .{ .handle = handle, .path = sub_path };
    @memcpy(buffer[0..p.len], p);
    buffer[p.len] = '/';
    @memcpy(buffer[p.len + 1 ..][0..sub_path.len], sub_path);
    return .{ .handle = handle, .path = buffer[0 .. p.len + 1 + sub_path.len] };
}

fn remember(f: *FaultIo, comptime name: []const u8, result: Return(name), path: ?[]const u8) void {
    const p = path orelse return;
    const handle = openedHandle(name, result) orelse return;
    var held = f.acquire();
    defer held.deinit(f.base);
    const s = held.value();
    s.setPath(f.gpa, handle, p) catch |err| switch (err) {
        error.OutOfMemory => s.unnamed += 1,
    };
}

/// The handle a call of slot `name` opened; null for a call that failed,
/// which opened none.
fn openedHandle(comptime name: []const u8, result: Return(name)) ?i64 {
    const opened = result catch return null;
    return if (comptime std.mem.eql(u8, name, "dirCreateFileAtomic")) handleId(opened.file.handle) else handleId(opened.handle);
}

fn forget(f: *FaultIo, comptime name: []const u8, args: anytype) void {
    _ = name;
    var held = f.acquire();
    defer held.deinit(f.base);
    for (args[0]) |handle_owner| _ = held.value().paths.remove(handleId(handle_owner.handle));
}

test "a short read keeps the first n bytes of its buffers" {
    var a: [4]u8 = undefined;
    var b: [12]u8 = undefined;
    var storage: [max_vectors][]u8 = undefined;
    const cut = cutReads([]u8, &.{ &a, &b }, 5, &storage);
    try expect.equal(@as(usize, 2), cut.len);
    try expect.equal(@as(usize, 4), cut[0].len);
    try expect.equal(@as(usize, 1), cut[1].len);
    try expect.equal(@as(usize, 3), cutReads([]u8, &.{ &a, &b }, 3, &storage)[0].len);
}

test "a short write keeps the first n bytes of header, buffers and splat" {
    var storage: [max_vectors][]const u8 = undefined;
    // "HD" ++ "ab" ++ "cd" ++ "x" * 4, cut to 7: HD ab cd x.
    var cut = cutWrite("HD", &.{ "ab", "cd", "x" }, 4, 7, &storage);
    try std.testing.expectEqualStrings("HD", cut.header);
    try expect.equal(@as(usize, 3), cut.data.len);
    try expect.equal(@as(usize, 1), cut.splat);
    // Inside the header.
    cut = cutWrite("HEADER", &.{"body"}, 1, 3, &storage);
    try std.testing.expectEqualStrings("HEA", cut.header);
    try std.testing.expectEqualStrings("", cut.data[0]);
    // A pattern splatted ten times, cut to two and a half repeats.
    cut = cutWrite("", &.{"ab"}, 10, 5, &storage);
    try std.testing.expectEqualStrings("ab", cut.data[0]);
    try expect.equal(@as(usize, 2), cut.splat);
    // A pattern longer than what is left is cut once.
    cut = cutWrite("", &.{"abcdef"}, 3, 4, &storage);
    try std.testing.expectEqualStrings("abcd", cut.data[0]);
    try expect.equal(@as(usize, 1), cut.splat);
}
