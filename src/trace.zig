//! `Trace(Event)`: the record of what a run did, step by step.
//!
//! A trace keeps every record (`.all`), the last n (`.last`, `.window`) or
//! none (`.off`). Whatever it keeps, it hashes every record it is given
//! into a rolling hash, so two runs can be compared in any mode. `.all`
//! and `.last` also remember the hash after each record, so
//! `firstDifference` names the first record at which two runs part;
//! `.window` does not, so its memory stays bounded however long the run.
//!
//! Byte slices in an event (paths, names) are copied into the trace and
//! interned on `append`, so a caller may pass temporaries; a path a run
//! names a thousand times is stored once.
const std = @import("std");
const expect = @import("expect.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ids = @import("ids.zig");

pub fn Trace(comptime Event: type) type {
    return struct {
        /// Private: everything below is the trace's.
        gpa: Allocator,
        mode: Mode,
        /// Private: `.all` keeps records here in order; `.last` and
        /// `.window` keep each one twice, at `i % n` and `i % n + n`, so the
        /// newest n are always one contiguous slice.
        kept: std.ArrayList(Record) = .empty,
        /// Private: the rolling hash after each record, in `.all` and `.last`.
        prefixes: std.ArrayList(u64) = .empty,
        /// Private: each record's step and hashes, in `.all` and `.last`.
        entries: std.ArrayList(Entry) = .empty,
        /// Private: each interned string by its bytes, to the copy that ends
        /// in a zero.
        strings: std.StringHashMapUnmanaged([:0]const u8) = .empty,
        arena: std.heap.ArenaAllocator,
        /// Private: in `.window`, how many strings are interned before those
        /// of records gone are let go.
        strings_most: u32 = 256,
        count: u64 = 0,
        /// Records `keep` could not store, out of memory: hashed, and
        /// counted here, never in `records` or `len`.
        dropped: u64 = 0,
        rolling: u64 = seed,
        /// Private: where the next record goes in `.last` and `.window`:
        /// `count % n`, kept without dividing.
        slot: u32 = 0,

        const Self = @This();
        const seed: u64 = 0x5348_414b_4544_4f57;

        pub const Mode = union(enum) {
            off,
            all,
            /// The newest n records, and the hash after every record. Zero
            /// is `.off`.
            last: u32,
            /// The newest n records, and nothing that grows with the run.
            /// Zero is `.off`.
            window: u32,
        };

        pub const Record = struct {
            step: u64,
            /// The task that made the call, where the base knows tasks;
            /// `outside` otherwise.
            task: ids.TaskId = ids.outside,
            /// When the call returned, on the base's awake clock. Not hashed:
            /// two runs on a real clock differ in it and nothing else.
            at: Io.Timestamp = .zero,
            event: Event,
        };

        /// One record, as two runs compare it by step: its step, the hash of
        /// its call alone (`Event.callHash`, where the event has one; the whole
        /// record otherwise) and of the whole record, outcome included.
        pub const Entry = struct { step: u64, call: u64, whole: u64 };

        pub fn init(gpa: Allocator, mode: Mode) Self {
            // Keeping the newest none is keeping none: the ring below needs a
            // slot to write, and a trace built from an option never fails.
            const kept: Mode = switch (mode) {
                .last, .window => |n| if (n == 0) .off else mode,
                .off, .all => mode,
            };
            return .{ .gpa = gpa, .mode = kept, .arena = .init(gpa) };
        }

        pub fn deinit(t: *Self) void {
            t.kept.deinit(t.gpa);
            t.prefixes.deinit(t.gpa);
            t.entries.deinit(t.gpa);
            t.strings.deinit(t.gpa);
            t.arena.deinit();
            t.* = undefined;
        }

        /// Forgets every record and hash; keeps the interned strings.
        pub fn clear(t: *Self) void {
            t.kept.clearRetainingCapacity();
            t.prefixes.clearRetainingCapacity();
            t.entries.clearRetainingCapacity();
            t.count = 0;
            t.dropped = 0;
            t.slot = 0;
            t.rolling = seed;
        }

        pub const AppendError = error{OutOfMemory};

        pub fn append(t: *Self, record: Record) AppendError!void {
            const h = recordHash(record);
            t.rolling = std.hash.Wyhash.hash(t.rolling, std.mem.asBytes(&h));
            if (t.mode == .off) {
                t.count += 1;
                return;
            }
            const hashed = t.prefixed();
            if (hashed) {
                try t.entries.ensureUnusedCapacity(t.gpa, 1);
                try t.prefixes.append(t.gpa, t.rolling);
            }
            errdefer if (hashed) {
                _ = t.prefixes.pop();
            };
            if (t.mode == .window and t.strings.count() >= t.strings_most) try t.dropStrings();
            var kept = record;
            kept.event = try t.intern(Event, record.event);
            switch (t.mode) {
                .off => unreachable, // unreachable: returned above
                .all => try t.kept.append(t.gpa, kept),
                .last, .window => |n| {
                    if (t.kept.items.len == 0) try t.kept.ensureTotalCapacityPrecise(t.gpa, 2 * @as(usize, n));
                    if (t.kept.items.len < 2 * @as(usize, n)) t.kept.items.len = 2 * @as(usize, n);
                    const at = t.slot;
                    t.kept.items[at] = kept;
                    t.kept.items[at + n] = kept;
                    t.slot = if (at + 1 == n) 0 else at + 1;
                },
            }
            if (hashed) t.entries.appendAssumeCapacity(.{ .step = record.step, .call = callHash(record), .whole = h });
            t.count += 1;
        }

        /// Interns the strings of the kept records anew, and lets go of every
        /// other. The next time is once there are four times as many.
        fn dropStrings(t: *Self) AppendError!void {
            // As `records` has them, each at its place in the ring's first
            // half; the second half repeats it.
            const filled: usize = @min(t.count, t.kept.items.len / 2);
            const events = try t.gpa.alloc(Event, filled);
            defer t.gpa.free(events);
            var old = .{ t.strings, t.arena };
            t.strings = .empty;
            t.arena = .init(t.gpa);
            errdefer {
                t.strings.deinit(t.gpa);
                t.arena.deinit();
                t.strings, t.arena = old;
            }
            for (events, t.kept.items[0..filled]) |*event, record| event.* = try t.intern(Event, record.event);
            for (events, 0..) |event, i| {
                t.kept.items[i].event = event;
                t.kept.items[i + t.kept.items.len / 2].event = event;
            }
            t.strings_most = @max(256, t.strings.count() *| 4);
            old[0].deinit(t.gpa);
            old[1].deinit();
        }

        /// `append` for a caller whose own work goes on whatever the trace
        /// holds (a simulation's or a `FaultIo`'s call): a record that cannot
        /// be stored, out of memory, is hashed and counted in `dropped`, and
        /// `format` says how many there were.
        pub fn keep(t: *Self, record: Record) void {
            t.append(record) catch |err| switch (err) {
                error.OutOfMemory => t.dropped += 1,
            };
        }

        /// Every record's entry in the order appended, in `.all` and `.last`;
        /// null in `.off` and `.window`, which keep nothing that grows.
        pub fn entriesKept(t: *const Self) ?[]const Entry {
            if (!t.prefixed()) return null;
            return t.entries.items;
        }

        /// The kept records, oldest first: every one for `.all`, the newest n
        /// for `.last` and `.window`, none for `.off`. Under one task this is
        /// step order; tasks on a threaded base append as their calls return.
        pub fn records(t: *const Self) []const Record {
            return switch (t.mode) {
                .off => &.{},
                .all => t.kept.items,
                .last, .window => |n| if (t.count <= n)
                    t.kept.items[0..@intCast(t.count)]
                else
                    t.kept.items[@intCast(t.count % n)..][0..n],
            };
        }

        /// A rolling hash over every record ever appended, in every mode.
        pub fn hash(t: *const Self) u64 {
            return t.rolling;
        }

        /// How many records were appended, kept or not.
        pub fn len(t: *const Self) u64 {
            return t.count;
        }

        /// The rolling hash after record `index`, in `.all` and `.last`.
        pub fn hashAt(t: *const Self, index: u64) ?u64 {
            if (!t.prefixed() or index >= t.prefixes.items.len) return null;
            return t.prefixes.items[@intCast(index)];
        }

        /// The first index at which `a` and `b` differ; null if one is a
        /// prefix of the other. With `.off` or `.window` on either side only
        /// the totals are known, and any difference is reported at index 0.
        pub fn firstDifference(a: *const Self, b: *const Self) ?u64 {
            if (!a.prefixed() or !b.prefixed()) return if (a.count == b.count and a.rolling == b.rolling) null else 0;
            const shorter = @min(a.prefixes.items.len, b.prefixes.items.len);
            // The prefix hashes agree up to the first difference and never
            // after it, so the first disagreement is a binary search away.
            var lo: usize = 0;
            var hi: usize = shorter;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (a.prefixes.items[mid] == b.prefixes.items[mid]) lo = mid + 1 else hi = mid;
            }
            return if (lo == shorter) null else lo;
        }

        fn prefixed(t: *const Self) bool {
            return t.mode == .all or t.mode == .last;
        }

        /// One line per kept record: step, task and event; then how many
        /// records `keep` dropped, when it dropped any.
        pub fn format(t: *const Self, w: *Io.Writer) Io.Writer.Error!void {
            for (t.records()) |r| {
                if (comptime std.meta.hasMethod(Event, "format")) {
                    try w.print("{d:>6} {d:>3} {f}\n", .{ r.step, r.task.raw(), r.event });
                } else {
                    try w.print("{d:>6} {d:>3} {any}\n", .{ r.step, r.task.raw(), r.event });
                }
            }
            if (t.dropped > 0) try w.print("({d} records dropped: out of memory)\n", .{t.dropped});
        }

        fn recordHash(record: Record) u64 {
            var hasher: std.hash.Wyhash = .init(0);
            std.hash.autoHash(&hasher, record.step);
            if (comptime std.meta.hasMethod(Event, "hash")) {
                record.event.hash(&hasher);
            } else {
                std.hash.autoHashStrat(&hasher, record.event, .Deep);
            }
            return hasher.final();
        }

        /// Internal: `Entry.call` for `record`, also of a call that has not
        /// returned.
        pub fn callHash(record: Record) u64 {
            if (comptime !std.meta.hasMethod(Event, "callHash")) return recordHash(record);
            var hasher: std.hash.Wyhash = .init(0);
            record.event.callHash(&hasher);
            return hasher.final();
        }

        /// A copy of `value` whose byte slices are the trace's own.
        fn intern(t: *Self, comptime T: type, value: T) AppendError!T {
            if (comptime !hasBytes(T)) return value;
            switch (@typeInfo(T)) {
                .pointer => |p| {
                    if (p.size != .slice or p.child != u8) return value;
                    const copy = try t.internBytes(value);
                    return if (p.sentinel() != null) copy else copy[0..copy.len];
                },
                .optional => |o| return if (value) |v| try t.intern(o.child, v) else null,
                .@"struct" => |s| {
                    var out = value;
                    inline for (s.field_names, s.field_types) |name, F| {
                        @field(out, name) = try t.intern(F, @field(value, name));
                    }
                    return out;
                },
                .@"union" => |u| {
                    if (u.tag_type == null) return value;
                    switch (value) {
                        inline else => |payload, tag| {
                            const F = @TypeOf(payload);
                            return @unionInit(T, @tagName(tag), try t.intern(F, payload));
                        },
                    }
                },
                else => return value,
            }
        }

        /// Whether a `T` can hold a byte slice that `intern` copies.
        fn hasBytes(comptime T: type) bool {
            return switch (@typeInfo(T)) {
                .pointer => |p| p.size == .slice and p.child == u8,
                .optional => |o| hasBytes(o.child),
                .@"struct" => |s| for (s.field_types) |F| {
                    if (hasBytes(F)) break true;
                } else false,
                .@"union" => |u| u.tag_type != null and for (u.field_types) |F| {
                    if (hasBytes(F)) break true;
                } else false,
                else => false,
            };
        }

        fn internBytes(t: *Self, bytes: []const u8) AppendError![:0]const u8 {
            const entry = try t.strings.getOrPut(t.gpa, bytes);
            if (entry.found_existing) return entry.value_ptr.*;
            errdefer t.strings.removeByPtr(entry.key_ptr);
            const copy = try t.arena.allocator().alloc(u8, bytes.len + 1);
            @memcpy(copy[0..bytes.len], bytes);
            copy[bytes.len] = 0;
            entry.key_ptr.* = copy[0..bytes.len];
            entry.value_ptr.* = copy[0..bytes.len :0];
            return entry.value_ptr.*;
        }
    };
}

