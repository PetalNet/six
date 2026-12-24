//! Fills a Zig cache with a target's C library, and lets later actions use it.
//!
//!     libc make ZIG FLAG...       puts what `zig cc FLAG...` links, and this
//!                                 program, in the global cache
//!     libc with LIB COMMAND...    runs a command that uses that cache
//!
//! The cache alone would not do. Zig trusts a cached C object only if the inode
//! and time of its source are those of the build that made it, whatever the
//! source holds. They differ between machines and between copies of a toolchain,
//! so `make` leaves them out, which gives the same bytes everywhere, and `with`
//! fills in those of the files that Zig is about to look at.

const std = @import("std");
const builtin = @import("builtin");
const Cache = std.Build.Cache;

/// The number by which manifests name Zig's `lib` directory.
const lib_prefix = 1;

/// The files that a manifest lists, which are what went into a cached file.
const Entries = struct {
    bytes: []u8,
    at: usize = 0,

    const Entry = struct { file: *Cache.Manifest.File, path: []const u8 };

    fn next(self: *Entries) !?Entry {
        if (self.at + 1 >= self.bytes.len) return null;
        const offset: Cache.Manifest.File.Offset = @fromBackingInt(@intCast(self.at));
        const entry: Entry = .{ .file = try offset.getFallible(self.bytes), .path = try offset.pathFallible(self.bytes) };
        self.at += Cache.Manifest.File.sizeOf(entry.path.len);
        return entry;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cwd = std.Io.Dir.cwd();
    const path = init.environ_map.get("ZIG_GLOBAL_CACHE_DIR").?;
    const cache = try cwd.openDir(init.io, path, .{});
    if (std.mem.eql(u8, args[1], "make")) {
        try make(init, cache, path, args[2], args[3..]);
        return 0;
    }
    const lib = try cwd.openDir(init.io, args[2], .{});
    try stamp(init, cache, lib);
    return run(init, args[3..]);
}

fn make(init: std.process.Init, cache: std.Io.Dir, path: []const u8, zig: []const u8, flags: []const [:0]const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const scratch = init.environ_map.get("ZIG_LOCAL_CACHE_DIR").?;
    const target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag);
    const build_this: []const []const u8 = &.{
        zig,                                                           "build-exe",   @src().file, "-target",            target,  "-mcpu=baseline", "-O", "ReleaseSmall", "-fstrip", "-j1",
        try std.fmt.allocPrint(a, "-femit-bin={s}/libc.exe", .{path}), "--cache-dir", scratch,     "--global-cache-dir", scratch,
    };

    const source = try std.fs.path.join(a, &.{ scratch, "main.c" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = source, .data = "int main(void) { return 0; }\n" });
    const program = try std.fs.path.join(a, &.{ scratch, "main" });
    const link = try std.mem.concat(a, []const u8, &.{ &.{ zig, "cc" }, @ptrCast(flags), &.{ source, "-o", program } });
    // Optimized programs use the same C library with another compiler_rt.
    const optimizes = for (flags) |flag| {
        if (std.mem.startsWith(u8, flag, "-O")) break true;
    } else false;
    const optimized = try std.mem.concat(a, []const u8, &.{ link, &.{"-O2"} });
    const links: []const []const []const u8 = if (optimizes) &.{link} else &.{ link, optimized };

    if (builtin.os.tag == .linux) try prepare(init, cache, path, scratch, build_this, links) else try expect(try run(init, build_this));
    for (links) |each| try expect(try run(init, each));

    // Parsed sources are large and save later builds nothing.
    for ([_][]const u8{ "z", "tmp", "h/timestamp" }) |name| try cache.deleteTree(io, name);
    // Zig looks for the thousand objects that the libraries hold only when it
    // lacks a library.
    for (try results(init, cache)) |result| if (result.kind == .part) try discard(io, cache, result);
    try stamp(init, cache, null);
}

