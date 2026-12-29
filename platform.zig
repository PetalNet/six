const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Str = []const u8;
const Sha = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const Cache = @import("cache.zig").Client;

/// What a download is: an archive to unpack, or one file kept as it is, which
/// `executable` also marks as a program.
const Format = enum { @"tar.gz", @"tar.xz", @"tar.zst", file, executable, tar, deb };
pub const Request = union(enum) {
    fetch: struct { url: Str, sha256: Str, strip: u8 = 0, format: Format = .@"tar.gz" },
    text: struct { path: ?Str = null, bytes: Str = "", executable: bool = false },
    /// A project directory, as the archive the driver made of it.
    tree: struct { bytes: Str },
    run: struct {
        argv: []const Str,
        env: []const struct { name: Str, value: Str },
        inputs: []const struct { key: Str, output: Str, path: Str },
        output: Str,
        capture: bool,
        root: enum { work, readonly, writable } = .work,
        tree: ?Str = null,
    },
};

fn relative(path: Str) !void {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eql(u8, part, ".") or eql(u8, part, "..")) return error.InvalidPath;
    }
}

fn digest(s: Str) !void {
    if (s.len != 64) return error.BadDigest;
    for (s) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return error.BadDigest,
    };
}

/// The files of a Debian package: the member `data.tar*` of its `ar` archive.
fn debian(bytes: Str) !struct { Str, Format } {
    if (!std.mem.startsWith(u8, bytes, "!<arch>\n")) return error.InvalidArchive;
    var at: usize = 8;
    while (at + 60 <= bytes.len) {
        const header = bytes[at..][0..60];
        if (!eql(u8, header[58..], "`\n")) return error.InvalidArchive;
        const size = std.fmt.parseInt(usize, std.mem.trimEnd(u8, header[48..58], " "), 10) catch return error.InvalidArchive;
        at += 60;
        if (size > bytes.len - at) return error.InvalidArchive;
        const name = std.mem.trimEnd(u8, header[0..16], " /");
        inline for (.{ Format.tar, Format.@"tar.gz", Format.@"tar.xz", Format.@"tar.zst" }, .{ "data.tar", "data.tar.gz", "data.tar.xz", "data.tar.zst" }) |inner, member| {
            if (eql(u8, name, member)) return .{ bytes[at..][0..size], inner };
        }
        at += size + (size & 1);
    }
    return error.InvalidArchive;
}

fn unpack(io: Io, dir: Dir, archive: Str, strip: u8, outer: Format) !void {
    const bytes, const format = if (outer == .deb) try debian(archive) else .{ archive, outer };
    var compressed = Io.Reader.fixed(bytes);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gzip: std.compress.flate.Decompress = undefined;
    var xz: std.compress.xz.Decompress = undefined;
    var zstd: std.compress.zstd.Decompress = undefined;
    const alloc = std.heap.page_allocator;
    const buffer = try alloc.alloc(u8, if (format == .@"tar.zst") std.compress.zstd.default_window_len + std.compress.zstd.block_size_max else 0);
    defer alloc.free(buffer);
    const input: *Io.Reader = switch (format) {
        .tar => &compressed,
        .@"tar.gz" => blk: {
            gzip = std.compress.flate.Decompress.init(&compressed, .gzip, &window);
            break :blk &gzip.reader;
        },
        .@"tar.xz" => blk: {
            xz = try std.compress.xz.Decompress.init(&compressed, alloc, &.{});
            break :blk &xz.reader;
        },
        .@"tar.zst" => blk: {
            zstd = std.compress.zstd.Decompress.init(&compressed, buffer, .{});
            break :blk &zstd.reader;
        },
        .file, .executable, .deb => unreachable,
    };
    defer if (format == .@"tar.xz") xz.deinit();
    var name: [4096]u8 = undefined;
    var link: [4096]u8 = undefined;
    var buf_tar: [16384]u8 = undefined;
    var stream = input.limited(.limited(2 << 30), &buf_tar);
    var tar = std.tar.Iterator.init(&stream.interface, .{ .file_name_buffer = &name, .link_name_buffer = &link });
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var links: std.StringArrayHashMapUnmanaged(Str) = .empty;
    var entries: usize = 0;
    while (try tar.next()) |entry| {
        entries += 1;
        if (entries > 200_000) return error.ArchiveTooLarge;
        // Archives made from inside a directory name every entry `./…`.
        var path = std.mem.trimEnd(u8, entry.name, "/");
        if (eql(u8, path, ".")) continue;
        if (std.mem.startsWith(u8, path, "./")) path = path[2..];
        try relative(path);
        for (0..strip) |_| {
            const i = std.mem.indexOfScalar(u8, path, '/') orelse {
                if (entry.kind != .directory) return error.MissingPrefix;
                path = "";
                break;
            };
            path = path[i + 1 ..];
        }
        if (path.len == 0) continue;
        switch (entry.kind) {
            .sym_link => {
                if (std.fs.path.isAbsolute(entry.link_name)) return error.UnsafeLink;
                const target = try std.fs.path.resolveAllocPosix(a, &.{ std.fs.path.dirname(path) orelse ".", entry.link_name });
                relative(target) catch return error.UnsafeLink;
                if (links.contains(path)) return error.UnsafeLink;
                try links.put(a, try a.dupe(u8, path), target);
            },
            .directory => try dir.createDirPath(io, path),
            .file => {
                if (entry.size > 2 << 30) return error.ArchiveTooLarge;
                if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
                const file = try dir.createFile(io, path, .{ .exclusive = true });
                defer file.close(io);
                var buf: [16384]u8 = undefined;
                var writer = file.writer(io, &buf);
                try tar.streamRemaining(entry, &writer.interface);
                try writer.interface.flush();
                try file.setPermissions(io, .fromMode(if (entry.mode & 0o111 != 0) 0o755 else 0o644));
                try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
            },
        }
    }
    // Zig 0.17's XZ reader does not implement discard.
    var tail: [4096]u8 = undefined;
    while (try stream.interface.readSliceShort(&tail) == tail.len) {}
    if (stream.remaining == .nothing) return error.ArchiveTooLarge;
    // Resolve chains without ever creating a host symlink. A directory
    // containing another link could expand recursively or depend on order.
    // An entry below a link would be written through it, and where it lands would
    // depend on which of the two the archive lists first.
    for (links.keys()) |path| {
        var parent = std.fs.path.dirname(path);
        while (parent) |above| : (parent = std.fs.path.dirname(above)) {
            if (links.contains(above)) return error.UnsafeLink;
        }
    }
    // A link whose target appears only once another link exists waits for a
    // later pass, so the order of the archive does not decide the result.
    var waiting = links.count();
    var done = try a.alloc(bool, waiting);
    @memset(done, false);
    while (waiting != 0) {
        const before = waiting;
        for (links.keys(), links.values(), 0..) |path, first, i| {
            if (done[i]) continue;
            var target = first;
            var hops: usize = 0;
            while (links.get(target)) |next| {
                hops += 1;
                if (hops > 40) return error.UnsafeLink;
                target = next;
            }
            const stat = dir.statFile(io, target, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            if (stat.kind == .directory) {
                for (links.keys()) |p| if (std.mem.startsWith(u8, p, target) and p.len > target.len and p[target.len] == '/') return error.UnsafeLink;
            }
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
            try transfer(io, dir, target, dir, path, .archive, 0);
            done[i] = true;
            waiting -= 1;
        }
        // What is left points at paths the archive does not hold; such a link
        // stays absent, as it could not be read either.
        if (waiting == before) break;
    }
}

const Transfer = enum { archive, link, copy, publish };
/// Names in a store entry that no step may give its output: a download or a
/// text, and the content digest stored next to a step's output.
const reserved = [_]Str{ "source", "digest" };
/// Set when the cache let an exchange time out; the worker says so after the key.
var stalled = false;

fn normalizeDirs(io: Io, alloc: Allocator, dir: Dir) !void {
    var walker = try dir.walk(alloc);
    defer walker.deinit();
    const epoch: Dir.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } };
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) try dir.setTimestamps(io, entry.path, epoch);
    }
    try dir.setTimestamps(io, ".", epoch);
}

