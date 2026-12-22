// Zig host for the six Roc platform: the configurer. The executor (`six`)
// compiles and runs it, then reads the plan from the pipe it was handed.
// Generated glue owns the ABI layouts.
const std = @import("std");
const abi = @import(".out/roc_platform_abi.zig");
const engine = @import("engine.zig");

/// The choices to replay, and all the data they read, in order.
const Trail = struct { names: []const []const u8 = &.{}, data: []const []const u8 = &.{} };
const Context = struct { io: std.Io, allocator: std.mem.Allocator, out: std.Io.File, trail: Trail };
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

/// npm's `sha512-<base64>` form of a digest that may be `sha512:<hex>`.
fn integrity(digest: []const u8) ![]const u8 {
    const prefix = "sha512:";
    if (!std.mem.startsWith(u8, digest, prefix)) return digest;
    var bytes: [64]u8 = undefined;
    const hex = digest[prefix.len..];
    if (hex.len != 128) return error.InvalidChecksum;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    var text: [std.base64.standard.Encoder.calcSize(64)]u8 = undefined;
    return std.fmt.allocPrint(context.allocator, "sha512-{s}", .{std.base64.standard.Encoder.encode(&text, &bytes)});
}

fn copyFetch(value: abi.AggregateOrFetchOrRun) !@FieldType(engine.Task, "fetch") {
    if (value.tag != .Fetch) return null;
    const spec = value.payload_fetch();
    const unpack = try copyString(spec.unpack);
    const digest = try copyString(spec.digest);
    const sha256 = std.mem.startsWith(u8, digest, "sha256:");
    const unpinned = std.mem.startsWith(u8, digest, "unpinned:");
    return .{
        .path = "source",
        .url = try copyString(spec.url),
        .sha256 = if (sha256) digest["sha256:".len..] else null,
        .integrity = if (sha256 or unpinned) null else try integrity(digest),
        .unpinned = if (unpinned) digest["unpinned:".len..] else null,
        .unpack = if (unpack.len > 0) unpack else null,
        .strip = if (unpack.len > 0) spec.strip else null,
    };
}

fn copyAction(value: abi.AggregateOrFetchOrRun) !?engine.Action {
    if (value.tag != .Run) return null;
    const spec = value.payload_run();
    const env = try context.allocator.alloc(engine.Env, spec.env.length);
    for (spec.env.items(), env) |entry, *dest| dest.* = .{
        .name = try copyString(entry.name),
        .value = try copyString(entry.value),
    };
    const outputs = try context.allocator.alloc(engine.Output, spec.outputs.length);
    for (spec.outputs.items(), outputs) |output, *dest| {
        const mount = try copyString(output.mount);
        dest.* = .{
            .name = try copyString(output.name),
            .path = try copyString(output.path),
            .mount = if (mount.len > 0) mount else null,
            .tree = output.tree,
        };
    }
    const inputs = try context.allocator.alloc(engine.Input, spec.inputs.length);
    for (spec.inputs.items(), inputs) |input, *dest| {
        dest.* = switch (input.tag) {
            .Source => blk: {
                const source = input.payload_source();
                break :blk .{ .source = try copyString(source.source), .path = try copyString(source.path), .exclude = try copyStrings(source.exclude) };
            },
            .Text => blk: {
                const text = input.payload_text();
                break :blk .{ .script = try copyString(text.text), .path = try copyString(text.path) };
            },
            .Artifact => blk: {
                const artifact = input.payload_artifact();
                break :blk .{
                    .producer = try copyString(artifact.producer),
                    .output = try copyString(artifact.output),
                    .path = try copyString(artifact.path),
                    .overlay = artifact.overlay,
                };
            },
        };
    }
    const stdout = try copyString(spec.stdout);
    const directory = try copyString(spec.directory);
    return .{
        .stdout = if (stdout.len > 0) stdout else null,
        .directory = if (directory.len > 0) directory else null,
        .toolchain = try copyString(spec.toolchain),
        .argv = try copyStrings(spec.argv),
        .env = env,
        .inputs = inputs,
        .outputs = outputs,
    };
}

