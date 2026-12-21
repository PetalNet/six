// Generic action executor for the pure Roc plan.
const std = @import("std");
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;
// Windows orchestrates Linux actions through WSL2, targeting Windows by default.
pub const native = "linux-" ++ @tagName(builtin.cpu.arch);
pub const default_target = std.meta.stringToEnum(Platform, @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch)).?;
pub const Platform = enum {
    @"linux-x86_64",
    @"linux-aarch64",
    @"linux-riscv64",
    @"windows-x86_64",
    @"windows-aarch64",

    pub fn triple(self: Platform) []const u8 {
        return switch (self) {
            .@"linux-x86_64" => "x86_64-linux-musl",
            .@"linux-aarch64" => "aarch64-linux-musl",
            .@"linux-riscv64" => "riscv64-linux-musl",
            .@"windows-x86_64" => "x86_64-windows-gnu",
            .@"windows-aarch64" => "aarch64-windows-gnu",
        };
    }
};

pub const Input = struct {
    path: []const u8,
    source: ?[]const u8 = null,
    /// Identity of an immutable source in `.out/sources`, which Six verified
    /// before publishing. Keys use it instead of the bytes, and the action
    /// mounts the source in place instead of a snapshot.
    digest: ?[]const u8 = null,
    /// A relative symlink created inside the sandbox, such as a package
    /// manager's layout. Only sandboxed tools resolve it; the host never does.
    link: ?[]const u8 = null,
    /// An executable file with these bytes, such as a `node_modules/.bin`
    /// shim. Six writes it, so it runs even where mounts drop the execute bit.
    script: ?[]const u8 = null,
    /// Files in a pinned unpacked archive whose entries had the execute bit,
    /// which a Windows drive loses. On Windows they are marked executable
    /// inside the sandbox; the digest already covers them.
    executables: []const []const u8 = &.{},
    /// Subpaths of a directory input left out of its listing and key, such as
    /// a local `node_modules` that downloads and links replace.
    exclude: []const []const u8 = &.{},
    producer: ?[]const u8 = null,
    output: ?[]const u8 = null,
    /// Bind each file of a dependency's output tree beneath `path` instead of
    /// the tree itself, so it lands inside a copied source directory, such as
    /// a member's generated `src/typegen.d.ts`. Its files shadow copied ones.
    overlay: bool = false,
};
pub const Output = struct {
    name: []const u8,
    path: []const u8,
    /// A directory under /tmp/work bound to this output, for tools that write
    /// beside their sources, such as a `dist` build.
    mount: ?[]const u8 = null,
};
pub const Env = struct { name: []const u8, value: []const u8 };
pub const Action = struct {
    toolchain: []const u8,
    argv: []const []const u8,
    env: []const Env,
    inputs: []const Input,
    outputs: []const Output,
    /// An output path that receives the tool's standard output instead of the log.
    stdout: ?[]const u8 = null,
};
pub const Task = struct {
    name: []const u8,
    group: []const u8,
    build: []const u8,
    host: []const u8,
    target: []const u8,
    deps: []const []const u8,
    action: ?Action,
};

/// An analyzed plan: the declared tasks plus dense dependency rows. A
/// persistent executor retains one of these between builds and replacements.
pub const Plan = struct {
    tasks: []const Task,
    // Compressed sparse rows: offsets[i]..offsets[i+1] are task i's edge IDs.
    offsets: []u32,
    edges: []u32,
    digest: [32]u8,

    fn find(tasks: []const Task, name: []const u8) ?usize {
        for (tasks, 0..) |task, i| {
            if (std.mem.eql(u8, task.name, name)) return i;
        }
        return null;
    }

    fn visit(self: *const Plan, states: []u8, order: *std.ArrayList(usize), allocator: std.mem.Allocator, i: usize) !void {
        if (states[i] == 1) return error.DependencyCycle;
        if (states[i] == 2) return;
        states[i] = 1;
        for (self.edges[self.offsets[i]..self.offsets[i + 1]]) |dep| {
            try self.visit(states, order, allocator, dep);
        }
        states[i] = 2;
        try order.append(allocator, i);
    }

    /// Resolves an artifact input to its producer's task ID.
    fn producerOf(tasks: []const Task, task: Task, input: Input) !usize {
        const producer = find(tasks, input.producer orelse return error.InvalidInput) orelse return error.UnknownDependency;
        var declared = false;
        for (task.deps) |dep| declared = declared or std.mem.eql(u8, dep, tasks[producer].name);
        if (!declared) return error.UndeclaredDependency;
        const output_name = input.output orelse return error.InvalidInput;
        const producer_action = tasks[producer].action orelse return error.NoDependencyOutput;
        var found = false;
        for (producer_action.outputs) |output| found = found or std.mem.eql(u8, output.name, output_name);
        if (!found) return error.UnknownOutput;
        return producer;
    }
};

pub const Stats = struct { hits: u32 = 0, misses: u32 = 0 };

