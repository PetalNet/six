const Session = @This();
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Child = std.process.Child;
const Sha = std.crypto.hash.sha2.Sha256;
const cwd = Io.Dir.cwd();
const eql = std.mem.eql;
const Record = struct { path: Str, size: u64, inode: u64, mtime: i96, ctime: i96 };
const Snapshot = struct { files: []const Record, graphs: []const Str };
const Job = struct { id: usize, child: Child, output: Str };
const platform = @import("platform.zig");
const Request = platform.Request;
names: std.StringHashMapUnmanaged(usize) = .empty,
declarations: std.ArrayList(Str) = .empty,
requests: std.ArrayList(Request) = .empty,
io: Io,
alloc: std.mem.Allocator,
root: Str = "",
worker: Str = "",
program: Str = "plan",
candidate: ?Str = null,
lock: ?Io.File = null,
plan: ?Child = null,
libraries: std.StringHashMapUnmanaged(Child) = .empty,
refs: std.StringHashMapUnmanaged(Str) = .empty,
digests: std.StringHashMapUnmanaged(struct { hash: [32]u8, machine: u16 }) = .empty,
library: Str = "",
payload: Str = "",
files: std.ArrayList(Record) = .empty,
graphs: std.ArrayList(Str) = .empty,
pending: std.StringHashMapUnmanaged(Str) = .empty,
jobs: std.ArrayList(Job) = .empty,
results: std.AutoHashMapUnmanaged(usize, Str) = .empty,
choices: usize = 0,
stalled: bool = false,
store: ?Io.Dir = null,
/// Steps whose result the store already held when they were started.
stored: std.ArrayList(struct { id: usize, key: Str, output: Str }) = .empty,

pub fn close(s: *Session) void {
    if (s.plan) |*p| p.kill(s.io);
    var it = s.libraries.valueIterator();
    while (it.next()) |p| p.kill(s.io);
    for (s.jobs.items) |*job| job.child.kill(s.io);
    if (s.lock) |lock| lock.close(s.io);
}

fn send(s: *Session, file: Io.File, bytes: Str) !void {
    if (bytes.len > 16 << 20) return error.FrameTooLarge;
    const n: u32 = @intCast(bytes.len);
    try file.writeStreamingAll(s.io, std.mem.asBytes(&n));
    try file.writeStreamingAll(s.io, bytes);
}

fn receive(s: *Session, file: Io.File) !Str {
    var n: u32 = undefined;
    var reader = file.readerStreaming(s.io, &.{});
    try reader.interface.readSliceAll(std.mem.asBytes(&n));
    if (n > 16 << 20) return error.FrameTooLarge;
    const buf = try s.alloc.alloc(u8, n);
    try reader.interface.readSliceAll(buf);
    if (!std.unicode.utf8ValidateSlice(buf)) return error.InvalidUtf8;
    return buf;
}

pub fn exchange(s: *Session, message: Str) !Str {
    try s.send(.stdout(), message);
    return s.receive(.stdin());
}

fn launch(s: *Session, path: Str, arg: Str) !Child {
    return std.process.spawn(s.io, .{
        .argv = &.{ "/usr/bin/bwrap", "--die-with-parent", "--new-session", "--unshare-all", "--unshare-user", "--disable-userns", "--clearenv", "--ro-bind", path, "/app", "--", "/app", arg },
        .stdin = .pipe,
        .stdout = .pipe,
    });
}

fn stamp(s: *Session, path: Str) !Record {
    var st = try cwd.statFile(s.io, path, .{ .follow_symlinks = false });
    if (st.kind != .file and st.kind != .directory) return error.NotRegular;
    // Linking immutable store files into sandbox roots changes their ctime.
    const stored = std.mem.startsWith(u8, path, s.root) and std.mem.startsWith(u8, path[s.root.len..], "/store/");
    // A file gets the time of the kernel's clock tick. One written in the tick
    // that is still running could be written again and keep the same times, so
    // wait until that time has passed and look again before trusting what is
    // there. Some filesystems keep whole seconds, or only even ones, and there
    // a second write could hide for that long.
    var waited: usize = 0;
    while (!stored) : (waited += 1) {
        var now: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.REALTIME_COARSE, &now) != 0) break;
        const tick = @as(i96, now.sec) * std.time.ns_per_s + now.nsec;
        const latest = @max(st.mtime.nanoseconds, st.ctime.nanoseconds);
        const quiet = if (@mod(latest, std.time.ns_per_s) == 0) latest + 2 * std.time.ns_per_s else latest;
        // A time well ahead of the clock was set by hand and will not pass.
        if (quiet < tick or latest > tick + 3 * std.time.ns_per_s) break;
        // Each look takes a millisecond or more, so this is a file that kept changing for seconds.
        if (waited == 5000) return error.InputChanged;
        var pause: std.os.linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = std.os.linux.nanosleep(&pause, null);
        st = try cwd.statFile(s.io, path, .{ .follow_symlinks = false });
        if (st.kind != .file and st.kind != .directory) return error.NotRegular;
    }
    return .{ .path = path, .size = st.size, .inode = st.inode, .mtime = st.mtime.nanoseconds, .ctime = if (stored) 0 else st.ctime.nanoseconds };
}

