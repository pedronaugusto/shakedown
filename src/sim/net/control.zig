//! Control data on simulated datagrams: what a sender attaches to one and what
//! a receiver is told of one, in the form of the system the program is built
//! for, so the bytes a program writes and reads on the simulation are those it
//! writes and reads on its sockets. The numbers and layouts are Linux's
//! (include/uapi/linux/in.h, in6.h, ipv6.h, udp.h, asm-generic/socket.h), and
//! the Darwin systems' and the BSDs' (netinet/in.h, netinet6/in6.h,
//! sys/socket.h); what a BSD refuses is as its udp_usrreq.c, ip_output.c and
//! ip6_output.c do. On Windows std's `Io` sends none and receives none, and so
//! does the simulation.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Model = @import("Model.zig");
const cmsg = Io.net.cmsg;
const Header = std.posix.cmsghdr;

const System = enum { linux, darwin, freebsd, dragonfly, netbsd, openbsd, windows, other };
const system: System = switch (builtin.target.os.tag) {
    .linux => .linux,
    .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => .darwin,
    .freebsd => .freebsd,
    .dragonfly => .dragonfly,
    .netbsd => .netbsd,
    .openbsd => .openbsd,
    .windows => .windows,
    else => .other,
};
const bsd = switch (system) {
    .freebsd, .dragonfly, .netbsd, .openbsd => true,
    .linux, .darwin, .windows, .other => false,
};
/// Whether the simulation knows the form of the target's control data. std
/// gives no alignment for some processors of NetBSD.
pub const spoken = (system == .linux or system == .darwin or bsd) and @TypeOf(std.posix.cmsg_align) != void;

/// `UDP_MAX_SEGMENTS`: the most datagrams Linux cuts one buffer into. A
/// longer buffer is refused `EINVAL`.
pub const most_segments = 64;

/// The levels and types. One with a value here is what the BSDs share.
const Numbers = struct {
    /// The levels: the socket's own, `IPPROTO_IP`, `IPPROTO_IPV6` and
    /// `IPPROTO_UDP`.
    socket: i32 = 0xffff,
    ip4: i32 = 0,
    ip6: i32 = 41,
    udp: i32 = 17,
    /// `IP_TOS`, and the type it is received as: `IP_RECVTOS` but on Linux.
    /// Null where an IPv4 datagram neither takes a class nor tells one.
    class4: ?i32 = null,
    received_class4: ?i32 = null,
    /// `IPV6_TCLASS`.
    class6: i32 = 61,
    /// `IP_PKTINFO`, null where the system has none.
    info4: ?i32 = null,
    /// The BSDs' `IP_SENDSRCADDR`, which is their `IP_RECVDSTADDR`.
    address4: ?i32 = 7,
    /// `IPV6_PKTINFO`.
    address6: i32 = 46,
    /// `SCM_TIMESTAMPNS`, or `SCM_TIMESTAMP` but on Linux.
    time: i32 = 2,
    /// `UDP_SEGMENT` and `UDP_GRO`.
    segment: i32 = 103,
    segments: i32 = 104,
};
const numbers: Numbers = switch (system) {
    .linux => .{
        .socket = std.os.linux.SOL.SOCKET,
        .class4 = 1,
        .received_class4 = 1,
        .class6 = 67,
        .info4 = 8,
        .address4 = null,
        .address6 = 50,
        // Two 64-bit numbers: on a 32-bit system the form that has them is the
        // new one.
        .time = if (@sizeOf(usize) == 8) std.os.linux.SO.TIMESTAMPNS_OLD else std.os.linux.SO.TIMESTAMPNS_NEW,
    },
    .darwin => .{ .class4 = 3, .received_class4 = 27, .class6 = 36, .info4 = 26, .address4 = null },
    .freebsd, .dragonfly => .{ .class4 = 3, .received_class4 = 68 },
    .netbsd => .{ .info4 = 25, .time = 8 },
    .openbsd => .{ .time = 4 },
    .windows, .other => .{},
};

/// Whether a socket of the target bound to `address` has `option`.
pub fn supports(option: std.meta.Tag(Model.Option), address: Io.net.IpAddress) bool {
    return switch (option) {
        .receive_marks => spoken and (address == .ip6 or numbers.received_class4 != null),
        .receive_address, .receive_time => spoken,
        .receive_segments => system == .linux,
        // Of the BSDs FreeBSD alone has `IP_DONTFRAG`, and all have
        // `IPV6_DONTFRAG`.
        .dont_fragment => address == .ip6 or !bsd or system == .freebsd,
        .traffic_class => system != .windows,
    };
}

/// Whether the target sends from `source`, which control data named, on a
/// socket bound to `address`. For an IPv4 datagram FreeBSD takes one on a
/// socket bound to no address alone, and DragonFly the bound address too; the
/// others take any of the machine's.
pub fn sendsFrom(address: Io.net.IpAddress, source: Io.net.IpAddress) bool {
    if (address != .ip4 or source != .ip4) return true;
    const unbound = std.mem.allEqual(u8, &address.ip4.bytes, 0);
    return switch (system) {
        .freebsd => unbound,
        .dragonfly => unbound or std.mem.eql(u8, &address.ip4.bytes, &source.ip4.bytes),
        .linux, .darwin, .netbsd, .openbsd, .windows, .other => true,
    };
}

