// The six executor and command-line entry point. Like Zig's maker process, it
// owns the configurer: each build compiles plan.roc into `.out/six-configure`,
// runs it, and reads the plan that it writes. `six serve` keeps one
// executor alive across builds; `six build` without a server runs one
// executor for that build. Either way, only an executor holding
// `.out/executor.lock` writes the action store.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const linux = std.os.linux;
const engine = @import("engine.zig");
const packages = @import("packages.zig");

const arm = @import("builtin").cpu.arch == .aarch64;

const socket_path = ".out/executor.sock";
const lock_path = ".out/executor.lock";
const configurer_path = ".out/six-configure";
const configure_log_path = ".out/configure.log";
const plan_path = ".out/plan.json";
const magic = "SXR";
const version = "2";
const max_group_bytes = 4096;
const max_plan_bytes = 16 * 1024 * 1024;

/// Request: magic, ASCII version, kind, u32 group length, group. Response: frames of tag +
/// u32 length + bytes: 'L' log text, then one 'E' frame with the i32 status.
const Kind = enum(u8) {
    build = 'B',
    status = 'S',
    stop = 'Q',
    package = 'P',
    lock = 'L',
    locked = 'K',
    frozen = 'F',
    fetch = 'D',
    add = 'A',
    // Its group is the file of pins, a newline and the group to build.
    pin = 'H',
    // Distinct request kinds prevent an older server from silently ignoring the target.
    cross = 'p',
    cross_locked = 'k',
    cross_frozen = 'f',
    cross_lock = 'l',
    cross_fetch = 'd',
    // The group names the root package's task.
    task = 'R',
    task_locked = 'U',
    task_frozen = 'Z',
};

/// Sends one request to a server and streams its log to `out`. Returns null
/// when no server accepts connections (absent or stale socket).
fn request(io: std.Io, kind: Kind, group: []const u8, out: *std.Io.Writer) !?i32 {
    if (group.len > max_group_bytes) return error.BadRequest;
    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = address.connect(io) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return null,
        else => return err,
    };
    defer stream.close(io);
    var write_buffer: [9 + max_group_bytes]u8 = undefined;
    var w = std.Io.Writer.fixed(&write_buffer);
    try w.writeAll(magic ++ version);
    try w.writeByte(@backingInt(kind));
    try w.writeInt(u32, @intCast(group.len), .little);
    try w.writeAll(group);
    const tx = Transfer.start(io, stream.socket.handle);
    tx.all(.send, w.buffered()) catch return error.ExecutorDisconnected;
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

/// One deadline for the entire request or one outgoing frame, never for a
/// build. Use nonblocking syscalls: Threaded assumes blocking streams can't
/// return EAGAIN, which rules out SO_RCVTIMEO and SO_SNDTIMEO.
const Transfer = struct {
    io: std.Io,
    fd: i32,
    deadline: std.Io.Timestamp,

    fn start(io: std.Io, fd: i32) Transfer {
        return .{ .io = io, .fd = fd, .deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(2)) };
    }

    fn all(self: Transfer, comptime direction: enum { send, receive }, bytes: if (direction == .send) []const u8 else []u8) !void {
        const send = direction == .send;
        var pollfds = [_]linux.pollfd{.{ .fd = self.fd, .events = if (send) linux.POLL.OUT else linux.POLL.IN, .revents = 0 }};
        var offset: usize = 0;
        while (offset < bytes.len) {
            const ms = std.Io.Timestamp.now(self.io, .awake).durationTo(self.deadline).toMilliseconds();
            if (ms <= 0) return error.SocketTimeout;
            const rest = bytes[offset..];
            const n = if (send)
                linux.sendto(self.fd, rest.ptr, rest.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0)
            else
                linux.recvfrom(self.fd, rest.ptr, rest.len, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.EndOfStream;
                    offset += n;
                },
                .INTR => continue,
                .AGAIN => {
                    const ready = linux.poll(&pollfds, 1, @intCast(ms));
                    if (ready == 0) return error.SocketTimeout;
                    switch (linux.errno(ready)) {
                        .SUCCESS, .INTR => continue,
                        else => return error.PollFailed,
                    }
                },
                else => return error.ClientDisconnected,
            }
        }
    }
};

