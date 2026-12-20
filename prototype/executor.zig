// The six executor and command-line entry point. Like Zig's maker process, it
// owns the configurer: each build compiles plan.roc into `.out/six-configure`,
// runs it, and reads the plan from a private pipe. `six serve` keeps one
// executor alive across builds; `six build` without a server runs one
// executor for that build. Either way, only an executor holding
// `.out/executor.lock` writes the action store.
const std = @import("std");
const linux = std.os.linux;
const engine = @import("engine.zig");

const socket_path = ".out/executor.sock";
const lock_path = ".out/executor.lock";
const configurer_path = ".out/six-configure";
const configure_log_path = ".out/configure.log";
const magic = "SXR2";
const max_plan_bytes = 16 * 1024 * 1024;

/// Request: magic, kind, u32 group length, group. Response: frames of tag +
/// u32 length + bytes: 'L' log text, then one 'E' frame with the i32 status.
const Kind = enum(u8) { build = 'B', status = 'S', stop = 'Q' };

/// Sends one request to a server and streams its log to `out`. Returns null
/// when no server accepts connections (absent or stale socket).
fn request(io: std.Io, kind: Kind, group: []const u8, out: *std.Io.Writer) !?i32 {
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
        std.debug.print("six: client disconnected; continuing request\n", .{});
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

fn forwardLog(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer) !void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, configure_log_path, allocator, .limited(1024 * 1024)) catch |err|
        return log.print("(configure log unavailable: {s})\n", .{@errorName(err)});
    try log.writeAll(bytes);
}

fn succeeded(term: std.process.Child.Term) bool {
    return term == .exited and term.exited == 0;
}

/// Compiles plan.roc into the configurer, runs it with the write end of a
/// pipe, and decodes the plan it sends. Configuration runs on the host like
/// `roc build` itself; only actions are sandboxed.
fn configure(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer) ![]engine.Task {
    const log_file = try std.Io.Dir.cwd().createFile(io, configure_log_path, .{});
    defer log_file.close(io);
    var compiler = try std.process.spawn(io, .{
        .argv = &.{ "roc", "build", "plan.roc", "--output=" ++ configurer_path },
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
    });
    if (!succeeded(try compiler.wait(io))) {
        try forwardLog(io, allocator, log);
        return error.ConfigureFailed;
    }

    // Like ZIG_PROGRESS, the configurer inherits one pipe descriptor; only the
    // write end crosses exec, and the executor closes its copy before reading.
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    const plan_pipe: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer plan_pipe.close(io);
    var write_end: ?std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer if (write_end) |file| file.close(io);
    if (linux.errno(linux.fcntl(fds[1], linux.F.SETFD, 0)) != .SUCCESS) return error.PipeFailed;
    const fd_arg = try std.fmt.allocPrint(allocator, "{d}", .{fds[1]});
    var configurer = try std.process.spawn(io, .{
        .argv = &.{ configurer_path, "--plan-fd", fd_arg },
        .stdin = .ignore,
        .stdout = .{ .file = log_file },
        .stderr = .{ .file = log_file },
    });
    write_end.?.close(io);
    write_end = null;
    var buffer: [4096]u8 = undefined;
    var reader = plan_pipe.readerStreaming(io, &buffer);
    const payload = reader.interface.allocRemaining(allocator, .limited(max_plan_bytes));
    const ok = succeeded(try configurer.wait(io));
    try forwardLog(io, allocator, log);
    if (!ok) return error.ConfigureFailed;
    return std.json.parseFromSliceLeaky([]engine.Task, allocator, try payload, .{ .allocate = .alloc_always });
}

