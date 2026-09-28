// Throwaway Zig consumer of the pure Roc plan. One Cargo package action runs in bwrap.
const std = @import("std");
const builtin = @import("builtin");

const Task = struct {
    name: []const u8,
    group: []const u8,
    kind: []const u8,
    build: []const u8,
    host: []const u8,
    target: []const u8,
    deps: []const []const u8,
    inputs: []const []const u8,
    feature: []const u8,
    artifact: []const u8,
};

const Plan = struct {
    version: u32,
    tasks: []const Task,
};

const Graph = struct {
    tasks: []const Task,
    states: []u8,
    order: std.ArrayList(usize) = .empty,
    allocator: std.mem.Allocator,

    fn find(self: *const Graph, name: []const u8) ?usize {
        for (self.tasks, 0..) |task, i| {
            if (std.mem.eql(u8, task.name, name)) return i;
        }
        return null;
    }

    fn visit(self: *Graph, i: usize) !void {
        if (self.states[i] == 1) return error.DependencyCycle;
        if (self.states[i] == 2) return;
        self.states[i] = 1;
        for (self.tasks[i].deps) |dep| {
            const index = self.find(dep) orelse return error.UnknownDependency;
            try self.visit(index);
        }
        self.states[i] = 2;
        try self.order.append(self.allocator, i);
    }
};

fn buildPackage(io: std.Io, allocator: std.mem.Allocator, task: Task) !void {
    if (builtin.target.os.tag != .linux or builtin.target.cpu.arch != .x86_64 or
        !std.mem.eql(u8, task.build, "linux-x86_64") or
        !std.mem.eql(u8, task.host, "linux-x86_64") or
        !std.mem.eql(u8, task.target, "linux-x86_64")) return error.UnsupportedPlatform;

    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ task.name, task.build, task.host, task.target, task.feature, task.artifact }) |value| {
        hash.update(value);
        hash.update(&.{0});
    }
    for ([_][]const u8{ "/usr/bin/rustc", "/usr/bin/cargo" }) |tool| {
        const result = try std.process.run(allocator, io, .{ .argv = &.{ tool, "--version" } });
        if (result.term != .exited or result.term.exited != 0) return error.ToolchainUnavailable;
        hash.update(result.stdout);
    }
    for (task.inputs) |input| {
        if (!std.mem.startsWith(u8, input, "demo/") or std.mem.indexOf(u8, input, "..") != null)
            return error.InvalidInputPath;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, input, allocator, .limited(1024 * 1024));
        hash.update(input);
        hash.update(&.{0});
        const length: u64 = @intCast(bytes.len);
        hash.update(std.mem.asBytes(&length));
        hash.update(bytes);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const key = std.fmt.bytesToHex(digest, .lower);
    const store = try std.fmt.allocPrint(allocator, ".out/store/{s}/{s}", .{ key, task.artifact });
    if (std.Io.Dir.cwd().access(io, store, .{})) |_| {
        std.debug.print("cache hit {s}: {s}\n", .{ task.name, store });
        return;
    } else |_| {}

    const target_dir = try std.fmt.allocPrint(allocator, ".out/work/{s}/target", .{key});
    try std.Io.Dir.cwd().createDirPath(io, target_dir);
    const root = try std.process.currentPathAlloc(io, allocator);
    const output = try std.fs.path.join(allocator, &.{ root, target_dir });
    var command: std.ArrayList([]const u8) = .empty;
    try command.appendSlice(allocator, &.{
        "bwrap",     "--die-with-parent", "--unshare-all",
        "--ro-bind", "/usr",              "/usr",
        "--ro-bind", "/lib",              "/lib",
        "--ro-bind", "/lib64",            "/lib64",
        "--proc",    "/proc",             "--dev",
        "/dev",      "--tmpfs",           "/tmp",
        "--dir",     "/work",             "--dir",
        "/work/src",
    });
    for (task.inputs) |input| {
        const source = try std.fs.path.join(allocator, &.{ root, input });
        const destination = try std.fmt.allocPrint(allocator, "/work/{s}", .{input["demo/".len..]});
        try command.appendSlice(allocator, &.{ "--ro-bind", source, destination });
    }
    try command.appendSlice(allocator, &.{
        "--bind",    output,             "/out",          "--chdir",  "/work",          "--clearenv",
        "--setenv",  "HOME",             "/tmp",          "--setenv", "CARGO_HOME",     "/tmp/cargo",
        "--setenv",  "CARGO_TARGET_DIR", "/out",          "--setenv", "RUSTFLAGS",      "-C linker=gcc",
        "--setenv",  "PATH",             "/usr/bin:/bin", "--",       "/usr/bin/cargo", "build",
        "--offline", "--locked",         "--release",
    });
    if (task.feature.len > 0) try command.appendSlice(allocator, &.{ "--features", task.feature });
    std.debug.print("building {s} (network off, declared workspace files only)\n", .{task.name});
    var child = try std.process.spawn(io, .{ .argv = command.items });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.BuildFailed;
    const built = try std.fmt.allocPrint(allocator, "{s}/release/{s}", .{ target_dir, task.artifact });
    try std.Io.Dir.cwd().copyFile(built, std.Io.Dir.cwd(), store, io, .{ .make_path = true });
    std.debug.print("artifact {s}: {s}\n", .{ task.name, store });
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 3) {
        std.debug.print("usage: engine PLAN.json [runtime|docs|test|probe]\n", .{});
        return error.InvalidArguments;
    }
    const group = if (args.len == 3) args[2] else "runtime";
    if (!std.mem.eql(u8, group, "runtime") and !std.mem.eql(u8, group, "docs") and !std.mem.eql(u8, group, "test") and !std.mem.eql(u8, group, "probe"))
        return error.UnknownGroup;

    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(1024 * 1024));
    const parsed = try std.json.parseFromSlice(Plan, allocator, data, .{});
    const plan = parsed.value;
    if (plan.version != 1) return error.UnsupportedPlanVersion;

    var graph = Graph{
        .tasks = plan.tasks,
        .states = try allocator.alloc(u8, plan.tasks.len),
        .allocator = allocator,
    };
    @memset(graph.states, 0);

    // Only roots in the selected group enter this plan. Their transitive
    // prerequisites enter regardless of group (e.g. docs needs the server).
    for (plan.tasks, 0..) |task, i| {
        if (std.mem.eql(u8, task.group, group)) try graph.visit(i);
    }

    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &output.interface;
    try w.print("Selected group: {s}\nDependency order (CI candidate):\n", .{group});
    for (graph.order.items) |i| {
        const task = plan.tasks[i];
        try w.print("  {s} [{s}:{s}] build={s} host={s} target={s}", .{
            task.name, task.group, task.kind, task.build, task.host, task.target,
        });
        if (task.deps.len > 0) {
            try w.writeAll(" after ");
            for (task.deps, 0..) |dep, j| {
                if (j > 0) try w.writeAll(", ");
                try w.writeAll(dep);
            }
        }
        try w.writeAll("\n");
    }
    try w.flush();
    for (graph.order.items) |i| {
        const task = plan.tasks[i];
        if (std.mem.eql(u8, task.kind, "package")) try buildPackage(init.io, allocator, task);
    }
}
