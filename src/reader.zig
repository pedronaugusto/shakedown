//! `expectReader`: an `std.Io.Reader` does what std's functions over it
//! count on, whatever its buffer and however slowly its source gives.
//!
//! A reader implements a few functions, and std builds the rest over them:
//! `peek`, `take`, `takeDelimiter`, `readSliceShort` and the others. What
//! those need of an implementation shows only at certain sizes: a delimiter
//! past the buffer, a stream that ends on a buffer's last byte, a source that
//! gives a byte at a time. So the check reads the same bytes over again, with
//! each operation, each buffer and each amount asked for, every time from a
//! fresh reader, and says which operation went wrong, over which buffer, and
//! where in the stream.
//!
//! What it holds a reader to is std's (Io/Reader.zig):
//!
//! - The bytes come in order and none is missing, repeated or added.
//! - A call gives no more than it was asked for. One that gives nothing has
//!   not ended the stream: only `error.EndOfStream` has, and it is the answer
//!   again however often it is asked for. `readVec` turns an end that follows
//!   bytes into a short read, and counts on being told once more.
//! - `readSliceShort` and `discardShort` stop short at the end and nowhere
//!   else.
//! - `peek` moves nothing, and `take` past the end leaves what there is.
//! - A delimiter the buffer has no room for is `error.StreamTooLong`, "as if
//!   this function was never called". std finds out by writing one byte to a
//!   writer that refuses it, so a reader must not count a refused byte as
//!   read, nor answer nothing for ever.
//!
//! Where std's own readers differ the check takes either: when exactly the
//! bytes that fill the buffer are left, with no delimiter among them, a reader
//! may say that the stream ended or that the buffer is full.
//!
//! What it cannot see: a source that fails, and calls made from two tasks.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The buffers tried, and what is kept of a failure.
pub const ReaderOptions = struct {
    /// The buffers the reader is made with, by size. A reader that needs a
    /// least size, or has none, is given only what it takes.
    buffers: []const usize = &.{ 0, 1, 2, 3, 16, 64, 4096 },
    /// Bytes of its buffer the reader keeps for itself, as a decompressor
    /// keeps its window: `peek`, `take` and the delimiters ask for no more
    /// than the rest. 1 for a reader that only ever fills its own buffer, and
    /// so cannot say that it is full: over it, a delimiter search std makes
    /// in a full buffer never returns.
    reserved: usize = 0,
    /// Filled when the reader breaks the contract, if given, and then nothing
    /// is printed.
    diagnostics: ?*ReaderReport = null,
};

/// `ContractBroken`: the reader did something std does not allow (reported).
/// `InvalidOptions`: no buffer to try.
pub const ReaderError = error{ ContractBroken, InvalidOptions };

