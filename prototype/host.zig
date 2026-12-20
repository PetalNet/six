// Zig host for the six Roc platform: the configurer. The executor (`six`)
// compiles and runs it, then reads the plan from the pipe it was handed.
// Generated glue owns the ABI layouts.
const std = @import("std");
const abi = @import(".out/roc_platform_abi.zig");
const engine = @import("engine.zig");

const Context = struct { io: std.Io, allocator: std.mem.Allocator, plan: std.Io.File };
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

fn copyTasks(values: abi.RocList(abi.HostConfigureArg0)) ![]const engine.Task {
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

export fn roc_configure(values: abi.RocList(abi.HostConfigureArg0)) callconv(.c) i32 {
    // Hosted calls transfer ownership. Generated recursive teardown handles
    // nested/shared lists, tag payloads, static data, and inline strings.
    defer values.deinit(roc_host);
    const tasks = copyTasks(values) catch |err| {
        std.debug.print("six-configure: {s}\n", .{@errorName(err)});
        return 1;
    };
    // The host, not the app, serializes its Zig-owned copies onto the
    // executor's private pipe; stdout and stderr stay human-facing.
    var buffer: [4096]u8 = undefined;
    var writer = context.plan.writerStreaming(context.io, &buffer);
    std.json.Stringify.value(tasks, .{}, &writer.interface) catch |err| {
        std.debug.print("six-configure: {s}\n", .{@errorName(err)});
        return 1;
    };
    writer.interface.flush() catch |err| {
        std.debug.print("six-configure: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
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
    const fd = if (argc == 3 and std.mem.eql(u8, std.mem.span(argv[1]), "--plan-fd"))
        std.fmt.parseInt(std.posix.fd_t, std.mem.span(argv[2]), 10) catch null
    else
        null;
    if (fd == null or fd.? <= 2) {
        std.debug.print("six-configure is run by the executor; use `.out/six build [GROUP]`\n", .{});
        return 2;
    }
    const plan: std.Io.File = .{ .handle = fd.?, .flags = .{ .nonblocking = false } };
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var io = std.Io.Threaded.init(arena.allocator(), .{ .async_limit = .nothing });
    defer io.deinit();
    var ctx = Context{
        .io = io.io(),
        .allocator = arena.allocator(),
        .plan = plan,
    };
    defer plan.close(ctx.io);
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
