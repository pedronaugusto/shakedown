//! Shared tree versions, metadata and persistence records.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const Image = @import("Image.zig");
pub const Name = struct {
    refs: usize = 1,
    bytes: []u8,
    /// What a directory lookup compares before the names themselves: the
    /// same for every two names the file system calls the same (`Model`'s
    /// `nameHash`). A symbolic link's target is never looked up and keeps 0.
    hash: u64 = 0,
    pub fn create(gpa: Allocator, bytes: []const u8) !*Name {
        const n = try gpa.create(Name);
        errdefer gpa.destroy(n);
        n.* = .{ .bytes = try gpa.dupe(u8, bytes) };
        return n;
    }
    pub fn retain(n: *Name) *Name {
        n.refs += 1;
        return n;
    }
    pub fn release(n: *Name, gpa: Allocator) void {
        n.refs -= 1;
        if (n.refs == 0) {
            gpa.free(n.bytes);
            gpa.destroy(n);
        }
    }
};
pub const Meta = struct {
    permissions: Io.File.Permissions,
    atime: Io.Timestamp,
    mtime: Io.Timestamp,
    ctime: Io.Timestamp,
    /// The owner and group, as `Model.ownership` answers them.
    uid: u32,
    gid: u32,
};
pub const Node = struct {
    kind: Io.File.Kind,
    live: *Image,
    disk: *Image,
    meta: Meta,
    disk_meta: Meta,
    target: ?*Name = null,
    misdirect: ?u64 = null,
    /// The network's id of the listener a Unix socket's path was made for;
    /// 0 for any other file, and once the machine went down.
    socket: u32 = 0,
    /// What the device would hold once every write reached it, where a
    /// lost write left it apart from `live`; null where the two agree. A
    /// sync makes this durable, not `live`; a crash drops it.
    medium: ?*Image = null,
    pub fn retain(n: Node) Node {
        _ = n.live.retain();
        _ = n.disk.retain();
        if (n.target) |t| _ = t.retain();
        if (n.medium) |m| _ = m.retain();
        return n;
    }
    pub fn release(n: Node, gpa: Allocator) void {
        n.live.release(gpa);
        n.disk.release(gpa);
        if (n.target) |t| t.release(gpa);
        if (n.medium) |m| m.release(gpa);
    }
};
pub const Entry = struct {
    parent: u32,
    name: *Name,
    inode: u32,
    /// Where a directory listing finds it: entries are kept in this order,
    /// and a listing resumes after the last one it returned, so removing
    /// an entry never makes a listing skip another (readdir's cookie).
    cookie: u64,
    pub fn retain(e: Entry) Entry {
        _ = e.name.retain();
        return e;
    }
};
/// Bytes of a file a read cannot return: a latent sector error, until
/// written again. A file's ranges are disjoint and kept in offset order.
pub const Unreadable = struct {
    inode: u32,
    start: u64,
    len: u64,
    /// In `State.damaged`, the serial when it went bad: only what was
    /// written after makes it good again.
    since: u64 = 0,
};
pub const Change = struct { parent: u32, name: *Name, inode: ?u32 };
pub const Effect = union(enum) {
    write: struct { inode: u32, offset: u64, len: u64, image: *Image },
    length: struct { inode: u32, image: *Image },
    metadata: struct { inode: u32, meta: Meta },
    entries: struct { changes: [2]Change, len: u2, data_inode: ?u32 },
};
/// Bytes of a file that went bad.
pub const Range = struct { start: u64, len: u64 };
pub const Op = struct {
    refs: usize = 1,
    serial: u64,
    before: u64,
    effect: Effect,
    /// What went bad, in order, in a file this write or length change had
    /// grown: the zeros it grows the file by in storage are bad there too.
    rot: []const Range = &.{},
    pub fn retain(op: *Op) *Op {
        op.refs += 1;
        return op;
    }
    pub fn release(op: *Op, gpa: Allocator) void {
        op.refs -= 1;
        if (op.refs != 0) return;
        switch (op.effect) {
            .write => |w| w.image.release(gpa),
            .length => |l| l.image.release(gpa),
            .entries => |e| for (e.changes[0..e.len]) |c| c.name.release(gpa),
            .metadata => {},
        }
        gpa.free(op.rot);
        gpa.destroy(op);
    }
};
pub const Record = struct {
    op: *Op,
    synced: bool = false,
    written: bool = false,
    /// The serial at the first barrier made once it was written out: what is
    /// issued from then on waits for it. 0 before.
    ordered: u64 = 0,
};
pub const State = struct {
    refs: usize = 1,
    nodes: std.ArrayList(Node) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    disk_entries: std.ArrayList(Entry) = .empty,
    pending: std.ArrayList(Record) = .empty,
    /// The bad ranges of every file, as a read meets them: a write over one
    /// is read back from the cache.
    unreadable: std.ArrayList(Unreadable) = .empty,
    /// The bad ranges as storage holds them: one is good again once a write
    /// over it is durable, and a crash brings back the others.
    damaged: std.ArrayList(Unreadable) = .empty,
    serial: u64 = 0,
    barrier: u64 = 0,
    /// The next entry's cookie.
    cookies: u64 = 0,
    pub fn release(s: *State, gpa: Allocator) void {
        s.refs -= 1;
        if (s.refs != 0) return;
        for (s.nodes.items) |n| n.release(gpa);
        for (s.entries.items) |e| e.name.release(gpa);
        for (s.disk_entries.items) |e| e.name.release(gpa);
        for (s.pending.items) |r| r.op.release(gpa);
        s.nodes.deinit(gpa);
        s.entries.deinit(gpa);
        s.disk_entries.deinit(gpa);
        s.pending.deinit(gpa);
        s.unreadable.deinit(gpa);
        s.damaged.deinit(gpa);
        gpa.destroy(s);
    }
    pub fn clone(s: *State, gpa: Allocator) !*State {
        const next = try gpa.create(State);
        next.* = .{ .serial = s.serial, .barrier = s.barrier, .cookies = s.cookies };
        errdefer next.release(gpa);
        try next.nodes.ensureTotalCapacity(gpa, s.nodes.items.len);
        for (s.nodes.items) |n| next.nodes.appendAssumeCapacity(n.retain());
        try next.entries.ensureTotalCapacity(gpa, s.entries.items.len);
        for (s.entries.items) |e| next.entries.appendAssumeCapacity(e.retain());
        try next.disk_entries.ensureTotalCapacity(gpa, s.disk_entries.items.len);
        for (s.disk_entries.items) |e| next.disk_entries.appendAssumeCapacity(e.retain());
        try next.pending.ensureTotalCapacity(gpa, s.pending.items.len);
        for (s.pending.items) |r| {
            _ = r.op.retain();
            next.pending.appendAssumeCapacity(r);
        }
        try next.unreadable.appendSlice(gpa, s.unreadable.items);
        try next.damaged.appendSlice(gpa, s.damaged.items);
        return next;
    }
};
