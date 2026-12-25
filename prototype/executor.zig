// The six executor and command-line entry point. Like Zig's maker process, it
// owns the configurer: each build compiles plan.roc into `.out/six-configure`,
// runs it, and reads the plan that it writes. `six serve` keeps one
// executor alive across builds; `six build` without a server runs one
// executor for that build. Either way, only an executor holding
// `.out/executor.lock` writes the workspace's `.out`. All workspaces share the
// store in the user cache, which has locks of its own.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const linux = std.os.linux;
const cleanup = @import("cleanup.zig");
const engine = @import("engine.zig");
const events = @import("events.zig");
const View = @import("view.zig").View;
const Live = @import("live.zig").Live;
const Report = @import("report.zig").Report;
const prebuilt = @import("prebuilt.zig");
const remote = @import("remote.zig");

const arm = @import("builtin").cpu.arch == .aarch64;
/// Whether a Windows host builds plans in WSL2, which `SIX_WINDOWS_ACTIONS` sets.
var use_wsl = false;

const socket_path = ".out/executor.sock";
const lock_path = ".out/executor.lock";
const configurer_path = engine.configurer_path;
const configure_log_path = ".out/configure.log";
const plan_path = ".out/plan.json";
const magic = "SXR";
const version = "9";
const max_group_bytes = 4096;
const max_plan_bytes = 16 * 1024 * 1024;

/// Request: magic, ASCII version, kind, options, u32 group length, group. Response: frames of tag +
/// u32 length + bytes: 'L' log text or 'V' an event as JSON, then one 'E' frame with the i32 status.
const Kind = enum(u8) {
    build = 'B',
    status = 'S',
    stop = 'Q',
    lock = 'H',
    // Its group is the directory to write, a newline and the group to build.
    @"export" = 'X',
    list = 'T',
    // Its group is an event, such as `on:push main`.
    ci = 'C',
};

const Options = packed struct(u8) {
    /// Send the whole log instead of events.
    verbose: bool = false,
    fail_fast: bool = false,
    /// Leave `result` as it is.
    no_link: bool = false,
    target: engine.Target = .@"x64-linux",
    _: u3 = 0,
};

/// Shows events to whoever started the build.
const Screen = struct {
    json: bool,
    out: *std.Io.Writer,
    view: View,
    report: Report,

    fn send(context: *anyopaque, timed: events.Timed) std.Io.Writer.Error!void {
        const self: *Screen = @ptrCast(@alignCast(context));
        self.report.handle(timed) catch return error.WriteFailed;
        if (!self.json) return self.view.handle(timed);
        try std.json.Stringify.value(timed, .{}, self.out);
        try self.out.writeByte('\n');
        try self.out.flush();
    }

    /// Takes an event from a server.
    fn receive(self: *Screen, gpa: std.mem.Allocator, bytes: []const u8) !void {
        if (self.json) {
            try self.out.print("{s}\n", .{bytes});
            try self.out.flush();
            if (!self.report.wanted()) return;
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const timed = try events.Timed.parse(arena.allocator(), bytes) orelse return;
        try self.report.handle(timed);
        if (!self.json) try self.view.handle(timed);
    }
};

/// Sends one request to a server and shows its answer. Returns null when no
/// server accepts connections (absent or stale socket).
fn request(io: std.Io, gpa: std.mem.Allocator, kind: Kind, options: Options, group: []const u8, screen: *Screen) !?i32 {
    if (group.len > max_group_bytes) return error.BadRequest;
    const address = try std.Io.net.UnixAddress.init(socket_path);
    const stream = address.connect(io) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return null,
        else => return err,
    };
    defer stream.close(io);
    var write_buffer: [10 + max_group_bytes]u8 = undefined;
    var w = std.Io.Writer.fixed(&write_buffer);
    try w.writeAll(magic ++ version);
    try w.writeByte(@backingInt(kind));
    try w.writeByte(@bitCast(options));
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
                r.streamExact(screen.out, length) catch return error.ExecutorDisconnected;
                try screen.out.flush();
            },
            'V' => {
                const bytes = r.readAlloc(gpa, length) catch |err| return if (err == error.OutOfMemory) err else error.ExecutorDisconnected;
                defer gpa.free(bytes);
                try screen.receive(gpa, bytes);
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

/// Sink that frames text and events for one client. A vanished client must not abort
/// the build, so send failures only stop forwarding.
const FrameWriter = struct {
    io: std.Io,
    fd: i32,
    interface: std.Io.Writer,
    /// Scratch space for an event.
    json: std.Io.Writer.Allocating,
    gone: bool = false,

    fn event(context: *anyopaque, timed: events.Timed) std.Io.Writer.Error!void {
        const self: *FrameWriter = @ptrCast(@alignCast(context));
        self.json.clearRetainingCapacity();
        try std.json.Stringify.value(timed, .{}, &self.json.writer);
        self.send('V', self.json.written(), "");
    }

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
    downloads: usize,
    plan_arena: std.heap.ArenaAllocator,
    plan: ?engine.Plan = null,
    generation: u32 = 0,
    requests: u32 = 0,
    rejected: u32 = 0,
    failed: u32 = 0,
    totals: engine.Stats = .{},
    /// The file that a remote build lists its final outputs in.
    results: ?[]const u8 = null,
    /// Whether tools may reuse what their last runs left.
    resumes: bool = false,
};

fn forwardLog(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer) !void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, configure_log_path, allocator, .limited(1024 * 1024)) catch |err|
        return log.print("(configure log unavailable: {s})\n", .{@errorName(err)});
    try log.writeAll(bytes);
}