/// Where a message's data starts.
const data_at = if (spoken) std.mem.alignForward(usize, @sizeOf(Header), Io.net.cmsg_align) else 0;

pub const AttachedError = error{
    /// The kernel answers `EINVAL`, for a message cut short or a value it does
    /// not take, or `ENOPROTOOPT`, for a message it does not have.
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
    while (rest.len != 0) {
        // Linux and Darwin pass over a rest too short for a message, the BSDs
        // refuse it.
        if (rest.len < if (bsd) data_at else @sizeOf(Header)) return if (bsd) error.Malformed else found;
        const header = std.mem.bytesToValue(Header, rest[0..@sizeOf(Header)]);
        const len: usize = header.len;
        if (len < data_at or len > rest.len) return error.Malformed;
        // OpenBSD wants the last message's padding too.
        if (system == .openbsd and std.mem.alignForward(usize, len, Io.net.cmsg_align) > rest.len) return error.Malformed;
        try take(&found, to, header.level, header.type, rest[data_at..len]);
        rest = rest[@min(rest.len, std.mem.alignForward(usize, len, Io.net.cmsg_align))..];
    }
    return found;
}

fn take(found: *Model.Attached, to: Io.net.IpAddress, level: i32, kind: i32, data: []const u8) AttachedError!void {
    if (level == numbers.ip4) {
        if (to != .ip4) return;
        if (kind == numbers.class4) {
            // Linux takes an `int` or a byte, Darwin an `int`, and the BSDs
            // that have it a byte.
            if (bsd and data.len != 1) return error.Malformed;
            const class: i32 = if (data.len == 1 and system != .darwin) data[0] else try int(data);
            found.class = std.math.cast(u8, class) orelse return error.Malformed;
        } else if (kind == numbers.info4) {
            // `in_pktinfo`: the interface, the local address, the header's.
            // NetBSD's: the address, then the interface.
            if (data.len != if (system == .netbsd) 8 else 12) return error.Malformed;
            const interface, const address = if (system == .netbsd) .{ data[4..8], data[0..4] } else .{ data[0..4], data[4..8] };
            try noInterface(interface);
            if (!std.mem.allEqual(u8, address, 0)) found.source = .{ .ip4 = .{ .bytes = address.*, .port = 0 } };
        } else if (kind == numbers.address4) {
            if (data.len != 4) return if (system == .openbsd) {} else error.Malformed;
            if (!std.mem.allEqual(u8, data, 0)) {
                found.source = .{ .ip4 = .{ .bytes = data[0..4].*, .port = 0 } };
            } else if (system == .freebsd) return error.Malformed;
        } else return switch (system) {
            // OpenBSD's IPv4 passes over what it does not take, and a program
            // that attaches a class there sends datagrams without one.
            .openbsd => {},
            .dragonfly, .netbsd => error.Malformed,
            .linux, .darwin, .freebsd, .windows, .other => error.Unmodeled,
        };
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
            if (options.receive_address) {
                if (numbers.address4) |kind| to.put(numbers.ip4, kind, &destination.bytes) else to.put(numbers.ip4, numbers.info4.?, &(@as([4]u8, @splat(0)) ++ got.local.ip4.bytes ++ destination.bytes));
            }
            if (options.receive_marks) if (numbers.received_class4) |kind| to.put(numbers.ip4, kind, &.{got.class});
        },
        .ip6 => |destination| {
            if (options.receive_address) to.put(numbers.ip6, numbers.address6, &(destination.bytes ++ @as([4]u8, @splat(0))));
            if (options.receive_marks) to.put(numbers.ip6, numbers.class6, std.mem.asBytes(&@as(i32, got.class)));
        },
    }
    return to.told;
}

/// Linux's `timespec` of two 64-bit numbers, or the others' `timeval`.
const Time = if (system == .linux) extern struct { sec: i64, nsec: i64 } else std.c.timeval;
fn timeBytes(time: Io.Timestamp) [@sizeOf(Time)]u8 {
    const second = 1_000_000_000;
    const fraction = if (system == .linux) "nsec" else "usec";
    const seconds = std.math.lossyCast(@FieldType(Time, "sec"), @divFloor(time.nanoseconds, second));
    const nanoseconds = @mod(time.nanoseconds, second);
    const rest: @FieldType(Time, fraction) = @intCast(if (system == .linux) nanoseconds else @divFloor(nanoseconds, 1000));
    var bytes: [@sizeOf(Time)]u8 = @splat(0);
    bytes[@offsetOf(Time, "sec")..][0..@sizeOf(@TypeOf(seconds))].* = @bitCast(seconds);
    bytes[@offsetOf(Time, fraction)..][0..@sizeOf(@TypeOf(rest))].* = @bitCast(rest);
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