fn graphFromPlan(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, tasks: []const Task, digest: [32]u8) !Plan {
    const path = ".out/graph.bin";
    // A versioned, pointer-free snapshot: magic, plan digest, counts, offsets,
    // then dependency IDs. It caches analysis, never an action's output.
    const cached = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch null;
    if (cached) |bytes| {
        if (bytes.len >= 44 and std.mem.eql(u8, bytes[0..4], "SXG1") and
            std.mem.eql(u8, bytes[4..36], &digest))
        {
            const node_count = std.mem.readInt(u32, bytes[36..40], .little);
            const edge_count = std.mem.readInt(u32, bytes[40..44], .little);
            const expected = 44 + (@as(usize, node_count) + 1) * 4 + @as(usize, edge_count) * 4;
            if (node_count == tasks.len and bytes.len == expected) {
                const offsets = try allocator.alloc(u32, tasks.len + 1);
                const edges = try allocator.alloc(u32, edge_count);
                for (offsets, 0..) |*offset, i| offset.* = std.mem.readInt(u32, bytes[44 + i * 4 ..][0..4], .little);
                const start = 44 + offsets.len * 4;
                for (edges, 0..) |*edge, i| edge.* = std.mem.readInt(u32, bytes[start + i * 4 ..][0..4], .little);
                var valid = offsets[0] == 0 and offsets[tasks.len] == edge_count;
                for (tasks, 0..) |_, i| valid = valid and offsets[i] <= offsets[i + 1] and offsets[i + 1] <= edge_count;
                for (edges) |edge| valid = valid and edge < tasks.len;
                if (valid) {
                    try log.print("graph snapshot hit\n", .{});
                    return .{ .tasks = tasks, .offsets = offsets, .edges = edges, .digest = digest };
                }
            }
        }
    }

    const offsets = try allocator.alloc(u32, tasks.len + 1);
    var edge_list: std.ArrayList(u32) = .empty;
    for (tasks, 0..) |task, i| {
        offsets[i] = @intCast(edge_list.items.len);
        for (task.deps) |name| {
            var found: ?u32 = null;
            for (tasks, 0..) |candidate, j| {
                if (std.mem.eql(u8, candidate.name, name)) found = @intCast(j);
            }
            try edge_list.append(allocator, found orelse return error.UnknownDependency);
        }
    }
    offsets[tasks.len] = @intCast(edge_list.items.len);
    const edges = edge_list.items;
    const snapshot = try allocator.alloc(u8, 44 + offsets.len * 4 + edges.len * 4);
    @memcpy(snapshot[0..4], "SXG1");
    @memcpy(snapshot[4..36], &digest);
    std.mem.writeInt(u32, snapshot[36..40], @intCast(tasks.len), .little);
    std.mem.writeInt(u32, snapshot[40..44], @intCast(edges.len), .little);
    for (offsets, 0..) |offset, i| std.mem.writeInt(u32, snapshot[44 + i * 4 ..][0..4], offset, .little);
    const start = 44 + offsets.len * 4;
    for (edges, 0..) |edge, i| std.mem.writeInt(u32, snapshot[start + i * 4 ..][0..4], edge, .little);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = snapshot });
    try log.print("graph snapshot rebuilt\n", .{});
    return .{ .tasks = tasks, .offsets = offsets, .edges = edges, .digest = digest };
}

pub fn checkPath(path: []const u8) !void {
    if (windows and std.mem.findAny(u8, path, "\\:") != null) return error.InvalidPath;
    if (std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
    }
}

pub fn requireRegular(io: std.Io, path: []const u8) !void {
    if ((try statEntry(io, path)).kind != .file) return error.NonRegularFile;
}

/// Stats a path whose parent components are real directories, not links.
/// Creates a link or script input at host path `place`.
fn materialize(io: std.Io, place: []const u8, input: Input) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(place)) |parent| try cwd.createDirPath(io, parent);
    if (input.link) |target| return cwd.symLink(io, target, place, .{});
    try cwd.writeFile(io, .{ .sub_path = place, .data = input.script.?, .flags = .{ .permissions = .executable_file } });
}

/// Appends one GNU tar entry: a regular file ('0'), symlink ('2'), or the
/// long-name records ('L', 'K') that paths and targets over 99 bytes need.
fn tarEntry(w: *std.Io.Writer, typeflag: u8, path: []const u8, link: []const u8, mode: u32, data: []const u8) !void {
    if (path.len > 99 or link.len > 99) {
        var buffer: [8192]u8 = undefined;
        if (path.len > 99) try tarEntry(w, 'L', "././@LongLink", "", 0, try std.fmt.bufPrint(&buffer, "{s}\x00", .{path}));
        if (link.len > 99) try tarEntry(w, 'K', "././@LongLink", "", 0, try std.fmt.bufPrint(&buffer, "{s}\x00", .{link}));
    }
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..@min(path.len, 99)], path[0..@min(path.len, 99)]);
    _ = try std.fmt.bufPrint(header[100..107], "{o:0>7}", .{mode});
    _ = try std.fmt.bufPrint(header[108..115], "{o:0>7}", .{0});
    _ = try std.fmt.bufPrint(header[116..123], "{o:0>7}", .{0});
    _ = try std.fmt.bufPrint(header[124..135], "{o:0>11}", .{data.len});
    _ = try std.fmt.bufPrint(header[136..147], "{o:0>11}", .{0});
    header[156] = typeflag;
    @memcpy(header[157..][0..@min(link.len, 99)], link[0..@min(link.len, 99)]);
    @memcpy(header[257..265], "ustar  \x00");
    @memset(header[148..156], ' ');
    var sum: u32 = 0;
    for (header) |byte| sum += byte;
    _ = try std.fmt.bufPrint(header[148..155], "{o:0>6}\x00", .{sum});
    try w.writeAll(&header);
    try w.writeAll(data);
    try w.splatByteAll(0, (512 - data.len % 512) % 512);
}

/// Whether `inner` lies strictly beneath `outer`.
fn nested(outer: []const u8, inner: []const u8) bool {
    return inner.len > outer.len and std.mem.startsWith(u8, inner, outer) and inner[outer.len] == '/';
}

/// Mounts pinned tree `host` at `dest` entry by entry into a fresh directory,
/// so inputs at `inner` paths, such as a store entry's `node_modules/.bin`,
/// can sit beside its read-only files. Directories leading to an inner path
/// split the same way.
fn mountSplit(io: std.Io, a: std.mem.Allocator, command: *std.ArrayList([]const u8), host: []const u8, bound: []const u8, dest: []const u8, rel: []const u8, inner: []const []const u8, writable: bool, mounted: *std.ArrayList([]const u8)) !void {
    try command.appendSlice(a, &.{ "--dir", dest });
    var dir = try std.Io.Dir.cwd().openDir(io, host, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList(struct { []const u8, bool }) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| try names.append(a, .{ try a.dupe(u8, entry.name), entry.kind == .directory });
    std.mem.sort(@TypeOf(names.items[0]), names.items, {}, struct {
        fn lessThan(_: void, l: @TypeOf(names.items[0]), r: @TypeOf(names.items[0])) bool {
            return std.mem.lessThan(u8, l[0], r[0]);
        }
    }.lessThan);
    for (names.items) |item| {
        const name, const is_dir = item;
        const sub = if (rel.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, name });
        const from = try std.fmt.allocPrint(a, "{s}/{s}", .{ bound, name });
        const to = try std.fmt.allocPrint(a, "{s}/{s}", .{ dest, name });
        const leads = for (inner) |path| {
            if (nested(sub, path)) break true;
        } else false;
        if (leads and is_dir) {
            try mountSplit(io, a, command, try std.fs.path.join(a, &.{ host, name }), from, to, sub, inner, writable, mounted);
            continue;
        }
        try command.appendSlice(a, &.{ if (writable) "--bind" else "--ro-bind", from, to });
        if (writable) try mounted.append(a, to);
    }
}

fn statEntry(io: std.Io, path: []const u8) !std.Io.File.Stat {
    const cwd = std.Io.Dir.cwd();
    for (path, 0..) |byte, i| {
        if (std.fs.path.isSep(byte) and (try cwd.statFile(io, path[0..i], .{ .follow_symlinks = false })).kind != .directory)
            return error.NonRegularFile;
    }
    return cwd.statFile(io, path, .{ .follow_symlinks = false });
}