fn transfer(io: Io, src: Dir, from: Str, dst: Dir, to: Str, mode: Transfer, depth: usize) anyerror!void {
    if (depth > 128) return error.TreeTooDeep;
    const st = try src.statFile(io, from, .{ .follow_symlinks = false });
    switch (st.kind) {
        .directory => {
            const in = try src.openDir(io, from, .{ .iterate = true, .follow_symlinks = false });
            defer in.close(io);
            if (mode == .archive) try dst.createDir(io, to, .default_dir) else try dst.createDirPath(io, to);
            const out = try dst.openDir(io, to, .{ .follow_symlinks = false });
            defer out.close(io);
            var it = in.iterate();
            while (try it.next(io)) |entry| try transfer(io, in, entry.name, out, entry.name, mode, depth + 1);
            if (mode == .publish) try dst.setTimestamps(io, to, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
        },
        .file => {
            if (mode == .archive) return src.hardLink(from, dst, to, io, .{});
            if (mode == .link) {
                dst.deleteFile(io, to) catch |err| if (err != error.FileNotFound) return err;
                return src.hardLink(from, dst, to, io, .{});
            }
            const permissions: Io.File.Permissions = .fromMode(if (st.permissions.toMode() & 0o111 != 0) 0o755 else 0o644);
            try src.copyFile(from, dst, to, io, .{ .permissions = permissions, .replace = mode == .copy });
            try dst.setTimestamps(io, to, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
        },
        else => return error.InvalidTreeEntry,
    }
}

fn restoreAccess(io: Io, parent: Dir, path: Str) !void {
    try parent.setFilePermissions(io, path, .fromMode(0o700), .{ .follow_symlinks = false });
    const dir = try parent.openDir(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) try restoreAccess(io, dir, entry.name);
    }
}

fn clean(io: Io, dir: Dir, path: Str) !void {
    dir.deleteTree(io, path) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {
            try restoreAccess(io, dir, path);
            try dir.deleteTree(io, path);
        },
        else => return err,
    };
}

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}

// Each child contributes a NUL-terminated name and a fixed-size digest.
// Store trees contain only directories and regular files, never links.
fn visible(alloc: Allocator, io: Io, dir: Dir, path: Str) anyerror![32]u8 {
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    var hash = Sha.init(.{});
    switch (stat.kind) {
        .file => {
            hash.update(if (stat.permissions.toMode() & 0o111 != 0) "x" else "f");
            const file = try dir.openFile(io, path, .{});
            defer file.close(io);
            var buf: [16384]u8 = undefined;
            var pos: u64 = 0;
            while (true) {
                const n = try file.readPositional(io, &.{&buf}, pos);
                if (n == 0) break;
                hash.update(buf[0..n]);
                pos += n;
            }
        },
        .directory => {
            hash.update("d");
            const child = try dir.openDir(io, path, .{ .iterate = true });
            defer child.close(io);
            var it = child.iterate();
            var names: std.ArrayList(Str) = .empty;
            while (try it.next(io)) |entry| try names.append(alloc, try alloc.dupe(u8, entry.name));
            std.mem.sort(Str, names.items, {}, less);
            for (names.items) |name| {
                hash.update(name);
                hash.update("\x00");
                hash.update(&try visible(alloc, io, child, name));
            }
        },
        else => return error.InvalidInput,
    }
    return hash.finalResult();
}