fn succeeded(term: std.process.Child.Term) bool {
    return term == .exited and term.exited == 0;
}

/// The platform path in plan.roc's header, or null for a header in any other
/// form than Roc's `app [plan] { pf: platform "PATH", name: "PACKAGE" }`. Roc
/// itself refuses a package whose platform differs from the app's. Sets
/// `foreign` to a package that lies outside the workspace, if there is one.
fn planPlatform(source: []const u8, foreign: *?[]const u8) ?[]const u8 {
    var rest = source;
    if (!std.mem.eql(u8, headerToken(&rest), "app")) return null;
    if (!std.mem.eql(u8, headerToken(&rest), "[")) return null;
    while (true) {
        const token = headerToken(&rest);
        if (std.mem.eql(u8, token, "]")) break;
        if (!std.mem.eql(u8, token, ",") and !isName(token)) return null;
    }
    if (!std.mem.eql(u8, headerToken(&rest), "{")) return null;
    var platform: ?[]const u8 = null;
    while (true) {
        const name = headerToken(&rest);
        if (std.mem.eql(u8, name, "}")) return platform;
        if (!isName(name) or !std.mem.eql(u8, headerToken(&rest), ":")) return null;
        var value = headerToken(&rest);
        const names_platform = std.mem.eql(u8, value, "platform");
        if (names_platform) value = headerToken(&rest);
        if (value.len < 2 or value[0] != '"') return null;
        if (names_platform) {
            if (platform != null) return null;
            platform = value[1 .. value.len - 1];
        } else if (leaves(value[1 .. value.len - 1])) foreign.* = value[1 .. value.len - 1];
        const end = headerToken(&rest);
        if (std.mem.eql(u8, end, "}")) return platform;
        if (!std.mem.eql(u8, end, ",")) return null;
    }
}

/// Whether a package is a URL or a path that leads out of the workspace.
fn leaves(package: []const u8) bool {
    if (std.fs.path.isAbsolute(package) or std.mem.find(u8, package, "://") != null) return true;
    var depth: usize = 0;
    var parts = std.mem.tokenizeAny(u8, package, if (windows) "/\\" else "/");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (!std.mem.eql(u8, part, "..")) {
            depth += 1;
        } else if (depth == 0) return true else depth -= 1;
    }
    return false;
}

fn isName(token: []const u8) bool {
    return token.len > 0 and (std.ascii.isAlphanumeric(token[0]) or token[0] == '_');
}

/// Takes the next name, plain string or punctuation mark, skipping comments.
/// Empty at the end, and for a string with an escape or a line break.
fn headerToken(rest: *[]const u8) []const u8 {
    while (true) {
        rest.* = std.mem.trimStart(u8, rest.*, " \t\r\n");
        if (!std.mem.startsWith(u8, rest.*, "#")) break;
        rest.* = rest.*[std.mem.findScalar(u8, rest.*, '\n') orelse rest.len ..];
    }
    const text = rest.*;
    if (text.len == 0) return "";
    var len: usize = 1;
    if (text[0] == '"') {
        len = 1 + (std.mem.findAny(u8, text[1..], "\"\\\n") orelse return "");
        if (text[len] != '"') return "";
        len += 1;
    } else if (isName(text)) {
        while (len < text.len and (isName(text[len..]) or text[len] == '!')) len += 1;
    }
    rest.* = text[len..];
    return text[0..len];
}

const platform_files = .{ "main.roc", "Build.roc", "Cargo.roc", "Ci.roc", "Elm.roc", "Host.roc", "Node.roc", "NodeReleases.roc", "Oils.roc", "Package.roc", "Plan.roc", "Pnpm.roc", "Pub.roc", "PubGrub.roc", "Zig.roc", "libc.zig" };
const musl = if (arm) "arm64musl" else "x64musl";
const host_library = @embedFile("platform/targets/" ++ musl ++ "/libhost.a");

/// Checks that `platform` is this executor's own platform, for the plan in
/// Six's checkout. Returns the directory of the pinned compiler. Both CPU
/// variants count, since the self-build consumes both.
fn checkoutPlatform(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer) ![]const u8 {
    const lock = @embedFile("bootstrap.lock");
    const tools = try std.fmt.allocPrint(a, "{s}/root", .{try engine.toolchainPath(a, lock)});
    try expectOwn(io, a, log, "bootstrap.lock", lock);
    // run.sh did this here, but not where a remote build runs.
    try engine.provision(io, a, log, "bootstrap.lock");
    inline for (platform_files) |name| try expectOwn(io, a, log, "platform/" ++ name, @embedFile("platform/" ++ name));
    for ([_][]const u8{ "x64musl", "x64v1musl" }) |target| {
        try expectOwn(io, a, log, try std.fmt.allocPrint(a, "platform/targets/{s}/libhost.a", .{target}), host_library);
        for ([_][]const u8{ "rcrt1.o", "libc.a" }) |name| {
            const pinned = std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/targets/x64musl/{s}", .{ tools, name }), a, .limited(16 * 1024 * 1024)) catch "";
            try expectOwn(io, a, log, try std.fmt.allocPrint(a, "platform/targets/{s}/{s}", .{ target, name }), pinned);
        }
    }
    return tools;
}

fn expectOwn(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, path: []const u8, own: []const u8) !void {
    const found = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch "";
    if (own.len > 0 and std.mem.eql(u8, found, own)) return;
    try log.print("{s} is not the one this six was built with, so it will not run plan.roc. In Six's own checkout, stop the server and run bash run.sh.\n", .{path});
    return error.IncompleteInstall;
}

