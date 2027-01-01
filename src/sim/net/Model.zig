//! Owned network state. No kernel sockets, task pointers, or wall clock.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Model = @This();
const Handle = Io.net.Socket.Handle;
const Address = Io.net.IpAddress;
const NodeTag = struct {};
/// A node of the network: the namespace of its sockets and addresses. Ids
/// are dense from 0, issued only by `addNode`; two nodes are two ids, and
/// an id is not a handle, a task or a count.
pub const NodeId = aegis.id.Id(NodeTag, u32);
pub const Dist = union(enum) {
    fixed: Io.Duration,
    uniform: struct { min: Io.Duration, max: Io.Duration },
    exponential: struct { mean: Io.Duration },
};
/// How much waits on a link, by one count or the other.
pub const Size = union(enum) { packets: u32, bytes: u64 };
/// When a link says that it is congested: it marks a datagram whose sender
/// takes marks (ECT(0) or ECT(1)) as having met congestion (CE), and drops
/// one whose sender does not, as RFC 3168 §5 has a router do.
pub const Congestion = struct {
    /// The chance of each datagram, in a million.
    per_million: u32 = 0,
    /// Once more than this waits as the datagram comes. Needs a `bandwidth`.
    above: ?Size = null,
};
/// What a link does to the ECN mark of each datagram, its own aside: networks
/// that rewrite the whole byte are why a sender must check that its marks
/// arrive (RFC 9000 §13.4.2).
pub const Marks = enum {
    kept,
    /// No datagram says that its sender takes marks.
    cleared,
    /// ECT(0) arrives as ECT(1), and ECT(1) as ECT(0).
    swapped,
    /// Each datagram whose sender takes marks arrives as one that met
    /// congestion.
    congested,
};
/// What becomes of a datagram longer than a link's `mtu` that may not be
/// fragmented.
pub const TooBig = enum {
    /// It is lost and nobody is told, as behind a router whose ICMP messages
    /// are filtered (RFC 4821 §1).
    swallowed,
    /// The send fails with `MessageOversize`, as where the interface itself
    /// has that size, or the system has learned the path's.
    refused,
};
/// What each direction of a link does to what goes over it.
pub const Link = struct {
    latency: Dist = .{ .fixed = .fromMicroseconds(100) },
    loss_per_million: u32 = 0,
    duplicate_per_million: u32 = 0,
    reorder_per_million: u32 = 0,
    /// Bytes a second, one packet after another; null for no limit.
    bandwidth: ?u64 = null,
    /// The room for datagrams that wait for the `bandwidth`, the one being
    /// sent aside: one that finds too little left is dropped. A stream's
    /// packets take room and are never dropped. Null for no bound.
    queue: ?Size = null,
    congestion: Congestion = .{},
    marks: Marks = .kept,
    /// The longest IP packet the link carries, its headers counted: 28 bytes
    /// of a datagram's over IPv4, 48 over IPv6. A longer datagram arrives all
    /// the same, as its fragments put together, unless its socket forbids that
    /// (`Sockets.Option.dont_fragment`) or it is one of a buffer cut into
    /// segments. Streams keep below it by themselves. Null for no bound.
    mtu: ?u32 = null,
    too_big: TooBig = .swallowed,
    /// The bytes a stream's receiver has room for.
    buffer: u32 = 256 * 1024,
};
pub const Options = struct { default_link: Link = .{}, max_packets: u32 = 1024 };
pub const Error = error{ OutOfMemory, SystemResources, AddressInUse, AddressUnavailable, ConnectionRefused, ConnectionResetByPeer, ConnectionTimedOut, NetworkUnreachable, SocketUnconnected, MessageOversize, UnsupportedSocketMode, InvalidLink, AccessDenied };
const State = struct {
    value: Link,
    held: bool = false,
    partitioned: bool = false,
    /// When what was sent over it is through, at its bandwidth.
    available: i64 = 0,
    /// What waits for the bandwidth, the first to go first, and its bytes.
    waiting: std.ArrayList(Waiting) = .empty,
    waiting_bytes: u64 = 0,

    const Waiting = struct { start: i64, len: u32 };
    /// Lets go of what no longer waits at `now`: its turn has come.
    fn begun(s: *State, now: i64) void {
        var count: usize = 0;
        for (s.waiting.items) |w| {
            if (w.start > now) break;
            s.waiting_bytes -= w.len;
            count += 1;
        }
        if (count != 0) s.waiting.replaceRangeAssumeCapacity(0, count, &.{});
    }
    /// Whether what waits, with `packets` and `bytes` more, is more than `most`.
    fn exceeds(s: *const State, most: Size, packets: u32, bytes: u64) bool {
        return switch (most) {
            .packets => |n| s.waiting.items.len + packets > n,
            .bytes => |n| s.waiting_bytes + bytes > n,
        };
    }
};
/// The ECN field of a traffic class (RFC 3168 §5).
const ecn = struct {
    const mask: u8 = 3;
    const none: u8 = 0;
    const ect1: u8 = 1;
    const ect0: u8 = 2;
    const ce: u8 = 3;
};
/// `class` as a link of `marks` hands it on.
fn remarked(class: u8, marks: Marks) u8 {
    const mark = class & ecn.mask;
    const became = switch (marks) {
        .kept => mark,
        .cleared => ecn.none,
        .swapped => switch (mark) {
            ecn.ect0 => ecn.ect1,
            ecn.ect1 => ecn.ect0,
            else => mark,
        },
        .congested => if (mark == ecn.none) ecn.none else ecn.ce,
    };
    return (class & ~ecn.mask) | became;
}
pub const Socket = struct {
    handle: Handle,
    node: NodeId,
    address: Address,
    kind: enum { stream, listener, datagram },
    peer: ?Handle = null,
    listener: ?Handle = null,
    local: bool = false,
    connected: bool = true,
    accepted: bool = false,
    backlog: u31 = 128,
    path: []u8 = &.{},
    bytes: []u8 = &.{},
    head: usize = 0,
    len: usize = 0,
    reserved: usize = 0,
    last_delivery: i64 = 0,
    send_closed: bool = false,
    receive_closed: bool = false,
    reset: bool = false,
    timed_out: bool = false,
    allow_broadcast: bool = false,
    /// What its program turned on for its datagrams.
    options: DatagramOptions = .{},
    /// Its port shared, as `SO_REUSEADDR` and `SO_REUSEPORT` share it: a
    /// later bind of the port that shares it too is let through.
    reuse: bool = false,
    /// Whether the program named the port it connects from, and so keeps it
    /// until it closes the socket.
    named: bool = false,
    /// Whether it is the end that connected, and to where: a connection's
    /// destination, whatever became of the end that answered.
    client: bool = false,
    dialed: ?struct { node: NodeId, address: Address } = null,
    /// Where the accepted end's client connects from.
    remote: ?Address = null,
    /// The port other nodes see a datagram socket at, once a router between
    /// has given it one (`changePorts`); null while it is its own.
    outside: ?u16 = null,
    /// Its connection's way is gone: an end's address is another now, or the
    /// port a router kept for it. What goes either way is lost.
    stranded: bool = false,
    /// No listener was there, or none with room, when the handshake came.
    refused: bool = false,
    /// The end of what its peer sends has come.
    ended: bool = false,
    /// The end of what it sends, and a reset, are sent once each.
    end_sent: bool = false,
    reset_sent: bool = false,
    /// Bytes sent to a peer that is gone, until its reset comes.
    adrift: usize = 0,
    datagrams: std.ArrayList(*Packet) = .empty,
    /// The simulated process that opened it, closed when it ends; 0 for
    /// the test's own.
    owner: u32 = 0,
    /// Closed by its owner while its last bytes were still on their way: it
    /// stays until they arrive and its peer closes, so the peer reads them
    /// and then the end of the stream, as TCP's orderly close has it.
    closed: bool = false,

    /// Sets one of a datagram socket's options.
    pub fn set(s: *Socket, option: Option) void {
        switch (option) {
            inline else => |value, name| @field(s.options, @tagName(name)) = value,
        }
    }
    /// Whether its connection ended with no one left who holds this end: its
    /// owner closed it, or nobody accepted it yet.
    fn over(s: *const Socket) bool {
        return s.dead() and (s.closed or (s.listener != null and !s.accepted));
    }
    /// Whether its connection was reset or timed out, its owner told or not.
    fn dead(s: *const Socket) bool {
        return s.reset or s.timed_out;
    }
    /// Whether it holds `addr`'s port on `node`, for that address or for any.
    /// A Unix socket holds no port.
    fn at(s: *const Socket, node: NodeId, addr: Address) bool {
        if (s.node != node or s.path.len != 0 or s.local) return false;
        if (std.meta.activeTag(s.address) != std.meta.activeTag(addr) or s.address.getPort() != addr.getPort()) return false;
        return wildcard(s.address) or wildcard(addr) or sameIp(s.address, addr);
    }
    /// Whether what is sent to `addr` on `node` comes to it: from another node
    /// (`outer`), at the port that one sees.
    fn answers(s: *const Socket, node: NodeId, addr: Address, outer: bool) bool {
        const port = s.outside orelse return s.at(node, addr);
        if (!outer) return s.at(node, addr);
        var own = addr;
        own.setPort(s.address.getPort());
        return port == addr.getPort() and s.at(node, own);
    }
};
/// One option of a datagram socket, as `Sim.Sockets.set` takes it.
pub const Option = union(enum) {
    /// Each datagram received tells its traffic class, the ECN mark in its
    /// two low bits: `IP_RECVTOS`, `IPV6_RECVTCLASS`.
    receive_marks: bool,
    /// Each tells the local address it came to: `IP_PKTINFO`, the BSDs'
    /// `IP_RECVDSTADDR`, `IPV6_RECVPKTINFO`.
    receive_address: bool,
    /// Each tells when it came: `SO_TIMESTAMPNS`, or `SO_TIMESTAMP` on the
    /// Darwin systems and the BSDs.
    receive_time: bool,
    /// Datagrams of one size that came one after another are received as one
    /// buffer, which tells the size: Linux's `UDP_GRO`.
    receive_segments: bool,
    /// What it sends is not fragmented: Linux's `IP_MTU_DISCOVER` as
    /// `IP_PMTUDISC_DO` or `IP_PMTUDISC_PROBE`, `IP_DONTFRAG` or
    /// `IP_DONTFRAGMENT` elsewhere, and `IPV6_DONTFRAG`.
    dont_fragment: bool,
    /// The traffic class of what it sends, unless a datagram says its own:
    /// `IP_TOS`, `IPV6_TCLASS`.
    traffic_class: u8,
};
/// A datagram socket's options, as `Socket.set` left them.
pub const DatagramOptions = struct {
    receive_marks: bool = false,
    receive_address: bool = false,
    receive_time: bool = false,
    receive_segments: bool = false,
    dont_fragment: bool = false,
    traffic_class: u8 = 0,
};
/// What a sender attaches to one send.
pub const Attached = struct {
    /// The traffic class; null for the socket's.
    class: ?u8 = null,
    /// The address it is sent from; null for the socket's.
    source: ?Address = null,
    /// The bytes of each datagram the buffer is cut into, the last one what is
    /// left; 0 sends it as one.
    segment: u16 = 0,
};
const Packet = struct {
    from: Handle,
    to: Handle,
    source: Address,
    /// Where a datagram was sent; null for a stream's.
    destination: ?Address = null,
    /// A datagram's traffic class: the DSCP, and the ECN mark in the two low
    /// bits (RFC 2474, RFC 3168 §5).
    class: u8 = 0,
    /// The bytes of each datagram gathered in it, the last one's aside; 0
    /// where it is one datagram.
    segment: u16 = 0,
    a: NodeId,
    b: NodeId,
    kind: enum { stream, datagram, handshake, end, reset },
    at: i64,
    /// When it left its sender: what a partition's expiry counts from.
    born: i64,
    delivery: i64,
    blocked: bool = false,
    /// Sent again until its sender gave up: it expires when it is due.
    lost: bool = false,
    seq: u64,
    len: usize = 0,
    /// Room for `most_carried` bytes; none for a stream's end or a reset.
    data: []u8,
};
const most_carried = 65536;
/// The most datagrams gathered in one buffer, and the most bytes: Linux's
/// `UDP_GRO_CNT_MAX`, and what a UDP datagram over IPv4 has room for.
const most_gathered = .{ .datagrams = 64, .bytes = 65507 };
const expiry = 60000000000;
fn order(_: void, a: *Packet, b: *Packet) std.math.Order {
    if (a.blocked != b.blocked) return if (a.blocked) .gt else .lt;
    return if (a.at == b.at) std.math.order(a.seq, b.seq) else std.math.order(a.at, b.at);
}
names: std.StringHashMapUnmanaged(NodeId) = .empty,
gpa: std.mem.Allocator,
options: Options,
now: i64 = 0,
change: u32 = 0,
next_handle: u32 = 10000,
next_port: u16 = 49152,
sequence: u64 = 0,
node_count: u32 = 0,
addresses: std.ArrayList(struct { node: NodeId, address: Address }) = .empty,
links: std.AutoHashMapUnmanaged(LinkKey, State) = .empty,
sockets: std.AutoHashMapUnmanaged(Handle, *Socket) = .empty,
/// The sockets a kill took from the tasks of a node, until each is closed.
/// Room is kept in it for every socket there is.
taken: std.AutoHashMapUnmanaged(Handle, void) = .empty,
owned: std.ArrayList(*Socket) = .empty,
idle: std.ArrayList(*Socket) = .empty,
packets: std.ArrayList(*Packet) = .empty,
free_packets: std.ArrayList(*Packet) = .empty,
/// Packets for the ends of streams and for resets, which no close may lack:
/// two are free for every socket there is.
signals: std.ArrayList(*Packet) = .empty,
free_signals: std.ArrayList(*Packet) = .empty,
queue: std.PriorityQueue(*Packet, void, order),
drawn_by: ?*anyopaque = null,
draw_fn: ?*const fn (*anyopaque, u64) u64 = null,

