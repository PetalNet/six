// Zig host for the six Roc platform. Generated glue owns the ABI layouts.
const std = @import("std");
const abi = @import(".out/roc_platform_abi.zig");
const engine = @import("engine.zig");
const executor = @import("executor.zig");

const Context = struct { io: std.Io, allocator: std.mem.Allocator, group: []const u8 };
var context: *Context = undefined;
var roc_host: *abi.RocHost = undefined;

fn copyString(value: abi.RocStr) ![]const u8 {
    // Small Roc strings live inline: never retain a borrowed asSlice().
    return context.allocator.dupe(u8, value.asSlice());
}

fn copyStrings(values: abi.RocList(abi.RocStr)) ![]const []const u8 {
    const result = try context.allocator.alloc([]const u8, values.length);
    for (values.items(), result) |value, *dest| dest.* = try copyString(value);
    return result;
}

fn copyAction(value: abi.AggregateOrRun) !?engine.Action {
    if (value.tag == .Aggregate) return null;
    const spec = value.payload_run();
    const env = try context.allocator.alloc(engine.Env, spec.env.length);
    for (spec.env.items(), env) |entry, *dest| dest.* = .{
        .name = try copyString(entry.name),
        .value = try copyString(entry.value),
    };
    const outputs = try context.allocator.alloc(engine.Output, spec.outputs.length);
    for (spec.outputs.items(), outputs) |output, *dest| dest.* = .{
        .name = try copyString(output.name),
        .path = try copyString(output.path),
    };
    const inputs = try context.allocator.alloc(engine.Input, spec.inputs.length);
    for (spec.inputs.items(), inputs) |input, *dest| {
        dest.* = switch (input.tag) {
            .Source => blk: {
                const source = input.payload_source();
                break :blk .{ .source = try copyString(source.source), .path = try copyString(source.path) };
            },
            .Artifact => blk: {
                const artifact = input.payload_artifact();
                break :blk .{
                    .producer = try copyString(artifact.producer),
                    .output = try copyString(artifact.output),
                    .path = try copyString(artifact.path),
                };
            },
        };
    }
    return .{
        .toolchain = try copyString(spec.toolchain),
        .argv = try copyStrings(spec.argv),
        .env = env,
        .inputs = inputs,
        .outputs = outputs,
    };
}

fn copyTasks(values: abi.RocList(abi.HostExecuteArg0)) ![]const engine.Task {
    const tasks = try context.allocator.alloc(engine.Task, values.length);
    for (values.items(), tasks) |value, *task| task.* = .{
        .name = try copyString(value.name),
        .group = try copyString(value.group),
        .build = try copyString(value.build),
        .host = try copyString(value.host),
        .target = try copyString(value.target),
        .deps = try copyStrings(value.deps),
        .action = try copyAction(value.action),
    };
    return tasks;
}

export fn roc_execute(values: abi.RocList(abi.HostExecuteArg0)) callconv(.c) i32 {
    // Hosted calls transfer ownership. Generated recursive teardown handles
    // nested/shared lists, tag payloads, static data, and inline strings.
    defer values.deinit(roc_host);
    const tasks = copyTasks(values) catch |err| {
        std.debug.print("six: {s}\n", .{@errorName(err)});
        return 1;
    };
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(context.io, &buffer);
    const log = &stdout.interface;
    // A running executor keeps its process and retained plan across
    // configuration changes; this configurer only submits the replacement.
    if (submit(tasks, log)) |status| return status;
    std.debug.print("six: no executor at {s}; building in-process\n", .{executor.socket_path});
    engine.execute(context.io, context.allocator, log, tasks, context.group) catch |err| {
        log.flush() catch {};
        std.debug.print("six: {s}\n", .{@errorName(err)});
        return 1;
    };
    log.flush() catch {};
    return 0;
}

fn submit(tasks: []const engine.Task, log: *std.Io.Writer) ?i32 {
    const payload = std.json.Stringify.valueAlloc(context.allocator, tasks, .{}) catch |err| {
        std.debug.print("six: {s}\n", .{@errorName(err)});
        return 1;
    };
    return executor.request(context.io, .plan, context.group, payload, log) catch |err| {
        std.debug.print("six: {s}\n", .{@errorName(err)});
        return 1;
    };
}

export fn roc_alloc(length: usize, alignment: usize) callconv(.c) ?*anyopaque {
    return abi.DefaultAllocators.rocAlloc(roc_host, length, alignment);
}
export fn roc_dealloc(ptr: *anyopaque, alignment: usize) callconv(.c) void {
    abi.DefaultAllocators.rocDealloc(roc_host, ptr, alignment);
}
export fn roc_realloc(ptr: *anyopaque, length: usize, alignment: usize) callconv(.c) ?*anyopaque {
    return abi.DefaultAllocators.rocRealloc(roc_host, ptr, length, alignment);
}
export fn roc_dbg(bytes: [*]const u8, len: usize) callconv(.c) void {
    abi.DefaultHandlers.rocDbg(roc_host, bytes, len);
}
export fn roc_expect_failed(bytes: [*]const u8, len: usize) callconv(.c) void {
    abi.DefaultHandlers.rocExpectFailed(roc_host, bytes, len);
}
export fn roc_crashed(bytes: [*]const u8, len: usize) callconv(.c) void {
    abi.DefaultHandlers.rocCrashed(roc_host, bytes, len);
}

fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    if (argc > 2) {
        std.debug.print("usage: six [GROUP]\n", .{});
        return 2;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var io = std.Io.Threaded.init(arena.allocator(), .{ .async_limit = .nothing });
    defer io.deinit();
    var ctx = Context{
        .io = io.io(),
        .allocator = arena.allocator(),
        .group = if (argc == 2) std.mem.span(argv[1]) else "runtime",
    };
    context = &ctx;
    var roc_gpa: std.heap.DebugAllocator(.{}) = .init;
    var roc_env = abi.RocEnv{ .allocator = roc_gpa.allocator(), .roc_io = abi.RocIo.default() };
    var host = abi.makeRocHost(&roc_env);
    roc_host = &host;
    const code = abi.roc_main();
    if (roc_gpa.deinit() == .leak) return 2;
    return code;
}

comptime {
    @export(&main, .{ .name = "main" });
}
