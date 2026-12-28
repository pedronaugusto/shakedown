//! Bounded model-based linearizability checking of a concurrent history: whole or
//! one key at a time, of completed operations and of those that never answered.
const std = @import("std");

/// Closed invocation/response intervals: equal timestamps may overlap.
/// Use strictly increasing event ordinals when exact event ordering is known.
/// Input and output data are borrowed and must remain immutable during check.
pub fn Operation(comptime Input: type, comptime Output: type) type {
    return struct {
        invocation: u64,
        input: Input,
        /// Null for an operation that never answered.
        response: ?struct { at: u64, output: Output } = null,
    };
}

pub const Options = struct {
    /// Of a history; of each key's part, for a model with keys.
    max_operations: usize = 256,
    /// Failed (placed-set, model-state) memo entries. Zero disables caching.
    /// Capacity is reduced to fit max_bytes; a full cache only costs speed.
    /// Room for this many states already rejected, a quarter of it kept free
    /// so that a lookup stays short.
    max_cache_entries: usize = 1024,
    /// Candidate examinations, including candidates rejected by ordering, for
    /// the whole history whatever its keys.
    max_steps: u64 = 1_000_000,
    /// Bound on allocated workspace and witness payload (allocator overhead excluded).
    /// For a model with keys it bounds each part's, beside some words an
    /// operation to divide the history and join the witness.
    max_bytes: usize = 16 * 1024 * 1024,
};
pub const Status = enum { linearizable, violation, unknown };
pub const Limit = enum { operations, memory, search, incomplete_history };
pub const Error = error{ OutOfMemory, InvalidHistory, Canceled };

pub const Result = struct {
    status: Status,
    limit: ?Limit = null,
    steps: u64 = 0,
    max_depth: usize = 0,
    cache_hits: u64 = 0,
    /// Input indices in one legal sequential ordering; empty unless linearizable.
    /// An operation that never answered is in it where it took effect, and
    /// absent where it need not have.
    order: []const usize = &.{},
    allocator: ?std.mem.Allocator = null,

    pub fn deinit(self: *Result) void {
        if (self.allocator) |gpa| gpa.free(self.order);
        self.* = undefined;
    }
};

/// Model declares State, Input, Output and pure
/// step(state, input, output) ?State: null rejects that response. Each state
/// must be an independent value snapshot, with any referenced data immutable.
/// The caller owns model resources; callbacks must terminate and allocate no
/// checker-owned storage. No globals, wall clock or randomness affect search.
///
/// A model that also declares key(input) says which of many independent objects
/// an operation is of: a number, an enum, another plain value, or text. Each
/// key's part is then searched by itself, State and `initial` being those of one
/// object, which a history of many keys needs to be searched at all.
///
/// A model that also declares unanswered(state, input) ?State says what an
/// operation without a response leaves behind when it took effect: null where it
/// cannot have. The search then places it anywhere after its invocation, or
/// nowhere. Without it a history with such an operation is unknown, as only the
/// model knows what a call that never answered may have done.
///
/// Iterative depth-first search respects response-before-invocation ordering.
/// A candidate is eligible only when its invocation is no later than the first
/// remaining response. Exhausting all legal branches proves violation; budgets
/// produce unknown. Cancellation is checked between candidate examinations.
/// Failed states are memoized with exact placed sets and Model.equal, or
/// std.meta.eql for value models. Equal states must admit the same future
/// responses. Hash collisions are confirmed by equality; a full cache cannot
/// change correctness. Workspace is O(n * sizeof(State) + cache * (n +
/// sizeof(State))); native stack usage is independent of n.
pub fn check(io: std.Io, gpa: std.mem.Allocator, comptime Model: type, initial: Model.State, history: []const Operation(Model.Input, Model.Output), options: Options) Error!Result {
    try io.checkCancel();
    const keyed = comptime @hasDecl(Model, "key");
    if (!keyed and history.len > options.max_operations) return .{ .status = .unknown, .limit = .operations };
    var pending = false;
    for (history) |op| {
        try io.checkCancel();
        if (op.response) |response| {
            if (response.at < op.invocation) return error.InvalidHistory;
        } else pending = true;
    }
    if (pending and !@hasDecl(Model, "unanswered")) return .{ .status = .unknown, .limit = .incomplete_history };
    if (history.len == 0) return .{ .status = .linearizable };
    if (keyed) return byKey(io, gpa, Model, initial, history, options);
    return search(io, gpa, Model, initial, .{ .history = history }, options);
}

