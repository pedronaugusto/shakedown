//! A simulated disk: inode images, a directory tree and pending persistence effects.
//! Snapshots retain a tree version in O(1); file contents share immutable 4 KiB
//! pages. Power loss may lose any pending sector, name or metadata change that
//! no barrier, nor the optional data-before-metadata ordering, puts before one it
//! keeps. Of two changes it keeps to one place the later stands. A name replacement
//! is one indivisible effect, except a Windows rename across directories.
const std = @import("std");
const expect = @import("../../expect.zig");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const aegis = @import("aegis");
const Source = @import("../../Source.zig");
const state = @import("state.zig");
const names = @import("names.zig");
const Image = state.Image;
const Name = state.Name;
const Entry = state.Entry;
const Node = state.Node;
const Change = state.Change;
const Effect = state.Effect;
const State = state.State;
const Model = @This();

pub const Options = struct {
    names: enum { posix, darwin, windows } = .posix,
    timestamp_granularity: Io.Duration = .fromNanoseconds(1),
    capacity: ?u64 = null,
    sector: u32 = 512,
    durability: Durability = .strict,
    /// The volume's device number, as a stat's `dev` holds it.
    device: u64 = 1,
    /// The simulated process's owner and group: a file it creates takes
    /// them, and a set-owner call changes a file's.
    uid: u32 = 1000,
    gid: u32 = 1000,
    /// Storage faults drawn from the simulation's source as the code under
    /// test reads and writes through its `Io`. All off by default.
    faults: Faults = .{},
};
/// Faults of the device beneath the file system, each a chance in a million,
/// drawn from the simulation's source and kept on its tape, so a failing
/// case shrinks to the faults it needs and replays them. Only calls through
/// the simulation's `Io` meet them; setup (`write`, `mkdir`) and the test's
/// own `read` do not.
///
/// A read draws only over sectors at rest: sectors of the file it reaches
/// that no write or length change waits over for writeout. A read meets at
/// most one new fault of each kind, with the rate times the sectors at rest
/// it reaches as its chance, so a long read draws two choices, not one per
/// sector.
pub const Faults = struct {
    /// Bit rot: a sector at rest a read reaches has every bit inverted, in
    /// what reads return and in the durable image, as `corrupt` does. The
    /// read returns the damage; nothing reports it.
    rot_per_million: u32 = 0,
    /// A latent sector error: a sector at rest a read reaches can no longer
    /// be read, as `failReads` marks it. That read fails with
    /// `InputOutput`, and so does every later read of the sector, after a
    /// crash too, until a write covers it.
    latent_error_per_million: u32 = 0,
    /// A misdirected write: a write lands whole at another sector of the
    /// same file, at the same offset within its sector, inside the size
    /// the file has after the write. The bytes it should have replaced keep
    /// what they held; the file's size is what the write asked for. Drawn
    /// once per write the file system makes, and only where the file has
    /// another such sector. The model holds no other file's blocks, so a
    /// write never lands in another file.
    misdirect_per_million: u32 = 0,
    /// A lost write: the device reports a write done and never stores its
    /// bytes. The write returns success and reads go on returning it, as
    /// the page cache holds it, until the cache is dropped, which here is
    /// a crash. No sync makes it durable, since the file system believes
    /// the device has it; a later write over the same bytes does reach
    /// storage. The file's size and timestamps do, as metadata the file
    /// system writes apart. Unlike a torn write or a crash before a sync,
    /// it loses data a sync promised. Drawn once per write the file system
    /// makes.
    lost_write_per_million: u32 = 0,
    /// A sync that lies: a `data` or `full` sync returns success and does
    /// only what `writeout` does. What it covers reaches the device's
    /// volatile cache, so an OS crash keeps it, but power loss may keep any
    /// subset of it the barriers allow (`crashStates`), until
    /// a later honest `data` or `full` sync on the disk persists it, as a
    /// device flush drains the cache. Barriers stay honoured. Drawn once
    /// per sync; `EveryCrashOptions.lying_syncs` explores lies instead.
    sync_lie_per_million: u32 = 0,
};
/// What a stat carries that `std.Io`'s does not: the device of the file's
/// volume and its owner and group.
pub const Ownership = struct { device: u64, uid: u32, gid: u32 };
pub const Durability = enum { strict, ordered_metadata };
pub const CrashPolicy = enum { lose_all, keep_all, random, os_crash };
pub const Flush = enum { writeout, barrier, data, full };
pub const Error = error{ OutOfMemory, FileNotFound, BadHandle, BadPathName, NameTooLong, NotDir, IsDir, PathAlreadyExists, DirNotEmpty, SymLinkLoop, AccessDenied, NoSpaceLeft, InputOutput, NotOpenForReading, NotOpenForWriting, InvalidArgument, WouldBlock };

/// Internal state; only the owning Sim constructs and destroys an Model.
gpa: Allocator,
source: *Source,
options: Options,
root: *State,
at: Io.Timestamp = .fromNanoseconds(0),
handles: std.ArrayList(Handle) = .empty,
/// The handles a crash or a restore took from whoever had them open, until
/// each is closed. Room is kept in it for every open one.
taken: std.AutoHashMapUnmanaged(u32, void) = .empty,
next_handle: u32 = 1,
lock_epoch: u32 = 0,
maps: std.ArrayList([]align(std.heap.page_size_min) u8) = .empty,
/// The `data` and `full` syncs made so far, honest or not.
syncs: u32 = 0,
/// Private: syncs from this one on lie, as `everyCrash` explores them.
lie_from: ?u32 = null,

pub const Handle = struct {
    id: u32,
    inode: u32,
    offset: u64 = 0,
    read: bool,
    write: bool,
    path_only: bool = false,
    iterate: bool = false,
    lock: Io.File.Lock = .none,
    /// The simulated process that opened it, closed when it ends; 0 for
    /// the test's own.
    owner: u32 = 0,
    /// The handle it is a copy of, or its own id: copies share an offset
    /// and a lock, as descriptors of one open file do.
    opened: u32,
};

pub fn init(gpa: Allocator, source: *Source, options: Options) !*Model {
    aegis.assert.invariant(options.sector > 0, "options.sector > 0");
    aegis.assert.invariant(Grain.fromIoDuration(options.timestamp_granularity, .exact).compare(.fromRaw(0)) == .gt, "Grain.fromIoDuration(options.timestamp_granularity, .exact).compare(.fromRaw(0)) == .gt");
    const fs = try gpa.create(Model);
    errdefer gpa.destroy(fs);
    const root = try gpa.create(State);
    root.* = .{};
    fs.* = .{ .gpa = gpa, .source = source, .options = options, .root = root };
    errdefer root.release(gpa);
    _ = try fs.newNode(.directory, .default_dir, null);
    return fs;
}
pub fn deinit(fs: *Model) void {
    for (fs.maps.items) |memory| fs.gpa.free(memory);
    fs.maps.deinit(fs.gpa);
    fs.handles.deinit(fs.gpa);
    fs.taken.deinit(fs.gpa);
    fs.root.release(fs.gpa);
    fs.gpa.destroy(fs);
}
pub fn unique(fs: *Model) !void {
    if (fs.root.refs == 1) return;
    const next = try fs.root.clone(fs.gpa);
    fs.root.release(fs.gpa);
    fs.root = next;
}
pub fn rounded(fs: *const Model, at: Io.Timestamp) Io.Timestamp {
    const grain = Grain.fromIoDuration(fs.options.timestamp_granularity, .exact);
    return Stamp.fromTimestamp(at, .exact).floor(grain).toTimestamp();
}

/// A timestamp as std keeps it, and the grain it is rounded down to.
const Stamp = aegis.units.Instant(Model, .nanosecond, i96);
const Grain = aegis.units.Duration(.nanosecond, i96);
fn newNode(fs: *Model, kind: Io.File.Kind, permissions: Io.File.Permissions, target: ?[]const u8) !u32 {
    try fs.root.nodes.ensureUnusedCapacity(fs.gpa, 1);
    const image = try Image.empty(fs.gpa);
    errdefer image.release(fs.gpa);
    const name = if (target) |t| try Name.create(fs.gpa, t) else null;
    errdefer if (name) |n| n.release(fs.gpa);
    const meta: state.Meta = .{ .permissions = permissions, .atime = fs.rounded(fs.at), .mtime = fs.rounded(fs.at), .ctime = fs.rounded(fs.at), .uid = fs.options.uid, .gid = fs.options.gid };
    var id: u32 = @intCast(fs.root.nodes.items.len);
    for (fs.root.nodes.items, 0..) |n, i| if (n.kind == .unknown) {
        id = @intCast(i);
        break;
    };
    const node: state.Node = .{ .kind = kind, .live = image, .disk = image.retain(), .meta = meta, .disk_meta = meta, .target = name };
    if (id == fs.root.nodes.items.len) {
        fs.root.nodes.appendAssumeCapacity(node);
    } else {
        fs.root.nodes.items[id].release(fs.gpa);
        fs.root.nodes.items[id] = node;
    }
    return id;
}
pub fn encode(id: u32) Io.File.Handle {
    if (builtin.target.os.tag == .windows) return @ptrFromInt(std.math.maxInt(usize) - 0x7fff_ffff + @as(usize, id) * 4);
    return -1_048_576 - @as(i32, @intCast(id));
}
fn decode(raw: Io.File.Handle) ?u32 {
    if (builtin.target.os.tag == .windows) {
        const value = @intFromPtr(raw); // safe: opaque handle, never dereferenced
        const base = std.math.maxInt(usize) - 0x7fff_ffff;
        if (value < base + 4 or value % 4 != 0) return null;
        return std.math.cast(u32, (value - base) / 4);
    }
    if (raw >= -1_048_576) return null;
    return @intCast(-@as(i64, raw) - 1_048_576);
}
pub fn handle(fs: *Model, raw: Io.File.Handle) Error!*Handle {
    return fs.held(raw) orelse error.BadHandle;
}
/// The handle `raw` names, null where the model holds none.
pub fn held(fs: *Model, raw: Io.File.Handle) ?*Handle {
    const id = decode(raw) orelse return null;
    for (fs.handles.items) |*h| if (h.id == id) return h;
    return null;
}
pub fn directory(fs: *Model, dir: Io.Dir) Error!u32 {
    if (dir.handle == Io.Dir.cwd().handle) return 0;
    const h = try fs.handle(dir.handle);
    if (fs.root.nodes.items[h.inode].kind != .directory) return error.NotDir;
    return h.inode;
}
pub fn openHandle(fs: *Model, inode: u32, read_access: bool, write_access: bool, path_only: bool, iterate: bool) !Io.File { // std's Io vtable returns this simulated handle to the code under test, which owns it as it owns a file the system opened
    if (fs.next_handle >= 0x1000_0000) return error.OutOfMemory;
    const id = fs.next_handle;
    try fs.taken.ensureUnusedCapacity(fs.gpa, @intCast(fs.handles.items.len + 1));
    try fs.handles.append(fs.gpa, .{ .id = id, .inode = inode, .read = read_access, .write = write_access, .path_only = path_only, .iterate = iterate, .opened = id });
    fs.next_handle += 1;
    return .{ .handle = encode(id), .flags = .{ .nonblocking = false } };
}
/// `owner`'s own copy of an open handle, as an inherited descriptor is.
pub fn dup(fs: *Model, raw: Io.File.Handle, owner: u32) Error!Io.File.Handle {
    var copy = (try fs.handle(raw)).*;
    if (fs.next_handle >= 0x1000_0000) return error.OutOfMemory;
    copy.id = fs.next_handle;
    copy.owner = owner;
    try fs.taken.ensureUnusedCapacity(fs.gpa, @intCast(fs.handles.items.len + 1));
    try fs.handles.append(fs.gpa, copy);
    fs.next_handle += 1;
    return encode(copy.id);
}
/// Moves the offset of a handle, and of its copies.
pub fn seek(fs: *Model, raw: Io.File.Handle, offset: u64) Error!void {
    const opened = (try fs.handle(raw)).opened;
    for (fs.handles.items) |*h| if (h.opened == opened) {
        h.offset = offset;
    };
}
/// Marks the handle as opened by simulated process `owner`.
pub fn setOwner(fs: *Model, raw: Io.File.Handle, owner: u32) void {
    const h = fs.held(raw) orelse return; // a handle the model does not hold has no owner to mark
    h.owner = owner;
}

/// Closes every handle simulated process `owner` opened but those in `keep`,
/// its locks with it.
pub fn closeOwned(fs: *Model, owner: u32, keep: []const Io.File.Handle) void {
    if (owner == 0) return;
    var i: usize = 0;
    while (i < fs.handles.items.len) {
        const h = fs.handles.items[i];
        if (h.owner == owner and std.mem.findScalar(Io.File.Handle, keep, encode(h.id)) == null) {
            _ = fs.handles.swapRemove(i);
        } else i += 1;
    }
}

