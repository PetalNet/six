// Persistent six executor. It owns action execution and retains the last
// accepted plan, so it survives configuration changes: the linked Roc app is a
// configurer that evaluates plan.roc and submits a replacement plan here.
const std = @import("std");
const engine = @import("engine.zig");

pub const socket_path = ".out/executor.sock";
const magic = "SXR1";
const max_plan_bytes = 16 * 1024 * 1024;

/// Request: magic, kind, u32 group length, group, u32 payload length, payload.
/// A `plan` payload is the JSON of the host's copied `[]engine.Task`.
/// Response: frames of tag + u32 length + bytes: 'L' log text, then one 'E'
/// frame holding the i32 exit status.
pub const Kind = enum(u8) { plan = 'P', build = 'B', status = 'S', stop = 'Q' };

/// Sends one request and streams its log to `out`. Returns null when no
/// executor accepts connections at `socket_path` (absent or stale socket).
pub fn request(io: std.Io, kind: Kind, group: []const u8, payload: []const u8, out: *std.Io.Writer) !?i32 {
    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = address.connect(io) catch return null;
    defer stream.close(io);
    var write_buffer: [4096]u8 = undefined;
    var stream_writer = stream.writer(io, &write_buffer);
    const w = &stream_writer.interface;
    w.writeAll(magic) catch return error.ExecutorDisconnected;
    w.writeByte(@intFromEnum(kind)) catch return error.ExecutorDisconnected;
    w.writeInt(u32, @intCast(group.len), .little) catch return error.ExecutorDisconnected;
    w.writeAll(group) catch return error.ExecutorDisconnected;
    w.writeInt(u32, @intCast(payload.len), .little) catch return error.ExecutorDisconnected;
    w.writeAll(payload) catch return error.ExecutorDisconnected;
    w.flush() catch return error.ExecutorDisconnected;
    var read_buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    const r = &stream_reader.interface;
    while (true) {
        const tag = r.takeByte() catch return error.ExecutorDisconnected;
        const length = r.takeInt(u32, .little) catch return error.ExecutorDisconnected;
        switch (tag) {
            'L' => {
                r.streamExact(out, length) catch return error.ExecutorDisconnected;
                try out.flush();
            },
            'E' => {
                if (length != 4) return error.BadResponse;
                return r.takeInt(i32, .little) catch error.ExecutorDisconnected;
            },
            else => return error.BadResponse,
        }
    }
}

/// Log sink that frames text for one client. A vanished client must not abort
/// the build, so send failures only stop forwarding.
const FrameWriter = struct {
    stream: std.Io.net.Stream.Writer,
    interface: std.Io.Writer,
    gone: bool = false,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *FrameWriter = @alignCast(@fieldParentPtr("interface", w));
        const extra = if (data.len == 1 and splat == 0) "" else data[0];
        self.send('L', w.buffered(), extra);
        w.end = 0;
        return extra.len;
    }

    fn send(self: *FrameWriter, tag: u8, head: []const u8, tail: []const u8) void {
        if (self.gone or head.len + tail.len == 0 and tag == 'L') return;
        const out = &self.stream.interface;
        out.writeByte(tag) catch return self.disconnect();
        out.writeInt(u32, @intCast(head.len + tail.len), .little) catch return self.disconnect();
        out.writeAll(head) catch return self.disconnect();
        out.writeAll(tail) catch return self.disconnect();
        out.flush() catch return self.disconnect();
    }

    fn disconnect(self: *FrameWriter) void {
        self.gone = true;
        std.debug.print("six-exec: client disconnected; continuing request\n", .{});
    }
};

const State = struct {
    plan_arena: std.heap.ArenaAllocator,
    plan: ?engine.Plan = null,
    generation: u32 = 0,
    requests: u32 = 0,
    rejected: u32 = 0,
    failed: u32 = 0,
    totals: engine.Stats = .{},
};

/// Validates a replacement plan before swapping it in; a rejected plan leaves
/// the current generation untouched.
fn replace(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, payload: []const u8, log: *std.Io.Writer) !void {
    var next = std.heap.ArenaAllocator.init(gpa);
    var keep = false;
    defer if (!keep) next.deinit();
    const allocator = next.allocator();
    const plan = blk: {
        const tasks = std.json.parseFromSliceLeaky([]engine.Task, allocator, payload, .{ .allocate = .alloc_always }) catch |err| break :blk err;
        break :blk engine.analyze(io, allocator, log, tasks);
    } catch |err| {
        state.rejected += 1;
        try log.print("rejected replacement plan ({s}); keeping generation {d}\n", .{ @errorName(err), state.generation });
        return err;
    };
    var added: u32 = 0;
    var changed: u32 = 0;
    var unchanged: u32 = 0;
    var removed: u32 = 0;
    if (state.plan) |current| {
        if (std.mem.eql(u8, &current.digest, &plan.digest)) {
            try log.print("plan unchanged; keeping generation {d}\n", .{state.generation});
            return;
        }
        for (plan.tasks) |task| {
            const old = for (current.tasks) |candidate| {
                if (std.mem.eql(u8, candidate.name, task.name)) break candidate;
            } else {
                added += 1;
                continue;
            };
            const a = try std.json.Stringify.valueAlloc(scratch, old, .{});
            const b = try std.json.Stringify.valueAlloc(scratch, task, .{});
            if (std.mem.eql(u8, a, b)) unchanged += 1 else changed += 1;
        }
        removed = @intCast(current.tasks.len + added - plan.tasks.len);
    } else added = @intCast(plan.tasks.len);
    state.plan_arena.deinit();
    state.plan_arena = next;
    keep = true;
    state.plan = plan;
    state.generation += 1;
    try log.print("accepted plan generation {d}: {d} tasks ({d} added, {d} changed, {d} removed, {d} unchanged)\n", .{
        state.generation, plan.tasks.len, added, changed, removed, unchanged,
    });
}

