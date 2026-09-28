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
    // Compressed sparse rows: offsets[i]..offsets[i+1] are task i's edge IDs.
    offsets: []u32,
    edges: []u32,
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
        for (self.edges[self.offsets[i]..self.offsets[i + 1]]) |dep| {
            try self.visit(dep);
        }
        self.states[i] = 2;
        try self.order.append(self.allocator, i);
    }
};

fn graphFromPlan(io: std.Io, allocator: std.mem.Allocator, tasks: []const Task, plan_bytes: []const u8) !Graph {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(plan_bytes, &digest, .{});
    const path = ".out/graph.bin";
    // A versioned, pointer-free snapshot: magic, plan digest, counts, offsets,
    // then dependency IDs. It caches analysis, never an action's output.
    const cached = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch null;
    if (cached) |bytes| {
        if (bytes.len >= 44 and std.mem.eql(u8, bytes[0..4], "SXG1") and
            std.mem.eql(u8, bytes[4..36], &digest))
        {
            const node_count = std.mem.readInt(u32, bytes[36..40], .little);
            const edge_count = std.mem.readInt(u32, bytes[40..44], .little);
            const expected = 44 + (@as(usize, node_count) + 1) * 4 + @as(usize, edge_count) * 4;
            if (node_count == tasks.len and bytes.len == expected) {
                const offsets = try allocator.alloc(u32, tasks.len + 1);
                const edges = try allocator.alloc(u32, edge_count);
                for (offsets, 0..) |*offset, i| offset.* = std.mem.readInt(u32, bytes[44 + i * 4 ..][0..4], .little);
                const start = 44 + offsets.len * 4;
                for (edges, 0..) |*edge, i| edge.* = std.mem.readInt(u32, bytes[start + i * 4 ..][0..4], .little);
                var valid = offsets[0] == 0 and offsets[tasks.len] == edge_count;
                for (tasks, 0..) |_, i| valid = valid and offsets[i] <= offsets[i + 1] and offsets[i + 1] <= edge_count;
                for (edges) |edge| valid = valid and edge < tasks.len;
                if (valid) {
                    std.debug.print("graph snapshot hit\n", .{});
                    const states = try allocator.alloc(u8, tasks.len);
                    @memset(states, 0);
                    return .{ .tasks = tasks, .offsets = offsets, .edges = edges, .states = states, .allocator = allocator };
                }
            }
        }
    }

    const offsets = try allocator.alloc(u32, tasks.len + 1);
    var edge_list: std.ArrayList(u32) = .empty;
    for (tasks, 0..) |task, i| {
        offsets[i] = @intCast(edge_list.items.len);
        for (task.deps) |name| {
            var found: ?u32 = null;
            for (tasks, 0..) |candidate, j| {
                if (std.mem.eql(u8, candidate.name, name)) found = @intCast(j);
            }
            try edge_list.append(allocator, found orelse return error.UnknownDependency);
        }
    }
    offsets[tasks.len] = @intCast(edge_list.items.len);
    const edges = edge_list.items;
    const snapshot = try allocator.alloc(u8, 44 + offsets.len * 4 + edges.len * 4);
    @memcpy(snapshot[0..4], "SXG1");
    @memcpy(snapshot[4..36], &digest);
    std.mem.writeInt(u32, snapshot[36..40], @intCast(tasks.len), .little);
    std.mem.writeInt(u32, snapshot[40..44], @intCast(edges.len), .little);
    for (offsets, 0..) |offset, i| std.mem.writeInt(u32, snapshot[44 + i * 4 ..][0..4], offset, .little);
    const start = 44 + offsets.len * 4;
    for (edges, 0..) |edge, i| std.mem.writeInt(u32, snapshot[start + i * 4 ..][0..4], edge, .little);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = snapshot });
    std.debug.print("graph snapshot rebuilt\n", .{});
    const states = try allocator.alloc(u8, tasks.len);
    @memset(states, 0);
    return .{ .tasks = tasks, .offsets = offsets, .edges = edges, .states = states, .allocator = allocator };
}

fn buildPackage(io: std.Io, allocator: std.mem.Allocator, task: Task) !void {
    if (builtin.target.os.tag != .linux or builtin.target.cpu.arch != .x86_64 or
        !std.mem.eql(u8, task.build, "linux-x86_64") or
        !std.mem.eql(u8, task.host, "linux-x86_64") or
        !std.mem.eql(u8, task.target, "linux-x86_64")) return error.UnsupportedPlatform;

    const toolchain = try std.Io.Dir.cwd().readFileAlloc(io, "toolchain.lock", allocator, .limited(256));
    const marker = "@sha256:";
    const marker_pos = std.mem.lastIndexOf(u8, toolchain, marker) orelse return error.InvalidToolchainLock;
    const image_digest = std.mem.trim(u8, toolchain[marker_pos + marker.len ..], "\r\n");
    if (image_digest.len != 64) return error.InvalidToolchainLock;
    const base = try std.fmt.allocPrint(allocator, ".out/toolchains/{s}", .{image_digest});
    const rootfs = try std.fmt.allocPrint(allocator, "{s}/bundle/rootfs", .{base});
    try std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(allocator, "{s}/.complete", .{base}), .{});
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for ([_][]const u8{ task.name, task.build, task.host, task.target, task.feature, task.artifact }) |value| {
        hash.update(value);
        hash.update(&.{0});
    }
    hash.update(toolchain);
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
    const image = try std.fs.path.join(allocator, &.{ root, rootfs });
    var command: std.ArrayList([]const u8) = .empty;
    try command.appendSlice(allocator, &.{
        "bwrap",         "--die-with-parent", "--unshare-all",
        "--ro-bind",     image,               "/",
        "--proc",        "/proc",             "--dev",
        "/dev",          "--tmpfs",           "/tmp",
        "--dir",         "/tmp/work",         "--dir",
        "/tmp/work/src",
    });
    for (task.inputs) |input| {
        const source = try std.fs.path.join(allocator, &.{ root, input });
        const destination = try std.fmt.allocPrint(allocator, "/tmp/work/{s}", .{input["demo/".len..]});
        try command.appendSlice(allocator, &.{ "--ro-bind", source, destination });
    }
    try command.appendSlice(allocator, &.{
        "--bind",    output,       "/tmp/out",                           "--chdir",  "/tmp/work",                  "--clearenv",
        "--setenv",  "HOME",       "/tmp",                               "--setenv", "RUSTUP_HOME",                "/usr/local/rustup",
        "--setenv",  "CARGO_HOME", "/tmp/cargo",                         "--setenv", "CARGO_TARGET_DIR",           "/tmp/out",
        "--setenv",  "PATH",       "/usr/local/cargo/bin:/usr/bin:/bin", "--",       "/usr/local/cargo/bin/cargo", "build",
        "--offline", "--locked",   "--release",
    });
    if (task.feature.len > 0) try command.appendSlice(allocator, &.{ "--features", task.feature });
    std.debug.print("building {s} (pinned image, network off, declared workspace files only)\n", .{task.name});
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

    var graph = try graphFromPlan(init.io, allocator, plan.tasks, data);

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