/// The call a reader got wrong, and how.
pub const ReaderReport = struct {
    operation: Operation = .stream,
    /// What it was asked for: a number of bytes, `maxInt(usize)` when
    /// unlimited, or for a delimiter's operation the delimiter.
    argument: usize = 0,
    /// The size of the buffer given to `setUp`.
    buffer: usize = 0,
    /// The most the reader's source gave at a time.
    pace: Io.Limit = .unlimited,
    /// Bytes read before the call.
    position: usize = 0,
    wrong: Wrong = .ended_early,

    /// The functions of `std.Io.Reader` called.
    pub const Operation = enum {
        stream,
        readSliceShort,
        peek,
        take,
        takeDelimiterInclusive,
        takeDelimiterExclusive,
        takeDelimiter,
        discard,
        discardShort,
    };

    pub const Wrong = union(enum) {
        /// The byte at `at` in the stream is another.
        byte: struct { at: usize, expected: u8, actual: u8 },
        /// Another number of bytes than the call must give, or say it gave.
        length: struct { expected: usize, actual: usize },
        /// The stream ended with bytes left.
        ended_early,
        /// Bytes came after the last one.
        past_end,
        /// `StreamTooLong`, for an answer that fits the buffer.
        too_long,
        /// An answer, where only `StreamTooLong` is one.
        not_too_long,
        /// What follows the call is not the bytes it had to leave.
        moved,
        /// The call failed with another error.
        failed: anyerror,
        /// One of the reader's functions gave more than its limit.
        over_limit: struct { limit: usize, given: usize },
        /// The reader's `stream` counted a byte its writer had refused.
        counted_refused,
        /// The reader's functions gave nothing, call after call, and never
        /// said the stream had ended.
        idle,
        /// The reader's `rebase` returned without the room asked of it.
        no_room,
        /// The reader left `seek` past `end`, or `end` past its buffer.
        outside_buffer,
    };

    pub fn format(r: ReaderReport, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{t}(", .{r.operation});
        switch (r.operation) {
            .takeDelimiterInclusive, .takeDelimiterExclusive, .takeDelimiter => try w.print("0x{x}", .{r.argument}),
            else => if (r.argument == unlimited) try w.writeAll("unlimited") else try w.print("{d}", .{r.argument}),
        }
        try w.print(") at byte {d}, over a buffer of {d}", .{ r.position, r.buffer });
        if (r.pace.toInt()) |n| try w.print(" and a source that gives {d} at a time", .{n});
        try w.writeAll(": ");
        switch (r.wrong) {
            .byte => |b| try w.print("byte {d} is 0x{x}, not 0x{x}", .{ b.at, b.actual, b.expected }),
            .length => |l| try w.print("{d} bytes, not {d}", .{ l.actual, l.expected }),
            .ended_early => try w.writeAll("the stream ended with bytes left"),
            .past_end => try w.writeAll("bytes came after the last one"),
            .too_long => try w.writeAll("StreamTooLong, for an answer that fits the buffer"),
            .not_too_long => try w.writeAll("an answer, where only StreamTooLong is one"),
            .moved => try w.writeAll("what follows is not the bytes it had to leave"),
            .failed => |err| try w.print("it failed with {t}", .{err}),
            .over_limit => |o| try w.print("the reader gave {d} bytes for a limit of {d}", .{ o.given, o.limit }),
            .counted_refused => try w.writeAll("the reader counted a byte its writer had refused"),
            .idle => try w.writeAll("the reader gave nothing, call after call, and never said the stream had ended"),
            .no_room => try w.writeAll("the reader's rebase made too little room"),
            .outside_buffer => try w.writeAll("the reader's seek and end are outside its buffer"),
        }
    }
};

/// Holds the reader `ctx` makes to std's contract, `expected` being every
/// byte it must give. `ctx` is a pointer to a struct with:
///
///     fn setUp(ctx, gpa: Allocator, buffer: []u8, pace: Io.Limit) !*Io.Reader   a fresh reader, at its first byte
///     fn tearDown(ctx, gpa: Allocator) void                                     frees what both left
///
/// `buffer` is for the reader made. `pace` is the most the reader's source may
/// give at a time, no limit or one byte: `std.testing.Reader` is such a source,
/// by its `artificial_limit`. A reader with no source under it has no use for
/// it. `tearDown` follows every `setUp` that succeeded, and an error of `setUp`
/// is returned as it is.
///
/// Give bytes longer than the smaller buffers and, for a reader that works in
/// blocks, longer than a block: the time is theirs times the buffers'.
pub fn expectReader(gpa: Allocator, ctx: anytype, expected: []const u8, options: ReaderOptions) anyerror!void {
    if (options.buffers.len == 0) return error.InvalidOptions;
    for (options.buffers) |size| {
        const buffer = try gpa.alloc(u8, size);
        defer gpa.free(buffer);
        for ([_]Io.Limit{ .unlimited, .limited(1) }) |pace| {
            for (std.enums.values(ReaderReport.Operation)) |operation| switch (operation) {
                .take => {}, // `peek`'s run takes what it peeked at
                .takeDelimiterInclusive, .takeDelimiterExclusive, .takeDelimiter => for (delimiters(expected)) |delimiter| {
                    if (delimiter) |byte| try once(gpa, ctx, expected, options, buffer, pace, operation, .{ .delimiter = byte });
                },
                .stream, .readSliceShort, .peek, .discard, .discardShort => for (std.enums.values(Amount)) |amount| {
                    try once(gpa, ctx, expected, options, buffer, pace, operation, .{ .amount = amount });
                },
            };
        }
    }
}

/// What a limit of `.unlimited` is as a number.
const unlimited = std.math.maxInt(usize);

/// How much a call asks for.
const Amount = enum {
    one,
    three,
    /// All of the buffer but `ReaderOptions.reserved`.
    reach,
    past_buffer,
    /// Every byte there is: the end is reached exactly, and not seen.
    whole,
    past_whole,
    unlimited,
};

const Ask = union(enum) { amount: Amount, delimiter: u8 };

/// The first byte, the byte first met furthest in, which most buffers do not
/// reach, and one that is not there: each null when there is none.
fn delimiters(expected: []const u8) [3]?u8 {
    var seen: [256]bool = @splat(false);
    var last: ?u8 = null;
    for (expected) |byte| {
        if (seen[byte]) continue;
        seen[byte] = true;
        last = byte;
    }
    const absent: ?u8 = for (seen, 0..) |there, byte| {
        if (!there) break @as(u8, @intCast(byte)); // safe: 256 of them
    } else null;
    return .{ if (expected.len == 0) null else expected[0], last, absent };
}

/// One operation, repeated over a fresh reader until the stream has ended
/// twice.
fn once(gpa: Allocator, ctx: anytype, expected: []const u8, options: ReaderOptions, buffer: []u8, pace: Io.Limit, operation: ReaderReport.Operation, ask: Ask) anyerror!void {
    const r: *Io.Reader = try ctx.setUp(gpa, buffer, pace);
    defer ctx.tearDown(gpa);
    const reach = r.buffer.len -| options.reserved;
    const argument: usize = switch (ask) {
        .delimiter => |byte| byte,
        .amount => |amount| switch (amount) {
            .one => 1,
            .three => 3,
            .reach => reach,
            .past_buffer => r.buffer.len + 1,
            .whole => expected.len,
            .past_whole => expected.len + 1,
            .unlimited => unlimited,
        },
    };
    const makes = switch (operation) {
        .stream, .discard => argument != 0,
        .readSliceShort, .discardShort => argument != 0 and argument != unlimited,
        .peek, .take => argument != 0 and argument <= reach,
        .takeDelimiterInclusive, .takeDelimiterExclusive, .takeDelimiter => reach != 0 or options.reserved == 0,
    };
    if (!makes) return;
    var guard: Guard = undefined;
    guard = .{ .itself = &guard, .inner = r.vtable };
    r.vtable = &guard.vtable;
    defer r.vtable = guard.inner;
    var walk: Walk = .{ .r = r, .guard = &guard, .expected = expected, .operation = operation };
    const result: anyerror!void = switch (operation) {
        .stream => walk.streams(gpa, argument),
        .readSliceShort => walk.readsSlices(gpa, argument),
        .peek, .take => walk.peeksAndTakes(argument),
        .takeDelimiterInclusive, .takeDelimiterExclusive, .takeDelimiter => walk.delimits(operation, @intCast(argument), reach, options.reserved != 0), // safe: a delimiter
        .discard => walk.discards(argument),
        .discardShort => walk.discardsShort(argument),
    };
    result catch |err| {
        if (err != error.ContractBroken) return err;
        tell(options, .{
            .operation = walk.operation,
            .argument = argument,
            .buffer = buffer.len,
            .pace = pace,
            .position = walk.position,
            .wrong = walk.wrong,
        });
        return err;
    };
}

const Broken = error{ContractBroken};

/// The reader on its way through the expected bytes.
const Walk = struct {
    r: *Io.Reader,
    guard: *Guard,
    expected: []const u8,
    /// Bytes read so far.
    at: usize = 0,
    /// The call judged, and `at` before it.
    operation: ReaderReport.Operation,
    position: usize = 0,
    wrong: ReaderReport.Wrong = .ended_early,

    fn begin(walk: *Walk, operation: ReaderReport.Operation) void {
        walk.operation = operation;
        walk.position = walk.at;
    }

    /// The failure kept for the report: what the guard saw underneath, when
    /// it is why the call failed, or `wrong`.
    fn broke(walk: *Walk, wrong: ReaderReport.Wrong) Broken {
        walk.wrong = walk.guard.found orelse wrong;
        return error.ContractBroken;
    }

    fn left(walk: *const Walk) []const u8 {
        return walk.expected[walk.at..];
    }

    /// `bytes` are the next ones due.
    fn same(walk: *Walk, bytes: []const u8) Broken!void {
        const due = walk.left();
        if (bytes.len > due.len) return walk.broke(.past_end);
        if (std.mem.findDiff(u8, due[0..bytes.len], bytes)) |i| {
            return walk.broke(.{ .byte = .{ .at = walk.at + i, .expected = due[i], .actual = bytes[i] } });
        }
    }

    fn gave(walk: *Walk, bytes: []const u8) Broken!void {
        try walk.same(bytes);
        walk.at += bytes.len;
    }

    /// The call said the stream has ended.
    fn ended(walk: *Walk) Broken!void {
        if (walk.at != walk.expected.len) return walk.broke(.ended_early);
    }

    /// Reads on for `n` bytes, or to the end when fewer are left, and past it:
    /// they are the ones the call judged had to leave.
    fn follows(walk: *Walk, n: usize) Broken!void {
        const to_end = n > walk.left().len;
        var remaining = @min(n, walk.left().len);
        var some: [64]u8 = undefined;
        while (remaining > 0) {
            const into = some[0..@min(remaining, some.len)];
            const got = walk.r.readSliceShort(into) catch |err| return walk.broke(.{ .failed = err });
            if (got != into.len or !std.mem.eql(u8, into, walk.left()[0..got])) return walk.broke(.moved);
            walk.at += got;
            remaining -= got;
        }
        if (!to_end) return;
        const more = walk.r.readSliceShort(some[0..1]) catch |err| return walk.broke(.{ .failed = err });
        if (more != 0) return walk.broke(.past_end);
    }

    fn streams(walk: *Walk, gpa: Allocator, limit: usize) anyerror!void {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var over = false;
        while (true) {
            walk.begin(.stream);
            out.clearRetainingCapacity();
            const n = walk.r.stream(&out.writer, .limited(limit)) catch |err| switch (err) {
                error.EndOfStream => {
                    try walk.ended();
                    if (over) return;
                    over = true;
                    continue;
                },
                error.ReadFailed, error.WriteFailed => return walk.broke(.{ .failed = err }),
            };
            if (n != out.written().len) return walk.broke(.{ .length = .{ .expected = out.written().len, .actual = n } });
            try walk.gave(out.written());
        }
    }

    fn readsSlices(walk: *Walk, gpa: Allocator, size: usize) anyerror!void {
        const into = try gpa.alloc(u8, size);
        defer gpa.free(into);
        var over = false;
        while (true) {
            walk.begin(.readSliceShort);
            const n = walk.r.readSliceShort(into) catch |err| return walk.broke(.{ .failed = err });
            const due = @min(size, walk.left().len);
            if (n != due) return walk.broke(.{ .length = .{ .expected = due, .actual = n } });
            try walk.gave(into[0..n]);
            if (n == size) continue;
            if (over) return;
            over = true;
        }
    }

    fn peeksAndTakes(walk: *Walk, n: usize) Broken!void {
        while (walk.left().len >= n) {
            walk.begin(.peek);
            try walk.same(walk.r.peek(n) catch |err| return walk.refused(err));
            walk.begin(.take);
            try walk.gave(walk.r.take(n) catch |err| return walk.refused(err));
        }
        walk.begin(.peek);
        if (walk.r.peek(n)) |_| return walk.broke(.past_end) else |err| try walk.isEnd(err);
        const still = walk.r.peek(walk.left().len) catch return walk.broke(.moved);
        if (!std.mem.eql(u8, walk.left(), still)) return walk.broke(.moved);
        walk.begin(.take);
        if (walk.r.take(n)) |_| return walk.broke(.past_end) else |err| try walk.isEnd(err);
        try walk.follows(unlimited);
    }

    /// The failure of a call whose bytes are all there.
    fn refused(walk: *Walk, err: Io.Reader.Error) Broken {
        return switch (err) {
            error.EndOfStream => walk.broke(.ended_early),
            error.ReadFailed => walk.broke(.{ .failed = err }),
        };
    }

    fn isEnd(walk: *Walk, err: Io.Reader.Error) Broken!void {
        return switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => walk.broke(.{ .failed = err }),
        };
    }

    /// `cramped`: the reader has bytes of its buffer reserved, and is not
    /// asked for a delimiter that lies past the rest.
    fn delimits(walk: *Walk, operation: ReaderReport.Operation, delimiter: u8, reach: usize, cramped: bool) Broken!void {
        var over = false;
        while (true) {
            walk.begin(operation);
            const due = walk.left();
            const found = std.mem.findScalar(u8, due[0..@min(due.len, reach)], delimiter);
            if (cramped and found == null and due.len >= reach) {
                try walk.follows(reach + 1);
                continue;
            }
            const bytes = delimited(walk.r, operation, delimiter) catch |err| {
                switch (err) {
                    error.StreamTooLong => {
                        if (found != null or due.len < reach) return walk.broke(.too_long);
                        try walk.follows(reach + 1);
                    },
                    error.EndOfStream => {
                        // Only the inclusive one refuses bytes that end undelimited.
                        const refuses = operation == .takeDelimiterInclusive and found == null and due.len <= reach;
                        if (due.len != 0 and !refuses) return walk.broke(.ended_early);
                        try walk.follows(unlimited);
                    },
                    error.ReadFailed => return walk.broke(.{ .failed = err }),
                }
                if (due.len != 0) continue;
                if (over) return;
                over = true;
                continue;
            };
            if (due.len == 0) return walk.broke(.past_end);
            if (found == null and due.len > reach) return walk.broke(.not_too_long);
            if (found == null and operation == .takeDelimiterInclusive) return walk.broke(.past_end);
            const undelimited = found orelse due.len;
            const length = if (operation == .takeDelimiterInclusive) undelimited + 1 else undelimited;
            if (bytes.len != length) return walk.broke(.{ .length = .{ .expected = length, .actual = bytes.len } });
            try walk.gave(bytes);
            if (found == null) continue;
            switch (operation) {
                .takeDelimiter => walk.at += 1,
                .takeDelimiterExclusive => try walk.follows(1), // the delimiter, left where it was
                else => {},
            }
        }
    }

    fn discards(walk: *Walk, limit: usize) Broken!void {
        var over = false;
        while (true) {
            walk.begin(.discard);
            // What was buffered is gone when the end is met behind it, and
            // `discard` has no way to count it.
            const held = walk.r.bufferedLen();
            const n = walk.r.discard(.limited(limit)) catch |err| {
                try walk.isEnd(err);
                if (held > walk.left().len) return walk.broke(.past_end);
                walk.at += held;
                try walk.ended();
                if (over) return;
                over = true;
                continue;
            };
            try walk.skipped(n);
        }
    }

    fn discardsShort(walk: *Walk, size: usize) Broken!void {
        var over = false;
        while (true) {
            walk.begin(.discardShort);
            const n = walk.r.discardShort(size) catch |err| return walk.broke(.{ .failed = err });
            const due = @min(size, walk.left().len);
            if (n != due) return walk.broke(.{ .length = .{ .expected = due, .actual = n } });
            try walk.skipped(n);
            if (n == size) continue;
            if (over) return;
            over = true;
        }
    }

    /// `n` bytes were discarded: the one after them is next.
    fn skipped(walk: *Walk, n: usize) Broken!void {
        if (n > walk.left().len) return walk.broke(.past_end);
        walk.at += n;
        try walk.follows(1);
    }
};