pub fn init(gpa: std.mem.Allocator, options: Options) Model {
    return .{ .gpa = gpa, .options = options, .queue = .initContext({}) };
}
pub fn deinit(m: *Model) void {
    for (m.owned.items) |s| {
        m.gpa.free(s.path);
        m.gpa.free(s.bytes);
        s.datagrams.deinit(m.gpa);
        m.gpa.destroy(s);
    }
    for ([_][]const *Packet{ m.packets.items, m.signals.items }) |list| for (list) |p| {
        m.gpa.free(p.data);
        m.gpa.destroy(p);
    };
    var names = m.names.keyIterator();
    while (names.next()) |name| m.gpa.free(name.*);
    m.names.deinit(m.gpa);
    m.queue.deinit(m.gpa);
    m.free_packets.deinit(m.gpa);
    m.packets.deinit(m.gpa);
    m.free_signals.deinit(m.gpa);
    m.signals.deinit(m.gpa);
    m.sockets.deinit(m.gpa);
    m.taken.deinit(m.gpa);
    m.owned.deinit(m.gpa);
    m.idle.deinit(m.gpa);
    var links = m.links.valueIterator();
    while (links.next()) |state| state.waiting.deinit(m.gpa);
    m.links.deinit(m.gpa);
    m.addresses.deinit(m.gpa);
    m.* = undefined;
}
/// The link from `a` to `b`: the key of its state in `links`.
const LinkKey = struct { from: NodeId, to: NodeId };
fn key(a: NodeId, b: NodeId) LinkKey {
    return .{ .from = a, .to = b };
}
pub fn addNode(m: *Model, addresses: []const Address) error{OutOfMemory}!NodeId {
    const index = m.node_count;
    const id: NodeId = .fromRaw(index);
    try m.links.ensureUnusedCapacity(m.gpa, 2 * index + 1);
    try m.addresses.ensureUnusedCapacity(m.gpa, @max(1, addresses.len));
    for (0..index + 1) |other| {
        const peer: NodeId = .fromRaw(@intCast(other));
        m.links.putAssumeCapacity(key(id, peer), .{ .value = m.options.default_link });
        if (peer != id) m.links.putAssumeCapacity(key(peer, id), .{ .value = m.options.default_link });
    }
    if (addresses.len == 0) {
        // One a node was given is not given again.
        var n = index;
        const free = while (true) : (n += 1) {
            const own: Address = .{ .ip4 = .{ .bytes = .{ 10, @truncate(n >> 16), @truncate(n >> 8), @truncate(n + 1) }, .port = 0 } };
            if (m.holder(own) == null) break own;
        };
        m.addresses.appendAssumeCapacity(.{ .node = id, .address = free });
    } else for (addresses) |addr| {
        const by = m.holder(addr) orelse id;
        aegis.assert.invariant(by == id, "an address is one node's: another node has this one");
        m.addresses.appendAssumeCapacity(.{ .node = id, .address = addr });
    }
    m.node_count += 1;
    return id;
}
/// Gives `node` other addresses, in place of those it had: a machine that went
/// to another network, or, given none, to no network at all. A socket bound to
/// every address goes on from the new one. What is on its way to an old
/// address is lost, and so is all that a connection from or to one sends from
/// now on: neither end is told, and what is unanswered expires as in a
/// partition.
pub fn move(m: *Model, node: NodeId, addresses: []const Address) error{OutOfMemory}!void {
    try m.addresses.ensureUnusedCapacity(m.gpa, addresses.len);
    for (addresses) |addr| {
        const by = m.holder(addr) orelse node;
        aegis.assert.invariant(by == node, "an address is one node's: another node has this one");
    }
    var kept: usize = 0;
    for (m.addresses.items) |item| if (item.node != node) {
        m.addresses.items[kept] = item;
        kept += 1;
    };
    m.addresses.shrinkRetainingCapacity(kept);
    for (addresses) |addr| m.addresses.appendAssumeCapacity(.{ .node = node, .address = addr });
    var it = m.sockets.valueIterator();
    while (it.next()) |item| {
        const s = item.*;
        // The router it was behind is not where it is now.
        if (s.node == node) s.outside = null;
        const to = s.dialed orelse continue;
        if (m.route(s.node, s.address) != s.node or m.route(to.node, to.address) != to.node) m.strand(s);
    }
    m.relinked();
}
/// Has the router `node` is behind forget every port it keeps for the node's
/// sockets, and keep a new one for each: other nodes see its datagrams come
/// from there, and reach it nowhere else. What is on its way to an old port is
/// lost, and so is all that its connections with other nodes send from now on.
/// What the node sends itself passes no router.
pub fn changePorts(m: *Model, node: NodeId) error{SystemResources}!void {
    // In the order they were opened, which is the same in each run.
    for (m.owned.items) |s| {
        if (m.sockets.get(s.handle) != s) continue;
        if (s.kind == .datagram and s.node == node) {
            var addr = s.address;
            try m.freePort(node, &addr, .datagram);
            s.outside = addr.getPort();
        } else if (s.dialed) |to| {
            if (s.node != to.node and (s.node == node or to.node == node)) m.strand(s);
        }
    }
    m.relinked();
}
fn strand(m: *Model, s: *Socket) void {
    s.stranded = true;
    if (m.sockets.get(s.peer orelse return)) |peer| peer.stranded = true;
}
/// The node that has `addr`; null for one no node has. A loopback address is
/// every node's own.
fn holder(m: *Model, addr: Address) ?NodeId {
    if (loopback(addr)) return null;
    for (m.addresses.items) |a| if (sameIp(a.address, addr)) return a.node;
    return null;
}
/// The first address of `node`; its loopback one when it has moved to none.
pub fn address(m: *Model, node: NodeId) Address {
    for (m.addresses.items) |item| if (item.node == node) return item.address;
    return .{ .ip4 = .loopback(0) };
}
fn sameIp(a: Address, b: Address) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .ip4 => |v| std.mem.eql(u8, &v.bytes, &b.ip4.bytes),
        .ip6 => |v| std.mem.eql(u8, &v.bytes, &b.ip6.bytes),
    };
}
fn wildcard(a: Address) bool {
    return switch (a) {
        .ip4 => |v| std.mem.allEqual(u8, &v.bytes, 0),
        .ip6 => |v| std.mem.allEqual(u8, &v.bytes, 0),
    };
}
fn loopback(a: Address) bool {
    return sameIp(a, .{ .ip4 = .loopback(0) }) or sameIp(a, .{ .ip6 = .loopback(0) });
}
fn route(m: *Model, caller: NodeId, address_: Address) ?NodeId {
    return if (loopback(address_)) caller else m.holder(address_);
}
/// The address, its port 0, that what `node` sends to `to` comes from where
/// its socket names none: a loopback address's own, as a kernel has it, else
/// the node's first of the same family. Null where it has none.
fn sourceTo(m: *Model, node: NodeId, to: Address) ?Address {
    const found: Address = if (loopback(to)) to else for (m.addresses.items) |a| {
        if (a.node == node and std.meta.activeTag(a.address) == std.meta.activeTag(to)) break a.address;
    } else return null;
    return switch (found) {
        .ip4 => |a| .{ .ip4 = .{ .bytes = a.bytes, .port = 0 } },
        .ip6 => |a| .{ .ip6 = .{ .bytes = a.bytes, .port = 0 } },
    };
}
pub fn validate(value: Link) error{InvalidLink}!void {
    if (value.loss_per_million > 1000000 or value.duplicate_per_million > 1000000 or value.reorder_per_million > 1000000 or value.buffer == 0 or value.bandwidth == 0) return error.InvalidLink;
    if (value.congestion.per_million > 1000000) return error.InvalidLink;
    // RFC 791 §3.2: every link carries 68 bytes whole.
    if (value.mtu) |most| if (most < 68) return error.InvalidLink;
    // Nothing waits on a link that sends everything at once.
    if (value.bandwidth == null and (value.queue != null or value.congestion.above != null)) return error.InvalidLink;
    switch (value.latency) {
        .fixed => |d| if (d.nanoseconds < 0) return error.InvalidLink,
        .uniform => |d| if (d.min.nanoseconds < 0 or d.max.nanoseconds < d.min.nanoseconds) return error.InvalidLink,
        .exponential => |d| if (d.mean.nanoseconds < 0) return error.InvalidLink,
    }
}
pub fn configure(m: *Model, a: NodeId, b: NodeId, value: Link) Error!void {
    try validate(value);
    m.links.getPtr(key(a, b)).?.value = value;
    m.links.getPtr(key(b, a)).?.value = value;
}
pub fn status(m: *Model, a: NodeId, b: NodeId, held: ?bool, partitioned: ?bool) void {
    for ([_]LinkKey{ key(a, b), key(b, a) }) |k| {
        const s = m.links.getPtr(k).?;
        if (held) |v| s.held = v;
        if (partitioned) |v| s.partitioned = v;
    }
    m.relinked();
}
/// Cuts what `from` sends to `to`, and not what `to` sends back.
pub fn cutOneWay(m: *Model, from: NodeId, to: NodeId) void {
    m.links.getPtr(key(from, to)).?.partitioned = true;
    m.relinked();
}
/// A link's holds or partitions changed, or a node's addresses: what is under
/// way goes by them.
fn relinked(m: *Model) void {
    for (m.queue.items) |p| m.adjust(p);
    m.requeue();
    m.change +%= 1;
}
/// Makes the queue one again after its packets changed in place: sorted, it
/// is a heap. `order` is total: equal times go by sequence.
fn requeue(m: *Model) void {
    std.mem.sortUnstable(*Packet, m.queue.items, {}, struct {
        fn less(_: void, left: *Packet, right: *Packet) bool {
            return order({}, left, right) == .lt;
        }
    }.less);
}
/// Takes every packet `goes` names for `handle` out of the queue. All are
/// looked at before any moves: taking one out of a heap moves another into
/// a place already passed.
fn unqueue(m: *Model, handle: Handle, comptime goes: fn (*const Packet, Handle) bool) void {
    var kept: usize = 0;
    for (m.queue.items) |p| {
        if (goes(p, handle)) {
            if (p.kind == .stream) if (m.sockets.get(p.to)) |receiver| {
                receiver.reserved -|= p.len;
            };
            m.recycle(p);
        } else {
            m.queue.items[kept] = p;
            kept += 1;
        }
    }
    if (kept == m.queue.items.len) return;
    m.queue.items.len = kept;
    m.requeue();
}
fn adjust(m: *Model, p: *Packet) void {
    const to = m.sockets.get(p.to);
    if (to) |s| if (s.local) return;
    const state = m.links.getPtr(key(p.a, p.b)).?;
    const cut = m.isCut(p.a, p.b, p.kind) or (to != null and to.?.stranded);
    const blocked = state.held and !cut;
    // What was held is under way from when it is let go.
    if (p.blocked and !blocked) p.born = @max(p.born, m.now);
    p.blocked = blocked;
    p.at = if (blocked) std.math.maxInt(i64) else @max(m.now, if (cut) p.born +| expiry else p.delivery);
}
/// Whether what goes from `a` to `b` is lost to a partition. A handshake goes
/// both ways, asking and answering, so a cut in either loses it.
fn isCut(m: *const Model, a: NodeId, b: NodeId, kind: @FieldType(Packet, "kind")) bool {
    if (m.links.getPtr(key(a, b)).?.partitioned) return true;
    return kind == .handshake and m.links.getPtr(key(b, a)).?.partitioned;
}

