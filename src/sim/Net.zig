//! Topology controls for the simulation's owned network.
const std = @import("std");
const Core = @import("Core.zig");
const Node = @import("Node.zig");
const Model = @import("net/Model.zig");
const aegis = @import("aegis");
const Net = @This();
pub const Options = Model.Options;
pub const Dist = Model.Dist;
pub const Link = Model.Link;
pub const Size = Model.Size;
pub const Congestion = Model.Congestion;
pub const Marks = Model.Marks;
pub const TooBig = Model.TooBig;
core: *Core,
fn changed(n: *Net) void {
    _ = n.core.wakeFutex(@intFromPtr(&n.core.network.change), std.math.maxInt(u32)); // safe: the network epoch has a stable address until Core.deinit
}
fn id(n: *Net, node: *Node) Model.NodeId {
    aegis.assert.invariant(node.context.core == n.core, "node.context.core == n.core");
    return node.context.node;
}
pub fn link(n: *Net, a: *Node, b: *Node, value: Link) Model.Error!void {
    try n.core.network.configure(n.id(a), n.id(b), value);
}
pub fn partition(n: *Net, a: []const *Node, b: []const *Node) void {
    for (a) |left| for (b) |right| n.core.network.status(n.id(left), n.id(right), null, true);
    n.changed();
}
/// Cuts what each node of `from` sends to each of `to`, and leaves what they
/// send back: a link that fails in one direction. A connect between them times
/// out from either side, since its asking or its answer is lost; bytes already
/// streaming the open way arrive, their acknowledgements not being modeled.
/// `heal` ends it as it ends a partition.
pub fn partitionOneWay(n: *Net, from: []const *Node, to: []const *Node) void {
    for (from) |sender| for (to) |receiver| n.core.network.cutOneWay(n.id(sender), n.id(receiver));
    n.changed();
}
pub fn heal(n: *Net) void {
    const count = n.core.network.node_count;
    var a: u32 = 0;
    while (a < count) : (a += 1) {
        var b = a;
        while (b < count) : (b += 1) n.core.network.status(.fromRaw(a), .fromRaw(b), null, false);
    }
    n.changed();
}
pub fn hold(n: *Net, a: *Node, b: *Node) void {
    n.core.network.status(n.id(a), n.id(b), true, null);
    n.changed();
}
pub fn release(n: *Net, a: *Node, b: *Node) void {
    n.core.network.status(n.id(a), n.id(b), false, null);
    n.changed();
}
pub fn resetConnections(n: *Net, a: *Node, b: *Node) void {
    n.core.network.reset(n.id(a), n.id(b));
    n.changed();
}
/// Moves `node` to other addresses, in place of those it has: a laptop that
/// changes networks, or, given none, one that leaves the network until it is
/// moved again. Its sockets stay open. One bound to every address goes on from
/// the new one; one bound to an old address sends nothing until the node has
/// that address again. What is on its way to an old address is lost, and a
/// connection from or to one is cut for good, which neither end is told: what
/// it sends expires as in a partition. Names given with `dns` follow the node.
/// No other node may have one of the addresses.
pub fn move(n: *Net, node: *Node, addresses: []const std.Io.net.IpAddress) error{OutOfMemory}!void {
    try n.core.network.move(n.id(node), addresses);
    n.changed();
}
/// Has the router `node` is behind lose the ports it kept and give each of the
/// node's datagram sockets a new one, as a home router does that restarts or
/// forgets a quiet flow. Other nodes see what a socket sends come from its new
/// port and reach it there alone; the socket itself is told nothing. What is
/// on its way to the old port is lost, and the node's connections with other
/// nodes are cut for good, as by `move`. A socket opened later is seen at its
/// own port until the next change, and so is each once the node is moved.
pub fn changePorts(n: *Net, node: *Node) error{SystemResources}!void {
    try n.core.network.changePorts(n.id(node));
    n.changed();
}
pub fn dns(n: *Net, name: []const u8, node: *Node) error{OutOfMemory}!void {
    const bytes = try n.core.gpa.dupe(u8, std.mem.trimEnd(u8, name, "."));
    errdefer n.core.gpa.free(bytes);
    for (bytes) |*byte| byte.* = std.ascii.toLower(byte.*);
    const result = try n.core.network.names.getOrPut(n.core.gpa, bytes);
    if (result.found_existing) n.core.gpa.free(bytes);
    result.value_ptr.* = n.id(node);
}