fn unchanged(s: *Session, files: []const Record) bool {
    for (files) |old| {
        const actual = s.stamp(old.path) catch return false;
        if (!std.meta.eql(old, actual)) return false;
    }
    return true;
}

fn cache(s: *Session, name: Str) !Str {
    return std.fs.path.join(s.alloc, &.{ s.root, name });
}

fn write(s: *Session, name: Str, contents: Str) !void {
    const tmp = try s.cache("pending");
    try cwd.writeFile(s.io, .{ .sub_path = tmp, .data = contents });
    try cwd.rename(tmp, cwd, try s.cache(name), s.io);
}

fn restore(s: *Session, build: bool) !Str {
    const bin = try std.process.executableDirPathAlloc(s.io, s.alloc);
    s.worker = try std.fs.path.join(s.alloc, &.{ bin, "worker" });
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.NoHome);
    var id: [32]u8 = undefined;
    Sha.hash(try std.process.currentPathAlloc(s.io, s.alloc), &id, .{});
    s.root = try std.fs.path.join(s.alloc, &.{ home, ".cache", "six-0.2", &std.fmt.bytesToHex(id, .lower) });
    try cwd.createDirPath(s.io, s.root);
    s.lock = try cwd.createFile(s.io, try s.cache("lock"), .{ .lock = .exclusive, .truncate = false });
    try s.files.append(s.alloc, try s.stamp(try std.process.executablePathAlloc(s.io, s.alloc)));
    try s.files.append(s.alloc, try s.stamp(s.worker));
    const source = cwd.access(s.io, "plan.roc", .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (source != null) s.program = try s.cache("compiled-plan");
    try s.files.append(s.alloc, try s.stamp(if (source != null) "plan.roc" else "plan"));
    if (!build) return "miss";
    const data = cwd.readFileAlloc(s.io, try s.cache("snapshot"), s.alloc, .unlimited) catch |e| switch (e) {
        error.FileNotFound => return "miss",
        else => return e,
    };
    const snapshot = std.json.parseFromSliceLeaky(Snapshot, s.alloc, data, .{}) catch return "miss";
    const records = snapshot.files;
    if (records.len < 3 or !s.unchanged(records)) return "miss";
    for (s.files.items, records[0..3]) |current, old| if (!eql(u8, current.path, old.path)) return "miss";
    for (snapshot.graphs) |graph| cwd.access(s.io, try s.cache(graph), .{}) catch return "miss";
    std.debug.print("unchanged\n", .{});
    return "hit";
}

fn updateHeader(s: *Session) !void {
    if (eql(u8, s.program, "plan")) return;
    const text = (try s.readInput("plan.roc", 16 << 20)).bytes;
    var output: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '}' => break,
        '#' => i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse break,
        '"' => {
            const first = i + 1;
            i = std.mem.indexOfScalarPos(u8, text, first, '"') orelse return error.InvalidHeader;
            const url = text[first..i];
            const prefix = "https://github.com/";
            if (!std.mem.startsWith(u8, url, prefix) or !std.mem.endsWith(u8, url, ".tar.zst")) continue;
            const end = std.mem.indexOf(u8, url, "/releases/download/") orelse continue;
            if (end <= prefix.len) return error.InvalidHeader;
            const repo = url[prefix.len..end];
            const result = try std.process.run(s.alloc, s.io, .{ .argv = &.{ s.worker, "release", repo, "latest" } });
            if (!result.term.success()) {
                try Io.File.stderr().writeStreamingAll(s.io, result.stderr);
                return error.ReleaseUnavailable;
            }
            if (result.stdout.len == 0 or eql(u8, url, result.stdout)) continue;
            try output.appendSlice(s.alloc, text[cursor..first]);
            try output.appendSlice(s.alloc, result.stdout);
            cursor = i;
        },
        else => {},
    };
    if (cursor == 0) return;
    try output.appendSlice(s.alloc, text[cursor..]);
    s.candidate = output.items;
    try s.write("candidate.roc", output.items);
    s.program = try s.cache("candidate-plan");
}