/// The three functions that take up to a delimiter, as one: `takeDelimiter`'s
/// null is the end of the stream.
fn delimited(r: *Io.Reader, operation: ReaderReport.Operation, delimiter: u8) Io.Reader.DelimiterError![]u8 {
    switch (operation) {
        .takeDelimiterInclusive => return r.takeDelimiterInclusive(delimiter),
        .takeDelimiterExclusive => return r.takeDelimiterExclusive(delimiter),
        .takeDelimiter => return (try r.takeDelimiter(delimiter)) orelse error.EndOfStream,
        .stream, .readSliceShort, .peek, .take, .discard, .discardShort => unreachable, // unreachable: `once` calls it for the three
    }
}

/// Stands between std's functions and the reader's own. std asserts what a
/// reader returns and calls one that gives nothing until it gives something,
/// so a reader that is wrong there would panic or hang the test; here it is a
/// finding, and the call under way fails with `error.ReadFailed`.
///
/// The reader has its own functions back while one of them runs, for one that
/// calls another through its interface, and may change them.
const Guard = struct {
    vtable: Io.Reader.VTable = .{ .stream = stream, .discard = discard, .readVec = readVec, .rebase = rebase },
    /// This guard: the reader holds its `vtable` as a constant.
    itself: *Guard,
    inner: *const Io.Reader.VTable,
    /// Calls in a row that gave nothing.
    idle: u32 = 0,
    found: ?ReaderReport.Wrong = null,

    /// Far more calls than a source of one byte at a time needs to fill a
    /// block a reader hands on whole.
    const max_idle = 1 << 20;

    fn enter(r: *Io.Reader) *Guard {
        const g: *const Guard = @alignCast(@fieldParentPtr("vtable", r.vtable)); // `once` put it there, and `leave` puts it back
        r.vtable = g.inner;
        return g.itself;
    }

    fn leave(g: *Guard, r: *Io.Reader) void {
        g.inner = r.vtable;
        r.vtable = &g.vtable;
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const held = r.bufferedLen();
        const g = enter(r);
        defer g.leave(r);
        const n = try g.inner.stream(r, w, limit);
        if (n > 0 and w.vtable == Io.Writer.failing.vtable) return g.find(.counted_refused);
        return g.judge(r, held, n, @backingInt(limit));
    }

    fn discard(r: *Io.Reader, limit: Io.Limit) Io.Reader.Error!usize {
        const held = r.bufferedLen();
        const g = enter(r);
        defer g.leave(r);
        const n = try g.inner.discard(r, limit);
        return g.judge(r, held, n, @backingInt(limit));
    }

    fn readVec(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const held = r.bufferedLen();
        var room: usize = 0;
        for (data) |part| room += part.len;
        const g = enter(r);
        defer g.leave(r);
        const n = try g.inner.readVec(r, data);
        return g.judge(r, held, n, room);
    }

    fn rebase(r: *Io.Reader, capacity: usize) Io.Reader.RebaseError!void {
        const g = enter(r);
        defer g.leave(r);
        try g.inner.rebase(r, capacity);
        if (r.seek > r.end or r.end > r.buffer.len) return g.find(.outside_buffer);
        if (r.buffer.len - r.seek < capacity) return g.find(.no_room);
    }

    /// `n`, unless the call that gave it broke the contract. `held` is what
    /// was buffered before it: a reader may fill its buffer and return 0.
    fn judge(g: *Guard, r: *const Io.Reader, held: usize, n: usize, limit: usize) error{ReadFailed}!usize {
        if (n > limit) return g.find(.{ .over_limit = .{ .limit = limit, .given = n } });
        if (r.seek > r.end or r.end > r.buffer.len) return g.find(.outside_buffer);
        if (n > 0 or r.bufferedLen() > held) {
            g.idle = 0;
            return n;
        }
        g.idle += 1;
        if (g.idle >= max_idle) return g.find(.idle);
        return n;
    }

    fn find(g: *Guard, wrong: ReaderReport.Wrong) error{ReadFailed} {
        if (g.found == null) g.found = wrong;
        return error.ReadFailed;
    }
};

