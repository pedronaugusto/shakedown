//! The simulation's `Io` vtable.
//!
//! Tasks, groups, futexes, time, randomness, files and cancelation are simulated.
//! Writes to the test's own stdout and stderr, and stderr's lock, reach the
//! real ones, which a run's outcome cannot depend on. File and network calls
//! use the node's owned models; process calls run registered programs, and
//! a simulated process's standard streams are its own.
//! Every call is a step and a record in the trace, and every call
//! that can return `error.Canceled` is a cancelation point.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const Core = @import("Core.zig");
const asking = @import("../asking.zig");
const nanoseconds = @import("../nanoseconds.zig");
const Task = Core.Task;
const fs_calls = @import("fs/calls.zig");
const net_calls = @import("net/calls.zig");
const process_calls = @import("programs/calls.zig");
const Pipes = @import("programs/Pipes.zig");
const Model = @import("net/Model.zig");
const io_call = @import("../io_call.zig");
const aegis = @import("aegis");
const IoCall = io_call.IoCall;

pub const vtable: Io.VTable = blk: {
    @setEvalBranchQuota(4000);
    var table: Io.VTable = undefined;
    for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
        // A file slot reaches a pipe end through `fileSlot` first, whoever
        // answers it for every other file.
        @field(table, name) = if (process_calls.wrapsFile(name) and !process_calls.supports(name))
            process_calls.fileSlot(name, if (@hasDecl(slots, name)) @field(slots, name) else if (fs_calls.supports(name)) fs_calls.slot(name) else unsupported(name))
        else if (@hasDecl(slots, name))
            @field(slots, name)
        else if (process_calls.supports(name))
            process_calls.slot(name)
        else if (net_calls.supports(name))
            net_calls.slot(name)
        else if (fs_calls.supports(name))
            fs_calls.slot(name)
        else
            unsupported(name);
    }
    break :blk table;
};

/// The real system, for stdout and stderr.
fn real() Io {
    return Io.Threaded.global_single_threaded.io();
}

fn outside(comptime what: []const u8) noreturn {
    @panic("shakedown: " ++ what ++ " blocks, and was called on a simulation's Io outside its tasks; call it from code Sim.run runs");
}

fn digest(err: anyerror) u64 {
    return std.hash.Wyhash.hash(0, @errorName(err));
}