pub const Store = struct {
    io: Io,
    alloc: Allocator,
    dir: Dir,
    copy_root: bool = false,
    cache: ?Cache = null,

    fn download(s: Store, req: Request, dest: Dir) !void {
        const f = req.fetch;
        if (!std.mem.startsWith(u8, f.url, "https://")) return error.InsecureUrl;
        // Each worker owns one request. Bound the whole transfer, including DNS.
        const linux = std.os.linux;
        var timer = std.mem.zeroes(linux.itimerspec);
        timer.it_value.sec = 300;
        if (linux.setitimer(0, &timer, null) != 0) return error.TimerUnavailable;
        defer _ = linux.setitimer(0, &std.mem.zeroes(linux.itimerspec), null);
        var client: std.http.Client = .{ .allocator = s.alloc, .io = s.io };
        defer client.deinit();
        var buf = Io.Writer.fixed(try std.heap.page_allocator.alloc(u8, 512 << 20));
        defer std.heap.page_allocator.free(buf.buffer);
        const response = try client.fetch(.{ .location = .{ .url = f.url }, .response_writer = &buf, .redirect_behavior = .init(5) });
        if (response.status != .ok) return error.DownloadFailed;
        var hash: [32]u8 = undefined;
        Sha.hash(buf.buffered(), &hash, .{});
        if (!eql(u8, &std.fmt.bytesToHex(hash, .lower), f.sha256)) return error.HashMismatch;
        if (f.format == .file or f.format == .executable) return dest.writeFile(s.io, .{ .sub_path = "source", .data = buf.buffered(), .flags = .{ .permissions = .fromMode(if (f.format == .file) 0o644 else 0o755) } });
        const src = try dest.createDirPathOpen(s.io, "source", .{ .open_options = .{ .iterate = true } });
        defer src.close(s.io);
        try unpack(s.io, src, buf.buffered(), f.strip, f.format);
        try normalizeDirs(s.io, s.alloc, src);
    }

    fn run(s: Store, req: Request, tmp: Dir, dest: Dir) !void {
        const a = req.run;
        const io = s.io;
        const gpa = s.alloc;
        // A sandbox still starting after its parent dies must never bind a retry's output.
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const out = try tmp.createDirPathOpen(io, "out-" ++ std.fmt.bytesToHex(nonce, .lower), .{});
        defer out.close(io);
        var args: std.ArrayList(Str) = .empty;
        try args.appendSlice(gpa, &.{ "bwrap", "--die-with-parent", "--new-session", "--unshare-all", "--unshare-user", "--disable-userns", "--clearenv" });
        try args.appendSlice(gpa, &.{ "--hostname", "six", "--uid", "0", "--gid", "0", "--cap-drop", "ALL" });
        if (a.root != .work) {
            const root = try tmp.createDirPathOpen(io, "root-" ++ std.fmt.bytesToHex(nonce, .lower), .{ .open_options = .{ .iterate = true } });
            defer root.close(io);
            const path = try root.realPathFileAlloc(io, ".", gpa);
            const upper = "upper-" ++ std.fmt.bytesToHex(nonce, .lower);
            const work = "work-" ++ std.fmt.bytesToHex(nonce, .lower);
            var copy = a.root == .writable and s.copy_root;
            if (a.root == .writable and !copy) {
                try tmp.createDir(io, upper, .default_dir);
                try tmp.createDir(io, work, .default_dir);
                const overlay = [_]Str{ "--overlay-src", path, "--overlay", try tmp.realPathFileAlloc(io, upper, gpa), try tmp.realPathFileAlloc(io, work, gpa), "/" };
                const probe = try std.process.run(gpa, io, .{ .argv = &.{ "bwrap", "--die-with-parent", "--unshare-all", "--unshare-user", "--disable-userns", "--overlay-src", path, "--tmp-overlay", "/", "--ro-bind", try std.process.executablePathAlloc(io, gpa), "/probe", "--", "/probe", "probe" } });
                copy = !probe.term.success();
                if (!copy) try args.appendSlice(gpa, &overlay);
            }
            for (a.inputs) |input| {
                const src = try std.fs.path.join(gpa, &.{ input.key, input.output });
                if (std.fs.path.dirname(input.path)) |parent| try root.createDirPath(io, parent);
                try transfer(io, s.dir, src, root, input.path, if (copy) .copy else .link, 0);
            }
            for ([_]Str{ "dev", "proc", "tmp" }) |mount| try root.createDirPath(io, mount);
            if (a.tree) |tree| try root.createDirPath(io, tree);
            try normalizeDirs(io, gpa, root);
            if (a.root == .readonly or copy) {
                try args.appendSlice(gpa, &.{ if (copy) "--bind" else "--ro-bind", path, "/" });
            }
        }
        try args.appendSlice(gpa, &.{ "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp", "--dir", "/tmp/work", "--chdir", if (a.root == .work) "/tmp/work" else "/" });
        const target = if (a.tree) |tree| try std.fs.path.join(gpa, &.{ "/", tree }) else "/tmp/out";
        try args.appendSlice(gpa, &.{ "--bind", try out.realPathFileAlloc(io, ".", gpa), target });
        if (a.root == .work) {
            for (a.inputs) |input| {
                const src = try std.fs.path.join(gpa, &.{ input.key, input.output });
                const dst = if (input.path[0] == '/') input.path else try std.fs.path.join(gpa, &.{ "/tmp/work", input.path });
                try args.appendSlice(gpa, &.{ "--ro-bind", try s.dir.realPathFileAlloc(io, src, gpa), dst });
            }
        }
        for (a.env) |v| try args.appendSlice(gpa, &.{ "--setenv", v.name, v.value });
        try args.append(gpa, "--");
        try args.appendSlice(gpa, a.argv);
        for (args.items) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        if (a.tree != null) {
            var child = try std.process.spawn(io, .{ .argv = args.items, .stdin = .ignore, .stdout = .{ .file = Io.File.stderr() } });
            if (!(try child.wait(io)).success()) return error.ActionFailed;
            return transfer(io, out, ".", dest, a.output, .publish, 0);
        }
        const result = try std.process.run(gpa, io, .{ .argv = args.items, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(16 << 20) });
        if (result.stderr.len != 0) try Io.File.stderr().writeStreamingAll(io, result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            // What a failed step wrote to its output is often all it said about why.
            if (result.stdout.len != 0) try Io.File.stderr().writeStreamingAll(io, result.stdout);
            return error.ActionFailed;
        }
        // Never publish the directory the guest could write to.
        var executable = false;
        const bytes = if (a.capture) result.stdout else blk: {
            const stat = try out.statFile(io, a.output, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.InvalidOutput;
            executable = stat.permissions.toMode() & 0o111 != 0;
            break :blk try out.readFileAlloc(io, a.output, gpa, .limited(512 << 20));
        };
        try dest.writeFile(io, .{ .sub_path = a.output, .data = bytes, .flags = .{ .exclusive = true, .permissions = .fromMode(if (executable) 0o755 else 0o644) } });
    }

    fn restore(s: Store, cache: Cache, key: [64]u8, tmp: Dir, output: Str, tree: bool) !bool {
        defer tmp.deleteFile(s.io, "download") catch {};
        const bytes = try cache.get(key, tmp);
        defer std.posix.munmap(@alignCast(bytes));
        const dest = try tmp.createDirPathOpen(s.io, "result", .{ .open_options = .{ .iterate = true } });
        defer dest.close(s.io);
        try unpack(s.io, dest, bytes, 0, .tar);
        var it = dest.iterate();
        while (try it.next(s.io)) |entry| if (!eql(u8, entry.name, output)) return error.InvalidOutput;
        const stat = try dest.statFile(s.io, output, .{ .follow_symlinks = false });
        if (stat.kind != if (tree) Io.File.Kind.directory else Io.File.Kind.file) return error.InvalidOutput;
        try normalizeDirs(s.io, s.alloc, dest);
        return true;
    }

    /// What an action can see of an input, as 32 bytes for its key.
    fn content(s: Store, key: Str, output: Str) ![32]u8 {
        // The key of a download or a text already names its bytes, so an action
        // can be found in a cache before its toolchain is on this machine.
        if (eql(u8, output, "source") or std.mem.startsWith(u8, output, "source/")) {
            var hash = Sha.init(.{});
            hash.update("source:");
            hash.update(key);
            hash.update(output);
            return hash.finalResult();
        }
        const path = try std.fs.path.join(s.alloc, &.{ key, output });
        // The whole output of a step was hashed once, when it was stored.
        if (std.mem.indexOfScalar(u8, output, '/') == null) {
            try s.dir.access(s.io, path, .{});
            var hex: [64]u8 = undefined;
            var bytes: [32]u8 = undefined;
            if (s.dir.readFile(s.io, try std.fs.path.join(s.alloc, &.{ key, "digest" }), &hex)) |found| {
                if (found.len == 64) return (try std.fmt.hexToBytes(&bytes, found))[0..32].*;
            } else |err| if (err != error.FileNotFound) return err;
        }
        return visible(s.alloc, s.io, s.dir, path);
    }

    fn execute(s: Store, req: Request) ![64]u8 {
        const io = s.io;
        const dir = s.dir;
        const key = try actionKey(s, req);
        const lock = try dir.createFile(io, "lock-" ++ key, .{ .lock = .exclusive, .truncate = false });
        defer lock.close(io);
        const stage = "pending-" ++ key;
        try clean(io, dir, stage);
        if (dir.access(io, &key, .{})) |_| return key else |err| if (err != error.FileNotFound) return err;
        const tmp = try dir.createDirPathOpen(io, stage, .{});
        defer clean(io, dir, stage) catch {};
        defer tmp.close(io);
        // A cache that fails in any way, or a result that does not unpack, is a miss.
        // One that stalls is not asked again, by this step or by the rest of the build.
        var cache = if (req == .run) s.cache else null;
        const restored = if (cache) |c| s.restore(c, key, tmp, req.run.output, req.run.tree != null) catch |err| blk: {
            if (err == error.Timeout) {
                stalled = true;
                cache = null;
            }
            break :blk false;
        } else false;
        if (!restored) try clean(io, tmp, "result");
        const dest = try tmp.createDirPathOpen(io, "result", .{ .open_options = .{ .iterate = true } });
        defer dest.close(io);
        if (!restored) switch (req) {
            .fetch => try s.download(req, dest),
            .text => |t| try dest.writeFile(io, .{ .sub_path = "source", .data = t.bytes, .flags = .{ .permissions = .fromMode(if (t.executable) 0o755 else 0o644) } }),
            .tree => |t| {
                const source = try dest.createDirPathOpen(io, "source", .{ .open_options = .{ .iterate = true } });
                defer source.close(io);
                try unpack(io, source, t.bytes, 0, .tar);
                try normalizeDirs(io, s.alloc, source);
            },
            .run => {
                try s.run(req, tmp, dest);
                if (cache) |c| c.put(key, dest, tmp) catch |err| {
                    std.debug.print("cache upload: {s}\n", .{@errorName(err)});
                    if (err == error.Timeout) stalled = true;
                };
            },
        };
        try dest.setTimestamps(io, if (req == .run) req.run.output else "source", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 0 } } });
        if (req == .run) {
            const seen = try visible(s.alloc, io, dest, req.run.output);
            try dest.writeFile(io, .{ .sub_path = "digest", .data = &std.fmt.bytesToHex(seen, .lower), .flags = .{ .exclusive = true } });
        }
        try tmp.rename("result", dir, &key, io);
        return key;
    }
};

