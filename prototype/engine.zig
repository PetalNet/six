// Throwaway Zig consumer of the pure Roc plan. Analysis only: no builds or sandbox.
const std = @import("std");

const Task = struct {
    name: []const u8,
    group: []const u8,
    kind: []const u8,
    build: []const u8,
    host: []const u8,
    target: []const u8,
    deps: []const []const u8,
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

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2 or args.len > 3) {
        std.debug.print("usage: engine PLAN.json [runtime|docs|test]\n", .{});
        return error.InvalidArguments;
    }
    const group = if (args.len == 3) args[2] else "runtime";
    if (!std.mem.eql(u8, group, "runtime") and !std.mem.eql(u8, group, "docs") and !std.mem.eql(u8, group, "test"))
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
    try w.writeAll("Selected package closure (not a resolved lock):");
    for (graph.order.items) |i| {
        const task = plan.tasks[i];
        if (std.mem.eql(u8, task.kind, "package")) try w.print(" {s}", .{task.name});
    }
    try w.writeAll("\n");
    try w.flush();
}