/// Writes Six's Roc platform to `.out/platform`, for each plan.roc that names
/// `.out/platform/main.roc`: those outside this checkout, and those of other
/// projects whose packages a plan uses. Each build replaces whatever
/// is there, so an altered copy never runs. Returns the directory of the
/// pinned compiler, which for a Linux lock on Windows is relative to the WSL
/// user's cache.
fn installPlatform(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    if (windows and arm and !use_wsl) {
        try log.writeAll("Roc has no compiler for ARM64 Windows; set SIX_WINDOWS_ACTIONS=wsl to run this plan in WSL2\n");
        return error.UnsupportedRocHost;
    }
    // The repository's own locks cannot choose the Roc that compiles its plan.
    const lock = if (windows and !use_wsl) @embedFile("windows-roc-x86_64.lock") else if (arm) @embedFile("bootstrap-aarch64.lock") else @embedFile("bootstrap.lock");
    try engine.provision(io, a, log, try engine.keepLock(io, a, "roc", lock));
    const tools = try std.fmt.allocPrint(a, "{s}/root", .{try engine.toolchainPath(a, lock)});
    try cwd.deleteTree(io, engine.platform_path);
    inline for (if (arm) .{"arm64musl"} else .{ "x64musl", "x64v1musl" }) |target| {
        const dir = engine.platform_path ++ "/targets/" ++ target;
        try cwd.createDirPath(io, dir);
        // On Windows, `wsl_configure` links these from the toolchain in WSL.
        if (!windows) for ([_][]const u8{ "rcrt1.o", "libc.a" }) |name|
            try cwd.copyFile(try std.fmt.allocPrint(a, "{s}/targets/{s}/{s}", .{ tools, musl, name }), cwd, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }), io, .{});
        try cwd.writeFile(io, .{ .sub_path = dir ++ "/libhost.a", .data = host_library });
    }
    if (windows and !arm) {
        const dir = engine.platform_path ++ "/targets/x64mingw";
        try cwd.createDirPath(io, dir);
        inline for (windows_libraries) |name| try cwd.writeFile(io, .{ .sub_path = dir ++ "/" ++ name, .data = @embedFile("platform/targets/x64mingw/" ++ name) });
    }
    inline for (platform_files) |name| try cwd.writeFile(io, .{ .sub_path = engine.platform_path ++ "/" ++ name, .data = @embedFile("platform/" ++ name) });
    return tools;
}

const windows_libraries = .{ "host.lib", "kernel32.lib", "ntdll.lib" };

