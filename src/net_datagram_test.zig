//! Simulated datagrams: what one carries beside its bytes, in the target
//! system's own control data, and what the way it goes does to it.
const std = @import("std");
const builtin = @import("builtin");
const expect = @import("expect.zig");
const Sim = @import("Sim.zig");
const Model = @import("sim/net/Model.zig");
const Source = @import("Source.zig");
const alloc = @import("alloc.zig");
const Io = std.Io;
const t = std.testing;

const os = builtin.target.os.tag;
const linux = os == .linux;
const darwin = os.isDarwin();
/// Whether these tests know the target's control data.
const spoken = linux or darwin or os.isBSD();
/// Whether an IPv4 datagram carries a traffic class in it, both ways.
const marks4 = spoken and os != .netbsd and os != .openbsd;
/// Whether a socket can forbid that its IPv4 datagrams are cut up.
const whole4 = os != .dragonfly and os != .netbsd and os != .openbsd;

/// Levels and types, from Linux's uapi headers, the macOS SDK's and the BSDs'.
const number = struct {
    const ip4 = 0;
    const ip6 = 41;
    const udp = 17;
    const socket: i32 = if (linux) std.os.linux.SOL.SOCKET else 0xffff;
    const tos: i32 = if (linux) 1 else 3;
    const received_tos: i32 = if (linux) 1 else if (darwin) 27 else 68;
    /// `IP_PKTINFO`, or the BSDs' `IP_SENDSRCADDR` and `IP_RECVDSTADDR`.
    const address: i32 = if (linux) 8 else if (darwin) 26 else 7;
    const tclass: i32 = if (linux) 67 else if (darwin) 36 else 61;
    const pktinfo6: i32 = if (linux) 50 else 46;
    const segment = 103;
    const gro = 104;
    const time: i32 = switch (os) {
        .linux => if (@sizeOf(usize) == 8) std.os.linux.SO.TIMESTAMPNS_OLD else std.os.linux.SO.TIMESTAMPNS_NEW,
        .netbsd => 8,
        .openbsd => 4,
        else => 2,
    };
};

/// Control data to send, written as a C program writes it with `CMSG_DATA`.
const Attach = struct {
    bytes: [128]u8 align(Io.net.cmsg_align) = @splat(0),
    len: usize = 0,

    fn add(a: *Attach, level: i32, kind: i32, value: anytype) void {
        const data = std.mem.toBytes(value);
        const header: std.posix.cmsghdr = .{ .len = Io.net.cmsg.len(data.len), .level = level, .type = kind };
        const from = std.mem.alignForward(usize, @sizeOf(std.posix.cmsghdr), Io.net.cmsg_align);
        @memcpy(a.bytes[a.len..][0..@sizeOf(std.posix.cmsghdr)], std.mem.asBytes(&header));
        @memcpy(a.bytes[a.len + from ..][0..data.len], &data);
        a.len += Io.net.cmsg.space(data.len);
    }
    /// An IPv4 datagram's class: an `int`, but a byte on FreeBSD and DragonFly.
    fn addClass(a: *Attach, class: u8) void {
        if (!marks4) return;
        if (linux or darwin) a.add(number.ip4, number.tos, @as(i32, class)) else a.add(number.ip4, number.tos, class);
    }
    /// The IPv4 address a datagram is sent from: an `in_pktinfo`, or the
    /// address by itself on the BSDs.
    fn addSource(a: *Attach, bytes: [4]u8) void {
        const none: [4]u8 = @splat(0);
        if (linux or darwin) a.add(number.ip4, number.address, none ++ bytes ++ none) else a.add(number.ip4, number.address, bytes);
    }
    fn control(a: *const Attach) []const u8 {
        return a.bytes[0..a.len];
    }
};

/// The data of the message of `level` and `kind` a receiver was given.
fn told(message: Io.net.IncomingMessage, level: i32, kind: i32) ?[]const u8 {
    var it: Io.net.cmsg.Iterator = .{ .control = @alignCast(message.control) };
    while (it.next()) |m| if (m.header.level == level and m.header.type == kind) return m.data;
    return null;
}

fn finished(outcome: Sim.Outcome) !void {
    if (outcome == .failed) return outcome.failed;
    try t.expectEqual(.finished, std.meta.activeTag(outcome));
}

/// Two nodes, a datagram socket on each, and what goes between them.
const World = struct {
    sim: *Sim,
    a: *Sim.Node,
    b: *Sim.Node,
    from: Io.net.IpAddress,
    to: Io.net.IpAddress,

    fn init(options: Sim.Options, link: Sim.Net.Link) !World {
        return on(options, link, try .parseIp4("10.8.0.1", 700), try .parseIp4("10.8.0.2", 800));
    }
    fn on(options: Sim.Options, link: Sim.Net.Link, from: Io.net.IpAddress, to: Io.net.IpAddress) !World {
        const sim = try Sim.init(t.allocator, options);
        errdefer sim.deinit();
        const a = try sim.node("a", .{ .addresses = &.{from} });
        const b = try sim.node("b", .{ .addresses = &.{to} });
        try sim.net().link(a, b, link);
        return .{ .sim = sim, .a = a, .b = b, .from = from, .to = to };
    }
    fn deinit(w: World) void {
        w.sim.deinit();
    }
};

fn sendWith(io: Io, socket: Io.net.Socket, to: *const Io.net.IpAddress, bytes: []const u8, control: []const u8) !void {
    var messages = [_]Io.net.OutgoingMessage{.{ .address = to, .data_ptr = bytes.ptr, .data_len = bytes.len, .control = control }};
    const err, const count = socket.sendManyTimeout(io, &messages, .{}, .none);
    if (err) |e| return e;
    try expect.equal(@as(usize, 1), count);
}

