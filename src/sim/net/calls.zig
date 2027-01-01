//! Network Io slots: model readiness and scheduler waits share one cancel path.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Core = @import("../Core.zig");
const Model = @import("Model.zig");
const control = @import("control.zig");
const NodeId = Model.NodeId;
const Disk = @import("../fs/Model.zig");
const IoCall = @import("../../io_call.zig").IoCall;
const io_call = @import("../../io_call.zig");
pub fn supports(comptime name: []const u8) bool {
    return @hasDecl(slots, name);
}
fn Return(comptime name: []const u8) type {
    return @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn".return_type.?;
}
fn mapped(comptime E: type, err: anyerror) E {
    inline for (@typeInfo(E).error_set.error_names.?) |name| if (err == @field(anyerror, name)) return @field(E, name);
    if (err == error.OutOfMemory) {
        inline for (@typeInfo(E).error_set.error_names.?) |name| if (comptime std.mem.eql(u8, name, "SystemResources")) return error.SystemResources;
    }
    if (err == error.ConnectionTimedOut) {
        inline for (@typeInfo(E).error_set.error_names.?) |name| if (comptime std.mem.eql(u8, name, "Timeout")) return error.Timeout;
    }
    return error.Unexpected;
}
/// Marks the sockets a call opened as the calling process's.
fn own(m: *Model, value: anytype, owner: u32) void {
    if (owner == 0) return;
    const T = @TypeOf(value);
    if (T == Io.net.Socket) {
        m.setOwner(value.handle, owner);
    } else if (T == [2]Io.net.Socket) {
        for (value) |s| m.setOwner(s.handle, owner);
    } else if (T == Io.net.Socket.Handle) {
        m.setOwner(value, owner);
    } else if (T == Io.net.Stream) {
        m.setOwner(value.socket.handle, owner);
    }
}