pub fn actionKey(s: Store, req: Request) ![64]u8 {
    var hash = Sha.init(.{});
    hash.update("six:2:linux:" ++ @tagName(@import("builtin").cpu.arch) ++ ":");
    switch (req) {
        .text => |t| {
            hash.update(if (t.executable) "executable:" else "text:");
            hash.update(t.bytes);
        },
        .tree => |t| {
            hash.update("tree:");
            hash.update(t.bytes);
        },
        .fetch => |f| {
            try digest(f.sha256);
            if ((f.format == .file or f.format == .executable) and f.strip != 0) return error.InvalidStrip;
            hash.update(@tagName(f.format));
            hash.update(":");
            hash.update(&.{f.strip});
            hash.update(f.sha256);
        },
        .run => |a| {
            hash.update("run:");
            var command = a;
            command.inputs = &.{};
            hash.update(try std.json.Stringify.valueAlloc(s.alloc, command, .{}));
            // Checked here, before a result for this request could come from a cache.
            try relative(a.output);
            if (std.mem.indexOfScalar(u8, a.output, '/') != null) return error.InvalidOutput;
            for (reserved) |name| if (eql(u8, a.output, name)) return error.InvalidOutput;
            if (a.argv.len == 0) return error.NoCommand;
            if (a.tree) |tree| {
                if (a.capture) return error.InvalidTreeOutput;
                try relative(tree);
                var parts = std.mem.splitScalar(u8, tree, '/');
                const top = parts.first();
                inline for (.{ "proc", "dev" }) |own| if (eql(u8, top, own)) return error.InvalidTreeOutput;
                if (a.root == .work and eql(u8, top, "tmp")) return error.InvalidTreeOutput;
            }
            for (a.env) |v| if (v.name.len == 0 or std.mem.indexOfAny(u8, v.name, "=\x00") != null or std.mem.indexOfScalar(u8, v.value, 0) != null) return error.InvalidEnvironment;
            for (a.argv) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
            for (a.inputs) |input| {
                try digest(input.key);
                try relative(input.output);
                // The digest stored beside an output stands for that output in a key, so it is never an input itself.
                if (eql(u8, input.output, "digest")) return error.InvalidInput;
                if (a.root == .work and std.mem.startsWith(u8, input.path, "/")) {
                    // An absolute path is a read-only mount outside the work directory.
                    const path = input.path[1..];
                    try relative(path);
                    var parts = std.mem.splitScalar(u8, path, '/');
                    const top = parts.first();
                    inline for (.{ "proc", "dev", "tmp" }) |own| if (eql(u8, top, own)) return error.InvalidPath;
                    // A mount in the tree a step publishes would leave an entry the step did not write.
                    // One above it would hide the tree from the step altogether.
                    if (a.tree) |tree| {
                        const longer, const shorter = if (path.len >= tree.len) .{ path, tree } else .{ tree, path };
                        if (std.mem.startsWith(u8, longer, shorter) and (longer.len == shorter.len or longer[shorter.len] == '/')) return error.InvalidPath;
                    }
                } else if (a.root == .work or !eql(u8, input.path, ".")) try relative(input.path);
                hash.update(input.path);
                hash.update("\x00");
                hash.update(&try s.content(input.key, input.output));
            }
        },
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

fn resolve(io: Io, alloc: Allocator, repo: Str, selector: Str, op: Str) !void {
    if (std.mem.countScalar(u8, repo, '/') != 1) return error.InvalidPackage;
    for ([_]Str{ repo, selector }) |part| {
        try relative(part);
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "./_-", c) == null) return error.InvalidPackage;
    }
    var client: std.http.Client = .{ .io = io, .allocator = alloc };
    defer client.deinit();
    var buf = Io.Writer.fixed(try std.heap.page_allocator.alloc(u8, 512 << 20));
    defer std.heap.page_allocator.free(buf.buffer);
    if (eql(u8, op, "release")) {
        const api = try std.fmt.allocPrint(alloc, "https://github.com/{s}/releases/latest/download/six-package", .{repo});
        const response = try client.fetch(.{ .location = .{ .url = api }, .response_writer = &buf, .redirect_behavior = .init(5) });
        if (response.status == .not_found) return;
        if (response.status == .forbidden or response.status == .too_many_requests) return error.GitHubRateLimited;
        if (response.status != .ok) return error.ReleaseUnavailable;
        if (buf.buffered().len > 1024) return error.InvalidRelease;
        const path = std.mem.trimEnd(u8, buf.buffered(), "\r\n");
        try relative(path);
        const slash = std.mem.indexOfScalar(u8, path, '/') orelse return error.InvalidRelease;
        for (path[0..slash]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._-", c) == null) return error.InvalidTag;
        const asset = path[slash + 1 ..];
        if (asset.len < 40 or asset.len > 52 or !std.mem.endsWith(u8, asset, ".tar.zst")) return error.InvalidRelease;
        for (asset[0 .. asset.len - 8]) |c| if (!std.ascii.isAlphanumeric(c)) return error.InvalidRelease;
        const url = try std.fmt.allocPrint(alloc, "https://github.com/{s}/releases/download/{s}", .{ repo, path });
        return Io.File.stdout().writeStreamingAll(io, url);
    }
    if (eql(u8, op, "refs")) {
        // Git's v0 advertisement lists all branches and tags in one request.
        const api = try std.fmt.allocPrint(alloc, "https://github.com/{s}.git/info/refs?service=git-upload-pack", .{repo});
        const response = try client.fetch(.{ .location = .{ .url = api }, .response_writer = &buf, .redirect_behavior = .not_allowed });
        if (response.status == .forbidden or response.status == .too_many_requests) return error.GitHubRateLimited;
        if (response.status != .ok) return error.RefsUnavailable;
        var packets: Str = buf.buffered();
        var rows: std.ArrayList(u8) = .empty;
        while (packets.len >= 4) {
            const n = try std.fmt.parseInt(u16, packets[0..4], 16);
            if (n == 0) {
                packets = packets[4..];
                continue;
            }
            if (n < 5 or n > packets.len) return error.InvalidRefs;
            const row = std.mem.sliceTo(packets[4..n], 0);
            packets = packets[n..];
            if (std.mem.startsWith(u8, row, "# service=")) continue;
            if (row.len < 42 or row[40] != ' ') return error.InvalidRefs;
            for (row[0..40]) |c| if (!std.ascii.isHex(c)) return error.InvalidRevision;
            const ref = std.mem.trimEnd(u8, row[41..], "\n");
            if (!std.mem.startsWith(u8, ref, "refs/heads/") and !std.mem.startsWith(u8, ref, "refs/tags/") and !eql(u8, ref, "HEAD")) continue;
            if (std.mem.indexOfAny(u8, ref, "\t\r\n") != null or !std.unicode.utf8ValidateSlice(ref)) continue;
            try rows.print(alloc, "{s}\t{s}\n", .{ ref, row[0..40] });
        }
        if (packets.len != 0) return error.InvalidRefs;
        return Io.File.stdout().writeStreamingAll(io, rows.items);
    }
    if (selector.len != 40) return error.InvalidRevision;
    for (selector) |c| if (!std.ascii.isHex(c)) return error.InvalidRevision;
    const url = try std.fmt.allocPrint(alloc, "https://codeload.github.com/{s}/tar.gz/{s}", .{ repo, selector });
    const archive = try client.fetch(.{ .location = .{ .url = url }, .response_writer = &buf, .redirect_behavior = .not_allowed });
    if (archive.status == .forbidden or archive.status == .too_many_requests) return error.GitHubRateLimited;
    if (archive.status != .ok) return error.DownloadFailed;
    var sha: [32]u8 = undefined;
    Sha.hash(buf.buffered(), &sha, .{});
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(alloc, "{s}\t{x}", .{ selector, sha }));
}