fn compilePlan(s: *Session) !void {
    if (eql(u8, s.program, "plan")) return;
    const io = s.io;
    const alloc = s.alloc;
    const record = try s.cache("compiled-inputs");
    if (cwd.readFileAlloc(io, record, alloc, .limited(16 << 20))) |data| {
        const files = std.json.parseFromSliceLeaky([]const Record, alloc, data, .{}) catch &.{};
        if (files.len > 3 and s.unchanged(files) and eql(u8, files[0].path, s.files.items[0].path) and eql(u8, files[files.len - 1].path, s.program)) {
            try s.files.appendSlice(alloc, files[3..]);
            return;
        }
    } else |err| if (err != error.FileNotFound) return err;

    const sdk = try s.cache("../compilers");
    const pin = try s.cache("roc-request");
    const arm = @import("builtin").cpu.arch == .aarch64;
    const cpu = if (arm) "arm64" else "x86_64";
    const request: Request = .{ .fetch = .{
        .url = "https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_" ++ cpu ++ "-0.1.0.tar.gz",
        .sha256 = if (arm) "635c38a0128fdc77cfe4f225ecd2e213e24f04fe65e3ccbafea5ca20e041d01f" else "40f3e43f762dbf18597201739a6f645badcd05edbf9ea353805c5453a9336cfd",
        .strip = 1,
    } };
    try cwd.writeFile(io, .{ .sub_path = pin, .data = try std.json.Stringify.valueAlloc(alloc, request, .{}) });
    const fetch = try std.process.run(alloc, io, .{ .argv = &.{ s.worker, sdk, pin } });
    if (!fetch.term.success()) {
        try Io.File.stderr().writeStreamingAll(io, fetch.stderr);
        return error.CompilerUnavailable;
    }
    const roc = try std.fs.path.join(alloc, &.{ sdk, fetch.stdout, "source/roc" });
    const cache_dir = try s.cache("roc-cache");
    const output = try s.cache("compiler-out");
    try cwd.createDirPath(io, cache_dir);
    try cwd.createDirPath(io, output);
    var args: std.ArrayList(Str) = .empty;
    try args.appendSlice(alloc, &.{ "/usr/bin/bwrap", "--die-with-parent", "--new-session", "--unshare-all", "--share-net", "--unshare-user", "--disable-userns", "--clearenv", "--ro-bind", roc, "/roc", "--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp", "--ro-bind", "/etc/ssl/certs", "/etc/ssl/certs", "--ro-bind", "/etc/resolv.conf", "/etc/resolv.conf", "--bind", cache_dir, "/cache", "--bind", output, "/out", "--setenv", "HOME", "/tmp", "--setenv", "XDG_CACHE_HOME", "/cache" });
    const project = try cwd.openDir(io, ".", .{ .iterate = true });
    defer project.close(io);
    var walker = try project.walkSelectively(alloc);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.basename[0] == '.') continue;
        if (entry.kind == .directory) {
            try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.path, ".roc") and !std.mem.startsWith(u8, entry.path, "runtime/targets/")) continue;
        const name = try alloc.dupe(u8, entry.path);
        if (!eql(u8, name, "plan.roc")) try s.files.append(alloc, try s.stamp(name));
        const source = if (s.candidate != null and eql(u8, name, "plan.roc")) try s.cache("candidate.roc") else name;
        try args.appendSlice(alloc, &.{ "--ro-bind", source, try std.fs.path.join(alloc, &.{ "/src", name }) });
    }
    // A plan runs once per edit and only declares steps, so compiling it quickly
    // counts for more than running it quickly: optimizing takes seconds.
    try args.appendSlice(alloc, &.{ "--chdir", "/src", "--", "/roc", "build", "plan.roc", "--opt=dev", "--output=/out/plan" });
    const original = args.items.len;
    while (true) {
        const result = try std.process.run(alloc, io, .{ .argv = args.items });
        if (result.term.success()) break;
        // Roc 0.1.0 rejects mismatched platforms even in `roc deps`. Its
        // diagnostic gives both URLs, wrapped at the terminal width.
        if (std.mem.indexOf(u8, result.stderr, "platform dependency mismatch") != null and args.items.len < original + 3 * 64) {
            const prefix = "https://github.com/PetalNet/six/releases/download/";
            var sections = std.mem.splitSequence(u8, result.stderr, "\n\n");
            var root: ?Str = null;
            var other: ?Str = null;
            while (sections.next()) |section| {
                const url = try std.mem.replaceOwned(u8, alloc, std.mem.trim(u8, section, " \n"), "\n    ", "");
                if (!std.mem.startsWith(u8, url, prefix) or !std.mem.endsWith(u8, url, ".tar.zst")) continue;
                if (root == null) root = url else other = url;
            }
            if (root != null and other != null) {
                for (args.items[original..]) |existing| {
                    if (eql(u8, existing, other.?)) break;
                } else {
                    try args.appendSlice(alloc, &.{ "--replace-dep", other.?, root.? });
                    continue;
                }
            }
        }
        try Io.File.stderr().writeStreamingAll(io, result.stdout);
        try Io.File.stderr().writeStreamingAll(io, result.stderr);
        return error.PlanCompilationFailed;
    }
    if (!s.unchanged(s.files.items)) return error.InputChanged;
    try cwd.rename(try s.cache("compiler-out/plan"), cwd, s.program, io);
    try s.files.append(alloc, try s.stamp(s.program));
    if (s.candidate == null) try s.write("compiled-inputs", try std.json.Stringify.valueAlloc(alloc, s.files.items, .{}));
}

