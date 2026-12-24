//! Tells a cleanup of the user cache what it can delete. Each build marks what it
//! uses with the time, and holds the cache's lock shared, so a cleanup that holds it
//! alone sees no half-done work.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");

const windows = builtin.os.tag == .windows;
const Str = []const u8;

/// Marks a file or directory of the cache as used now. File systems need not
/// record reads, so this sets the time of the last change.
pub fn use(io: std.Io, a: std.mem.Allocator, path: Str) !void {
    if (windows) return useWindows(a, path);
    // Without the mark, it only goes sooner.
    std.Io.Dir.cwd().setTimestamps(io, path, .{ .modify_timestamp = .now }) catch {};
}

extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, creation: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn SetFileTime(file: std.os.windows.HANDLE, created: ?*const i64, read: ?*const i64, written: ?*const i64) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimeAsFileTime(time: *i64) callconv(.winapi) void;
extern "kernel32" fn CloseHandle(file: std.os.windows.HANDLE) callconv(.winapi) i32;

fn useWindows(a: std.mem.Allocator, path: Str) !void {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    // FILE_WRITE_ATTRIBUTES, any sharing, OPEN_EXISTING, BACKUP_SEMANTICS for directories
    const handle = CreateFileW(wide, 0x100, 7, null, 3, 0x02000000, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return;
    defer _ = CloseHandle(handle);
    var now: i64 = undefined;
    GetSystemTimeAsFileTime(&now);
    _ = SetFileTime(handle, null, null, &now);
}

/// Keeps cleanups away until the caller closes the file.
pub fn hold(io: std.Io, a: std.mem.Allocator) !std.Io.File {
    return std.Io.Dir.cwd().createFile(io, try engine.inCache(a, "lock", .{}), .{ .truncate = false, .lock = .shared });
}