pub fn main(init: std.process.Init) !void {
    // A driver that is killed takes its steps with it: this process, and through
    // it the sandbox, which dies with its parent in turn.
    const driver = std.os.linux.getppid();
    _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_PDEATHSIG), @intFromEnum(std.os.linux.SIG.KILL), 0, 0, 0);
    if (std.os.linux.getppid() != driver) return error.DriverGone;
    _ = std.os.linux.syscall1(.umask, 0o022);
    // Every sandbox gets the same limits on open files, whatever the caller's shell had.
    var files: std.os.linux.rlimit = undefined;
    if (std.os.linux.getrlimit(.NOFILE, &files) == 0) {
        files.cur = @min(files.max, 65536);
        files.max = files.cur;
        _ = std.os.linux.setrlimit(.NOFILE, &files);
    }
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len == 2 and eql(u8, args[1], "probe")) return;
    if (args.len == 4 and (eql(u8, args[1], "resolve") or eql(u8, args[1], "refs") or eql(u8, args[1], "release"))) {
        var timer = std.mem.zeroes(std.os.linux.itimerspec);
        timer.it_value.sec = 300;
        if (std.os.linux.setitimer(0, &timer, null) != 0) return error.TimerUnavailable;
        return resolve(init.io, alloc, args[2], args[3], args[1]);
    }
    const copy = args.len == 4 and eql(u8, args[3], "--copy-root");
    if (args.len != 3 and !copy) return error.ExpectedStoreAndRequestFile;
    const dir = try Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer dir.close(init.io);
    const data = try Dir.cwd().readFileAlloc(init.io, args[2], alloc, .limited((512 << 20) + 1));
    // Project files use a one-byte header and unescaped binary data: a file's
    // mode, or 2 for the archive of a directory.
    const req: Request = if (data.len != 0 and data[0] <= 1)
        .{ .text = .{ .bytes = data[1..], .executable = data[0] == 1 } }
    else if (data.len != 0 and data[0] == 2)
        .{ .tree = .{ .bytes = data[1..] } }
    else
        try std.json.parseFromSliceLeaky(Request, alloc, data, .{});
    const store: Store = .{
        .dir = dir,
        .io = init.io,
        .alloc = alloc,
        .copy_root = copy or init.environ_map.get("SIX_COPY_ROOT") != null,
        .cache = if (req == .run) try Cache.init(init.io, alloc, init.environ_map) else null,
    };
    const key = try store.execute(req);
    try Io.File.stdout().writeStreamingAll(init.io, &key);
    if (stalled) try Io.File.stdout().writeStreamingAll(init.io, "T");
}