fn draw(m: *Model, max: u64) u64 {
    return m.draw_fn.?(m.drawn_by.?, max);
}
fn chance(m: *Model, ppm: u32) bool {
    return ppm != 0 and (ppm == 1000000 or m.draw(999999) < ppm);
}
/// A latency or a mean as the model keeps it, in nanoseconds: one past
/// ±292 years saturates. The model is its own module (the network bench
/// measures it alone), so it converts with aegis itself.
fn duration(d: Io.Duration) i64 {
    return aegis.units.Duration(.nanosecond, i64).fromIoDurationClamped(d, .exact).raw();
}
fn latency(m: *Model, d: Dist) i64 {
    return switch (d) {
        .fixed => |v| duration(v),
        .uniform => |v| duration(v.min) +| @as(i64, @intCast(m.draw(@intCast(duration(v.max) - duration(v.min))))),
        .exponential => |v| blk: {
            // Fixed-point inverse CDF: ln(x) via atanh on [1, 2), Q32.
            const x = m.draw(std.math.maxInt(u32) - 1) + 1;
            const shift: u6 = @intCast(@clz(@as(u32, @intCast(x))));
            const normalized = x << shift;
            const y: u128 = ((normalized - (1 << 31)) << 32) / (normalized + (1 << 31));
            const square = (y * y) >> 32;
            var term = y;
            var sum: u128 = 0;
            for (0..16) |i| {
                sum += term / (2 * i + 1);
                term = (term * square) >> 32;
            }
            const log: u128 = (@as(u128, shift) + 1) * 2977044472 - 2 * sum;
            break :blk std.math.lossyCast(i64, (@as(u128, @intCast(@max(0, duration(v.mean)))) * log) >> 32);
        },
    };
}
fn packet(m: *Model) Error!*Packet {
    return m.free_packets.pop() orelse m.freshPacket();
}
/// How many packets there is room for beside those in use.
fn unused(m: *const Model) usize {
    return m.free_packets.items.len + (m.options.max_packets - m.packets.items.len);
}
/// Has `count` packets free, or takes none.
fn reservePackets(m: *Model, count: usize) Error!void {
    if (m.unused() < count) return error.SystemResources;
    while (m.free_packets.items.len < count) m.recycle(try m.freshPacket());
}
fn freshPacket(m: *Model) Error!*Packet {
    if (m.packets.items.len >= m.options.max_packets) return error.SystemResources;
    try m.queue.ensureTotalCapacity(m.gpa, m.options.max_packets + m.signals.items.len);
    try m.packets.ensureUnusedCapacity(m.gpa, 1);
    try m.free_packets.ensureTotalCapacity(m.gpa, m.options.max_packets);
    const data = try m.gpa.alloc(u8, most_carried);
    errdefer m.gpa.free(data);
    const p = try m.gpa.create(Packet);
    p.data = data;
    m.packets.appendAssumeCapacity(p);
    return p;
}
fn recycle(m: *Model, p: *Packet) void {
    (if (p.data.len == 0) &m.free_signals else &m.free_packets).appendAssumeCapacity(p);
}
/// Two free signals for every socket there is and one more.
fn reserveSignals(m: *Model) error{OutOfMemory}!void {
    const wanted = 2 * (@as(usize, m.sockets.count()) + 1);
    while (m.free_signals.items.len < wanted) {
        const all = m.signals.items.len + 1;
        try m.signals.ensureTotalCapacity(m.gpa, all);
        try m.free_signals.ensureTotalCapacity(m.gpa, all);
        try m.queue.ensureTotalCapacity(m.gpa, m.options.max_packets + all);
        const p = try m.gpa.create(Packet);
        p.data = &.{};
        m.signals.appendAssumeCapacity(p);
        m.free_signals.appendAssumeCapacity(p);
    }
}
/// The end of a stream, or a reset, on its way from the end `from` to `to`:
/// over the link as bytes go, `trips` times its latency, behind the bytes
/// where it ends them. Between local ends it is there at once.
fn signal(m: *Model, from: *Socket, to: *Socket, kind: enum { end, reset }, trips: u2) void {
    const sent = if (kind == .end) &from.end_sent else &from.reset_sent;
    if (sent.*) return;
    sent.* = true;
    if (to.local) {
        if (kind == .end) to.ended = true else to.reset = true;
        return;
    }
    const state = m.links.getPtr(key(from.node, to.node)).?;
    var at = m.now;
    for (0..trips) |_| at +|= m.latency(state.value.latency);
    const again = m.retransmit(state.value);
    at +|= again;
    if (kind == .end) {
        at = @max(at, to.last_delivery);
        to.last_delivery = at;
    }
    m.sequence += 1;
    const p = m.free_signals.pop().?; // `reserveSignals` left two for each socket
    p.* = .{ .from = from.handle, .to = to.handle, .source = from.address, .a = from.node, .b = to.node, .kind = if (kind == .end) .end else .reset, .at = at, .born = m.now, .delivery = at, .lost = again >= expiry, .seq = m.sequence, .data = p.data };
    if (state.held or state.partitioned or to.stranded) m.adjust(p);
    // `reserveSignals` left room for every signal.
    m.queue.push(m.gpa, p) catch @panic("shakedown: the network's queue has no room for a signal");
}
pub fn handleFromId(id: u32) Handle {
    return switch (@typeInfo(Handle)) {
        .pointer => @ptrFromInt(id),
        .int => @intCast(id),
        else => @compileError("unsupported Io socket handle representation"),
    };
}
pub fn handleId(handle: Handle) u64 {
    return switch (@typeInfo(Handle)) {
        .pointer => @intFromPtr(handle), // safe: recover a virtual identifier, not a memory address
        .int => @intCast(handle),
        else => @compileError("unsupported Io socket handle representation"),
    };
}
pub fn socket(m: *Model, node: NodeId, kind: @FieldType(Socket, "kind"), address_: Address, capacity: usize) Error!*Socket {
    const limit = switch (@typeInfo(Handle)) {
        .pointer => std.math.maxInt(u32),
        .int => @min(std.math.maxInt(u32), std.math.maxInt(Handle)),
        else => @compileError("unsupported Io socket handle representation"),
    };
    if (m.next_handle >= limit) return error.SystemResources;
    try m.sockets.ensureUnusedCapacity(m.gpa, 1);
    try m.taken.ensureUnusedCapacity(m.gpa, m.sockets.count() + 1);
    try m.idle.ensureTotalCapacity(m.gpa, m.owned.items.len + 1);
    try m.reserveSignals();
    const s = if (m.idle.pop()) |old| old else blk: {
        try m.owned.ensureUnusedCapacity(m.gpa, 1);
        const fresh = try m.gpa.create(Socket);
        fresh.* = .{ .handle = undefined, .node = node, .kind = kind, .address = address_ };
        m.owned.appendAssumeCapacity(fresh);
        break :blk fresh;
    };
    errdefer m.idle.appendAssumeCapacity(s);
    if (s.bytes.len < capacity) {
        const bytes = try m.gpa.alloc(u8, capacity);
        m.gpa.free(s.bytes);
        s.bytes = bytes;
    }
    try s.datagrams.ensureTotalCapacity(m.gpa, m.options.max_packets);
    m.gpa.free(s.path);
    s.* = .{ .handle = handleFromId(m.next_handle), .node = node, .kind = kind, .address = address_, .bytes = s.bytes, .datagrams = s.datagrams };
    s.datagrams.clearRetainingCapacity();
    m.next_handle += 1;
    m.sockets.putAssumeCapacity(s.handle, s);
    return s;
}
pub fn get(m: *Model, handle: Handle, node: NodeId) Error!*Socket {
    const s = m.sockets.get(handle) orelse return error.SocketUnconnected;
    if (s.closed) return error.SocketUnconnected;
    if (s.node != node) return error.SocketUnconnected;
    if (s.timed_out) return error.ConnectionTimedOut;
    if (s.refused) return error.ConnectionRefused;
    if (s.reset) return error.ConnectionResetByPeer;
    return s;
}
/// `reuse` lets it share its port with those of its kind that share theirs.
pub fn bind(m: *Model, node: NodeId, requested: Address, kind: @FieldType(Socket, "kind"), reuse: bool) Error!*Socket {
    var addr = requested;
    if (!wildcard(addr) and m.route(node, addr) != node) return error.AddressUnavailable;
    if (addr.getPort() == 0) {
        try m.freePort(node, &addr, kind);
    } else if (m.portTaken(node, addr, kind, reuse)) return error.AddressInUse;
    const s = try m.socket(node, kind, addr, if (kind == .stream) m.options.default_link.buffer else 0);
    s.reuse = reuse;
    return s;
}
/// The socket of `kind` that answers at `addr`: one bound to that address
/// before one bound to every address, then the oldest. `outer` asks for
/// another node.
fn bound(m: *Model, node: NodeId, addr: Address, kind: @FieldType(Socket, "kind"), outer: bool) ?*Socket {
    var found: ?*Socket = null;
    var it = m.sockets.valueIterator();
    while (it.next()) |item| {
        const s = item.*;
        if (s.kind != kind or !s.answers(node, addr, outer)) continue;
        const best = found orelse {
            found = s;
            continue;
        };
        const any = wildcard(s.address);
        if (any == wildcard(best.address)) {
            if (handleId(s.handle) < handleId(best.handle)) found = s;
        } else if (!any) found = s;
    }
    return found;
}
pub fn pair(m: *Model, a: NodeId, b: NodeId, local: bool) Error![2]*Socket {
    const capacity = m.links.getPtr(key(a, b)).?.value.buffer;
    const left = try m.socket(a, .stream, m.address(a), capacity);
    errdefer m.abort(left.handle);
    const right = try m.socket(b, .stream, m.address(b), capacity);
    left.peer = right.handle;
    right.peer = left.handle;
    left.local = local;
    right.local = local;
    return .{ left, right };
}
pub fn connect(m: *Model, node: NodeId, addr: Address) Error!*Socket {
    const destination = m.route(node, addr) orelse return error.ConnectionRefused;
    var source = m.sourceTo(node, addr) orelse return error.NetworkUnreachable;
    try m.freePort(node, &source, .stream);
    return m.connectFrom(node, destination, .{ .address = addr }, source);
}
/// A stream connect from `local`, bound first as a kernel binds a socket
/// before its connect. The bind is refused `AddressUnavailable` for an IP
/// the node does not hold, and `AddressInUse` for a port a stream or
/// listener of the node holds, unless both share it (`reuse`); port 0
/// takes a free ephemeral one. A wildcard IP becomes the one the connect
/// goes from, as `connect`'s. A second connection with the same source and
/// destination is refused `AddressUnavailable`, as a kernel refuses one.
pub fn connectBound(m: *Model, node: NodeId, addr: Address, local: Address, reuse: bool) Error!*Socket {
    if (!wildcard(local) and m.route(node, local) != node) return error.AddressUnavailable;
    if (local.getPort() != 0 and m.portTaken(node, local, .stream, reuse)) return error.AddressInUse;
    const destination = m.route(node, addr) orelse return error.ConnectionRefused;
    var source = local;
    if (wildcard(local)) {
        source = m.sourceTo(node, addr) orelse return error.NetworkUnreachable;
        source.setPort(local.getPort());
    }
    if (source.getPort() == 0) try m.freePort(node, &source, .stream);
    var it = m.sockets.valueIterator();
    while (it.next()) |item| {
        const s = item.*;
        if (s.dead()) continue;
        if (s.node != node or s.kind != .stream or !sameIp(s.address, source) or s.address.getPort() != source.getPort()) continue;
        const to = s.dialed orelse continue;
        if (to.node == destination and sameIp(to.address, addr) and to.address.getPort() == addr.getPort()) return error.AddressUnavailable;
    }
    const s = try m.connectFrom(node, destination, .{ .address = addr }, source);
    s.reuse = reuse;
    s.named = local.getPort() != 0;
    return s;
}
/// Whether a socket of `node` holds the port of `addr` against one of `kind`,
/// past what sharing it allows: both must share it. Datagrams have ports of
/// their own; listeners and streams, whichever end they are, have theirs in
/// common. The far end of a connect still on its way holds nothing yet, and
/// an end whose connection was reset or timed out nothing more, unless the
/// program named its port: Linux's `tcp_set_state` gives the port back at
/// `TCP_CLOSE` where `SOCK_BINDPORT_LOCK` is not set, and an accepted socket
/// does not inherit it from its listener.
fn portTaken(m: *Model, node: NodeId, addr: Address, kind: @FieldType(Socket, "kind"), reuse: bool) bool {
    var it = m.sockets.valueIterator();
    while (it.next()) |item| {
        const s = item.*;
        if ((s.kind == .datagram) != (kind == .datagram) or !s.at(node, addr)) continue;
        if (!s.connected and !s.client) continue;
        if (s.dead() and !s.named) continue;
        if (!(reuse and s.reuse)) return true;
    }
    return false;
}
/// Whether other nodes see a socket of `node` at `port`, its own being another.
fn seenAt(m: *Model, node: NodeId, port: u16) bool {
    var it = m.sockets.valueIterator();
    while (it.next()) |s| if (s.*.node == node and s.*.outside == port) return true;
    return false;
}
/// Gives `addr` the next ephemeral port nothing of `node` holds against one
/// of `kind`, inside its router or out.
fn freePort(m: *Model, node: NodeId, addr: *Address, kind: @FieldType(Socket, "kind")) error{SystemResources}!void {
    for (0..16384) |_| {
        addr.setPort(m.next_port);
        m.next_port = if (m.next_port == 65535) 49152 else m.next_port + 1;
        if (!m.portTaken(node, addr.*, kind, false) and !m.seenAt(node, addr.getPort())) return;
    }
    return error.SystemResources;
}
/// A connection to a Unix listener of the same node.
pub fn connectListener(m: *Model, node: NodeId, listener: *Socket) Error!*Socket {
    if (m.waiting(listener) >= listener.backlog) return error.ConnectionRefused;
    return m.connectFrom(node, listener.node, .{ .listener = listener }, null);
}
/// How many connections wait for `listener` to accept them.
fn waiting(m: *Model, listener: *Socket) usize {
    var count: usize = 0;
    var it = m.sockets.valueIterator();
    while (it.next()) |s| if (s.*.listener == listener.handle and !s.*.accepted and !s.*.reset and !s.*.timed_out) {
        count += 1;
    };
    return count;
}
/// The two ends of a connection and its handshake on the way. At an address
/// it finds its listener, or none, when it gets there.
fn connectFrom(m: *Model, node: NodeId, destination: NodeId, to: union(enum) { address: Address, listener: *Socket }, source: ?Address) Error!*Socket {
    const local = to == .listener;
    const endpoints = try m.pair(node, destination, local);
    errdefer {
        m.release(endpoints[0].handle, false);
        m.release(endpoints[1].handle, false);
    }
    if (source) |a| endpoints[0].address = a;
    endpoints[0].client = true;
    endpoints[0].connected = false;
    endpoints[1].connected = false;
    endpoints[1].remote = endpoints[0].address;
    switch (to) {
        .address => |a| {
            endpoints[0].dialed = .{ .node = destination, .address = a };
            endpoints[1].address = a;
        },
        .listener => |listener| {
            endpoints[1].address = listener.address;
            endpoints[1].listener = listener.handle;
        },
    }
    const p = try m.packet();
    errdefer m.recycle(p);
    m.sequence += 1;
    const state = m.links.getPtr(key(node, destination)).?;
    var delay: i64 = 0;
    var again: i64 = 0;
    if (!local) {
        delay = m.latency(state.value.latency) +| m.latency(state.value.latency);
        again = m.retransmit(state.value);
        delay +|= again;
    }
    p.* = .{ .from = endpoints[0].handle, .to = endpoints[1].handle, .source = endpoints[0].address, .a = node, .b = destination, .kind = .handshake, .at = m.now +| delay, .born = m.now, .delivery = m.now +| delay, .lost = again >= expiry, .seq = m.sequence, .data = p.data };
    if (!local and (state.held or m.isCut(node, destination, .handshake))) m.adjust(p);
    try m.queue.push(m.gpa, p); // packet reserved the capacity
    m.change +%= 1;
    return endpoints[0];
}
pub fn accept(m: *Model, listener: *Socket) ?*Socket {
    var first: ?*Socket = null;
    var it = m.sockets.valueIterator();
    while (it.next()) |item| {
        const s = item.*;
        if (s.listener == listener.handle and s.connected and !s.accepted and !s.reset and !s.timed_out and (first == null or handleId(s.handle) < handleId(first.?.handle))) first = s;
    }
    if (first) |s| s.accepted = true;
    return first;
}
fn retransmit(m: *Model, l: Link) i64 {
    var delay: i64 = 0;
    var retry: u6 = 0;
    while (m.chance(l.loss_per_million)) : (retry += 1) {
        delay +|= @as(i64, 200000000) << retry;
        if (delay >= expiry) return expiry;
    }
    return delay;
}
/// What one call sends: `header`, then `data`, its last slice `splat` times.
const Gathered = struct {
    header: []const u8,
    data: []const []const u8 = &.{},
    splat: usize = 1,

    /// As much of it as `out` holds; how much that is.
    fn fill(g: Gathered, out: []u8) usize {
        var n = copy(out, g.header);
        for (g.data, 1..) |bytes, i| {
            const times = if (bytes.len == 0) 0 else if (i == g.data.len) g.splat else 1;
            for (0..times) |_| {
                if (n == out.len) return n;
                n += copy(out[n..], bytes);
            }
        }
        return n;
    }
    fn copy(out: []u8, bytes: []const u8) usize {
        const n = @min(out.len, bytes.len);
        @memcpy(out[0..n], bytes[0..n]);
        return n;
    }
    fn total(g: Gathered) usize {
        var n = g.header.len;
        for (g.data, 1..) |bytes, i| n +|= if (i == g.data.len) bytes.len *| g.splat else bytes.len;
        return n;
    }
};
/// What one packet of bytes carries: the first `len` of `gathered`.
const Load = struct {
    source: Address,
    destination: ?Address = null,
    class: u8 = 0,
    gathered: Gathered,
    len: usize,
};
/// The traffic class a datagram of `len` bytes and `class` goes over a link
/// with; null when the link drops it, for want of room or as congested.
fn admitted(m: *Model, state: *const State, class: u8, len: usize) ?u8 {
    const l = state.value;
    if (l.queue) |room| if (state.available > m.now and state.exceeds(room, 1, len)) return null;
    const marked = m.chance(l.congestion.per_million) or if (l.congestion.above) |most| state.exceeds(most, 0, 0) else false;
    if (!marked) return remarked(class, l.marks);
    if ((class & ecn.mask) == ecn.none) return null;
    return remarked(class | ecn.ce, l.marks);
}
fn enqueue(m: *Model, sender: *Socket, receiver: *Socket, load: Load, kind: @FieldType(Packet, "kind")) Error!void {
    const len = load.len;
    const p = try m.packet();
    errdefer m.recycle(p);
    const state = m.links.getPtr(key(sender.node, receiver.node)).?;
    if (state.value.bandwidth != null) try state.waiting.ensureUnusedCapacity(m.gpa, 1);
    state.begun(m.now);
    const class = if (kind == .datagram) m.admitted(state, load.class, len) orelse return m.recycle(p) else load.class;
    m.sequence += 1;
    var at = m.now;
    var born = m.now;
    var again: i64 = 0;
    if (!sender.local) {
        if (state.value.bandwidth) |rate| {
            const service = std.math.lossyCast(i64, (@as(u128, len) * 1000000000 + rate - 1) / rate);
            const start = @max(state.available, m.now);
            if (start > m.now) {
                state.waiting.appendAssumeCapacity(.{ .start = start, .len = @intCast(len) });
                state.waiting_bytes += len;
            }
            state.available = start +| service;
            at = state.available;
            born = at;
        }
        at +|= m.latency(state.value.latency);
        if (kind == .stream) {
            again = m.retransmit(state.value);
            at +|= again;
        } else if (m.chance(state.value.reorder_per_million)) at +|= m.latency(state.value.latency);
    }
    if (kind == .stream) {
        at = @max(at, receiver.last_delivery);
        receiver.last_delivery = at;
        receiver.reserved += len;
    }
    p.* = .{ .from = sender.handle, .to = receiver.handle, .source = load.source, .destination = load.destination, .class = class, .a = sender.node, .b = receiver.node, .kind = kind, .at = at, .born = born, .delivery = at, .lost = again >= expiry, .seq = m.sequence, .len = len, .data = p.data };
    _ = load.gathered.fill(p.data[0..len]);
    if (!sender.local and (state.held or state.partitioned or receiver.stranded)) m.adjust(p);
    try m.queue.push(m.gpa, p); // packet reserved the capacity
}
pub fn write(m: *Model, s: *Socket, bytes: []const u8) Error!?usize {
    return m.writeVector(s, bytes, &.{}, 1);
}
/// One packet of the stream, of `header` and then `data`, its last slice
/// `splat` times: as much as it carries and the peer has room for. Null when
/// there is no room yet, or no packet while some of the stream's are under way.
pub fn writeVector(m: *Model, s: *Socket, header: []const u8, data: []const []const u8, splat: usize) Error!?usize {
    if (s.kind != .stream or s.send_closed) return error.SocketUnconnected;
    const gathered: Gathered = .{ .header = header, .data = data, .splat = splat };
    const wanted = @min(gathered.total(), most_carried);
    const receiver = m.sockets.get(s.peer orelse return error.SocketUnconnected);
    if (receiver == null or receiver.?.closed) {
        if (s.local) {
            // Bytes sent to a closed socket draw a reset.
            s.reset = true;
            if (receiver) |r| m.release(r.handle, false);
            return error.ConnectionResetByPeer;
        }
        // They are sent, and draw a reset that takes its time to come back;
        // from one that is gone it is on its way.
        if (receiver) |r| m.signal(r, s, .reset, 2);
        const n = @min(wanted, m.options.default_link.buffer -| s.adrift);
        if (n == 0 and wanted != 0) return null;
        s.adrift += n;
        return n;
    }
    const to = receiver.?;
    if (to.reset) return error.ConnectionResetByPeer;
    // Only a Unix peer's sender learns that nobody reads.
    if (to.local and to.receive_closed) return error.SocketUnconnected;
    const capacity = @min(to.bytes.len, m.links.getPtr(key(s.node, to.node)).?.value.buffer);
    const available = capacity -| (to.len + to.reserved);
    if (available == 0 and wanted != 0) return null;
    const n = @min(wanted, available);
    if (n != 0) m.enqueue(s, to, .{ .source = s.address, .gathered = gathered, .len = n }, .stream) catch |err| switch (err) {
        error.SystemResources => if (to.reserved != 0) return null else return err,
        else => return err,
    };
    return n;
}
pub fn read(m: *Model, s: *Socket, out: []u8) Error!?usize {
    if (s.kind != .stream) return error.SocketUnconnected;
    if (s.len == 0) {
        if (out.len == 0 or s.receive_closed) return 0;
        if (s.ended and s.reserved == 0) return 0;
        // A peer that is gone sent a reset, which is on its way.
        const peer = s.peer orelse return error.SocketUnconnected;
        if (s.local and m.sockets.get(peer) == null) return error.ConnectionResetByPeer;
        return null;
    }
    const n = @min(s.len, out.len);
    const first = @min(n, s.bytes.len - s.head);
    @memcpy(out[0..first], s.bytes[s.head..][0..first]);
    @memcpy(out[first..n], s.bytes[0 .. n - first]);
    s.head = (s.head + n) % s.bytes.len;
    s.len -= n;
    if (n != 0) m.change +%= 1;
    return n;
}
/// One buffer sent as datagrams, all alike but the last, which may be shorter.
const Sent = struct {
    source: Address,
    destination: Address,
    class: u8,
    segment: usize,
    /// Whether none of them may be fragmented.
    whole: bool,

    /// Whether a link carries no datagram of `len` bytes of these: longer than
    /// its largest packet, less the header of IPv4 (20 bytes) or IPv6 (40) and
    /// UDP's (8).
    fn tooBig(s: Sent, l: Link, len: usize) bool {
        const most = l.mtu orelse return false;
        const headers: usize = if (s.destination == .ip4) 28 else 48;
        return s.whole and headers + len > most;
    }
};
/// Whether `a` is IPv4's limited broadcast (RFC 919 §7).
fn everyone(a: Address) bool {
    return a == .ip4 and std.mem.allEqual(u8, &a.ip4.bytes, 255);
}
/// Sends `bytes`, as one datagram or cut into those `attached` asks for. A
/// source the node does not have is `AddressUnavailable`, and a datagram the
/// link refuses as too big `MessageOversize`. Datagrams of one buffer have
/// packets for all of them or are not sent.
pub fn send(m: *Model, s: *Socket, addr: Address, bytes: []const u8, attached: Attached) Error!void {
    if (s.kind != .datagram or s.send_closed) return error.SocketUnconnected;
    if (bytes.len > 65535) return error.MessageOversize;
    const broadcast = everyone(addr);
    if (broadcast and !s.allow_broadcast) return error.AccessDenied;
    // UDP has no delivery guarantee: what no address of the node can send,
    // and what nobody receives, is lost.
    var source = attached.source orelse s.address;
    if (wildcard(source)) source = m.sourceTo(s.node, addr) orelse return;
    if (m.route(s.node, source) != s.node) return error.AddressUnavailable;
    source.setPort(s.address.getPort());
    var sent: Sent = .{
        .source = source,
        .destination = addr,
        .class = attached.class orelse s.options.traffic_class,
        .segment = if (attached.segment == 0) bytes.len else attached.segment,
        .whole = s.options.dont_fragment or attached.segment != 0,
    };
    const longest = @min(sent.segment, bytes.len);
    if (broadcast) {
        for (m.owned.items) |receiver| if (m.hears(receiver, addr) and m.refuses(s.node, receiver.node, sent, longest)) return error.MessageOversize;
        // Allocation order is stable across OS handle widths; hash-table order is not.
        for (m.owned.items) |receiver| if (m.hears(receiver, addr)) try m.sendTo(s, receiver, sent, bytes);
        return;
    }
    const destination = m.route(s.node, addr) orelse return;
    if (m.refuses(s.node, destination, sent, longest)) return error.MessageOversize;
    const outer = destination != s.node;
    if (outer) if (s.outside) |port| sent.source.setPort(port);
    const receiver = m.bound(destination, addr, .datagram, outer) orelse return;
    try m.sendTo(s, receiver, sent, bytes);
}
/// Whether `s` is an open socket a broadcast to `addr` comes to.
fn hears(m: *const Model, s: *Socket, addr: Address) bool {
    return m.sockets.get(s.handle) == s and s.kind == .datagram and s.address == .ip4 and s.address.getPort() == addr.getPort();
}
/// Whether the link from `a` to `b` refuses a datagram of `len` bytes.
fn refuses(m: *const Model, a: NodeId, b: NodeId, sent: Sent, len: usize) bool {
    const l = m.links.getPtr(key(a, b)).?.value;
    return l.too_big == .refused and sent.tooBig(l, len);
}
fn sendTo(m: *Model, sender: *Socket, receiver: *Socket, sent: Sent, bytes: []const u8) Error!void {
    const l = m.links.getPtr(key(sender.node, receiver.node)).?.value;
    // An empty buffer is a datagram too.
    const count = if (bytes.len <= sent.segment) 1 else (bytes.len + sent.segment - 1) / sent.segment;
    if (count > 1) try m.reservePackets(count);
    for (0..count) |i| {
        const from = i * sent.segment;
        const part = bytes[from..@min(bytes.len, from + sent.segment)];
        if (sent.tooBig(l, part.len) or m.chance(l.loss_per_million)) continue;
        const load: Load = .{ .source = sent.source, .destination = sent.destination, .class = sent.class, .gathered = .{ .header = part }, .len = part.len };
        try m.enqueue(sender, receiver, load, .datagram);
        // With a packet for each datagram still to go and none beside, the
        // duplicate is not sent.
        if (m.chance(l.duplicate_per_million) and m.unused() > count - 1 - i) try m.enqueue(sender, receiver, load, .datagram);
    }
}
/// A datagram received, or several gathered into one buffer.
pub const Received = struct {
    address: Address,
    len: usize,
    truncated: bool,
    /// Where it was sent, and the address of the socket's node it came to:
    /// they differ for a broadcast.
    destination: Address,
    local: Address,
    class: u8,
    /// The bytes of each datagram of several, the last one's aside; 0 for one.
    segment: u16,
    /// When it came, on the network's clock; the first of several.
    at: i64,
};
pub fn receive(m: *Model, s: *Socket, out: []u8, peek: bool) ?Received {
    if (s.datagrams.items.len == 0) return null;
    const p = s.datagrams.items[0];
    const n = @min(out.len, p.len);
    @memcpy(out[0..n], p.data[0..n]);
    const destination = p.destination.?; // a datagram's
    const result: Received = .{
        .address = p.source,
        .len = n,
        .truncated = n != p.len,
        .destination = destination,
        .local = if (everyone(destination)) m.sourceTo(s.node, p.source) orelse destination else destination,
        .class = p.class,
        .segment = p.segment,
        .at = p.at,
    };
    if (!peek) {
        _ = s.datagrams.orderedRemove(0);
        m.recycle(p);
        m.change +%= 1;
    }
    return result;
}
/// Closes a socket as its owner does. A connected stream that read all it
/// was sent closes in order: what it sent still arrives, then its peer
/// reads the end of the stream; one that leaves bytes unread, or has bytes
/// on their way to it, resets its peer, as TCP does.
pub fn close(m: *Model, handle: Handle) void {
    const s = m.sockets.get(handle) orelse return;
    if (s.closed) return;
    const orderly = s.kind == .stream and s.connected and !s.reset and !s.timed_out and s.len == 0 and s.reserved == 0;
    const peer = if (s.peer) |p| m.sockets.get(p) else null;
    if (orderly and peer != null and !peer.?.reset) {
        if (peer.?.closed) {
            // Both ends closed: nothing is left to deliver to either.
            m.release(peer.?.handle, false);
            m.release(handle, false);
            return;
        }
        s.closed = true;
        m.finish(s);
        s.receive_closed = true;
        m.change +%= 1;
        return;
    }
    m.abort(handle);
}