fn receiveWith(io: Io, socket: Io.net.Socket, data: []u8, control: []u8) !Io.net.IncomingMessage {
    var messages = [_]Io.net.IncomingMessage{.init};
    messages[0].control = control;
    const err, const count = (try io.operate(.{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = &messages, .data_buffer = data, .flags = .{} } })).net_receive;
    if (err) |e| return e;
    try expect.equal(@as(usize, 1), count);
    return messages[0];
}

const steady: Sim.Options = .{ .watchdog = null, .schedule = .fifo };

test "a receiver is told the traffic class, the address and the time it asked for, and nothing before it asks" {
    if (comptime !spoken) return error.SkipZigTest; // the target has no control data the simulation knows
    const w: World = try .init(steady, .{ .latency = .{ .fixed = .fromMicroseconds(250) } });
    defer w.deinit();
    const Work = struct {
        fn run(world: World) !void {
            const near = world.a.io();
            const far = world.b.io();
            const out = try world.from.bind(near, .{ .mode = .dgram });
            defer out.close(near);
            const in = try world.to.bind(far, .{ .mode = .dgram });
            defer in.close(far);
            var data: [16]u8 = undefined;
            var control: [256]u8 align(Io.net.cmsg_align) = undefined;

            // ECT(0), and DSCP 46: 46 * 4 + 2.
            var attach: Attach = .{};
            attach.addClass(186);
            try sendWith(near, out, &world.to, "quiet", attach.control());
            const quiet = try receiveWith(far, in, &data, &control);
            try expect.equal(@as(usize, 0), quiet.control.len);

            const sockets = Sim.socketsOf(far).?;
            if (marks4) try sockets.set(in.handle, .{ .receive_marks = true });
            try sockets.set(in.handle, .{ .receive_address = true });
            try sockets.set(in.handle, .{ .receive_time = true });
            const sent = world.b.now(.real).nanoseconds;
            try sendWith(near, out, &world.to, "told", attach.control());
            // It is received long after it came.
            try far.sleep(.fromSeconds(3), .awake);
            const message = try receiveWith(far, in, &data, &control);
            try t.expectEqualStrings("told", message.data);
            try t.expect(!message.flags.ctrunc);
            if (marks4) try t.expectEqualSlices(u8, &.{186}, told(message, number.ip4, number.received_tos).?);
            // No interface, then the address twice, the node's and the datagram's;
            // or the datagram's alone.
            const address: []const u8 = if (linux or darwin) &.{ 0, 0, 0, 0, 10, 8, 0, 2, 10, 8, 0, 2 } else &.{ 10, 8, 0, 2 };
            try t.expectEqualSlices(u8, address, told(message, number.ip4, number.address).?);
            const came = sent + 250_000;
            const time = told(message, number.socket, number.time).?;
            const seconds: i64 = @intCast(@divFloor(came, 1_000_000_000));
            const rest: i64 = @intCast(@mod(came, 1_000_000_000));
            if (linux) {
                try t.expectEqualSlices(u8, std.mem.asBytes(&[2]i64{ seconds, rest }), time);
            } else {
                try expect.equal(@sizeOf(std.c.timeval), time.len);
                const value = std.mem.bytesToValue(std.c.timeval, time);
                try expect.equal(seconds, @as(i64, value.sec));
                try expect.equal(@divFloor(rest, 1000), @as(i64, value.usec));
            }

            // Room for the first message alone: the others are left out, and it says so.
            try sendWith(near, out, &world.to, "short", attach.control());
            const short = try receiveWith(far, in, &data, control[0..Io.net.cmsg.space(if (linux) 16 else @sizeOf(std.c.timeval))]);
            try t.expect(short.flags.ctrunc);
            try t.expect(told(short, number.socket, number.time) != null);
            try t.expect(told(short, number.ip4, number.address) == null);
            try t.expect(told(short, number.ip4, number.received_tos) == null);

            try sockets.set(in.handle, .{ .receive_time = false });
            try sockets.set(in.handle, .{ .receive_address = false });
            // The socket's own class, where a datagram says none.
            try Sim.socketsOf(near).?.set(out.handle, .{ .traffic_class = 1 });
            try sendWith(near, out, &world.to, "own", &.{});
            const own = try receiveWith(far, in, &data, &control);
            if (marks4) try t.expectEqualSlices(u8, &.{1}, told(own, number.ip4, number.received_tos).?);
            try t.expect(told(own, number.ip4, number.address) == null);
        }
    };
    try finished(w.sim.run(Work.run, .{w}));
}

test "IPv6 has its own control data, and the other family's is passed over" {
    if (comptime !spoken) return error.SkipZigTest; // the target has no control data the simulation knows
    const w: World = try .on(steady, .{}, try .parseIp6("fd00::1", 700), try .parseIp6("fd00::2", 800));
    defer w.deinit();
    const Work = struct {
        fn run(world: World) !void {
            const near = world.a.io();
            const far = world.b.io();
            const out = try world.from.bind(near, .{ .mode = .dgram });
            defer out.close(near);
            const in = try world.to.bind(far, .{ .mode = .dgram });
            defer in.close(far);
            const sockets = Sim.socketsOf(far).?;
            try sockets.set(in.handle, .{ .receive_marks = true });
            try sockets.set(in.handle, .{ .receive_address = true });
            var data: [16]u8 = undefined;
            var control: [256]u8 align(Io.net.cmsg_align) = undefined;
            var attach: Attach = .{};
            attach.addClass(3);
            attach.add(number.ip6, number.tclass, @as(i32, 2));
            try sendWith(near, out, &world.to, "six", attach.control());
            const message = try receiveWith(far, in, &data, &control);
            const class = told(message, number.ip6, number.tclass).?;
            try expect.equal(@as(i32, 2), std.mem.bytesToValue(i32, class[0..4]));
            // `in6_pktinfo`: the address, then the interface, which is none.
            try t.expectEqualSlices(u8, &(world.to.ip6.bytes ++ [_]u8{ 0, 0, 0, 0 }), told(message, number.ip6, number.pktinfo6).?);
        }
    };
    try finished(w.sim.run(Work.run, .{w}));
}