fn begin(c: *Core) *Model {
    c.notifyNetwork();
    return &c.network;
}
pub fn wait(c: *Core, task: ?*Core.Task, deadline: Core.Deadline) error{ Canceled, Timeout }!void {
    const t = task orelse @panic("shakedown: network wait outside Sim.run");
    if (Core.cancelPoint(t)) return error.Canceled;
    switch (deadline) {
        .due => return error.Timeout,
        .never => {},
        .at => |d| {
            if (c.clocks[@backingInt(d.clock)] >= d.ns) return error.Timeout;
            c.arm(t, d.clock, d.ns);
        },
    }
    c.link(t, @intFromPtr(&c.network.change)); // safe: the network epoch has a stable address until Core.deinit
    switch (c.block(t, .{ .futex = @intFromPtr(&c.network.change) }, true)) { // safe: the network epoch has a stable address until Core.deinit
        .canceled => return error.Canceled,
        .timeout => return error.Timeout,
        else => {},
    }
}
fn socketResult(s: *Model.Socket, address: Io.net.IpAddress) Io.net.Socket {
    return .{ .handle = s.handle, .address = address };
}
/// Waits for the handshake of the connection `s` starts, until `timeout`;
/// one that fails or is given up takes its own end down, and the other with
/// it where the handshake had not come: once it has, that end is the
/// listener's to accept, or accepted, and sees a reset. The socket comes back
/// with its own endpoint, as a kernel's connect reads it back (`getsockname`,
/// as `Io.Threaded` does).
fn established(c: *Core, node: NodeId, s: *Model.Socket, timeout: Io.Timeout) !Io.net.Socket {
    const m = &c.network;
    const handle = s.handle;
    // A process that ends meanwhile gives it back as it does the others.
    s.owner = c.ownerOf();
    errdefer m.abort(handle);
    const deadline = c.deadline(timeout);
    while (true) {
        c.notifyNetwork();
        const live = try m.get(handle, node);
        if (live.connected) return socketResult(live, live.address);
        try wait(c, c.current, deadline);
    }
}
/// A stream connect from a bound local endpoint (`Sim.Sockets.connect`),
/// recorded as the connect it is.
pub fn connectBound(ctx: *Core.Context, addr: *const Io.net.IpAddress, o: Io.net.IpAddress.ConnectOptions, local: *const Io.net.IpAddress, reuse: bool, ret: usize) Return("netConnectIp") {
    return invokeSlot("netConnectIp", bound.netConnectIpFrom, ctx, .{ addr, o, local, reuse }, ret);
}
const bound = struct {
    fn netConnectIpFrom(c: *Core, node: NodeId, addr: *const Io.net.IpAddress, o: Io.net.IpAddress.ConnectOptions, local: *const Io.net.IpAddress, reuse: bool) !Io.net.Socket {
        if (o.mode != .stream) return error.SocketModeUnsupported;
        if (o.protocol) |protocol| if (protocol != .tcp) return error.ProtocolUnsupportedBySystem;
        if (std.meta.activeTag(local.*) != std.meta.activeTag(addr.*)) return error.AddressFamilyUnsupported;
        const m = begin(c);
        // A connect reports a port it could not bind as an address it could not use, as a kernel's does.
        const s = m.connectBound(node, addr.*, local.*, reuse) catch |err| return if (err == error.AddressInUse) error.AddressUnavailable else err;
        return established(c, node, s, o.timeout);
    }
};
/// The disk that holds the path of a Unix socket; null on a node without
/// one, and for a name in no file system (Linux's abstract ones).
fn diskOf(c: *Core, node: NodeId, addr: *const Io.net.UnixAddress) ?*Disk {
    if (addr.path.len == 0 or addr.path[0] == 0) return null;
    const disk = c.disk(node) orelse return null;
    c.touch(Core.Object.disk(node), true);
    disk.model.at = c.nowHere(.real);
    return disk.model;
}
/// The directory a relative path of the calling context starts from.
fn workingDirectory(c: *const Core, disk: *Disk) Disk.Error!u32 {
    const ctx = c.currentContext() orelse return 0;
    return disk.directory(Core.cwdOf(ctx) orelse return 0);
}
fn listenerAt(m: *Model, node: NodeId, path: []const u8) ?*Model.Socket {
    var it = m.sockets.valueIterator();
    while (it.next()) |s| if (s.*.node == node and s.*.kind == .listener and std.mem.eql(u8, s.*.path, path)) return s.*;
    return null;
}
/// A listener at `path`, which it keeps.
fn listenUnix(m: *Model, node: NodeId, path: []u8, o: Io.net.UnixAddress.ListenOptions) !*Model.Socket {
    const s = try m.socket(node, .listener, .{ .ip4 = .loopback(0) }, 0);
    s.path = path;
    s.backlog = o.kernel_backlog;
    return s;
}
const slots = struct {
    pub fn netInterfaceNameResolve(_: *Core, _: NodeId, _: *const Io.net.Interface.Name) !Io.net.Interface {
        return error.InterfaceNotFound;
    }
    pub fn netInterfaceName(_: *Core, _: NodeId, _: Io.net.Interface) !Io.net.Interface.Name {
        return error.InterfaceNotFound;
    }

    pub fn netListenIp(c: *Core, node: NodeId, addr: *const Io.net.IpAddress, o: Io.net.IpAddress.ListenOptions) !Io.net.Socket {
        if (o.mode != .stream) return error.SocketModeUnsupported;
        if (o.protocol != .tcp) return error.ProtocolUnsupportedBySystem;
        const s = try begin(c).bind(node, addr.*, .listener, o.reuse_address);
        s.backlog = o.kernel_backlog;
        return socketResult(s, s.address);
    }
    pub fn netBindIp(c: *Core, node: NodeId, addr: *const Io.net.IpAddress, o: Io.net.IpAddress.BindOptions) !Io.net.Socket {
        if (o.mode != .dgram) return error.SocketModeUnsupported;
        if (o.ip6_only == false) return error.OptionUnsupported;
        if (o.protocol) |protocol| if (protocol != .udp) return error.ProtocolUnsupportedBySystem;
        const s = try begin(c).bind(node, addr.*, .datagram, false);
        s.allow_broadcast = o.allow_broadcast;
        return socketResult(s, s.address);
    }
    pub fn netConnectIp(c: *Core, node: NodeId, addr: *const Io.net.IpAddress, o: Io.net.IpAddress.ConnectOptions) !Io.net.Socket {
        if (o.mode != .stream) return error.SocketModeUnsupported;
        if (o.protocol) |protocol| if (protocol != .tcp) return error.ProtocolUnsupportedBySystem;
        const m = begin(c);
        return established(c, node, try m.connect(node, addr.*), o.timeout);
    }
    pub fn netAccept(c: *Core, node: NodeId, handle: Io.net.Socket.Handle, _: Io.net.Server.AcceptOptions) !Io.net.Socket {
        const m = begin(c);
        while (true) {
            const s = try m.get(handle, node);
            if (s.kind != .listener) return error.SocketUnconnected;
            if (m.accept(s)) |accepted| return socketResult(accepted, accepted.remote.?);
            try wait(c, c.current, .never);
        }
    }
    pub fn netSocketCreatePair(c: *Core, node: NodeId, o: Io.net.Socket.CreatePairOptions) ![2]Io.net.Socket {
        if (o.mode != .stream) return error.SocketModeUnsupported;
        const pair = try begin(c).pair(node, node, true);
        if (o.family == .ip6) {
            pair[0].address = .{ .ip6 = .loopback(0) };
            pair[1].address = .{ .ip6 = .loopback(0) };
        }
        return .{ socketResult(pair[0], pair[0].address), socketResult(pair[1], pair[1].address) };
    }
    /// The path is a file of the node's disk, which outlives the listener:
    /// until it is deleted, nothing listens there again.
    pub fn netListenUnix(c: *Core, node: NodeId, addr: *const Io.net.UnixAddress, o: Io.net.UnixAddress.ListenOptions) !Io.net.Socket.Handle {
        const m = begin(c);
        const path = try c.gpa.dupe(u8, addr.path);
        errdefer c.gpa.free(path);
        const disk = diskOf(c, node, addr) orelse {
            if (listenerAt(m, node, addr.path) != null) return error.AddressInUse;
            return (try listenUnix(m, node, path, o)).handle;
        };
        const base = try workingDirectory(c, disk);
        // A socket the network has no room for leaves no name behind.
        const before = try disk.snapshot();
        defer before.deinit();
        errdefer disk.restoreStorage(before);
        const inode = disk.create(base, addr.path, .unix_domain_socket, .default_file, null) catch |err| return if (err == error.PathAlreadyExists) error.AddressInUse else err;
        const s = try listenUnix(m, node, path, o);
        disk.root.nodes.items[inode].socket = @intCast(Model.handleId(s.handle));
        return s.handle;
    }
    pub fn netConnectUnix(c: *Core, node: NodeId, addr: *const Io.net.UnixAddress) !Io.net.Socket.Handle {
        const m = begin(c);
        const listener = if (diskOf(c, node, addr)) |disk| blk: {
            const n = disk.root.nodes.items[try disk.resolve(try workingDirectory(c, disk), addr.path, true)];
            // A path whose listener is gone, or that is no socket.
            if (n.kind != .unix_domain_socket or n.socket == 0) return error.ConnectionRefused;
            break :blk m.sockets.get(Model.handleFromId(n.socket)) orelse return error.ConnectionRefused;
        } else listenerAt(m, node, addr.path) orelse return error.FileNotFound;
        return (try established(c, node, try m.connectListener(node, listener), .none)).handle;
    }
    pub fn netClose(c: *Core, node: NodeId, sockets: []const Io.net.Socket) void {
        const m = begin(c);
        for (sockets) |s| {
            // Sockets keep their numbers for the run: one that is gone, or
            // closed, was closed before, unless a kill took it.
            const live = m.sockets.get(s.handle) orelse {
                if (m.closeTaken(s.handle)) continue;
                c.doubleClose();
            };
            if (live.node != node) continue;
            if (live.closed) c.doubleClose();
            m.close(s.handle);
        }
        c.notifyNetwork();
    }
    pub fn netShutdown(c: *Core, node: NodeId, handle: Io.net.Socket.Handle, how: Io.net.ShutdownHow) !void {
        const m = begin(c);
        const s = try m.get(handle, node);
        if (s.kind != .stream) return error.SocketUnconnected;
        switch (how) {
            .send => m.finish(s),
            .recv => s.receive_closed = true,
            .both => {
                m.finish(s);
                s.receive_closed = true;
            },
        }
        m.change +%= 1;
        c.notifyNetwork();
    }
    pub fn netLookup(c: *Core, _: NodeId, host: Io.net.HostName, queue: *Io.Queue(Io.net.HostName.LookupResult), o: Io.net.HostName.LookupOptions) !void {
        const io: Io = .{ .userdata = if (c.nodeId() == Core.first_node) &c.context else c.contextOf(c.nodeId()), .vtable = c.vtable };
        defer queue.close(io);
        var normalized: [Io.net.HostName.max_len]u8 = undefined;
        const bytes = std.mem.trimEnd(u8, host.bytes, ".");
        for (bytes, 0..) |b, i| normalized[i] = std.ascii.toLower(b);
        const m = begin(c);
        const name = normalized[0..bytes.len];
        // RFC 6761 §6.3: localhost and its subdomains are the asking node's
        // loopback, answered without a lookup, IPv4's first.
        const loopback = std.mem.eql(u8, name, "localhost") or std.mem.endsWith(u8, name, ".localhost");
        // An address written out names itself, in its own family alone, as
        // std's lookup and getaddrinfo have it.
        const literal: ?Io.net.IpAddress = Io.net.IpAddress.parseIp6(host.bytes, o.port) catch Io.net.IpAddress.parseIp4(host.bytes, o.port) catch null;
        if (literal) |address| if (o.family) |f| if (std.meta.activeTag(address) != f) return error.UnknownHostName;
        const node = if (loopback or literal != null) null else m.names.get(name) orelse return error.UnknownHostName;
        var canonical = host;
        if (o.canonical_name_buffer) |buffer| {
            @memcpy(buffer[0..bytes.len], name);
            canonical = try Io.net.HostName.init(buffer[0..bytes.len]);
        }
        try queue.putOne(io, .{ .canonical_name = canonical });
        if (literal) |address| return queue.putOne(io, .{ .address = address });
        var count: usize = 0;
        if (loopback) {
            for ([_]Io.net.IpAddress{ .{ .ip4 = .loopback(o.port) }, .{ .ip6 = .loopback(o.port) } }) |address| {
                if (o.family) |f| if (std.meta.activeTag(address) != f) continue;
                try queue.putOne(io, .{ .address = address });
                count += 1;
            }
        } else {
            // The queue may keep this waiting while a node is added, which
            // moves the list.
            var i: usize = 0;
            while (i < m.addresses.items.len) : (i += 1) {
                const item = m.addresses.items[i];
                if (item.node != node.?) continue;
                if (o.family) |f| if (std.meta.activeTag(item.address) != f) continue;
                var address = item.address;
                address.setPort(o.port);
                try queue.putOne(io, .{ .address = address });
                count += 1;
            }
        }
        if (count == 0) return error.NoAddressReturned;
    }
    pub fn netWriteFile(c: *Core, node: NodeId, handle: Io.net.Socket.Handle, header: []const u8, file: *Io.File.Reader, limit: Io.Limit) !usize {
        const m = begin(c);
        if (header.len == 0 and limit == .nothing) return 0;
        // The file's bytes pass through its reader's buffer. Without one the
        // stream's writer copies them through its own, as on `Io.Threaded`.
        if (header.len == 0 and file.interface.buffer.len == 0) return error.Unimplemented;
        const bytes = if (header.len != 0) header else limit.sliceConst(try file.interface.peekGreedy(1));
        while (true) {
            const s = try m.get(handle, node);
            if (try m.write(s, bytes)) |n| {
                if (header.len == 0) file.interface.toss(n);
                return n;
            }
            try wait(c, c.current, .never);
        }
    }
};
fn invoke(comptime name: []const u8, user: ?*anyopaque, args: anytype, ret: usize) Return(name) {
    return invokeSlot(name, @field(slots, name), user, args, ret);
}
fn invokeSlot(comptime name: []const u8, comptime slot_fn: anytype, user: ?*anyopaque, args: anytype, ret: usize) Return(name) {
    const c = Core.of(user);
    const e = c.enter(ret, true);
    const call = @field(IoCall, name);
    const return_type = Return(name);
    if (comptime io_call.cancelable(call)) if (e.task) |task| if (Core.cancelPoint(task)) {
        c.record(call, e, std.hash.Wyhash.hash(0, "Canceled"));
        // A lookup closes its queue whatever comes of it (`HostName.lookup`),
        // or whoever reads the queue waits forever.
        if (comptime call == .netLookup) args[1].close(.{ .userdata = user, .vtable = c.vtable });
        return error.Canceled;
    };
    if (c.options.net == null) c.unmodeled(call, null, "a network call in a run without a network (Options.net)");
    c.touch(Core.Object.network, true);
    const input = inputs(e.node, args);
    const result = @call(.auto, slot_fn, .{ c, e.node } ++ args);
    if (comptime @typeInfo(@TypeOf(result)) == .error_union) {
        const value = result catch |err| {
            c.record(call, e, input ^ std.hash.Wyhash.hash(0, @errorName(err)));
            return mapped(@typeInfo(return_type).error_union.error_set, err);
        };
        own(&c.network, value, c.ownerOf());
        c.record(call, e, input ^ outputDigest(value));
        return value;
    } else {
        c.record(call, e, input ^ outputDigest(result));
        return result;
    }
}
pub fn slot(comptime name: []const u8) @FieldType(Io.VTable, name) {
    const info = @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn";
    const p = info.param_types;
    const return_type = info.return_type.?;
    return switch (p.len) {
        2 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?) return_type {
                return invoke(name, u, .{a}, @returnAddress());
            }
        }.f,
        3 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?) return_type {
                return invoke(name, u, .{ a, b }, @returnAddress());
            }
        }.f,
        4 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, d: p[3].?) return_type {
                return invoke(name, u, .{ a, b, d }, @returnAddress());
            }
        }.f,
        5 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, d: p[3].?, e: p[4].?) return_type {
                return invoke(name, u, .{ a, b, d, e }, @returnAddress());
            }
        }.f,
        else => @compileError("network slot arity"),
    };
}
/// One message of a send, with what its control data attaches. What a kernel
/// answers `EINVAL` or `ENOPROTOOPT` std reports as `Unexpected`, as `mapped`
/// does an error the call has no name for.
fn sendMessage(c: *Core, s: *Model.Socket, msg: *const Io.net.OutgoingMessage) (Model.Error || error{Malformed})!void {
    const bytes = msg.data_ptr[0..msg.data_len];
    const attached = control.attached(msg.address.*, msg.control) catch |err| switch (err) {
        error.Malformed => |e| return e,
        error.Unmodeled => c.unmodeled(.net_send, null, if (control.spoken) "control data other than a traffic class, a source address without an interface and, on Linux, a segment size" else "control data on a system whose form of it the simulation does not know"),
    };
    if (attached.source) |source| if (!control.sendsFrom(s.address, source)) return error.Malformed;
    if (attached.segment != 0 and bytes.len > @as(usize, attached.segment) * control.most_segments) return error.Malformed;
    try c.network.send(s, msg.address.*, bytes, attached);
}
/// Readiness is transactional: null leaves a submitted operation untouched.
pub fn perform(c: *Core, node: NodeId, operation: Io.Operation) ?Io.Operation.Result {
    const m = begin(c);
    return switch (operation) {
        .net_read => |r| blk: {
            const s = m.get(r.socket_handle, node) catch |err| break :blk .{ .net_read = mapped(Io.Operation.NetRead.Error, err) };
            var n: usize = 0;
            for (r.data) |buf| {
                const read = m.read(s, buf) catch |err| break :blk .{ .net_read = mapped(Io.Operation.NetRead.Error, err) };
                if (read) |count| {
                    n += count;
                    if (count < buf.len) break;
                } else {
                    if (n == 0) break :blk null;
                    break;
                }
            }
            break :blk .{ .net_read = .{ .data_len = n } };
        },
        .net_write => |w| blk: {
            const s = m.get(w.socket_handle, node) catch |err| break :blk .{ .net_write = mapped(Io.Operation.NetWrite.Error, err) };
            const n = (m.writeVector(s, w.header, w.data, w.splat) catch |err| break :blk .{ .net_write = mapped(Io.Operation.NetWrite.Error, err) }) orelse break :blk null;
            break :blk .{ .net_write = n };
        },
        .net_send => |w| blk: {
            const s = m.get(w.socket_handle, node) catch |err| break :blk .{ .net_send = .{ mapped(Io.Operation.NetSend.Error, err), 0 } };
            for (w.messages, 0..) |*msg, i| {
                sendMessage(c, s, msg) catch |err| break :blk .{ .net_send = .{ mapped(Io.Operation.NetSend.Error, err), i } };
            }
            break :blk .{ .net_send = .{ null, w.messages.len } };
        },
        .net_receive => |r| blk: {
            const s = m.get(r.socket_handle, node) catch |err| break :blk .{ .net_receive = .{ mapped(Io.Operation.NetReceive.Error, err), 0 } };
            var used: usize = 0;
            var count: usize = 0;
            for (r.message_buffer) |*msg| {
                const received = m.receive(s, r.data_buffer[used..], r.flags.peek) orelse break;
                const told = control.tell(msg.control, s.options, received, c.realAt(node, received.at));
                msg.* = .{ .from = received.address, .data = r.data_buffer[used..][0..received.len], .control = msg.control[0..told.len], .flags = .{ .trunc = received.truncated, .eor = false, .ctrunc = told.truncated, .oob = false, .errqueue = false } };
                used += received.len;
                count += 1;
                if (r.flags.peek or used == r.data_buffer.len) break;
            }
            if (count == 0 and r.message_buffer.len != 0) break :blk null;
            break :blk .{ .net_receive = .{ null, count } };
        },
        else => null,
    };
}
/// A device control on a simulated socket, as Windows' AFD answers it:
/// `PARTIAL_DISCONNECT`, which reactor ends a socket's operations with.
/// Null when the handle is no simulated socket of this node's, or on a
/// target with no AFD.
pub fn deviceControl(c: *Core, node: NodeId, d: Io.Operation.DeviceIoControl) ?Io.Operation.Result {
    if (comptime builtin.target.os.tag != .windows) return null;
    const windows = std.os.windows;
    const m = begin(c);
    const s = m.get(d.file.handle, node) catch return null;
    if (@as(u32, @bitCast(d.code)) != @as(u32, @bitCast(windows.IOCTL.AFD.PARTIAL_DISCONNECT))) return null;
    if (d.in.len < @sizeOf(windows.AFD.PARTIAL_DISCONNECT_INFO)) return .{ .device_io_control = status(.INVALID_PARAMETER) };
    const info = std.mem.bytesToValue(windows.AFD.PARTIAL_DISCONNECT_INFO, d.in[0..@sizeOf(windows.AFD.PARTIAL_DISCONNECT_INFO)]);
    if (s.kind != .stream) return .{ .device_io_control = status(.INVALID_PARAMETER) };
    m.disconnect(s.handle, .{ .send = info.DisconnectMode.SEND, .receive = info.DisconnectMode.RECEIVE, .abortive = info.DisconnectMode.ABORTIVE });
    c.notifyNetwork();
    return .{ .device_io_control = status(.SUCCESS) };
}