const TestEvent = struct { name: []const u8, value: u32 };
const TestTrace = Trace(TestEvent);

test "a trace keeps every record, or the newest n, or none, and hashes them all" {
    var buffer: [8]u8 = undefined;
    var all: TestTrace = .init(std.testing.allocator, .all);
    defer all.deinit();
    var last: TestTrace = .init(std.testing.allocator, .{ .last = 3 });
    defer last.deinit();
    var off: TestTrace = .init(std.testing.allocator, .off);
    defer off.deinit();
    for (0..5) |i| {
        // A temporary name: the trace keeps its own copy.
        const name = try std.mem.print(&buffer, "n{d}", .{i % 2});
        const record: TestTrace.Record = .{ .step = i, .event = .{ .name = name, .value = @intCast(i) } };
        try all.append(record);
        try last.append(record);
        try off.append(record);
    }
    @memset(&buffer, 'x');
    try expect.equal(@as(usize, 5), all.records().len);
    try std.testing.expectEqualStrings("n0", all.records()[4].event.name);
    try std.testing.expect(all.records()[0].event.name.ptr == all.records()[2].event.name.ptr);
    const tail = last.records();
    try expect.equal(@as(usize, 3), tail.len);
    for (tail, 2..) |r, step| try expect.equal(@as(u64, step), r.step);
    try expect.equal(@as(usize, 0), off.records().len);
    try expect.equal(all.hash(), last.hash());
    try expect.equal(all.hash(), off.hash());
    try expect.equal(@as(u64, 5), off.len());
}