fn run(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, kind: Kind, group: []const u8, payload: []const u8, log: *std.Io.Writer) !void {
    switch (kind) {
        .status => {
            try log.print("executor pid {d}: generation {d}, {d} tasks, {d} requests, {d} rejected plans, {d} failed builds, {d} cache hits, {d} actions run\n", .{
                std.os.linux.getpid(), state.generation,    if (state.plan) |plan| plan.tasks.len else 0,
                state.requests,        state.rejected,      state.failed,
                state.totals.hits,     state.totals.misses,
            });
            return;
        },
        .stop => return log.print("executor pid {d}: stopping\n", .{std.os.linux.getpid()}),
        .plan => try replace(io, gpa, scratch, state, payload, log),
        .build => {},
    }
    const plan = state.plan orelse return error.NoPlanLoaded;
    try log.print("executor pid {d}: building generation {d}\n", .{ std.os.linux.getpid(), state.generation });
    var stats: engine.Stats = .{};
    defer {
        state.totals.hits += stats.hits;
        state.totals.misses += stats.misses;
    }
    engine.build(io, scratch, log, &stats, &plan, group) catch |err| {
        state.failed += 1;
        return err;
    };
}

/// Serves one connection. Returns true when the client asked to stop.
fn handle(io: std.Io, gpa: std.mem.Allocator, state: *State, stream: std.Io.net.Stream) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    var read_buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    const r = &stream_reader.interface;
    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return error.BadRequest;
    const kind = std.enums.fromInt(Kind, try r.takeByte()) orelse return error.BadRequest;
    const group_length = try r.takeInt(u32, .little);
    if (group_length > 4096) return error.BadRequest;
    const group = try r.readAlloc(scratch, group_length);
    const payload_length = try r.takeInt(u32, .little);
    if (payload_length > max_plan_bytes) return error.BadRequest;
    const payload = try r.readAlloc(scratch, payload_length);

    var write_buffer: [4096]u8 = undefined;
    var log_buffer: [4096]u8 = undefined;
    var frames: FrameWriter = .{
        .stream = stream.writer(io, &write_buffer),
        .interface = .{ .vtable = &.{ .drain = FrameWriter.drain }, .buffer = &log_buffer },
    };
    const log = &frames.interface;
    state.requests += 1;
    var code: i32 = 0;
    run(io, gpa, scratch, state, kind, group, payload, log) catch |err| {
        log.print("six: {s}\n", .{@errorName(err)}) catch {};
        code = 1;
    };
    log.flush() catch {};
    var status: [4]u8 = undefined;
    std.mem.writeInt(i32, &status, code, .little);
    frames.send('E', &status, "");
    std.debug.print("six-exec: {s} request{s}{s} -> {d}\n", .{
        @tagName(kind), if (group.len > 0) " " else "", group, code,
    });
    return kind == .stop;
}

fn serve(io: std.Io, gpa: std.mem.Allocator) !void {
    const address = try std.Io.net.UnixAddress.init(socket_path);
    if (address.connect(io)) |existing| {
        existing.close(io);
        return error.ExecutorAlreadyRunning;
    } else |_| {}
    // Nothing accepted connections, so any socket file is stale.
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    var server = try address.listen(io, .{});
    defer {
        server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    }
    var state: State = .{ .plan_arena = std.heap.ArenaAllocator.init(gpa) };
    defer state.plan_arena.deinit();
    std.debug.print("six-exec: pid {d} serving {s}\n", .{ std.os.linux.getpid(), socket_path });
    // One request at a time: the store is not safe for concurrent writers.
    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("six-exec: accept failed: {s}\n", .{@errorName(err)});
            continue;
        };
        defer stream.close(io);
        const stop = handle(io, gpa, &state, stream) catch |err| blk: {
            std.debug.print("six-exec: dropped request: {s}\n", .{@errorName(err)});
            break :blk false;
        };
        if (stop) return;
    }
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    const gpa = gpa_state.allocator();
    const code = run_main: {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const args = try init.args.toSlice(arena.allocator());
        // An initialized Threaded instance: process spawning allocates.
        var threaded = std.Io.Threaded.init(gpa, .{ .async_limit = .nothing });
        defer threaded.deinit();
        const io = threaded.io();
        const command = if (args.len >= 2) args[1] else "";
        if (std.mem.eql(u8, command, "serve") and args.len == 2) {
            serve(io, gpa) catch |err| {
                std.debug.print("six-exec: {s}\n", .{@errorName(err)});
                break :run_main 1;
            };
            break :run_main 0;
        }
        const kind: Kind = if (std.mem.eql(u8, command, "status") and args.len == 2)
            .status
        else if (std.mem.eql(u8, command, "stop") and args.len == 2)
            .stop
        else if (std.mem.eql(u8, command, "build") and args.len <= 3)
            .build
        else {
            std.debug.print("usage: six-exec serve | status | build [GROUP] | stop\n", .{});
            break :run_main 2;
        };
        var buffer: [4096]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        const group = if (args.len == 3) args[2] else if (kind == .build) "runtime" else "";
        const status = request(io, kind, group, "", &stdout.interface) catch |err| {
            std.debug.print("six-exec: {s}\n", .{@errorName(err)});
            break :run_main 1;
        } orelse {
            std.debug.print("six-exec: no executor at {s}\n", .{socket_path});
            break :run_main 1;
        };
        break :run_main @as(u8, @intCast(@min(@max(status, 0), 255)));
    };
    if (gpa_state.deinit() == .leak) return 2;
    return code;
}