/// Each key's part of a history searched by itself. A history is linearizable
/// exactly when every part is (Herlihy and Wing).
fn byKey(io: std.Io, gpa: std.mem.Allocator, comptime Model: type, initial: Model.State, history: []const Operation(Model.Input, Model.Output), options: Options) Error!Result {
    const parts = try Parts.divide(gpa, Model, history);
    defer parts.deinit(gpa);
    const placed = try gpa.alloc(Placed, history.len);
    defer gpa.free(placed);
    var filled: usize = 0;
    var result: Result = .{ .status = .linearizable };
    var from: usize = 0;
    for (parts.ends) |end| {
        var with = options;
        with.max_steps = options.max_steps - result.steps;
        var part = try search(io, gpa, Model, initial, .{ .history = history, .members = parts.members[from..end] }, with);
        defer part.deinit();
        from = end;
        result.steps += part.steps;
        result.cache_hits += part.cache_hits;
        result.max_depth = @max(result.max_depth, part.max_depth);
        switch (part.status) {
            .linearizable => {
                // The earliest each can have taken effect: no earlier than those
                // before it, and never after its own response, or the search had
                // not placed it there.
                var at: u64 = 0;
                for (part.order) |index| {
                    at = @max(at, history[index].invocation);
                    placed[filled] = .{ .at = at, .index = index };
                    filled += 1;
                }
            },
            // One part no order explains is enough, whatever the others are.
            .violation => {
                result.status = .violation;
                result.limit = null;
                return result;
            },
            .unknown => {
                result.status = .unknown;
                result.limit = result.limit orelse part.limit;
            },
        }
    }
    if (result.status != .linearizable) return result;
    // Two parts' operations of which one answered before the other began are in
    // that order by their times, and a stable sort keeps each part's own.
    std.mem.sort(Placed, placed[0..filled], {}, Placed.before);
    const order = try gpa.alloc(usize, filled);
    for (order, placed[0..filled]) |*index, one| index.* = one.index;
    result.order = order;
    result.allocator = gpa;
    return result;
}

/// An operation of the witness and the earliest it can have taken effect.
const Placed = struct {
    at: u64,
    index: usize,

    fn before(_: void, a: Placed, b: Placed) bool {
        return a.at < b.at;
    }
};

/// A history's indices, each key's together, the keys in the order they first occur.
const Parts = struct {
    members: []const usize,
    /// Where each part ends in `members`.
    ends: []const usize,

    fn divide(gpa: std.mem.Allocator, comptime Model: type, history: []const Operation(Model.Input, Model.Output)) error{OutOfMemory}!Parts {
        const Key = @typeInfo(@TypeOf(Model.key)).@"fn".return_type.?;
        const Numbers = if (Key == []const u8) std.array_hash_map.String(usize) else std.array_hash_map.Auto(Key, usize);
        // Per key: the operations it has, then where the next of them goes.
        var next: Numbers = .empty;
        defer next.deinit(gpa);
        for (history) |op| {
            const slot = try next.getOrPutValue(gpa, Model.key(op.input), 0);
            slot.value_ptr.* += 1;
        }
        const ends = try gpa.alloc(usize, next.count());
        errdefer gpa.free(ends);
        const members = try gpa.alloc(usize, history.len);
        var total: usize = 0;
        for (next.values(), ends) |*slot, *end| {
            const count = slot.*;
            slot.* = total;
            total += count;
            end.* = total;
        }
        for (history, 0..) |op, index| {
            const slot = next.getPtr(Model.key(op.input)) orelse continue; // every key was put there above
            members[slot.*] = index;
            slot.* += 1;
        }
        return .{ .members = members, .ends = ends };
    }

    fn deinit(p: Parts, gpa: std.mem.Allocator) void {
        gpa.free(p.members);
        gpa.free(p.ends);
    }
};