test "a datagram goes from the address its control data names, which must be the node's" {
    if (comptime !spoken) return error.SkipZigTest; // the target has no control data the simulation knows
    const sim = try Sim.init(t.allocator, steady);
    defer sim.deinit();
    const first = try Io.net.IpAddress.parseIp4("10.8.1.1", 0);
    const second = try Io.net.IpAddress.parseIp4("10.8.1.2", 0);
    const to = try Io.net.IpAddress.parseIp4("10.8.1.3", 800);
    const a = try sim.node("a", .{ .addresses = &.{ first, second } });
    const b = try sim.node("b", .{ .addresses = &.{to} });
    const Work = struct {
        fn from(bytes: [4]u8) Attach {
            var attach: Attach = .{};
            attach.addSource(bytes);
            return attach;
        }
        fn run(left: *Sim.Node, right: *Sim.Node, address: Io.net.IpAddress) !void {
            const near = left.io();
            const far = right.io();
            const any: Io.net.IpAddress = .{ .ip4 = .unspecified(700) };
            const out = try any.bind(near, .{ .mode = .dgram });
            defer out.close(near);
            const in = try address.bind(far, .{ .mode = .dgram });
            defer in.close(far);
            var data: [16]u8 = undefined;
            for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 10, 8, 1, 2 } }, [_][4]u8{ .{ 10, 8, 1, 1 }, .{ 10, 8, 1, 2 } }) |named, expected| {
                // FreeBSD refuses to send from no address; the others take the socket's.
                if (os == .freebsd and named[0] == 0) {
                    try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", from(named).control()));
                    continue;
                }
                try sendWith(near, out, &address, "x", from(named).control());
                const message = try receiveWith(far, in, &data, &.{});
                try expect.equal(expected, message.from.ip4.bytes);
                try expect.equal(@as(u16, 700), message.from.ip4.port);
            }
            // Another node's address, a class past a byte, and a message cut short.
            try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", from(.{ 10, 8, 1, 3 }).control()));
            // FreeBSD and DragonFly take no `int` at all.
            var wide: Attach = .{};
            wide.add(number.ip4, number.tos, @as(i32, 256));
            if (os != .openbsd) try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", wide.control()));
            const whole = from(.{ 10, 8, 1, 2 });
            try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", whole.bytes[0 .. whole.len - 8]));
            // Bytes after the last message, too few for another.
            const more = sendWith(near, out, &address, "x", whole.bytes[0 .. whole.len + 4]);
            if (linux or darwin) try more else try expect.failure(error.Unexpected, more);

            // On a socket bound to an address, FreeBSD takes no source and
            // DragonFly that address alone.
            const named: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 10, 8, 1, 1 }, .port = 701 } };
            const bound = try named.bind(near, .{ .mode = .dgram });
            defer bound.close(near);
            const other = sendWith(near, bound, &address, "x", whole.control());
            if (os == .freebsd or os == .dragonfly) try expect.failure(error.Unexpected, other) else try other;
            const same = sendWith(near, bound, &address, "x", from(.{ 10, 8, 1, 1 }).control());
            if (os == .freebsd) try expect.failure(error.Unexpected, same) else try same;
        }
    };
    try finished(sim.run(Work.run, .{ a, b, to }));
}

test "control data the simulation has no answer for ends the run as unmodeled" {
    if (comptime !spoken) return error.SkipZigTest; // the target has no control data the simulation knows
    const w: World = try .init(steady, .{});
    defer w.deinit();
    const Work = struct {
        fn run(world: World) !void {
            const out = try world.from.bind(world.a.io(), .{ .mode = .dgram });
            var attach: Attach = .{};
            // `IP_TTL`: 2 on Linux, 4 elsewhere.
            attach.add(number.ip4, if (linux) 2 else 4, @as(i32, 64));
            try sendWith(world.a.io(), out, &world.to, "x", attach.control());
        }
    };
    const outcome = w.sim.run(Work.run, .{w});
    switch (os) {
        // Their kernels' own answers: no such message, and passed over.
        .dragonfly, .netbsd => return expect.equal(error.Unexpected, outcome.failed),
        .openbsd => return finished(outcome),
        else => {},
    }
    try t.expect(outcome == .unmodeled);
    try t.expect(outcome.unmodeled.call == .net_send);
}