/// Takes every open handle, its locks with it. Whoever holds one still has
/// it to close, as code that unwinds does.
fn takeHandles(fs: *Model) void {
    for (fs.handles.items) |h| fs.taken.putAssumeCapacity(h.id, {});
    fs.handles.clearRetainingCapacity();
}
/// Whether `raw` was taken from whoever closes it now, who has not closed it
/// before.
pub fn closeTaken(fs: *Model, raw: Io.File.Handle) bool {
    return fs.taken.remove(decode(raw) orelse return false);
}

pub fn close(fs: *Model, raw: Io.File.Handle) void {
    const id = decode(raw) orelse return;
    for (fs.handles.items, 0..) |h, i| if (h.id == id) {
        _ = fs.handles.swapRemove(i);
        return;
    };
}
fn separator(fs: *const Model, c: u8) bool {
    return c == '/' or (fs.options.names == .windows and c == '\\');
}
fn sameName(fs: *const Model, a: []const u8, b: []const u8) bool {
    if (fs.options.names == .posix) return std.mem.eql(u8, a, b);
    return names.equal(a, b, fs.options.names == .darwin);
}
fn validName(fs: *const Model, name: []const u8) Error!void {
    if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return error.BadPathName;
    if (fs.options.names != .windows) {
        if (name.len > 255) return error.NameTooLong;
        return;
    }
    var view = std.unicode.Wtf8View.init(name) catch return error.BadPathName;
    var iter = view.iterator();
    var units: usize = 0;
    while (iter.nextCodepoint()) |cp| units += if (cp > 0xffff) @as(usize, 2) else 1;
    if (units > 255) return error.NameTooLong;
    for (name) |c| if (c < 32 or std.mem.findScalar(u8, "<>:\"|?*", c) != null) return error.BadPathName;
    if (name[name.len - 1] == '.' or name[name.len - 1] == ' ') return error.BadPathName;
    const stem = name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |reserved| if (std.ascii.eqlIgnoreCase(stem, reserved)) return error.BadPathName;
    if (stem.len >= 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
        const suffix = stem[3..];
        if (suffix.len == 1 and suffix[0] >= '1' and suffix[0] <= '9') return error.BadPathName;
        for ([_][]const u8{ "¹", "²", "³" }) |digit| if (std.mem.eql(u8, suffix, digit)) return error.BadPathName;
    }
}
fn nameHash(fs: *const Model, name: []const u8) u64 {
    if (fs.options.names == .posix) return std.hash.Wyhash.hash(0, name);
    return names.hash(name, fs.options.names == .darwin);
}
/// A name an entry is made with, its lookup hash computed once.
fn entryName(fs: *const Model, bytes: []const u8) !*Name {
    const name = try Name.create(fs.gpa, bytes);
    name.hash = fs.nameHash(bytes);
    return name;
}
pub fn find(fs: *const Model, entries: []const Entry, parent_id: u32, name: []const u8) ?usize {
    // Every lookup of every path walks the entries: names are compared
    // only where the parent and the hash agree.
    return fs.findHashed(entries, parent_id, fs.nameHash(name), name);
}
fn findHashed(fs: *const Model, entries: []const Entry, parent_id: u32, hash: u64, name: []const u8) ?usize {
    for (entries, 0..) |e, i| if (e.parent == parent_id and e.name.hash == hash and fs.sameName(e.name.bytes, name)) return i;
    return null;
}
fn named(fs: *const Model, inode: u32) bool {
    for (fs.root.entries.items) |e| if (e.inode == inode) return true;
    return false;
}
fn parentOf(fs: *const Model, inode: u32) u32 {
    for (fs.root.entries.items) |e| if (e.inode == inode) return e.parent;
    return 0;
}
pub fn resolve(fs: *Model, base: u32, path: []const u8, follow: bool) Error!u32 {
    return fs.walk(base, path, follow, 0);
}
fn walk(fs: *Model, base: u32, path: []const u8, follow: bool, depth: u8) Error!u32 {
    if (depth >= 40) return error.SymLinkLoop;
    if (path.len == 0) return error.FileNotFound;
    var inode: u32 = if (fs.separator(path[0])) 0 else base;
    var rest = path;
    while (rest.len != 0) {
        while (rest.len > 0 and fs.separator(rest[0])) rest = rest[1..];
        if (rest.len == 0) {
            if (fs.root.nodes.items[inode].kind != .directory) return error.NotDir;
            break;
        }
        var end: usize = 0;
        while (end < rest.len and !fs.separator(rest[end])) end += 1;
        const component = rest[0..end];
        rest = rest[end..];
        if (fs.root.nodes.items[inode].kind != .directory) return error.NotDir;
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            inode = fs.parentOf(inode);
            continue;
        }
        try fs.validName(component);
        const i = fs.find(fs.root.entries.items, inode, component) orelse return error.FileNotFound;
        const child = fs.root.entries.items[i].inode;
        const n = &fs.root.nodes.items[child];
        if (n.kind == .sym_link and (follow or rest.len != 0)) {
            var buffer: [4096]u8 = undefined;
            const target = n.target.?.bytes;
            if (target.len + rest.len > buffer.len) return error.NameTooLong;
            @memcpy(buffer[0..target.len], target);
            @memcpy(buffer[target.len..][0..rest.len], rest);
            return fs.walk(inode, buffer[0 .. target.len + rest.len], follow, depth + 1);
        }
        inode = child;
    }
    return inode;
}
pub const Parent = struct { inode: u32, name: []const u8 };
pub fn parent(fs: *Model, base: u32, path: []const u8) Error!Parent {
    if (path.len == 0) return error.BadPathName;
    var end = path.len;
    while (end > 0 and fs.separator(path[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and !fs.separator(path[start - 1])) start -= 1;
    const name = path[start..end];
    try fs.validName(name);
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadPathName;
    const id = if (start == 0) base else try fs.resolve(base, path[0..start], true);
    if (fs.root.nodes.items[id].kind != .directory) return error.NotDir;
    // A handle outlives its directory's removal, and nothing is made there.
    if (id != 0 and !fs.named(id)) return error.FileNotFound;
    return .{ .inode = id, .name = name };
}
fn record(fs: *Model, effect: Effect) !void {
    const op = try fs.gpa.create(state.Op);
    errdefer fs.gpa.destroy(op);
    try fs.root.pending.ensureUnusedCapacity(fs.gpa, 1);
    fs.root.serial += 1;
    op.* = .{ .serial = fs.root.serial, .before = fs.root.barrier, .effect = effect };
    switch (effect) {
        .write => |w| _ = w.image.retain(),
        .length => |l| _ = l.image.retain(),
        .entries => |e| for (e.changes[0..e.len]) |c| {
            _ = c.name.retain();
        },
        .metadata => {},
    }
    fs.root.pending.appendAssumeCapacity(.{ .op = op });
}
fn recordData(fs: *Model, effects: []const Effect, inode: u32, meta: state.Meta) !void {
    const before = fs.root.pending.items.len;
    const serial = fs.root.serial;
    errdefer {
        while (fs.root.pending.items.len > before) {
            const record_ = fs.root.pending.pop().?;
            record_.op.release(fs.gpa);
        }
        fs.root.serial = serial;
    }
    for (effects) |effect| try fs.record(effect);
    if (!std.meta.eql(meta, fs.root.nodes.items[inode].meta)) try fs.record(.{ .metadata = .{ .inode = inode, .meta = meta } });
}
fn change(fs: *Model, entries: *std.ArrayList(Entry), c: Change) !void {
    if (fs.find(entries.items, c.parent, c.name.bytes)) |i| {
        if (c.inode) |id| {
            entries.items[i].inode = id;
        } else {
            const e = entries.orderedRemove(i);
            e.name.release(fs.gpa);
        }
    } else if (c.inode) |id| {
        try entries.ensureUnusedCapacity(fs.gpa, 1);
        entries.appendAssumeCapacity(.{ .parent = c.parent, .name = c.name.retain(), .inode = id, .cookie = fs.root.cookies });
        fs.root.cookies += 1;
    }
}
fn entryEffect(fs: *Model, changes: []const Change, data_inode: ?u32) !void {
    try fs.root.entries.ensureUnusedCapacity(fs.gpa, changes.len);
    const before = fs.root.pending.items.len;
    const serial = fs.root.serial;
    errdefer {
        while (fs.root.pending.items.len > before) {
            const record_ = fs.root.pending.pop().?;
            record_.op.release(fs.gpa);
        }
        fs.root.serial = serial;
    }
    var effect: Effect = .{ .entries = .{ .changes = undefined, .len = @intCast(changes.len), .data_inode = data_inode } };
    @memcpy(effect.entries.changes[0..changes.len], changes);
    try fs.record(effect);
    var metadata_: [2]state.Meta = undefined;
    for (changes, 0..) |c, i| {
        var meta = fs.root.nodes.items[c.parent].meta;
        meta.mtime = fs.rounded(fs.at);
        meta.ctime = meta.mtime;
        metadata_[i] = meta;
        if (i == 1 and c.parent == changes[0].parent) continue;
        if (!std.meta.eql(meta, fs.root.nodes.items[c.parent].meta)) try fs.record(.{ .metadata = .{ .inode = c.parent, .meta = meta } });
    }
    for (changes, 0..) |c, i| {
        try fs.change(&fs.root.entries, c);
        fs.root.nodes.items[c.parent].meta = metadata_[i];
    }
}
pub fn create(fs: *Model, base: u32, path: []const u8, kind: Io.File.Kind, permissions: Io.File.Permissions, target: ?[]const u8) Error!u32 {
    const p = try fs.parent(base, path);
    if (fs.find(fs.root.entries.items, p.inode, p.name) != null) return error.PathAlreadyExists;
    return fs.createIn(p, kind, permissions, target);
}
fn createIn(fs: *Model, p: Parent, kind: Io.File.Kind, permissions: Io.File.Permissions, target: ?[]const u8) Error!u32 {
    aegis.assert.invariant(fs.find(fs.root.entries.items, p.inode, p.name) == null, "fs.find(fs.root.entries.items, p.inode, p.name) == null");
    try fs.unique();
    const name = try fs.entryName(p.name);
    defer name.release(fs.gpa);
    try fs.root.entries.ensureUnusedCapacity(fs.gpa, 1);
    try fs.root.pending.ensureUnusedCapacity(fs.gpa, 1);
    fs.collect();
    const id = try fs.newNode(kind, permissions, target);
    try fs.entryEffect(&.{.{ .parent = p.inode, .name = name, .inode = id }}, id);
    return id;
}
/// Follow a dangling final symlink for ordinary create, but treat the link
/// itself as existing for an exclusive create, as std's file opens do.
pub fn openOrCreate(fs: *Model, base: u32, path: []const u8, permissions: Io.File.Permissions, exclusive: bool) Error!u32 {
    if (exclusive) {
        if (fs.resolve(base, path, false)) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
        return fs.create(base, path, .file, permissions, null);
    }
    return fs.createTarget(base, path, permissions, 0);
}
fn createTarget(fs: *Model, base: u32, path: []const u8, permissions: Io.File.Permissions, depth: u8) Error!u32 {
    if (depth >= 40) return error.SymLinkLoop;
    if (fs.resolve(base, path, true)) |id| return id else |err| if (err != error.FileNotFound) return err;
    const p = try fs.parent(base, path);
    if (fs.find(fs.root.entries.items, p.inode, p.name)) |i| {
        const node = fs.root.nodes.items[fs.root.entries.items[i].inode];
        if (node.kind == .sym_link) return fs.createTarget(p.inode, node.target.?.bytes, permissions, depth + 1);
    }
    return fs.createIn(p, .file, permissions, null);
}
pub fn remove(fs: *Model, base: u32, path: []const u8, directory_only: bool) Error!void {
    const p = try fs.parent(base, path);
    const i = fs.find(fs.root.entries.items, p.inode, p.name) orelse return error.FileNotFound;
    const entry = fs.root.entries.items[i];
    const n = fs.root.nodes.items[entry.inode];
    if (directory_only and n.kind != .directory) return error.NotDir;
    if (!directory_only and n.kind == .directory) return error.IsDir;
    if (n.kind == .directory) for (fs.root.entries.items) |e| if (e.parent == entry.inode) return error.DirNotEmpty;
    try fs.unique();
    try fs.entryEffect(&.{.{ .parent = p.inode, .name = fs.root.entries.items[i].name, .inode = null }}, null);
}
pub fn rename(fs: *Model, old_base: u32, old_path: []const u8, new_base: u32, new_path: []const u8, preserve: bool) Error!void {
    const from = try fs.parent(old_base, old_path);
    const to = try fs.parent(new_base, new_path);
    const i = fs.find(fs.root.entries.items, from.inode, from.name) orelse return error.FileNotFound;
    const inode = fs.root.entries.items[i].inode;
    if (fs.find(fs.root.entries.items, to.inode, to.name)) |j| {
        if (preserve) return error.PathAlreadyExists;
        const dst = fs.root.entries.items[j].inode;
        if (inode == dst) {
            // Another link of the file, or the entry under the name it has:
            // both stay. What is left is an entry whose case changes.
            if (i != j or std.mem.eql(u8, fs.root.entries.items[i].name.bytes, to.name)) return;
        } else {
            const src_kind = fs.root.nodes.items[inode].kind;
            const dst_kind = fs.root.nodes.items[dst].kind;
            if (src_kind == .directory and dst_kind != .directory) return error.NotDir;
            if (src_kind != .directory and dst_kind == .directory) return error.IsDir;
            if (dst_kind == .directory) for (fs.root.entries.items) |e| if (e.parent == dst) return error.DirNotEmpty;
        }
    }
    if (fs.root.nodes.items[inode].kind == .directory) {
        var ancestor = to.inode;
        while (ancestor != 0) {
            if (ancestor == inode) return error.InvalidArgument;
            ancestor = fs.parentOf(ancestor);
        }
    }
    try fs.unique();
    const name = try fs.entryName(to.name);
    defer name.release(fs.gpa);
    const changes = [_]Change{ .{ .parent = from.inode, .name = fs.root.entries.items[i].name, .inode = null }, .{ .parent = to.inode, .name = name, .inode = inode } };
    if (fs.options.names == .windows and from.inode != to.inode) {
        // Reserve both records before exposing either half of the live rename.
        const checkpoint = try fs.snapshot();
        defer checkpoint.deinit();
        errdefer fs.restoreStorage(checkpoint);
        try fs.unique();
        try fs.entryEffect(changes[0..1], null);
        try fs.entryEffect(changes[1..2], inode);
    } else try fs.entryEffect(&changes, inode);
}
pub fn link(fs: *Model, inode: u32, base: u32, path: []const u8) Error!void {
    if (fs.root.nodes.items[inode].kind == .directory) return error.AccessDenied;
    const p = try fs.parent(base, path);
    if (fs.find(fs.root.entries.items, p.inode, p.name) != null) return error.PathAlreadyExists;
    try fs.unique();
    const name = try fs.entryName(p.name);
    defer name.release(fs.gpa);
    try fs.entryEffect(&.{.{ .parent = p.inode, .name = name, .inode = inode }}, inode);
}
pub fn stat(fs: *const Model, inode: u32) Io.File.Stat {
    const n = fs.root.nodes.items[inode];
    var links: Io.File.NLink = 0;
    for (fs.root.entries.items) |e| if (e.inode == inode) {
        links += 1;
    };
    return .{ .inode = @intCast(inode + 1), .nlink = links, .size = if (n.target) |t| t.bytes.len else n.live.size, .permissions = n.meta.permissions, .kind = n.kind, .atime = n.meta.atime, .mtime = n.meta.mtime, .ctime = n.meta.ctime, .block_size = Image.page_size };
}
/// The ownership of the file a stat reports as `inode`, or null for an
/// inode no file has.
pub fn ownership(fs: *const Model, inode: Io.File.INode) ?Ownership {
    if (inode <= 0 or inode > fs.root.nodes.items.len) return null;
    const n = fs.root.nodes.items[@intCast(inode - 1)];
    if (n.kind == .unknown) return null;
    return .{ .device = fs.options.device, .uid = n.meta.uid, .gid = n.meta.gid };
}
fn used(fs: *const Model) u64 {
    var size: u64 = 0;
    for (fs.root.nodes.items, 0..) |n, id| {
        var linked = id == 0;
        for (fs.root.entries.items) |e| if (e.inode == id) {
            linked = true;
            break;
        };
        if (!linked) for (fs.handles.items) |h| if (h.inode == id) {
            linked = true;
            break;
        };
        if (linked) size +|= n.live.size;
    }
    return size;
}
/// A write the code under test makes through the simulation's `Io`: the
/// write faults `Options.faults` asks for are drawn here.
pub fn put(fs: *Model, inode: u32, requested_offset: u64, bytes: []const u8) Error!usize {
    return fs.store(inode, requested_offset, bytes, true);
}
/// A write; `drawn` draws the faults the options ask for, which setup does not.
fn store(fs: *Model, inode: u32, requested_offset: u64, bytes: []const u8, drawn: bool) Error!usize {
    if (bytes.len == 0) return 0;
    const n = fs.root.nodes.items[inode];
    if (n.kind == .directory) return error.IsDir;
    const requested_end = std.math.add(u64, requested_offset, bytes.len) catch return error.NoSpaceLeft;
    // A lost write lands nowhere; the next write the test misdirected is
    // spent on it all the same.
    const lost = drawn and fs.source.chance(fs.options.faults.lost_write_per_million);
    const offset = if (lost) requested_offset else n.misdirect orelse if (drawn) fs.misdirected(n.live.size, requested_offset, bytes.len) else requested_offset;
    const end = std.math.add(u64, offset, bytes.len) catch return error.NoSpaceLeft;
    // The size is what the write asked for, wherever its bytes landed.
    const size = @max(n.live.size, @max(requested_end, end));
    if (fs.options.capacity) |cap| if (size - n.live.size > cap -| fs.used()) return error.NoSpaceLeft;
    const next = try n.live.edit(fs.gpa, size, offset, bytes);
    errdefer next.release(fs.gpa);
    // The device's own image: a lost write gives it the size and not the
    // bytes; a write after one reaches both.
    const medium: ?*Image = if (lost)
        try (n.medium orelse n.live).edit(fs.gpa, size, 0, &.{})
    else if (n.medium) |m|
        try m.edit(fs.gpa, size, offset, bytes)
    else
        null;
    errdefer if (medium) |m| m.release(fs.gpa);
    try fs.unique();
    try fs.root.unreadable.ensureUnusedCapacity(fs.gpa, 1);
    var meta = n.meta;
    meta.mtime = fs.rounded(fs.at);
    meta.ctime = meta.mtime;
    if (lost) {
        // Nothing of it reaches storage but its size and timestamps.
        const grown: Effect = .{ .length = .{ .inode = inode, .image = medium.? } };
        const effects: []const Effect = if (size > n.live.size) &.{grown} else &.{};
        try fs.recordData(effects, inode, meta);
    } else {
        const written: Effect = .{ .write = .{ .inode = inode, .offset = offset, .len = bytes.len, .image = next } };
        // A write that landed short of the end it asked for grows the file
        // past its bytes, as a length change does.
        const grown: Effect = .{ .length = .{ .inode = inode, .image = next } };
        try fs.recordData(if (size > @max(n.live.size, end)) &.{ grown, written } else &.{written}, inode, meta);
    }
    const node = &fs.root.nodes.items[inode];
    node.live.release(fs.gpa);
    node.live = next;
    if (node.medium) |m| m.release(fs.gpa);
    node.medium = medium;
    node.misdirect = null;
    node.meta = meta;
    if (!lost) readable(&fs.root.unreadable, inode, offset, end, std.math.maxInt(u64));
    return bytes.len;
}
/// How many bytes a write at `offset` has room for.
pub fn room(fs: *const Model, inode: u32, offset: u64) u64 {
    const cap = fs.options.capacity orelse return std.math.maxInt(u64) - offset;
    return fs.root.nodes.items[inode].live.size +| (cap -| fs.used()) -| offset;
}
/// Where a write of `len` bytes at `requested` lands: another sector of the
/// file, at the same offset within it and inside the size the file will
/// have, by `Faults.misdirect_per_million`; else where it was asked to.
fn misdirected(fs: *Model, size: u64, requested: u64, len: usize) u64 {
    const rate = fs.options.faults.misdirect_per_million;
    if (rate == 0) return requested;
    const sector = fs.options.sector;
    const limit = @max(size, requested + len);
    const within = requested % sector;
    // The last sector a write of this length can begin in; there are
    // `last` others than the one asked for.
    const last = (limit - within - len) / sector;
    if (last == 0 or !fs.source.chance(rate)) return requested;
    const asked = requested / sector;
    const other = fs.source.below(last - 1);
    return (if (other < asked) other else other + 1) * sector + within;
}
pub fn setLength(fs: *Model, inode: u32, size: u64) Error!void {
    const n = fs.root.nodes.items[inode];
    if (n.kind == .directory) return error.IsDir;
    if (fs.options.capacity) |cap| if (size -| n.live.size > cap -| fs.used()) return error.NoSpaceLeft;
    const next = try n.live.edit(fs.gpa, size, 0, &.{});
    errdefer next.release(fs.gpa);
    const medium = if (n.medium) |m| try m.edit(fs.gpa, size, 0, &.{}) else null;
    errdefer if (medium) |m| m.release(fs.gpa);
    try fs.unique();
    var meta = n.meta;
    meta.mtime = fs.rounded(fs.at);
    meta.ctime = meta.mtime;
    try fs.recordData(&.{.{ .length = .{ .inode = inode, .image = next } }}, inode, meta);
    const node = &fs.root.nodes.items[inode];
    node.live.release(fs.gpa);
    node.live = next;
    if (node.medium) |m| m.release(fs.gpa);
    node.medium = medium;
    node.meta = meta;
    // What the file no longer holds is no longer bad.
    readable(&fs.root.unreadable, inode, size, std.math.maxInt(u64), std.math.maxInt(u64));
}
/// A read the code under test makes through the simulation's `Io`: the
/// read faults `Options.faults` asks for are drawn here, over the sectors
/// at rest it reaches.
pub fn get(fs: *Model, inode: u32, offset: u64, out: []u8) Error!usize {
    if (out.len == 0) return 0;
    const n = fs.root.nodes.items[inode];
    if (n.kind == .directory) return error.IsDir;
    if (offset >= n.live.size) return 0;
    const end = offset +| @min(@as(u64, out.len), n.live.size -| offset);
    try fs.drawReadFaults(inode, offset, end);
    return fs.fetch(inode, offset, out);
}
/// A read, failing where a bad range meets it; nothing is drawn.
fn fetch(fs: *Model, inode: u32, offset: u64, out: []u8) Error!usize {
    if (out.len == 0) return 0;
    const n = fs.root.nodes.items[inode];
    if (n.kind == .directory) return error.IsDir;
    if (offset >= n.live.size) return 0;
    const end = offset +| @min(@as(u64, out.len), n.live.size -| offset);
    for (fs.root.unreadable.items) |u| if (u.inode == inode and offset < u.start +| u.len and end > u.start) return error.InputOutput;
    return n.live.read(offset, out);
}
/// Bit rot and latent sector errors, by `Options.faults`, over the sectors
/// at rest that `[offset, end)` reaches: at most one of each, with a chance
/// of the rate times those sectors.
fn drawReadFaults(fs: *Model, inode: u32, offset: u64, end: u64) Error!void {
    const faults = fs.options.faults;
    if (faults.rot_per_million == 0 and faults.latent_error_per_million == 0) return;
    const sector = fs.options.sector;
    const first = offset / sector;
    const last = (end - 1) / sector;
    var resting: u64 = 0;
    var sector_at = first;
    while (sector_at <= last) : (sector_at += 1) resting += @intFromBool(fs.atRest(inode, sector_at));
    if (resting == 0) return;
    if (fs.source.chance(scaled(faults.rot_per_million, resting))) {
        const s = fs.restingSector(inode, first, fs.source.below(resting - 1));
        try fs.flip(inode, s * sector, sector);
    }
    if (fs.source.chance(scaled(faults.latent_error_per_million, resting))) {
        const s = fs.restingSector(inode, first, fs.source.below(resting - 1));
        try fs.markUnreadable(inode, s * sector, sector);
    }
}
fn scaled(per_million: u32, sectors: u64) u32 {
    return @intCast(@min(1_000_000, @as(u64, per_million) *| sectors));
}
/// Whether sector `s` of `inode` is at rest: no write over it, and no
/// change of the file's length, waits for writeout.
fn atRest(fs: *const Model, inode: u32, s: u64) bool {
    const sector = fs.options.sector;
    for (fs.root.pending.items) |r| if (!r.written) switch (r.op.effect) {
        .write => |w| if (w.inode == inode and w.offset < (s + 1) * sector and w.offset + w.len > s * sector) return false,
        .length => |l| if (l.inode == inode) return false,
        else => {},
    };
    return true;
}
/// The sector at rest numbered `index` among those from sector `first` on.
fn restingSector(fs: *const Model, inode: u32, first: u64, index: u64) u64 {
    var s = first;
    var left = index;
    while (true) : (s += 1) if (fs.atRest(inode, s)) {
        if (left == 0) return s;
        left -= 1;
    };
}
pub fn metadata(fs: *Model, inode: u32, meta: state.Meta) !void {
    try fs.unique();
    try fs.record(.{ .metadata = .{ .inode = inode, .meta = meta } });
    fs.root.nodes.items[inode].meta = meta;
}
/// Populate a file before a run, including missing parents, and make the setup durable.
pub fn write(fs: *Model, path: []const u8, bytes: []const u8) !void {
    try fs.setupParents(path);
    const id = try fs.openOrCreate(0, path, .default_file, false);
    try fs.setLength(id, 0);
    _ = try fs.store(id, 0, bytes, false);
    try fs.syncSetup();
}
pub fn mkdir(fs: *Model, path: []const u8) !void {
    try fs.setupParents(path);
    const id = fs.resolve(0, path, true) catch |err| if (err == error.FileNotFound) try fs.create(0, path, .directory, .default_dir, null) else return err;
    if (fs.root.nodes.items[id].kind != .directory) return error.NotDir;
    try fs.syncSetup();
}
fn setupParents(fs: *Model, path: []const u8) !void {
    for (path, 0..) |c, i| if (i != 0 and fs.separator(c)) {
        _ = fs.resolve(0, path[0..i], true) catch try fs.create(0, path[0..i], .directory, .default_dir, null);
    };
}
fn syncSetup(fs: *Model) !void {
    try fs.unique();
    for (fs.root.nodes.items) |*n| {
        n.disk.release(fs.gpa);
        n.disk = n.live.retain();
        n.disk_meta = n.meta;
        // Setup makes durable what the test sees.
        if (n.medium) |m| m.release(fs.gpa);
        n.medium = null;
    }
    try fs.root.disk_entries.ensureTotalCapacity(fs.gpa, fs.root.entries.items.len);
    try fs.root.damaged.ensureTotalCapacity(fs.gpa, fs.root.unreadable.items.len);
    fs.root.damaged.clearRetainingCapacity();
    fs.root.damaged.appendSliceAssumeCapacity(fs.root.unreadable.items);
    for (fs.root.disk_entries.items) |e| e.name.release(fs.gpa);
    fs.root.disk_entries.clearRetainingCapacity();
    for (fs.root.entries.items) |e| fs.root.disk_entries.appendAssumeCapacity(e.retain());
    for (fs.root.pending.items) |r| r.op.release(fs.gpa);
    fs.root.pending.clearRetainingCapacity();
}
pub fn read(fs: *Model, gpa: Allocator, path: []const u8) ![]u8 {
    const id = try fs.resolve(0, path, true);
    const image = fs.root.nodes.items[id].live;
    const bytes = try gpa.alloc(u8, @intCast(image.size));
    errdefer gpa.free(bytes);
    _ = try fs.fetch(id, 0, bytes);
    return bytes;
}
pub fn corrupt(fs: *Model, path: []const u8, offset: u64, len: u32) !void {
    try fs.flip(try fs.resolve(0, path, true), offset, len);
}
/// Inverts every bit of `[offset, offset + len)` of a file, in what reads
/// return and in the durable image: media corruption, which already durable
/// data and every later read meet.
fn flip(fs: *Model, id: u32, offset: u64, len: u64) Error!void {
    const n = fs.root.nodes.items[id];
    // The bytes the file holds; storage past them is not the file's.
    const reach = @min(len, n.live.size -| offset);
    const next = try fs.inverted(n.live, offset, reach);
    errdefer next.release(fs.gpa);
    const durable = try fs.inverted(n.disk, offset, reach);
    errdefer durable.release(fs.gpa);
    const medium = if (n.medium) |m| try fs.inverted(m, offset, reach) else null;
    errdefer if (medium) |m| m.release(fs.gpa);
    // Nor does a write that waits for a sync bring the bytes back whole.
    // Snapshots share its record, so it gets one of its own.
    const ops = try fs.gpa.alloc(?*state.Op, fs.root.pending.items.len);
    defer fs.gpa.free(ops);
    @memset(ops, null);
    errdefer for (ops) |op| if (op) |o| o.release(fs.gpa);
    for (ops, fs.root.pending.items) |*op, r| {
        // Whatever of the file ends past the bytes: one that begins past
        // them too grows the file over them.
        const end = switch (r.op.effect) {
            .write => |w| if (w.inode == id) w.offset + w.len else 0,
            .length => |l| if (l.inode == id) l.image.size else 0,
            .metadata, .entries => 0,
        };
        if (reach == 0 or end <= offset) continue;
        const own = try fs.gpa.create(state.Op);
        errdefer fs.gpa.destroy(own);
        const rot = try fs.gpa.alloc(state.Range, r.op.rot.len + 1);
        errdefer fs.gpa.free(rot);
        @memcpy(rot[0..r.op.rot.len], r.op.rot);
        rot[r.op.rot.len] = .{ .start = offset, .len = reach };
        const effect: Effect = switch (r.op.effect) {
            .write => |w| .{ .write = .{ .inode = id, .offset = w.offset, .len = w.len, .image = try fs.inverted(w.image, offset, reach) } },
            .length => |l| .{ .length = .{ .inode = id, .image = try fs.inverted(l.image, offset, reach) } },
            .metadata, .entries => continue,
        };
        own.* = .{ .serial = r.op.serial, .before = r.op.before, .effect = effect, .rot = rot };
        op.* = own;
    }
    try fs.unique();
    for (ops, fs.root.pending.items) |op, *r| if (op) |own| {
        r.op.release(fs.gpa);
        r.op = own;
    };
    const node = &fs.root.nodes.items[id];
    node.live.release(fs.gpa);
    node.disk.release(fs.gpa);
    if (node.medium) |m| m.release(fs.gpa);
    node.live = next;
    node.disk = durable;
    node.medium = medium;
}
/// `image` with every bit of `[offset, offset + len)` inverted, as far as
/// it reaches.
fn inverted(fs: *Model, image: *Image, offset: u64, len: u64) error{OutOfMemory}!*Image {
    const count: usize = @intCast(@min(len, image.size -| offset));
    const bytes = try fs.gpa.alloc(u8, count);
    defer fs.gpa.free(bytes);
    _ = image.read(offset, bytes);
    for (bytes) |*b| b.* ^= 0xff;
    return image.edit(fs.gpa, image.size, offset, bytes);
}
pub fn failReads(fs: *Model, path: []const u8, offset: u64, len: u32) !void {
    const id = try fs.resolve(0, path, true);
    if (len == 0) {
        try fs.unique();
        for ([_]*std.ArrayList(state.Unreadable){ &fs.root.unreadable, &fs.root.damaged }) |list| readable(list, id, 0, std.math.maxInt(u64), std.math.maxInt(u64));
    } else try fs.markUnreadable(id, offset, len);
}
/// Makes `[start, start + len)` of a file unreadable, now and in storage,
/// joined with the bad ranges it meets or touches, so a file's ranges stay
/// disjoint and in order.
fn markUnreadable(fs: *Model, id: u32, start: u64, len: u64) Error!void {
    try fs.unique();
    try fs.root.unreadable.ensureUnusedCapacity(fs.gpa, 1);
    try fs.root.damaged.ensureUnusedCapacity(fs.gpa, 2);
    // In storage it goes bad now, whatever part of it was bad before.
    readable(&fs.root.damaged, id, start, start +| len, std.math.maxInt(u64));
    insertRange(&fs.root.damaged, .{ .inode = id, .start = start, .len = (start +| len) - start, .since = fs.root.serial });
    const list = &fs.root.unreadable;
    var low = start;
    var high = start +| len;
    var i: usize = 0;
    while (i < list.items.len) {
        const u = list.items[i];
        if (u.inode == id and u.start <= high and u.start +| u.len >= low) {
            low = @min(low, u.start);
            high = @max(high, u.start +| u.len);
            _ = list.orderedRemove(i);
        } else i += 1;
    }
    insertRange(list, .{ .inode = id, .start = low, .len = high - low });
}
/// The bad ranges of a file as `from` has them.
pub fn takeRanges(fs: *Model, id: u32, from: *const State) error{OutOfMemory}!void {
    for ([_]*std.ArrayList(state.Unreadable){ &fs.root.unreadable, &fs.root.damaged }, [_][]const state.Unreadable{ from.unreadable.items, from.damaged.items }) |list, bad| {
        readable(list, id, 0, std.math.maxInt(u64), std.math.maxInt(u64));
        for (bad) |u| if (u.inode == id) {
            try list.ensureUnusedCapacity(fs.gpa, 1);
            insertRange(list, u);
        };
    }
}
/// `range` in its place in `list`, which has room for it.
fn insertRange(list: *std.ArrayList(state.Unreadable), range: state.Unreadable) void {
    var at: usize = 0;
    while (at < list.items.len and (list.items[at].inode < range.inode or (list.items[at].inode == range.inode and list.items[at].start < range.start))) at += 1;
    list.insertAssumeCapacity(at, range);
}
/// `[start, end)` of a file reads again, where it went bad before `serial`:
/// a write covered it, as a drive remaps a sector it is written, or the file
/// no longer holds it. Leaves at most one range more, which the caller has
/// room for.
fn readable(list: *std.ArrayList(state.Unreadable), id: u32, start: u64, end: u64, serial: u64) void {
    var i: usize = 0;
    while (i < list.items.len) {
        const u = list.items[i];
        const u_end = u.start +| u.len;
        if (u.inode != id or u.start >= end or u_end <= start or u.since >= serial) {
            i += 1;
            continue;
        }
        if (u.start < start and u_end > end) {
            list.items[i].len = start - u.start;
            list.insertAssumeCapacity(i + 1, .{ .inode = id, .start = end, .len = u_end - end, .since = u.since });
            return;
        }
        if (u.start < start) {
            list.items[i].len = start - u.start;
            i += 1;
        } else if (u_end > end) {
            list.items[i] = .{ .inode = id, .start = end, .len = u_end - end, .since = u.since };
            i += 1;
        } else _ = list.orderedRemove(i);
    }
}
pub fn misdirectNextWrite(fs: *Model, path: []const u8, to_offset: u64) !void {
    const id = try fs.resolve(0, path, true);
    try fs.unique();
    fs.root.nodes.items[id].misdirect = to_offset;
}
fn touches(effect: Effect, id: u32) bool {
    return switch (effect) {
        .write => |w| w.inode == id,
        .length => |l| l.inode == id,
        .metadata => |m| m.inode == id,
        .entries => |e| blk: {
            for (e.changes[0..e.len]) |c| if (c.parent == id) break :blk true;
            break :blk false;
        },
    };
}
/// A raw sync for seams. OutOfMemory is explicit when a snapshot shares the tree.
pub fn flush(fs: *Model, raw: Io.File.Handle, kind: Flush) !void {
    const id = if (raw == Io.Dir.cwd().handle) @as(u32, 0) else (try fs.handle(raw)).inode;
    try fs.flushInode(id, kind);
}
pub fn flushDir(fs: *Model, raw: Io.Dir.Handle, kind: Flush) !void {
    const id = try fs.directory(.{ .handle = raw });
    try fs.flushInode(id, kind);
}
pub fn flushInode(fs: *Model, id: u32, kind: Flush) !void {
    try fs.unique();
    for (fs.root.pending.items) |*r| if (!r.synced and touches(r.op.effect, id)) {
        // fdatasync does not promise permissions or timestamps.
        if (kind == .data and r.op.effect == .metadata) continue;
        r.written = true;
    };
    if (kind == .writeout) return;
    if (kind == .barrier) {
        for (fs.root.pending.items) |*r| if (r.written and r.ordered == 0) {
            r.ordered = fs.root.serial;
        };
        fs.root.barrier = fs.root.serial;
        return;
    }
    // A lying sync has done what writeout does.
    if (fs.lies()) return;
    // A device flush also persists what earlier writeouts handed to this disk.
    // Data-only flushes do not upgrade unrelated metadata to full.
    for (fs.root.pending.items) |*r| {
        if (r.synced or !r.written) continue;
        if (kind == .data and r.op.effect == .metadata) continue;
        // The target's live image already represents all its content effects.
        // Retain it once below; only other writeouts need patch replay.
        const own_content = switch (r.op.effect) {
            .write => |w| w.inode == id,
            .length => |l| l.inode == id,
            else => false,
        };
        try fs.persistPrerequisites(r.op);
        if (own_content) try fs.heal(r.op, 0, std.math.maxInt(u64)) else try fs.apply(r.op, null);
        r.synced = true;
        try fs.supersede(r.op);
    }
    const n = &fs.root.nodes.items[id];
    n.disk.release(fs.gpa);
    // What the device holds: a lost write's bytes never reached it.
    n.disk = (n.medium orelse n.live).retain();
    if (kind == .full) n.disk_meta = n.meta;
    var kept: usize = 0;
    for (fs.root.pending.items) |r| {
        if (r.synced) r.op.release(fs.gpa) else {
            fs.root.pending.items[kept] = r;
            kept += 1;
        }
    }
    fs.root.pending.items.len = kept;
    fs.collect();
}
/// Whether this `data` or `full` sync lies: by `Faults.sync_lie_per_million`,
/// or from sync `lie_from` on. Every sync is counted and draws its chance,
/// so a run makes the same draws whichever syncs lie.
fn lies(fs: *Model) bool {
    const ordinal = fs.syncs;
    fs.syncs +|= 1;
    const drawn = fs.source.chance(fs.options.faults.sync_lie_per_million);
    const forced = if (fs.lie_from) |from| ordinal >= from else false;
    return drawn or forced;
}
/// The names `op` changed are durable as it left them: an earlier change of
/// one, pending since it is another directory's too, no longer says anything
/// of it.
fn supersede(fs: *Model, op: *const state.Op) !void {
    if (op.effect != .entries) return;
    const later = op.effect.entries;
    for (fs.root.pending.items) |*earlier| {
        if (earlier.synced or earlier.op.serial >= op.serial or earlier.op.effect != .entries) continue;
        const e = earlier.op.effect.entries;
        var left: @TypeOf(e) = .{ .changes = undefined, .len = 0, .data_inode = null };
        for (e.changes[0..e.len]) |c| {
            const over = for (later.changes[0..later.len]) |l| {
                if (l.parent == c.parent and fs.sameName(l.name.bytes, c.name.bytes)) break true;
            } else false;
            if (over) continue;
            left.changes[left.len] = c;
            left.len += 1;
            if (c.inode != null) left.data_inode = e.data_inode;
        }
        if (left.len == e.len) continue;
        if (left.len == 0) {
            earlier.synced = true;
            continue;
        }
        // Snapshots share the record.
        const own = try fs.gpa.create(state.Op);
        own.* = .{ .serial = earlier.op.serial, .before = earlier.op.before, .effect = .{ .entries = left } };
        for (left.changes[0..left.len]) |c| _ = c.name.retain();
        earlier.op.release(fs.gpa);
        earlier.op = own;
    }
}
// Ordered metadata cannot become durable ahead of the data it publishes,
// including when a directory sync forces it instead of a crash choosing it.
fn persistPrerequisites(fs: *Model, op: *state.Op) !void {
    if (fs.options.durability != .ordered_metadata or op.effect != .entries) return;
    const id = op.effect.entries.data_inode orelse return;
    for (fs.root.pending.items) |*earlier| {
        if (earlier.synced or earlier.op.serial >= op.serial) continue;
        const required = switch (earlier.op.effect) {
            .write => |w| w.inode == id,
            .length => |l| l.inode == id,
            else => false,
        };
        if (!required) continue;
        try fs.apply(earlier.op, null);
        earlier.synced = true;
    }
}
// Reclaim unlinked, closed inodes after their persistence effects are spent.
// Numeric handles never repeat, even when inode slots are reused.
fn collect(fs: *Model) void {
    for (fs.root.nodes.items, 0..) |*n, id| {
        if (id == 0 or n.kind == .unknown) continue;
        var referenced = false;
        for (fs.root.entries.items) |e| if (e.inode == id or e.parent == id) {
            referenced = true;
            break;
        };
        if (!referenced) for (fs.root.disk_entries.items) |e| if (e.inode == id or e.parent == id) {
            referenced = true;
            break;
        };
        if (!referenced) for (fs.handles.items) |h| if (h.inode == id) {
            referenced = true;
            break;
        };
        if (!referenced) for (fs.root.pending.items) |r| {
            if (r.op.effect == .entries and touches(r.op.effect, @intCast(id))) {
                referenced = true;
                break;
            }
            if (r.op.effect == .entries) for (r.op.effect.entries.changes[0..r.op.effect.entries.len]) |ch| if (ch.inode == @as(u32, @intCast(id))) {
                referenced = true;
                break;
            };
        };
        if (referenced) continue;
        // No name, handle or pending publication can reach this inode anymore.
        // Its leftover timestamps/data cannot affect any future crash image.
        var kept: usize = 0;
        for (fs.root.pending.items) |r| {
            if (touches(r.op.effect, @intCast(id))) r.op.release(fs.gpa) else {
                fs.root.pending.items[kept] = r;
                kept += 1;
            }
        }
        fs.root.pending.items.len = kept;
        for ([_]*std.ArrayList(state.Unreadable){ &fs.root.unreadable, &fs.root.damaged }) |list| {
            var bad: usize = 0;
            for (list.items) |u| if (u.inode != id) {
                list.items[bad] = u;
                bad += 1;
            };
            list.items.len = bad;
        }
        const meta = n.meta;
        n.release(fs.gpa);
        const empty = fs.root.nodes.items[0].live;
        n.* = .{ .kind = .unknown, .live = empty.retain(), .disk = empty.retain(), .meta = meta, .disk_meta = meta };
    }
}
/// What of `[start, end)` the durable write or length change `op` covers is
/// good again in storage.
fn heal(fs: *Model, op: *const state.Op, start: u64, end: u64) error{OutOfMemory}!void {
    const inode, const from, const to = switch (op.effect) {
        .write => |w| .{ w.inode, w.offset, w.offset + w.len },
        .length => |l| .{ l.inode, l.image.size, std.math.maxInt(u64) },
        .metadata, .entries => return,
    };
    try fs.root.damaged.ensureUnusedCapacity(fs.gpa, 1);
    readable(&fs.root.damaged, inode, @max(start, from), @min(end, to), op.serial);
}
/// `op` grew a file in storage by the zeros of `[from, to)`: those that went
/// bad since it was issued are bad there.
fn spoil(fs: *Model, op: *const state.Op, inode: u32, from: u64, to: u64) error{OutOfMemory}!void {
    for (op.rot) |bad| {
        const start = @max(bad.start, from);
        const end = @min(bad.start + bad.len, to);
        if (start >= end) continue;
        const n = &fs.root.nodes.items[inode];
        const next = try fs.inverted(n.disk, start, end - start);
        n.disk.release(fs.gpa);
        n.disk = next;
    }
}
fn apply(fs: *Model, op: *const state.Op, sector_index: ?u64) !void {
    switch (op.effect) {
        .write => |w| {
            var offset = w.offset;
            var len = w.len;
            if (sector_index) |i| {
                const start = (w.offset / fs.options.sector + i) * fs.options.sector;
                offset = @max(start, w.offset);
                len = @min(w.offset + w.len, start + fs.options.sector) - offset;
            }
            const n = &fs.root.nodes.items[w.inode];
            const size = n.disk.size;
            var buffer: [4096]u8 = undefined;
            var pos: u64 = 0;
            while (pos < len) {
                const count: usize = @intCast(@min(buffer.len, len - pos));
                _ = w.image.read(offset + pos, buffer[0..count]);
                const next = try n.disk.edit(fs.gpa, @max(n.disk.size, offset + pos + count), offset + pos, buffer[0..count]);
                n.disk.release(fs.gpa);
                n.disk = next;
                pos += count;
            }
            try fs.spoil(op, w.inode, size, offset);
            try fs.heal(op, offset, offset + len);
        },
        .length => |l| {
            const n = &fs.root.nodes.items[l.inode];
            const size = n.disk.size;
            const next = try n.disk.edit(fs.gpa, l.image.size, 0, &.{});
            n.disk.release(fs.gpa);
            n.disk = next;
            try fs.spoil(op, l.inode, size, l.image.size);
            try fs.heal(op, 0, std.math.maxInt(u64));
        },
        .metadata => |m| fs.root.nodes.items[m.inode].disk_meta = m.meta,
        .entries => |e| {
            try fs.root.disk_entries.ensureUnusedCapacity(fs.gpa, e.len);
            for (e.changes[0..e.len]) |c| try fs.change(&fs.root.disk_entries, c);
        },
    }
}
fn crashed(fs: *Model) !void {
    try fs.root.entries.ensureTotalCapacity(fs.gpa, fs.root.disk_entries.items.len);
    try fs.root.unreadable.ensureTotalCapacity(fs.gpa, fs.root.damaged.items.len);
    fs.root.unreadable.clearRetainingCapacity();
    for (fs.root.damaged.items) |u| {
        const bad = fs.root.unreadable.items;
        if (bad.len != 0 and bad[bad.len - 1].inode == u.inode and bad[bad.len - 1].start + bad[bad.len - 1].len == u.start) {
            bad[bad.len - 1].len += u.len;
        } else fs.root.unreadable.appendAssumeCapacity(.{ .inode = u.inode, .start = u.start, .len = u.len });
    }
    for (fs.root.entries.items) |e| e.name.release(fs.gpa);
    fs.root.entries.clearRetainingCapacity();
    for (fs.root.disk_entries.items) |e| fs.root.entries.appendAssumeCapacity(e.retain());
    for (fs.root.nodes.items) |*n| {
        n.live.release(fs.gpa);
        n.live = n.disk.retain();
        n.meta = n.disk_meta;
        n.misdirect = null;
        n.socket = 0;
        if (n.medium) |m| m.release(fs.gpa);
        n.medium = null;
    }
    for (fs.root.pending.items) |r| r.op.release(fs.gpa);
    fs.root.pending.clearRetainingCapacity();
    fs.root.barrier = 0;
}
/// Power loss. Storage survives; all open handles and locks are invalidated.
/// Failure to allocate leaves the original disk and live tree intact.
pub fn crash(fs: *Model, policy: CrashPolicy) !void {
    const before = try fs.snapshot();
    defer before.deinit();
    errdefer fs.restoreStorage(before);
    try fs.unique();
    if (policy == .keep_all or policy == .os_crash) {
        for (fs.root.pending.items) |r| if (!r.synced and (policy == .keep_all or r.written)) {
            try fs.persistPrerequisites(r.op);
            try fs.apply(r.op, null);
        };
    } else if (policy == .random) {
        var iter = try fs.crashStates(std.math.maxInt(u32));
        defer iter.deinit();
        // Each unit is kept or lost, a draw apiece; what a lost one had to
        // come before is lost with it.
        var kept: std.bit_set.Dynamic = try .initEmpty(fs.gpa, iter.search.units.len);
        defer kept.deinit(fs.gpa);
        for (iter.search.units, 0..) |u, i| {
            if (fs.source.below(1) == 0 or !iter.search.ready(kept, i)) continue;
            try fs.apply(iter.search.before.root.pending.items[u.record].op, u.sector);
            kept.set(i);
        }
    }
    try fs.crashed();
    fs.takeHandles();
}
pub const Snapshot = struct {
    /// Owned reference; release once. Restore borrows it and keeps another reference.
    root: *State,
    gpa: Allocator,
    pub fn deinit(snap: Snapshot) void {
        snap.root.release(snap.gpa);
    }

    /// The live tree's identity, whatever history and inode numbers reached
    /// it: every path reachable from the root, in name order, which of them
    /// name one inode, and each inode's kind, metadata, bytes, target and
    /// damage. Inodes no path reaches are left out; after a crash no handle
    /// is left to reach them. Two trees with one digest look the same to
    /// every call a recovery can make. A 128-bit hash, two 64-bit halves.
    /// Trees that share a file's image hash its bytes once.
    pub fn digest(snap: Snapshot) error{OutOfMemory}!u128 {
        return snap.digestAs(null);
    }

    /// `digest`, with what `contents` holds for an inode in place of its bytes' digest.
    pub fn digestAs(snap: Snapshot, contents: ?*const Contents) error{OutOfMemory}!u128 {
        const tree = snap.root;
        const entries = tree.entries.items;
        // Entries by parent, then name: each directory's children are one
        // run of them, `first[dir]` its start.
        const sorted = try snap.gpa.alloc(u32, entries.len);
        defer snap.gpa.free(sorted);
        for (sorted, 0..) |*s, i| s.* = @intCast(i);
        std.mem.sortUnstable(u32, sorted, entries, struct {
            fn less(es: []const Entry, a: u32, b: u32) bool {
                if (es[a].parent != es[b].parent) return es[a].parent < es[b].parent;
                return std.mem.lessThan(u8, es[a].name.bytes, es[b].name.bytes);
            }
        }.less);
        const first = try snap.gpa.alloc(u32, tree.nodes.items.len + 1);
        defer snap.gpa.free(first);
        var at: u32 = 0;
        for (first, 0..) |*f, dir| {
            while (at < sorted.len and entries[sorted[at]].parent < dir) at += 1;
            f.* = at;
        }
        // The order each inode is first reached in, the identity hashed.
        const order = try snap.gpa.alloc(u32, tree.nodes.items.len);
        defer snap.gpa.free(order);
        @memset(order, std.math.maxInt(u32));
        var w: Walk = .{ .snap = snap, .contents = contents, .sorted = sorted, .first = first, .order = order };
        order[0] = 0;
        w.node(0);
        w.directory(0);
        return w.h.final();
    }

    /// The bad ranges of `inode` into `h`, in offset order, then where they end.
    pub fn badRanges(snap: Snapshot, inode: u32, h: *Digest) void {
        for (snap.root.unreadable.items) |u| if (u.inode == inode) {
            h.update(std.mem.asBytes(&u.start));
            h.update(std.mem.asBytes(&u.len));
        };
        h.update(&.{0xff});
    }

    /// What stands for an inode's bytes in `digestAs`, by inode.
    pub const Contents = std.AutoHashMapUnmanaged(u32, u128);

    pub const Digest = Image.Digest;

    const Walk = struct {
        snap: Snapshot,
        contents: ?*const Contents,
        sorted: []const u32,
        first: []const u32,
        order: []u32,
        reached: u32 = 1,
        h: Digest = .{},

        fn directory(w: *Walk, dir: u32) void {
            const entries = w.snap.root.entries.items;
            for (w.sorted[w.first[dir]..w.first[dir + 1]]) |index| {
                const e = entries[index];
                if (e.inode == dir) continue;
                w.h.update(std.mem.asBytes(&@as(u64, e.name.bytes.len)));
                w.h.update(e.name.bytes);
                const new = w.order[e.inode] == std.math.maxInt(u32);
                if (new) {
                    w.order[e.inode] = w.reached;
                    w.reached += 1;
                }
                w.h.update(std.mem.asBytes(&w.order[e.inode]));
                if (!new) continue;
                const n = w.snap.root.nodes.items[e.inode];
                w.node(e.inode);
                if (n.kind == .directory) w.directory(e.inode);
            }
            // Where this directory's entries end.
            w.h.update(&.{0xff});
        }

        fn node(w: *Walk, id: u32) void {
            const n = w.snap.root.nodes.items[id];
            w.h.update(std.mem.asBytes(&n.kind));
            w.h.add(n.meta);
            w.snap.badRanges(id, &w.h);
            const target = if (n.target) |t| t.bytes else "";
            w.h.update(std.mem.asBytes(&@as(u64, target.len)));
            w.h.update(target);
            const stands = if (w.contents) |c| c.get(id) else null;
            const bytes = stands orelse n.live.digest();
            w.h.update(std.mem.asBytes(&bytes));
        }
    };
};

/// The whole storage state's identity as it stands: each node (kind, live and disk images,
/// metadata on both sides, target, misdirection, medium), the live and the disk entries in
/// their order, each pending record (what it persists, its serial and barrier, how far it has
/// gone), the bad ranges and the counters. `crashStates` reads nothing else, so two models with
/// one digest give the same crash states: `everyCrash` skips a point whose digest is the
/// previous point's. Live fields are hashed too, which only skips less. A 128-bit hash.
pub fn stateDigest(fs: *const Model) u128 {
    const s = fs.root;
    var h: Snapshot.Digest = .{};
    const H = struct {
        fn bytes(d: *Snapshot.Digest, b: []const u8) void {
            d.add(b.len);
            d.update(b);
        }
        fn entries(d: *Snapshot.Digest, list: []const Entry) void {
            d.add(list.len);
            for (list) |e| {
                d.add(.{ e.parent, e.inode, e.cookie });
                bytes(d, e.name.bytes);
            }
        }
    };
    h.add(.{ s.serial, s.barrier, s.cookies, s.nodes.items.len });
    for (s.nodes.items) |n| {
        h.add(.{ n.kind, n.meta, n.disk_meta, n.misdirect, n.medium != null, n.target != null });
        h.add(.{ n.live.digest(), n.disk.digest() });
        if (n.medium) |m| h.add(m.digest());
        if (n.target) |t| H.bytes(&h, t.bytes);
    }
    H.entries(&h, s.entries.items);
    H.entries(&h, s.disk_entries.items);
    h.add(s.pending.items.len);
    for (s.pending.items) |r| {
        h.add(.{ r.synced, r.written, r.ordered, r.op.serial, r.op.before, std.meta.activeTag(r.op.effect) });
        switch (r.op.effect) {
            .write => |w| h.add(.{ w.inode, w.offset, w.len, w.image.digest() }),
            .length => |l| h.add(.{ l.inode, l.image.digest() }),
            .metadata => |m| h.add(.{ m.inode, m.meta }),
            .entries => |e| {
                h.add(.{ e.len, e.data_inode });
                for (e.changes[0..e.len]) |c| {
                    h.add(.{ c.parent, c.inode });
                    H.bytes(&h, c.name.bytes);
                }
            },
        }
    }
    h.add(s.unreadable.items.len);
    for (s.unreadable.items) |u| h.add(.{ u.inode, u.start, u.len });
    h.add(s.damaged.items.len);
    for (s.damaged.items) |u| h.add(u);
    return h.final();
}

pub fn snapshot(fs: *Model) error{OutOfMemory}!Snapshot {
    fs.root.refs += 1;
    return .{ .root = fs.root, .gpa = fs.gpa };
}
/// Restore storage only. Handles and advisory locks are invalidated.
pub fn restoreStorage(fs: *Model, snap: Snapshot) void {
    snap.root.refs += 1;
    fs.root.release(fs.gpa);
    fs.root = snap.root;
}
pub fn restore(fs: *Model, snap: Snapshot) void {
    aegis.assert.invariant(std.meta.eql(fs.gpa, snap.gpa), "std.meta.eql(fs.gpa, snap.gpa)");
    fs.restoreStorage(snap);
    fs.takeHandles();
}
pub const Unit = struct { record: usize, sector: ?u64 };
/// Bounded exploration: increasing number of retained effects, every subset
/// the barriers allow, individual sectors of pending writes included.
/// Identical persisted trees reached by distinct histories are returned once.
///
/// What is kept reaches the tree in the order it was issued, so of two
/// changes to one place, the same sector, the same file's length and its
/// bytes, its metadata or the same name, the later stands. No disk leaves the
/// earlier: a cache holds one version of a sector, a page is not written back
/// twice at once, and a journal replays in order.
pub const CrashStateIterator = struct {
    /// Whether the search ended at a bound of its own before the limit it was
    /// given, with states it did not look for.
    bounded: bool = false,
    /// Private: the search's own.
    search: CrashSearch,

    pub fn deinit(it: *CrashStateIterator) void {
        it.search.deinit();
        it.* = undefined;
    }
    /// The next state, the caller's to release; null after the last.
    pub fn next(it: *CrashStateIterator) error{OutOfMemory}!?Snapshot {
        defer it.bounded = it.search.bounded;
        return it.search.next();
    }
};
/// The search behind `CrashStateIterator`, which owns it: a program asks the
/// iterator.
///
/// What some units leave is gone on from only if no earlier subset leaves the
/// same and can go on as far: whatever could still be made of it is made of
/// that. The cost is that of the trees that differ, not of the subsets.
pub const CrashSearch = struct {
    fs: *Model,
    before: Snapshot,
    units: []Unit,
    limit: u32,
    emitted: u32 = 0,
    /// The most units added one by one before the search ends unfinished.
    most: u64,
    tried: u64 = 0,
    /// Whether it ended at `most`, with states it did not look for.
    bounded: bool = false,
    /// The subsets to go on from, by size; `at` is gone on from now, and
    /// `unit` is the next to add to it.
    subsets: std.ArrayList(Subset) = .empty,
    at: usize = 0,
    unit: usize = 0,
    /// Every tree found, and the index of each by its digest.
    trees: std.ArrayList(Tree) = .empty,
    known: std.AutoHashMapUnmanaged(u128, usize) = .empty,

    const Tree = struct {
        /// The last subset that leaves it.
        newest: usize,
        /// The subsets that leave it and are still to be gone on from, and the
        /// tree itself while there are any.
        waiting: usize = 0,
        snap: ?Snapshot = null,
    };
    const Subset = struct {
        /// Of `units`, which are in the order they were issued.
        has: std.bit_set.Dynamic,
        /// The first unit past the last it has.
        from: usize,
        /// The index in `trees` of what it leaves.
        tree: usize,
        /// Another subset that leaves the same.
        other: ?usize,
    };
    /// Frees the subsets, the trees and the units.
    pub fn deinit(it: *CrashSearch) void {
        for (it.trees.items) |tree| if (tree.snap) |snap| snap.deinit();
        it.trees.deinit(it.fs.gpa);
        it.known.deinit(it.fs.gpa);
        for (it.subsets.items) |*s| s.has.deinit(it.fs.gpa);
        it.subsets.deinit(it.fs.gpa);
        it.before.deinit();
        it.fs.gpa.free(it.units);
        it.* = undefined;
    }
    /// Whether all that unit `c` waits for is in `has`.
    fn ready(it: *const CrashSearch, has: std.bit_set.Dynamic, c: usize) bool {
        for (it.units[0..c], 0..) |needed, i| if (!has.isSet(i) and it.requires(it.units[c], needed)) return false;
        return true;
    }
    /// Whether a subset kept before leaves tree `tree` too and can be added
    /// every unit that `has` can, from unit `from` on: none waits for one that
    /// it lacks and `has` has.
    fn covered(it: *const CrashSearch, tree: usize, has: std.bit_set.Dynamic, from: usize) bool {
        var next_: ?usize = it.trees.items[tree].newest;
        search: while (next_) |i| {
            const s = it.subsets.items[i];
            next_ = s.other;
            if (s.from > from) continue;
            for (it.units[0..from], 0..) |more, m| {
                if (!has.isSet(m) or s.has.isSet(m)) continue;
                for (it.units[from..]) |waits| if (it.requires(waits, more)) continue :search;
            }
            return true;
        }
        return false;
    }
    /// The disk after a crash that kept `unit` over what `base` holds; with
    /// null, after one that kept nothing.
    fn crashedWith(it: *CrashSearch, base: Snapshot, unit: ?Unit) error{OutOfMemory}!Snapshot {
        const saved = try it.fs.snapshot();
        defer saved.deinit();
        it.fs.restoreStorage(base);
        defer it.fs.restoreStorage(saved);
        try it.fs.unique();
        if (unit) |u| try it.fs.apply(it.before.root.pending.items[u.record].op, u.sector);
        try it.fs.crashed();
        return it.fs.snapshot();
    }
    /// Keeps the subset of `from` and `unit`, or the empty one, if it is to be
    /// gone on from. The state it leaves, where that is new.
    fn take(it: *CrashSearch, from: ?usize, unit: usize) error{OutOfMemory}!?Snapshot {
        const gpa = it.fs.gpa;
        var has = if (from) |f| try it.subsets.items[f].has.clone(gpa) else try std.bit_set.Dynamic.initEmpty(gpa, it.units.len);
        errdefer has.deinit(gpa);
        if (from != null) has.set(unit);
        const past = if (from != null) unit + 1 else 0;
        try it.subsets.ensureUnusedCapacity(gpa, 1);
        try it.trees.ensureUnusedCapacity(gpa, 1);
        try it.known.ensureUnusedCapacity(gpa, 1);
        const snap = if (from) |f| try it.crashedWith(it.trees.items[it.subsets.items[f].tree].snap.?, it.units[unit]) else try it.crashedWith(it.before, null);
        const slot = it.known.getOrPutAssumeCapacity(storageDigest(snap.root));
        const new = !slot.found_existing;
        if (new) {
            slot.value_ptr.* = it.trees.items.len;
        } else if (it.covered(slot.value_ptr.*, has, past)) {
            snap.deinit();
            has.deinit(gpa);
            return null;
        }
        const tree = slot.value_ptr.*;
        const index = it.subsets.items.len;
        it.subsets.appendAssumeCapacity(.{ .has = has, .from = past, .tree = tree, .other = if (new) null else it.trees.items[tree].newest });
        if (new) it.trees.appendAssumeCapacity(.{ .newest = index });
        const t = &it.trees.items[tree];
        t.newest = index;
        // One that has the last unit is gone on from no further.
        if (past < it.units.len) {
            t.waiting += 1;
            if (t.snap == null) {
                snap.root.refs += 1;
                t.snap = snap;
            }
        }
        if (new) return snap;
        snap.deinit();
        return null;
    }
    /// The subset `at` has been gone on from by every unit.
    fn leave(it: *CrashSearch) void {
        const subset = it.subsets.items[it.at];
        it.at += 1;
        it.unit = 0;
        if (subset.from == it.units.len) return;
        const t = &it.trees.items[subset.tree];
        t.waiting -= 1;
        if (t.waiting != 0) return;
        t.snap.?.deinit();
        t.snap = null;
    }
    /// Whether `a` and `b` change one place, where the later of the two
    /// stands: the same sector, the same file's length or metadata, or the
    /// same name. Names are compared without case, which only adds pairs.
    pub fn conflicts(it: *const CrashSearch, a: Unit, b: Unit) bool {
        const records = it.before.root.pending.items;
        const x = records[a.record].op.effect;
        const y = records[b.record].op.effect;
        const sector = it.fs.options.sector;
        return switch (x) {
            .write => |w| switch (y) {
                .write => |v| w.inode == v.inode and w.offset / sector + (a.sector orelse 0) == v.offset / sector + (b.sector orelse 0),
                .length => |l| w.inode == l.inode,
                else => false,
            },
            .length => |l| switch (y) {
                .write => |v| l.inode == v.inode,
                .length => |m| l.inode == m.inode,
                else => false,
            },
            .metadata => |m| y == .metadata and y.metadata.inode == m.inode,
            .entries => |e| switch (y) {
                .entries => |f| blk: {
                    for (e.changes[0..e.len]) |c| for (f.changes[0..f.len]) |g| {
                        if (c.parent == g.parent and (std.ascii.eqlIgnoreCase(c.name.bytes, g.name.bytes) or it.fs.sameName(c.name.bytes, g.name.bytes))) break :blk true;
                    };
                    break :blk false;
                },
                else => false,
            },
        };
    }
    /// Whether `unit` persists only after `needed` has: a barrier between
    /// them, or a name published over data that goes first.
    pub fn requires(it: *const CrashSearch, unit: Unit, needed: Unit) bool {
        const records = it.before.root.pending.items;
        const op = records[unit.record].op;
        const earlier = records[needed.record];
        if (earlier.op.serial >= op.serial) return false;
        if (earlier.ordered != 0 and earlier.ordered <= op.before) return true;
        if (it.fs.options.durability != .ordered_metadata or op.effect != .entries) return false;
        const inode = op.effect.entries.data_inode orelse return false;
        return switch (earlier.op.effect) {
            .write => |w| w.inode == inode,
            .length => |l| l.inode == inode,
            else => false,
        };
    }
    /// The next state no earlier subset left, the caller's to release; null
    /// after the last, or at a bound.
    pub fn next(it: *CrashSearch) error{OutOfMemory}!?Snapshot {
        if (it.emitted >= it.limit or it.bounded) return null;
        if (it.subsets.items.len == 0) {
            const snap = try it.take(null, 0);
            it.emitted += 1;
            return snap;
        }
        while (it.at < it.subsets.items.len) {
            const subset = it.subsets.items[it.at];
            const c = @max(it.unit, subset.from);
            if (c >= it.units.len) {
                it.leave();
                continue;
            }
            it.unit = c + 1;
            if (!it.ready(subset.has, c)) continue;
            if (it.tried == it.most) {
                it.bounded = true;
                return null;
            }
            it.tried += 1;
            const snap = try it.take(it.at, c) orelse continue;
            it.emitted += 1;
            return snap;
        }
        return null;
    }
};
/// What a crash left, up to what `sameStorage` compares: the entries whatever
/// their order, each inode's metadata and bytes, and the bad ranges.
fn storageDigest(s: *const State) u128 {
    var entries: u128 = 0;
    for (s.entries.items) |e| {
        var h: Image.Digest = .{};
        h.add(.{ e.parent, e.inode });
        h.update(e.name.bytes);
        entries +%= h.final();
    }
    var h: Image.Digest = .{};
    h.add(.{ entries, s.entries.items.len, s.nodes.items.len });
    for (s.nodes.items) |n| {
        h.add(n.meta);
        h.add(n.live.digest());
    }
    for (s.unreadable.items) |u| h.add(.{ u.inode, u.start, u.len });
    return h.final();
}
/// Whether a crash left the same, compared whole: what the tests hold
/// `storageDigest` to.
fn sameStorage(fs: *const Model, one: *const State, other: *const State) bool {
    if (one.entries.items.len != other.entries.items.len or one.nodes.items.len != other.nodes.items.len) return false;
    for (one.entries.items, other.entries.items) |e, o| {
        // States of one run share their names, and mostly their order.
        if (e.parent == o.parent and e.name == o.name) {
            if (e.inode != o.inode) return false;
            continue;
        }
        const i = fs.findHashed(other.entries.items, e.parent, e.name.hash, e.name.bytes) orelse return false;
        // A listing shows the case a name was given.
        if (e.inode != other.entries.items[i].inode or !std.mem.eql(u8, e.name.bytes, other.entries.items[i].name.bytes)) return false;
    }
    for (one.nodes.items, other.nodes.items) |a, b| {
        if (!std.meta.eql(a.meta, b.meta) or !Image.eql(a.live, b.live)) return false;
    }
    if (one.unreadable.items.len != other.unreadable.items.len) return false;
    for (one.unreadable.items, other.unreadable.items) |a, b| if (!std.meta.eql(a, b)) return false;
    return true;
}
pub fn crashStates(fs: *Model, limit: u32) error{OutOfMemory}!CrashStateIterator {
    var units: std.ArrayList(Unit) = .empty;
    errdefer units.deinit(fs.gpa);
    for (fs.root.pending.items, 0..) |r, i| if (!r.synced) {
        if (r.op.effect == .write) {
            const w = r.op.effect.write;
            const count = (w.offset + w.len - 1) / fs.options.sector - w.offset / fs.options.sector + 1;
            for (0..@intCast(count)) |s| try units.append(fs.gpa, .{ .record = i, .sector = s });
        } else try units.append(fs.gpa, .{ .record = i, .sector = null });
    };
    const owned = try units.toOwnedSlice(fs.gpa);
    return fs.crashStatesOf(owned, limit);
}
/// The states some of the pending units leave, the others lost. Takes `units`,
/// allocated with the model's allocator and in the order `crashStates` has
/// them. No unit left out may be one that a unit in it conflicts with or
/// requires.
pub fn crashStatesOf(fs: *Model, units: []Unit, limit: u32) error{OutOfMemory}!CrashStateIterator {
    errdefer fs.gpa.free(units);
    return .{ .search = .{ .fs = fs, .before = try fs.snapshot(), .units = units, .limit = limit, .most = @max(1 << 16, 16 * @as(u64, limit)) } };
}
pub fn dump(fs: *const Model, w: *Io.Writer) Io.Writer.Error!void {
    for (fs.root.entries.items) |e| try w.print("{d}/{s} -> {d} {t} {d} bytes\n", .{ e.parent, e.name.bytes, e.inode, fs.root.nodes.items[e.inode].kind, fs.root.nodes.items[e.inode].live.size });
}
/// Advisory locks are on open descriptions, and conflict across hard links.
/// Releases the lock `raw` holds; false for a handle the model does not
/// hold, which has none to release.
pub fn unlock(fs: *Model, raw: Io.File.Handle) bool {
    const opened = (fs.held(raw) orelse return false).opened;
    for (fs.handles.items) |*h| if (h.opened == opened) {
        h.lock = .none;
    };
    return true;
}
pub fn tryLock(fs: *Model, raw: Io.File.Handle, lock: Io.File.Lock) Error!bool {
    const wanted = (try fs.handle(raw)).*;
    for (fs.handles.items) |other| if (other.opened != wanted.opened and other.inode == wanted.inode and other.lock != .none and lock != .none) {
        if (lock == .exclusive or other.lock == .exclusive) return false;
    };
    for (fs.handles.items) |*h| if (h.opened == wanted.opened) {
        h.lock = lock;
    };
    return true;
}
/// A canonical path relative to the simulated root.
pub fn realPath(fs: *const Model, inode: u32, out: []u8) Error!usize {
    var chain: [256]u32 = undefined;
    var len: usize = 0;
    var id = inode;
    while (id != 0) {
        if (len == chain.len) return error.NameTooLong;
        chain[len] = id;
        len += 1;
        var found = false;
        for (fs.root.entries.items) |e| if (e.inode == id) {
            id = e.parent;
            found = true;
            break;
        };
        if (!found) return error.FileNotFound;
    }
    if (out.len == 0) return error.NameTooLong;
    out[0] = '/';
    var used_len: usize = 1;
    while (len > 0) {
        len -= 1;
        for (fs.root.entries.items) |e| if (e.inode == chain[len]) {
            if (used_len + e.name.bytes.len + @intFromBool(len > 0) > out.len) return error.NameTooLong;
            @memcpy(out[used_len..][0..e.name.bytes.len], e.name.bytes);
            used_len += e.name.bytes.len;
            if (len > 0) {
                out[used_len] = '/';
                used_len += 1;
            }
            break;
        };
    }
    return used_len;
}

test "a damaged byte stays damaged when the write under it is made durable" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{});
    defer fs.deinit();
    try fs.write("x", "0123");
    try fs.write("y", "0");
    const x = try fs.resolve(0, "x", true);
    _ = try fs.put(x, 0, "abcd");
    try fs.flushInode(x, .writeout);
    const before = try fs.snapshot();
    defer before.deinit();
    try fs.corrupt("x", 0, 1);
    var bytes: [4]u8 = undefined;
    for (0..2) |by| {
        const marked = try fs.snapshot();
        defer marked.deinit();
        defer fs.restoreStorage(marked);
        // Another file's sync, then a crash that keeps what was written out.
        if (by == 0) try fs.flushInode(try fs.resolve(0, "y", true), .full);
        try fs.crash(if (by == 0) .lose_all else .os_crash);
        _ = try fs.get(x, 0, &bytes);
        try std.testing.expectEqualStrings(&.{ 'a' ^ 0xff, 'b', 'c', 'd' }, &bytes);
    }
    // A snapshot from before the damage has its own record of the write.
    fs.restoreStorage(before);
    try fs.crash(.os_crash);
    _ = try fs.get(x, 0, &bytes);
    try std.testing.expectEqualStrings("abcd", &bytes);
}