/// Compiles and runs the configurer in WSL, where its choices also run.
const wsl_configure =
    \\set -e
    \\cache="${XDG_CACHE_HOME:-$HOME/.cache}/six"
    \\tools="$cache/$1"
    \\exec 9>>"$cache/lock"
    \\flock -s 9
    \\touch -c "$tools/../.complete"
    \\for target in .out/platform/targets/*musl; do
    \\  case $target in *arm64*) from=arm64musl ;; *) from=x64musl ;; esac
    \\  cp -- "$tools/targets/$from/rcrt1.o" "$tools/targets/$from/libc.a" "$target/"
    \\done
    \\mkdir -p .out/roc-cache
    \\sandboxed() {
    \\  /usr/bin/bwrap --die-with-parent --unshare-all --ro-bind "$tools" / --proc /proc --dev /dev --tmpfs /tmp \
    \\    --ro-bind "$PWD" /tmp/work --bind "$PWD/.out" /tmp/work/.out --chdir /tmp/work \
    \\    --clearenv --setenv ROC_CACHE_DIR /tmp/work/.out/roc-cache -- "$@" 9>&-
    \\}
    \\sandboxed /roc build plan.roc --opt=dev "--output=$2"
    \\sandboxed "$2" "$3" "$4"
;

/// Compiles plan.roc into the configurer, runs it, and decodes the plan it
/// writes. Both run in a sandbox that sees only the workspace and can write only
/// to `.out`, since a Roc file import can follow `..` or a link anywhere. Roc's
/// cache is the workspace's own, so no repository can fill another's. Windows
/// itself has no sandbox.
fn configure(io: std.Io, allocator: std.mem.Allocator, target: engine.Target, log: *std.Io.Writer) ![]engine.Task {
    const cwd = std.Io.Dir.cwd();
    // Configuring runs the platform's host code, so only Six's own platform may
    // take part.
    var foreign: ?[]const u8 = null;
    const platform = planPlatform(try cwd.readFileAlloc(io, "plan.roc", allocator, .limited(max_plan_bytes)), &foreign) orelse "";
    if (foreign) |package| {
        try log.print("plan.roc uses the Roc package {s}, which is outside the workspace. Six compiles a plan without a network or other files, so copy the package into the workspace.\n", .{package});
        return error.ForeignPackage;
    }
    const tools = if (std.mem.eql(u8, platform, engine.platform_path ++ "/main.roc"))
        try installPlatform(io, allocator, log)
    else if (std.mem.eql(u8, platform, "platform/main.roc")) blk: {
        // This checkout's own plan needs what run.sh installs on x86-64 Linux.
        if (windows or arm) return error.UnsupportedRocHost;
        const tools = try checkoutPlatform(io, allocator, log);
        // Other projects' plans need the installed one.
        _ = try installPlatform(io, allocator, log);
        break :blk tools;
    } else {
        try log.writeAll("plan.roc must start with Six's own platform, because Six runs a platform's own code:\napp [plan] { pf: platform \".out/platform/main.roc\", roc: \"0.1.0\" }\n");
        return error.ForeignPlatform;
    };
    // The default, --opt=speed, spends seconds optimizing milliseconds of work.
    const compile = [_][]const u8{ if (windows) try std.fmt.allocPrint(allocator, "{s}/roc.exe", .{tools}) else "/roc", "build", "plan.roc", "--opt=dev", "--output=" ++ configurer_path };
    const commands: []const []const []const u8 = if (windows and use_wsl) &.{&.{
        try engine.systemTool(allocator, "wsl"), "--cd",          try std.process.currentPathAlloc(io, allocator), "--exec",
        "/bin/sh",                               "-c",            wsl_configure,                                   "six",
        tools,                                   configurer_path, plan_path,                                       @tagName(target),
    }} else if (windows) &.{ &(compile ++ .{"--target=x64mingw"}), &.{ configurer_path, plan_path, @tagName(target) } } else blk: {
        const root = try std.process.currentPathAlloc(io, allocator);
        const sandbox = [_][]const u8{
            "bwrap",     "--die-with-parent", "--unshare-all", "--ro-bind", tools,                                               "/",
            "--proc",    "/proc",             "--dev",         "/dev",      "--tmpfs",                                           "/tmp",
            "--ro-bind", root,                "/tmp/work",     "--bind",    try std.fs.path.join(allocator, &.{ root, ".out" }), "/tmp/work/.out",
            "--chdir",   "/tmp/work",         "--clearenv",    "--setenv",  "ROC_CACHE_DIR",                                     "/tmp/work/.out/roc-cache",
            "--",
        };
        break :blk try allocator.dupe([]const []const u8, &.{
            try std.mem.concat(allocator, []const u8, &.{ &sandbox, &compile }),
            try std.mem.concat(allocator, []const u8, &.{ &sandbox, &.{ configurer_path, plan_path, @tagName(target) } }),
        });
    };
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
                if (windows and use_wsl and err == error.FileNotFound) return error.WslUnavailable;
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
fn replace(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, target: engine.Target, log: *std.Io.Writer) !void {
    var next = std.heap.ArenaAllocator.init(gpa);
    var keep = false;
    defer if (!keep) next.deinit();
    const allocator = next.allocator();
    const plan = blk: {
        const tasks = configure(io, allocator, target, log) catch |err| break :blk err;
        engine.unlock(io, allocator, tasks) catch |err| break :blk err;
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

/// What a request without `verbose` gets in place of the log.
const Quiet = struct {
    out: *std.Io.Writer,
    /// The log, for a failure to show.
    detail: *std.Io.Writer.Allocating,
    /// A list of groups has no events.
    sink: ?events.Sink,

    fn notice(self: Quiet, a: std.mem.Allocator, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.sink) |sink| try sink.emit(.{ .notice = .{ .text = try events.clean(a, text) } }) else try self.out.writeAll(text);
    }
};

fn run(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, kind: Kind, options: Options, group: []const u8, log: *std.Io.Writer, quiet: ?Quiet, done: *events.Done) !void {
    const pid = if (windows) 0 else linux.getpid();
    switch (kind) {
        .status => return log.print("executor pid {d}: generation {d}, {d} tasks, {d} requests, {d} rejected plans, {d} failed builds, {d} cache hits, {d} actions run, job limit {d}, download limit {d}\n", .{
            pid,               state.generation,    if (state.plan) |plan| plan.tasks.len else 0,
            state.requests,    state.rejected,      state.failed,
            state.totals.hits, state.totals.misses, state.jobs,
            state.downloads,
        }),
        .stop => return log.print("executor pid {d}: stopping\n", .{pid}),
        .build, .ci, .lock, .list, .@"export" => {
            try engine.loadTracked(io, scratch);
            if (quiet) |q| {
                var text: std.Io.Writer.Allocating = .init(scratch);
                const claimed = engine.claimOutput(io, scratch, &text.writer);
                try q.notice(scratch, text.written());
                try claimed;
            } else try engine.claimOutput(io, scratch, log);
            try replace(io, gpa, scratch, state, options.target, log);
            if (quiet) |q| {
                // Roc's warnings matter to whoever wrote the plan.
                const roc = std.Io.Dir.cwd().readFileAlloc(io, configure_log_path, scratch, .limited(1024 * 1024)) catch "";
                if (std.mem.find(u8, roc, "warning") != null and std.mem.find(u8, roc, " and 0 warnings") == null) try q.notice(scratch, roc);
                if (kind == .list) return engine.list(scratch, q.out, &state.plan.?);
            }
            if (kind == .ci) for (state.plan.?.tasks) |task| {
                if (std.mem.eql(u8, task.group, group)) break;
            } else {
                const text = try std.fmt.allocPrint(scratch, "No workflow runs on {s}.\n", .{group[engine.event_prefix.len..]});
                return if (quiet) |q| q.notice(scratch, text) else log.writeAll(text);
            };
            try log.print("executor pid {d}: building generation {d}\n", .{ pid, state.generation });
        },
    }
    var stats: engine.Stats = .{};
    defer {
        state.totals.hits += stats.hits;
        state.totals.misses += stats.misses;
        done.ran = stats.misses;
        done.cached = stats.hits;
    }
    errdefer state.failed += 1;
    const first, const rest = std.mem.cutScalar(u8, group, '\n') orelse .{ group, "" };
    if (kind == .build or kind == .ci) {
        // After the group come the packages that may compile.
        var names = std.mem.tokenizeScalar(u8, rest, '\n');
        var compile: std.ArrayList([]const u8) = .empty;
        while (names.next()) |name| try compile.append(scratch, name);
        var report: ?engine.Report = null;
        if (quiet) |q| {
            report = .{ .sink = q.sink.?, .detail = q.detail };
            try q.sink.?.emit(.{ .ready = .{ .jobs = state.jobs, .downloads = state.downloads } });
        }
        const outcome = try engine.build(io, scratch, log, &stats, &state.plan.?, first, report, .{ .outputs = kind != .ci, .jobs = state.jobs, .downloads = state.downloads, .fail_fast = options.fail_fast, .compile = compile.items, .remote = state.results != null, .resumes = state.resumes });
        done.results = outcome.results;
        if (state.results) |file| try remote.list(io, scratch, file, outcome);
        // `result` is for people, who start builds and not events.
        if (kind == .ci or options.no_link) return;
        var text: std.Io.Writer.Allocating = .init(scratch);
        done.links = try engine.linkResult(io, scratch, &text.writer, outcome.outputs);
        if (quiet) |q| return q.notice(scratch, text.written());
        try log.writeAll(text.written());
        for (done.links) |link| try log.print("linked {s}\n", .{link.path});
        return;
    }
    if (kind == .lock) {
        _ = try engine.build(io, scratch, log, &stats, &state.plan.?, first, null, .{ .jobs = state.jobs, .downloads = state.downloads, .locking = true });
        return;
    }
    if (rest.len == 0) return error.BadRequest;
    _ = try engine.build(io, scratch, log, &stats, &state.plan.?, rest, null, .{ .jobs = state.jobs, .downloads = state.downloads, .snapshot = first });
}

/// The status of a build that stopped until the user answers an offer.
const unanswered = 3;

/// Runs one request against `state`, logging errors; returns the exit status.
fn runLogged(io: std.Io, gpa: std.mem.Allocator, state: *State, kind: Kind, options: Options, group: []const u8, log: *std.Io.Writer, target: events.Sink) i32 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    state.requests += 1;
    var code: i32 = 0;
    var detail: std.Io.Writer.Allocating = .init(gpa);
    defer detail.deinit();
    const sink = if (options.verbose or kind == .list) null else target;
    const quiet: ?Quiet = if (options.verbose) null else .{ .out = log, .detail = &detail, .sink = sink };
    var done: events.Done = .{};
    if (sink) |s| s.emit(.{ .begin = .{ .group = group[0 .. std.mem.findScalar(u8, group, '\n') orelse group.len] } }) catch {};
    held(io, gpa, arena.allocator(), state, kind, options, group, if (options.verbose) log else &detail.writer, quiet, &done) catch |err| {
        if (sink == null) {
            log.writeAll(detail.written()) catch {};
            log.print("six: {s}\n", .{@errorName(err)}) catch {};
        }
        done.@"error" = @errorName(err);
        if (detail.written().len > 0) done.detail = events.clean(arena.allocator(), detail.written()) catch null;
        code = if (err == error.Unanswered) unanswered else 1;
    };
    if (kind != .status and kind != .stop and kind != .list) cleanUp(io, arena.allocator(), log, quiet);
    if (sink) |s| s.emit(.{ .done = done }) catch {};
    log.flush() catch {};
    return code;
}

/// Runs a request, during which nothing cleans up the user cache.
fn held(io: std.Io, gpa: std.mem.Allocator, scratch: std.mem.Allocator, state: *State, kind: Kind, options: Options, group: []const u8, log: *std.Io.Writer, quiet: ?Quiet, done: *events.Done) !void {
    if (kind == .status or kind == .stop) return run(io, gpa, scratch, state, kind, options, group, log, quiet, done);
    const lock = try cleanup.hold(io, scratch);
    defer lock.close(io);
    return run(io, gpa, scratch, state, kind, options, group, log, quiet, done);
}

/// What Windows builds leave in the cache of the WSL user: toolchains, and trees
/// that actions mount. Six in WSL cleans up the same cache by the same rules.
const wsl_cleanup =
    \\cd "${XDG_CACHE_HOME:-$HOME/.cache}/six" && exec 9>>lock && flock -xn 9 || exit 0
    \\drop() { test -z "$(find "$1" -maxdepth 0 -mtime +29)" || { chmod -R u+rwX "$2" && rm -rf -- "$2"; }; }
    \\for tree in trees/*; do test ! -d "$tree" || drop "$tree" "$tree"; done
    \\for mark in .out/toolchains/*/.complete; do test ! -f "$mark" || drop "$mark" "${mark%/.complete}"; done