fn executable(stat: std.Io.File.Stat) bool {
    return std.Io.File.Permissions.has_executable_bit and stat.permissions.toMode() & 0o100 != 0;
}

/// The execute bits git tracks, by workspace-relative path, read from the
/// repository's index file without running git. Windows sets it per run.
pub var tracked: ?std.StringHashMapUnmanaged(bool) = null;

/// Reads `.git/index` (versions 2 to 4) of the repository holding the
/// current directory. Without a repository or index, files fall back to
/// their `#!` line; an unreadable index is an error.
pub fn loadTracked(io: std.Io, a: std.mem.Allocator) !void {
    tracked = null;
    const cwd = std.Io.Dir.cwd();
    var dir: []const u8 = try std.process.currentPathAlloc(io, a);
    var prefix: []const u8 = "";
    const git = while (true) {
        const candidate = try std.fs.path.join(a, &.{ dir, ".git" });
        if (cwd.statFile(io, candidate, .{})) |stat| {
            if (stat.kind == .directory) break candidate;
            // A worktree or submodule names its git directory in a file.
            const text = try cwd.readFileAlloc(io, candidate, a, .limited(4096));
            const line = std.mem.trim(u8, text, " \t\r\n");
            if (!std.mem.startsWith(u8, line, "gitdir: ")) return error.InvalidGitFile;
            const target = line["gitdir: ".len..];
            break if (std.fs.path.isAbsolute(target)) target else try std.fs.path.join(a, &.{ dir, target });
        } else |_| {}
        const parent = std.fs.path.dirname(dir) orelse return;
        const name = std.fs.path.basename(dir);
        prefix = if (prefix.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ name, prefix });
        dir = parent;
    };
    const index = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ git, "index" }), a, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const config = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ git, "config" }), a, .limited(1024 * 1024)) catch "";
    var compact: std.ArrayList(u8) = .empty;
    for (config) |c| if (c != ' ' and c != '\t') try compact.append(a, std.ascii.toLower(c));
    const oid: usize = if (std.mem.indexOf(u8, compact.items, "objectformat=sha256") != null) 32 else 20;
    tracked = try parseIndex(a, index, oid, prefix);
}

fn parseIndex(a: std.mem.Allocator, index: []const u8, oid: usize, prefix: []const u8) !std.StringHashMapUnmanaged(bool) {
    if (index.len < 12 or !std.mem.eql(u8, index[0..4], "DIRC")) return error.InvalidGitIndex;
    const version = std.mem.readInt(u32, index[4..8], .big);
    if (version < 2 or version > 4) return error.UnsupportedGitIndex;
    const count = std.mem.readInt(u32, index[8..12], .big);
    var modes: std.StringHashMapUnmanaged(bool) = .empty;
    var at: usize = 12;
    var previous: []const u8 = "";
    for (0..count) |_| {
        const start = at;
        if (at + 40 + oid + 2 > index.len) return error.InvalidGitIndex;
        const mode = std.mem.readInt(u32, index[at + 24 ..][0..4], .big);
        at += 40 + oid;
        const flags = std.mem.readInt(u16, index[at..][0..2], .big);
        at += 2;
        if (version >= 3 and flags & 0x4000 != 0) at += 2;
        var name: []const u8 = undefined;
        if (version == 4) {
            // The name drops a varint count of bytes from the previous one.
            var strip: usize = 0;
            while (true) {
                if (at >= index.len) return error.InvalidGitIndex;
                const c = index[at];
                at += 1;
                strip = (strip << 7) | (c & 0x7f);
                if (c & 0x80 == 0) break;
                strip += 1;
            }
            if (strip > previous.len) return error.InvalidGitIndex;
            const end = std.mem.indexOfScalarPos(u8, index, at, 0) orelse return error.InvalidGitIndex;
            name = try std.mem.concat(a, u8, &.{ previous[0 .. previous.len - strip], index[at..end] });
            at = end + 1;
        } else {
            const end = std.mem.indexOfScalarPos(u8, index, at, 0) orelse return error.InvalidGitIndex;
            name = index[at..end];
            // Entries end with 1 to 8 NUL bytes, at a multiple of 8.
            at = start + ((end - start + 8) & ~@as(usize, 7));
        }
        previous = name;
        if (mode & 0o170000 != 0o100000) continue;
        const path = if (prefix.len == 0) name else if (std.mem.startsWith(u8, name, prefix) and name.len > prefix.len and name[prefix.len] == '/') name[prefix.len + 1 ..] else continue;
        try modes.put(a, path, mode & 0o111 != 0);
    }
    return modes;
}

/// Windows records no execute bit: a file git tracks takes git's mode, and
/// any other file that starts with `#!`, such as a generated script, counts
/// as executable.
fn windowsExecutable(io: std.Io, dir: std.Io.Dir, basename: []const u8, path: []const u8) bool {
    if (tracked) |modes| {
        var key: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (path.len <= key.len) {
            @memcpy(key[0..path.len], path);
            std.mem.replaceScalar(u8, key[0..path.len], '\\', '/');
            if (modes.get(key[0..path.len])) |exec| return exec;
        }
    }
    return script(io, dir, basename);
}

fn script(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    if (!windows) return false;
    const file = dir.openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var head: [2]u8 = undefined;
    const n = file.readPositionalAll(io, &head, 0) catch return false;
    return n == 2 and std.mem.eql(u8, &head, "#!");
}