test "archive keys pin content and strip count, independent of mirror" {
    const store: Store = .{ .dir = Dir.cwd(), .io = std.testing.io, .alloc = std.testing.allocator };
    var req: Request = .{ .fetch = .{ .url = "https://a", .sha256 = "b01db7535d2b3389ebfe386d693a69e6e4c0e070f6d238fd27dc071ce7656414", .strip = 1 } };
    const key = try actionKey(store, req);
    if (@import("builtin").cpu.arch == .x86_64) try std.testing.expectEqualStrings("68dba0b26de4e5f5fe1b64e2e5a3f3df2d3c01b29179ae60925347acc35a7bfd", &key);
    req.fetch.url = "https://b";
    try std.testing.expectEqual(key, try actionKey(store, req));
    req.fetch.strip = 0;
    try std.testing.expect(!eql(u8, &key, &try actionKey(store, req)));
    // The same bytes kept as a file and as a program are two results, and neither has directories to strip.
    req.fetch.format = .file;
    const file = try actionKey(store, req);
    req.fetch.format = .executable;
    try std.testing.expect(!eql(u8, &file, &try actionKey(store, req)));
    req.fetch.strip = 1;
    try std.testing.expectError(error.InvalidStrip, actionKey(store, req));
}

test "action keys depend on file bytes and executable mode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const store: Store = .{ .dir = tmp.dir, .io = io, .alloc = arena.allocator() };
    const key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try tmp.dir.createDirPath(io, key);
    const req: Request = .{ .run = .{
        .argv = &.{"./tool"},
        .env = &.{},
        .output = "log",
        .capture = true,
        .inputs = &.{.{ .path = "tool", .key = key, .output = "file" }},
    } };
    const path = key ++ "/file";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "ab" });
    const first = try actionKey(store, req);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "ba" });
    const second = try actionKey(store, req);
    try std.testing.expect(!eql(u8, &first, &second));
    try tmp.dir.setFilePermissions(io, path, .fromMode(0o755), .{});
    const third = try actionKey(store, req);
    try std.testing.expect(!eql(u8, &second, &third));
    // The digest stored with a step's output stands in for its bytes.
    try tmp.dir.writeFile(io, .{ .sub_path = key ++ "/digest", .data = &@as([64]u8, @splat('0')) });
    const stored = try actionKey(store, req);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "other" });
    try std.testing.expect(!eql(u8, &third, &stored) and eql(u8, &stored, &try actionKey(store, req)));

    // A download or a text is keyed by its own key and the path, present or not.
    var source = req;
    source.run.inputs = &.{.{ .path = "/usr/bin/tool", .key = key, .output = "source/bin/tool" }};
    const absent = try actionKey(store, source);
    try tmp.dir.createDirPath(io, key ++ "/source/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = key ++ "/source/bin/tool", .data = "tool" });
    try std.testing.expect(eql(u8, &absent, &try actionKey(store, source)));
    source.run.inputs = &.{.{ .path = "/usr/bin/tool", .key = key, .output = "source/bin/other" }};
    try std.testing.expect(!eql(u8, &absent, &try actionKey(store, source)));

    // No step may write where a download goes, mount over the sandbox's own
    // directories, or use an absolute path in an assembled root.
    for ([_]Str{ "/tmp/out/log", "/proc/1", "/dev", "//usr", "/usr/../tmp" }) |mount| {
        source.run.inputs = &.{.{ .path = mount, .key = key, .output = "file" }};
        try std.testing.expectError(error.InvalidPath, actionKey(store, source));
    }
    source.run.inputs = &.{.{ .path = "/usr", .key = key, .output = "file" }};
    source.run.root = .readonly;
    try std.testing.expectError(error.InvalidPath, actionKey(store, source));
    for (reserved) |name| {
        source = req;
        source.run.output = name;
        try std.testing.expectError(error.InvalidOutput, actionKey(store, source));
    }
    // A name the sandbox could not set, or a NUL it could not pass on, is refused before anything runs.
    for ([_]struct { Str, Str }{ .{ "", "v" }, .{ "A=B", "v" }, .{ "A\x00", "v" }, .{ "A", "v\x00" } }) |pair| {
        source = req;
        source.run.env = &.{.{ .name = pair[0], .value = pair[1] }};
        try std.testing.expectError(error.InvalidEnvironment, actionKey(store, source));
    }
    source = req;
    source.run.argv = &.{ "tool", "a\x00b" };
    try std.testing.expectError(error.InvalidArgument, actionKey(store, source));
    // The stored digest cannot be mounted in place of the output it describes.
    source = req;
    source.run.inputs = &.{.{ .path = "tool", .key = key, .output = "digest" }};
    try std.testing.expectError(error.InvalidInput, actionKey(store, source));
    // Nothing is mounted inside the tree a step publishes.
    source = req;
    source.run.capture = false;
    source.run.tree = "out/tree";
    for ([_]Str{ "/out/tree", "/out/tree/lib", "/out" }) |mount| {
        source.run.inputs = &.{.{ .path = mount, .key = key, .output = "file" }};
        try std.testing.expectError(error.InvalidPath, actionKey(store, source));
    }
    source.run.inputs = &.{.{ .path = "/out/trees", .key = key, .output = "file" }};
    _ = try actionKey(store, source);
}

