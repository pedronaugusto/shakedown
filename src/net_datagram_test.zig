//! Simulated datagrams: what one carries beside its bytes, in the target
//! system's own control data, and what the way it goes does to it.
const std = @import("std");
const builtin = @import("builtin");
const expect = @import("expect.zig");
const Sim = @import("Sim.zig");
const Model = @import("sim/net/Model.zig");
const alloc = @import("alloc.zig");
const Io = std.Io;
const t = std.testing;

const linux = builtin.target.os.tag == .linux;
const darwin = builtin.target.os.tag == .macos;
/// Whether these tests know the target's control data.
const spoken = linux or darwin;

/// Levels and types, from Linux's uapi headers and the macOS SDK's.
const number = struct {
    const ip4 = 0;
    const ip6 = 41;
    const udp = 17;
    const socket: i32 = if (linux) std.os.linux.SOL.SOCKET else 0xffff;
    const tos: i32 = if (linux) 1 else 3;
    const received_tos: i32 = if (linux) 1 else 27;
    const pktinfo: i32 = if (linux) 8 else 26;
    const tclass: i32 = if (linux) 67 else 36;
    const pktinfo6: i32 = if (linux) 50 else 46;
    const segment = 103;
    const gro = 104;
    const time: i32 = if (!linux) 2 else if (@sizeOf(usize) == 8) std.os.linux.SO.TIMESTAMPNS_OLD else std.os.linux.SO.TIMESTAMPNS_NEW;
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
            attach.add(number.ip4, number.tos, @as(i32, 186));
            try sendWith(near, out, &world.to, "quiet", attach.control());
            const quiet = try receiveWith(far, in, &data, &control);
            try expect.equal(@as(usize, 0), quiet.control.len);

            const sockets = Sim.socketsOf(far).?;
            try sockets.set(in.handle, .{ .receive_marks = true });
            try sockets.set(in.handle, .{ .receive_address = true });
            try sockets.set(in.handle, .{ .receive_time = true });
            const sent = world.b.now(.real).nanoseconds;
            try sendWith(near, out, &world.to, "told", attach.control());
            // It is received long after it came.
            try far.sleep(.fromSeconds(3), .awake);
            const message = try receiveWith(far, in, &data, &control);
            try t.expectEqualStrings("told", message.data);
            try t.expect(!message.flags.ctrunc);
            try t.expectEqualSlices(u8, &.{186}, told(message, number.ip4, number.received_tos).?);
            // No interface, then the address twice: the node's, and the datagram's.
            try t.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 10, 8, 0, 2, 10, 8, 0, 2 }, told(message, number.ip4, number.pktinfo).?);
            const came = sent + 250_000;
            const time = told(message, number.socket, number.time).?;
            try expect.equal(@as(i64, @intCast(@divFloor(came, 1_000_000_000))), std.mem.bytesToValue(i64, time[0..8]));
            const rest: i64 = @intCast(@mod(came, 1_000_000_000));
            if (linux) {
                try expect.equal(rest, std.mem.bytesToValue(i64, time[8..16]));
            } else {
                try expect.equal(@as(i32, @intCast(@divFloor(rest, 1000))), std.mem.bytesToValue(i32, time[8..12]));
            }

            // Room for the first message alone: the others are left out, and it says so.
            try sendWith(near, out, &world.to, "short", attach.control());
            const short = try receiveWith(far, in, &data, control[0..Io.net.cmsg.space(16)]);
            try t.expect(short.flags.ctrunc);
            try t.expect(told(short, number.socket, number.time) != null);
            try t.expect(told(short, number.ip4, number.received_tos) == null);

            try sockets.set(in.handle, .{ .receive_time = false });
            try sockets.set(in.handle, .{ .receive_address = false });
            // The socket's own class, where a datagram says none.
            try Sim.socketsOf(near).?.set(out.handle, .{ .traffic_class = 1 });
            try sendWith(near, out, &world.to, "own", &.{});
            const own = try receiveWith(far, in, &data, &control);
            try t.expectEqualSlices(u8, &.{1}, told(own, number.ip4, number.received_tos).?);
            try t.expect(told(own, number.ip4, number.pktinfo) == null);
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
            attach.add(number.ip4, number.tos, @as(i32, 3));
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
            attach.add(number.ip4, number.pktinfo, [_]u8{ 0, 0, 0, 0 } ++ bytes ++ [_]u8{ 0, 0, 0, 0 });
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
                try sendWith(near, out, &address, "x", from(named).control());
                const message = try receiveWith(far, in, &data, &.{});
                try expect.equal(expected, message.from.ip4.bytes);
                try expect.equal(@as(u16, 700), message.from.ip4.port);
            }
            // Another node's address, a class past a byte, and a message cut short.
            try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", from(.{ 10, 8, 1, 3 }).control()));
            var wide: Attach = .{};
            wide.add(number.ip4, number.tos, @as(i32, 256));
            try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", wide.control()));
            const whole = from(.{ 10, 8, 1, 2 });
            try expect.failure(error.Unexpected, sendWith(near, out, &address, "x", whole.bytes[0 .. whole.len - 8]));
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
            // `IP_TTL`: 2 on Linux, 4 on the Darwin systems.
            attach.add(number.ip4, if (linux) 2 else 4, @as(i32, 64));
            try sendWith(world.a.io(), out, &world.to, "x", attach.control());
        }
    };
    const outcome = w.sim.run(Work.run, .{w});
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
            if (spoken) try sockets.set(out.handle, .{ .receive_marks = true });
            if (!linux) try expect.failure(error.OptionUnsupported, sockets.set(out.handle, .{ .receive_segments = true }));
            if (builtin.target.os.tag == .windows) {
                try expect.failure(error.OptionUnsupported, sockets.set(out.handle, .{ .receive_marks = true }));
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
    const w: World = try .init(steady, .{ .mtu = 1280, .too_big = .refused });
    defer w.deinit();
    const Work = struct {
        fn run(world: World) !void {
            const io = world.a.io();
            const out = try world.from.bind(io, .{ .mode = .dgram });
            defer out.close(io);
            const long: [1253]u8 = @splat('x');
            try out.send(io, &world.to, &long);
            try Sim.socketsOf(io).?.set(out.handle, .{ .dont_fragment = true });
            try out.send(io, &world.to, long[0..1252]);
            try expect.failure(error.MessageOversize, out.send(io, &world.to, &long));
        }
    };
    try finished(w.sim.run(Work.run, .{w}));
}