/// The directory that holds the project path `path` and its last name, with no
/// link followed on the way. The caller closes a directory other than `cwd`.
fn locate(s: *Session, path: Str) !struct { parent: Io.Dir, name: Str } {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRead;
    var parent = cwd;
    errdefer if (parent.handle != cwd.handle) parent.close(s.io);
    var components = std.mem.splitScalar(u8, path, '/');
    var name = components.next().?;
    while (true) {
        if (name.len == 0 or eql(u8, name, ".") or eql(u8, name, "..")) return error.InvalidRead;
        const next = components.next() orelse break;
        const child = try parent.openDir(s.io, name, .{ .follow_symlinks = false });
        if (parent.handle != cwd.handle) parent.close(s.io);
        parent = child;
        name = next;
    }
    return .{ .parent = parent, .name = name };
}

fn readInput(s: *Session, path: Str, limit: usize) !struct { bytes: Str, executable: bool } {
    const at = try s.locate(path);
    const parent = at.parent;
    defer if (parent.handle != cwd.handle) parent.close(s.io);
    const name = at.name;
    const record = try s.stamp(path);
    const file = try parent.openFile(s.io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(s.io);
    const stat = try file.stat(s.io);
    if (stat.inode != record.inode) return error.InputChanged;
    try s.files.append(s.alloc, record);
    var reader = file.reader(s.io, &.{});
    return .{ .bytes = try reader.interface.allocRemaining(s.alloc, .limited(limit)), .executable = stat.permissions.toMode() & 0o111 != 0 };
}

/// What a directory source may still hold: the worker unpacks no more entries, and no step takes a larger input.
const Budget = struct {
    entries: usize = 200_000,
    /// Bytes of the archive, without the two blocks that end it.
    bytes: usize = (512 << 20) - 1024,

    fn take(left: *Budget, bytes: usize) !void {
        if (bytes > left.bytes) return error.StreamTooLong;
        left.bytes -= bytes;
    }
};

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Adds what the open project directory `dir`, found at `path`, holds to `tar`
/// under `prefix`, in name order. Every directory and file is recorded, so a
/// later build sees any change.
fn pack(s: *Session, tar: *std.tar.Writer, dir: Io.Dir, path: Str, prefix: Str, left: *Budget) anyerror!void {
    const record = try s.stamp(path);
    if ((try dir.stat(s.io)).inode != record.inode) return error.InputChanged;
    try s.files.append(s.alloc, record);
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    while (try it.next(s.io)) |entry| {
        if (names.items.len == left.entries) return error.TooManyFiles;
        try names.append(s.alloc, try s.alloc.dupe(u8, entry.name));
    }
    std.mem.sort(Str, names.items, {}, less);
    for (names.items) |name| {
        if (left.entries == 0) return error.TooManyFiles;
        left.entries -= 1;
        const child = try std.fs.path.join(s.alloc, &.{ path, name });
        const inner = if (prefix.len == 0) name else try std.fs.path.join(s.alloc, &.{ prefix, name });
        // An entry's header takes a block of the archive, and a long name some more.
        try left.take(if (inner.len > 100) 2048 + inner.len else 512);
        switch ((try dir.statFile(s.io, name, .{ .follow_symlinks = false })).kind) {
            .directory => {
                var sub = try dir.openDir(s.io, name, .{ .iterate = true, .follow_symlinks = false });
                defer sub.close(s.io);
                try tar.writeDir(inner, .{ .mode = 0o755 });
                try s.pack(tar, sub, child, inner, left);
            },
            .file => {
                const seen = try s.stamp(child);
                const file = try dir.openFile(s.io, name, .{ .follow_symlinks = false, .allow_directory = false });
                defer file.close(s.io);
                const stat = try file.stat(s.io);
                if (stat.inode != seen.inode) return error.InputChanged;
                try s.files.append(s.alloc, seen);
                if (stat.size > left.bytes) return error.StreamTooLong;
                var reader = file.reader(s.io, &.{});
                // The arena would keep every file until the build ends.
                const bytes = try reader.interface.allocRemaining(std.heap.page_allocator, .limited(left.bytes));
                defer std.heap.page_allocator.free(bytes);
                try left.take(std.mem.alignForward(usize, bytes.len, 512));
                try tar.writeFileBytes(inner, bytes, .{ .mode = if (stat.permissions.toMode() & 0o111 != 0) 0o755 else 0o644 });
            },
            else => return error.NotRegular,
        }
    }
}

/// Refuses a path that could leave the store entry it is read from.
fn contained(path: Str) !void {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or eql(u8, part, ".") or eql(u8, part, "..")) return error.InvalidRead;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRead;
}