/// An artifact or source: one regular file, or a directory of them. Only the
/// owner's execute bit survives; empty directories do not.
pub const Tree = struct {
    directory: bool,
    /// In byte order, with `/` separators. A file root has one empty path.
    files: []const File,

    pub const File = struct { path: []const u8, executable: bool };

    /// Symlinks and special files fail, so neither hashing, snapshots nor
    /// publication follows a link out of the tree.
    pub fn list(io: std.Io, allocator: std.mem.Allocator, path: []const u8, exclude: []const []const u8) !Tree {
        const stat = try statEntry(io, path);
        switch (stat.kind) {
            .file => return .{ .directory = false, .files = try allocator.dupe(File, &.{.{ .path = "", .executable = if (windows) windowsExecutable(io, std.Io.Dir.cwd(), path, path) else executable(stat) }}) },
            .directory => {},
            else => return error.NonRegularFile,
        }
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(allocator);
        defer walker.deinit();
        var files: std.ArrayList(File) = .empty;
        while (try walker.next(io)) |entry| {
            const name = try allocator.dupe(u8, entry.path);
            if (windows) std.mem.replaceScalar(u8, name, '\\', '/');
            for (exclude) |skip| {
                if (std.mem.eql(u8, skip, name)) break;
            } else switch (entry.kind) {
                .directory => try walker.enter(io, entry),
                .file => {
                    const info = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
                    if (info.kind != .file) return error.NonRegularFile;
                    const exec = if (windows) windowsExecutable(io, entry.dir, entry.basename, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, name })) else executable(info);
                    try files.append(allocator, .{ .path = name, .executable = exec });
                },
                else => return error.NonRegularFile,
            }
        }
        std.mem.sort(File, files.items, {}, struct {
            fn lessThan(_: void, a: File, b: File) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);
        return .{ .directory = true, .files = files.items };
    }

    /// Whether a file lies at or beneath `sub`, a path relative to the root.
    fn holds(self: Tree, sub: []const u8) bool {
        const i = std.sort.lowerBound(File, self.files, sub, struct {
            fn order(key: []const u8, file: File) std.math.Order {
                return std.mem.order(u8, key, file.path);
            }
        }.order);
        if (i == self.files.len) return false;
        const path = self.files[i].path;
        return std.mem.startsWith(u8, path, sub) and (path.len == sub.len or path[sub.len] == '/');
    }

    pub fn join(self: Tree, allocator: std.mem.Allocator, root: []const u8, file: File) ![]const u8 {
        return if (self.directory) std.fs.path.join(allocator, &.{ root, file.path }) else root;
    }
};

fn syncDir(io: std.Io, path: []const u8) !void {
    if (windows) return;
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (std.os.linux.errno(std.os.linux.fsync(dir.handle)) != .SUCCESS) return error.DirectorySyncFailed;
}

// Workers share one staging directory under the executor's workspace lock.
// Serialize publication, not sandbox execution.
var publication: std.Io.Mutex = .init;

fn publish(io: std.Io, allocator: std.mem.Allocator, work: []const u8, store: []const u8, outputs: []const Output) !void {
    publication.lockUncancelable(io);
    defer publication.unlock(io);
    const cwd = std.Io.Dir.cwd();
    const pending = ".out/store/.pending";
    try cwd.deleteTree(io, pending);
    try cwd.createDirPath(io, pending);
    errdefer cwd.deleteTree(io, pending) catch {};
    var synced: std.StringHashMapUnmanaged(void) = .empty;
    for (outputs) |output| {
        const built = try std.fs.path.join(allocator, &.{ work, output.path });
        const tree = try Tree.list(io, allocator, built, &.{});
        const root = try std.fs.path.join(allocator, &.{ pending, output.name });
        if (tree.directory) try cwd.createDirPath(io, root);
        for (tree.files) |entry| {
            const staged = try tree.join(allocator, root, entry);
            try cwd.copyFile(try tree.join(allocator, built, entry), cwd, staged, io, .{ .make_path = true });
            const file = try cwd.openFile(io, staged, .{ .mode = if (windows) .read_write else .read_only });
            defer file.close(io);
            try file.sync(io);
            var parent = std.fs.path.dirname(staged).?;
            while (parent.len > pending.len) : (parent = std.fs.path.dirname(parent).?) {
                if ((try synced.getOrPut(allocator, parent)).found_existing) break;
                try syncDir(io, parent);
            }
        }
    }
    const receipt = try cwd.createFile(io, pending ++ "/.complete", .{});
    defer receipt.close(io);
    try receipt.writeStreamingAll(io, "complete\n");
    try receipt.sync(io);
    try syncDir(io, pending);
    try cwd.rename(pending, cwd, store, io);
    try syncDir(io, ".out/store");
}

fn hashBytes(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), .little);
    hash.update(&length);
    hash.update(bytes);
}

extern "kernel32" fn GetSystemDirectoryW(path: [*]u16, size: u32) callconv(.winapi) u32;

// Do not search an untrusted workspace for executables on Windows.
pub fn systemTool(allocator: std.mem.Allocator, comptime name: []const u8) ![]const u8 {
    if (!windows) return name;
    var buffer: [32768]u16 = undefined;
    const n = GetSystemDirectoryW(&buffer, buffer.len);
    if (n == 0 or n >= buffer.len) return error.SystemDirectoryUnavailable;
    return std.fs.path.join(allocator, &.{ try std.unicode.wtf16LeToWtf8Alloc(allocator, buffer[0..n]), name ++ ".exe" });
}

const provisioner = @embedFile("provision.sh");

/// Makes a workspace toolchain lock usable, assembling its pinned tree in the
/// user cache on first use. Like run.sh, provisioning runs trusted host tools
/// (curl, tar and the lock's installers) for a trusted checkout. On Windows
/// the tree lives in the WSL2 user's cache, where actions run.
pub fn provision(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, lock: []const u8, offline: bool) !void {
    try checkPath(lock);
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, lock, allocator, .limited(2048));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const complete = try std.fmt.allocPrint(allocator, ".out/toolchains/{s}/.complete", .{std.fmt.bytesToHex(digest, .lower)});
    if (!windows) if (cwd.access(io, complete, .{})) |_| return else |_| {};
    var argv: std.ArrayList([]const u8) = .empty;
    if (windows) try argv.appendSlice(allocator, &.{
        try systemTool(allocator, "wsl"), "--cd", try std.process.currentPathAlloc(io, allocator), "--exec",
    });
    try argv.appendSlice(allocator, &.{ "bash", "-c", provisioner, "six-provision", if (windows) "--cache" else "--link" });
    if (offline) try argv.append(allocator, "--offline");
    try argv.append(allocator, lock);
    try cwd.createDirPath(io, ".out");
    const log_path = ".out/provision.log";
    const term = blk: {
        const log_file = try cwd.createFile(io, log_path, .{});
        defer log_file.close(io);
        var child = std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .{ .file = log_file },
            .stderr = .{ .file = log_file },
        }) catch |err| {
            if (windows and err == error.FileNotFound) return error.WslUnavailable;
            return err;
        };
        break :blk try child.wait(io);
    };
    if (cwd.readFileAlloc(io, log_path, allocator, .limited(1024 * 1024))) |text| {
        try log.writeAll(text);
    } else |_| {}
    if (term != .exited or term.exited != 0) return error.ToolchainUnavailable;
    if (!windows) try cwd.access(io, complete, .{});
}