/// The operations a search is of: a history, or some of it.
fn Operations(comptime Model: type) type {
    return struct {
        history: []const Operation(Model.Input, Model.Output),
        members: ?[]const usize = null,

        const Self = @This();

        fn len(o: Self) usize {
            return if (o.members) |members| members.len else o.history.len;
        }

        fn indexOf(o: Self, position: usize) usize {
            return if (o.members) |members| members[position] else position;
        }

        fn at(o: Self, position: usize) Operation(Model.Input, Model.Output) {
            return o.history[o.indexOf(position)];
        }

        /// The first response among those not `used`: none may be placed that
        /// began after it.
        fn firstResponse(o: Self, used: []const bool) u64 {
            var first: u64 = std.math.maxInt(u64);
            for (used, 0..) |done, position| {
                if (done) continue;
                if (o.at(position).response) |response| first = @min(first, response.at);
            }
            return first;
        }
    };
}

/// The state after `op`, or null when it cannot have gone so from `state`.
fn stepped(comptime Model: type, state: Model.State, op: Operation(Model.Input, Model.Output)) ?Model.State {
    if (op.response) |response| return Model.step(state, op.input, response.output);
    // `check` lets no unanswered operation past a model without a word on it.
    return if (comptime @hasDecl(Model, "unanswered")) Model.unanswered(state, op.input) else null;
}

fn search(io: std.Io, gpa: std.mem.Allocator, comptime Model: type, initial: Model.State, operations: Operations(Model), options: Options) Error!Result {
    const n = operations.len();
    if (n > options.max_operations) return .{ .status = .unknown, .limit = .operations };
    const per_op = @sizeOf(Model.State) + @sizeOf(usize) * 2 + @sizeOf(u64) + @sizeOf(bool);
    const extra = @sizeOf(Model.State) + @sizeOf(usize) + @sizeOf(u64);
    if (options.max_bytes < extra or n > (options.max_bytes - extra) / per_op)
        return .{ .status = .unknown, .limit = .memory };

    const states = try gpa.alloc(Model.State, n + 1);
    defer gpa.free(states);
    const cursors = try gpa.alloc(usize, n + 1);
    defer gpa.free(cursors);
    const barriers = try gpa.alloc(u64, n + 1);
    defer gpa.free(barriers);
    const used = try gpa.alloc(bool, n);
    defer gpa.free(used);
    const order = try gpa.alloc(usize, n);
    var keep_order = false;
    defer if (!keep_order) gpa.free(order);
    const base_bytes = n * per_op + extra;
    const cache_entry_bytes = @sizeOf(Cache(Model).Entry) + n;
    const capacity = @min(options.max_cache_entries, (options.max_bytes - base_bytes) / cache_entry_bytes);
    var cache = Cache(Model).init(capacity, n);
    defer cache.deinit(gpa);
    var placed_hash: u64 = 0;
    @memset(used, false);
    states[0] = initial;
    cursors[0] = 0;
    barriers[0] = operations.firstResponse(used);
    // The answered operations not placed yet; the others may stay out.
    var left: usize = 0;
    for (0..n) |position| left += @intFromBool(operations.at(position).response != null);
    var depth: usize = 0;
    var result: Result = .{ .status = .violation };
    while (true) {
        try io.checkCancel();
        if (left == 0) {
            for (order[0..depth]) |*index| index.* = operations.indexOf(index.*);
            result.order = if (depth == n) order else try gpa.realloc(order, depth);
            keep_order = true;
            result.status = .linearizable;
            result.allocator = gpa;
            return result;
        }
        if (cursors[depth] == n) {
            if (depth == 0) return result;
            try cache.insert(gpa, states[depth], used, placed_hash);
            depth -= 1;
            used[order[depth]] = false;
            left += @intFromBool(operations.at(order[depth]).response != null);
            placed_hash ^= choiceHash(order[depth]);
            continue;
        }
        if (result.steps == options.max_steps) {
            result.status = .unknown;
            result.limit = .search;
            return result;
        }
        const candidate = cursors[depth];
        cursors[depth] += 1;
        result.steps += 1;
        if (used[candidate]) continue;
        const op = operations.at(candidate);
        if (op.invocation > barriers[depth]) continue;
        const next = stepped(Model, states[depth], op) orelse continue;
        used[candidate] = true;
        const next_hash = placed_hash ^ choiceHash(candidate);
        if (cache.contains(next, used, next_hash)) {
            used[candidate] = false;
            result.cache_hits += 1;
            continue;
        }
        placed_hash = next_hash;
        order[depth] = candidate;
        left -= @intFromBool(op.response != null);
        depth += 1;
        states[depth] = next;
        cursors[depth] = 0;
        barriers[depth] = operations.firstResponse(used);
        result.max_depth = @max(result.max_depth, depth);
    }
}

