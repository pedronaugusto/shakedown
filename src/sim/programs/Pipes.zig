//! The simulation's pipes: a bounded byte buffer between a read end and a
//! write end, each end a handle of its own, as `std.process` makes them for
//! a child's standard streams. A read waits for bytes or for the write end
//! to close (then it is the end of the stream); a write waits for room, and
//! fails with `BrokenPipe` once the read end is closed. Bytes keep their
//! order and are read once.
//!
//! The model never blocks: `read` and `write` answer `null` when the call
//! would wait, and the caller waits on the simulation's readiness and asks
//! again. Every change to a pipe advances `change`, which is what a waiter
//! is woken by.
//!
//! An end handed to a child is the child's own copy of it (`dup`), as a
//! descriptor a process inherits is: a pipe's read side is open while any
//! copy of a read end is, and so is its write side.
//!
//! A terminal is two pipes and a window size, and two ends that each read
//! one pipe and write the other, as a pseudo-terminal's master and slave
//! descriptors do: the master writes what the slave reads and reads what
//! the slave writes, and the slave is a terminal to a program. There is no
//! line discipline: bytes cross as they are written.
//!
//! Handles are values the kernel rejects, so a raw system call on one fails
//! and can never touch a real descriptor: on POSIX, negative numbers below
//! -524288 and above the file system's range; on Windows, kernel-mode
//! values in their own range. A null device (`StdIo.ignore`) is an end too:
//! it reads as an empty stream and takes every write.
const std = @import("std");
const expect = @import("../../expect.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Pipes = @This();

pub const Kind = enum { read, write, null_device, duplex };

pub const End = struct {
    /// The pipe it reads, or writes for a write end.
    pipe: u32,
    kind: Kind,
    /// A duplex end's pipe it writes.
    write_pipe: u32 = 0,
    /// The process that opened this end, closed when it ends; 0 for none.
    owner: u32 = 0,
    open: bool = true,
    /// The terminal this end is a side of, and whether it is its slave's.
    terminal: ?u32 = null,
    slave: bool = false,
};

const Pipe = struct {
    bytes: []u8,
    head: usize = 0,
    len: usize = 0,
    /// Open copies of the read ends and the write ends.
    readers: u32 = 1,
    writers: u32 = 1,
};

/// A terminal's window, in character cells.
pub const Size = struct { rows: u16, cols: u16 };

gpa: Allocator,
capacity: usize,
/// Every end ever issued, by id; an end's id is its index.
ends: std.ArrayList(End) = .empty,
/// The ids of the open ones, in order.
opened: std.ArrayList(u32) = .empty,
pipes: std.ArrayList(Pipe) = .empty,
/// Every terminal's window size, by id.
terminals: std.ArrayList(Size) = .empty,
/// Advanced on every change a waiter may be waiting for.
change: u32 = 0,

/// The most ends one simulation issues.
pub const max_ends = 1 << 19;

/// The longest write that other writers never come into the middle of: what
/// POSIX promises of a pipe on every system (`PIPE_BUF` is no less).
pub const atomic = 512;

pub fn init(gpa: Allocator, capacity: usize) Pipes {
    return .{ .gpa = gpa, .capacity = @max(capacity, 1) };
}

pub fn deinit(p: *Pipes) void {
    for (p.pipes.items) |pipe| p.gpa.free(pipe.bytes);
    p.pipes.deinit(p.gpa);
    p.ends.deinit(p.gpa);
    p.opened.deinit(p.gpa);
    p.terminals.deinit(p.gpa);
    p.* = undefined;
}

/// Room for `n` more ends.
fn reserve(p: *Pipes, n: usize) CreateError!void {
    if (p.ends.items.len + n > max_ends) return error.SystemResources;
    try p.ends.ensureUnusedCapacity(p.gpa, n);
    try p.opened.ensureUnusedCapacity(p.gpa, n);
}

/// The id of a new end, which there is room for.
fn issue(p: *Pipes, new: End) u32 {
    const end_id: u32 = @intCast(p.ends.items.len);
    p.ends.appendAssumeCapacity(new);
    p.opened.appendAssumeCapacity(end_id);
    return end_id;
}

pub const CreateError = error{ OutOfMemory, SystemResources };

/// A new pipe: its read end and its write end.
pub fn create(p: *Pipes, owner_read: u32, owner_write: u32) CreateError![2]Io.File.Handle {
    try p.reserve(2);
    try p.pipes.ensureUnusedCapacity(p.gpa, 1);
    const bytes = try p.gpa.alloc(u8, p.capacity);
    const index: u32 = @intCast(p.pipes.items.len);
    p.pipes.appendAssumeCapacity(.{ .bytes = bytes });
    const read_id = p.issue(.{ .pipe = index, .kind = .read, .owner = owner_read });
    const write_id = p.issue(.{ .pipe = index, .kind = .write, .owner = owner_write });
    return .{ encode(read_id), encode(write_id) };
}

/// A terminal's two ends, `owner`'s: its master and its slave.
pub const Terminal = struct { master: Io.File.Handle, slave: Io.File.Handle };

/// A new terminal of window `size`.
pub fn terminal(p: *Pipes, owner: u32, size: Size) CreateError!Terminal {
    try p.reserve(2);
    try p.terminals.ensureUnusedCapacity(p.gpa, 1);
    try p.pipes.ensureUnusedCapacity(p.gpa, 2);
    const input_bytes = try p.gpa.alloc(u8, p.capacity);
    errdefer p.gpa.free(input_bytes);
    const output_bytes = try p.gpa.alloc(u8, p.capacity);
    const input: u32 = @intCast(p.pipes.items.len);
    p.pipes.appendAssumeCapacity(.{ .bytes = input_bytes });
    p.pipes.appendAssumeCapacity(.{ .bytes = output_bytes });
    const output = input + 1;
    const t: u32 = @intCast(p.terminals.items.len);
    p.terminals.appendAssumeCapacity(size);
    const master = p.issue(.{ .pipe = output, .write_pipe = input, .kind = .duplex, .owner = owner, .terminal = t });
    const slave = p.issue(.{ .pipe = input, .write_pipe = output, .kind = .duplex, .owner = owner, .terminal = t, .slave = true });
    return .{ .master = encode(master), .slave = encode(slave) };
}

/// Another copy of an open end, `owner`'s: the side it is on stays open
/// until every copy is closed.
pub fn dup(p: *Pipes, handle: Io.File.Handle, owner: u32) (CreateError || HandleError)!Io.File.Handle {
    const original = (try p.end(handle)).*;
    try p.reserve(1);
    var copy = original;
    copy.owner = owner;
    const end_id = p.issue(copy);
    switch (original.kind) {
        .read => p.pipes.items[original.pipe].readers += 1,
        .write => p.pipes.items[original.pipe].writers += 1,
        .duplex => {
            p.pipes.items[original.pipe].readers += 1;
            p.pipes.items[original.write_pipe].writers += 1;
        },
        .null_device => {},
    }
    return encode(end_id);
}

/// Whether `handle` is a terminal's slave end, which a program sees as its
/// terminal.
pub fn isTerminal(p: *Pipes, handle: Io.File.Handle) HandleError!bool {
    return (try p.end(handle)).slave;
}

/// The window of the terminal `handle` is a side of.
pub fn windowSize(p: *Pipes, handle: Io.File.Handle) error{ BadHandle, NotTerminalDevice }!Size {
    const t = (try p.end(handle)).terminal orelse return error.NotTerminalDevice;
    return p.terminals.items[t];
}

pub fn setWindowSize(p: *Pipes, handle: Io.File.Handle, size: Size) error{ BadHandle, NotTerminalDevice }!void {
    const t = (try p.end(handle)).terminal orelse return error.NotTerminalDevice;
    p.terminals.items[t] = size;
    p.change +%= 1;
}

/// A null device end: reads end at once, writes vanish.
pub fn nullDevice(p: *Pipes, owner: u32) CreateError!Io.File.Handle {
    try p.reserve(1);
    return encode(p.issue(.{ .pipe = 0, .kind = .null_device, .owner = owner }));
}

/// Whether `handle` is one of this model's ends, open or not.
pub fn owns(handle: Io.File.Handle) bool {
    return decode(handle) != null;
}

pub const HandleError = error{BadHandle};

pub fn end(p: *Pipes, handle: Io.File.Handle) HandleError!*End {
    return p.openEnd(handle) orelse error.BadHandle;
}

/// The open end `handle` names; null for one closed or unknown.
fn openEnd(p: *Pipes, handle: Io.File.Handle) ?*End {
    const end_id = decode(handle) orelse return null;
    if (end_id >= p.ends.items.len) return null;
    const e = &p.ends.items[end_id];
    if (!e.open) return null;
    return e;
}

/// Closes an end; a closed or unknown handle is ignored here. A task's own
/// close of one is a double close, which the simulation's close slot reports
/// (`Core.doubleClose`) before it gets here.
pub fn close(p: *Pipes, handle: Io.File.Handle) void {
    const e = p.openEnd(handle) orelse return;
    e.open = false;
    const at = std.sort.binarySearch(u32, p.opened.items, decode(handle).?, struct {
        fn order(wanted: u32, item: u32) std.math.Order {
            return std.math.order(wanted, item);
        }
    }.order).?;
    _ = p.opened.orderedRemove(at);
    switch (e.kind) {
        .read => p.left(e.pipe, .readers),
        .write => p.left(e.pipe, .writers),
        .duplex => {
            p.left(e.pipe, .readers);
            p.left(e.write_pipe, .writers);
        },
        .null_device => {},
    }
    p.change +%= 1;
}

/// One end fewer on a side of a pipe; after the last on both, nothing can
/// reach its bytes.
fn left(p: *Pipes, index: u32, comptime side: enum { readers, writers }) void {
    const pipe = &p.pipes.items[index];
    @field(pipe, @tagName(side)) -= 1;
    if (pipe.readers != 0 or pipe.writers != 0) return;
    p.gpa.free(pipe.bytes);
    pipe.* = .{ .bytes = &.{}, .readers = 0, .writers = 0 };
}

/// Closes every open end `owner` opened but those in `keep`.
pub fn closeOwned(p: *Pipes, owner: u32, keep: []const Io.File.Handle) void {
    var i: usize = p.opened.items.len;
    while (i > 0) {
        i -= 1;
        const end_id = p.opened.items[i];
        if (p.ends.items[end_id].owner != owner or std.mem.findScalar(Io.File.Handle, keep, encode(end_id)) != null) continue;
        p.close(encode(end_id));
    }
}

pub const ReadError = error{ BadHandle, NotOpenForReading, EndOfStream };

/// Bytes into `data`, in order; null when the pipe is empty and its writer
/// still open. A read into no room reads nothing.
pub fn read(p: *Pipes, handle: Io.File.Handle, data: []const []u8) ReadError!?usize {
    const e = try p.end(handle);
    switch (e.kind) {
        .write => return error.NotOpenForReading,
        .null_device => return error.EndOfStream,
        .read, .duplex => {},
    }
    var room: usize = 0;
    for (data) |d| room += d.len;
    if (room == 0) return 0;
    const pipe = &p.pipes.items[e.pipe];
    if (pipe.len == 0) return if (pipe.writers > 0) null else error.EndOfStream;
    var n: usize = 0;
    for (data) |d| {
        var at: usize = 0;
        while (at < d.len and pipe.len > 0) {
            const run = @min(d.len - at, pipe.len, pipe.bytes.len - pipe.head);
            @memcpy(d[at..][0..run], pipe.bytes[pipe.head..][0..run]);
            pipe.head = (pipe.head + run) % pipe.bytes.len;
            pipe.len -= run;
            at += run;
            n += run;
        }
        if (pipe.len == 0) break;
    }
    if (pipe.len == 0) pipe.head = 0;
    p.change +%= 1;
    return n;
}

pub const WriteError = error{ BadHandle, NotOpenForWriting, BrokenPipe };

/// As many bytes of `header`, then `data` with its last slice `splat`
/// times, as the pipe has room for; null when it has none, or a pipe has not
/// room for all of a write of at most `atomic` bytes that it could hold.
pub fn write(p: *Pipes, handle: Io.File.Handle, header: []const u8, data: []const []const u8, splat: usize) WriteError!?usize {
    const e = try p.end(handle);
    var total: usize = header.len;
    if (data.len > 0) {
        for (data[0 .. data.len - 1]) |d| total += d.len;
        total += data[data.len - 1].len * splat;
    }
    switch (e.kind) {
        .read => return error.NotOpenForWriting,
        .null_device => return total,
        .write, .duplex => {},
    }
    const pipe = &p.pipes.items[if (e.kind == .duplex) e.write_pipe else e.pipe];
    if (pipe.readers == 0) return error.BrokenPipe;
    if (total == 0) return 0;
    if (pipe.len == pipe.bytes.len) return null;
    if (e.kind == .write and total <= @min(atomic, pipe.bytes.len) and total > pipe.bytes.len - pipe.len) return null;
    var n: usize = 0;
    n += put(pipe, header);
    if (data.len > 0 and n == header.len) {
        for (data[0 .. data.len - 1]) |d| {
            const put_n = put(pipe, d);
            n += put_n;
            if (put_n < d.len) break;
        } else {
            const last = data[data.len - 1];
            var i: usize = 0;
            while (i < splat) : (i += 1) {
                const put_n = put(pipe, last);
                n += put_n;
                if (put_n < last.len) break;
            }
        }
    }
    p.change +%= 1;
    return n;
}

fn put(pipe: *Pipe, bytes: []const u8) usize {
    var n: usize = 0;
    while (n < bytes.len and pipe.len < pipe.bytes.len) {
        const tail = (pipe.head + pipe.len) % pipe.bytes.len;
        const run = @min(bytes.len - n, pipe.bytes.len - pipe.len, pipe.bytes.len - tail);
        @memcpy(pipe.bytes[tail..][0..run], bytes[n..][0..run]);
        pipe.len += run;
        n += run;
    }
    return n;
}

/// Bytes waiting in the pipe of a read end.
pub fn buffered(p: *Pipes, handle: Io.File.Handle) HandleError!usize {
    const e = try p.end(handle);
    return if (e.kind == .read or e.kind == .duplex) p.pipes.items[e.pipe].len else 0;
}

/// An end's id, as a trace names it on every system.
pub fn id(handle: Io.File.Handle) ?u32 {
    return decode(handle);
}

// Handles.

const posix_base: i32 = -524_288;

pub fn encode(end_id: u32) Io.File.Handle {
    if (builtin.target.os.tag == .windows) return @ptrFromInt(windows_base + @as(usize, end_id) * 4);
    return posix_base - @as(i32, @intCast(end_id));
}

fn decode(raw: Io.File.Handle) ?u32 {
    if (builtin.target.os.tag == .windows) {
        const value = @intFromPtr(raw); // safe: an opaque handle, never dereferenced
        if (value < windows_base or value % 4 != 0) return null;
        const end_id = (value - windows_base) / 4;
        return if (end_id < max_ends) @intCast(end_id) else null;
    }
    if (raw > posix_base) return null;
    const end_id = @as(i64, posix_base) - raw;
    return if (end_id < max_ends) @intCast(end_id) else null;
}

/// Below the file system's handles (`fs/Model.encode`), above the processes'
/// (`Model.encodePid`), in a pointer of 32 bits as in one of 64.
const windows_base: usize = std.math.maxInt(usize) - 0x8fff_ffff;

test "bytes cross a pipe in order, and a closed writer ends the stream" {
    var p: Pipes = .init(std.testing.allocator, 8);
    defer p.deinit();
    const ends = try p.create(0, 0);
    try expect.equal(@as(?usize, 5), try p.write(ends[1], "ab", &.{ "c", "de" }, 1));
    try expect.equal(@as(?usize, 3), try p.write(ends[1], "", &.{"xyx"}, 1));
    try expect.equal(@as(?usize, null), try p.write(ends[1], "z", &.{}, 1));
    var a: [3]u8 = undefined;
    var b: [10]u8 = undefined;
    try expect.equal(@as(?usize, 8), try p.read(ends[0], &.{ &a, &b }));
    try std.testing.expectEqualStrings("abc", &a);
    try std.testing.expectEqualStrings("dexyx", b[0..5]);
    try expect.equal(@as(?usize, null), try p.read(ends[0], &.{&b}));
    p.close(ends[1]);
    try expect.failure(error.EndOfStream, p.read(ends[0], &.{&b}));
    try expect.failure(error.BadHandle, p.write(ends[1], "a", &.{}, 1));
}

test "a closed reader breaks the pipe, and handles never decode as another's" {
    var p: Pipes = .init(std.testing.allocator, 4);
    defer p.deinit();
    const ends = try p.create(7, 7);
    const null_end = try p.nullDevice(0);
    try expect.equal(@as(?usize, 3), try p.write(null_end, "abc", &.{}, 1));
    var b: [4]u8 = undefined;
    try expect.failure(error.EndOfStream, p.read(null_end, &.{&b}));
    p.closeOwned(7, &.{});
    try expect.failure(error.BadHandle, p.write(ends[1], "a", &.{}, 1));
    const again = try p.create(0, 0);
    p.close(again[0]);
    try expect.failure(error.BrokenPipe, p.write(again[1], "a", &.{}, 1));
    try std.testing.expect(!owns(Io.File.stdout().handle));
    try std.testing.expect(owns(again[1]));
}

test "a copy of an end keeps its side open, and a terminal crosses both ways" {
    var p: Pipes = .init(std.testing.allocator, 8);
    defer p.deinit();
    const ends = try p.create(0, 0);
    const copy = try p.dup(ends[1], 3);
    p.close(ends[1]);
    var b: [4]u8 = undefined;
    try expect.equal(@as(?usize, null), try p.read(ends[0], &.{&b}));
    try expect.equal(@as(?usize, 2), try p.write(copy, "hi", &.{}, 1));
    p.closeOwned(3, &.{});
    try expect.equal(@as(?usize, 2), try p.read(ends[0], &.{&b}));
    try expect.failure(error.EndOfStream, p.read(ends[0], &.{&b}));

    const t = try p.terminal(0, .{ .rows = 24, .cols = 80 });
    try expect.equal(@as(?usize, 1), try p.write(t.master, "a", &.{}, 1));
    try expect.equal(@as(?usize, 1), try p.read(t.slave, &.{&b}));
    try expect.equal(@as(?usize, 1), try p.write(t.slave, "b", &.{}, 1));
    try expect.equal(@as(?usize, 1), try p.read(t.master, &.{&b}));
    try expect.equal(@as(u8, 'b'), b[0]);
    try std.testing.expect(try p.isTerminal(t.slave));
    try std.testing.expect(!try p.isTerminal(t.master));
    try p.setWindowSize(t.master, .{ .rows = 50, .cols = 132 });
    try expect.equal(@as(u16, 132), (try p.windowSize(t.slave)).cols);
    try expect.failure(error.NotTerminalDevice, p.windowSize(ends[0]));
    // The master reads the end once every copy of the slave is closed.
    _ = try p.dup(t.slave, 5);
    p.close(t.slave);
    try expect.equal(@as(?usize, null), try p.read(t.master, &.{&b}));
    p.closeOwned(5, &.{});
    try expect.failure(error.EndOfStream, p.read(t.master, &.{&b}));
}

test "a short write waits for room for all of it, and a long one takes what there is" {
    var p: Pipes = .init(std.testing.allocator, 4096);
    defer p.deinit();
    const ends = try p.create(0, 0);
    var bytes: [4000]u8 = @splat('a');
    try expect.equal(@as(?usize, 4000), try p.write(ends[1], &bytes, &.{}, 1));
    try expect.equal(@as(?usize, null), try p.write(ends[1], "", &.{"record--"}, 25));
    try expect.equal(@as(?usize, 96), try p.write(ends[1], bytes[0..600], &.{}, 1));
    _ = try p.read(ends[0], &.{bytes[0..200]});
    try expect.equal(@as(?usize, 200), try p.write(ends[1], "", &.{"record--"}, 25));
    // One longer than the pipe is waited for in parts, or it never ends.
    var small: Pipes = .init(std.testing.allocator, 4);
    defer small.deinit();
    const few = try small.create(0, 0);
    try expect.equal(@as(?usize, 4), try small.write(few[1], "longer", &.{}, 1));
}

test "a pipe with both sides closed keeps no bytes" {
    var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var p: Pipes = .init(counting.allocator(), 64 * 1024);
    defer p.deinit();
    for (0..1000) |i| {
        const ends = try p.create(1, 2);
        const copy = try p.dup(ends[1], 3);
        p.closeOwned(1, &.{});
        p.close(ends[1]);
        if (i % 2 == 0) p.close(copy) else p.closeOwned(3, &.{});
        try std.testing.expect(p.opened.items.len == 0);
    }
    try std.testing.expect(counting.allocated_bytes - counting.freed_bytes < 1 << 20);
}