const slots = struct {
    pub fn crashHandler(userdata: ?*anyopaque) void {
        const c = Core.of(userdata);
        if (c.current) |t| t.protection = .blocked;
    }

    // Tasks.

    pub fn async(
        userdata: ?*anyopaque,
        result: []u8,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) ?*Io.AnyFuture {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const at_once = switch (c.options.async_start) {
            .eager, .deferred => true,
            .concurrent => false,
            .any => c.draw(1) == 0,
        };
        // A future run at once is recorded with task 0; one the simulation
        // has no task for runs at once too, as Io.async allows, recorded
        // with the reason it has none.
        const outcome: u64 = if (at_once) 0 else if (c.spawn(.{ .future = start }, context, context_alignment, result.len, result_alignment, .ready)) |t| {
            t.spawned_at = @returnAddress();
            c.record(.async, e, t.id.raw());
            return @ptrCast(t);
        } else |err| digest(err);
        c.record(.async, e, outcome);
        start(context.ptr, result.ptr);
        return null;
    }

    pub fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) Io.ConcurrentError!*Io.AnyFuture {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const t = c.spawn(.{ .future = start }, context, context_alignment, result_len, result_alignment, .ready) catch {
            c.record(.concurrent, e, digest(error.ConcurrencyUnavailable));
            return error.ConcurrencyUnavailable;
        };
        t.spawned_at = @returnAddress();
        c.record(.concurrent, e, t.id.raw());
        return @ptrCast(t);
    }

    pub fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: std.mem.Alignment) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse outside("await");
        const target: *Task = @ptrCast(@alignCast(any_future));
        c.touch(Core.Object.task(target.actor), true);
        if (target.state.current() != .done) {
            target.awaiter = t;
            if (Core.cancelPoint(t) or c.block(t, .{ .task = target }, true) == .canceled) {
                // As std's threaded Io does: the cancel passes on to the
                // awaited task, and stays the awaiter's if that task does
                // not take it.
                c.requestCancel(target);
                while (target.state.current() != .done) _ = c.block(t, .{ .task = target }, false);
                if (target.cancel != .delivered) t.cancel = .requested;
            }
        }
        @memcpy(result, target.result());
        c.release(target);
        c.record(.await, e, 0);
    }

    pub fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: std.mem.Alignment) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse outside("cancel");
        const target: *Task = @ptrCast(@alignCast(any_future));
        c.touch(Core.Object.task(target.actor), true);
        c.requestCancel(target);
        target.awaiter = t;
        while (target.state.current() != .done) _ = c.block(t, .{ .task = target }, false);
        @memcpy(result, target.result());
        c.release(target);
        c.record(.cancel, e, 0);
    }

    pub fn groupAsync(
        userdata: ?*anyopaque,
        group: *Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque) void,
    ) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const state: ?Core.Start = switch (c.options.async_start) {
            .eager => null,
            .concurrent => .ready,
            .deferred => .deferred,
            .any => if (c.draw(1) == 0) null else .ready,
        };
        // A member run at once is recorded with task 0; one the simulation
        // has no task for runs at once too, as Io.Group.async allows,
        // recorded with the reason it has none.
        const outcome: u64 = if (state) |s| if (spawnMember(c, group, context, context_alignment, start, s, @returnAddress())) |t| {
            c.record(.groupAsync, e, t.id.raw());
            return;
        } else |err| digest(err) else 0;
        c.record(.groupAsync, e, outcome);
        start(context.ptr);
    }

    pub fn groupConcurrent(
        userdata: ?*anyopaque,
        group: *Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque) void,
    ) Io.ConcurrentError!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const t = spawnMember(c, group, context, context_alignment, start, .ready, @returnAddress()) catch {
            c.record(.groupConcurrent, e, digest(error.ConcurrencyUnavailable));
            return error.ConcurrencyUnavailable;
        };
        c.record(.groupConcurrent, e, t.id.raw());
    }

    pub fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, _: *anyopaque) Io.Cancelable!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse outside("Group.await");
        c.touch(Core.Object.group(@intFromPtr(group)), true); // safe: the address only names the group
        startDeferred(c, group);
        defer group.token.raw = null;
        if (group.state == 0) return c.record(.groupAwait, e, 0);
        group.token.raw = t;
        const canceled = Core.cancelPoint(t) or c.block(t, .{ .group = group }, true) == .canceled;
        if (canceled) {
            cancelGroup(c, t, group);
            c.record(.groupAwait, e, digest(error.Canceled));
            return error.Canceled;
        }
        while (group.state != 0) _ = c.block(t, .{ .group = group }, false);
        c.record(.groupAwait, e, 0);
    }

    pub fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, _: *anyopaque) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse outside("Group.cancel");
        c.touch(Core.Object.group(@intFromPtr(group)), true); // safe: the address only names the group
        startDeferred(c, group);
        group.token.raw = t;
        cancelGroup(c, t, group);
        group.token.raw = null;
        c.record(.groupCancel, e, 0);
    }

    pub fn recancel(userdata: ?*anyopaque) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const t = e.task orelse @panic("shakedown: recancel outside a task, which was never canceled");
        aegis.assert.invariant(t.cancel == .delivered, "t.cancel == .delivered"); // recancel without a cancel delivered
        t.cancel = .requested;
        c.record(.recancel, e, 0);
    }

    pub fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const t = e.task orelse {
            c.record(.swapCancelProtection, e, 0);
            return .unblocked;
        };
        const old = t.protection;
        t.protection = new;
        c.record(.swapCancelProtection, e, @backingInt(old));
        return old;
    }

    pub fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(.checkCancel, e, digest(error.Canceled));
            return error.Canceled;
        };
        c.record(.checkCancel, e, 0);
    }

    // Futexes.

    pub fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse {
            if (@atomicLoad(u32, ptr, .acquire) != expected) return;
            outside("futexWait");
        };
        if (Core.cancelPoint(t)) {
            c.record(.futexWait, e, digest(error.Canceled));
            return error.Canceled;
        }
        const wake = wait(c, t, ptr, expected, timeout, true);
        c.record(.futexWait, e, @backingInt(wake));
        if (wake == .canceled) return error.Canceled;
    }

    pub fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse {
            if (@atomicLoad(u32, ptr, .acquire) != expected) return;
            outside("futexWaitUncancelable");
        };
        const wake = wait(c, t, ptr, expected, .none, false);
        c.record(.futexWaitUncancelable, e, @backingInt(wake));
    }

    pub fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        if (asking.answer(ptr, Core.simulation(@ptrCast(@alignCast(userdata.?))))) return; // safe: each simulation Io owns a stable Context
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        c.touch(Core.Object.futex(@intFromPtr(ptr)), true); // safe: the address only identifies the futex
        const woken = c.wakeFutex(@intFromPtr(ptr), max_waiters); // safe: the address only identifies the futex
        c.record(.futexWake, e, woken);
    }

    // Time.

    pub fn now(userdata: ?*anyopaque, which: Io.Clock) Io.Timestamp {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        const at = c.read(which);
        c.record(.now, e, @bitCast(nanoseconds.reading(Core, at).raw()));
        return at;
    }

    pub fn clockResolution(userdata: ?*anyopaque, _: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        c.record(.clockResolution, e, 0);
        return c.options.clock.resolution;
    }

    pub fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        const t = e.task orelse outside("sleep");
        if (Core.cancelPoint(t)) {
            c.record(.sleep, e, digest(error.Canceled));
            return error.Canceled;
        }
        const wake: Core.Wake = switch (c.deadline(timeout)) {
            .due => .timeout,
            .never => c.block(t, .sleep, true),
            .at => |at| wake: {
                c.arm(t, at.clock, at.ns);
                break :wake c.block(t, .sleep, true);
            },
        };
        if (wake == .canceled) {
            c.record(.sleep, e, digest(error.Canceled));
            return error.Canceled;
        }
        c.record(.sleep, e, 0);
    }

    // Randomness.

    pub fn random(userdata: ?*anyopaque, buffer: []u8) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        fill(c, buffer);
        c.record(.random, e, std.hash.Wyhash.hash(0, buffer));
    }

    pub fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(.randomSecure, e, digest(error.Canceled));
            return error.Canceled;
        };
        fill(c, buffer);
        c.record(.randomSecure, e, std.hash.Wyhash.hash(0, buffer));
    }

    // Operations and batches.

    pub fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(callOf(operation), e, digest(error.Canceled));
            return error.Canceled;
        };
        const op = process_calls.translateOperation(c, operation);
        const result = while (true) {
            const done = attempt(c, e.node, op) catch |err| {
                c.record(callOf(operation), e, digest(err));
                return err;
            };
            if (done) |result| break result;
            net_calls.wait(c, e.task, .never) catch {
                c.record(callOf(operation), e, digest(error.Canceled));
                return error.Canceled;
            };
        };
        c.record(callOf(operation), e, operationDigest(c, e.node, op, result));
        return result;
    }

    pub fn batchAwaitAsync(userdata: ?*anyopaque, b: *Io.Batch) Io.Cancelable!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(.batchAwaitAsync, e, digest(error.Canceled));
            return error.Canceled;
        };
        var batch_digest: u64 = 0;
        while (true) {
            const done = complete(c, e.node, b, &batch_digest) catch |err| {
                c.record(.batchAwaitAsync, e, digest(err));
                return err;
            };
            if (done) break;
            net_calls.wait(c, e.task, .never) catch {
                c.record(.batchAwaitAsync, e, digest(error.Canceled));
                return error.Canceled;
            };
        }
        c.record(.batchAwaitAsync, e, batch_digest);
    }

    pub fn batchAwaitConcurrent(userdata: ?*anyopaque, b: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(.batchAwaitConcurrent, e, digest(error.Canceled));
            return error.Canceled;
        };
        const deadline = c.deadline(timeout);
        var batch_digest: u64 = 0;
        while (true) {
            const done = complete(c, e.node, b, &batch_digest) catch |err| {
                c.record(.batchAwaitConcurrent, e, digest(err));
                return err;
            };
            if (done) break;
            net_calls.wait(c, e.task, deadline) catch |err| {
                c.record(.batchAwaitConcurrent, e, digest(err));
                return err;
            };
        }
        c.record(.batchAwaitConcurrent, e, batch_digest);
    }

    pub fn batchCancel(userdata: ?*anyopaque, _: *Io.Batch) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        // Readiness probes own no resources. Batch.cancel releases unstarted submissions.
        c.record(.batchCancel, e, 0);
    }

    // The real terminal.

    pub fn lockStderr(userdata: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(.lockStderr, e, digest(error.Canceled));
            return error.Canceled;
        };
        c.record(.lockStderr, e, 0);
        const r = real();
        return r.vtable.lockStderr(r.userdata, mode);
    }

    pub fn tryLockStderr(userdata: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), false);
        if (e.task) |t| if (Core.cancelPoint(t)) {
            c.record(.tryLockStderr, e, digest(error.Canceled));
            return error.Canceled;
        };
        c.record(.tryLockStderr, e, 0);
        const r = real();
        return r.vtable.tryLockStderr(r.userdata, mode);
    }

    pub fn unlockStderr(userdata: ?*anyopaque) void {
        const c = Core.of(userdata);
        const e = c.enter(@returnAddress(), true);
        c.record(.unlockStderr, e, 0);
        const r = real();
        r.vtable.unlockStderr(r.userdata);
    }

    pub fn fileIsTty(userdata: ?*anyopaque, _: Io.File) Io.Cancelable!bool {
        return noTerminal(.fileIsTty, userdata);
    }

    pub fn fileSupportsAnsiEscapeCodes(userdata: ?*anyopaque, _: Io.File) Io.Cancelable!bool {
        return noTerminal(.fileSupportsAnsiEscapeCodes, userdata);
    }
};