// A stable, order-independent fingerprint of the placed operation indices.
// Hash matches are always confirmed with the exact set and model equality.
fn choiceHash(index: usize) u64 {
    var x = @as(u64, @intCast(index)) +% 0x9e3779b97f4a7c15;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

test "a full cache keeps a quarter of its room free, and the states it has" {
    const Number = struct {
        pub const State = u32;
    };
    var cache: Cache(Number) = .init(64, 1);
    defer cache.deinit(std.testing.allocator);
    for (0..1000) |i| try cache.insert(std.testing.allocator, @intCast(i), &.{true}, choiceHash(i));
    var free: usize = 0;
    for (cache.entries) |entry| free += @intFromBool(!entry.occupied);
    try std.testing.expect(free == 16);
    for (0..1000) |i| try std.testing.expect(cache.contains(@intCast(i), &.{true}, choiceHash(i)) == (i < 48));
}

fn Cache(comptime Model: type) type {
    return struct {
        const Self = @This();
        pub const Entry = struct { occupied: bool = false, hash: u64 = 0, state: Model.State = undefined };
        entries: []Entry,
        masks: []bool,
        width: usize,
        capacity: usize,
        filled: usize = 0,

        fn init(capacity: usize, width: usize) Self {
            return .{ .entries = &.{}, .masks = &.{}, .width = width, .capacity = capacity };
        }
        fn allocate(self: *Self, gpa: std.mem.Allocator) Error!void {
            const entries = try gpa.alloc(Entry, self.capacity);
            errdefer gpa.free(entries);
            const masks = try gpa.alloc(bool, self.capacity * self.width);
            for (entries) |*entry| entry.* = .{};
            self.entries = entries;
            self.masks = masks;
        }
        fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            gpa.free(self.entries);
            gpa.free(self.masks);
        }
        fn equal(a: Model.State, b: Model.State) bool {
            if (@hasDecl(Model, "equal")) return Model.equal(a, b);
            return std.meta.eql(a, b);
        }
        fn mask(self: *const Self, index: usize) []bool {
            return self.masks[index * self.width ..][0..self.width];
        }
        fn contains(self: *const Self, state: Model.State, used: []const bool, hash: u64) bool {
            if (self.entries.len == 0) return false;
            var index: usize = @intCast(hash % self.entries.len);
            for (0..self.entries.len) |_| {
                const entry = self.entries[index];
                if (!entry.occupied) return false;
                if (entry.hash == hash and std.mem.eql(bool, self.mask(index), used) and equal(entry.state, state)) return true;
                index = if (index + 1 == self.entries.len) 0 else index + 1;
            }
            return false;
        }
        fn insert(self: *Self, gpa: std.mem.Allocator, state: Model.State, used: []const bool, hash: u64) Error!void {
            if (self.capacity == 0) return;
            if (self.entries.len == 0) try self.allocate(gpa);
            // A full table would be walked whole by every lookup that misses.
            if (self.filled == self.capacity - self.capacity / 4) return;
            var index: usize = @intCast(hash % self.entries.len);
            for (0..self.entries.len) |_| {
                const entry = &self.entries[index];
                if (!entry.occupied) {
                    entry.* = .{ .occupied = true, .hash = hash, .state = state };
                    @memcpy(self.mask(index), used);
                    self.filled += 1;
                    return;
                }
                if (entry.hash == hash and std.mem.eql(bool, self.mask(index), used) and equal(entry.state, state)) return;
                index = if (index + 1 == self.entries.len) 0 else index + 1;
            }
        }
    };
}
