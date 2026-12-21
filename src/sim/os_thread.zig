//! What the system says of a thread of this process, asked from another:
//! the CPU time it has had and whether it is blocked in the kernel. The
//! watchdog reads the thread running a simulation's task, to count only
//! the time that task could run: a thread waiting for a CPU on a loaded
//! host gets none, and one blocked in the kernel could not have made a call
//! either.
//!
//! Linux reads `/proc/self/task/<tid>/stat` and the thread's CPU clock,
//! macOS `thread_info`, Windows the system's process snapshot. Elsewhere
//! nothing can be read, and `read` returns null. `cycles` is the one reading
//! a thread takes of itself.
const builtin = @import("builtin");
const std = @import("std");
const expect = @import("../expect.zig");
const aegis = @import("aegis");
const Span = @import("../nanoseconds.zig").Span;
const windows = std.os.windows;
const linux = std.os.linux;

/// The whole seconds the system gives a CPU time in.
const Seconds = aegis.units.Duration(.second, i64);

/// A thread, as `current` names it; `none` names no thread.
pub const Thread = enum(u32) { none = 0, _ };

/// The calling thread.
pub fn current() Thread {
    if (own == .none) own = switch (builtin.target.os.tag) {
        .linux => @fromBackingInt(@intCast(@as(u32, @bitCast(linux.gettid())))),
        .macos, .ios, .tvos, .watchos, .visionos => @fromBackingInt(@intCast(pthread_mach_thread_np(std.c.pthread_self()))),
        .windows => @fromBackingInt(@intCast(windows.GetCurrentThreadId())),
        else => .none,
    };
    return own;
}

threadlocal var own: Thread = .none;

extern "c" fn pthread_mach_thread_np(thread: std.c.pthread_t) std.c.mach_port_t;

/// One reading of a thread.
pub const Reading = struct {
    /// CPU time the thread has had.
    cpu: Span,
    /// Waiting in the kernel for something other than a CPU.
    blocked: bool,
};

/// What the system says of `thread` now; null when it says nothing: the
/// thread is gone, or this system has no way to ask.
pub fn read(thread: Thread) ?Reading {
    if (thread == .none) return null;
    return switch (builtin.target.os.tag) {
        .linux => readLinux(@intCast(@backingInt(thread))),
        .macos, .ios, .tvos, .watchos, .visionos => readMach(@intCast(@backingInt(thread))),
        .windows => readWindows(@intCast(@backingInt(thread))),
        else => null,
    };
}

/// Whether the calling thread's work is to be read from `cycles`, not from
/// its CPU clock: Windows charges a thread's CPU time at its scheduler's
/// tick alone, about 15.6 ms, so a short piece of work reads as none there,
/// while the cycles it counts for each thread are exact. Linux and macOS
/// keep a thread's CPU time in nanoseconds (`Io.Clock.cpu_thread`).
pub const counts_cycles = builtin.target.os.tag == .windows;

/// The processor cycles the calling thread has had, where the system counts
/// them by thread (`counts_cycles`); null where it does not or will not say.
pub fn cycles() ?u64 {
    if (!counts_cycles) return null;
    // THREAD_CYCLE_TIME_INFORMATION, as QueryThreadCycleTime reads it.
    var counted: extern struct { accumulated: u64, current: u64 } = undefined;
    return switch (windows.ntdll.NtQueryInformationThread(windows.GetCurrentThread(), .CycleTime, &counted, @sizeOf(@TypeOf(counted)), null)) {
        .SUCCESS => counted.accumulated,
        else => null,
    };
}

/// How much of `wall`, between readings `before` and `after`,
/// the thread could run: its CPU time, or all of it when it was blocked at
/// both readings; all of it, too, when a reading is missing, since then
/// nothing tells it from running.
pub fn couldRun(before: ?Reading, after: ?Reading, wall: Span) Span {
    const b = before orelse return wall;
    const a = after orelse return wall;
    if (b.blocked and a.blocked) return wall;
    const cpu = a.cpu.saturatingSub(b.cpu);
    if (cpu.compare(.fromRaw(0)) == .lt) return .fromRaw(0);
    return if (cpu.compare(wall) == .gt) wall else cpu;
}

fn readLinux(tid: u32) ?Reading {
    // The thread's CPU clock: the kernel's MAKE_THREAD_CPUCLOCK(tid, CPUCLOCK_SCHED).
    const clock: linux.clockid_t = @fromBackingInt(@intCast((~tid << 3) | 6));
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(clock, &ts)) != .SUCCESS) return null;
    var path_buf: [48]u8 = undefined;
    const path = std.mem.printSentinel(&path_buf, "/proc/self/task/{d}/stat", .{tid}, 0) catch return null;
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var buf: [512]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    const seconds = Seconds.fromRaw(ts.sec).convert(.nanosecond, i64, .exact) catch return null;
    const cpu = seconds.add(.fromRaw(ts.nsec)) catch return null;
    return .{ .cpu = cpu, .blocked = blockedState(buf[0..n]) orelse return null };
}