test "a damaged byte stays damaged where only a length change or a write past it made it" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    for (0..2) |by| {
        const fs = try Model.init(std.testing.allocator, &source, .{});
        defer fs.deinit();
        try fs.write("x", "0123");
        try fs.write("y", "0");
        const x = try fs.resolve(0, "x", true);
        if (by == 0) try fs.setLength(x, 8) else _ = try fs.put(x, 7, "z");
        try fs.flushInode(x, .writeout);
        const before = try fs.snapshot();
        defer before.deinit();
        try fs.corrupt("x", 5, 1);
        const last: u8 = if (by == 0) 0 else 'z';
        var bytes: [8]u8 = undefined;
        for ([_]bool{ true, false }) |synced| {
            const marked = try fs.snapshot();
            defer marked.deinit();
            defer fs.restoreStorage(marked);
            if (synced) try fs.flushInode(try fs.resolve(0, "y", true), .full);
            try fs.crash(if (synced) .lose_all else .os_crash);
            _ = try fs.get(x, 0, &bytes);
            try std.testing.expectEqualStrings(&.{ '0', '1', '2', '3', 0, 0xff, 0, last }, &bytes);
        }
        fs.restoreStorage(before);
        try fs.crash(.os_crash);
        _ = try fs.get(x, 0, &bytes);
        try std.testing.expectEqualStrings(&.{ '0', '1', '2', '3', 0, 0, 0, last }, &bytes);
    }
}