/// Ends what a stream sends: its peer reads the end after the last byte.
pub fn finish(m: *Model, s: *Socket) void {
    s.send_closed = true;
    if (m.sockets.get(s.peer orelse return)) |peer| m.signal(s, peer, .end, 1);
}

/// Ends a stream's directions with its handle left open for its owner to
/// close, as Windows' AFD `PARTIAL_DISCONNECT` does: `send` and `receive`
/// end those directions, and `abortive` ends both at once, what was in
/// flight lost and the peer reset, as an abortive disconnect sends RST.
/// Every operation under way on it ends, and every one after fails.
pub fn disconnect(m: *Model, handle: Handle, how: struct { send: bool, receive: bool, abortive: bool }) void {
    const s = m.sockets.get(handle) orelse return;
    if (how.abortive) {
        m.unqueue(handle, struct {
            fn goes(p: *const Packet, of: Handle) bool {
                return (p.kind == .stream or p.kind == .end) and (p.to == of or p.from == of);
            }
        }.goes);
        if (s.peer) |peer| if (m.sockets.get(peer)) |other| {
            if (!other.closed) m.signal(s, other, .reset, 1);
        };
        // The reset is all it sends: a close later sends no end of the stream.
        s.end_sent = true;
        s.send_closed = true;
        s.receive_closed = true;
    } else {
        if (how.send) m.finish(s);
        if (how.receive) s.receive_closed = true;
    }
    m.change +%= 1;
}

