//! Keeps the user cache from growing without end. Each build marks what it uses
//! with the time, and at most once a day the end of one deletes what no build
//! has used for 30 days. A nearly full disk makes it delete more.
//!
//! A build holds the cache's lock shared, and a cleanup holds it alone, so
//! neither sees the other's half-done work. What a cleanup deletes first moves to
//! `trash` in one step. If it dies there, the next one empties that.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");

const windows = builtin.os.tag == .windows;
const linux = std.os.linux;
const Str = []const u8;
const day = std.time.ns_per_day;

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
extern "kernel32" fn GetDiskFreeSpaceExW(path: [*:0]const u16, available: *u64, total: *u64, free: *u64) callconv(.winapi) i32;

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

/// Cleans up if it is time to, and says so in `out` if that freed anything.
/// Returns whether it was time. The caller must not hold the cache.
pub fn run(io: std.Io, a: std.mem.Allocator, out: *std.Io.Writer) !bool {
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const stamp = try engine.inCache(a, "cleaned", .{});
    const last = if (try changed(io, stamp)) |time| time else 0;
    const space = freeSpace(a) catch null;
    const low = if (space) |s| s.available < s.enough / 2 else false;
    if (now - last < day and !low) return false;
    var cleanup: Cleanup = .{ .io = io, .a = a, .now = now };
    {
        const lock = std.Io.Dir.cwd().createFile(io, try engine.inCache(a, "lock", .{}), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            // A build is running, and the end of a later one will do.
            error.WouldBlock => return false,
            else => return err,
        };
        defer lock.close(io);
        // First, so that a cleanup that fails does not repeat with each build.
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stamp, .data = "" });
        try use(io, a, stamp);
        try cleanup.collect(if (low) space else null);
    }
    // Builds need not wait for this.
    try discard(io, try engine.inCache(a, "trash", .{}));
    if (cleanup.freed == 0) return true;
    if (cleanup.pressed)
        try out.print("The disk is nearly full, so Six deleted {Bi:.1} of what it used least recently.\n", .{cleanup.freed})
    else
        try out.print("Six deleted {Bi:.1} that no build used for 30 days.\n", .{cleanup.freed});
    return true;
}

/// When a file or directory last changed, or null if there is none.
fn changed(io: std.Io, path: Str) !?i96 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return stat.mtime.nanoseconds;
}

const Space = struct { available: u64, enough: u64 };

/// The free space where the cache is. `enough` is 10 GiB, or a tenth of a
/// smaller disk. A cleanup starts at half of that.
fn freeSpace(a: std.mem.Allocator) !Space {
    const path = try engine.inCache(a, "", .{});
    var available: u64 = undefined;
    var total: u64 = undefined;
    if (windows) {
        var free: u64 = undefined;
        if (GetDiskFreeSpaceExW(try std.unicode.wtf8ToWtf16LeAllocZ(a, path), &available, &total, &free) == 0) return error.UnknownSpace;
    } else {
        // `struct statfs`: type, block size, blocks, free ones, and those free to
        // this user, each with 8 bytes on 64-bit Linux.
        var stat: [32]u64 = undefined;
        if (linux.errno(linux.syscall2(.statfs, @intFromPtr((try std.fmt.allocPrintSentinel(a, "{s}", .{path}, 0)).ptr), @intFromPtr(&stat))) != .SUCCESS) return error.UnknownSpace;
        available = stat[1] * stat[4];
        total = stat[1] * stat[2];
    }
    return .{ .available = available, .enough = @min(10 * 1024 * 1024 * 1024, total / 10) };
}

/// Something that goes as one: an entry of the store, a download with the trees
/// unpacked from it, or a toolchain.
const Item = struct {
    used: i96,
    paths: std.ArrayList(Str) = .empty,
    /// The digest of an entry of the store.
    entry: ?Str = null,
    gone: bool = false,

    fn older(_: void, l: *Item, r: *Item) bool {
        return l.used < r.used;
    }
};