/// Builds the parts of the libraries, and this program, on all CPUs. Then stays
/// on one, as the children do, to link the same bytes each time.
///
/// Zig's threads change nothing in what it compiles from C, but name constants
/// differently each time in what it compiles from Zig, and `zig cc` has no option
/// for that. So while one build uses every CPU for the C, others that each have
/// only one CPU, and so one thread, compile the Zig.
fn prepare(init: std.process.Init, cache: std.Io.Dir, path: []const u8, scratch: []const u8, build_this: []const []const u8, links: []const []const []const u8) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const linux = std.os.linux;
    var every: linux.cpu_set_t = undefined;
    if (linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &every)) != .SUCCESS) return error.CpusUnknown;

    // Zig writes the path of its cache, from where it runs, into what it builds.
    const name = std.fs.path.basename(path);
    const helpers = try a.alloc(std.process.Child, links.len);
    const places = try a.alloc(std.Io.Dir, links.len);
    var started: usize = 0;
    defer for (helpers[0..started]) |*helper| helper.kill(io);
    for (helpers, places, links, 0..) |*helper, *place, each, index| {
        const home = try std.fmt.allocPrint(a, "{s}/helper{d}", .{ scratch, index });
        place.* = try std.Io.Dir.cwd().createDirPathOpen(io, try std.fs.path.join(a, &.{ home, name }), .{});
        var environ = try init.environ_map.clone(a);
        try environ.put("ZIG_GLOBAL_CACHE_DIR", name);
        try environ.put("ZIG_LOCAL_CACHE_DIR", "local");
        const own = try std.mem.concat(a, []const u8, &.{ each, &.{ "-o", "main" } });
        try useOneCpu(every, index);
        helper.* = try std.process.spawn(io, .{ .argv = own, .cwd = .{ .path = home }, .environ_map = &environ, .stdout = .ignore, .stderr = .ignore });
        started += 1;
    }
    try useOneCpu(every, links.len);
    var this = try std.process.spawn(io, .{ .argv = build_this });
    defer this.kill(io);
    try linux.sched_setaffinity(0, &every);
    try expect(try run(init, links[0]));
    while (try eraseNames(init, cache, name)) try expect(try run(init, links[0]));
    for (helpers) |*helper| helper.kill(io);
    try expect(try finish(io, &this));

    for (try results(init, cache)) |result| if (result.kind == .zig or result.kind == .library) try discard(io, cache, result);
    for (places) |place| {
        for (try results(init, place)) |result| {
            if (result.kind != .zig) continue;
            try copyFiles(io, place, cache, result.place);
            try place.copyFile(result.manifest, cache, result.manifest, io, .{});
        }
        var options = try place.openDir(io, "b", .{ .iterate = true });
        defer options.close(io);
        var it = options.iterate();
        while (try it.next(io)) |entry| try copyFiles(io, place, cache, try std.fmt.allocPrint(a, "b/{s}", .{entry.name}));
    }
    try useOneCpu(every, 0);
}

/// Stays on one CPU of a set, as the children then do.
fn useOneCpu(every: std.os.linux.cpu_set_t, index: usize) !void {
    var left = index % std.os.linux.CPU_COUNT(every);
    var one: std.os.linux.cpu_set_t = @splat(0);
    for (every, 0..) |word, at| {
        if (left >= @popCount(word)) {
            left -= @popCount(word);
            continue;
        }
        var bits = word;
        for (0..left) |_| bits &= bits - 1;
        one[at] = bits & (~bits +% 1);
        break;
    }
    try std.os.linux.sched_setaffinity(0, &one);
}

fn copyFiles(io: std.Io, from: std.Io.Dir, to: std.Io.Dir, place: []const u8) !void {
    if (try to.createDirPathStatus(io, place, .default_dir) == .existed) return;
    var source = try from.openDir(io, place, .{ .iterate = true });
    defer source.close(io);
    var target = try to.openDir(io, place, .{});
    defer target.close(io);
    var it = source.iterate();
    while (try it.next(io)) |file| try source.copyFile(file.name, target, file.name, io, .{});
}