test "a segment size cuts one buffer into datagrams, and a receiver that asked has them in one" {
    if (comptime !linux) return error.SkipZigTest; // UDP_SEGMENT and UDP_GRO are Linux's
    const w: World = try .init(steady, .{});
    defer w.deinit();
    const Work = struct {
        fn run(world: World) !void {
            const near = world.a.io();
            const far = world.b.io();
            const out = try world.from.bind(near, .{ .mode = .dgram });
            defer out.close(near);
            const in = try world.to.bind(far, .{ .mode = .dgram });
            defer in.close(far);
            var data: [128]u8 = undefined;
            var control: [256]u8 align(Io.net.cmsg_align) = undefined;
            var attach: Attach = .{};
            attach.add(number.udp, number.segment, @as(u16, 4));
            try sendWith(near, out, &world.to, "aaaabbbbcc", attach.control());
            for ([_][]const u8{ "aaaa", "bbbb", "cc" }) |part| {
                const message = try receiveWith(far, in, &data, &control);
                try t.expectEqualStrings(part, message.data);
                try expect.equal(@as(usize, 0), message.control.len);
            }
            try Sim.socketsOf(far).?.set(in.handle, .{ .receive_segments = true });
            try sendWith(near, out, &world.to, "aaaabbbbcc", attach.control());
            try far.sleep(.fromMilliseconds(1), .awake);
            const message = try receiveWith(far, in, &data, &control);
            try t.expectEqualStrings("aaaabbbbcc", message.data);
            const size = told(message, number.udp, number.gro).?;
            try expect.equal(@as(i32, 4), std.mem.bytesToValue(i32, size[0..4]));
            // 64 datagrams at the most (`UDP_MAX_SEGMENTS`): 256 bytes of 4.
            const long: [257]u8 = @splat('x');
            try sendWith(near, out, &world.to, long[0..256], attach.control());
            try expect.failure(error.Unexpected, sendWith(near, out, &world.to, &long, attach.control()));
        }
    };
    try finished(w.sim.run(Work.run, .{w}));
}

test "an option is set on a node's own datagram sockets alone, where the target has it" {
    const w: World = try .init(steady, .{});
    defer w.deinit();
    const Work = struct {
        fn run(world: World) !void {
            const near = world.a.io();
            const sockets = Sim.socketsOf(near).?;
            const out = try world.from.bind(near, .{ .mode = .dgram });
            if (marks4) {
                try sockets.set(out.handle, .{ .receive_marks = true });
            } else try expect.failure(error.OptionUnsupported, sockets.set(out.handle, .{ .receive_marks = true }));
            if (whole4) {
                try sockets.set(out.handle, .{ .dont_fragment = true });
            } else try expect.failure(error.OptionUnsupported, sockets.set(out.handle, .{ .dont_fragment = true }));
            if (!linux) try expect.failure(error.OptionUnsupported, sockets.set(out.handle, .{ .receive_segments = true }));
            if (os == .windows) {
                try expect.failure(error.OptionUnsupported, sockets.set(out.handle, .{ .traffic_class = 1 }));
                return;
            }
            try expect.failure(error.SocketUnconnected, Sim.socketsOf(world.b.io()).?.set(out.handle, .{ .traffic_class = 1 }));
            var server = try world.from.listen(near, .{});
            defer server.deinit(near);
            try expect.failure(error.SocketUnconnected, sockets.set(server.socket.handle, .{ .traffic_class = 1 }));
            out.close(near);
            try expect.failure(error.SocketUnconnected, sockets.set(out.handle, .{ .traffic_class = 1 }));
        }
    };
    try finished(w.sim.run(Work.run, .{w}));
}

// The model by itself, on every target.

/// Two nodes of a model and a datagram socket on each.
const Bare = struct {
    model: *Model,
    a: Model.NodeId,
    b: Model.NodeId,
    from: *Model.Socket,
    to: *Model.Socket,

    fn on(model: *Model) !Bare {
        const a = try model.addNode(&.{});
        const b = try model.addNode(&.{});
        const from = try model.bind(a, model.address(a), .datagram, false);
        const to = try model.bind(b, model.address(b), .datagram, false);
        return .{ .model = model, .a = a, .b = b, .from = from, .to = to };
    }
    fn send(b: Bare, bytes: []const u8, attached: Model.Attached) !void {
        try b.model.send(b.from, b.to.address, bytes, attached);
    }
    /// The model's clock at `now`, what is due by then delivered.
    fn at(b: Bare, now: i64) void {
        b.model.now = now;
        b.model.pump();
    }
    fn receive(b: Bare, out: []u8) ?Model.Received {
        return b.model.receive(b.to, out, false);
    }
};

test "datagrams are gathered while each is as long as the first, from one sender and of one class" {
    var model: Model = .init(t.allocator, .{ .default_link = .{ .latency = .{ .fixed = .fromNanoseconds(10) } } });
    defer model.deinit();
    const b: Bare = try .on(&model);
    b.to.set(.{ .receive_segments = true });
    try b.send("aaaabbbbcc", .{ .segment = 4 });
    // Behind a shorter one nothing is gathered.
    try b.send("dddd", .{});
    try b.send("eeee", .{ .class = 2 });
    b.at(10);
    try b.send("ffff", .{ .class = 2 });
    b.at(20);
    var out: [32]u8 = undefined;
    const first = b.receive(&out).?;
    try t.expectEqualStrings("aaaabbbbcc", out[0..first.len]);
    try expect.equal(@as(u16, 4), first.segment);
    try expect.equal(@as(i64, 10), first.at);
    const second = b.receive(&out).?;
    try t.expectEqualStrings("dddd", out[0..second.len]);
    try expect.equal(@as(u16, 0), second.segment);
    // The time is the first one's.
    const third = b.receive(&out).?;
    try t.expectEqualStrings("eeeeffff", out[0..third.len]);
    try expect.equal(@as(i64, 10), third.at);
    try expect.equal(@as(u8, 2), third.class);
    try t.expect(b.receive(&out) == null);
}