test "firstDifference names the first record two runs part at" {
    var a: TestTrace = .init(std.testing.allocator, .all);
    defer a.deinit();
    var b: TestTrace = .init(std.testing.allocator, .{ .last = 2 });
    defer b.deinit();
    for (0..100) |i| {
        try a.append(.{ .step = i, .event = .{ .name = "x", .value = @intCast(i) } });
        const v: u32 = if (i == 61) 0 else @intCast(i);
        try b.append(.{ .step = i, .event = .{ .name = "x", .value = v } });
    }
    try expect.equal(@as(?u64, 61), TestTrace.firstDifference(&a, &b));
    var prefix: TestTrace = .init(std.testing.allocator, .all);
    defer prefix.deinit();
    for (0..40) |i| try prefix.append(.{ .step = i, .event = .{ .name = "x", .value = @intCast(i) } });
    try expect.equal(@as(?u64, null), TestTrace.firstDifference(&a, &prefix));
    try expect.equal(a.hashAt(39), prefix.hashAt(39));
}

test "the timestamp and task are not part of the hash" {
    var a: TestTrace = .init(std.testing.allocator, .off);
    defer a.deinit();
    var b: TestTrace = .init(std.testing.allocator, .off);
    defer b.deinit();
    try a.append(.{ .step = 0, .task = .fromRaw(1), .at = .fromNanoseconds(5), .event = .{ .name = "x", .value = 1 } });
    try b.append(.{ .step = 0, .task = .fromRaw(2), .at = .fromNanoseconds(9), .event = .{ .name = "x", .value = 1 } });
    try expect.equal(a.hash(), b.hash());
    try expect.equal(@as(?u64, null), TestTrace.firstDifference(&a, &b));
}