test "a bad sector is good again once a write over it is durable, not before" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{ .sector = 1 });
    defer fs.deinit();
    try fs.write("f", "0123");
    const f = try fs.resolve(0, "f", true);
    try fs.failReads("f", 1, 2);
    var byte: [1]u8 = undefined;
    _ = try fs.put(f, 1, "x");
    try expect.equal(@as(usize, 1), try fs.get(f, 1, &byte));
    {
        const written = try fs.snapshot();
        defer written.deinit();
        defer fs.restoreStorage(written);
        try fs.crash(.lose_all);
        try std.testing.expectError(error.InputOutput, fs.get(f, 1, &byte));
        // So is one the file was cut before.
        try fs.setLength(f, 0);
        try fs.crash(.lose_all);
        try std.testing.expectError(error.InputOutput, fs.get(f, 1, &byte));
    }
    try fs.flushInode(f, .data);
    try fs.crash(.lose_all);
    try expect.equal(@as(usize, 1), try fs.get(f, 1, &byte));
    try expect.equal(@as(u8, 'x'), byte[0]);
    try std.testing.expectError(error.InputOutput, fs.get(f, 2, &byte));
    // One that goes bad under a write already handed over stays bad.
    _ = try fs.put(f, 0, "y");
    try fs.flushInode(f, .writeout);
    try fs.failReads("f", 0, 1);
    try fs.crash(.os_crash);
    try std.testing.expectError(error.InputOutput, fs.get(f, 0, &byte));
}