test "a buffer cut into more datagrams than there are packets sends none of them" {
    var model: Model = .init(t.allocator, .{ .max_packets = 2 });
    defer model.deinit();
    const b: Bare = try .on(&model);
    try expect.failure(error.SystemResources, b.send("aabbcc", .{ .segment = 2 }));
    b.at(1_000_000);
    var out: [8]u8 = undefined;
    try t.expect(b.receive(&out) == null);
    // Two have a packet each, and the copy the link makes of the first has none.
    try model.configure(b.a, b.b, .{ .duplicate_per_million = 1_000_000 });
    try b.send("aabb", .{ .segment = 2 });
    b.at(2_000_000);
    try expect.equal(@as(usize, 2), b.receive(&out).?.len);
    try t.expectEqualStrings("aa", out[0..2]);
    try expect.equal(@as(usize, 2), b.receive(&out).?.len);
    try t.expectEqualStrings("bb", out[0..2]);
    try t.expect(b.receive(&out) == null);
}

fn sendsWithoutMemory(gpa: std.mem.Allocator) !void {
    var model: Model = .init(gpa, .{});
    defer model.deinit();
    const b: Bare = try .on(&model);
    b.to.set(.{ .receive_segments = true });
    try b.send("aabbc", .{ .segment = 2, .class = 1 });
    b.at(1_000_000);
    var out: [8]u8 = undefined;
    try expect.equal(@as(usize, 5), b.receive(&out).?.len);
}

test "a send of segments that runs out of memory anywhere leaks nothing" {
    var stable: alloc.NoResize = .init(t.allocator);
    try t.checkAllAllocationFailures(stable.allocator(), sendsWithoutMemory, .{});
}

// A link with a rate and a queue. At a billion bytes a second a byte takes a
// nanosecond, so each time below is a sum of lengths.

fn wire(queue: ?Model.Size, congestion: Model.Congestion) Model.Link {
    return .{ .latency = .{ .fixed = .zero }, .bandwidth = 1_000_000_000, .queue = queue, .congestion = congestion };
}

test "a link drops the datagram its queue has no room for, and has room again as it sends" {
    var model: Model = .init(t.allocator, .{ .default_link = wire(.{ .packets = 2 }, .{}) });
    defer model.deinit();
    const b: Bare = try .on(&model);
    // The first is being sent and two wait: the others find no room.
    for ([_][]const u8{ "1.........", "2.........", "3.........", "4.........", "5........." }) |bytes| try b.send(bytes, .{});
    // At 10 the second is being sent, and one waits.
    b.at(10);
    try b.send("6.........", .{});
    b.at(100);
    var out: [16]u8 = undefined;
    for ([_]struct { u8, i64 }{ .{ '1', 10 }, .{ '2', 20 }, .{ '3', 30 }, .{ '6', 40 } }) |expected| {
        const got = b.receive(&out).?;
        try expect.equal(expected[0], out[0]);
        try expect.equal(expected[1], got.at);
    }
    try t.expect(b.receive(&out) == null);
}

test "a queue's room is counted in bytes too, so a short datagram goes where a long one does not" {
    var model: Model = .init(t.allocator, .{ .default_link = wire(.{ .bytes = 15 }, .{}) });
    defer model.deinit();
    const b: Bare = try .on(&model);
    for ([_][]const u8{ "1.........", "2.........", "3.........", "4....", "5" }) |bytes| try b.send(bytes, .{});
    b.at(100);
    var out: [16]u8 = undefined;
    for ([_]struct { u8, i64 }{ .{ '1', 10 }, .{ '2', 20 }, .{ '4', 25 } }) |expected| {
        const got = b.receive(&out).?;
        try expect.equal(expected[0], out[0]);
        try expect.equal(expected[1], got.at);
    }
    try t.expect(b.receive(&out) == null);
}

test "a congested link marks the datagrams whose sender takes marks, and drops the others" {
    var model: Model = .init(t.allocator, .{ .default_link = wire(null, .{ .above = .{ .packets = 1 } }) });
    defer model.deinit();
    const b: Bare = try .on(&model);
    // DSCP 46 with ECT(0) is 186, with CE 187, with no ECN 184.
    for (0..4) |_| try b.send("ten bytes.", .{ .class = 186 });
    try b.send("ten bytes.", .{ .class = 184 });
    b.at(100);
    var out: [16]u8 = undefined;
    // The first is sent at once, and the second and third find none and one waiting.
    for ([_]u8{ 186, 186, 186, 187 }) |class| try expect.equal(class, b.receive(&out).?.class);
    try t.expect(b.receive(&out) == null);
}

test "a link keeps, clears, swaps or falsifies the marks it hands on, and leaves the rest of the class" {
    // By the mark it comes with: none, ECT(1), ECT(0) and CE. Null is dropped.
    for ([_]struct { Model.Marks, u32, [4]?u8 }{
        .{ .kept, 0, .{ 0, 1, 2, 3 } },
        .{ .cleared, 0, .{ 0, 0, 0, 0 } },
        .{ .swapped, 0, .{ 0, 2, 1, 3 } },
        .{ .congested, 0, .{ 0, 3, 3, 3 } },
        .{ .kept, 1_000_000, .{ null, 3, 3, 3 } },
        .{ .cleared, 1_000_000, .{ null, 0, 0, 0 } },
    }) |case| {
        const marks, const congested, const expected = case;
        var model: Model = .init(t.allocator, .{ .default_link = .{ .marks = marks, .congestion = .{ .per_million = congested } } });
        defer model.deinit();
        const b: Bare = try .on(&model);
        for (expected, 0..) |mark, came| {
            const dscp: u8 = 40;
            try b.send("x", .{ .class = dscp + @as(u8, @intCast(came)) });
            b.at(model.now + 100_000);
            var out: [1]u8 = undefined;
            const got = b.receive(&out);
            if (mark) |m| try expect.equal(dscp + m, got.?.class) else try t.expect(got == null);
        }
    }
}