fn runAction(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, stats: *Stats, tasks: []const Task, results: []const ?[]const u8, task: Task, action: Action) ![]const u8 {
    if (!std.mem.eql(u8, task.build, native) or
        !std.mem.eql(u8, task.host, native) or std.meta.stringToEnum(Platform, task.target) == null)
        return error.UnsupportedPlatform;

    if (action.argv.len == 0 or action.outputs.len == 0) return error.InvalidAction;
    try checkPath(action.toolchain);
    const toolchain = try std.Io.Dir.cwd().readFileAlloc(io, action.toolchain, allocator, .limited(2048));
    var toolchain_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(toolchain, &toolchain_digest, .{});
    const base = try std.fmt.allocPrint(allocator, ".out/toolchains/{s}", .{std.fmt.bytesToHex(toolchain_digest, .lower)});
    const rootfs = try std.fmt.allocPrint(allocator, "{s}/root", .{base});
    if (!windows) try std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(allocator, "{s}/.complete", .{base}), .{});
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, "six-action-v5"); // file or tree inputs: writable private copies keeping the execute bit
    // Exclusions only shape the trees hashed below, so leave them out: a
    // checkout with stale files to exclude keys like a clean one.
    var keyed = task;
    var keyed_action = action;
    const keyed_inputs = try allocator.dupe(Input, action.inputs);
    for (keyed_inputs) |*input| {
        input.exclude = &.{};
        input.executables = &.{};
    }
    keyed_action.inputs = keyed_inputs;
    keyed.action = keyed_action;
    hashBytes(&hash, try std.json.Stringify.valueAlloc(allocator, keyed, .{}));
    hashBytes(&hash, toolchain);
    const cwd = std.Io.Dir.cwd();
    var inputs = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer inputs.deinit();
    const trees = try allocator.alloc(?Tree, action.inputs.len);
    const contents = try allocator.alloc([]const []const u8, action.inputs.len);
    var remaining: usize = 64 * 1024 * 1024;
    for (action.inputs, 0..) |input, i| {
        try checkPath(input.path);
        if (input.overlay and input.producer == null) return error.InvalidInput;
        for (action.inputs[0..i]) |previous| {
            if (!input.overlay and !previous.overlay and std.mem.eql(u8, previous.path, input.path)) return error.DuplicateInputPath;
        }
        for (input.exclude) |skip| try checkPath(skip);
        if (input.link) |target| {
            if (input.source != null or input.producer != null or input.digest != null) return error.InvalidInput;
            if (target.len == 0 or target[0] == '/' or std.mem.indexOfScalar(u8, target, 0) != null) return error.InvalidLink;
            hashBytes(&hash, "link");
            hashBytes(&hash, target);
            trees[i] = null;
            contents[i] = &.{};
            continue;
        }
        if (input.script) |bytes| {
            if (input.source != null or input.producer != null or input.digest != null) return error.InvalidInput;
            const tree = Tree{ .directory = false, .files = try allocator.dupe(Tree.File, &.{.{ .path = "", .executable = true }}) };
            trees[i] = tree;
            contents[i] = try allocator.dupe([]const u8, &.{bytes});
            hashBytes(&hash, "script");
            hashBytes(&hash, bytes);
            continue;
        }
        if (input.digest) |digest| {
            const source = input.source orelse return error.InvalidInput;
            try checkPath(source);
            if (!std.mem.startsWith(u8, source, ".out/sources/")) return error.InvalidInput;
            const kind = (try statEntry(io, source)).kind;
            if (kind != .file and kind != .directory) return error.NonRegularFile;
            hashBytes(&hash, "pinned");
            hashBytes(&hash, digest);
            trees[i] = null;
            contents[i] = &.{};
            continue;
        }
        const path = if (input.source) |source| blk: {
            if (input.producer != null or input.output != null) return error.InvalidInput;
            try checkPath(source);
            break :blk source;
        } else blk: {
            const producer = try Plan.producerOf(tasks, task, input);
            break :blk try std.fs.path.join(allocator, &.{ results[producer] orelse return error.DependencyNotBuilt, input.output.? });
        };
        const tree = try Tree.list(io, allocator, path, input.exclude);
        trees[i] = tree;
        const blobs = try allocator.alloc([]const u8, tree.files.len);
        contents[i] = blobs;
        var count: [8]u8 = undefined;
        std.mem.writeInt(u64, &count, tree.files.len, .little);
        hashBytes(&hash, if (tree.directory) "tree" else "file");
        hashBytes(&hash, &count);
        for (tree.files, blobs) |file, *blob| {
            blob.* = try cwd.readFileAlloc(io, try tree.join(allocator, path, file), inputs.allocator(), .limited(remaining));
            remaining -= blob.len;
            hashBytes(&hash, file.path);
            hashBytes(&hash, if (file.executable) "x" else "-");
            hashBytes(&hash, blob.*);
        }
    }
    // An input may sit inside a directory input that has no files there;
    // bwrap then creates its mount point or link in that directory's copy,
    // or, for a pinned tree, beside its entries (see `mountSplit`).
    for (action.inputs) |inner| for (action.inputs, trees) |outer, tree| {
        if (inner.overlay or outer.overlay) continue;
        if (!nested(outer.path, inner.path)) continue;
        const sub = inner.path[outer.path.len + 1 ..];
        const copy = tree orelse {
            if (outer.digest == null) return error.OverlappingInputPath;
            const source = outer.source.?;
            if ((try statEntry(io, source)).kind != .directory) return error.OverlappingInputPath;
            // Every existing ancestor must be a directory, and the path itself new.
            var at: usize = 0;
            while (at <= sub.len) : (at += 1) {
                if (at < sub.len and sub[at] != '/') continue;
                const kind = (statEntry(io, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ source, sub[0..at] })) catch |err| switch (err) {
                    error.FileNotFound => break,
                    else => return err,
                }).kind;
                if (at == sub.len or kind != .directory) return error.OverlappingInputPath;
            }
            continue;
        };
        if (!copy.directory or copy.holds(sub)) return error.OverlappingInputPath;
    };
    for (action.outputs, 0..) |output, i| {
        try checkPath(output.name);
        try checkPath(output.path);
        if (output.mount) |dir| try checkPath(dir);
        if (std.mem.eql(u8, output.name, ".complete") or std.mem.startsWith(u8, output.name, ".complete/"))
            return error.InvalidOutputName;
        for (action.outputs[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, output.name)) return error.DuplicateOutputName;
        }
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const key = std.fmt.bytesToHex(digest, .lower);
    const store = try std.fmt.allocPrint(allocator, ".out/store/{s}", .{key});
    const complete = try std.fmt.allocPrint(allocator, "{s}/.complete", .{store});
    if (cwd.access(io, complete, .{})) |_| {
        for (action.outputs) |output| {
            const kind = (try statEntry(io, try std.fs.path.join(allocator, &.{ store, output.name }))).kind;
            if (kind != .file and kind != .directory) return error.NonRegularFile;
        }
        try log.print("cache hit {s}: {s}\n", .{ task.name, store });
        stats.hits += 1;
        return store;
    } else |err| switch (err) {
        error.FileNotFound => try cwd.deleteTree(io, store),
        else => return err,
    }

    const work = try std.fmt.allocPrint(allocator, ".out/work/{s}", .{key});
    // A miss gets fresh scratch space, including after an interrupted failure.
    try std.Io.Dir.cwd().deleteTree(io, work);
    try std.Io.Dir.cwd().createDirPath(io, work);
    const root = try std.process.currentPathAlloc(io, allocator);
    const output_dir = if (windows) work else try std.fs.path.join(allocator, &.{ root, work });
    const toolchain_root = if (windows) rootfs else try std.fs.path.join(allocator, &.{ root, rootfs });
    var command: std.ArrayList([]const u8) = .empty;
    const args_path = try std.fmt.allocPrint(allocator, "{s}.args", .{work});
    if (windows) {
        // Keep recipe arguments out of shell code. Only the digest-derived
        // toolchain path is relative to the WSL user's cache.
        try command.appendSlice(allocator, &.{
            try systemTool(allocator, "wsl"), "--cd",         root,      "--exec",                                                 "/bin/sh",                                                 "-c",
            \\root="${XDG_CACHE_HOME:-$HOME/.cache}/six/$1" args=$2 inputs=$3 skeleton=$4; shift 4
            \\test -f "$root/../.complete" || { echo 'Missing WSL toolchain: run six fetch' >&2; exit 1; }
            \\rm -rf -- "$skeleton" && mkdir -p -- "$skeleton" && tar -xf "$inputs/skeleton.tar" -C "$skeleton" || exit 1
            \\/usr/bin/bwrap --die-with-parent --unshare-all --ro-bind "$root" / --args 3 "$@" 3<"$args"
            \\status=$?
            \\rm -rf -- "$inputs" "$skeleton"
            \\exit "$status"
            ,
            "six",                            toolchain_root, args_path, try std.fmt.allocPrint(allocator, "{s}.inputs", .{work}), try std.fmt.allocPrint(allocator, "/tmp/six-{s}", .{key}),
        });
    } else {
        try command.appendSlice(allocator, &.{ "bwrap", "--die-with-parent", "--unshare-all", "--ro-bind", toolchain_root, "/" });
    }
    const options_start = command.items.len;
    // Never reopen an editor's live path after hashing it.
    const snapshots = try std.fmt.allocPrint(allocator, "{s}.inputs", .{work});
    try cwd.deleteTree(io, snapshots);
    try cwd.createDirPath(io, snapshots);
    defer cwd.deleteTree(io, snapshots) catch {};
    // Links and scripts outside copied trees, such as a pnpm layout, live in
    // one directory bound as /tmp/work: bwrap takes at most 9000 arguments,
    // fewer than a large layout's links would need one by one. On Windows,
    // WSL unpacks them from a tar into its own /tmp, where Linux symlinks and
    // execute bits work.
    const skeleton = if (windows) try std.fmt.allocPrint(allocator, "/tmp/six-{s}", .{key}) else try std.fs.path.join(allocator, &.{ root, snapshots, "skeleton" });
    var skeleton_tar: std.Io.Writer.Allocating = .init(allocator);
    if (!windows) try cwd.createDirPath(io, try std.fmt.allocPrint(allocator, "{s}/skeleton", .{snapshots}));
    const containers = try allocator.alloc(?usize, action.inputs.len);
    for (action.inputs, containers) |input, *slot| {
        slot.* = null;
        if (input.overlay or (input.link == null and input.script == null)) continue;
        for (action.inputs, trees, 0..) |outer, tree, j| {
            const copy = tree orelse continue;
            if (outer.overlay or !copy.directory or !nested(outer.path, input.path)) continue;
            if (slot.* == null or action.inputs[slot.*.?].path.len < outer.path.len) slot.* = j;
        }
        if (slot.* != null) continue;
        if (windows) {
            if (input.link) |target| try tarEntry(&skeleton_tar.writer, '2', input.path, target, 0o777, "") else try tarEntry(&skeleton_tar.writer, '0', input.path, "", 0o755, input.script.?);
        } else {
            const place = try std.fmt.allocPrint(allocator, "{s}/skeleton/{s}", .{ snapshots, input.path });
            try materialize(io, place, input);
        }
    }
    if (windows) {
        try skeleton_tar.writer.splatByteAll(0, 1024);
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/skeleton.tar", .{snapshots}), .data = skeleton_tar.written() });
    }
    try command.appendSlice(allocator, &.{
        "--proc",    "/proc", "--dev",  "/dev",
        "--tmpfs",   "/tmp",  "--bind", skeleton,
        "/tmp/work",
    });
    // Mount outer directories before the inputs inside them.
    const order = try allocator.alloc(usize, action.inputs.len);
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, action.inputs, struct {
        fn lessThan(all: []const Input, l: usize, r: usize) bool {
            return std.mem.lessThan(u8, all[l].path, all[r].path);
        }
    }.lessThan);
    // Overlays bind after every input, so their files shadow copied ones.
    for ([_]bool{ false, true }) |pass| for (order) |i| {
        const input = action.inputs[i];
        if (input.overlay != pass) continue;
        const entry = trees[i];
        const blobs = contents[i];
        const destination = try std.fmt.allocPrint(allocator, "/tmp/work/{s}", .{input.path});
        if (input.link != null or input.script != null) if (containers[i]) |j| {
            // Inside a copied tree: on Linux, write it into that tree's copy.
            if (!windows) {
                try materialize(io, try std.fmt.allocPrint(allocator, "{s}/{d}/{s}", .{ snapshots, j, input.path[action.inputs[j].path.len + 1 ..] }), input);
                continue;
            }
        } else continue;
        const tree = entry orelse {
            if (input.link) |target| {
                try command.appendSlice(allocator, &.{ "--symlink", target, destination });
                continue;
            }
            const pinned = input.source.?;
            if (windows and input.executables.len > 0) {
                try command.appendSlice(allocator, &.{ "--bind", pinned, destination });
                for (input.executables) |file| try command.appendSlice(allocator, &.{ "--chmod", "0755", try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, file }) });
                try command.appendSlice(allocator, &.{ "--remount-ro", destination });
                continue;
            }
            const bound = if (windows) pinned else try std.fs.path.join(allocator, &.{ root, pinned });
            var inner: std.ArrayList([]const u8) = .empty;
            for (action.inputs) |other| if (!other.overlay and nested(input.path, other.path)) try inner.append(allocator, other.path[input.path.len + 1 ..]);
            if (inner.items.len > 0) {
                var mounted: std.ArrayList([]const u8) = .empty;
                try mountSplit(io, allocator, &command, pinned, bound, destination, "", inner.items, windows and input.executables.len > 0, &mounted);
                if (windows and input.executables.len > 0) {
                    for (input.executables) |file| try command.appendSlice(allocator, &.{ "--chmod", "0755", try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, file }) });
                    for (mounted.items) |path| try command.appendSlice(allocator, &.{ "--remount-ro", path });
                }
                continue;
            }
            try command.appendSlice(allocator, &.{ "--ro-bind", bound, destination });
            continue;
        };
        const source = try std.fmt.allocPrint(allocator, "{s}/{d}", .{ snapshots, i });
        if (tree.directory) try cwd.createDirPath(io, source);
        for (tree.files, blobs) |file, bytes| {
            const snapshot = try tree.join(allocator, source, file);
            if (std.fs.path.dirname(snapshot)) |parent| try cwd.createDirPath(io, parent);
            const permissions: std.Io.File.Permissions = if (file.executable) .executable_file else .default_file;
            try cwd.writeFile(io, .{ .sub_path = snapshot, .data = bytes, .flags = .{ .permissions = permissions } });
        }
        const bound = if (windows) source else try std.fs.path.join(allocator, &.{ root, source });
        if (input.overlay) {
            // bwrap in WSL reads these paths, so they use `/` on Windows too.
            for (tree.files) |file| {
                const inside = if (tree.directory) try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, file.path }) else destination;
                const from = if (tree.directory) try std.fmt.allocPrint(allocator, "{s}/{s}", .{ bound, file.path }) else bound;
                try command.appendSlice(allocator, &.{ "--bind", from, inside });
                if (file.executable) try command.appendSlice(allocator, &.{ "--chmod", "0755", inside });
            }
            continue;
        }
        // A private copy, so tools may write beside their sources.
        try command.appendSlice(allocator, &.{ "--bind", bound, destination });
        // A Windows drive can report every file as 0644 inside WSL.
        for (tree.files) |file| if (file.executable) {
            const inside = if (tree.directory) try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, file.path }) else destination;
            try command.appendSlice(allocator, &.{ "--chmod", "0755", inside });
        };
    };
    // After the inputs, so an output directory shadows a copied source.
    for (action.outputs) |output| if (output.mount) |dir| {
        // bwrap in WSL reads this path, so it uses `/` on Windows too.
        const host = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ work, output.path });
        try cwd.createDirPath(io, host);
        try command.appendSlice(allocator, &.{ "--bind", if (windows) host else try std.fs.path.join(allocator, &.{ root, host }), try std.fmt.allocPrint(allocator, "/tmp/work/{s}", .{dir}) });
    };
    try command.appendSlice(allocator, &.{
        "--bind", output_dir, "/tmp/out", "--chdir", "/tmp/work", "--clearenv",
    });
    for (action.env) |entry| try command.appendSlice(allocator, &.{ "--setenv", entry.name, entry.value });
    if (windows) {
        // Windows caps a command line at 32767 characters, which a package
        // manager layout's mounts exceed, so bwrap reads its options from a
        // NUL-separated file in the workspace.
        var options: std.ArrayList(u8) = .empty;
        for (command.items[options_start..]) |arg| {
            try options.appendSlice(allocator, arg);
            try options.append(allocator, 0);
        }
        try cwd.writeFile(io, .{ .sub_path = args_path, .data = options.items });
        command.shrinkRetainingCapacity(options_start);
    }
    defer if (windows) cwd.deleteFile(io, args_path) catch {};
    try command.append(allocator, "--");
    try command.appendSlice(allocator, action.argv);
    try log.print("building {s} (pinned toolchain, network off, declared workspace files only)\n", .{task.name});
    try log.flush();
    stats.misses += 1;
    // Tool output goes to a host-side log beside (not inside) the scratch
    // directory, then to the caller's log, which may be a remote client.
    const log_path = try std.fmt.allocPrint(allocator, "{s}.log", .{work});
    const term = blk: {
        const log_file = try std.Io.Dir.cwd().createFile(io, log_path, .{});
        defer log_file.close(io);
        const stdout_file = if (action.stdout) |path| out: {
            try checkPath(path);
            const captured = try std.fs.path.join(allocator, &.{ work, path });
            if (std.fs.path.dirname(captured)) |parent| try cwd.createDirPath(io, parent);
            break :out try cwd.createFile(io, captured, .{});
        } else null;
        defer if (stdout_file) |file| file.close(io);
        var child = std.process.spawn(io, .{
            .argv = command.items,
            .stdin = .ignore,
            .stdout = .{ .file = stdout_file orelse log_file },
            .stderr = .{ .file = log_file },
        }) catch |err| {
            if (windows and err == error.FileNotFound) return error.WslUnavailable;
            return err;
        };
        break :blk try child.wait(io);
    };
    if (std.Io.Dir.cwd().readFileAlloc(io, log_path, allocator, .limited(1024 * 1024))) |bytes| {
        try log.writeAll(bytes);
    } else |err| try log.print("(tool log {s} unavailable: {s})\n", .{ log_path, @errorName(err) });
    if (term != .exited or term.exited != 0) {
        // A failing check reports on its captured output.
        if (action.stdout) |path| if (cwd.readFileAlloc(io, try std.fs.path.join(allocator, &.{ work, path }), allocator, .limited(1024 * 1024))) |bytes| {
            try log.writeAll(bytes);
        } else |_| {};
        return error.BuildFailed;
    }
    try publish(io, allocator, work, store, action.outputs);
    for (action.outputs) |output| {
        const artifact = try std.fs.path.join(allocator, &.{ store, output.name });
        try log.print("artifact {s}/{s}: {s}\n", .{ task.name, output.name, artifact });
    }
    return store;
}