fn identify(s: *Session, query: Str, scan: bool) !Str {
    var fields = std.mem.splitScalar(u8, try s.alloc.dupe(u8, query), '\t');
    s.library = fields.next().?;
    // A library is a project file, or `/step` and the path of a file in that step's output.
    const produced = std.mem.startsWith(u8, s.library, "/");
    const name = s.library[@intFromBool(produced)..];
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null or (!produced and std.mem.indexOfScalar(u8, name, '/') != null)) return error.InvalidLibrary;
    const inside = if (produced) fields.next() orelse return error.InvalidLibrary else "";
    // A scan runs during `six lock`, where no step has run that could have made its program.
    if (scan and (produced or std.mem.startsWith(u8, name, "@"))) return error.InvalidLibrary;
    const args = fields.next() orelse return error.NoArguments;
    if (produced) {
        try contained(inside);
        const id = s.names.get(name) orelse return error.MissingDependency;
        const key = s.results.get(id) orelse return "flush";
        s.library = try std.fs.path.join(s.alloc, &.{ s.root, "store", key, inside });
    }
    // A read of `@step` and the path that follows names a file in that step's output.
    var reads = fields;
    while (reads.next()) |p| {
        if (!std.mem.startsWith(u8, p, "@")) continue;
        if (scan or reads.next() == null) return error.InvalidRead;
        const id = s.names.get(p[1..]) orelse return error.MissingDependency;
        if (!s.results.contains(id)) return "flush";
    }
    var hash = Sha.init(.{});
    const lib = try s.digests.getOrPut(s.alloc, s.library);
    if (!lib.found_existing) {
        // Store trees hold no links, and a finished step's output never changes.
        const binary = if (produced) blk: {
            try s.files.append(s.alloc, try s.stamp(s.library));
            break :blk try cwd.readFileAlloc(s.io, s.library, s.alloc, .limited(64 << 20));
        } else (try s.readInput(s.library, 64 << 20)).bytes;
        Sha.hash(binary, &lib.value_ptr.hash, .{});
        lib.value_ptr.machine = if (binary.len >= 20 and std.mem.startsWith(u8, binary, "\x7fELF")) std.mem.readInt(u16, binary[18..20], .little) else 0;
    }
    hash.update(&lib.value_ptr.hash);
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(s.alloc, args);
    while (fields.next()) |p| {
        var read = p;
        const bytes = if (std.mem.startsWith(u8, p, "@")) blk: {
            const rel = fields.next().?;
            try contained(rel);
            const path = try std.fs.path.join(s.alloc, &.{ s.root, "store", s.results.get(s.names.get(p[1..]).?).?, rel });
            try s.files.append(s.alloc, try s.stamp(path));
            read = try std.fmt.allocPrint(s.alloc, "{s}/{s}", .{ p, rel });
            break :blk try cwd.readFileAlloc(s.io, path, s.alloc, .limited((16 << 20) + 1));
        } else (try s.readInput(p, 16 << 20)).bytes;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        try data.append(s.alloc, '\t');
        try data.appendSlice(s.alloc, try std.json.Stringify.valueAlloc(s.alloc, .{ .path = read, .bytes = bytes }, .{}));
    }
    s.payload = data.items;
    hash.update(s.payload);
    if (scan) return std.fmt.allocPrint(s.alloc, "scan\t{x}", .{hash.finalResult()});
    const key = try std.fmt.allocPrint(s.alloc, "choice-v2-{x}", .{hash.finalResult()});
    try s.graphs.append(s.alloc, key);
    return key;
}