test "a link whose settings contradict each other is refused" {
    for ([_]Model.Link{
        .{ .queue = .{ .packets = 1 } },
        .{ .congestion = .{ .above = .{ .bytes = 1 } } },
        .{ .congestion = .{ .per_million = 1_000_001 } },
        .{ .mtu = 67 },
    }) |link| try expect.failure(error.InvalidLink, Model.validate(link));
    try Model.validate(wire(.{ .packets = 0 }, .{ .above = .{ .bytes = 0 }, .per_million = 1_000_000 }));
}

fn queuesWithoutMemory(gpa: std.mem.Allocator) !void {
    var model: Model = .init(gpa, .{ .default_link = wire(.{ .packets = 8 }, .{}) });
    defer model.deinit();
    const b: Bare = try .on(&model);
    for (0..4) |_| try b.send("x", .{});
    b.at(100);
    var out: [1]u8 = undefined;
    for (0..4) |_| try t.expect(b.receive(&out) != null);
}

test "a queue that runs out of memory anywhere leaks nothing" {
    var stable: alloc.NoResize = .init(t.allocator);
    try t.checkAllAllocationFailures(stable.allocator(), queuesWithoutMemory, .{});
}

test "a datagram past a link's largest packet is swallowed or refused where it may not be fragmented" {
    // Over IPv4 a packet of 100 bytes has 72 of a datagram's.
    const long: [73]u8 = @splat('x');
    for ([_]Model.TooBig{ .swallowed, .refused }) |too_big| {
        var model: Model = .init(t.allocator, .{ .default_link = .{ .mtu = 100, .too_big = too_big } });
        defer model.deinit();
        const b: Bare = try .on(&model);
        var out: [80]u8 = undefined;
        // It goes in fragments, which arrive as one datagram.
        try b.send(&long, .{});
        b.at(100_000);
        try expect.equal(@as(usize, 73), b.receive(&out).?.len);
        b.from.set(.{ .dont_fragment = true });
        try b.send(long[0..72], .{});
        b.at(200_000);
        try expect.equal(@as(usize, 72), b.receive(&out).?.len);
        switch (too_big) {
            .swallowed => try b.send(&long, .{}),
            .refused => try expect.failure(error.MessageOversize, b.send(&long, .{})),
        }
        b.at(300_000);
        try t.expect(b.receive(&out) == null);
        // The datagrams a buffer is cut into are never fragmented.
        b.from.set(.{ .dont_fragment = false });
        const two: [146]u8 = @splat('y');
        try b.send(two[0..144], .{ .segment = 72 });
        b.at(400_000);
        for (0..2) |_| try expect.equal(@as(usize, 72), b.receive(&out).?.len);
        switch (too_big) {
            .swallowed => try b.send(&two, .{ .segment = 73 }),
            .refused => try expect.failure(error.MessageOversize, b.send(&two, .{ .segment = 73 })),
        }
        b.at(500_000);
        try t.expect(b.receive(&out) == null);
    }
}

test "a packet's headers over IPv6 are 48 bytes of a link's largest" {
    var model: Model = .init(t.allocator, .{ .default_link = .{ .mtu = 100, .too_big = .refused } });
    defer model.deinit();
    const a = try model.addNode(&.{try .parseIp6("fd00::1", 0)});
    const to: Io.net.IpAddress = try .parseIp6("fd00::2", 800);
    _ = try model.addNode(&.{to});
    const from = try model.bind(a, model.address(a), .datagram, false);
    from.set(.{ .dont_fragment = true });
    const long: [53]u8 = @splat('x');
    // Nobody receives there, which a sender is not told; that it is too big it is.
    try model.send(from, to, long[0..52], .{});
    try expect.failure(error.MessageOversize, model.send(from, to, &long, .{}));
}

test "a program asks for datagrams whole, and is told of one too big for the link" {
    const Work = struct {
        fn run(world: World) !void {
            const io = world.a.io();
            const out = try world.from.bind(io, .{ .mode = .dgram });
            defer out.close(io);
            // The link's 1280 bytes less the headers: 20 of IPv4 or 40 of IPv6, and 8 of UDP.
            const most: usize = if (world.from == .ip4) 1252 else 1232;
            const long: [1253]u8 = @splat('x');
            try out.send(io, &world.to, long[0 .. most + 1]);
            try Sim.socketsOf(io).?.set(out.handle, .{ .dont_fragment = true });
            try out.send(io, &world.to, long[0..most]);
            try expect.failure(error.MessageOversize, out.send(io, &world.to, long[0 .. most + 1]));
        }
    };
    const link: Sim.Net.Link = .{ .mtu = 1280, .too_big = .refused };
    if (whole4) {
        const w: World = try .init(steady, link);
        defer w.deinit();
        try finished(w.sim.run(Work.run, .{w}));
    }
    const w: World = try .on(steady, link, try .parseIp6("fd00::1", 700), try .parseIp6("fd00::2", 800));
    defer w.deinit();
    try finished(w.sim.run(Work.run, .{w}));
}

// Addresses that change under a socket.