const Cleanup = struct {
    io: std.Io,
    a: std.mem.Allocator,
    now: i96,
    freed: u64 = 0,
    /// Whether the disk had too little space.
    pressed: bool = false,
    moved: usize = 0,
    items: std.ArrayList(*Item) = .empty,

    fn collect(self: *Cleanup, space: ?Space) !void {
        const linked = try self.links();
        try self.store();
        try self.downloads();
        // `trees` holds what WSL unpacked for a Windows host.
        try self.others("trees", "");
        try self.others(".out/toolchains", "/.complete");
        // What `RunAgain` keeps for the next run.
        try self.others("incremental", "");
        // What `--remote` left here for other machines: copies of Six, and of
        // workspaces.
        try self.others("remote", "/lock");
        // What builds that died left. A build holds the cache, so none runs now.
        for ([_]Str{ "work", "locks" }) |name| for (try self.names(name)) |entry| {
            try self.toss(try engine.inCache(self.a, "{s}/{s}", .{ name, entry.name }));
        };
        std.mem.sort(*Item, self.items.items, {}, Item.older);
        for (self.items.items) |item| {
            if (item.entry) |entry| if (linked.contains(entry)) continue;
            const unused = self.now - item.used;
            if (unused < 30 * day) {
                // Builds of the last day may be this one's own.
                const wanted = if (space) |s| s.available +| self.freed < s.enough else false;
                if (!wanted or unused < day) break;
                self.pressed = true;
            }
            for (item.paths.items) |path| self.freed += try size(self.io, path);
            item.gone = true;
        }
        try self.receipts(linked);
        for (self.items.items) |item| if (item.gone) for (item.paths.items) |path| try self.toss(path);
    }

    /// The names in a directory of the cache. A link is somebody else's cache.
    fn names(self: *Cleanup, directory: Str) ![]const std.Io.Dir.Entry {
        const path = try engine.inCache(self.a, "{s}", .{directory});
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        if (stat.kind != .directory) return &.{};
        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var found: std.ArrayList(std.Io.Dir.Entry) = .empty;
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            var own = entry;
            own.name = try self.a.dupe(u8, entry.name);
            try found.append(self.a, own);
        }
        return found.items;
    }

    fn add(self: *Cleanup, used: i96, path: Str, entry: ?Str) !*Item {
        const item = try self.a.create(Item);
        item.* = .{ .used = used, .entry = entry };
        try item.paths.append(self.a, path);
        try self.items.append(self.a, item);
        return item;
    }

    fn store(self: *Cleanup) !void {
        for (try self.names("store")) |entry| {
            const path = try engine.inCache(self.a, "store/{s}", .{entry.name});
            _ = try self.add(try changed(self.io, path) orelse continue, path, entry.name);
        }
    }

    /// `KEY` is a download, and `KEY-1` what an archive held.
    fn downloads(self: *Cleanup) !void {
        var known: std.StringHashMapUnmanaged(*Item) = .empty;
        for (try self.names("sources")) |entry| {
            const path = try engine.inCache(self.a, "sources/{s}", .{entry.name});
            const used = try changed(self.io, path) orelse continue;
            const prefix = if (std.mem.startsWith(u8, entry.name, "sha512-")) "sha512-".len else 0;
            const key = entry.name[0 .. std.mem.findScalarPos(u8, entry.name, prefix, '-') orelse entry.name.len];
            const found = try known.getOrPut(self.a, key);
            if (found.found_existing) {
                found.value_ptr.*.used = @max(found.value_ptr.*.used, used);
                try found.value_ptr.*.paths.append(self.a, path);
            } else found.value_ptr.* = try self.add(used, path, null);
        }
    }

    /// Files, and directories that each go as one, by the time of `mark` in them.
    fn others(self: *Cleanup, directory: Str, mark: Str) !void {
        for (try self.names(directory)) |entry| {
            if (entry.kind == .sym_link) continue;
            const path = try engine.inCache(self.a, "{s}/{s}", .{ directory, entry.name });
            // One without a mark is not done, or never will be.
            const used = try changed(self.io, try std.mem.concat(self.a, u8, &.{ path, mark })) orelse try changed(self.io, path) orelse continue;
            _ = try self.add(used, path, null);
        }
    }

    /// The entries of the store that some workspace's `result` needs. Forgets
    /// the links that are gone.
    fn links(self: *Cleanup) !std.StringHashMapUnmanaged(void) {
        const cwd = std.Io.Dir.cwd();
        var linked: std.StringHashMapUnmanaged(void) = .empty;
        const base = try engine.inCache(self.a, "store", .{});
        for (try self.names("roots")) |root| {
            const record = try engine.inCache(self.a, "roots/{s}", .{root.name});
            const place = try cwd.readFileAlloc(self.io, record, self.a, .limited(64 * 1024));
            const entry = try self.target(cwd, place, base) orelse {
                try cwd.deleteFile(self.io, record);
                continue;
            };
            try linked.put(self.a, entry, {});
            // A `result` of several outputs leads to a directory of links.
            const path = try std.fs.path.join(self.a, &.{ base, entry });
            var dir = cwd.openDir(self.io, path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer dir.close(self.io);
            var walker = try dir.walk(self.a);
            defer walker.deinit();
            while (try walker.next(self.io)) |one| {
                if (one.kind != .sym_link) continue;
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                var text: Str = buffer[0..try one.dir.readLink(self.io, one.basename, &buffer)];
                while (std.mem.cutPrefix(u8, text, "../")) |rest| text = rest;
                const name = std.mem.sliceTo(text, '/');
                // An output may hold links of its own, whose names are not digests.
                if (name.len == 64) try linked.put(self.a, try self.a.dupe(u8, name), {});
            }
        }
        return linked;
    }

    /// The entry of the store that a link leads to.
    fn target(self: *Cleanup, dir: std.Io.Dir, place: Str, base: Str) !?Str {
        const buffer = try self.a.alloc(u8, std.Io.Dir.max_path_bytes);
        const length = dir.readLink(self.io, place, buffer) catch |err| switch (err) {
            error.FileNotFound, error.NotLink, error.NotDir => return null,
            else => return err,
        };
        const path = buffer[0..length];
        const own = try self.a.dupe(u8, base);
        if (windows) for ([_][]u8{ path, own }) |text| std.mem.replaceScalar(u8, text, '\\', '/');
        const rest = std.mem.cutPrefix(u8, path, own) orelse return null;
        if (rest.len < 2 or rest[0] != '/') return null;
        return std.mem.sliceTo(rest[1..], '/');
    }

    /// Drops receipts that name what goes, and those that no build used, unless a
    /// `result` still shows what they made.
    fn receipts(self: *Cleanup, linked: std.StringHashMapUnmanaged(void)) !void {
        var stays: std.StringHashMapUnmanaged(void) = .empty;
        for (self.items.items) |item| if (item.entry) |entry| if (!item.gone) try stays.put(self.a, entry, {});
        for (try self.names("actions")) |entry| {
            const path = try engine.inCache(self.a, "actions/{s}", .{entry.name});
            const used = try changed(self.io, path) orelse continue;
            var goes = self.now - used >= 30 * day;
            const outputs = try engine.readReceipt(self.io, self.a, path) orelse continue;
            for (outputs) |output| if (linked.contains(output.entry)) {
                goes = false;
            };
            for (outputs) |output| if (!stays.contains(output.entry)) {
                goes = true;
            };
            if (goes) try std.Io.Dir.cwd().deleteFile(self.io, path);
        }
    }

    /// Moves a path to the trash, where nothing looks for it.
    fn toss(self: *Cleanup, path: Str) !void {
        const cwd = std.Io.Dir.cwd();
        const trash = try engine.inCache(self.a, "trash", .{});
        try cwd.createDirPath(self.io, trash);
        self.moved += 1;
        cwd.rename(path, cwd, try std.fmt.allocPrint(self.a, "{s}/{d}-{d}", .{ trash, self.now, self.moved }), self.io) catch |err| if (err != error.FileNotFound) return err;
    }
};

/// The bytes in a file or directory, none of whose links it follows. Also makes
/// each directory in it one that the user can delete from.
fn size(io: std.Io, path: Str) !u64 {
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    if (stat.kind == .file) return stat.size;
    if (stat.kind != .directory) return 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (!windows and stat.permissions.toMode() & 0o700 != 0o700) try cwd.setFilePermissions(io, path, .fromMode(0o755), .{});
    var total: u64 = 0;
    var dir = try cwd.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| total += try size(io, try std.fs.path.join(a, &.{ path, entry.name }));
    return total;
}

fn discard(io: std.Io, path: Str) !void {
    // This also lets it delete what an interrupted cleanup left.
    _ = try size(io, path);
    try std.Io.Dir.cwd().deleteTree(io, path);
}