test "nothing is made in a directory that was deleted" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{});
    defer fs.deinit();
    try fs.write("f", "x");
    try fs.mkdir("d");
    const d = try fs.resolve(0, "d", true);
    const dir = try fs.openHandle(d, true, false, false, true);
    defer fs.close(dir.handle);
    const f = try fs.resolve(0, "f", true);
    try fs.remove(0, "d", true);
    try std.testing.expectError(error.FileNotFound, fs.openOrCreate(d, "x", .default_file, false));
    try std.testing.expectError(error.FileNotFound, fs.openOrCreate(d, "x", .default_file, true));
    try std.testing.expectError(error.FileNotFound, fs.create(d, "x", .directory, .default_dir, null));
    try std.testing.expectError(error.FileNotFound, fs.link(f, d, "x"));
    try std.testing.expectError(error.FileNotFound, fs.rename(0, "f", d, "x", false));
    try expect.equal(f, try fs.resolve(0, "f", true));
}

test "a rename onto the file's other link, or onto its own name, changes nothing" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{});
    defer fs.deinit();
    try fs.write("d1/a", "x");
    try fs.mkdir("d2");
    const a = try fs.resolve(0, "d1/a", true);
    try fs.link(a, 0, "d2/a");
    try fs.rename(0, "d1/a", 0, "d2/a", false);
    try fs.rename(0, "d1", 0, "d1", false);
    try expect.equal(a, try fs.resolve(0, "d1/a", true));
    try expect.equal(a, try fs.resolve(0, "d2/a", true));
}