fn noTerminal(comptime call: IoCall, userdata: ?*anyopaque) Io.Cancelable!bool {
    const c = Core.of(userdata);
    const e = c.enter(@returnAddress(), true);
    if (e.task) |t| if (Core.cancelPoint(t)) {
        c.record(call, e, digest(error.Canceled));
        return error.Canceled;
    };
    c.record(call, e, 0);
    return false;
}

/// A futex wait from task `t`, after its cancelation point.
fn wait(c: *Core, t: *Task, ptr: *const u32, expected: u32, timeout: Io.Timeout, cancelable: bool) Core.Wake {
    c.touch(Core.Object.futex(@intFromPtr(ptr)), true); // safe: the address only identifies the futex
    if (@atomicLoad(u32, ptr, .acquire) != expected) return .woken;
    const deadline = c.deadline(timeout);
    if (deadline == .due) return .timeout;
    if (c.spurious()) {
        // A spurious wake, as std allows: others may run, then it returns.
        c.yield(t);
        return .spurious;
    }
    const address = @intFromPtr(ptr); // safe: the address only identifies the futex
    c.link(t, address);
    switch (deadline) {
        .at => |at| c.arm(t, at.clock, at.ns),
        .never, .due => {},
    }
    var wake = c.block(t, .{ .futex = address }, cancelable);
    if (wake == .woken and t.cancel == .requested and t.cancelable) {
        // A wake and a cancel both landed while it waited: either may be
        // reported. Reporting the cancel hands the wake on to the next
        // waiter, as if the cancel had come first.
        if (c.draw(1) == 1) {
            _ = c.wakeFutex(address, 1);
            t.cancel = .delivered;
            wake = .canceled;
        }
    }
    return wake;
}