/// Whether the state in a `/proc/<pid>/task/<tid>/stat` line is a wait in
/// the kernel: sleeping (`S`), in uninterruptible sleep (`D`), idle (`I`).
/// Running or runnable is `R`; stopped (`T`, `t`) is neither, as a debugger
/// leaves it. The name before the state is in parentheses and may hold
/// any of them.
fn blockedState(line: []const u8) ?bool {
    const close = std.mem.findScalarLast(u8, line, ')') orelse return null;
    if (close + 2 >= line.len) return null;
    return switch (line[close + 2]) {
        'S', 'D', 'I' => true,
        else => false,
    };
}

fn readMach(port: std.c.mach_port_t) ?Reading {
    var info: std.c.thread_basic_info = undefined;
    var count: std.c.mach_msg_type_number_t = std.c.THREAD.BASIC.INFO_COUNT;
    if (std.c.thread_info(port, std.c.THREAD.BASIC.INFO, @ptrCast(&info), &count) != 0) return null;
    const seconds = Seconds.fromRaw(info.user_time.seconds).saturatingAdd(.fromRaw(info.system_time.seconds));
    const us = (seconds.convert(.microsecond, i64, .exact) catch return null)
        .saturatingAdd(.fromRaw(info.user_time.microseconds)).saturatingAdd(.fromRaw(info.system_time.microseconds));
    const cpu = us.convert(.nanosecond, i64, .exact) catch return null;
    // TH_STATE_WAITING, TH_STATE_UNINTERRUPTIBLE; TH_STATE_RUNNING is running or runnable.
    return .{ .cpu = cpu, .blocked = info.run_state == 3 or info.run_state == 4 };
}

/// A process's id as `SYSTEM_PROCESS_INFORMATION` holds it, in a handle's
/// place: a process and the one it was inherited from.
const ProcessId = enum(usize) { _ };

/// `SYSTEM_PROCESS_INFORMATION`, its threads after it.
const ProcessInformation = extern struct {
    next_entry_offset: u32,
    number_of_threads: u32,
    working_set_private_size: i64,
    hard_fault_count: u32,
    number_of_threads_high_watermark: u32,
    cycle_time: u64,
    create_time: i64,
    user_time: i64,
    kernel_time: i64,
    image_name: windows.UNICODE_STRING,
    base_priority: i32,
    unique_process_id: ProcessId,
    inherited_from_unique_process_id: ProcessId,
    handle_count: u32,
    session_id: u32,
    unique_process_key: usize,
    sizes: [10]usize,
    page_fault_count_and_private: [2]usize,
    operation_counts: [6]i64,
};

/// `SYSTEM_THREAD_INFORMATION`.
const ThreadInformation = extern struct {
    kernel_time: i64,
    user_time: i64,
    create_time: i64,
    wait_time: u32,
    start_address: usize,
    client_id: windows.CLIENT_ID,
    priority: i32,
    base_priority: i32,
    context_switches: u32,
    thread_state: u32,
    wait_reason: u32,
};

comptime {
    if (builtin.target.os.tag == .windows and @sizeOf(usize) == 8) {
        aegis.assert.invariant(@sizeOf(ProcessInformation) == 0x100, "@sizeOf(ProcessInformation) == 0x100");
        aegis.assert.invariant(@sizeOf(ThreadInformation) == 0x50, "@sizeOf(ThreadInformation) == 0x50");
    }
}

fn readWindows(id: u32) ?Reading {
    const gpa = std.heap.page_allocator;
    var len: usize = 256 * 1024;
    while (true) {
        const buf = gpa.alignedAlloc(u8, .of(ProcessInformation), len) catch return null;
        defer gpa.free(buf);
        var needed: windows.ULONG = 0;
        switch (windows.ntdll.NtQuerySystemInformation(.Process, buf.ptr, @intCast(buf.len), &needed)) {
            .SUCCESS => return findThread(buf, id),
            .INFO_LENGTH_MISMATCH => len = @max(len * 2, needed + 64 * 1024),
            else => return null,
        }
    }
}