test "a directory with files in it takes its own name in another case" {
    inline for (.{ .darwin, .windows }) |kind| {
        var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
        defer source.deinit();
        const fs = try Model.init(std.testing.allocator, &source, .{ .names = kind });
        defer fs.deinit();
        try fs.write("Docs/f", "x");
        const docs = try fs.resolve(0, "Docs", true);
        try fs.rename(0, "Docs", 0, "docs", false);
        const at = fs.find(fs.root.entries.items, 0, "DOCS").?;
        try std.testing.expectEqualStrings("docs", fs.root.entries.items[at].name.bytes);
        try expect.equal(docs, fs.root.entries.items[at].inode);
        _ = try fs.resolve(0, "docs/f", true);
    }
}

test "a crash may keep or lose a change of a name's case" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{ .names = .darwin });
    defer fs.deinit();
    try fs.write("a", "x");
    try fs.rename(0, "a", 0, "A", false);
    var it = try fs.crashStates(16);
    defer it.deinit();
    for ([_][]const u8{ "a", "A" }) |name| {
        const snap = (try it.next()).?;
        defer snap.deinit();
        try expect.equal(@as(usize, 1), snap.root.entries.items.len);
        try std.testing.expectEqualStrings(name, snap.root.entries.items[0].name.bytes);
    }
    try std.testing.expect(try it.next() == null);
}