/// Closes a socket at once: what it had in flight is lost, and its peer
/// is reset (a node killed, a reset), once word of it gets there.
pub fn abort(m: *Model, handle: Handle) void {
    m.release(handle, true);
}
/// Lets a socket go, and tells its peer unless `tell` is false.
fn release(m: *Model, handle: Handle, tell: bool) void {
    const s = (m.sockets.fetchRemove(handle) orelse return).value;
    m.unqueue(handle, struct {
        fn goes(p: *const Packet, of: Handle) bool {
            // Its reset goes on without it.
            return p.to == of or (p.from == of and p.kind != .datagram and p.kind != .reset);
        }
    }.goes);
    if (s.kind == .listener) {
        while (true) {
            var child: ?Handle = null;
            var children = m.sockets.valueIterator();
            while (children.next()) |item| if (item.*.listener == handle and !item.*.accepted and (child == null or handleId(item.*.handle) < handleId(child.?))) {
                child = item.*.handle;
            };
            m.release(child orelse break, true);
        }
    }
    if (tell) if (s.peer) |peer| if (m.sockets.get(peer)) |other| {
        if (other.closed or (!s.connected and s.client)) {
            // A peer that closed in order is let go with it, and so is one
            // the handshake never reached.
            m.release(peer, false);
        } else if (!s.connected) {
            other.reset = true;
        } else m.signal(s, other, .reset, 1);
    };
    for (s.datagrams.items) |p| m.recycle(p);
    s.datagrams.clearRetainingCapacity();
    m.idle.appendAssumeCapacity(s);
    m.change +%= 1;
}
pub fn reset(m: *Model, a: NodeId, b: NodeId) void {
    var it = m.sockets.valueIterator();
    while (it.next()) |s| if (s.*.kind == .stream) {
        if (m.sockets.get(s.*.peer orelse continue)) |p| if ((s.*.node == a and p.node == b) or (s.*.node == b and p.node == a)) {
            s.*.reset = true;
        };
    };
    while (true) {
        var found: ?Handle = null;
        var ended = m.sockets.valueIterator();
        while (ended.next()) |s| if (s.*.over() and (found == null or handleId(s.*.handle) < handleId(found.?))) {
            found = s.*.handle;
        };
        m.release(found orelse break, false);
    }
    m.change +%= 1;
}
/// Marks the socket as opened by simulated process `owner`.
pub fn setOwner(m: *Model, handle: Handle, owner: u32) void {
    if (m.sockets.get(handle)) |s| s.owner = owner;
}