fn fill(c: *Core, buffer: []u8) void {
    if (c.options.schedule == .bounded) if (c.current) |t| {
        // Searched orders differ in which task draws first: each task's
        // bytes are its own stream, so one task's draws never move
        // another's.
        var prng: std.Random.Xoshiro256 = .init(c.options.seed ^ std.hash.int(@as(u64, t.actor)) ^ (t.random_draws *% 0x9e37_79b9_7f4a_7c15));
        t.random_draws += 1;
        prng.fill(buffer);
        return;
    };
    var rest = buffer;
    while (rest.len > 0) {
        const word: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, c.draw(std.math.maxInt(u64))));
        const n = @min(rest.len, 8);
        @memcpy(rest[0..n], word[0..n]);
        rest = rest[n..];
    }
}

fn touchGroup(c: *Core, group: *Io.Group) void {
    c.touch(Core.Object.group(@intFromPtr(group)), true); // safe: the address only names the group
}

fn spawnMember(
    c: *Core,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
    state: Core.Start,
    spawned_at: usize,
) Core.SpawnError!*Task {
    touchGroup(c, group);
    // A deferred member waits for the group to be awaited; this one is when a
    // member adds another meanwhile.
    const awaiter = Core.groupAwaiter(group);
    const t = try c.spawn(.{ .member = start }, context, context_alignment, 0, .@"1", if (awaiter != null and state == .deferred) .ready else state);
    t.group = group;
    t.spawned_at = spawned_at;
    // What a group with no member holds is whichever Io's it was last run on.
    if (group.token.raw == null) {
        group.state = 0;
        group.token.raw = Core.groupMarker(group);
    }
    group.state += 1;
    if (awaiter) |a| if (a.canceling_group) c.requestCancel(t);
    return t;
}