/// Configures and validates a replacement plan before swapping it in; a
/// rejected plan leaves the current generation untouched.
fn replace(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, log: *std.Io.Writer) !void {
    var next = std.heap.ArenaAllocator.init(gpa);
    var keep = false;
    defer if (!keep) next.deinit();
    const allocator = next.allocator();
    const plan = blk: {
        const tasks = configure(io, allocator, log) catch |err| break :blk err;
        break :blk engine.analyze(io, allocator, log, tasks);
    } catch |err| {
        state.rejected += 1;
        if (state.generation > 0)
            try log.print("rejected replacement plan ({s}); keeping generation {d}\n", .{ @errorName(err), state.generation })
        else
            try log.print("rejected plan ({s})\n", .{@errorName(err)});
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

fn run(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, kind: Kind, group: []const u8, log: *std.Io.Writer) !void {
    const pid = linux.getpid();
    switch (kind) {
        .status => return log.print("executor pid {d}: generation {d}, {d} tasks, {d} requests, {d} rejected plans, {d} failed builds, {d} cache hits, {d} actions run\n", .{
            pid,               state.generation,    if (state.plan) |plan| plan.tasks.len else 0,
            state.requests,    state.rejected,      state.failed,
            state.totals.hits, state.totals.misses,
        }),
        .stop => return log.print("executor pid {d}: stopping\n", .{pid}),
        .build => {},
    }
    try replace(io, gpa, scratch, state, log);
    try log.print("executor pid {d}: building generation {d}\n", .{ pid, state.generation });
    var stats: engine.Stats = .{};
    defer {
        state.totals.hits += stats.hits;
        state.totals.misses += stats.misses;
    }
    engine.build(io, scratch, log, &stats, &state.plan.?, group) catch |err| {
        state.failed += 1;
        return err;
    };
}

/// Runs one request against `state`, logging errors; returns the exit status.
fn runLogged(io: std.Io, gpa: std.mem.Allocator, state: *State, kind: Kind, group: []const u8, log: *std.Io.Writer) i32 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    state.requests += 1;
    var code: i32 = 0;
    run(io, gpa, arena.allocator(), state, kind, group, log) catch |err| {
        log.print("six: {s}\n", .{@errorName(err)}) catch {};
        code = 1;
    };
    log.flush() catch {};
    return code;
}

/// Serves one connection. Returns true when the client asked to stop.
fn handle(io: std.Io, gpa: std.mem.Allocator, state: *State, stream: std.Io.net.Stream) !bool {
    var read_buffer: [4096]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    const r = &stream_reader.interface;
    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return error.BadRequest;
    const kind = std.enums.fromInt(Kind, try r.takeByte()) orelse return error.BadRequest;
    const group_length = try r.takeInt(u32, .little);
    if (group_length > 4096) return error.BadRequest;
    var group_buffer: [4096]u8 = undefined;
    const group = group_buffer[0..group_length];
    try r.readSliceAll(group);

    var write_buffer: [4096]u8 = undefined;
    var log_buffer: [4096]u8 = undefined;
    var frames: FrameWriter = .{
        .stream = stream.writer(io, &write_buffer),
        .interface = .{ .vtable = &.{ .drain = FrameWriter.drain }, .buffer = &log_buffer },
    };
    const code = runLogged(io, gpa, state, kind, group, &frames.interface);
    var status: [4]u8 = undefined;
    std.mem.writeInt(i32, &status, code, .little);
    frames.send('E', &status, "");
    std.debug.print("six: {s} request{s}{s} -> {d}\n", .{
        @tagName(kind), if (group.len > 0) " " else "", group, code,
    });
    return kind == .stop;
}

/// Takes the store lock, waiting for another executor when `wait` is set.
fn lockStore(io: std.Io, wait: bool) !?std.Io.File {
    try std.Io.Dir.cwd().createDirPath(io, ".out");
    const file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false });
    errdefer file.close(io);
    if (try file.tryLock(io, .exclusive)) return file;
    if (!wait) {
        file.close(io);
        return null;
    }
    std.debug.print("six: waiting for another executor to release {s}\n", .{lock_path});
    try file.lock(io, .exclusive);
    return file;
}

fn serve(io: std.Io, gpa: std.mem.Allocator) !void {
    // The kernel releases the lock if this process dies, however it dies.
    const lock = try lockStore(io, false) orelse return error.ExecutorAlreadyRunning;
    defer lock.close(io);
    // Holding the lock means any socket file is stale.
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var server = try address.listen(io, .{});
    defer {
        server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    }
    var state: State = .{ .plan_arena = std.heap.ArenaAllocator.init(gpa) };
    defer state.plan_arena.deinit();
    std.debug.print("six: executor pid {d} serving {s}\n", .{ linux.getpid(), socket_path });
    // One request at a time: the store is not safe for concurrent writers.
    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("six: accept failed: {s}\n", .{@errorName(err)});
            continue;
        };
        defer stream.close(io);
        const stop = handle(io, gpa, &state, stream) catch |err| blk: {
            std.debug.print("six: dropped request: {s}\n", .{@errorName(err)});
            break :blk false;
        };
        if (stop) return;
    }
}

fn command(io: std.Io, gpa: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    const name = if (args.len >= 2) args[1] else "";
    if (std.mem.eql(u8, name, "serve") and args.len == 2) {
        try serve(io, gpa);
        return 0;
    }
    const kind: Kind = if (std.mem.eql(u8, name, "status") and args.len == 2)
        .status
    else if (std.mem.eql(u8, name, "stop") and args.len == 2)
        .stop
    else if (std.mem.eql(u8, name, "build") and args.len <= 3)
        .build
    else {
        std.debug.print("usage: six build [GROUP] | serve | status | stop\n", .{});
        return 2;
    };
    const group = if (args.len == 3) args[2] else if (kind == .build) "runtime" else "";
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    if (try request(io, kind, group, &stdout.interface)) |status| return @intCast(@min(@max(status, 0), 255));
    if (kind != .build) {
        std.debug.print("six: no executor serving {s}\n", .{socket_path});
        return 1;
    }
    // No server: this process is the executor for one build.
    const lock = (try lockStore(io, true)).?;
    defer lock.close(io);
    var state: State = .{ .plan_arena = std.heap.ArenaAllocator.init(gpa) };
    defer state.plan_arena.deinit();
    return @intCast(runLogged(io, gpa, &state, kind, group, &stdout.interface));
}

pub fn main(init: std.process.Init.Minimal) !u8 {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    const gpa = gpa_state.allocator();
    const code = blk: {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const args = try init.args.toSlice(arena.allocator());
        // An initialized Threaded instance: process spawning allocates. Without
        // `environ`, children get an empty environment and `roc` loses HOME;
        // actions still start from bwrap's --clearenv.
        var threaded = std.Io.Threaded.init(gpa, .{ .async_limit = .nothing, .environ = init.environ });
        defer threaded.deinit();
        break :blk command(threaded.io(), gpa, args) catch |err| {
            std.debug.print("six: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
    };
    if (gpa_state.deinit() == .leak) return 2;
    return code;
}