/// The report into the options' diagnostics, or, with none, through
/// `std.log`, as a failed property's report goes (`check`).
fn tell(options: ReaderOptions, report: ReaderReport) void {
    if (options.diagnostics) |d| {
        d.* = report;
        return;
    }
    std.log.scoped(.shakedown).warn("expectReader: {f}", .{report});
}

test "the delimiters tried are the first byte, the one met last and one that is not there" {
    try expect.equal([3]?u8{ 'a', 'c', 0 }, delimiters("abacab"));
    try expect.equal([3]?u8{ null, null, 0 }, delimiters(""));
    var all: [256]u8 = undefined;
    for (&all, 0..) |*byte, i| byte.* = @intCast(i); // safe: 256 of them
    try expect.equal([3]?u8{ 0, 255, null }, delimiters(&all));
}

test "a report names the operation, the buffer, the source's pace and the place" {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    const report: ReaderReport = .{ .operation = .takeDelimiter, .argument = '\n', .buffer = 16, .pace = .limited(1), .position = 40, .wrong = .moved };
    try w.print("{f}", .{report});
    try std.testing.expectEqualStrings("takeDelimiter(0xa) at byte 40, over a buffer of 16 and a source that gives 1 at a time: what follows is not the bytes it had to leave", w.buffered());
    w.end = 0;
    const other: ReaderReport = .{ .operation = .discard, .argument = unlimited, .buffer = 0, .wrong = .{ .over_limit = .{ .limit = 1, .given = 9 } } };
    try w.print("{f}", .{other});
    try std.testing.expectEqualStrings("discard(unlimited) at byte 0, over a buffer of 0: the reader gave 9 bytes for a limit of 1", w.buffered());
}