fn startDeferred(c: *Core, group: *Io.Group) void {
    for (c.tasks.items) |t| {
        if (t.state.current() == .deferred and t.group == group) c.makeReady(t);
    }
}

/// Cancels the members of a group, which `t` awaits, and waits for them and
/// for those they add meanwhile, canceled as they are added.
fn cancelGroup(c: *Core, t: *Task, group: *Io.Group) void {
    for (c.tasks.items) |member| {
        if (member.group == group) c.requestCancel(member);
    }
    t.canceling_group = true;
    defer t.canceling_group = false;
    while (group.state != 0) _ = c.block(t, .{ .group = group }, false);
}

// Operations.

fn callOf(operation: Io.Operation) IoCall {
    return switch (operation) {
        inline else => |_, tag| @field(IoCall, @tagName(tag)),
    };
}

fn standard(file: Io.File) bool {
    return file.handle == Io.File.stdout().handle or file.handle == Io.File.stderr().handle;
}

/// An operation's result: standard output reaches the process, file operations
/// reach this simulation's disk, and an operation no part answers ends the
/// run as `unmodeled`. A cancel the process's Io answers a write to standard
/// output with is the caller's, as `lockStderr`'s is.
fn perform(c: *Core, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    switch (operation) {
        .file_write_streaming => |w| if (standard(w.file)) {
            const r = real();
            return r.vtable.operate(r.userdata, operation);
        },
        else => {},
    }
    const disk = c.disk(c.nodeId());
    if (disk) |fs| {
        fs.model.at = c.nowHere(.real);
        if (fs_calls.perform(fs.model, operation)) |result| return result;
    }
    unmodeledOperation(c, operation, disk != null);
}