test "a router that changes its ports has a socket's datagrams come from a new one, and loses what goes to the old" {
    var model: Model = .init(t.allocator, .{ .default_link = .{ .latency = .{ .fixed = .fromNanoseconds(10) } } });
    defer model.deinit();
    const b: Bare = try .on(&model);
    var out: [8]u8 = undefined;
    try b.send("1", .{});
    b.at(10);
    const before = b.receive(&out).?.address;
    try t.expect(before.eql(&b.from.address));
    // An answer under way when the port changes finds it gone, as one sent after does.
    try model.send(b.to, before, "lost", .{});
    try model.changePorts(b.a);
    try model.send(b.to, before, "late", .{});
    b.at(20);
    try t.expect(model.receive(b.from, &out, false) == null);
    try b.send("2", .{});
    b.at(30);
    const after = b.receive(&out).?.address;
    try t.expect(after.getPort() != before.getPort());
    try expect.equal(before.ip4.bytes, after.ip4.bytes);
    try model.send(b.to, after, "found", .{});
    b.at(40);
    try expect.equal(@as(usize, 5), model.receive(b.from, &out, false).?.len);
    // A socket of the same node is not behind the router: it sees the port the other bound.
    const beside = try model.bind(b.a, model.address(b.a), .datagram, false);
    try model.send(beside, before, "near", .{});
    b.at(50);
    const near = model.receive(b.from, &out, false).?;
    try expect.equal(@as(usize, 4), near.len);
    try expect.equal(beside.address.getPort(), near.address.getPort());
    // A second change gives a third port.
    try model.changePorts(b.a);
    try b.send("3", .{});
    b.at(60);
    const again = b.receive(&out).?.address.getPort();
    try t.expect(again != after.getPort() and again != before.getPort());
}

test "a node that moves goes on from its new address, and what goes to the old one is lost" {
    var model: Model = .init(t.allocator, .{ .default_link = .{ .latency = .{ .fixed = .fromNanoseconds(10) } } });
    defer model.deinit();
    const old: Io.net.IpAddress = try .parseIp4("10.8.2.1", 0);
    const new: Io.net.IpAddress = try .parseIp4("10.8.2.2", 0);
    const a = try model.addNode(&.{old});
    const b = try model.addNode(&.{});
    const any = try model.bind(a, .{ .ip4 = .unspecified(700) }, .datagram, false);
    const fixed = try model.bind(a, old, .datagram, false);
    const peer = try model.bind(b, model.address(b), .datagram, false);
    var at_old = old;
    at_old.setPort(700);
    var at_new = new;
    at_new.setPort(700);
    var out: [8]u8 = undefined;
    try model.send(peer, at_old, "lost", .{});
    try model.move(a, &.{new});
    try model.send(peer, at_old, "late", .{});
    try model.send(peer, at_new, "found", .{});
    model.now = 10;
    model.pump();
    try expect.equal(@as(usize, 5), model.receive(any, &out, false).?.len);
    try t.expect(model.receive(any, &out, false) == null);
    try model.send(any, peer.address, "x", .{});
    try expect.failure(error.AddressUnavailable, model.send(fixed, peer.address, "x", .{}));
    model.now = 20;
    model.pump();
    try t.expect(model.receive(peer, &out, false).?.address.eql(&at_new));
    // Off the network nothing goes out, and nothing fails: UDP promises nothing.
    try model.move(a, &.{});
    try model.send(any, peer.address, "x", .{});
    model.now = 30;
    model.pump();
    try t.expect(model.receive(peer, &out, false) == null);
    try model.move(a, &.{old});
    try model.send(fixed, peer.address, "back", .{});
    model.now = 40;
    model.pump();
    try expect.equal(@as(usize, 4), model.receive(peer, &out, false).?.len);
}

fn movesWithoutMemory(gpa: std.mem.Allocator) !void {
    var model: Model = .init(gpa, .{});
    defer model.deinit();
    const a = try model.addNode(&.{try .parseIp4("10.8.2.1", 0)});
    const new = [_]Io.net.IpAddress{ try .parseIp4("10.8.2.2", 0), try .parseIp4("10.8.2.3", 0), try .parseIp4("10.8.2.4", 0) };
    const was = model.address(a);
    // It moves, or it stays where it was.
    model.move(a, &new) catch |err| {
        try t.expect(model.address(a).eql(&was));
        return err;
    };
    try t.expect(model.address(a).eql(&new[0]));
}

test "a move that runs out of memory leaves the node where it was" {
    var stable: alloc.NoResize = .init(t.allocator);
    try t.checkAllAllocationFailures(stable.allocator(), movesWithoutMemory, .{});
}

/// A connection between the nodes of a `World` and one from its second node to
/// itself, then a change of what the second node is reached at.
const Cut = struct {
    const How = enum { moved, ports };

    fn write(io: Io, stream: Io.net.Stream, bytes: []const u8) !void {
        const n = try (try io.operate(.{ .net_write = .{ .socket_handle = stream.socket.handle, .header = bytes, .data = &.{} } })).net_write;
        try expect.equal(bytes.len, n);
    }
    fn read(io: Io, stream: Io.net.Stream, out: []u8) !usize {
        var data = [_][]u8{out};
        return stream.read(io, &data);
    }
    fn run(world: World, how: How) !void {
        const near = world.a.io();
        const far = world.b.io();
        const any: Io.net.IpAddress = .{ .ip4 = .unspecified(800) };
        var server = try any.listen(far, .{});
        defer server.deinit(far);
        const client = try world.to.connect(near, .{ .mode = .stream });
        defer client.close(near);
        const served = try server.accept(far);
        defer served.close(far);
        const itself: Io.net.IpAddress = .{ .ip4 = .loopback(800) };
        const inside = try itself.connect(far, .{ .mode = .stream });
        defer inside.close(far);
        const inside_served = try server.accept(far);
        defer inside_served.close(far);

        try write(near, client, "on its way");
        const next: Io.net.IpAddress = try .parseIp4("10.8.0.3", 800);
        switch (how) {
            .moved => try world.sim.net().move(world.b, &.{next}),
            .ports => try world.sim.net().changePorts(world.b),
        }
        const from = world.sim.now(.awake);
        var out: [16]u8 = undefined;
        // What was under way is never answered, and a minute later both ends know.
        try expect.failure(error.ConnectionTimedOut, read(far, served, &out));
        try expect.equal(@as(i96, 60_000_000_000), from.durationTo(world.sim.now(.awake)).nanoseconds);
        try expect.failure(error.ConnectionTimedOut, read(near, client, &out));
        // What the node says to itself goes on.
        try write(far, inside, "here");
        try expect.equal(@as(usize, 4), try read(far, inside_served, &out));
        // A connection made anew, to where the node is now, is served.
        const again = try (if (how == .moved) next else world.to).connect(near, .{ .mode = .stream });
        defer again.close(near);
        const again_served = try server.accept(far);
        defer again_served.close(far);
        try write(near, again, "new");
        try expect.equal(@as(usize, 3), try read(far, again_served, &out));
    }
};

