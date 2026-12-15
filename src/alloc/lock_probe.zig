//! An allocator that counts the calls made while a lock is held.
//!
//! A section that must be bounded, because another thread waits on its
//! lock, must not allocate: an allocation can take the system's own locks
//! and as long as it likes. Give the probe the lock, run the code, and read
//! how many of its allocator calls found the lock held. `Counting` counts
//! and fails calls but cannot look at anything else when one is made; the
//! probe asks the lock at every call and keeps the first offender with its
//! frames.
//!
//! The lock is read, never taken, and a lock does not say who holds it: the
//! probe reports a call made while *anyone* held the lock. That is the
//! question for a lock the code under test takes itself, with the test on
//! one thread, and for any lock where no allocation at all is the contract.
//! Calls pass through to the child unchanged.
//!
//! The probe is made for its lock's type and holds a pointer of that type,
//! so the lock is asked through its own API and no pointer to it is ever
//! made from an erased one.
//!
//! Thread-safe.
const std = @import("std");
const aegis = @import("aegis");
/// Calls counted.
const Tally = aegis.units.Count(struct {}, usize);

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// A probe of a `Lock`: an aegis `Guarded`, `BlockingGuarded` or
/// `Order.Ordered`, asked with its own `isHeld`; a `std.atomic.Value(bool)`,
/// a flag true while held; a `std.Io.Mutex`; or a `std.atomic.Mutex`.
pub fn LockProbe(comptime Lock: type) type {
    comptime if (!knows(Lock)) @compileError("LockProbe asks an aegis Guarded, BlockingGuarded or Order.Ordered, a std.atomic.Value(bool), a std.Io.Mutex or a std.atomic.Mutex; not " ++ @typeName(Lock));
    return struct {
        const Self = @This();

        /// A call made with the lock held.
        pub const Offender = struct {
            call: Call,
            /// The length asked for, or the block's length for a free.
            len: usize,
            /// The frames of the call, innermost first.
            stack: [16]usize = @splat(0),
            stack_len: u8 = 0,

            /// The call as a line and its frames.
            pub fn format(o: Offender, w: *std.Io.Writer) std.Io.Writer.Error!void {
                try w.print("{t} of {d} bytes\n", .{ o.call, o.len });
                if (o.stack_len == 0) return;
                var copy = o.stack;
                try w.print("called at:\n{f}", .{std.debug.FormatStackTrace{ .stack_trace = .{ .return_addresses = copy[0..o.stack_len], .skipped = .unknown } }});
            }
        };

        pub const Call = enum { alloc, resize, remap, free };

        /// Private: where the memory comes from and goes back to.
        child: Allocator,
        /// Private: the lock asked at every call. It must outlive the probe.
        lock: *const Lock,
        /// Private: every call, and those made with the lock held.
        total: aegis.Atomic(Tally) = .init(.fromRaw(0)),
        locked: aegis.Atomic(Tally) = .init(.fromRaw(0)),
        /// Private: the first call made with the lock held.
        first: aegis.Guarded(?Offender) = .init(null),

        pub fn init(child: Allocator, lock: *const Lock) Self {
            return .{ .child = child, .lock = lock };
        }

        /// The allocator. `p` must not move while it is in use.
        pub fn allocator(p: *Self) Allocator {
            return .{ .ptr = p, .vtable = &vtable };
        }

        /// Every call made through the allocator.
        pub fn calls(p: *const Self) usize {
            return p.total.load(.acquire).raw();
        }

        /// The calls made with the lock held.
        pub fn underLock(p: *const Self) usize {
            return p.locked.load(.acquire).raw();
        }

        /// The first call made with the lock held.
        pub fn firstOffender(p: *Self) ?Offender {
            var held = p.first.acquire();
            defer held.deinit();
            return held.value().*;
        }

        /// Passes when no call found the lock held, and fails when none was made at
        /// all: a probe the code never reached proves nothing.
        pub fn expectNone(p: *Self) error{TestUnexpectedResult}!void {
            if (p.calls() == 0) {
                say("the probe saw no allocator call at all", .{});
                return error.TestUnexpectedResult;
            }
            const n = p.underLock();
            if (n == 0) return;
            const first = p.firstOffender().?; // a count above zero is published after the first offender
            say("{d} of {d} allocator calls found the lock held; the first was {f}", .{ n, p.calls(), first });
            return error.TestUnexpectedResult;
        }

        const vtable: Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn of(ptr: *anyopaque) *Self {
            return @ptrCast(@alignCast(ptr)); // the vtable is only ever paired with a *Self
        }

        fn note(p: *Self, call: Call, len: usize, ret_addr: usize) void {
            _ = p.total.fetchAddWrapping(.fromRaw(1), .monotonic);
            if (!isHeld(Lock, p.lock)) return;
            var offender: Offender = .{ .call = call, .len = len };
            const trace = std.debug.captureCurrentStackTrace(.{ .first_address = ret_addr }, &offender.stack);
            offender.stack_len = @intCast(trace.return_addresses.len); // safe: at most the 16 frames of `stack`
            {
                var held = p.first.acquire();
                defer held.deinit();
                if (held.value().* == null) held.value().* = offender;
            }
            // After the offender is kept, so a reader that sees the count finds it.
            _ = p.locked.fetchAddWrapping(.fromRaw(1), .release);
        }

        fn alloc(ptr: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
            of(ptr).note(.alloc, len, ret_addr);
            return of(ptr).child.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ptr: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
            of(ptr).note(.resize, new_len, ret_addr);
            return of(ptr).child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ptr: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            of(ptr).note(.remap, new_len, ret_addr);
            return of(ptr).child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ptr: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
            of(ptr).note(.free, memory.len, ret_addr);
            of(ptr).child.rawFree(memory, alignment, ret_addr);
        }
    };
}

/// Whether `LockProbe` can ask a `Lock`.
fn knows(comptime Lock: type) bool {
    return std.meta.hasMethod(Lock, "isHeld") or stdAsker(Lock) != null;
}

/// Whether `lock` is held now, asked through its own API.
fn isHeld(comptime Lock: type, lock: *const Lock) bool {
    if (comptime stdAsker(Lock)) |ask| return ask(lock);
    return lock.isHeld();
}

/// The question for a std lock, which has no `isHeld`: the one of `std_askers`
/// that takes a pointer to it.
fn stdAsker(comptime Lock: type) ?fn (*const Lock) bool {
    inline for (std_askers) |ask| {
        if (@TypeOf(ask) == fn (*const Lock) bool) return ask;
    }
    return null;
}

const std_askers = .{ flagHeld, mutexHeld, spinMutexHeld };

/// An atomic flag, true while held.
fn flagHeld(lock: *const std.atomic.Value(bool)) bool {
    return lock.load(.acquire);
}

fn mutexHeld(lock: *const std.Io.Mutex) bool {
    return lock.state.load(.acquire) != .unlocked;
}

fn spinMutexHeld(lock: *const std.atomic.Mutex) bool {
    return @atomicLoad(std.atomic.Mutex, lock, .acquire) == .locked;
}

/// A report goes through `std.log`, scope `.shakedown`, as a warning: the
/// program's log function decides where it goes and what a refused write
/// means, and a test that expects the failure is not failed by the log.
fn say(comptime fmt: []const u8, args: anytype) void {
    std.log.scoped(.shakedown).warn(fmt, args);
}