/// Ends the run on an operation nothing in the simulation answers: a
/// device control it has no meaning for, a network operation in a run
/// without a network, a file operation with no disk, or one the disk does
/// not model.
fn unmodeledOperation(c: *Core, operation: Io.Operation, has_disk: bool) noreturn {
    const call = callOf(operation);
    switch (operation) {
        .device_io_control => |d| c.unmodeled(call, if (builtin.target.os.tag == .windows) @bitCast(d.code) else d.code, "a device control the simulation has no model of"),
        else => {},
    }
    if (net_calls.isNetwork(operation)) c.unmodeled(call, null, "a network operation in a run without a network (Options.net)");
    c.unmodeled(call, null, if (has_disk) "an operation the simulated disk does not model" else "a file operation on a node without a disk (Options.fs)");
}

/// What an operation does, or null while it would wait: a network
/// operation on the network model, a stream of a pipe on the pipes, a
/// device control on a simulated socket as its system answers it, the rest
/// at once. A cancel is the caller's.
fn attempt(c: *Core, node: Model.NodeId, op: Io.Operation) Io.Cancelable!?Io.Operation.Result {
    if (net_calls.isNetwork(op) and c.options.net != null) {
        c.touch(Core.Object.network, true);
        return net_calls.perform(c, node, op);
    }
    if (op == .device_io_control and c.options.net != null) {
        if (net_calls.deviceControl(c, node, op.device_io_control)) |result| {
            c.touch(Core.Object.network, true);
            return result;
        }
    }
    if (process_calls.isPipe(op)) {
        c.touch(Core.Object.pipes, true);
        return process_calls.perform(c, op);
    }
    c.touch(Core.Object.disk(node), true);
    return try perform(c, op);
}

/// An operation's digest for the trace: what it was on, what it wrote, and
/// what came of it.
fn operationDigest(c: *Core, node: Model.NodeId, op: Io.Operation, result: Io.Operation.Result) u64 {
    if (net_calls.isNetwork(op)) return net_calls.operationDigest(node, op, result);
    var h: std.hash.Wyhash = .init(0);
    switch (op) {
        .file_read_streaming => |r| {
            fileDigest(c, node, &h, r.file);
            outcomeDigest(&h, result.file_read_streaming);
        },
        .file_write_streaming => |w| {
            fileDigest(c, node, &h, w.file);
            h.update(w.header);
            for (w.data) |bytes| h.update(bytes);
            number(&h, w.splat);
            outcomeDigest(&h, result.file_write_streaming);
        },
        // Answered on Windows alone (`net_calls.deviceControl`); elsewhere the run has ended.
        .device_io_control => |d| if (comptime builtin.target.os.tag == .windows) {
            number(&h, @intFromPtr(d.file.handle)); // safe: a simulated socket's handle encodes its number, never a host address
            number(&h, @as(u32, @bitCast(d.code)));
            number(&h, @backingInt(result.device_io_control.u.Status));
        },
        .net_read, .net_write, .net_send, .net_receive => unreachable, // unreachable: digested above
    }
    return h.final();
}

fn outcomeDigest(h: *std.hash.Wyhash, outcome: anyerror!usize) void {
    if (outcome) |n| number(h, n) else |err| h.update(@errorName(err));
}

/// The file an operation is on, by what names it on every system: a pipe's
/// end, this process's standard output or error, or a file of the disk's.
fn fileDigest(c: *Core, node: Model.NodeId, h: *std.hash.Wyhash, file: Io.File) void {
    if (Pipes.owns(file.handle)) {
        h.update("pipe");
        number(h, Pipes.id(file.handle) orelse std.math.maxInt(u64));
    } else if (standard(file)) {
        h.update(if (file.handle == Io.File.stdout().handle) "stdout" else "stderr");
    } else if (c.disk(node)) |disk| {
        h.update("file");
        number(h, fs_calls.idOf(disk.model, file.handle));
    }
}

fn number(h: *std.hash.Wyhash, value: u64) void {
    h.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, value)));
}