/// Erases the random names, as in `zig-libc/tmp/577709837afa669b-crt2.obj`, that
/// Zig gives the files it is writing. The debug information of objects for
/// Windows has them. A random number with fewer digits moves all that follows it,
/// so this discards such an object, and returns true if there was one. The
/// libraries go too, or Zig would not compile it again.
fn eraseNames(init: std.process.Init, cache: std.Io.Dir, name: []const u8) !bool {
    const a = init.arena.allocator();
    const io = init.io;
    const before = try std.fmt.allocPrint(a, "{s}/tmp/", .{name});
    var again = false;
    next: for (try results(init, cache)) |result| {
        if (result.kind == .zig) continue;
        var dir = try cache.openDir(io, result.place, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |file| {
            if (!std.mem.eql(u8, std.fs.path.extension(file.name), ".obj")) continue;
            const bytes = try dir.readFileAlloc(io, file.name, init.gpa, .limited(max_object));
            defer init.gpa.free(bytes);
            var at: usize = 0;
            while (std.mem.findPos(u8, bytes, at, before)) |found| {
                at = found + before.len;
                const digits = std.mem.findScalar(u8, bytes[at..], '-') orelse return error.BadObject;
                if (digits != 16) {
                    try discard(io, cache, result);
                    again = true;
                    continue :next;
                }
                @memset(bytes[at..][0..digits], '0');
            }
            if (at == 0) continue;
            try sumSections(bytes);
            try dir.writeFile(io, .{ .sub_path = file.name, .data = bytes });
        }
    }
    if (again) for (try results(init, cache)) |result| if (result.kind == .library) try discard(io, cache, result);
    return again;
}

/// Corrects the checksum that the symbol of each section has in a COFF object.
fn sumSections(bytes: []u8) !void {
    const Sum = std.hash.crc.Generic(u32, .{ .polynomial = 0x04c11db7, .initial = 0, .reflect_input = true, .reflect_output = true, .xor_output = 0 });
    const header = 20;
    const section_size = 40;
    const symbol_size = 18;
    const sections = number(u16, bytes, 2);
    var at: usize = number(u32, bytes, 8);
    const end = at + number(u32, bytes, 12) * symbol_size;
    if (end > bytes.len) return error.BadObject;
    while (at < end) : (at += (1 + @as(usize, bytes[at + 17])) * symbol_size) {
        // A static symbol that has more to it and the value 0 names a section.
        const section = number(u16, bytes, at + 12);
        if (bytes[at + 16] != 3 or bytes[at + 17] == 0 or number(u32, bytes, at + 8) != 0 or section == 0 or section > sections) continue;
        const sum = bytes[at + symbol_size + 8 ..][0..4];
        // Sections of zeros have none.
        if (std.mem.allEqual(u8, sum, 0)) continue;
        const place = header + (section - 1) * section_size;
        const data = number(u32, bytes, place + 20);
        std.mem.writeInt(u32, sum, Sum.hash(bytes[data..][0..number(u32, bytes, place + 16)]), .little);
    }
}

fn number(T: type, bytes: []const u8, at: usize) usize {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

const max_object = 64 * 1024 * 1024;
const max_manifest = 64 * 1024 * 1024;

/// Sets the inodes and times in every manifest: to those of the files in `lib`,
/// or without it, to none. Leaves alone what it cannot read, which Zig then
/// builds again.
fn stamp(init: std.process.Init, cache: std.Io.Dir, lib: ?std.Io.Dir) !void {
    const a = init.arena.allocator();
    const io = init.io;
    var known: std.StringHashMapUnmanaged(?std.Io.File.Stat) = .empty;
    var manifests = try cache.openDir(io, "h", .{ .iterate = true });
    defer manifests.close(io);
    var it = manifests.iterate();
    files: while (try it.next(io)) |file| {
        const bytes = try manifests.readFileAlloc(io, file.name, a, .limited(max_manifest));
        var entries: Entries = .{ .bytes = bytes };
        while (entries.next() catch continue :files) |entry| {
            entry.file.inode = 0;
            entry.file.mtime = 0;
            if (entry.file.flags.prefix != lib_prefix) continue;
            const root = lib orelse continue;
            const seen = try known.getOrPut(a, entry.path);
            if (!seen.found_existing) seen.value_ptr.* = root.statFile(io, entry.path, .{}) catch null;
            const stat = seen.value_ptr.* orelse continue;
            entry.file.inode = stat.inode;
            entry.file.mtime = @intCast(stat.mtime.toNanoseconds());
        }
        try manifests.writeFile(io, .{ .sub_path = file.name, .data = bytes });
    }
}

/// A cached build, with the paths of its manifest and of the files it made.
const Result = struct {
    manifest: []const u8,
    place: []const u8,
    kind: enum {
        /// Compiled from Zig, with a library of it.
        zig,
        library,
        /// Objects that only libraries use. Programs link the startup objects,
        /// such as `crt1.o`, by themselves.
        part,
        other,
    },
};

fn results(init: std.process.Init, cache: std.Io.Dir) ![]const Result {
    const a = init.arena.allocator();
    const io = init.io;
    var found: std.ArrayList(Result) = .empty;
    var manifests = try cache.openDir(io, "h", .{ .iterate = true });
    defer manifests.close(io);
    var it = manifests.iterate();
    files: while (try it.next(io)) |file| {
        // Zig names a result after its manifest's name and the files listed.
        var digest: Cache.BinDigest = undefined;
        _ = std.fmt.hexToBytes(&digest, file.name) catch continue :files;
        var hasher = Cache.hasher_init;
        hasher.update(&digest);
        var entries: Entries = .{ .bytes = try manifests.readFileAlloc(io, file.name, a, .limited(max_manifest)) };
        while (entries.next() catch continue :files) |entry| hasher.update(&entry.file.digest);
        hasher.final(&digest);
        const place = try std.fmt.allocPrint(a, "o/{s}", .{Cache.binToHex(digest)});
        const kind = try kindOf(io, cache, place) orelse continue;
        try found.append(a, .{ .manifest = try std.fmt.allocPrint(a, "h/{s}", .{file.name}), .place = place, .kind = kind });
    }
    return found.items;
}

fn kindOf(io: std.Io, cache: std.Io.Dir, place: []const u8) !?@FieldType(Result, "kind") {
    var dir = cache.openDir(io, place, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var kind: @FieldType(Result, "kind") = .part;
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        const extension = std.fs.path.extension(file.name);
        if (std.mem.find(u8, file.name, "_zcu.") != null) return .zig;
        if (std.mem.eql(u8, extension, ".a") or std.mem.eql(u8, extension, ".lib")) {
            kind = .library;
        } else if (kind == .part and (!std.mem.startsWith(u8, extension, ".o") or std.mem.find(u8, file.name, "crt") != null)) {
            kind = .other;
        }
    }
    return kind;
}

fn discard(io: std.Io, cache: std.Io.Dir, result: Result) !void {
    try cache.deleteFile(io, result.manifest);
    try cache.deleteTree(io, result.place);
}

fn run(init: std.process.Init, command: []const []const u8) !u8 {
    const a = init.arena.allocator();
    const argv = try a.dupe([]const u8, command);
    // Six starts the toolchain's programs on Windows by such short names too.
    if (builtin.os.tag == .windows and std.fs.path.extension(argv[0]).len == 0) argv[0] = try std.mem.concat(a, u8, &.{ argv[0], ".exe" });
    var child = try std.process.spawn(init.io, .{ .argv = argv });
    return finish(init.io, &child);
}

fn finish(io: std.Io, child: *std.process.Child) !u8 {
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}

fn expect(code: u8) !void {
    if (code != 0) return error.ZigFailed;
}
