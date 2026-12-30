//! Control data on simulated datagrams: what a sender attaches to one and what
//! a receiver is told of one, in the form of the system the program is built
//! for, so the bytes a program writes and reads on the simulation are those it
//! writes and reads on its sockets. The numbers and layouts are Linux's
//! (include/uapi/linux/in.h, in6.h, ipv6.h, udp.h, asm-generic/socket.h) and
//! the Darwin systems' (netinet/in.h, netinet6/in6.h, sys/socket.h). On Windows
//! std's `Io` sends none and receives none, and so does the simulation.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Model = @import("Model.zig");
const cmsg = Io.net.cmsg;
const Header = std.posix.cmsghdr;

const System = enum { linux, darwin, windows, other };
const system: System = switch (builtin.target.os.tag) {
    .linux => .linux,
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => .darwin,
    .windows => .windows,
    else => .other,
};
/// Whether the simulation knows the form of the target's control data.
pub const spoken = system == .linux or system == .darwin;

/// `UDP_MAX_SEGMENTS`: the most datagrams Linux cuts one buffer into. A
/// longer buffer is refused `EINVAL`.
pub const most_segments = 64;

const Numbers = struct {
    /// The levels: the socket's own, `IPPROTO_IP`, `IPPROTO_IPV6` and
    /// `IPPROTO_UDP`.
    socket: i32,
    ip4: i32 = 0,
    ip6: i32 = 41,
    udp: i32 = 17,
    /// `IP_TOS`, and the type it is received as: Darwin's is `IP_RECVTOS`.
    class4: i32,
    received_class4: i32,
    /// `IPV6_TCLASS`.
    class6: i32,
    /// `IP_PKTINFO` and `IPV6_PKTINFO`.
    address4: i32,
    address6: i32,
    /// `SCM_TIMESTAMPNS`, or Darwin's `SCM_TIMESTAMP`.
    time: i32,
    /// `UDP_SEGMENT` and `UDP_GRO`.
    segment: i32 = 103,
    segments: i32 = 104,
};
const numbers: Numbers = if (system == .linux) .{
    .socket = std.os.linux.SOL.SOCKET,
    .class4 = 1,
    .received_class4 = 1,
    .class6 = 67,
    .address4 = 8,
    .address6 = 50,
    // Two 64-bit numbers: on a 32-bit system the form that has them is the
    // new one.
    .time = if (@sizeOf(usize) == 8) std.os.linux.SO.TIMESTAMPNS_OLD else std.os.linux.SO.TIMESTAMPNS_NEW,
} else .{
    .socket = 0xffff,
    .class4 = 3,
    .received_class4 = 27,
    .class6 = 36,
    .address4 = 26,
    .address6 = 46,
    .time = 2,
};

/// Whether the target's sockets have `option`.
pub fn supports(option: std.meta.Tag(Model.Option)) bool {
    return switch (option) {
        .receive_marks, .receive_address, .receive_time => spoken,
        .receive_segments => system == .linux,
        .dont_fragment => true,
        .traffic_class => system != .windows,
    };
}

/// Where a message's data starts.
const data_at = if (spoken) std.mem.alignForward(usize, @sizeOf(Header), Io.net.cmsg_align) else 0;

pub const AttachedError = error{
    /// The kernel answers `EINVAL`: a message cut short, or a value it does
    /// not take.
    Malformed,
    /// A message the simulation has no answer for.
    Unmodeled,
};
/// What `control` attaches to a datagram sent to `to`. Messages of the other
/// IP family, and of levels neither IP's nor UDP's nor the socket's, are
/// passed over, as a kernel passes them.
pub fn attached(to: Io.net.IpAddress, control: []const u8) AttachedError!Model.Attached {
    var found: Model.Attached = .{};
    if (control.len == 0 or system == .windows) return found;
    if (comptime !spoken) return error.Unmodeled;
    var rest = control;
    while (rest.len >= @sizeOf(Header)) {
        const header = std.mem.bytesToValue(Header, rest[0..@sizeOf(Header)]);
        const len: usize = header.len;
        if (len < data_at or len > rest.len) return error.Malformed;
        try take(&found, to, header.level, header.type, rest[data_at..len]);
        rest = rest[@min(rest.len, std.mem.alignForward(usize, len, Io.net.cmsg_align))..];
    }
    return found;
}