test "materialize forward link chains without creating filesystem symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [8192]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var window: [65536]u8 = undefined;
    var gzip = try std.compress.flate.Compress.Raw.init(&out, &window, .gzip);
    var tar: std.tar.Writer = .{ .underlying_writer = &gzip.writer };
    try tar.writeLink("src/bin/first", "../second", .{});
    try tar.writeLink("src/second", "target", .{});
    try tar.writeFileBytes("src/target", "content", .{});
    try tar.writeLink("src/share/doc", "../another-package/doc", .{});
    // A link through a linked directory works whichever of the two comes first.
    try tar.writeLink("src/early", "linked/inner", .{});
    try tar.writeLink("src/linked", "real", .{});
    try tar.writeFileBytes("src/real/inner", "inside", .{});
    try tar.writeLink("src/late", "linked/inner", .{});
    try tar.finishPedantically();
    try gzip.finish();
    try unpack(std.testing.io, tmp.dir, out.buffered(), 1, .@"tar.gz");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "share", .{}));
    for ([_]Str{ "early", "late", "linked/inner" }) |path| try std.testing.expectEqualStrings("inside", try tmp.dir.readFile(std.testing.io, path, &buf));
    const st = try tmp.dir.statFile(std.testing.io, "bin/first", .{ .follow_symlinks = false });
    try std.testing.expect(st.kind == .file);
    try std.testing.expectEqualStrings("content", try tmp.dir.readFile(std.testing.io, "bin/first", &buf));
    // An entry below a link is refused in either order, whether or not the link leads anywhere.
    for ([_][2]Str{ .{ "src/l", "src/l/x" }, .{ "src/l/x", "src/l" } }) |order| {
        for ([_]Str{ "real", "missing" }) |target| {
            out = Io.Writer.fixed(&buf);
            gzip = try std.compress.flate.Compress.Raw.init(&out, &window, .gzip);
            tar = .{ .underlying_writer = &gzip.writer };
            for (order) |path| try tar.writeLink(path, if (path.len == 5) target else "../y", .{});
            try tar.writeFileBytes("src/real/inner", "inside", .{});
            try tar.writeFileBytes("src/y", "y", .{});
            try tar.finishPedantically();
            try gzip.finish();
            var again = std.testing.tmpDir(.{});
            defer again.cleanup();
            try std.testing.expectError(error.UnsafeLink, unpack(std.testing.io, again.dir, out.buffered(), 1, .@"tar.gz"));
        }
    }
}