/// Closes every socket simulated process `owner` opened: its peers see
/// the connection end.
pub fn closeOwned(m: *Model, owner: u32) void {
    if (owner == 0) return;
    while (true) {
        var found: ?Handle = null;
        var it = m.sockets.valueIterator();
        while (it.next()) |s| if (s.*.owner == owner and !s.*.closed and (found == null or handleId(s.*.handle) < handleId(found.?))) {
            found = s.*.handle;
        };
        m.close(found orelse break);
    }
}

/// Takes every socket of `node`. The tasks it had them from still have each to
/// close, as they unwind.
pub fn kill(m: *Model, node: NodeId) void {
    while (true) {
        var found: ?*Socket = null;
        var it = m.sockets.valueIterator();
        while (it.next()) |s| if (s.*.node == node and (found == null or handleId(s.*.handle) < handleId(found.?.handle))) {
            found = s.*;
        };
        const s = found orelse break;
        if (!s.closed) m.taken.putAssumeCapacity(s.handle, {});
        m.abort(s.handle);
    }
}
/// Whether `handle` was taken from whoever closes it now, who has not closed
/// it before.
pub fn closeTaken(m: *Model, handle: Handle) bool {
    return m.taken.remove(handle);
}
pub fn nextDeadline(m: *Model) ?i64 {
    const p = m.queue.peek() orelse return null;
    return if (p.blocked) null else p.at;
}
pub fn pump(m: *Model) void {
    while (m.queue.peek()) |p| {
        if (p.at > m.now) break;
        _ = m.queue.pop();
        const s = m.sockets.get(p.to) orelse {
            m.recycle(p);
            continue;
        };
        const cut = s.stranded or m.isCut(p.a, p.b, p.kind);
        const from = p.from;
        const kind = p.kind;
        const kept = m.arrive(s, p, !s.local and (cut or p.lost));
        if (!kept) m.recycle(p);
        // A connection that is over has no one to wait for: an end nobody
        // accepted leaves its queue, and one its owner closed is let go.
        if (s.over()) m.release(p.to, false);
        if (m.sockets.get(from)) |sender| {
            // One that is closed and sent its reset has no more to do.
            if (sender.over() or (kind == .reset and sender.closed)) m.release(from, false);
        }
        m.change +%= 1;
    }
}
/// What the packet `p` does to the socket it is for, `expired` or not;
/// whether the socket keeps it.
fn arrive(m: *Model, s: *Socket, p: *Packet, expired: bool) bool {
    const sender = m.sockets.get(p.from);
    if (expired) {
        s.reserved -|= p.len;
        if (p.kind == .datagram) return false;
        s.timed_out = true;
        if (sender) |other| other.timed_out = true;
        return false;
    }
    if (s.reset) {
        s.reserved -|= p.len;
        return false;
    }
    switch (p.kind) {
        .handshake => {
            const client = sender.?; // a socket let go takes its handshake with it
            if (s.listener == null) {
                const listener = m.bound(s.node, client.dialed.?.address, .listener, false);
                if (listener == null or m.waiting(listener.?) >= listener.?.backlog) {
                    client.refused = true;
                    m.release(s.handle, false);
                    return false;
                }
                s.listener = listener.?.handle;
                s.address = listener.?.address;
                s.reuse = listener.?.reuse;
            }
            s.connected = true;
            client.connected = true;
        },
        .stream => {
            s.reserved -= p.len;
            // Nobody reads them any more, which its sender does not learn.
            if (s.receive_closed) return false;
            const tail = (s.head + s.len) % s.bytes.len;
            const first = @min(p.len, s.bytes.len - tail);
            @memcpy(s.bytes[tail..][0..first], p.data[0..first]);
            @memcpy(s.bytes[0 .. p.len - first], p.data[first..p.len]);
            s.len += p.len;
        },
        .end => s.ended = true,
        .reset => s.reset = true,
        .datagram => {
            // The address or the port it was sent to is the socket's no more.
            const to = p.destination.?; // a datagram's
            if (!everyone(to) and (m.route(s.node, to) != s.node or !s.answers(s.node, to, p.a != p.b))) return false;
            if (s.options.receive_segments and coalesced(s, p)) return false;
            if (s.datagrams.items.len >= m.options.max_packets) return false;
            s.datagrams.appendAssumeCapacity(p);
            return true;
        },
    }
    return false;
}
/// Puts the datagram `p` behind the last one `s` has not received, as Linux
/// gathers a flow's (`udp_gro_receive`): one from the same address to the same
/// address, its class the same, every datagram there of one size and `p` no
/// longer. Whether it did.
fn coalesced(s: *Socket, p: *const Packet) bool {
    const last = s.datagrams.last() orelse return false;
    const segment = if (last.segment == 0) last.len else last.segment;
    if (p.len == 0 or p.len > segment or last.len % segment != 0) return false;
    if (last.len / segment >= most_gathered.datagrams or last.len + p.len > most_gathered.bytes) return false;
    if (!last.source.eql(&p.source) or !last.destination.?.eql(&p.destination.?) or last.class != p.class) return false;
    @memcpy(last.data[last.len..][0..p.len], p.data[0..p.len]);
    last.segment = @intCast(segment);
    last.len += p.len;
    return true;
}
