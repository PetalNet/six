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
const Request = @import("platform.zig").Request;
names: std.StringHashMapUnmanaged(usize) = .empty,
declarations: std.ArrayList(Str) = .empty,
requests: std.ArrayList(Request) = .empty,
io: Io,
alloc: std.mem.Allocator,
root: Str = "",
worker: Str = "",
lock: ?Io.File = null,
plan: ?Child = null,
libraries: std.StringHashMapUnmanaged(Child) = .empty,
digests: std.StringHashMapUnmanaged([32]u8) = .empty,
library: Str = "",
payload: Str = "",
files: std.ArrayList(Record) = .empty,
graphs: std.ArrayList(Str) = .empty,
pending: std.StringHashMapUnmanaged(Str) = .empty,
jobs: std.ArrayList(Job) = .empty,
results: std.AutoHashMapUnmanaged(usize, Str) = .empty,
choices: usize = 0,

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

fn launch(s: *Session, path: Str) !Child {
    return std.process.spawn(s.io, .{
        .argv = &.{ "/usr/bin/bwrap", "--die-with-parent", "--new-session", "--unshare-all", "--unshare-user", "--disable-userns", "--clearenv", "--ro-bind", path, "/app", "--", "/app", "guest" },
        .stdin = .pipe,
        .stdout = .pipe,
    });
}

fn stamp(s: *Session, path: Str) !Record {
    const st = try cwd.statFile(s.io, path, .{ .follow_symlinks = false });
    if (st.kind != .file and st.kind != .directory) return error.NotRegular;
    // Linking immutable store files into sandbox roots changes their ctime.
    const stored = std.mem.startsWith(u8, path, s.root) and std.mem.startsWith(u8, path[s.root.len..], "/store/");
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

fn restore(s: *Session) !Str {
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
    try s.files.append(s.alloc, try s.stamp("plan"));
    const data = cwd.readFileAlloc(s.io, try s.cache("snapshot"), s.alloc, .limited(64 << 20)) catch |e| switch (e) {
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

fn readInput(s: *Session, path: Str, limit: usize) !struct { bytes: Str, executable: bool } {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidRead;
    var parent = cwd;
    defer if (parent.handle != cwd.handle) parent.close(s.io);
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
    const record = try s.stamp(path);
    const file = try parent.openFile(s.io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(s.io);
    const stat = try file.stat(s.io);
    if (stat.inode != record.inode) return error.InputChanged;
    try s.files.append(s.alloc, record);
    var reader = file.reader(s.io, &.{});
    return .{ .bytes = try reader.interface.allocRemaining(s.alloc, .limited(limit)), .executable = stat.permissions.toMode() & 0o111 != 0 };
}

fn identify(s: *Session, query: Str) !Str {
    var fields = std.mem.splitScalar(u8, try s.alloc.dupe(u8, query), '\t');
    s.library = fields.next().?;
    if (s.library.len == 0 or std.mem.indexOfAny(u8, s.library, "/\x00") != null) return error.InvalidLibrary;
    const args = fields.next() orelse return error.NoArguments;
    var hash = Sha.init(.{});
    const lib = try s.digests.getOrPut(s.alloc, s.library);
    if (!lib.found_existing) {
        const binary = try s.readInput(s.library, 64 << 20);
        Sha.hash(binary.bytes, lib.value_ptr, .{});
    }
    hash.update(lib.value_ptr);
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(s.alloc, args);
    while (fields.next()) |p| {
        const bytes = (try s.readInput(p, 16 << 20)).bytes;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        try data.append(s.alloc, '\t');
        try data.appendSlice(s.alloc, try std.json.Stringify.valueAlloc(s.alloc, .{ .path = p, .bytes = bytes }, .{}));
    }
    s.payload = data.items;
    hash.update(s.payload);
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
    const file = try s.cache(try std.fmt.allocPrint(s.alloc, "task-{d}", .{id}));
    if (req == .text and req.text.path != null) {
        const input = try s.readInput(req.text.path.?, 512 << 20);
        const task = try cwd.createFile(s.io, file, .{});
        defer task.close(s.io);
        try task.writeStreamingAll(s.io, &.{@intFromBool(input.executable)});
        try task.writeStreamingAll(s.io, input.bytes);
    } else {
        try cwd.writeFile(s.io, .{ .sub_path = file, .data = try std.json.Stringify.valueAlloc(s.alloc, req, .{}) });
    }
    try s.jobs.ensureUnusedCapacity(s.alloc, 1);
    const args = [_]Str{ s.worker, try s.cache("store"), file, "--copy-root" };
    const argc: usize = if (std.c.getenv("SIX_COPY_ROOT") != null) 4 else 3;
    const child = try std.process.spawn(s.io, .{ .argv = args[0..argc], .stdout = .pipe, .stdin = .ignore });
    s.jobs.appendAssumeCapacity(.{ .id = id, .child = child, .output = if (req == .run) try s.alloc.dupe(u8, req.run.output) else "source" });
}

fn wait(s: *Session) !Str {
    const linux = std.os.linux;
    var status: i32 = undefined;
    const pid = linux.wait4(-1, &status, 0, null);
    for (s.jobs.items, 0..) |job, i| {
        if (job.child.id.? != pid) continue;
        _ = s.jobs.swapRemove(i);
        const pipe = job.child.stdout.?;
        defer pipe.close(s.io);
        if (status != 0) return error.WorkerFailed;
        const key = try s.alloc.alloc(u8, 64);
        var reader = pipe.readerStreaming(s.io, &.{});
        try reader.interface.readSliceAll(key);
        const output = try std.fs.path.join(s.alloc, &.{ s.root, "store", key, job.output });
        try s.files.append(s.alloc, try s.stamp(output));
        try s.results.put(s.alloc, job.id, key);
        return std.fmt.allocPrint(s.alloc, "{d}", .{job.id});
    }
    return error.UnexpectedChild;
}

pub fn call(s: *Session, message: Str) !Str {
    var parts = std.mem.splitScalar(u8, message, '\t');
    const op = parts.next().?;
    if (eql(u8, op, "restore")) return s.restore();
    if (eql(u8, op, "plan")) s.plan = try s.launch("plan");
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
    if (eql(u8, op, "identify")) return s.identify(parts.rest());
    if (eql(u8, op, "lookup")) return s.pending.get(parts.rest()) orelse cwd.readFileAlloc(s.io, try s.cache(parts.rest()), s.alloc, .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    if (eql(u8, op, "choose")) {
        if (!s.libraries.contains(s.library)) {
            var child = try s.launch(s.library);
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
    if (eql(u8, op, "invalid")) return error.InvalidGraph;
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