;

fn cleanUpWsl(io: std.Io, a: std.mem.Allocator) void {
    const wsl = engine.systemTool(a, "wsl") catch return;
    var child = engine.spawn(io, .{ .argv = &.{ wsl, "--exec", "/bin/sh", "-c", wsl_cleanup }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
    _ = child.wait(io) catch return;
}

/// A build has its result whether or not this works.
fn cleanUp(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, quiet: ?Quiet) void {
    var text: std.Io.Writer.Allocating = .init(a);
    if (cleanup.run(io, a, &text.writer)) |ran| {
        if (ran and windows and use_wsl) cleanUpWsl(io, a);
    } else |err| text.writer.print("Six could not clean up its cache: {s}\n", .{@errorName(err)}) catch {};
    if (quiet) |q| q.notice(a, text.written()) catch {} else log.writeAll(text.written()) catch {};
}

/// Serves one connection. Returns true when the client asked to stop.
fn handle(io: std.Io, gpa: std.mem.Allocator, state: *State, stream: std.Io.net.Stream) !bool {
    var log_buffer: [4096]u8 = undefined;
    var frames: FrameWriter = .{
        .io = io,
        .fd = stream.socket.handle,
        .interface = .{ .vtable = &.{ .drain = FrameWriter.drain }, .buffer = &log_buffer },
        .json = .init(gpa),
    };
    defer frames.json.deinit();
    const input = Transfer.start(io, stream.socket.handle);
    var prefix: [4]u8 = undefined;
    try input.all(.receive, &prefix);
    if (!std.mem.startsWith(u8, &prefix, magic)) return error.BadRequest;
    if (prefix[3] != version[0]) {
        frames.send('L', "six: unsupported protocol version; expected " ++ magic ++ version ++ "\n", "");
        frames.finish(1);
        return error.UnsupportedProtocolVersion;
    }
    var header: [6]u8 = undefined;
    try input.all(.receive, &header);
    const kind = std.enums.fromInt(Kind, header[0]) orelse return error.BadRequest;
    const group_length = std.mem.readInt(u32, header[2..], .little);
    var group_buffer: [max_group_bytes]u8 = undefined;
    if (group_length > group_buffer.len) return error.BadRequest;
    const group = group_buffer[0..group_length];
    try input.all(.receive, group);
    const code = runLogged(io, gpa, state, kind, @bitCast(header[1]), group, &frames.interface, .{ .io = io, .start = .now(io, .awake), .context = &frames, .send = FrameWriter.event });
    frames.finish(code);
    std.debug.print("six: {s} request{s}{s} -> {d}\n", .{
        @tagName(kind), if (group.len > 0) " " else "", group, code,
    });
    return kind == .stop;
}

extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, creation: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) *anyopaque;

fn lockWorkspace(io: std.Io) !?std.Io.File {
    var text: [256]u8 = undefined;
    var log = std.Io.Writer.fixed(&text);
    engine.refuseLinks(io, &log) catch |err| {
        std.debug.print("{s}", .{log.buffered()});
        return err;
    };
    try std.Io.Dir.cwd().createDirPath(io, ".out");
    if (windows) {
        // OPEN_ALWAYS, for writing, while others may only read: `refuseLinks` does.
        // Closing the handle releases the lock.
        const lock_handle = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral(lock_path), 0x40000000, 1, null, 4, 0, null);
        if (lock_handle == std.os.windows.INVALID_HANDLE_VALUE) {
            if (std.os.windows.GetLastError() == .SHARING_VIOLATION) return null;
            return error.WorkspaceLockFailed;
        }
        return .{ .handle = lock_handle, .flags = .{ .nonblocking = false } };
    }
    const file = try std.Io.Dir.cwd().createFile(io, lock_path, .{ .truncate = false });
    errdefer file.close(io);
    if (try file.tryLock(io, .exclusive)) return file;
    file.close(io);
    return null;
}

