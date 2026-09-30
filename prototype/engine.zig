// Throwaway generic action executor for the pure Roc plan.
const std = @import("std");
const builtin = @import("builtin");

const Input = struct {
    path: []const u8,
    source: ?[]const u8 = null,
    producer: ?[]const u8 = null,
    output: ?[]const u8 = null,
};
const Output = struct { name: []const u8, path: []const u8 };
const Env = struct { name: []const u8, value: []const u8 };
const Action = struct {
    toolchain: []const u8,
    argv: []const []const u8,
    env: []const Env,
    inputs: []const Input,
    outputs: []const Output,
};
const Task = struct {
    name: []const u8,
    group: []const u8,
    build: []const u8,
    host: []const u8,
    target: []const u8,
    deps: []const []const u8,
    action: ?Action,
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

fn checkPath(path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
}

fn hashBytes(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), .little);
    hash.update(&length);
    hash.update(bytes);
}

fn runAction(io: std.Io, allocator: std.mem.Allocator, graph: *const Graph, results: []const ?[]const u8, task: Task, action: Action) ![]const u8 {
    if (builtin.target.os.tag != .linux or builtin.target.cpu.arch != .x86_64 or
        !std.mem.eql(u8, task.build, "linux-x86_64") or
        !std.mem.eql(u8, task.host, "linux-x86_64") or
        !std.mem.eql(u8, task.target, "linux-x86_64")) return error.UnsupportedPlatform;

    if (action.argv.len == 0 or action.outputs.len == 0) return error.InvalidAction;
    try checkPath(action.toolchain);
    const toolchain = try std.Io.Dir.cwd().readFileAlloc(io, action.toolchain, allocator, .limited(2048));
    var toolchain_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(toolchain, &toolchain_digest, .{});
    const base = try std.fmt.allocPrint(allocator, ".out/toolchains/{s}", .{std.fmt.bytesToHex(toolchain_digest, .lower)});
    const rootfs = try std.fmt.allocPrint(allocator, "{s}/root", .{base});
    try std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(allocator, "{s}/.complete", .{base}), .{});
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, "six-action-v2"); // execution policy version, not ambient host state
    hashBytes(&hash, try std.json.Stringify.valueAlloc(allocator, task, .{}));
    hashBytes(&hash, toolchain);
    const sources = try allocator.alloc([]const u8, action.inputs.len);
    for (action.inputs, 0..) |input, i| {
        try checkPath(input.path);
        for (action.inputs[0..i]) |previous| {
            if (std.mem.eql(u8, previous.path, input.path)) return error.DuplicateInputPath;
        }
        if (input.source) |source| {
            if (input.producer != null or input.output != null) return error.InvalidInput;
            try checkPath(source);
            sources[i] = source;
        } else {
            const producer = graph.find(input.producer orelse return error.InvalidInput) orelse return error.UnknownDependency;
            var declared = false;
            for (task.deps) |dep| declared = declared or std.mem.eql(u8, dep, graph.tasks[producer].name);
            if (!declared) return error.UndeclaredDependency;
            const output_name = input.output orelse return error.InvalidInput;
            const producer_action = graph.tasks[producer].action orelse return error.NoDependencyOutput;
            var found = false;
            for (producer_action.outputs) |output| found = found or std.mem.eql(u8, output.name, output_name);
            if (!found) return error.UnknownOutput;
            sources[i] = try std.fs.path.join(allocator, &.{ results[producer] orelse return error.DependencyNotBuilt, output_name });
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, sources[i], allocator, .limited(1024 * 1024));
        hashBytes(&hash, bytes);
    }
    for (action.outputs, 0..) |output, i| {
        try checkPath(output.name);
        try checkPath(output.path);
        if (std.mem.eql(u8, output.name, ".complete") or std.mem.startsWith(u8, output.name, ".complete/"))
            return error.InvalidOutputName;
        for (action.outputs[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, output.name)) return error.DuplicateOutputName;
        }
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const key = std.fmt.bytesToHex(digest, .lower);
    const store = try std.fmt.allocPrint(allocator, ".out/store/{s}", .{key});
    const complete = try std.fmt.allocPrint(allocator, "{s}/.complete", .{store});
    if (std.Io.Dir.cwd().access(io, complete, .{})) |_| {
        for (action.outputs) |output| {
            try std.Io.Dir.cwd().access(io, try std.fs.path.join(allocator, &.{ store, output.name }), .{});
        }
        std.debug.print("cache hit {s}: {s}\n", .{ task.name, store });
        return store;
    } else |_| {}

    const work = try std.fmt.allocPrint(allocator, ".out/work/{s}", .{key});
    // A miss gets fresh scratch space, including after an interrupted failure.
    try std.Io.Dir.cwd().deleteTree(io, work);
    try std.Io.Dir.cwd().createDirPath(io, work);
    const root = try std.process.currentPathAlloc(io, allocator);
    const output_dir = try std.fs.path.join(allocator, &.{ root, work });
    const toolchain_root = try std.fs.path.join(allocator, &.{ root, rootfs });
    var command: std.ArrayList([]const u8) = .empty;
    try command.appendSlice(allocator, &.{
        "bwrap",     "--die-with-parent", "--unshare-all",
        "--ro-bind", toolchain_root,      "/",
        "--proc",    "/proc",             "--dev",
        "/dev",      "--tmpfs",           "/tmp",
        "--dir",     "/tmp/work",
    });
    for (action.inputs, sources) |input, resolved| {
        const source = try std.fs.path.join(allocator, &.{ root, resolved });
        const destination = try std.fmt.allocPrint(allocator, "/tmp/work/{s}", .{input.path});
        try command.appendSlice(allocator, &.{ "--ro-bind", source, destination });
    }
    try command.appendSlice(allocator, &.{
        "--bind", output_dir, "/tmp/out", "--chdir", "/tmp/work", "--clearenv",
    });
    for (action.env) |entry| try command.appendSlice(allocator, &.{ "--setenv", entry.name, entry.value });
    try command.append(allocator, "--");
    try command.appendSlice(allocator, action.argv);
    std.debug.print("building {s} (pinned toolchain, network off, declared workspace files only)\n", .{task.name});
    var child = try std.process.spawn(io, .{ .argv = command.items });
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.BuildFailed;
    for (action.outputs) |output| {
        const built = try std.fs.path.join(allocator, &.{ work, output.path });
        // This file-only spike must not follow output symlinks back into the
        // host filesystem when collecting artifacts after the sandbox exits.
        for (output.path, 0..) |byte, i| {
            if (byte != '/') continue;
            const parent = try std.fs.path.join(allocator, &.{ work, output.path[0..i] });
            if ((try std.Io.Dir.cwd().statFile(io, parent, .{ .follow_symlinks = false })).kind != .directory)
                return error.NonRegularOutput;
        }
        if ((try std.Io.Dir.cwd().statFile(io, built, .{ .follow_symlinks = false })).kind != .file)
            return error.NonRegularOutput;
        const artifact = try std.fs.path.join(allocator, &.{ store, output.name });
        try std.Io.Dir.cwd().copyFile(built, std.Io.Dir.cwd(), artifact, io, .{ .make_path = true });
        std.debug.print("artifact {s}/{s}: {s}\n", .{ task.name, output.name, artifact });
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = complete, .data = "complete\n" });
    return store;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 3) {
        std.debug.print("usage: engine PLAN.json [runtime|docs|test|probe]\n", .{});
        return error.InvalidArguments;
    }
    const group = if (args.len == 3) args[2] else "runtime";

    const data = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, .limited(1024 * 1024));
    const parsed = try std.json.parseFromSlice(Plan, allocator, data, .{});
    const plan = parsed.value;
    if (plan.version != 2) return error.UnsupportedPlanVersion;

    var graph = try graphFromPlan(init.io, allocator, plan.tasks, data);

    // Only roots in the selected group enter this plan. Their transitive
    // prerequisites enter regardless of group (e.g. docs needs the server).
    for (plan.tasks, 0..) |task, i| {
        if (std.mem.eql(u8, task.group, group)) try graph.visit(i);
    }
    if (graph.order.items.len == 0) return error.UnknownGroup;

    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &output.interface;
    try w.print("Selected group: {s}\nDependency order (CI candidate):\n", .{group});
    for (graph.order.items) |i| {
        const task = plan.tasks[i];
        try w.print("  {s} [{s}:{s}] build={s} host={s} target={s}", .{
            task.name, task.group, if (task.action != null) "action" else "aggregate", task.build, task.host, task.target,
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
    const results = try allocator.alloc(?[]const u8, plan.tasks.len);
    @memset(results, null);
    for (graph.order.items) |i| {
        const task = plan.tasks[i];
        if (task.action) |action| results[i] = try runAction(init.io, allocator, &graph, results, task, action);
    }
}