fn start(s: *Session, id: usize) !void {
    const req = s.requests.items[id];
    if (req == .run) {
        for (@constCast(req.run.inputs)) |*input| {
            const producer = s.names.get(input.key[1..]) orelse return error.MissingDependency;
            input.key = s.results.get(producer) orelse return error.MissingDependency;
        }
    }
    // What the worker gets: the request, or for a project path its bytes behind
    // a one-byte header, which is the file's mode or 2 for a directory's archive.
    var task: Str = "";
    const keyed: Request = if (req == .text and req.text.path != null) blk: {
        const path = req.text.path.?;
        const at = try s.locate(path);
        defer if (at.parent.handle != cwd.handle) at.parent.close(s.io);
        if ((try at.parent.statFile(s.io, at.name, .{ .follow_symlinks = false })).kind == .directory) {
            var dir = try at.parent.openDir(s.io, at.name, .{ .iterate = true, .follow_symlinks = false });
            defer dir.close(s.io);
            var archive: Io.Writer.Allocating = .init(s.alloc);
            try archive.writer.writeByte(2);
            var tar: std.tar.Writer = .{ .underlying_writer = &archive.writer };
            var left: Budget = .{};
            try s.pack(&tar, dir, path, "", &left);
            try tar.finishPedantically();
            task = archive.written();
            if (task.len - 1 > 512 << 20) return error.StreamTooLong;
            break :blk .{ .tree = .{ .bytes = task[1..] } };
        }
        const input = try s.readInput(path, 512 << 20);
        task = try std.mem.concat(s.alloc, u8, &.{ &.{@intFromBool(input.executable)}, input.bytes });
        break :blk .{ .text = .{ .bytes = input.bytes, .executable = input.executable } };
    } else req;
    const output = if (req == .run) try s.alloc.dupe(u8, req.run.output) else "source";
    // A step whose result is in the store needs no worker: its key says so.
    // Whatever is wrong with a request, the worker is the one to say it.
    if (s.store == null) s.store = try cwd.createDirPathOpen(s.io, try s.cache("store"), .{});
    if (platform.actionKey(.{ .io = s.io, .alloc = s.alloc, .dir = s.store.? }, keyed)) |key| {
        if (s.store.?.access(s.io, &key, .{})) |_| {
            return s.stored.append(s.alloc, .{ .id = id, .key = try s.alloc.dupe(u8, &key), .output = output });
        } else |_| {}
    } else |_| {}
    const file = try s.cache(try std.fmt.allocPrint(s.alloc, "task-{d}", .{id}));
    try cwd.writeFile(s.io, .{ .sub_path = file, .data = if (task.len != 0) task else try std.json.Stringify.valueAlloc(s.alloc, req, .{}) });
    try s.jobs.ensureUnusedCapacity(s.alloc, 1);
    const args = [_]Str{ s.worker, try s.cache("store"), file, "--copy-root" };
    const argc: usize = if (std.c.getenv("SIX_COPY_ROOT") != null) 4 else 3;
    var env = std.process.Environ.Map.init(s.alloc);
    if (req == .run and !s.stalled) {
        inline for (.{ "SIX_CACHE", "SIX_CACHE_PUBLIC_KEY", "SIX_CACHE_SIGNING_KEY" }) |key| {
            if (std.c.getenv(key)) |value| try env.put(key, std.mem.span(value));
        }
    }
    const child = try std.process.spawn(s.io, .{ .argv = args[0..argc], .stdout = .pipe, .stdin = .ignore, .environ_map = &env });
    s.jobs.appendAssumeCapacity(.{ .id = id, .child = child, .output = output });
}

fn finished(s: *Session, id: usize, key: Str, output: Str) !Str {
    try s.files.append(s.alloc, try s.stamp(try std.fs.path.join(s.alloc, &.{ s.root, "store", key, output })));
    try s.results.put(s.alloc, id, key);
    return std.fmt.allocPrint(s.alloc, "{d}", .{id});
}

