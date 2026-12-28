const std = @import("std");
const abi = @import(".six/roc_platform_abi.zig");
const Session = @import("session.zig");
var session: Session = undefined;
var guest: bool = false;
var env: abi.RocEnv = .{ .allocator = std.heap.c_allocator, .roc_io = abi.RocIo.default() };
var host = abi.makeRocHost(&env);
export fn roc_alloc(n: usize, a: usize) *anyopaque {
    return host.roc_alloc(&host, n, a);
}
export fn roc_realloc(p: *anyopaque, n: usize, a: usize) *anyopaque {
    return host.roc_realloc(&host, p, n, a);
}
export fn roc_dealloc(p: *anyopaque, a: usize) void {
    host.roc_dealloc(&host, p, a);
}
export fn roc_crashed(p: [*]const u8, n: usize) void {
    host.roc_crashed(&host, p, n);
}
export fn roc_dbg(p: [*]const u8, n: usize) void {
    host.roc_dbg(&host, p, n);
}
export fn roc_expect_failed(p: [*]const u8, n: usize) void {
    host.roc_expect_failed(&host, p, n);
}
export fn roc_call(request: abi.RocStr) abi.RocStr {
    defer request.decref(&host);
    const response = (if (guest) session.exchange(request.asSlice()) else session.call(request.asSlice())) catch |err| {
        std.debug.print("six: {s}\n", .{@errorName(err)});
        session.close();
        std.process.exit(1);
    };
    return abi.RocStr.fromSlice(response, &host);
}
fn entry(argc: c_int, argv: [*][*:0]u8) callconv(.c) c_int {
    if (argc != 2) {
        std.debug.print("usage: six build|lock|update|cache\n", .{});
        return 2;
    }
    // Reading a deep project directory keeps one directory open for each level.
    var files: std.os.linux.rlimit = undefined;
    if (std.os.linux.getrlimit(.NOFILE, &files) == 0) {
        files.cur = @min(files.max, 65536);
        _ = std.os.linux.setrlimit(.NOFILE, &files);
    }
    const arg = std.mem.span(argv[1]);
    guest = std.mem.eql(u8, arg, "guest") or std.mem.startsWith(u8, arg, "guest:");
    var threaded = std.Io.Threaded.init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    session = .{ .io = threaded.io(), .alloc = arena.allocator() };
    defer session.close();
    const target = if (arg.len > 6) arg[6..] else @tagName(@import("builtin").cpu.arch);
    return abi.roc_driver(abi.RocStr.fromSlice(if (guest) target else arg, &host));
}
comptime {
    @export(&entry, .{ .name = "main" });
}
