//! The crash states of a disk whose files' bytes a context sorts into classes:
//! one state for each combination of what the bytes are classed as, where
//! `Model.crashStates` gives one for each combination of the bytes themselves.
//!
//! The pending effects fall into groups that neither conflict with nor wait
//! for each other, so what a crash leaves of one group says nothing of
//! another, and the states are the product of the groups' outcomes. The names
//! are one group, with whatever a barrier ties to them: its outcomes are the
//! trees. Each other group is a file's bytes or its metadata, or several
//! files' where a barrier orders them. `CrashStateIterator` finds each
//! group's outcomes, every subset the barriers allow; in each tree the
//! outcomes whose bytes are of one class at the path they are found at are
//! merged, and the product is taken of what is left.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Model = @import("Model.zig");
const state = @import("state.zig");
const Snapshot = Model.Snapshot;
const Unit = Model.Unit;

/// The outcomes one group may have before they are merged. Past it the states
/// are incomplete, and `bounded` says so.
const max_outcomes = 1 << 16;

/// The states up to `ctx.class(path, bytes) !?u64`: the class of the bytes a
/// file at `path` may hold after a crash, or null for bytes that are like no
/// others.
pub fn ClassedStates(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        fs: *Model,
        ctx: Ctx,
        images: *Model.ImageDigests,
        limit: u32,
        /// What the whole iteration holds.
        arena: std.heap.ArenaAllocator,
        /// What the tree under way holds.
        scratch: std.heap.ArenaAllocator,
        before: Snapshot,
        /// The outcomes of the names, each a disk with no other group's effects.
        trees: std.ArrayList(Snapshot) = .empty,
        groups: std.ArrayList(Group) = .empty,
        next_tree: usize = 0,
        tree: ?Tree = null,
        /// The trees taken, by what a path reaches in each.
        taken: std.AutoHashMapUnmanaged(u128, void) = .empty,
        emitted: std.AutoHashMapUnmanaged(u128, void) = .empty,
        /// The states of the trees taken so far, before any were merged.
        unmerged: u64 = 0,
        /// A group had more than `max_outcomes`, so states are missing.
        bounded: bool = false,

        /// Some files' bytes or metadata, and what a crash may leave of them.
        const Group = struct { parts: []const Part, outcomes: []const Snapshot };
        const Part = struct { inode: u32, what: enum { bytes, metadata } };

        const Tree = struct {
            snap: Snapshot,
            /// Each group's outcomes that differ in this tree.
            kept: []const []const Kept,
            choice: []usize,
            /// What stands for each file's bytes, under the choice made.
            contents: Snapshot.Contents,
            files: std.AutoHashMapUnmanaged(u32, File),
            done: bool = false,
        };
        /// One of a group's outcomes, and what stands for the bytes of each part.
        const Kept = struct { outcome: *const Snapshot, contents: []const ?u128 };
        /// Where a tree has a file. One that has two paths is never classed.
        const File = struct { path: []const u8, linked: bool = false };

        pub const State = struct { snap: Snapshot, digest: u128 };

        /// `images` outlives the iterator.
        pub fn init(fs: *Model, ctx: Ctx, images: *Model.ImageDigests, limit: u32) error{OutOfMemory}!Self {
            var self: Self = .{ .fs = fs, .ctx = ctx, .images = images, .limit = limit, .arena = .init(fs.gpa), .scratch = .init(fs.gpa), .before = try fs.snapshot() };
            errdefer self.deinit();
            try self.divide();
            return self;
        }

        pub fn deinit(self: *Self) void {
            for (self.trees.items) |snap| snap.deinit();
            for (self.groups.items) |group| for (group.outcomes) |snap| snap.deinit();
            self.before.deinit();
            self.taken.deinit(self.fs.gpa);
            self.emitted.deinit(self.fs.gpa);
            self.scratch.deinit();
            self.arena.deinit();
            self.* = undefined;
        }

        /// The groups of the pending effects, and the outcomes of each.
        fn divide(self: *Self) error{OutOfMemory}!void {
            const a = self.arena.allocator();
            var all = try self.fs.crashStates(0);
            defer all.deinit();
            const units = all.search.units;
            const records = self.before.root.pending.items;
            // Each unit's group, by the first unit in it.
            const group = try a.alloc(usize, units.len);
            for (group, 0..) |*g, i| g.* = i;
            for (units, 0..) |x, i| for (units[0..i], 0..) |y, j| {
                const tied = all.search.conflicts(x, y) or all.search.requires(x, y) or all.search.requires(y, x) or together(records[x.record].op.effect, records[y.record].op.effect);
                if (!tied or group[i] == group[j]) continue;
                const from = @max(group[i], group[j]);
                const to = @min(group[i], group[j]);
                for (group) |*g| if (g.* == from) {
                    g.* = to;
                };
            };
            var names: ?usize = null;
            for (units, group) |unit, g| if (records[unit.record].op.effect == .entries) {
                names = g;
            };
            const trees = try self.outcomesOf(units, group, names);
            self.trees = .fromOwnedSlice(trees);
            for (group, 0..) |g, first| {
                if (g != first or g == names) continue;
                try self.groups.ensureUnusedCapacity(a, 1);
                var parts: std.ArrayList(Part) = .empty;
                for (units, group) |unit, of| {
                    if (of != g) continue;
                    const part: Part = switch (records[unit.record].op.effect) {
                        .write => |w| .{ .inode = w.inode, .what = .bytes },
                        .length => |l| .{ .inode = l.inode, .what = .bytes },
                        .metadata => |m| .{ .inode = m.inode, .what = .metadata },
                        .entries => unreachable, // unreachable: every name's effect is in the names' group
                    };
                    for (parts.items) |known| {
                        if (known.inode == part.inode and known.what == part.what) break;
                    } else try parts.append(a, part);
                }
                self.groups.appendAssumeCapacity(.{ .parts = parts.items, .outcomes = try self.outcomesOf(units, group, g) });
            }
        }

        /// Whether two effects are kept in one group though neither waits for
        /// the other: a file's bytes are one outcome, and so are all the names.
        fn together(x: state.Effect, y: state.Effect) bool {
            if (x == .entries) return y == .entries;
            const a = bytesOf(x) orelse return false;
            return a == bytesOf(y);
        }

        fn bytesOf(effect: state.Effect) ?u32 {
            return switch (effect) {
                .write => |w| w.inode,
                .length => |l| l.inode,
                .metadata, .entries => null,
            };
        }

        /// What a crash may leave of the group `wanted`, every other effect
        /// lost; with null, the disk with every effect lost.
        fn outcomesOf(self: *Self, units: []const Unit, group: []const usize, wanted: ?usize) error{OutOfMemory}![]Snapshot {
            const a = self.arena.allocator();
            var of: std.ArrayList(Unit) = .empty;
            defer of.deinit(self.fs.gpa);
            for (units, group) |unit, g| if (g == wanted) try of.append(self.fs.gpa, unit);
            var it = try self.fs.crashStatesOf(try of.toOwnedSlice(self.fs.gpa), max_outcomes + 1);
            defer it.deinit();
            var outcomes: std.ArrayList(Snapshot) = .empty;
            errdefer for (outcomes.items) |snap| snap.deinit();
            while (try it.next()) |snap| {
                errdefer snap.deinit();
                if (outcomes.items.len == max_outcomes) {
                    self.bounded = true;
                    snap.deinit();
                    break;
                }
                try outcomes.append(a, snap);
            }
            if (it.bounded) self.bounded = true;
            return outcomes.items;
        }

        /// The next state, and its identity up to the classes: two states with
        /// one digest differ only in bytes of one class. Null after `limit`
        /// states or the last. An error of the context's is passed on.
        pub fn next(self: *Self) anyerror!?State {
            while (self.emitted.count() < self.limit) {
                if (self.tree == null or self.tree.?.done) {
                    if (self.next_tree == self.trees.items.len) return null;
                    self.next_tree += 1;
                    self.tree = null;
                    self.tree = try self.enter(self.trees.items[self.next_tree - 1]);
                    continue;
                }
                const made = try self.combine(&self.tree.?);
                errdefer made.snap.deinit();
                advance(&self.tree.?);
                if ((try self.emitted.getOrPut(self.fs.gpa, made.digest)).found_existing) {
                    made.snap.deinit();
                    continue;
                }
                return made;
            }
            return null;
        }

        /// The outcomes to combine in the tree `snap`: null for a tree another
        /// was already like in all a path reaches.
        fn enter(self: *Self, snap: Snapshot) anyerror!?Tree {
            _ = self.scratch.reset(.retain_capacity);
            const a = self.scratch.allocator();
            var tree: Tree = .{ .snap = snap, .kept = undefined, .choice = try a.alloc(usize, self.groups.items.len), .contents = .empty, .files = .empty };
            @memset(tree.choice, 0);
            var h: Snapshot.Digest = .{};
            // No entry leads to the root, whose own times a barrier may tie to the names.
            std.hash.autoHash(&h.a, snap.root.nodes.items[0].meta);
            std.hash.autoHash(&h.b, snap.root.nodes.items[0].meta);
            try self.reach(&tree, a, 0, "", &h);
            if ((try self.taken.getOrPut(self.fs.gpa, h.final())).found_existing) return null;
            var files = tree.files.iterator();
            while (files.next()) |f| {
                const n = snap.root.nodes.items[f.key_ptr.*];
                if (n.kind == .file) try tree.contents.put(a, f.key_ptr.*, try self.classed(f.key_ptr.*, f.value_ptr.*, n.live));
            }
            var states: u64 = 1;
            const kept = try a.alloc([]const Kept, self.groups.items.len);
            for (self.groups.items, kept) |group, *k| {
                var differ: std.ArrayList(Kept) = .empty;
                var by_bytes: std.AutoHashMapUnmanaged(u128, void) = .empty;
                var by_class: std.AutoHashMapUnmanaged(u128, void) = .empty;
                for (group.outcomes) |*outcome| {
                    const contents = try a.alloc(?u128, group.parts.len);
                    @memset(contents, null);
                    var bytes: Snapshot.Digest = .{};
                    var class: Snapshot.Digest = .{};
                    for (group.parts, contents) |part, *stands| {
                        // What no path reaches, nothing finds.
                        const file = tree.files.get(part.inode) orelse if (part.inode == 0) File{ .path = "" } else continue;
                        const n = outcome.root.nodes.items[part.inode];
                        switch (part.what) {
                            .bytes => {
                                bytes.update(std.mem.asBytes(&try self.images.of(n.live)));
                                const digest = try self.classed(part.inode, file, n.live);
                                stands.* = digest;
                                class.update(std.mem.asBytes(&digest));
                                for ([_]*Snapshot.Digest{ &bytes, &class }) |d| {
                                    for (outcome.root.unreadable.items) |u| if (u.inode == part.inode) std.hash.autoHash(&d.a, u);
                                }
                            },
                            .metadata => for ([_]*Snapshot.Digest{ &bytes, &class }) |d| {
                                std.hash.autoHash(&d.a, n.meta);
                                std.hash.autoHash(&d.b, n.meta);
                            },
                        }
                    }
                    try by_bytes.put(a, bytes.final(), {});
                    if (!(try by_class.getOrPut(a, class.final())).found_existing) try differ.append(a, .{ .outcome = outcome, .contents = contents });
                }
                states *|= by_bytes.count();
                k.* = differ.items;
            }
            tree.kept = kept;
            self.unmerged +|= states;
            return tree;
        }

        /// The paths below `dir`, into `tree.files`, and the identity of what
        /// they reach into `h`: names, inodes, and what the tree holds of each.
        fn reach(self: *Self, tree: *Tree, a: Allocator, dir: u32, path: []const u8, h: *Snapshot.Digest) error{OutOfMemory}!void {
            const root = tree.snap.root;
            var below: std.ArrayList(state.Entry) = .empty;
            for (root.entries.items) |e| if (e.parent == dir and e.inode != dir) try below.append(a, e);
            std.mem.sortUnstable(state.Entry, below.items, {}, struct {
                fn less(_: void, x: state.Entry, y: state.Entry) bool {
                    return std.mem.lessThan(u8, x.name.bytes, y.name.bytes);
                }
            }.less);
            h.update(std.mem.asBytes(&below.items.len));
            for (below.items) |e| {
                const n = root.nodes.items[e.inode];
                h.update(std.mem.asBytes(&e.name.bytes.len));
                h.update(e.name.bytes);
                h.update(std.mem.asBytes(&e.inode));
                h.update(std.mem.asBytes(&try self.images.of(n.live)));
                std.hash.autoHash(&h.a, n.meta);
                std.hash.autoHash(&h.b, n.meta);
                const slot = try tree.files.getOrPut(a, e.inode);
                if (slot.found_existing) {
                    slot.value_ptr.linked = true;
                    continue;
                }
                const at = if (path.len == 0) e.name.bytes else try std.mem.concat(a, u8, &.{ path, "/", e.name.bytes });
                slot.value_ptr.* = .{ .path = at };
                if (n.kind == .directory) try self.reach(tree, a, e.inode, at, h);
            }
        }

        /// What stands for `image` at `file`: its class, or its bytes' own
        /// digest. A file with two paths or with bytes no read returns is
        /// told apart by its bytes.
        fn classed(self: *Self, inode: u32, file: File, image: *state.Image) anyerror!u128 {
            const own = try self.images.of(image);
            if (file.linked or self.before.root.nodes.items[inode].kind != .file) return own;
            for ([_][]const state.Unreadable{ self.before.root.unreadable.items, self.before.root.damaged.items }) |bad| {
                for (bad) |u| if (u.inode == inode) return own;
            }
            const bytes = try self.fs.gpa.alloc(u8, std.math.cast(usize, image.size) orelse return error.OutOfMemory);
            defer self.fs.gpa.free(bytes);
            _ = image.read(0, bytes);
            const class = try self.ctx.class(file.path, bytes) orelse return own;
            var h: Snapshot.Digest = .{};
            h.update("class");
            h.update(std.mem.asBytes(&class));
            return h.final();
        }

        /// The tree with the outcome chosen of each group.
        fn combine(self: *Self, tree: *Tree) error{OutOfMemory}!State {
            const fs = self.fs;
            const saved = try fs.snapshot();
            defer saved.deinit();
            fs.restoreStorage(tree.snap);
            defer fs.restoreStorage(saved);
            try fs.unique();
            for (self.groups.items, tree.kept, tree.choice) |group, kept, choice| {
                const chosen = kept[choice];
                for (group.parts, chosen.contents) |part, stands| {
                    const from = chosen.outcome.root.nodes.items[part.inode];
                    const n = &fs.root.nodes.items[part.inode];
                    switch (part.what) {
                        .bytes => {
                            n.live.release(fs.gpa);
                            n.live = from.live.retain();
                            n.disk.release(fs.gpa);
                            n.disk = from.disk.retain();
                            try fs.takeRanges(part.inode, chosen.outcome.root);
                            if (stands) |digest| try tree.contents.put(self.scratch.allocator(), part.inode, digest);
                        },
                        .metadata => {
                            n.meta = from.meta;
                            n.disk_meta = from.disk_meta;
                        },
                    }
                }
            }
            const snap = try fs.snapshot();
            errdefer snap.deinit();
            return .{ .snap = snap, .digest = try snap.digestAs(self.images, &tree.contents) };
        }

        fn advance(tree: *Tree) void {
            for (tree.kept, tree.choice) |kept, *choice| {
                choice.* += 1;
                if (choice.* < kept.len) return;
                choice.* = 0;
            }
            tree.done = true;
        }
    };
}