test "a trace formats one line per record" {
    var t: TestTrace = .init(std.testing.allocator, .all);
    defer t.deinit();
    try t.append(.{ .step = 0, .event = .{ .name = "open", .value = 3 } });
    try t.append(.{ .step = 1, .event = .{ .name = "read", .value = 4 } });
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try t.format(&out.writer);
    try expect.equal(@as(usize, 2), std.mem.count(u8, out.written(), "\n"));
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "     0   0 "));
}

test "keep counts what it cannot store, hashes it, and says so" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    var t: TestTrace = .init(failing.allocator(), .all);
    defer t.deinit();
    var all: TestTrace = .init(std.testing.allocator, .all);
    defer all.deinit();
    const record: TestTrace.Record = .{ .step = 0, .event = .{ .name = "open", .value = 3 } };
    t.keep(record);
    try all.append(record);
    try expect.equal(@as(u64, 1), t.dropped);
    try expect.equal(@as(usize, 0), t.records().len);
    try expect.equal(all.hash(), t.hash());
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try t.format(&out.writer);
    try std.testing.expectEqualStrings("(1 records dropped: out of memory)\n", out.written());
}

test "a window lets go of the names of records it no longer keeps" {
    const gpa = std.testing.allocator;
    for ([_]u32{ 4, 300 }) |n| {
        var window: TestTrace = .init(gpa, .{ .window = n });
        defer window.deinit();
        var buffer: [16]u8 = undefined;
        for (0..5000) |i| {
            try window.append(.{ .step = i, .event = .{ .name = try std.mem.print(&buffer, "name {d}", .{i}), .value = 0 } });
            try std.testing.expect(window.strings.count() <= 4 * @max(n, 64));
            for (window.records(), 0..) |record, back| {
                if (i % 97 != 0) break;
                try std.testing.expectEqualStrings(try std.mem.print(&buffer, "name {d}", .{i + 1 + back - window.records().len}), record.event.name);
            }
        }
    }
}

test "a window keeps the newest records and the hash, and nothing that grows" {
    var window: TestTrace = .init(std.testing.allocator, .{ .window = 4 });
    defer window.deinit();
    var all: TestTrace = .init(std.testing.allocator, .all);
    defer all.deinit();
    for (0..1000) |i| {
        const record: TestTrace.Record = .{ .step = i, .event = .{ .name = "x", .value = @intCast(i) } };
        try window.append(record);
        try all.append(record);
    }
    try expect.equal(@as(usize, 0), window.prefixes.capacity);
    try expect.equal(@as(usize, 4), window.records().len);
    try expect.equal(@as(u64, 996), window.records()[0].step);
    try expect.equal(all.hash(), window.hash());
    try expect.equal(@as(?u64, null), window.hashAt(3));
    try expect.equal(@as(?u64, null), TestTrace.firstDifference(&window, &all));
}