fn copyTasks(values: abi.RocList(abi.HostConfigureArg0Tasks)) ![]const engine.Task {
    const tasks = try context.allocator.alloc(engine.Task, values.length);
    for (values.items(), tasks) |value, *task| task.* = .{
        .name = try copyString(value.name),
        .group = try copyString(value.group),
        .build = engine.native,
        .host = engine.native,
        .target = engine.native,
        .deps = try copyStrings(value.deps),
        .action = try copyAction(value.action),
        .chooses = value.chooses,
        .expands = try copyStrings(value.expands),
        .origins = try copyStrings(value.origins),
        .fetch = try copyFetch(value.action),
    };
    return tasks;
}

// The host, not the app, serializes its Zig-owned copies: the plan onto the
// executor's private pipe, or a chosen graph into the action's output.
// stdout and stderr stay human-facing.
fn write(graph: abi.HostConfigureArgs) !void {
    const tasks = try copyTasks(graph.tasks);
    var buffer: [4096]u8 = undefined;
    var writer = context.out.writerStreaming(context.io, &buffer);
    const w = &writer.interface;
    const result = try copyString(graph.result);
    if (context.trail.names.len == 0)
        try std.json.Stringify.value(tasks, .{}, w)
    else
        try std.json.Stringify.value(engine.Fragment{ .tasks = tasks, .result = if (result.len > 0) result else null }, .{}, w);
    try w.flush();
}

fn rocStrings(values: []const []const u8) abi.RocList(abi.RocStr) {
    const list = abi.RocList(abi.RocStr).allocate(values.len, roc_host);
    if (values.len > 0) for (list.elements_ptr.?[0..values.len], values) |*dest, value| {
        dest.* = .fromSlice(value, roc_host);
    };
    return list;
}

/// Empty when the executor wants the plan.
export fn roc_trail() callconv(.c) abi.HostTrail {
    return .{ .names = rocStrings(context.trail.names), .data = rocStrings(context.trail.data) };
}

export fn roc_fail(message: abi.RocStr) callconv(.c) i32 {
    defer message.decref(roc_host);
    std.debug.print("{s}\n", .{message.asSlice()});
    return 1;
}

export fn roc_configure(graph: abi.HostConfigureArgs) callconv(.c) i32 {
    // Hosted calls transfer ownership. Generated recursive teardown handles
    // nested/shared lists, tag payloads, static data, and inline strings.
    defer graph.decref(roc_host);
    write(graph) catch |err| {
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

/// `--expand NAME...` runs inside an action, with the data in `data/INDEX`.
fn readTrail(io: std.Io, allocator: std.mem.Allocator, args: []const [*:0]u8) !Trail {
    const names = try allocator.alloc([]const u8, args.len);
    for (names, args) |*name, arg| name.* = std.mem.span(arg);
    var data: std.ArrayList([]const u8) = .empty;
    while (true) {
        const path = try std.fmt.allocPrint(allocator, "data/{d}", .{data.items.len});
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) break;
            return err;
        };
        // Roc strings must be UTF-8.
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        try data.append(allocator, bytes);
    }
    return .{ .names = names, .data = data.items };
}

fn main(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    const args = argv[0..@intCast(argc)];
    const expand = args.len >= 3 and std.mem.eql(u8, std.mem.span(args[1]), "--expand");
    const fd = if (args.len == 3 and std.mem.eql(u8, std.mem.span(args[1]), "--plan-fd"))
        std.fmt.parseInt(std.posix.fd_t, std.mem.span(args[2]), 10) catch null
    else
        null;
    if (!expand and (fd == null or fd.? <= 2)) {
        std.debug.print("six-configure is run by the executor; use `.out/six build [GROUP]`\n", .{});
        return 2;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var io = std.Io.Threaded.init(arena.allocator(), .{ .async_limit = .nothing });
    defer io.deinit();
    const trail: Trail = if (expand) readTrail(io.io(), arena.allocator(), args[2..]) catch |err| {
        std.debug.print("six-configure: cannot read the data that chooses tasks: {s}\n", .{@errorName(err)});
        return 1;
    } else .{};
    const out: std.Io.File = if (fd) |handle| .{ .handle = handle, .flags = .{ .nonblocking = false } } else std.Io.Dir.cwd().createFile(io.io(), "/tmp/out/graph.json", .{}) catch |err| {
        std.debug.print("six-configure: {s}\n", .{@errorName(err)});
        return 1;
    };
    var ctx = Context{
        .io = io.io(),
        .allocator = arena.allocator(),
        .out = out,
        .trail = trail,
    };
    defer out.close(ctx.io);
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