/// Log sink that frames text for one client. A vanished client must not abort
/// the build, so send failures only stop forwarding.
const FrameWriter = struct {
    io: std.Io,
    fd: i32,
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
        const out = Transfer.start(self.io, self.fd);
        var header: [5]u8 = undefined;
        header[0] = tag;
        std.mem.writeInt(u32, header[1..], @intCast(head.len + tail.len), .little);
        out.all(.send, &header) catch return self.disconnect();
        out.all(.send, head) catch return self.disconnect();
        out.all(.send, tail) catch return self.disconnect();
    }

    fn finish(self: *FrameWriter, code: i32) void {
        var status: [4]u8 = undefined;
        std.mem.writeInt(i32, &status, code, .little);
        self.send('E', &status, "");
    }

    fn disconnect(self: *FrameWriter) void {
        self.gone = true;
        std.debug.print("six: client disconnected; continuing request\n", .{});
    }
};

const State = struct {
    jobs: usize,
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

// The installer publishes this receipt last. Check both CPU variants even
// when the current CPU only selects one, since the self-build consumes both.
fn installedCompiler(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const receipt = try cwd.readFileAlloc(io, ".out/link.sha256", allocator, .limited(2048));
    var lines = std.mem.tokenizeScalar(u8, receipt, '\n');
    const files = [_][]const u8{
        "bootstrap.lock",
        "platform/targets/x64musl/rcrt1.o",
        "platform/targets/x64musl/libc.a",
        "platform/targets/x64musl/libhost.a",
        "platform/targets/x64v1musl/rcrt1.o",
        "platform/targets/x64v1musl/libc.a",
        "platform/targets/x64v1musl/libhost.a",
    };
    for (files) |path| {
        const line = lines.next() orelse return error.IncompleteInstall;
        if (line.len < 66 or !std.mem.eql(u8, line[66..], path)) return error.IncompleteInstall;
        const bytes = try cwd.readFileAlloc(io, path, std.heap.page_allocator, .limited(16 * 1024 * 1024));
        defer std.heap.page_allocator.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, line[0..64], &std.fmt.bytesToHex(digest, .lower))) return error.IncompleteInstall;
    }
    return std.fmt.allocPrint(allocator, ".out/toolchains/{s}/root", .{receipt[0..64]});
}

/// Writes Six's Roc platform to `.out/platform`, for a plan.roc outside this
/// checkout that names `.out/platform/main.roc`. Returns the directory of the
/// pinned compiler, which for a Linux lock on Windows is relative to the WSL
/// user's cache.
fn installPlatform(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer) ![]const u8 {
    const files = .{ "main.roc", "Build.roc", "Cargo.roc", "Elm.roc", "Host.roc", "Node.roc", "NodeReleases.roc", "Package.roc", "Pnpm.roc", "Pub.roc", "PubGrub.roc", "Zig.roc" };
    const cwd = std.Io.Dir.cwd();
    const lock = if (windows and !packages.use_wsl) blk: {
        if (arm) {
            try log.writeAll("Roc has no compiler for ARM64 Windows; set SIX_WINDOWS_ACTIONS=wsl to run this plan in WSL2\n");
            return error.UnsupportedRocHost;
        }
        try cwd.createDirPath(io, ".out/locks");
        try cwd.writeFile(io, .{ .sub_path = ".out/locks/roc.lock", .data = @embedFile("windows-roc-x86_64.lock") });
        break :blk ".out/locks/roc.lock";
    } else try engine.toolchainLock(io, a, log, "bootstrap.lock", engine.native);
    try engine.provision(io, a, log, lock, false);
    const pins = try cwd.readFileAlloc(io, lock, a, .limited(2048));
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(pins);
    const tools = try std.fmt.allocPrint(a, ".out/toolchains/{s}/root", .{std.fmt.bytesToHex(hash.peek(), .lower)});
    inline for (files) |name| hash.update(@embedFile("platform/" ++ name));
    const musl = if (arm) "arm64musl" else "x64musl";
    const host = @embedFile("platform/targets/" ++ musl ++ "/libhost.a");
    hash.update(host);
    if (windows and !arm) inline for (windows_libraries) |name| hash.update(@embedFile("platform/targets/x64mingw/" ++ name));
    const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
    const receipt = ".out/platform/.complete";
    if (cwd.readFileAlloc(io, receipt, a, .limited(64 + 1))) |text| {
        if (std.mem.eql(u8, text, &digest)) return tools;
    } else |_| {}
    try cwd.deleteTree(io, ".out/platform");
    inline for (if (arm) .{"arm64musl"} else .{ "x64musl", "x64v1musl" }) |target| {
        const dir = ".out/platform/targets/" ++ target;
        try cwd.createDirPath(io, dir);
        // On Windows, `wsl_configure` links these from the toolchain in WSL.
        if (!windows) for ([_][]const u8{ "rcrt1.o", "libc.a" }) |name|
            try cwd.copyFile(try std.fmt.allocPrint(a, "{s}/targets/{s}/{s}", .{ tools, musl, name }), cwd, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }), io, .{});
        try cwd.writeFile(io, .{ .sub_path = dir ++ "/libhost.a", .data = host });
    }
    if (windows and !arm) {
        const dir = ".out/platform/targets/x64mingw";
        try cwd.createDirPath(io, dir);
        inline for (windows_libraries) |name| try cwd.writeFile(io, .{ .sub_path = dir ++ "/" ++ name, .data = @embedFile("platform/targets/x64mingw/" ++ name) });
    }
    inline for (files) |name| try cwd.writeFile(io, .{ .sub_path = ".out/platform/" ++ name, .data = @embedFile("platform/" ++ name) });
    try cwd.writeFile(io, .{ .sub_path = receipt, .data = &digest });
    return tools;
}