fn findThread(snapshot: []align(@alignOf(ProcessInformation)) const u8, id: u32) ?Reading {
    const pid = windows.GetCurrentProcessId();
    var at: usize = 0;
    while (at + @sizeOf(ProcessInformation) <= snapshot.len) {
        const process: *const ProcessInformation = @ptrCast(@alignCast(snapshot[at..].ptr));
        if (process.unique_process_id == @as(ProcessId, @fromBackingInt(@as(usize, pid)))) {
            const threads: [*]const ThreadInformation = @ptrCast(@alignCast(snapshot[at + @sizeOf(ProcessInformation) ..].ptr));
            for (threads[0..process.number_of_threads]) |t| {
                if (@intFromPtr(t.client_id.UniqueThread) != id) continue; // safe: the system keeps a thread id in the handle's place
                // KTHREAD_STATE's Waiting; times count 100 ns.
                return .{ .cpu = .fromRaw((t.kernel_time + t.user_time) * 100), .blocked = t.thread_state == 5 };
            }
            return null;
        }
        if (process.next_entry_offset == 0) return null;
        at += process.next_entry_offset;
    }
    return null;
}

test "a blocked state is read past a name that holds parentheses and states" {
    try expect.equal(@as(?bool, true), blockedState("12 (a) R (b)) S 1 2"));
    try expect.equal(@as(?bool, false), blockedState("12 (x) R 1"));
    try expect.equal(@as(?bool, false), blockedState("12 (x) t 1"));
    try expect.equal(@as(?bool, null), blockedState("12 (x"));
}

test "a thread reads its own CPU time going up while it spins" {
    const first = read(current()) orelse return error.SkipZigTest;
    try std.testing.expect(!first.blocked);
    var later = first;
    while (later.cpu.eql(first.cpu)) later = read(current()).?;
    try std.testing.expect(later.cpu.compare(first.cpu) == .gt);
}

test "a thread counts its own cycles going up where the system counts them, and nothing elsewhere" {
    if (!counts_cycles) return expect.equal(@as(?u64, null), cycles());
    const first = cycles().?;
    while (cycles().? == first) {}
}

test "a thread blocked in the kernel reads as blocked, its CPU time still" {
    if (builtin.single_threaded) return error.SkipZigTest;
    // Where the system names no thread (FreeBSD and the rest), the thread
    // below would never name itself and the wait for it would never end.
    if (read(current()) == null) return error.SkipZigTest;
    const Blocked = struct {
        id: std.atomic.Value(u32) = .init(0),
        go: std.atomic.Value(u32) = .init(0),
        fn run(b: *@This()) void {
            b.id.store(@backingInt(current()), .release);
            const io = std.Io.Threaded.global_single_threaded.io();
            while (b.go.load(.acquire) == 0) io.futexWaitUncancelable(u32, &b.go.raw, 0);
        }
    };
    var b: Blocked = .{};
    const thread = try std.Thread.spawn(.{}, Blocked.run, .{&b});
    defer thread.join();
    defer {
        b.go.store(1, .release);
        std.Io.Threaded.global_single_threaded.io().futexWake(u32, &b.go.raw, 1);
    }
    while (b.id.load(.acquire) == 0) std.atomic.spinLoopHint();
    const id: Thread = @fromBackingInt(@intCast(b.id.load(.acquire)));
    // The thread blocks soon after it names itself; a few readings see it there.
    var reading = read(id) orelse return error.SkipZigTest;
    var tries: u32 = 0;
    while (!reading.blocked) : (tries += 1) {
        if (tries == 1000) return error.TestUnexpectedResult;
        try std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(1), .awake);
        reading = read(id).?;
    }
    // Linux gives the CPU clock and the state in two reads, the clock first:
    // the reading that first sees the thread blocked may have taken its clock
    // while the thread still ran toward the wait. Every reading after it takes
    // both while the thread waits, so those two must agree.
    const settled = read(id).?;
    const again = read(id).?;
    try std.testing.expect(settled.blocked);
    try std.testing.expect(again.blocked);
    try expect.equal(settled.cpu, again.cpu);
}

test "a thread could run all of an interval it spent blocked, and only its CPU time of one it did not" {
    const ms = testMs;
    try expect.equal(ms(50), couldRun(.{ .cpu = ms(0), .blocked = true }, .{ .cpu = ms(0), .blocked = true }, ms(50)));
    try expect.equal(ms(2), couldRun(.{ .cpu = ms(0), .blocked = false }, .{ .cpu = ms(2), .blocked = false }, ms(50)));
    try expect.equal(ms(2), couldRun(.{ .cpu = ms(0), .blocked = true }, .{ .cpu = ms(2), .blocked = false }, ms(50)));
    try expect.equal(ms(50), couldRun(.{ .cpu = ms(0), .blocked = false }, .{ .cpu = ms(60), .blocked = false }, ms(50)));
    try expect.equal(ms(50), couldRun(null, .{ .cpu = ms(0), .blocked = false }, ms(50)));
}

/// `n` milliseconds, as a test writes its times.
fn testMs(n: i32) Span {
    return aegis.units.Duration(.millisecond, i32).fromRaw(n).convert(.nanosecond, i64, .exact);
}