fn status(s: std.os.windows.NTSTATUS) std.os.windows.IO_STATUS_BLOCK {
    return .{ .u = .{ .Status = s }, .Information = 0 };
}

pub fn isNetwork(op: Io.Operation) bool {
    return switch (op) {
        .net_read, .net_write, .net_send, .net_receive => true,
        else => false,
    };
}

fn number(hash: *std.hash.Wyhash, value: anytype) void {
    const portable: u64 = if (@typeInfo(@TypeOf(value)) == .pointer) @intFromPtr(value) else @intCast(value); // safe: opaque socket handles encode virtual identifiers, never host addresses
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, portable));
    hash.update(&bytes);
}
fn addressDigest(hash: *std.hash.Wyhash, address: Io.net.IpAddress) void {
    number(hash, address.getPort());
    switch (address) {
        .ip4 => |ip| hash.update(&ip.bytes),
        .ip6 => |ip| hash.update(&ip.bytes),
    }
}
/// What `msg` attaches, and not its bytes: a program may leave the padding
/// between them as it found it.
fn attachedDigest(hash: *std.hash.Wyhash, msg: Io.net.OutgoingMessage) void {
    const attached = control.attached(msg.address.*, msg.control) catch |err| return hash.update(@errorName(err));
    if (attached.class) |class| number(hash, class);
    if (attached.source) |source| addressDigest(hash, source);
    number(hash, attached.segment);
}
fn inputs(node: NodeId, args: anytype) u64 {
    var hash = std.hash.Wyhash.init(node.raw());
    inline for (args) |arg| {
        const T = @TypeOf(arg);
        if (T == *const Io.net.IpAddress) addressDigest(&hash, arg.*) else if (T == *const Io.net.UnixAddress) hash.update(arg.path) else if (T == Io.net.HostName) hash.update(arg.bytes) else if (T == []const Io.net.Socket) {
            for (arg) |socket| number(&hash, socket.handle);
        } else if (T == Io.net.Socket.Handle) number(&hash, arg) else if (T == []const u8) hash.update(arg) else if (T == bool) number(&hash, @intFromBool(arg)) else if (@typeInfo(T) == .@"enum") number(&hash, @backingInt(arg));
    }
    return hash.final();
}
fn outputDigest(value: anytype) u64 {
    var hash = std.hash.Wyhash.init(0);
    const T = @TypeOf(value);
    if (T == Io.net.Socket) {
        number(&hash, value.handle);
        addressDigest(&hash, value.address);
    } else if (T == [2]Io.net.Socket) {
        for (value) |socket| {
            number(&hash, socket.handle);
            addressDigest(&hash, socket.address);
        }
    } else if (@typeInfo(T) == .int) number(&hash, value);
    return hash.final();
}
pub fn operationDigest(node: NodeId, op: Io.Operation, result: Io.Operation.Result) u64 {
    var hash = std.hash.Wyhash.init(node.raw());
    switch (op) {
        .net_read => |r| {
            number(&hash, r.socket_handle);
            if (result.net_read) |value| {
                number(&hash, value.data_len);
                var left = value.data_len;
                for (r.data) |bytes| {
                    const n = @min(left, bytes.len);
                    hash.update(bytes[0..n]);
                    left -= n;
                }
            } else |err| hash.update(@errorName(err));
        },
        .net_write => |w| {
            number(&hash, w.socket_handle);
            hash.update(w.header);
            for (w.data) |bytes| hash.update(bytes);
            number(&hash, w.splat);
            if (result.net_write) |n| number(&hash, n) else |err| hash.update(@errorName(err));
        },
        .net_receive => |r| {
            number(&hash, r.socket_handle);
            const err, const count = result.net_receive;
            if (err) |e| hash.update(@errorName(e));
            number(&hash, count);
            for (r.message_buffer[0..count]) |msg| {
                addressDigest(&hash, msg.from);
                hash.update(msg.data);
                hash.update(msg.control);
            }
        },
        .net_send => |s| {
            number(&hash, s.socket_handle);
            for (s.messages) |msg| {
                addressDigest(&hash, msg.address.*);
                hash.update(msg.data_ptr[0..msg.data_len]);
                if (msg.control.len != 0) attachedDigest(&hash, msg);
            }
            const err, const count = result.net_send;
            if (err) |e| hash.update(@errorName(e));
            number(&hash, count);
        },
        else => unreachable, // unreachable: called only for network operations
    }
    return hash.final();
}