const windows_libraries = .{ "host.lib", "kernel32.lib", "ntdll.lib" };

/// Compiles and runs the configurer in WSL, where its choices also run.
const wsl_configure =
    \\set -e
    \\tools="${XDG_CACHE_HOME:-$HOME/.cache}/six/$1"
    \\for target in .out/platform/targets/*musl; do
    \\  case $target in *arm64*) from=arm64musl ;; *) from=x64musl ;; esac
    \\  cp -- "$tools/targets/$from/rcrt1.o" "$tools/targets/$from/libc.a" "$target/"
    \\done
    \\"$tools/roc" build plan.roc --opt=dev "--output=$2"
    \\exec "./$2" "$3"
;

/// Compiles plan.roc into the configurer, runs it, and decodes the plan it
/// writes. Configuration runs on the host like `roc build` itself; only
/// actions are sandboxed.
fn configure(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer) ![]engine.Task {
    const cwd = std.Io.Dir.cwd();
    const tools = if (!try exists(io, "platform/main.roc")) try installPlatform(io, allocator, log) else installedCompiler(io, allocator) catch |err| {
        try log.print("Invalid bootstrap installation ({s}); stop the server and run bash run.sh\n", .{@errorName(err)});
        return error.IncompleteInstall;
    };
    // The default, --opt=speed, spends seconds optimizing milliseconds of work.
    const compile = [_][]const u8{ try std.fmt.allocPrint(allocator, if (windows) "{s}/roc.exe" else "{s}/roc", .{tools}), "build", "plan.roc", "--opt=dev", "--output=" ++ configurer_path };
    const commands: []const []const []const u8 = if (windows and packages.use_wsl) &.{&.{
        try engine.systemTool(allocator, "wsl"), "--cd",          try std.process.currentPathAlloc(io, allocator), "--exec",
        "/bin/sh",                               "-c",            wsl_configure,                                   "six",
        tools,                                   configurer_path, plan_path,
    }} else &.{ if (windows) &(compile ++ .{"--target=x64mingw"}) else &compile, &.{ configurer_path, plan_path } };
    {
        const log_file = try cwd.createFile(io, configure_log_path, .{});
        defer log_file.close(io);
        for (commands) |argv| {
            var child = engine.spawn(io, .{
                .argv = argv,
                .stdin = .ignore,
                .stdout = .{ .file = log_file },
                .stderr = .{ .file = log_file },
            }) catch |err| {
                if (windows and packages.use_wsl and err == error.FileNotFound) return error.WslUnavailable;
                return err;
            };
            if (succeeded(try child.wait(io))) continue;
            try forwardLog(io, allocator, log);
            return error.ConfigureFailed;
        }
    }
    try forwardLog(io, allocator, log);
    const plan = try cwd.readFileAlloc(io, plan_path, allocator, .limited(max_plan_bytes));
    return std.json.parseFromSliceLeaky([]engine.Task, allocator, plan, .{ .allocate = .alloc_always });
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
    const pid = if (windows) 0 else linux.getpid();
    switch (kind) {
        .status => return log.print("executor pid {d}: generation {d}, {d} tasks, {d} requests, {d} rejected plans, {d} failed builds, {d} cache hits, {d} actions run, job limit {d}\n", .{
            pid,               state.generation,    if (state.plan) |plan| plan.tasks.len else 0,
            state.requests,    state.rejected,      state.failed,
            state.totals.hits, state.totals.misses, state.jobs,
        }),
        .stop => return log.print("executor pid {d}: stopping\n", .{pid}),
        .build, .pin => {
            if (comptime !(std.mem.eql(u8, engine.native, "linux-x86_64") or arm)) return error.UnsupportedRocHost;
            if (windows) {
                // This checkout's own plan needs what run.sh installs on Linux.
                if (try exists(io, "platform/main.roc")) return error.UnsupportedRocHost;
                try engine.loadTracked(io, scratch);
            }
            // Plans read their pins, so even a first run needs the file.
            if (kind == .pin) {
                const file = group[0 .. std.mem.findScalar(u8, group, '\n') orelse return error.BadRequest];
                try engine.checkPath(file);
                if (!try exists(io, file)) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "" });
            }
            try replace(io, gpa, scratch, state, log);
            try log.print("executor pid {d}: building generation {d}\n", .{ pid, state.generation });
        },
        .package, .lock, .locked, .frozen, .fetch, .add, .cross, .cross_locked, .cross_frozen, .cross_lock, .cross_fetch, .task, .task_locked, .task_frozen => {},
    }
    var stats: engine.Stats = .{};
    defer {
        state.totals.hits += stats.hits;
        state.totals.misses += stats.misses;
    }
    errdefer state.failed += 1;
    if (kind == .build) return engine.build(io, scratch, log, &stats, state.jobs, &state.plan.?, group, null);
    if (kind == .pin) {
        const file, const selected = std.mem.cutScalar(u8, group, '\n') orelse return error.BadRequest;
        return engine.build(io, scratch, log, &stats, state.jobs, &state.plan.?, selected, file);
    }
    const target: ?engine.Platform = switch (kind) {
        .cross, .cross_locked, .cross_frozen, .cross_lock, .cross_fetch => std.meta.stringToEnum(engine.Platform, group) orelse return error.UnsupportedTarget,
        else => null,
    };
    const task = kind == .task or kind == .task_locked or kind == .task_frozen;
    return packages.run(io, scratch, log, &stats, state.jobs, switch (kind) {
        .package, .cross, .task => .build,
        .lock, .cross_lock, .add => .lock,
        .locked, .cross_locked, .task_locked => .locked,
        .frozen, .cross_frozen, .task_frozen => .frozen,
        .fetch, .cross_fetch => .fetch,
        else => unreachable,
    }, if (kind == .add) group else null, target, if (task) group else null);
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
    var log_buffer: [4096]u8 = undefined;
    var frames: FrameWriter = .{
        .io = io,
        .fd = stream.socket.handle,
        .interface = .{ .vtable = &.{ .drain = FrameWriter.drain }, .buffer = &log_buffer },
    };
    const input = Transfer.start(io, stream.socket.handle);
    var prefix: [4]u8 = undefined;
    try input.all(.receive, &prefix);
    if (!std.mem.startsWith(u8, &prefix, magic)) return error.BadRequest;
    if (prefix[3] != version[0]) {
        frames.send('L', "six: unsupported protocol version; expected " ++ magic ++ version ++ "\n", "");
        frames.finish(1);
        return error.UnsupportedProtocolVersion;
    }
    var header: [5]u8 = undefined;
    try input.all(.receive, &header);
    const kind = std.enums.fromInt(Kind, header[0]) orelse return error.BadRequest;
    const group_length = std.mem.readInt(u32, header[1..], .little);
    var group_buffer: [max_group_bytes]u8 = undefined;
    if (group_length > group_buffer.len) return error.BadRequest;
    const group = group_buffer[0..group_length];
    try input.all(.receive, group);
    const code = runLogged(io, gpa, state, kind, group, &frames.interface);
    frames.finish(code);
    std.debug.print("six: {s} request{s}{s} -> {d}\n", .{
        @tagName(kind), if (group.len > 0) " " else "", group, code,
    });
    return kind == .stop;
}

extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, creation: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) *anyopaque;

fn lockStore(io: std.Io) !?std.Io.File {
    try std.Io.Dir.cwd().createDirPath(io, ".out");
    if (windows) {
        // OPEN_ALWAYS with no sharing: closing the handle releases the lock.
        const lock_handle = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral(lock_path), 0x40000000, 0, null, 4, 0, null);
        if (lock_handle == std.os.windows.INVALID_HANDLE_VALUE) {
            if (std.os.windows.GetLastError() == .SHARING_VIOLATION) return null;
            return error.StoreLockFailed;
        }
        return .{ .handle = lock_handle, .flags = .{ .nonblocking = false } };
    }
    const file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false });
    errdefer file.close(io);
    if (try file.tryLock(io, .exclusive)) return file;
    file.close(io);
    return null;
}

fn serve(io: std.Io, gpa: std.mem.Allocator, jobs: usize) !void {
    // The kernel releases the lock if this process dies, however it dies.
    const lock = try lockStore(io) orelse return error.ExecutorAlreadyRunning;
    defer lock.close(io);
    // Holding the lock means any socket file is stale.
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var server = blk: {
        // Restrict the socket from bind onward, then restore the caller's
        // umask before any builds or subprocesses run.
        const old = linux.syscall1(.umask, 0o177);
        defer _ = linux.syscall1(.umask, old);
        break :blk try address.listen(io, .{});
    };
    defer {
        server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    }
    var state: State = .{ .jobs = jobs, .plan_arena = std.heap.ArenaAllocator.init(gpa) };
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

fn jobLimit(env: std.process.Environ) !usize {
    const value = env.getAlloc(std.heap.page_allocator, "SIX_JOBS") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return @min(8, std.Thread.getCpuCount() catch 1),
        else => return err,
    };
    defer std.heap.page_allocator.free(value);
    const jobs = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidJobLimit;
    if (jobs == 0 or jobs > 256) return error.InvalidJobLimit;
    return jobs;
}

/// `SIX_WINDOWS_ACTIONS` picks where a Windows host runs `bootstrap.lock`
/// recipes: `native` (the default, when the workspace has the Windows lock)
/// or `wsl`, in bubblewrap under WSL2.
fn windowsActions(env: std.process.Environ) !bool {
    const value = env.getAlloc(std.heap.page_allocator, "SIX_WINDOWS_ACTIONS") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return false,
        else => return err,
    };
    defer std.heap.page_allocator.free(value);
    if (std.mem.eql(u8, value, "wsl")) return true;
    if (std.mem.eql(u8, value, "native")) return false;
    return error.InvalidWindowsActions;
}

fn exists(io: std.Io, path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

extern "kernel32" fn SetCurrentDirectoryW(path: [*:0]const u16) callconv(.winapi) i32;

// Resolve once before connecting or taking the store lock, while single-threaded.
// A member's six.json describes a package, not an independent workspace,
// unless it sits at the repository root: then it is a one-package workspace.
fn enterWorkspace(io: std.Io, gpa: std.mem.Allocator, control: bool) !void {
    const start = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(start);
    var path: []const u8 = start;
    while (true) {
        if (control and try exists(io, socket_path)) return;
        if (try exists(io, "plan.roc")) return;
        const package = try exists(io, "six.json");
        if (package) {
            try engine.requireRegular(io, "six.json");
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "six.json", gpa, .limited(1024 * 1024));
            defer gpa.free(bytes);
            const json = try std.json.parseFromSlice(std.json.Value, gpa, bytes, .{});
            defer json.deinit();
            if (json.value != .object) return error.InvalidManifest;
            if (json.value.object.contains("root")) return;
            if (!json.value.object.contains("name")) return error.InvalidManifest;
        }
        if (try exists(io, ".git")) {
            if (package) return;
            break;
        }
        if (std.mem.eql(u8, std.fs.path.basename(path), ".out")) break;
        path = std.fs.path.dirname(path) orelse break;
        if (windows) {
            const parent = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
            defer gpa.free(parent);
            if (SetCurrentDirectoryW(parent) == 0) return error.BadPathName;
        } else try std.process.setCurrentPath(io, "..");
    }
    return error.WorkspaceNotFound;
}

fn command(io: std.Io, gpa: std.mem.Allocator, args: []const [:0]const u8, env: std.process.Environ) !u8 {
    const name = if (args.len >= 2) args[1] else "";
    if (std.mem.eql(u8, name, "init") and args.len == 3) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        try packages.init(io, arena.allocator(), args[2]);
        std.debug.print("initialized {s} in app/; run six package --locked\n", .{args[2]});
        return 0;
    }
    if (std.mem.eql(u8, name, "serve") and args.len == 2) {
        if (windows) return error.ServerUnavailableOnWindows;
        try enterWorkspace(io, gpa, false);
        try serve(io, gpa, try jobLimit(env));
        return 0;
    }
    var target: ?[]const u8 = null;
    var flag: ?[]const u8 = null;
    const task = std.mem.eql(u8, name, "run") and args.len >= 3;
    const pinning = std.mem.eql(u8, name, "pin") and args.len >= 3 and args.len <= 4;
    var i: usize = if (task or pinning) 3 else 2;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--target") and i + 1 < args.len and target == null) {
            i += 1;
            target = args[i];
        } else if (flag == null) {
            flag = args[i];
        } else return error.InvalidArguments;
    }
    const option = flag orelse "";
    const kind: Kind = if (task and target == null and flag == null)
        .task
    else if (task and target == null and std.mem.eql(u8, option, "--locked"))
        .task_locked
    else if (task and target == null and std.mem.eql(u8, option, "--frozen"))
        .task_frozen
    else if (std.mem.eql(u8, name, "status") and args.len == 2)
        .status
    else if (std.mem.eql(u8, name, "stop") and args.len == 2)
        .stop
    else if (std.mem.eql(u8, name, "build") and args.len <= 3)
        .build
    else if (pinning)
        .pin
    else if (std.mem.eql(u8, name, "package") and flag == null)
        (if (target != null) .cross else .package)
    else if (std.mem.eql(u8, name, "add") and args.len == 3)
        .add
    else if ((std.mem.eql(u8, name, "lock") or std.mem.eql(u8, name, "update")) and flag == null)
        (if (target != null) .cross_lock else .lock)
    else if (std.mem.eql(u8, name, "fetch") and flag == null)
        (if (target != null) .cross_fetch else .fetch)
    else if (std.mem.eql(u8, name, "package") and std.mem.eql(u8, option, "--locked"))
        (if (target != null) .cross_locked else .locked)
    else if (std.mem.eql(u8, name, "package") and std.mem.eql(u8, option, "--frozen"))
        (if (target != null) .cross_frozen else .frozen)
    else {
        std.debug.print("usage: six init NAME | add NAME@VERSION | build [GROUP] | pin FILE [GROUP] | package [--locked|--frozen] [--target PLATFORM] | run TASK [--locked|--frozen] | (lock|update|fetch) [--target PLATFORM] | serve | status | stop\n", .{});
        return 2;
    };
    if (windows and (kind == .status or kind == .stop)) return error.ServerUnavailableOnWindows;
    try enterWorkspace(io, gpa, kind == .status or kind == .stop);
    var request_buffer: [max_group_bytes]u8 = undefined;
    const group = if (task) args[2] else if (pinning) try std.fmt.bufPrint(&request_buffer, "{s}\n{s}", .{ args[2], flag orelse "runtime" }) else target orelse flag orelse if (kind == .build) "runtime" else "";
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    // A starting server holds the lock before it listens, and won't release
    // it until shutdown. Retry both paths instead of blocking on the lock.
    var waiting = false;
    const lock = while (true) {
        if (!windows) {
            if (try request(io, kind, group, &stdout.interface)) |status| return @intCast(@min(@max(status, 0), 255));
        }
        if (kind == .status or kind == .stop) {
            std.debug.print("six: no executor serving {s}\n", .{socket_path});
            return 1;
        }
        if (try lockStore(io)) |lock| break lock;
        if (!waiting) std.debug.print("six: waiting for another executor to release {s}\n", .{lock_path});
        waiting = true;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    };
    defer lock.close(io);
    packages.use_wsl = try windowsActions(env);
    var state: State = .{ .jobs = try jobLimit(env), .plan_arena = std.heap.ArenaAllocator.init(gpa) };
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
        break :blk command(threaded.io(), gpa, args, init.environ) catch |err| {
            std.debug.print("six: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
    };
    if (gpa_state.deinit() == .leak) return 2;
    return code;
}