/// Validates a whole plan without running it: every dependency resolves, no
/// cycle exists anywhere, and artifact inputs name declared producers' outputs.
pub fn analyze(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, tasks: []const Task) !Plan {
    // Deterministic internal fingerprint, not a transport or an app-side encoder.
    const data = try std.json.Stringify.valueAlloc(allocator, tasks, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    for (tasks, 0..) |task, i| {
        for (tasks[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, task.name)) return error.DuplicateTaskName;
        }
    }
    const plan = try graphFromPlan(io, allocator, log, tasks, digest);
    const states = try allocator.alloc(u8, tasks.len);
    @memset(states, 0);
    var order: std.ArrayList(usize) = .empty;
    for (tasks, 0..) |task, i| {
        try plan.visit(states, &order, allocator, i);
        const action = task.action orelse continue;
        for (action.inputs) |input| {
            if (input.source == null) _ = try Plan.producerOf(tasks, task, input);
        }
    }
    return plan;
}

/// Builds the selected group from an analyzed plan.
pub fn build(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, stats: *Stats, jobs: usize, plan: *const Plan, group: []const u8) !void {
    var scheduler = try Scheduler.init(io, allocator, log, stats, plan.tasks.len, jobs);
    defer scheduler.deinit();
    for (scheduler.nodes, 0..) |*node, i| node.deps = plan.edges[plan.offsets[i]..plan.offsets[i + 1]];
    try log.print("Selected group: {s}\nBuild order:\n", .{group});
    for (plan.tasks, 0..) |task, i| {
        if (std.mem.eql(u8, task.group, group)) try scheduler.activate(plan.tasks, i);
    }
    if (scheduler.ready.items.len == 0) return error.UnknownGroup;
    while (try scheduler.next(plan.tasks)) |_| {}
}