test "a barrier orders what was written out before it, and nothing since the one before" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{ .sector = 1 });
    defer fs.deinit();
    var ids: [3]u32 = undefined;
    for (&ids, [_][]const u8{ "a", "b", "c" }) |*id, path| {
        try fs.write(path, "0");
        id.* = try fs.resolve(0, path, true);
    }
    const a, const b, const c = ids;
    _ = try fs.put(a, 0, "1");
    try fs.flushInode(b, .barrier);
    _ = try fs.put(c, 0, "1");
    try fs.flushInode(c, .writeout);
    try fs.flushInode(a, .barrier);
    _ = try fs.put(b, 0, "1");
    var it = try fs.crashStates(64);
    defer it.deinit();
    var c_alone = false;
    while (try it.next()) |snap| {
        defer snap.deinit();
        var new: [3]bool = undefined;
        for (&new, ids) |*is, id| {
            var byte: [1]u8 = undefined;
            _ = snap.root.nodes.items[id].live.read(0, &byte);
            is.* = byte[0] == '1';
        }
        c_alone = c_alone or (new[2] and !new[0]);
        // The write after the second barrier waits for both before it.
        try std.testing.expect(!new[1] or (new[0] and new[2]));
    }
    try std.testing.expect(c_alone);
}

test "the crash states of saves through one name are found by their trees, not by their subsets" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{});
    defer fs.deinit();
    for (0..6) |_| {
        const id = try fs.openOrCreate(0, "temp", .default_file, false);
        _ = try fs.put(id, 0, "saved");
        try fs.flushInode(id, .full);
        try fs.rename(0, "temp", 0, "dest", false);
    }
    var it = try fs.crashStates(257);
    defer it.deinit();
    try expect.equal(@as(usize, 12), it.search.units.len);
    var count: u32 = 0;
    while (try it.next()) |snap| : (count += 1) snap.deinit();
    // `dest` is absent or any of the six files, and `temp` is absent or one
    // of those made since that one was renamed: 7 + 6 + 5 + 4 + 3 + 2 + 1.
    try expect.equal(@as(u32, 28), count);
    try std.testing.expect(!it.bounded);
    // Of 4096 subsets.
    try std.testing.expect(it.search.tried < 400);
}