fn serve(io: std.Io, gpa: std.mem.Allocator, env: std.process.Environ) !void {
    const jobs = try jobLimit(env);
    const downloads = try downloadLimit(env);
    // The kernel releases the lock if this process dies, however it dies.
    const lock = try lockWorkspace(io) orelse return error.ExecutorAlreadyRunning;
    defer lock.close(io);
    try engine.openCache(io, std.heap.page_allocator, env);
    // Holding the lock means any socket file is stale.
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var server = blk: {
        // Restrict the socket from bind onward, then restore the umask before
        // any builds or subprocesses run.
        const old = linux.syscall1(.umask, 0o177);
        defer _ = linux.syscall1(.umask, old);
        break :blk try address.listen(io, .{});
    };
    defer {
        server.deinit(io);
        std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    }
    var state: State = .{ .jobs = jobs, .downloads = downloads, .plan_arena = std.heap.ArenaAllocator.init(gpa), .resumes = mayResume(env) };
    defer state.plan_arena.deinit();
    std.debug.print("six: executor pid {d} serving {s}\n", .{ linux.getpid(), socket_path });
    // One request at a time: they share `.out` and the plan.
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
    return (limit(env, "SIX_JOBS") catch return error.InvalidJobLimit) orelse @min(8, std.Thread.getCpuCount() catch 1);
}

fn downloadLimit(env: std.process.Environ) !usize {
    return (limit(env, "SIX_DOWNLOADS") catch return error.InvalidDownloadLimit) orelse 16;
}

/// The number in an environment variable, or null if it is not set.
fn limit(env: std.process.Environ, comptime name: []const u8) !?usize {
    const value = env.getAlloc(std.heap.page_allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => return err,
    };
    defer std.heap.page_allocator.free(value);
    const count = try std.fmt.parseUnsigned(usize, value, 10);
    if (count == 0 or count > 256) return error.OutOfRange;
    return count;
}

/// `SIX_WINDOWS_ACTIONS` picks where a Windows host builds plans: `native`, the
/// default, or `wsl`, in bubblewrap under WSL2.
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

/// Whether the CI host takes GitHub's workflow commands, as Gitea and Forgejo also do.
fn isActions(env: std.process.Environ, a: std.mem.Allocator) !bool {
    return std.mem.eql(u8, try variable(env, a, "GITHUB_ACTIONS") orelse "", "true");
}

/// An environment variable, or null if it is empty or not set.
fn variable(env: std.process.Environ, a: std.mem.Allocator, comptime name: []const u8) !?[]const u8 {
    const value = env.getAlloc(a, name) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => return err,
    };
    return if (value.len > 0) value else null;
}