/// A request may extend its plan between completions. Workers retain only
/// immutable task prefixes and completed inputs; graph rows stay on the coordinator.
pub const Scheduler = struct {
    const Event = union(enum) { finished: *Job };
    const Node = struct {
        deps: []const u32 = &.{},
        active: bool = false,
        done: bool = false,
        remaining: usize = 0,
        consumers: std.ArrayList(usize) = .empty,
    };
    io: std.Io,
    allocator: std.mem.Allocator,
    log: *std.Io.Writer,
    stats: *Stats,
    workers: std.Io.Select(Event),
    results: []?[]const u8,
    nodes: []Node,
    ready: std.ArrayList(usize),
    head: usize = 0,
    jobs: []Job,
    running: usize = 0,

    pub fn init(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, stats: *Stats, capacity: usize, limit: usize) !Scheduler {
        const results = try a.alloc(?[]const u8, capacity);
        @memset(results, null);
        const nodes = try a.alloc(Node, capacity);
        @memset(nodes, .{});
        const jobs = try a.alloc(Job, @min(capacity, limit));
        @memset(jobs, .{});
        return .{
            .io = io,
            .allocator = a,
            .log = log,
            .stats = stats,
            .results = results,
            .nodes = nodes,
            .ready = try .initCapacity(a, capacity),
            .jobs = jobs,
            .workers = .init(io, try a.alloc(Event, jobs.len)),
        };
    }

    pub fn deinit(self: *Scheduler) void {
        while (self.running != 0) _ = self.finish() catch continue;
        self.workers.group.await(self.io) catch unreachable;
        for (self.jobs) |*job| job.arena.deinit();
    }

    /// Package tasks refer only to earlier builds. During lock/fetch, keep
    /// builds dormant until some scanner needs their artifacts.
    pub fn append(self: *Scheduler, tasks: []const Task, deps: []const u32, required: bool) !void {
        const i = tasks.len - 1;
        for (deps) |dep| std.debug.assert(dep < i);
        self.nodes[i].deps = deps;
        if (required) try self.activate(tasks, i);
    }

    fn activate(self: *Scheduler, tasks: []const Task, i: usize) !void {
        const node = &self.nodes[i];
        if (node.active) return;
        node.active = true;
        for (node.deps) |dep| {
            const child = &self.nodes[dep];
            if (child.done) continue;
            try self.activate(tasks, dep);
            try child.consumers.append(self.allocator, i);
            node.remaining += 1;
        }
        if (node.remaining == 0) self.ready.appendAssumeCapacity(i);
        const w = self.log;
        const task = tasks[i];
        try w.print("  {s} [{s}:{s}] build={s} host={s} target={s}", .{
            task.name, task.group, if (task.action != null) "action" else "aggregate", task.build, task.host, task.target,
        });
        if (task.deps.len > 0) {
            try w.writeAll(" after ");
            for (task.deps, 0..) |dep, j| {
                if (j > 0) try w.writeAll(", ");
                try w.writeAll(dep);
            }
        }
        try w.writeAll("\n");
    }

    fn complete(self: *Scheduler, i: usize) void {
        self.nodes[i].done = true;
        for (self.nodes[i].consumers.items) |consumer| {
            const node = &self.nodes[consumer];
            node.remaining -= 1;
            if (node.remaining == 0) self.ready.appendAssumeCapacity(consumer);
        }
    }

    pub fn next(self: *Scheduler, tasks: []const Task) !?usize {
        try self.log.flush();
        while (self.head < self.ready.items.len and self.running < self.jobs.len) {
            const i = self.ready.items[self.head];
            self.head += 1;
            if (tasks[i].action == null) {
                self.complete(i);
                continue;
            }
            const job = for (self.jobs) |*slot| {
                if (!slot.busy) break slot;
            } else unreachable;
            job.index = i;
            try self.workers.concurrent(.finished, Job.run, .{ job, self.io, tasks, self.results });
            job.busy = true;
            self.running += 1;
        }
        if (self.running == 0) return null;
        return try self.finish();
    }

    fn finish(self: *Scheduler) !usize {
        const job = (try self.workers.await()).finished;
        self.running -= 1;
        job.busy = false;
        defer _ = job.arena.reset(.free_all);
        self.stats.hits += job.stats.hits;
        self.stats.misses += job.stats.misses;
        try self.log.writeAll(job.output.written());
        try self.log.flush();
        self.results[job.index] = try self.allocator.dupe(u8, try job.result);
        self.complete(job.index);
        return job.index;
    }
};

const Job = struct {
    busy: bool = false,
    index: usize = undefined,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    stats: Stats = .{},
    output: std.Io.Writer.Allocating = undefined,
    result: anyerror![]const u8 = undefined,

    fn run(job: *Job, io: std.Io, tasks: []const Task, results: []const ?[]const u8) *Job {
        const task = tasks[job.index];
        const a = job.arena.allocator();
        job.stats = .{};
        job.output = .init(a);
        job.result = runAction(io, a, &job.output.writer, &job.stats, tasks, results, task, task.action.?);
        return job;
    }
};
