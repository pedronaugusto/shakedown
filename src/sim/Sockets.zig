//! The sockets of a simulated node, for a seam whose raw socket calls go
//! past the `Io`: a connect from a local endpoint bound before it, as a
//! socket made by hand is bound, and the options `setsockopt` turns on.
//! `Sim.socketsOf` hands one out for a simulation's `Io`.
const std = @import("std");
const Io = std.Io;
const Core = @import("Core.zig");
const calls = @import("calls.zig");
const net_calls = @import("net/calls.zig");
const control = @import("net/control.zig");
const Model = @import("net/Model.zig");
const Sockets = @This();

/// Private: the node's context.
context: *Core.Context,

pub const ConnectOptions = struct {
    /// The local endpoint, bound before the connect; null connects as
    /// `IpAddress.connect` does. Port 0 takes a free ephemeral port; a
    /// wildcard IP becomes the one the connect goes from. Its family must
    /// be the destination's (`AddressFamilyUnsupported`).
    local: ?Io.net.IpAddress = null,
    /// With `local`: share its port (`SO_REUSEADDR`, `SO_REUSEPORT`). The
    /// bind of a port a stream or listener of the node holds goes through
    /// only when both share it; otherwise, and for a second connection
    /// with the same source and destination, the connect is
    /// `AddressUnavailable`, as a kernel reports a bind it refused there.
    reuse_address: bool = false,
    timeout: Io.Timeout = .none,
    /// The interface to restrict the connection to. A simulated node has
    /// none to name: any but `.none` ends the run `unmodeled`.
    interface: Io.net.Interface = .none,
    mode: Io.net.Socket.Mode = .stream,
    protocol: ?Io.net.Protocol = null,
};

/// A stream connection to `address`, as `IpAddress.connect` makes one on
/// the simulation, from the local endpoint `options` asks for. It is the
/// simulation's connect call, recorded and cancelable as that is.
pub fn connect(s: Sockets, address: *const Io.net.IpAddress, options: ConnectOptions) Io.net.IpAddress.ConnectError!Io.net.Socket {
    if (!options.interface.isNone()) s.context.core.unmodeled(.netConnectIp, null, "a connect restricted to an interface: a simulated node has no interfaces to name");
    const plain: Io.net.IpAddress.ConnectOptions = .{ .mode = options.mode, .protocol = options.protocol, .timeout = options.timeout };
    const local = options.local orelse {
        return calls.vtable.netConnectIp(s.context, address, plain);
    };
    return net_calls.connectBound(s.context, address, plain, &local, options.reuse_address, @returnAddress());
}

/// An option of a datagram socket. What a `receive_` option tells comes in
/// `IncomingMessage.control`, in the target system's own form.
pub const Option = Model.Option;

pub const SetError = error{
    /// The handle is no open datagram socket of this node's.
    SocketUnconnected,
    /// The target system has no such option for the socket's IP family. Those
    /// that tell a receiver something are Linux's, the Darwin systems' and the
    /// BSDs', but NetBSD and OpenBSD tell no IPv4 datagram's traffic class;
    /// `receive_segments` is Linux's alone; DragonFly, NetBSD and OpenBSD have
    /// no `dont_fragment` for IPv4; and Windows takes no traffic class.
    OptionUnsupported,
};

/// Sets one option of the socket `handle`, as `setsockopt` does, from the next
/// datagram it sends or is asked to receive on. `std.Io` has no call for it, so
/// a program makes the system's; the seam that makes it asks `Sim.socketsOf`
/// first, and on a simulation makes this one instead.
pub fn set(s: Sockets, handle: Io.net.Socket.Handle, option: Option) SetError!void {
    const c = s.context.core;
    c.touch(Core.Object.network, true);
    const socket = c.network.sockets.get(handle) orelse return error.SocketUnconnected;
    if (socket.closed or socket.node != s.context.node or socket.kind != .datagram) return error.SocketUnconnected;
    if (!control.supports(option, socket.address)) return error.OptionUnsupported;
    socket.set(option);
}