/// Probe all submissions, leaving blocked operations available to retry or cancel.
/// On a cancel, the submissions from the one it landed on stay submitted, behind
/// those still pending, and the completed ones stay completed.
fn complete(c: *Core, node: Model.NodeId, b: *Io.Batch, batch_digest: *u64) Io.Cancelable!bool {
    var tail = b.completed.tail;
    var pending: @TypeOf(b.submitted) = .{ .head = .none, .tail = .none };
    var index = b.submitted.head;
    while (index != .none) {
        const storage = &b.storage[index.toIndex()];
        const next = storage.submission.node.next;
        const op = process_calls.translateOperation(c, storage.submission.operation);
        const result = attempt(c, node, op) catch |err| {
            switch (pending.tail) {
                .none => pending.head = index,
                else => b.storage[pending.tail.toIndex()].submission.node.next = index,
            }
            pending.tail = b.submitted.tail;
            b.completed.tail = tail;
            b.submitted = pending;
            return err;
        };
        if (result) |value| {
            batch_digest.* = std.hash.int(batch_digest.* ^ operationDigest(c, node, op, value) ^ index.toIndex());
            switch (tail) {
                .none => b.completed.head = index,
                else => b.storage[tail.toIndex()].completion.node.next = index,
            }
            storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = value } };
            tail = index;
        } else {
            switch (pending.tail) {
                .none => pending.head = index,
                else => b.storage[pending.tail.toIndex()].submission.node.next = index,
            }
            pending.tail = index;
            storage.submission.node.next = .none;
        }
        index = next;
    }
    b.completed.tail = tail;
    b.submitted = pending;
    return b.completed.head != .none or b.submitted.head == .none;
}

// Everything else.

fn Return(comptime name: []const u8) type {
    return @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn".return_type.?;
}

/// A slot no part of the simulation answers: once no cancel has landed,
/// it ends the run as `unmodeled`, naming the call.
fn unsupported(comptime name: []const u8) @FieldType(Io.VTable, name) {
    const info = @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn";
    const return_type = info.return_type.?;
    const params = info.param_types;
    const call = @field(IoCall, name);
    const Body = struct {
        inline fn run(userdata: ?*anyopaque, ret: usize) return_type {
            const c = Core.of(userdata);
            const e = c.enter(ret, true);
            if (comptime io_call.cancelable(call)) if (e.task) |t| if (Core.cancelPoint(t)) {
                c.record(call, e, digest(error.Canceled));
                return error.Canceled;
            };
            c.unmodeled(call, null, "an Io call no part of the simulation answers");
        }
    };
    return switch (params.len) {
        1 => &struct {
            fn f(u: ?*anyopaque) return_type {
                return Body.run(u, @returnAddress());
            }
        }.f,
        2 => &struct {
            fn f(u: ?*anyopaque, _: params[1].?) return_type {
                return Body.run(u, @returnAddress());
            }
        }.f,
        3 => &struct {
            fn f(u: ?*anyopaque, _: params[1].?, _: params[2].?) return_type {
                return Body.run(u, @returnAddress());
            }
        }.f,
        4 => &struct {
            fn f(u: ?*anyopaque, _: params[1].?, _: params[2].?, _: params[3].?) return_type {
                return Body.run(u, @returnAddress());
            }
        }.f,
        5 => &struct {
            fn f(u: ?*anyopaque, _: params[1].?, _: params[2].?, _: params[3].?, _: params[4].?) return_type {
                return Body.run(u, @returnAddress());
            }
        }.f,
        6 => &struct {
            fn f(u: ?*anyopaque, _: params[1].?, _: params[2].?, _: params[3].?, _: params[4].?, _: params[5].?) return_type {
                return Body.run(u, @returnAddress());
            }
        }.f,
        else => @compileError("Io.VTable." ++ name ++ " has more parameters than the simulation's fallback takes"),
    };
}