/// Whether tools may reuse what their last runs left. A result can then depend on
/// earlier builds, so it is only for a person's own: not in CI, whose services set
/// `CI`, nor where a cache server passes results on.
fn mayResume(env: std.process.Environ) bool {
    if (windows or prebuilt.server.len > 0) return false;
    const ci = env.getPosix("CI") orelse "";
    return ci.len == 0 or std.mem.eql(u8, ci, "false");
}

/// Whether to draw a build as it runs. Windows consoles rarely show UTF-8.
fn isInteractive(io: std.Io, env: std.process.Environ, file: std.Io.File) !bool {
    if (windows or !try file.supportsAnsiEscapeCodes(io)) return false;
    if (env.getPosix("NO_COLOR")) |value| if (value.len > 0) return false;
    return !std.mem.eql(u8, env.getPosix("TERM") orelse "dumb", "dumb");
}

fn exists(io: std.Io, path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

extern "kernel32" fn SetCurrentDirectoryW(path: [*:0]const u16) callconv(.winapi) i32;

// Resolve once before connecting or taking the lock, while single-threaded.
fn enterWorkspace(io: std.Io, gpa: std.mem.Allocator, control: bool) !void {
    const start = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(start);
    var path: []const u8 = start;
    while (true) {
        if (control and try exists(io, socket_path)) return;
        if (try exists(io, "plan.roc")) return;
        if (try exists(io, ".git")) break;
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

/// Whether `six ci` knows an event. A misspelled one must not pass as an event
/// that no workflow wants.
fn isEvent(name: []const u8, values: []const [:0]const u8) bool {
    if (std.mem.eql(u8, name, "pull_request")) return values.len == 0;
    return values.len == 1 and values[0].len > 0 and (std.mem.eql(u8, name, "push") or std.mem.eql(u8, name, "schedule"));
}

const usage =
    \\usage: six                              list what the plan builds
    \\       six build [GROUP] [OPTIONS]      build a group
    \\       six ci EVENT [OPTIONS]           build what an event starts:
    \\                                        push BRANCH, pull_request or schedule CRON
    \\       six trust | decline PUBLISHER    answer an offer of prebuilt results
    \\       six trust | decline ssh:HOST     reuse all that --remote HOST builds, or not
    \\       six lock [GROUP]                 record in six.lock the hashes that a build lacks
    \\       six export DIR [GROUP]           write prebuilt results to publish
    \\       six serve | status | stop
    \\
    \\options: -v                  print everything
    \\         --target TARGET     build for x64-linux, arm64-linux, x64-windows or
    \\                             arm64-windows, and not for this machine
    \\         --json              print events for other programs
    \\         --junit FILE        write what CI checks came to as JUnit XML
    \\         --fail-fast         start nothing more after a failure
    \\         --no-link           leave the link `result` as it is
    \\         --compile PACKAGE   compile it although its publisher has no result
    \\         --remote HOST       with `build`, run it on another machine over SSH
    \\
;

fn command(io: std.Io, gpa: std.mem.Allocator, args: []const [:0]const u8, env: std.process.Environ) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = if (args.len >= 2) args[1] else "";
    if (std.mem.eql(u8, name, "serve") and args.len == 2) {
        if (windows) return error.ServerUnavailableOnWindows;
        try enterWorkspace(io, gpa, false);
        try prebuilt.openSettings(std.heap.page_allocator, env);
        try prebuilt.openServer(std.heap.page_allocator, env);
        try serve(io, gpa, env);
        return 0;
    }
    if (std.meta.stringToEnum(prebuilt.Answer, name)) |answer| if (args.len == 3) {
        try prebuilt.openSettings(std.heap.page_allocator, env);
        var buffer: [1024]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        defer stdout.interface.flush() catch {};
        try prebuilt.answerCommand(io, a, &stdout.interface, answer, args[2]);
        return 0;
    };
    var kind: Kind = .list;
    var options: Options = .{ .target = .default(use_wsl) };
    var json = false;
    var host: ?[]const u8 = null;
    var junit: ?[]const u8 = null;
    var group: std.ArrayList(u8) = .empty;
    if (std.mem.eql(u8, name, "build") or std.mem.eql(u8, name, "ci") or std.mem.eql(u8, name, "lock")) {
        kind = std.meta.stringToEnum(Kind, name).?;
        var words: std.ArrayList([:0]const u8) = .empty;
        var compile: std.ArrayList(u8) = .empty;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "-v")) {
                options.verbose = true;
            } else if (std.mem.eql(u8, args[i], "--fail-fast")) {
                options.fail_fast = true;
            } else if (std.mem.eql(u8, args[i], "--target") and i + 1 < args.len) {
                i += 1;
                options.target = std.meta.stringToEnum(engine.Target, args[i]) orelse return misuse();
            } else if (std.mem.eql(u8, args[i], "--no-link") and kind == .build) {
                options.no_link = true;
            } else if (std.mem.eql(u8, args[i], "--json")) {
                json = true;
            } else if (kind != .lock and std.mem.eql(u8, args[i], "--junit") and i + 1 < args.len) {
                i += 1;
                // From the user's directory, not the plan's.
                junit = try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(io, a), args[i] });
            } else if (std.mem.eql(u8, args[i], "--compile") and i + 1 < args.len) {
                i += 1;
                try compile.print(a, "\n{s}", .{args[i]});
            } else if (kind == .build and std.mem.eql(u8, args[i], "--remote") and i + 1 < args.len) {
                i += 1;
                host = args[i];
            } else if (std.mem.startsWith(u8, args[i], "-")) {
                return misuse();
            } else try words.append(a, args[i]);
        }
        if (kind == .lock) options.verbose = true else if (json) options.verbose = false;
        if (options.verbose and junit != null) {
            std.debug.print("six: --junit needs the events that -v replaces with the log\n", .{});
            return 2;
        }
        if (kind != .ci) {
            if (words.items.len > 1) return misuse();
            try group.appendSlice(a, if (words.items.len == 1) words.items[0] else "runtime");
        } else {
            if (words.items.len == 0 or !isEvent(words.items[0], words.items[1..])) return misuse();
            try group.print(a, "{s}{s}", .{ engine.event_prefix, words.items[0] });
            if (words.items.len == 2) try group.print(a, " {s}", .{words.items[1]});
        }
        try group.appendSlice(a, compile.items);
    } else if (std.mem.eql(u8, name, "export") and (args.len == 3 or args.len == 4)) {
        kind = .@"export";
        const file = try std.fs.path.resolve(a, &.{ try std.process.currentPathAlloc(io, a), args[2] });
        try group.print(a, "{s}\n{s}", .{ file, if (args.len == 4) args[3] else "runtime" });
        options.verbose = true;
    } else if ((std.mem.eql(u8, name, "status") or std.mem.eql(u8, name, "stop")) and args.len == 2) {
        kind = std.meta.stringToEnum(Kind, name).?;
        options.verbose = true;
    } else if (args.len != 1) return misuse();
    if (windows and (kind == .status or kind == .stop)) return error.ServerUnavailableOnWindows;
    try enterWorkspace(io, gpa, kind == .status or kind == .stop);
    if (kind == .status or kind == .stop or host != null) return perform(io, gpa, kind, options, json, junit, group.items, host, env);
    try prebuilt.openSettings(std.heap.page_allocator, env);
    try prebuilt.openServer(std.heap.page_allocator, env);
    while (true) {
        const code = try perform(io, gpa, kind, options, json, junit, group.items, null, env);
        if (code != unanswered) return code;
        // Only a person can answer an offer, and only at a terminal.
        if (json or !try std.Io.File.stdin().isTty(io) or !try std.Io.File.stdout().isTty(io)) return 1;
        var buffer: [1024]u8 = undefined;
        var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
        if (!try prebuilt.ask(io, a, &stdout.interface)) return 1;
    }
}

