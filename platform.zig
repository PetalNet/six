const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Str = []const u8;
const Sha = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Request = union(enum) {
    fetch: struct { url: Str, sha256: Str, strip: u8 },
    run: struct {
        argv: []const Str,
        env: []const struct { name: Str, value: Str },
        inputs: []const struct { key: Str, output: Str, path: Str },
        output: Str,
        capture: bool,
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

fn unpack(io: Io, dir: Dir, bytes: Str, strip: u8) !void {
    var compressed = Io.Reader.fixed(bytes);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var gzip = std.compress.flate.Decompress.init(&compressed, .gzip, &window);
    var name: [4096]u8 = undefined;
    var link: [4096]u8 = undefined;
    var buf_tar: [16384]u8 = undefined;
    var stream = gzip.reader.limited(.limited(2 << 30), &buf_tar);
    var tar = std.tar.Iterator.init(&stream.interface, .{ .file_name_buffer = &name, .link_name_buffer = &link });
    var entries: usize = 0;
    while (try tar.next()) |entry| {
        entries += 1;
        if (entries > 200_000) return error.ArchiveTooLarge;
        var path = std.mem.trimEnd(u8, entry.name, "/");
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
            .sym_link => return error.UnsafeLink,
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
                try file.setPermissions(io, .fromMode(if (entry.mode & 0o111 != 0) 0o555 else 0o444));
            },
        }
    }
    _ = try stream.interface.discardRemaining();
    if (stream.remaining == .nothing) return error.ArchiveTooLarge;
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

const Store = struct {
    io: Io,
    alloc: Allocator,
    dir: Dir,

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
        const response = try client.fetch(.{ .location = .{ .url = f.url }, .response_writer = &buf, .redirect_behavior = .unhandled });
        if (response.status != .ok) return error.DownloadFailed;
        var hash: [32]u8 = undefined;
        Sha.hash(buf.buffered(), &hash, .{});
        if (!eql(u8, &std.fmt.bytesToHex(hash, .lower), f.sha256)) return error.HashMismatch;
        const src = try dest.createDirPathOpen(s.io, "source", .{});
        defer src.close(s.io);
        try unpack(s.io, src, buf.buffered(), f.strip);
    }

    fn run(s: Store, req: Request, tmp: Dir, dest: Dir) !void {
        const a = req.run;
        const io = s.io;
        const gpa = s.alloc;
        try relative(a.output);
        if (std.mem.indexOfScalar(u8, a.output, '/') != null) return error.InvalidOutput;
        if (a.argv.len == 0) return error.NoCommand;
        // A sandbox still starting after its parent dies must never bind a retry's output.
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const out = try tmp.createDirPathOpen(io, "out-" ++ std.fmt.bytesToHex(nonce, .lower), .{});
        defer out.close(io);
        var args: std.ArrayList(Str) = .empty;
        try args.appendSlice(gpa, &.{ "bwrap", "--die-with-parent", "--new-session", "--unshare-all", "--unshare-user", "--disable-userns", "--clearenv" });
        try args.appendSlice(gpa, &.{ "--hostname", "six", "--uid", "0", "--gid", "0", "--cap-drop", "ALL" });
        try args.appendSlice(gpa, &.{ "--tmpfs", "/tmp", "--dir", "/tmp/work", "--chdir", "/tmp/work", "--bind", try out.realPathFileAlloc(io, ".", gpa), "/tmp/out" });
        for (a.inputs) |input| {
            const src = try std.fs.path.join(gpa, &.{ input.key, input.output });
            const dst = try std.fs.path.join(gpa, &.{ "/tmp/work", input.path });
            try args.appendSlice(gpa, &.{ "--ro-bind", try s.dir.realPathFileAlloc(io, src, gpa), dst });
        }
        for (a.env) |v| {
            if (v.name.len == 0 or std.mem.indexOfScalar(u8, v.name, '=') != null) return error.InvalidEnvironment;
            try args.appendSlice(gpa, &.{ "--setenv", v.name, v.value });
        }
        try args.append(gpa, "--");
        try args.appendSlice(gpa, a.argv);
        for (args.items) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
        const result = try std.process.run(gpa, io, .{ .argv = args.items, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(16 << 20) });
        if (result.stderr.len != 0) try Io.File.stderr().writeStreamingAll(io, result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.ActionFailed;
        // Never publish the directory the guest could write to.
        var executable = false;
        const bytes = if (a.capture) result.stdout else blk: {
            const stat = try out.statFile(io, a.output, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.InvalidOutput;
            executable = stat.permissions.toMode() & 0o111 != 0;
            break :blk try out.readFileAlloc(io, a.output, gpa, .limited(512 << 20));
        };
        try dest.writeFile(io, .{ .sub_path = a.output, .data = bytes, .flags = .{ .exclusive = true, .permissions = .fromMode(if (executable) 0o555 else 0o444) } });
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
        const dest = try tmp.createDirPathOpen(io, "result", .{});
        defer dest.close(io);
        switch (req) {
            .fetch => try s.download(req, dest),
            .run => try s.run(req, tmp, dest),
        }
        try tmp.rename("result", dir, &key, io);
        return key;
    }
};

fn actionKey(s: Store, req: Request) ![64]u8 {
    var hash = Sha.init(.{});
    hash.update("six:1:linux:" ++ @tagName(@import("builtin").cpu.arch) ++ ":");
    switch (req) {
        .fetch => |f| {
            try digest(f.sha256);
            hash.update("tar.gz:");
            hash.update(&.{f.strip});
            hash.update(f.sha256);
        },
        .run => |a| {
            var command = a;
            command.inputs = &.{};
            hash.update(try std.json.Stringify.valueAlloc(s.alloc, command, .{}));
            for (a.inputs) |input| {
                try digest(input.key);
                try relative(input.output);
                try relative(input.path);
                const src = try std.fs.path.join(s.alloc, &.{ input.key, input.output });
                hash.update(input.path);
                hash.update("\x00");
                hash.update(&try visible(s.alloc, s.io, s.dir, src));
            }
        },
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len != 3) return error.ExpectedStoreAndRequestFile;
    const dir = try Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer dir.close(init.io);
    const json = try Dir.cwd().readFileAlloc(init.io, args[2], alloc, .limited(16 << 20));
    const req = try std.json.parseFromSliceLeaky(Request, alloc, json, .{});
    const store: Store = .{ .dir = dir, .io = init.io, .alloc = alloc };
    const key = try store.execute(req);
    try Io.File.stdout().writeStreamingAll(init.io, &key);
}

test "archive keys pin content and strip count, independent of mirror" {
    const store: Store = .{ .dir = Dir.cwd(), .io = std.testing.io, .alloc = std.testing.allocator };
    var req: Request = .{ .fetch = .{ .url = "https://a", .sha256 = "b01db7535d2b3389ebfe386d693a69e6e4c0e070f6d238fd27dc071ce7656414", .strip = 1 } };
    const key = try actionKey(store, req);
    if (@import("builtin").cpu.arch == .x86_64) try std.testing.expectEqualStrings("d45980aaabf76afd6cdade62af808a989f11642427329ae6bd741910723d04ca", &key);
    req.fetch.url = "https://b";
    try std.testing.expectEqual(key, try actionKey(store, req));
    req.fetch.strip = 0;
    try std.testing.expect(!eql(u8, &key, &try actionKey(store, req)));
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
    try std.testing.expect(!eql(u8, &second, &try actionKey(store, req)));
}

test "reject archive traversal and symlinks before extraction" {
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
        try std.testing.expectError(if (i == 0) error.InvalidPath else error.UnsafeLink, unpack(std.testing.io, tmp.dir, out.buffered(), 1));
    }
}
