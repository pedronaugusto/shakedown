//! Stateful commands over the same choice tape as property inputs and schedules.
const std = @import("std");
const aegis = @import("aegis");
const Source = @import("Source.zig");
const Steps = @import("Steps.zig");
const linearizable = @import("linearizable.zig");

/// The most branches and commands of a concurrent part: the orders of more are
/// too many to look at.
const most_branches = 8;
const most_at_once = 16;
/// The most states looked at to learn whether a command is allowed in every order.
const most_states = 10_000;

/// Model declares State, Command, Response, GenerateError, generate(gpa, source, state),
/// precondition(state, command), transition(state, command), and
/// postcondition(before, command, response, after). State is a value snapshot;
/// borrowed data must remain immutable. Generation may draw only from Source.
/// Generated argument storage belongs to the supplied allocator's lifetime;
/// use a Case arena, or a caller-owned arena cleaned up even on generator error.
/// Driver declares Error and run(io, command) Error!Response. The caller owns
/// driver setup, cleanup and any response storage, including on failure.
/// A driver that also declares invariant(driver, io, state) Error!void has it
/// called before the first command and after each whose postcondition held, with
/// the model's state then: what must be true of the real system at every step.
/// For concurrently, a driver's run is called by several tasks at once.
pub fn Machine(comptime Model: type) type {
    return struct {
        const Self = @This();
        pub const Step = struct { command: Model.Command, response: Model.Response };
        pub const Options = struct {
            average_commands: u32 = 32,
            max_commands: u32 = 256,
            /// Rejection sampling has a deterministic bound per command.
            max_tries: u32 = 100,
            /// Optional borrowed output, filled only for executed commands.
            /// Responses are shallow copies; the caller keeps their data alive.
            trace: ?[]Step = null,
        };
        /// A command run at once with others: when it began and ended, and its
        /// response, as `linearizable` has them.
        pub const Operation = linearizable.Operation(Model.Command, Model.Response);
        pub const AtOnce = struct {
            /// The tasks the commands are divided among, 2 to 8.
            branches: u32 = 2,
            average_commands: u32 = 4,
            /// Of all branches together, 16 at most: the orders they may have
            /// taken effect in are all looked at.
            max_commands: u32 = 8,
            /// Rejection sampling has a deterministic bound per command.
            max_tries: u32 = 100,
            /// Optional borrowed output: the commands with their times and
            /// responses, `recorded` of them, whether or not an order was found.
            trace: ?[]Operation = null,
            /// The bounds of the search for an order.
            search: linearizable.Options = .{},
        };
        /// `NotLinearizable`: no order of the commands, true to which ended before
        /// which began, gives their responses. `LimitExceeded`: the search ended
        /// at a bound without an answer.
        pub const AtOnceError = Error || error{ NotLinearizable, OutOfMemory, ConcurrencyUnavailable };
        pub const Error = error{ Unsatisfiable, PostconditionFailed, InvalidTrace, LimitExceeded, TraceFull, Canceled };

        state: Model.State,
        /// Successful transitions, including earlier calls on this machine.
        completed: u64 = 0,
        /// Executed commands written by the most recent call, including a
        /// command whose postcondition or invariant failed. The state stays at its predecessor.
        recorded: usize = 0,

        pub fn init(initial: Model.State) Self {
            return .{ .state = initial };
        }

        /// Draw a bounded trace. Use case.source inside check: command spans,
        /// arguments and driver schedule choices then shrink together. Invalid
        /// generated commands are retried; exhaustion discards the case through
        /// check's Unsatisfiable vocabulary. A length bound is an explicit error,
        /// never a successful truncated trace. No storage is allocated here.
        pub fn run(self: *Self, io: std.Io, gpa: std.mem.Allocator, source: *Source, driver: anytype, options: Options) (Error || Model.GenerateError || @TypeOf(driver.*).Error)!void {
            self.recorded = 0;
            try inspect(io, driver, self.state);
            if (source.overrun()) return error.Unsatisfiable;
            var count: u32 = 0;
            while (true) {
                try io.checkCancel();
                const mark = source.begin();
                defer source.end(mark);
                const more = source.more(options.average_commands);
                if (source.overrun()) return error.Unsatisfiable;
                if (!more) return;
                if (count == options.max_commands) return error.LimitExceeded;
                const command = try self.draw(io, gpa, source, options.max_tries);
                self.execute(io, driver, command, options.trace) catch |err| {
                    if (source.overrun()) return error.Unsatisfiable;
                    return err;
                };
                if (source.overrun()) return error.Unsatisfiable;
                count += 1;
            }
        }

        /// Draws commands and runs them at once, each branch a task of `io` that
        /// runs its own in order; then looks for an order of them all in which the
        /// model gives the responses they had. A command is drawn only where every
        /// order allows it, so none is run against its precondition. Which tasks
        /// run when is `io`'s: a `Case.sim`'s under `check` for an order from each
        /// case's seed.
        ///
        /// It is the last thing asked of a machine in a case: several orders may
        /// explain the responses and leave different states, so `state` stays
        /// where it was, and `invariant` is not called. `gpa` is used as by `run`,
        /// and by several tasks at once only if the driver does so.
        pub fn concurrently(self: *Self, io: std.Io, gpa: std.mem.Allocator, source: *Source, driver: anytype, options: AtOnce) (AtOnceError || Model.GenerateError || @TypeOf(driver.*).Error)!void {
            aegis.assert.invariant(options.branches >= 2 and options.branches <= most_branches, "2 to 8 branches");
            aegis.assert.invariant(options.max_commands <= most_at_once, "16 commands at once at most");
            self.recorded = 0;
            if (source.overrun()) return error.Unsatisfiable;
            var operations: [most_at_once]Operation = undefined;
            var of: [most_at_once]u32 = undefined;
            var count: usize = 0;
            // The commands in the order they are drawn, which is one of theirs.
            var state = self.state;
            while (count < options.max_commands) {
                try io.checkCancel();
                const mark = source.begin();
                defer source.end(mark);
                const more = source.more(options.average_commands);
                if (source.overrun()) return error.Unsatisfiable;
                if (!more) break;
                of[count] = @intCast(source.below(options.branches - 1)); // safe: at most 7
                for (0..options.max_tries) |_| {
                    const command = try Model.generate(gpa, source, state);
                    if (source.overrun()) return error.Unsatisfiable;
                    operations[count] = .{ .invocation = 0, .input = command };
                    if (try orders(gpa, self.state, operations[0 .. count + 1], of[0 .. count + 1]) == .allowed) break;
                } else return error.Unsatisfiable;
                state = Model.transition(state, operations[count].input);
                count += 1;
            }
            // A simulation's schedule draws from the source too.
            self.atOnce(io, gpa, driver, operations[0..count], of[0..count], options) catch |err| {
                if (source.overrun()) return error.Unsatisfiable;
                return err;
            };
            if (source.overrun()) return error.Unsatisfiable;
        }

        /// Runs the commands given, a list for each branch, as `concurrently` runs
        /// those it draws: under `explore`, in every order the bound has.
        /// `InvalidTrace` when some order does not allow one of them.
        pub fn replayConcurrently(self: *Self, io: std.Io, gpa: std.mem.Allocator, driver: anytype, branches: []const []const Model.Command, options: AtOnce) (AtOnceError || @TypeOf(driver.*).Error)!void {
            self.recorded = 0;
            if (branches.len > most_branches) return error.LimitExceeded;
            var operations: [most_at_once]Operation = undefined;
            var of: [most_at_once]u32 = undefined;
            var count: usize = 0;
            for (branches, 0..) |commands, branch| for (commands) |command| {
                if (count == @min(options.max_commands, most_at_once)) return error.LimitExceeded;
                operations[count] = .{ .invocation = 0, .input = command };
                of[count] = @intCast(branch); // safe: below `most_branches`
                count += 1;
            };
            switch (try orders(gpa, self.state, operations[0..count], of[0..count])) {
                .allowed => {},
                .refused => return error.InvalidTrace,
                .too_many => return error.LimitExceeded,
            }
            return self.atOnce(io, gpa, driver, operations[0..count], of[0..count], options);
        }

        fn atOnce(self: *Self, io: std.Io, gpa: std.mem.Allocator, driver: anytype, operations: []Operation, of: []const u32, options: AtOnce) (AtOnceError || @TypeOf(driver.*).Error)!void {
            if (options.trace) |out| if (out.len < operations.len) return error.TraceFull;
            const DriverError = @TypeOf(driver.*).Error;
            const Branch = struct {
                fn run(io_: std.Io, driver_: @TypeOf(driver), steps: *Steps, all: []Operation, all_of: []const u32, own: u32, failed: *?DriverError) std.Io.Cancelable!void {
                    for (all, all_of) |*operation, branch| {
                        if (branch != own) continue;
                        try io_.checkCancel();
                        operation.invocation = steps.take();
                        const response = driver_.run(io_, operation.input) catch |err| {
                            failed.* = err;
                            return;
                        };
                        operation.response = .{ .at = steps.take(), .output = response };
                    }
                }
            };
            var steps: Steps = .init();
            var failures: [most_branches]?DriverError = @splat(null);
            {
                var group: std.Io.Group = .init;
                // Every task ends before what it writes to does.
                defer group.cancel(io);
                for (&failures, 0..) |*failed, own| {
                    const branch: u32 = @intCast(own); // safe: below `most_branches`
                    if (std.mem.findScalar(u32, of, branch) == null) continue;
                    try group.concurrent(io, Branch.run, .{ io, driver, &steps, operations, of, branch, failed });
                }
                try group.await(io);
            }
            if (options.trace) |out| @memcpy(out[0..operations.len], operations);
            self.recorded = operations.len;
            for (failures) |failed| if (failed) |err| return err;
            var result = linearizable.check(io, gpa, History, self.state, operations, options.search) catch |err| switch (err) {
                error.InvalidHistory => unreachable, // unreachable: each response takes a later step than its invocation
                error.OutOfMemory, error.Canceled => |e| return e,
            };
            defer result.deinit();
            switch (result.status) {
                .linearizable => {},
                .violation => return error.NotLinearizable,
                .unknown => return error.LimitExceeded,
            }
        }

        /// The machine's model as `linearizable` asks for one.
        const History = struct {
            pub const State = Model.State;
            pub const Input = Model.Command;
            pub const Output = Model.Response;

            pub fn step(state: State, command: Input, response: Output) ?State {
                if (!Model.precondition(state, command)) return null;
                const after = Model.transition(state, command);
                return if (Model.postcondition(state, command, response, after)) after else null;
            }

            pub fn equal(a: State, b: State) bool {
                return if (comptime @hasDecl(Model, "equal")) Model.equal(a, b) else std.meta.eql(a, b);
            }
        };

        /// Whether every order of the commands that keeps each branch's own meets
        /// each one's precondition. A cell holds the states that are possible when
        /// so many of each branch's commands have run.
        fn orders(gpa: std.mem.Allocator, initial: Model.State, operations: []const Operation, of: []const u32) error{OutOfMemory}!enum { allowed, refused, too_many } {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var commands: [most_branches][most_at_once]usize = undefined;
            var lens: [most_branches]usize = @splat(0);
            for (of, 0..) |branch, i| {
                commands[branch][lens[branch]] = i;
                lens[branch] += 1;
            }
            // 16 commands in 8 branches: at most 3^8 cells.
            var count: usize = 1;
            for (lens) |len| count *= len + 1;
            const cells = try a.alloc(std.ArrayList(Model.State), count);
            @memset(cells, .empty);
            try cells[0].append(a, initial);
            var states: usize = 1;
            for (cells[1..], 1..) |*cell, index| {
                var stride: usize = 1;
                for (lens, commands) |len, own| {
                    const ran = (index / stride) % (len + 1);
                    defer stride *= len + 1;
                    if (ran == 0) continue;
                    const command = operations[own[ran - 1]].input;
                    for (cells[index - stride].items) |before| {
                        if (!Model.precondition(before, command)) return .refused;
                        const after = Model.transition(before, command);
                        for (cell.items) |have| {
                            if (History.equal(have, after)) break;
                        } else {
                            if (states == most_states) return .too_many;
                            states += 1;
                            try cell.append(a, after);
                        }
                    }
                }
            }
            return .allowed;
        }

        fn draw(self: *const Self, io: std.Io, gpa: std.mem.Allocator, source: *Source, tries: u32) (Error || Model.GenerateError)!Model.Command {
            for (0..tries) |_| {
                try io.checkCancel();
                const command = try Model.generate(gpa, source, self.state);
                if (source.overrun()) return error.Unsatisfiable;
                if (Model.precondition(self.state, command)) return command;
            }
            return error.Unsatisfiable;
        }

        /// Validate the entire trace against the model before executing any
        /// command. Deleting a prerequisite is InvalidTrace, so a caller can
        /// discard that shrink candidate rather than accept a different failure.
        /// Validation and execution use the same initial state and pure rules.
        pub fn replay(self: *Self, io: std.Io, driver: anytype, commands: []const Model.Command, options: Options) (Error || @TypeOf(driver.*).Error)!void {
            self.recorded = 0;
            if (commands.len > options.max_commands) return error.LimitExceeded;
            if (options.trace) |trace| if (trace.len < commands.len) return error.TraceFull;
            var state = self.state;
            for (commands) |command| {
                try io.checkCancel();
                if (!Model.precondition(state, command)) return error.InvalidTrace;
                state = Model.transition(state, command);
            }
            try inspect(io, driver, self.state);
            for (commands) |command| try self.execute(io, driver, command, options.trace);
        }

        fn execute(self: *Self, io: std.Io, driver: anytype, command: Model.Command, trace: ?[]Step) (Error || @TypeOf(driver.*).Error)!void {
            try io.checkCancel();
            if (trace) |out| if (self.recorded == out.len) return error.TraceFull;
            const response = try driver.run(io, command);
            if (trace) |out| out[self.recorded] = .{ .command = command, .response = response };
            self.recorded += 1;
            const after = Model.transition(self.state, command);
            if (!Model.postcondition(self.state, command, response, after)) return error.PostconditionFailed;
            try inspect(io, driver, after);
            self.state = after;
            self.completed += 1;
        }

        fn inspect(io: std.Io, driver: anytype, state: Model.State) @TypeOf(driver.*).Error!void {
            if (comptime @hasDecl(@TypeOf(driver.*), "invariant")) try driver.invariant(io, state);
        }
    };
}