test "a search for crash states that does not end says so" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{ .sector = 1 });
    defer fs.deinit();
    try fs.write("f", "0000");
    _ = try fs.put(try fs.resolve(0, "f", true), 0, "1111");
    var it = try fs.crashStates(100);
    defer it.deinit();
    it.search.most = 5;
    var count: u32 = 0;
    while (try it.next()) |snap| : (count += 1) snap.deinit();
    try expect.equal(@as(u32, 6), count);
    try std.testing.expect(it.bounded);
}

/// Adds to `seen` what every subset the barriers allow leaves, each applied
/// whole in the order issued: the states `CrashStateIterator` must reach.
fn everySubset(fs: *Model, seen: *std.ArrayList(Snapshot)) !void {
    var it = try fs.crashStates(std.math.maxInt(u32));
    defer it.deinit();
    const saved = try fs.snapshot();
    defer saved.deinit();
    defer fs.restoreStorage(saved);
    subsets: for (0..@as(usize, 1) << @intCast(it.search.units.len)) |mask| {
        const has: std.bit_set.Integer(16) = .{ .mask = @intCast(mask) };
        for (it.search.units, 0..) |u, i| if (has.isSet(i)) {
            for (it.search.units, 0..) |needed, j| if (!has.isSet(j) and it.search.requires(u, needed)) continue :subsets;
        };
        fs.restoreStorage(it.search.before);
        try fs.unique();
        for (it.search.units, 0..) |u, i| if (has.isSet(i)) try fs.apply(it.search.before.root.pending.items[u.record].op, u.sector);
        try fs.crashed();
        for (seen.items) |snap| {
            if (fs.sameStorage(fs.root, snap.root)) break;
        } else {
            try seen.ensureUnusedCapacity(fs.gpa, 1);
            seen.appendAssumeCapacity(try fs.snapshot());
        }
    }
}

test "of two changes a crash keeps to one place the later stands" {
    for ([_]bool{ true, false }) |ordered| {
        var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
        defer source.deinit();
        const fs = try Model.init(std.testing.allocator, &source, .{});
        defer fs.deinit();
        const id = try fs.openOrCreate(0, "temp", .default_file, true);
        try fs.setLength(id, 0);
        _ = try fs.put(id, 0, "twenty bytes of data");
        try fs.flushInode(id, if (ordered) .barrier else .writeout);
        try fs.link(id, 0, "named");
        const before = try fs.snapshot();
        defer before.deinit();
        var it = try fs.crashStates(256);
        defer it.deinit();
        var empty: u32 = 0;
        var whole: u32 = 0;
        while (try it.next()) |snap| {
            defer snap.deinit();
            const at = fs.find(snap.root.entries.items, 0, "named") orelse continue;
            const size = snap.root.nodes.items[snap.root.entries.items[at].inode].live.size;
            if (size == 0) empty += 1 else whole += 1;
        }
        try std.testing.expect(whole > 0);
        // Without the barrier the bytes may be lost, and the name not.
        try expect.equal(!ordered, empty > 0);
        // Nor does a drawn crash put the length last.
        if (ordered) for (0..512) |_| {
            fs.restoreStorage(before);
            try fs.crash(.random);
            const found = fs.resolve(0, "named", true) catch continue;
            try expect.equal(@as(u64, 20), fs.root.nodes.items[found].live.size);
        };
    }
}

test "a name a sync made durable is not taken back by an earlier change of it" {
    var source: Source = try .init(std.testing.allocator, .{ .prng = 0 });
    defer source.deinit();
    const fs = try Model.init(std.testing.allocator, &source, .{});
    defer fs.deinit();
    for ([_][]const u8{ "from/a", "other/b" }) |path| try fs.write(path, "x");
    try fs.mkdir("to");
    const a = try fs.resolve(0, "from/a", true);
    const b = try fs.resolve(0, "other/b", true);
    try fs.rename(0, "other/b", 0, "to/name", false);
    try fs.rename(0, "from/a", 0, "to/name", false);
    const before = try fs.snapshot();
    defer before.deinit();
    // The second rename is `from`'s too, and the first is not.
    try fs.flushInode(try fs.resolve(0, "from", true), .full);
    var it = try fs.crashStates(64);
    defer it.deinit();
    var kept: [2]bool = @splat(false);
    while (try it.next()) |snap| {
        defer snap.deinit();
        fs.restoreStorage(snap);
        try expect.equal(a, try fs.resolve(0, "to/name", true));
        // What the first did to `other` a crash may still keep or lose.
        const left = fs.resolve(0, "other/b", true) catch null;
        if (left) |id| try expect.equal(b, id);
        kept[@intFromBool(left == null)] = true;
    }
    try std.testing.expect(kept[0] and kept[1]);
    // The record before the sync is a snapshot's still.
    fs.restoreStorage(before);
    try fs.crash(.keep_all);
    try expect.equal(a, try fs.resolve(0, "to/name", true));
}

test "the crash states are those of every subset the barriers allow, applied in the order issued" {
    const gpa = std.testing.allocator;
    var seed: u64 = 0;
    while (seed < 80) : (seed += 1) {
        var source: Source = try .init(gpa, .{ .prng = seed });
        defer source.deinit();
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const fs = try Model.init(gpa, &source, .{ .sector = 2, .durability = if (seed % 2 == 0) .strict else .ordered_metadata });
        defer fs.deinit();
        try fs.write("a", "old");
        try fs.mkdir("d");
        const files = [_][]const u8{ "a", "b", "d/c" };
        // A few random calls, barriers among them, while the units stay few
        // enough to try every subset.
        var steps: u32 = 0;
        while (steps < 9) : (steps += 1) {
            var units: usize = 0;
            for (fs.root.pending.items) |r| units += if (r.op.effect == .write) 2 else 1;
            if (units >= 7) break;
            const name = files[random.uintLessThan(usize, files.len)];
            switch (random.uintLessThan(u8, 5)) {
                0 => {
                    const id = fs.openOrCreate(0, name, .default_file, false) catch continue;
                    _ = fs.put(id, random.uintLessThan(u64, 3), "xy") catch continue;
                },
                1 => fs.rename(0, name, 0, files[random.uintLessThan(usize, files.len)], false) catch continue,
                2 => fs.remove(0, name, false) catch continue,
                3 => {
                    const id = fs.resolve(0, name, true) catch continue;
                    fs.setLength(id, random.uintLessThan(u64, 4)) catch continue;
                },
                else => {
                    const id = fs.resolve(0, name, true) catch continue;
                    fs.flushInode(id, if (random.boolean()) .barrier else .writeout) catch continue;
                },
            }
        }
        var it = try fs.crashStates(std.math.maxInt(u32));
        defer it.deinit();
        var found: std.ArrayList(Snapshot) = .empty;
        var wanted: std.ArrayList(Snapshot) = .empty;
        defer for ([_]*std.ArrayList(Snapshot){ &found, &wanted }) |states| {
            for (states.items) |snap| snap.deinit();
            states.deinit(gpa);
        };
        while (true) {
            try found.ensureUnusedCapacity(gpa, 1);
            found.appendAssumeCapacity(try it.next() orelse break);
        }
        try everySubset(fs, &wanted);
        // The same trees, not only as many.
        try expect.equal(wanted.items.len, found.items.len);
        for (wanted.items) |want| {
            for (found.items) |snap| {
                if (fs.sameStorage(want.root, snap.root)) break;
            } else return error.StateNotReached;
        }
    }
}