fn wait(s: *Session) !Str {
    if (s.stored.pop()) |step| return s.finished(step.id, step.key, step.output);
    const linux = std.os.linux;
    var status: i32 = undefined;
    const pid = linux.wait4(-1, &status, 0, null);
    for (s.jobs.items, 0..) |job, i| {
        if (job.child.id.? != pid) continue;
        _ = s.jobs.swapRemove(i);
        const pipe = job.child.stdout.?;
        defer pipe.close(s.io);
        if (status != 0) {
            var names = s.names.iterator();
            while (names.next()) |entry| if (entry.value_ptr.* == job.id) std.debug.print("six: step {s} failed\n", .{entry.key_ptr.*});
            return error.WorkerFailed;
        }
        const key = try s.alloc.alloc(u8, 64);
        var reader = pipe.readerStreaming(s.io, &.{});
        try reader.interface.readSliceAll(key);
        // A worker that waited on the cache in vain says so; later steps do not ask it.
        var note: [1]u8 = undefined;
        if (try reader.interface.readSliceShort(&note) == 1 and note[0] == 'T' and !s.stalled) {
            s.stalled = true;
            std.debug.print("six: the cache did not answer in time; the rest of this build runs without it\n", .{});
        }
        return s.finished(job.id, key, job.output);
    }
    return error.UnexpectedChild;
}