test "unpack the data member of a Debian package and refuse one without it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var data: [4096]u8 = undefined;
    var out = Io.Writer.fixed(&data);
    var tar: std.tar.Writer = .{ .underlying_writer = &out };
    try tar.writeFileBytes("./usr/lib/libc.so.6", "libc", .{});
    try tar.finishPedantically();
    var buf: [8192]u8 = undefined;
    var deb = Io.Writer.fixed(&buf);
    try deb.writeAll("!<arch>\n");
    // The odd-sized member is followed by one byte of padding.
    for ([_]Str{ "debian-binary", "control.tar.xz", "data.tar" }, [_]Str{ "2.0\n", "odd", out.buffered() }) |name, member| {
        try deb.print("{s:<16}{s:<12}{s:<6}{s:<6}{s:<8}{d:<10}`\n", .{ name, "0", "0", "0", "100644", member.len });
        try deb.writeAll(member);
        if (member.len % 2 == 1) try deb.writeByte('\n');
    }
    const io = std.testing.io;
    try unpack(io, tmp.dir, deb.buffered(), 0, .deb);
    var read: [8]u8 = undefined;
    try std.testing.expectEqualStrings("libc", try tmp.dir.readFile(io, "usr/lib/libc.so.6", &read));
    const without_data = 8 + 60 + 4 + 60 + 4;
    try std.testing.expectError(error.InvalidArchive, unpack(io, tmp.dir, deb.buffered()[0..without_data], 0, .deb));
    try std.testing.expectError(error.InvalidArchive, unpack(io, tmp.dir, deb.buffered()[0 .. without_data + 60 + 100], 0, .deb));
    try std.testing.expectError(error.InvalidArchive, unpack(io, tmp.dir, out.buffered(), 0, .deb));
}

test "reject archive traversal and escaping symlinks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "src/../outside", "src/link" }, 0..) |path, i| {
        var buf: [4096]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        var window: [65536]u8 = undefined;
        var gzip = try std.compress.flate.Compress.Raw.init(&out, &window, .gzip);
        var tar: std.tar.Writer = .{ .underlying_writer = &gzip.writer };
        if (i == 0) try tar.writeFileBytes(path, "data", .{}) else try tar.writeLink(path, "..", .{});
        try tar.finishPedantically();
        try gzip.finish();
        try std.testing.expectError(if (i == 0) error.InvalidPath else error.UnsafeLink, unpack(std.testing.io, tmp.dir, out.buffered(), 1, .@"tar.gz"));
    }
}