test "a connection does not outlive the address or the port it was made to, and a new one is made" {
    for ([_]Cut.How{ .moved, .ports }) |how| {
        const w: World = try .init(steady, .{});
        defer w.deinit();
        try finished(w.sim.run(Cut.run, .{ w, how }));
    }
}

/// Every way a datagram's path treats it, at once: bursts over a link that
/// loses, doubles, queues, marks and swaps marks, from a node whose ports
/// change and which then moves.
const Everything = struct {
    const Seen = struct { hash: u64, received: u64, count: u32, time: i96 };

    fn sends(world: World) !void {
        const io = world.a.io();
        const any: Io.net.IpAddress = .{ .ip4 = .unspecified(700) };
        const out = try any.bind(io, .{ .mode = .dgram });
        defer out.close(io);
        if (os != .windows) try Sim.socketsOf(io).?.set(out.handle, .{ .traffic_class = 2 });
        for (0..8) |burst| {
            if (burst == 3) try world.sim.net().changePorts(world.a);
            if (burst == 6) try world.sim.net().move(world.a, &.{try .parseIp4("10.8.0.9", 0)});
            for (0..8) |i| {
                const bytes: [100]u8 = @splat(@intCast(burst * 8 + i));
                try out.send(io, &world.to, &bytes);
            }
            try io.sleep(.fromMicroseconds(300), .awake);
        }
    }
    fn receives(world: World, seen: *Seen) !void {
        const io = world.b.io();
        const in = try world.to.bind(io, .{ .mode = .dgram });
        defer in.close(io);
        if (spoken) {
            const sockets = Sim.socketsOf(io).?;
            if (marks4) try sockets.set(in.handle, .{ .receive_marks = true });
            try sockets.set(in.handle, .{ .receive_time = true });
        }
        var data: [128]u8 = undefined;
        var control: [128]u8 = undefined;
        while (true) {
            var messages = [_]Io.net.IncomingMessage{.init};
            messages[0].control = &control;
            const result = io.operateTimeout(.{ .net_receive = .{ .socket_handle = in.handle, .message_buffer = &messages, .data_buffer = &data, .flags = .{} } }, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => return,
                else => |e| return e,
            };
            const err, const count = result.net_receive;
            if (err) |e| return e;
            try expect.equal(@as(usize, 1), count);
            var hash: std.hash.Wyhash = .init(seen.received);
            hash.update(messages[0].data);
            hash.update(messages[0].control);
            hash.update(&messages[0].from.ip4.bytes);
            hash.update(std.mem.asBytes(&messages[0].from.ip4.port));
            seen.received = hash.final();
            seen.count += 1;
        }
    }
    fn both(world: World, seen: *Seen) !void {
        const io = world.sim.io();
        var sender = try io.concurrent(sends, .{world});
        const received = receives(world, seen);
        try sender.await(io);
        try received;
    }
    fn run(source: *Source, executor: Sim.Executor) !Seen {
        const w: World = try .init(.{ .watchdog = null, .source = source, .executor = executor }, .{
            .latency = .{ .uniform = .{ .min = .fromMicroseconds(10), .max = .fromMicroseconds(400) } },
            .loss_per_million = 100_000,
            .duplicate_per_million = 100_000,
            .reorder_per_million = 100_000,
            .bandwidth = 2_000_000,
            .queue = .{ .packets = 6 },
            .congestion = .{ .per_million = 100_000, .above = .{ .bytes = 350 } },
            .marks = .swapped,
            .mtu = 1280,
        });
        defer w.deinit();
        var seen: Seen = .{ .hash = 0, .received = 0, .count = 0, .time = 0 };
        try finished(w.sim.run(both, .{ w, &seen }));
        seen.hash = w.sim.trace().hash();
        seen.time = w.sim.now(.awake).nanoseconds;
        return seen;
    }
};

test "one seed gives one run, whatever the way does to the datagrams, on both executors" {
    var fewest: u32 = std.math.maxInt(u32);
    for (0..12) |seed| {
        var recording: Source = try .initRecording(t.allocator, .{ .prng = seed }, .{ .max_choices = 1 << 14 });
        defer recording.deinit();
        const first = try Everything.run(&recording, .auto);
        fewest = @min(fewest, first.count);
        var again: Source = try .init(t.allocator, .{ .prng = seed });
        defer again.deinit();
        try expect.equal(first, try Everything.run(&again, .auto));
        var replayed: Source = try .init(t.allocator, .{ .replay = recording.tape().choices });
        defer replayed.deinit();
        try expect.equal(first, try Everything.run(&replayed, .threads));
    }
    // The way did lose some of the sixty-four.
    try t.expect(fewest > 0 and fewest < 64);
}