pub fn call(s: *Session, message: Str) !Str {
    var parts = std.mem.splitScalar(u8, message, '\t');
    const op = parts.next().?;
    if (eql(u8, op, "cache")) {
        const dir = std.c.getenv("SIX_CACHE") orelse return error.MissingCacheDirectory;
        const public = std.c.getenv("SIX_CACHE_PUBLIC_KEY") orelse return error.MissingCacheKey;
        try @import("cache.zig").serve(s.io, s.alloc, std.mem.span(dir), std.mem.span(public));
    }
    if (eql(u8, op, "restore")) return s.restore(eql(u8, parts.rest(), "build"));
    if (eql(u8, op, "update-header")) try s.updateHeader();
    if (eql(u8, op, "compile")) try s.compilePlan();
    if (eql(u8, op, "read-lock")) {
        const input = s.readInput("six.lock", 16 << 20) catch |err| switch (err) {
            error.FileNotFound => return "",
            else => return err,
        };
        if (input.bytes.len == 0 or !std.unicode.utf8ValidateSlice(input.bytes)) return error.InvalidLock;
        return input.bytes;
    }
    if (eql(u8, op, "write-lock") or eql(u8, op, "write-header")) {
        const header = eql(u8, op, "write-header");
        if (header and s.candidate == null) return "";
        if (!s.unchanged(s.files.items)) return error.InputChanged;
        var dest = try cwd.createFileAtomic(s.io, if (header) "plan.roc" else "six.lock", .{ .replace = true });
        defer dest.deinit(s.io);
        try dest.file.writeStreamingAll(s.io, if (header) s.candidate.? else parts.rest());
        try dest.replace(s.io);
        if (!header) {
            for (s.files.items) |*file| {
                if (eql(u8, file.path, "six.lock")) file.* = try s.stamp("six.lock");
            }
        }
    }
    if (eql(u8, op, "no-match")) return error.NoMatchingVersion;
    if (eql(u8, op, "invalid-package")) return error.InvalidPackage;
    const refs = eql(u8, op, "refs");
    if (eql(u8, op, "resolve") or refs) {
        const repo = parts.next() orelse return error.InvalidPackage;
        const selector = if (refs) "all" else parts.rest();
        if (std.mem.indexOfScalar(u8, message, 0) != null) return error.InvalidPackage;
        if (refs) if (s.refs.get(repo)) |rows| return rows;
        const result = try std.process.run(s.alloc, s.io, .{ .argv = &.{ s.worker, op, repo, selector } });
        if (!result.term.success()) {
            try Io.File.stderr().writeStreamingAll(s.io, result.stderr);
            return error.ResolutionFailed;
        }
        if (refs) try s.refs.put(s.alloc, try s.alloc.dupe(u8, repo), result.stdout);
        return result.stdout;
    }
    if (eql(u8, op, "unlocked")) return error.RunSixLock;
    if (eql(u8, op, "invalid-lock")) return error.InvalidLock;
    if (eql(u8, op, "plan")) s.plan = try s.launch(s.program, parts.next() orelse "guest");
    if (eql(u8, op, "plan") or eql(u8, op, "next")) {
        const plan = &s.plan.?;
        if (eql(u8, op, "next")) try s.send(plan.stdin.?, "ok");
        const query = try s.receive(plan.stdout.?);
        if (eql(u8, query, "done")) {
            try s.send(plan.stdin.?, "ok");
            if (!(try plan.wait(s.io)).success()) return error.PlanFailed;
            s.plan = null;
            var it = s.libraries.valueIterator();
            while (it.next()) |child| {
                try s.send(child.stdin.?, "done");
                if (!(try child.wait(s.io)).success()) return error.LibraryFailed;
            }
            s.libraries.clearRetainingCapacity();
        }
        return query;
    }
    if (eql(u8, op, "identify")) return s.identify(parts.rest(), false);
    if (eql(u8, op, "scan")) return s.identify(parts.rest(), true);
    if (eql(u8, op, "scan-host")) {
        const arch = switch (s.digests.get(s.library).?.machine) {
            62 => "x86_64",
            183 => "aarch64",
            else => return error.InvalidScanner,
        };
        return if (eql(u8, arch, @tagName(@import("builtin").cpu.arch))) "" else arch;
    }
    if (eql(u8, op, "needs-scan")) {
        std.debug.print("six: run six lock on {s} to complete the scan\n", .{parts.rest()});
        return error.IncompleteLock;
    }
    if (eql(u8, op, "lookup")) return s.pending.get(parts.rest()) orelse cwd.readFileAlloc(s.io, try s.cache(parts.rest()), s.alloc, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    if (eql(u8, op, "choose")) {
        if (!s.libraries.contains(s.library)) {
            var child = try s.launch(s.library, "guest");
            errdefer child.kill(s.io);
            if (!eql(u8, try s.receive(child.stdout.?), "ready")) return error.LibraryHandshake;
            try s.libraries.put(s.alloc, s.library, child);
        }
        const lib = s.libraries.get(s.library).?;
        s.choices += 1;
        try s.send(lib.stdin.?, try std.fmt.allocPrint(s.alloc, "+{s}", .{s.payload}));
        return s.receive(lib.stdout.?);
    }
    if (eql(u8, op, "save")) {
        const key = parts.next().?;
        try s.pending.put(s.alloc, try s.alloc.dupe(u8, key), try s.alloc.dupe(u8, parts.rest()));
    }
    if (eql(u8, op, "invalid")) {
        // The line a library gave in place of a step, without what could steer a terminal.
        const line = parts.rest();
        if (line.len != 0) {
            const shown = try s.alloc.dupe(u8, line[0..@min(line.len, 1000)]);
            for (shown) |*c| if (c.* < 0x20 or c.* == 0x7f) {
                c.* = ' ';
            };
            std.debug.print("six: {s}\n", .{shown});
        }
        return error.InvalidGraph;
    }
    if (eql(u8, op, "declare")) {
        const name = try s.alloc.dupe(u8, parts.next().?);
        if (s.names.get(name)) |id| {
            if (!eql(u8, s.declarations.items[id], parts.rest())) return error.DuplicateTask;
            return "shared";
        }
        try s.names.put(s.alloc, name, s.requests.items.len);
        const data = try s.alloc.dupe(u8, parts.rest());
        try s.declarations.append(s.alloc, data);
        try s.requests.append(s.alloc, try std.json.parseFromSliceLeaky(Request, s.alloc, data, .{}));
    }
    if (eql(u8, op, "inputs")) {
        const req = s.requests.items[s.names.get(parts.rest()).?];
        if (req != .run) return "";
        var ids: std.ArrayList(u8) = .empty;
        for (req.run.inputs) |input| {
            if (!std.mem.startsWith(u8, input.key, "@")) return error.ExpectedDependency;
            const producer = s.names.get(input.key[1..]) orelse return error.MissingDependency;
            try ids.print(s.alloc, "{d},", .{producer});
        }
        return ids.items;
    }
    if (eql(u8, op, "start")) try s.start(try std.fmt.parseInt(usize, parts.rest(), 10));
    if (eql(u8, op, "wait")) return s.wait();
    if (eql(u8, op, "validated")) {
        if (!s.unchanged(s.files.items)) return error.InputChanged;
        var it = s.pending.iterator();
        while (it.next()) |pair| try s.write(pair.key_ptr.*, pair.value_ptr.*);
        s.pending.clearRetainingCapacity();
    }
    if (eql(u8, op, "commit")) {
        if (s.results.count() != s.requests.items.len) return error.Incomplete;
        if (!s.unchanged(s.files.items)) return error.InputChanged;
        const snapshot: Snapshot = .{ .files = s.files.items, .graphs = s.graphs.items };
        try s.write("snapshot", try std.json.Stringify.valueAlloc(s.alloc, snapshot, .{}));
        std.debug.print("{d} choices, {d} steps\n", .{ s.choices, s.results.count() });
    }
    return "";
}