fn take(found: *Model.Attached, to: Io.net.IpAddress, level: i32, kind: i32, data: []const u8) AttachedError!void {
    if (level == numbers.ip4) {
        if (to != .ip4) return;
        if (kind == numbers.class4) {
            // Linux takes an `int` or a byte, Darwin an `int`.
            const class: i32 = if (data.len == 1 and system == .linux) data[0] else try int(data);
            found.class = std.math.cast(u8, class) orelse return error.Malformed;
        } else if (kind == numbers.address4) {
            // `in_pktinfo`: the interface, the local address, the header's.
            if (data.len != 12) return error.Malformed;
            try noInterface(data[0..4]);
            if (!std.mem.allEqual(u8, data[4..8], 0)) found.source = .{ .ip4 = .{ .bytes = data[4..8].*, .port = 0 } };
        } else return error.Unmodeled;
    } else if (level == numbers.ip6) {
        if (to != .ip6) return;
        if (kind == numbers.class6) {
            // RFC 3542 §6.5: -1 is the kernel's default.
            const class = try int(data);
            found.class = if (class == -1) null else std.math.cast(u8, class) orelse return error.Malformed;
        } else if (kind == numbers.address6) {
            // `in6_pktinfo`: the address, then the interface.
            if (data.len != 20) return error.Malformed;
            try noInterface(data[16..20]);
            if (!std.mem.allEqual(u8, data[0..16], 0)) found.source = .{ .ip6 = .{ .bytes = data[0..16].*, .port = 0 } };
        } else return error.Unmodeled;
    } else if (level == numbers.udp) {
        if (system != .linux or kind != numbers.segment) return error.Unmodeled;
        if (data.len != 2) return error.Malformed;
        found.segment = std.mem.bytesToValue(u16, data[0..2]);
    } else if (level == numbers.socket) return error.Unmodeled;
}
fn int(data: []const u8) error{Malformed}!i32 {
    if (data.len != 4) return error.Malformed;
    return std.mem.bytesToValue(i32, data[0..4]);
}
/// A simulated node has no interfaces to name.
fn noInterface(index: *const [4]u8) error{Unmodeled}!void {
    if (!std.mem.allEqual(u8, index, 0)) return error.Unmodeled;
}

/// What a receiver was told: how much of its buffer holds it, and whether a
/// message had no room.
pub const Told = struct { len: usize = 0, truncated: bool = false };
/// Writes to `out` what `options` asks to be told of `got`, which came at
/// `time`, in the order a kernel writes it. A message is written whole or left
/// out, and none after one left out is written.
pub fn tell(out: []u8, options: Model.DatagramOptions, got: Model.Received, time: Io.Timestamp) Told {
    if (comptime !spoken) return .{};
    var to: Writer = .{ .out = out };
    if (options.receive_time) to.put(numbers.socket, numbers.time, &timeBytes(time));
    if (options.receive_segments and got.segment != 0) to.put(numbers.udp, numbers.segments, std.mem.asBytes(&@as(i32, got.segment)));
    switch (got.destination) {
        .ip4 => |destination| {
            // The interface is 0, which names none.
            if (options.receive_address) to.put(numbers.ip4, numbers.address4, &(@as([4]u8, @splat(0)) ++ got.local.ip4.bytes ++ destination.bytes));
            if (options.receive_marks) to.put(numbers.ip4, numbers.received_class4, &.{got.class});
        },
        .ip6 => |destination| {
            if (options.receive_address) to.put(numbers.ip6, numbers.address6, &(destination.bytes ++ @as([4]u8, @splat(0))));
            if (options.receive_marks) to.put(numbers.ip6, numbers.class6, std.mem.asBytes(&@as(i32, got.class)));
        },
    }
    return to.told;
}

/// Linux's `timespec`, or Darwin's `timeval`: the seconds, then the
/// nanoseconds in 64 bits or the microseconds in 32.
fn timeBytes(time: Io.Timestamp) [16]u8 {
    const second = 1_000_000_000;
    const seconds = std.math.lossyCast(i64, @divFloor(time.nanoseconds, second));
    const rest: i64 = @intCast(@mod(time.nanoseconds, second));
    var bytes: [16]u8 = @splat(0);
    bytes[0..8].* = @bitCast(seconds);
    if (system == .linux) {
        bytes[8..16].* = @bitCast(rest);
    } else {
        const micros: i32 = @intCast(@divFloor(rest, 1000));
        bytes[8..12].* = @bitCast(micros);
    }
    return bytes;
}

const Writer = struct {
    out: []u8,
    told: Told = .{},

    fn put(w: *Writer, level: i32, kind: i32, data: []const u8) void {
        const rest = w.out[w.told.len..];
        const len = data_at + data.len;
        if (w.told.truncated or rest.len < len) {
            w.told.truncated = true;
            return;
        }
        // The last message may lack its padding, as `cmsg.len` leaves it out.
        const space = @min(rest.len, cmsg.space(data.len));
        @memset(rest[0..space], 0);
        const header: Header = .{ .len = @intCast(len), .level = level, .type = kind };
        rest[0..@sizeOf(Header)].* = std.mem.toBytes(header);
        @memcpy(rest[data_at..len], data);
        w.told.len += space;
    }
};