fn misuse() u8 {
    std.debug.print(usage, .{});
    return 2;
}

/// Sends a request to the machine `host`, or to the running executor, or else
/// carries it out.
fn perform(io: std.Io, gpa: std.mem.Allocator, kind: Kind, options: Options, json: bool, junit: ?[]const u8, group: []const u8, host: ?[]const u8, env: std.process.Environ) !u8 {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const actions = try isActions(env, a);
    var screen: Screen = .{
        .json = json,
        .out = &stdout.interface,
        .view = .{ .a = a, .out = &stdout.interface, .folds = actions, .colors = actions and try variable(env, a, "NO_COLOR") == null },
        // The server has an environment of its own, so its client writes these.
        .report = .{ .a = a, .junit = junit, .summary = try variable(env, a, "GITHUB_STEP_SUMMARY") },
    };
    try screen.report.start(io);
    if (!json and try isInteractive(io, env, stdout.file)) screen.view.live = .init(a, io, stdout.file, &stdout.interface);
    defer if (screen.view.live) |*live| live.stop();
    const sink: events.Sink = .{ .io = io, .start = .now(io, .awake), .context = &screen, .send = Screen.send };
    if (host) |machine| {
        try prebuilt.openSettings(std.heap.page_allocator, env);
        try engine.openCache(io, std.heap.page_allocator, env);
        const code = try remote.build(io, a, .{ .host = machine, .group = group, .verbose = options.verbose, .fail_fast = options.fail_fast, .no_link = options.no_link, .target = options.target }, &stdout.interface, sink);
        try screen.report.write(io);
        return code;
    }
    // A starting server holds the lock before it listens, and won't release
    // it until shutdown. Retry both paths instead of blocking on the lock.
    var waiting = false;
    const lock = while (true) {
        if (!windows) {
            if (try request(io, gpa, kind, options, group, &screen)) |status| {
                try screen.report.write(io);
                return @intCast(@min(@max(status, 0), 255));
            }
        }
        if (kind == .status or kind == .stop) {
            std.debug.print("six: no executor serving {s}\n", .{socket_path});
            return 1;
        }
        if (try lockWorkspace(io)) |lock| break lock;
        if (!waiting) std.debug.print("six: waiting for another executor to release {s}\n", .{lock_path});
        waiting = true;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    };
    defer lock.close(io);
    use_wsl = try windowsActions(env);
    try engine.openCache(io, std.heap.page_allocator, env);
    const results = env.getAlloc(gpa, "SIX_RESULTS") catch |err| if (err == error.EnvironmentVariableMissing) null else return err;
    defer if (results) |path| gpa.free(path);
    var state: State = .{ .jobs = try jobLimit(env), .downloads = try downloadLimit(env), .plan_arena = std.heap.ArenaAllocator.init(gpa), .results = results, .resumes = results == null and mayResume(env) };
    defer state.plan_arena.deinit();
    const code = runLogged(io, gpa, &state, kind, options, group, &stdout.interface, sink);
    try screen.report.write(io);
    return @intCast(code);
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
