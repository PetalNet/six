// Generic action executor for the pure Roc plan.
const std = @import("std");
const builtin = @import("builtin");
const download = @import("download.zig");
const events = @import("events.zig");
const times = @import("times.zig");
const prebuilt = @import("prebuilt.zig");
const cleanup = @import("cleanup.zig");

const windows = builtin.os.tag == .windows;
pub const native = "linux-" ++ @tagName(builtin.cpu.arch);
/// What a build is for. Its names are those of Build.roc's `Target`.
pub const Target = enum(u2) {
    @"x64-linux",
    @"arm64-linux",
    @"x64-windows",
    @"arm64-windows",

    /// This machine, or rather what runs its actions.
    pub fn default(wsl: bool) Target {
        const arm = builtin.cpu.arch == .aarch64;
        return if (windows and !wsl) (if (arm) .@"arm64-windows" else .@"x64-windows") else if (arm) .@"arm64-linux" else .@"x64-linux";
    }
};
pub const default_target = std.meta.stringToEnum(Platform, @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.cpu.arch)).?;
pub const Platform = enum {
    @"linux-x86_64",
    @"linux-aarch64",
    @"windows-x86_64",
    @"windows-aarch64",
};

pub const Input = struct {
    path: []const u8,
    source: ?[]const u8 = null,
    /// Identity of an immutable source in the user cache, which Six verified
    /// before publishing. Keys use it instead of the bytes, and the action
    /// mounts the source in place instead of a snapshot. Only Six sets it: a
    /// false one would store a result under another action's key.
    digest: ?[]const u8 = null,
    /// An executable file with these bytes, such as a script in a plan. Six
    /// writes it, so it runs even where mounts drop the execute bit.
    script: ?[]const u8 = null,
    /// Files in a pinned unpacked archive whose entries had the execute bit,
    /// which a Windows drive loses. On Windows they are marked executable
    /// inside the sandbox; the digest already covers them.
    executables: []const []const u8 = &.{},
    /// Subpaths of a directory input left out of its listing and key, such as
    /// a local `node_modules` that an install replaces.
    exclude: []const []const u8 = &.{},
    producer: ?[]const u8 = null,
    output: ?[]const u8 = null,
    /// Bind each file of a dependency's output tree beneath `path` instead of
    /// the tree itself, so it lands inside a copied source directory, such as
    /// a member's generated `src/typegen.d.ts`. Its files shadow copied ones.
    overlay: bool = false,
    /// Names that keep the bytes of the files in a source directory: of a file
    /// itself, or of a directory above it. Every other file is empty, and
    /// counts toward the key by its path alone, for a tool that only asks which
    /// files there are.
    keep: ?[]const []const u8 = null,

    /// Whether the file at `path` of this directory has its own bytes.
    fn keeps(self: Input, path: []const u8) bool {
        const names = self.keep orelse return true;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| for (names) |name| {
            if (std.mem.eql(u8, part, name)) return true;
        };
        return false;
    }
};
pub const Output = struct {
    name: []const u8,
    path: []const u8,
    /// A directory under /tmp/work bound to this output, for tools that write
    /// beside their sources, such as a `dist` build.
    mount: ?[]const u8 = null,
    /// Keep the directory as the tool wrote it, relative links included.
    /// Actions mount its entries read-only in place, and keys use its digest.
    tree: bool = false,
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
    /// The input directory the tool starts in, instead of the one above them.
    directory: ?[]const u8 = null,
    /// What a tool can reuse from its last run, if the build `resumes`.
    state: ?State = null,

    /// `name` is the workspace's name for a directory that stays between runs as
    /// `/tmp/state`, and `again` the arguments that make the tool use it.
    pub const State = struct { name: []const u8, again: []const []const u8 };
};
pub const Task = struct {
    name: []const u8,
    group: []const u8,
    host: []const u8,
    deps: []const []const u8,
    action: ?Action,
    /// Whether the action writes `Fragment` JSON to its output `graph.json`.
    chooses: bool = false,
    /// What the fragment's result supplies in the choosing task's place. `*`
    /// stands for whatever the result itself declares.
    expands: []const []const u8 = &.{},
    /// Origins, such as `https://static.crates.io`, that tasks in the chosen
    /// graph may fetch from. Only a chooser in the plan can introduce one.
    origins: []const []const u8 = &.{},
    /// In place of an action, a pinned download that becomes output `source`.
    fetch: ?download.Download = null,
    /// URLs that serve the code which the action compiles, if it is not the user's own.
    from: []const []const u8 = &.{},
    /// Whether what the action prints matters only if it fails.
    quiet: bool = false,
    /// Where the graph that this task chooses belongs, if it is another project's.
    workspace: ?Workspace = null,
    /// The package of another project that this task is a part of. The first of
    /// `from` is then that project's archive, which may offer results. Only Six
    /// sets it.
    package: ?[]const u8 = null,
    /// The prebuilt results that this project offers. Only Six sets it.
    offer: ?prebuilt.Offer = null,

    /// Whether the action only runs a compiled plan. No publisher has its
    /// result, since its key covers the whole plan.
    fn configures(self: Task) bool {
        const action = self.action orelse return false;
        if (action.argv.len == 0) return false;
        return for (action.inputs) |input| {
            const producer = input.producer orelse continue;
            if (std.mem.eql(u8, producer, Graph.project_plan) and std.mem.eql(u8, std.mem.cutPrefix(u8, action.argv[0], "/tmp/work/") orelse "", input.path)) break true;
        } else false;
    }

    /// `name` is an output, or a path inside one that is a directory. Whether
    /// such a path exists is known only once the task has run.
    fn provides(self: Task, name: []const u8) !void {
        try checkPath(name);
        if (self.fetch != null) return if (holds("source", name)) {} else error.UnknownOutput;
        const action = self.action orelse return error.NoDependencyOutput;
        if (self.chooses) {
            for (self.expands) |output| if (std.mem.eql(u8, output, "*") or holds(output, name)) return;
        } else for (action.outputs) |output| if (holds(output.name, name)) return;
        return error.UnknownOutput;
    }

    fn holds(output: []const u8, name: []const u8) bool {
        return std.mem.eql(u8, output, name) or nested(output, name);
    }
};

/// Where the executor keeps the compiled plan and Six's Roc platform.
pub const configurer_path = ".out/six-configure";
pub const platform_path = ".out/platform";

/// Another project, whose compiled plan chooses a graph. Nobody vouches for that
/// plan, so Six holds its graph to the project: see `Graph.adopt`.
pub const Workspace = struct {
    /// The task that fetches the project's archive, and the plan's directory in
    /// it, or nothing for its root.
    files: []const u8,
    directory: []const u8,
    /// The task that compiles the project's plan.
    plan: []const u8,
    /// The tasks that the graph may use, by the names that it has for them.
    uses: []const Use,

    pub const Use = struct { name: []const u8, task: []const u8 };
};

/// A graph chosen by an action at build time. All its tasks run. They may
/// depend on each other and on any task their chooser can see. `result` names
/// one of those, unless nothing uses the graph's outputs. A plan as a whole is
/// one too, without a result.
///
/// `offer` is what the plan that wrote the graph says of its prebuilt results.
/// It counts for the plan as a whole, and where a graph enters another project.
pub const Fragment = struct { tasks: []Task, result: ?[]const u8, offer: ?prebuilt.Offer = null };
/// Limits on chosen graphs, which could otherwise grow without end.
const max_tasks = 16384;
const max_depth = 64;

/// An analyzed plan: the declared tasks plus dense dependency rows. A
/// persistent executor retains one of these between builds and replacements.
pub const Plan = struct {
    tasks: []const Task,
    // Compressed sparse rows: offsets[i]..offsets[i+1] are task i's edge IDs.
    offsets: []u32,
    edges: []u32,
    digest: [32]u8,
    /// Where `six export` publishes to.
    offer: ?prebuilt.Offer = null,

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

    /// Resolves an artifact input to its producer's task ID. `ids` holds the
    /// task's dependencies, in the order of `task.deps`.
    fn producerOf(tasks: []const Task, ids: []const u32, task: Task, input: Input) !usize {
        const name = input.producer orelse return error.InvalidInput;
        const producer = for (task.deps, ids) |dep, id| {
            if (std.mem.eql(u8, dep, name)) break id;
        } else return error.UndeclaredDependency;
        try tasks[producer].provides(input.output orelse return error.InvalidInput);
        return producer;
    }
};

/// A finished task's outputs: a directory in the store that holds each by
/// name, or, with a digest, one verified source to mount in place.
pub const Built = struct {
    /// A fetched source, which `digest` identifies, or empty for an action.
    path: []const u8 = "",
    digest: ?[]const u8 = null,
    outputs: []const Stored = &.{},
    /// The action's key.
    key: []const u8 = "",
    /// Whether the files are elsewhere, and only their digests are known.
    absent: bool = false,

    /// Where the output `name`, or a path inside it, is.
    fn find(self: Built, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        if (self.digest != null) return std.fs.path.join(a, &.{ self.path, name["source".len..] });
        for (self.outputs) |output| {
            if (Task.holds(output.name, name)) return inCache(a, "store/{s}/{s}", .{ output.entry, name });
        }
        return error.UnknownOutput;
    }
};

/// An output in the store. `entry` is a digest of its name and contents, so
/// actions that make the same output share it.
pub const Stored = struct {
    name: []const u8,
    entry: []const u8,
    /// The digest that `hashTree` gives a kept tree.
    tree: ?[]const u8 = null,

    pub fn path(self: Stored, a: std.mem.Allocator) ![]const u8 {
        return inCache(a, "store/{s}/{s}", .{ self.entry, self.name });
    }

    /// Whether `entry` is what a kept tree with the digest `tree` gets. Later
    /// actions key on that digest and never read the tree to check it.
    pub fn matches(self: Stored) bool {
        const tree = self.tree orelse return true;
        var hash = entryHash(self.name);
        hashBytes(&hash, "tree");
        hashBytes(&hash, tree);
        return std.mem.eql(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower), self.entry);
    }
};

fn entryHash(name: []const u8) std.crypto.hash.sha2.Sha256 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, "six-output-v1");
    hashBytes(&hash, name);
    return hash;
}

pub const Stats = struct { hits: u32 = 0, misses: u32 = 0 };

/// Events in place of the log, which then goes to `detail`. That holds only the
/// latest step, so that a failure can show it.
pub const Report = struct { sink: events.Sink, detail: *std.Io.Writer.Allocating };

/// Prints `github.com/OWNER/NAME` for one of GitHub's archives, or else the URL.
fn printRepository(out: *std.Io.Writer, url: []const u8) !void {
    if (std.mem.cutPrefix(u8, url, "https://codeload.github.com/")) |path| {
        if (std.mem.findScalar(u8, path, '/')) |owner| {
            if (std.mem.findScalarPos(u8, path, owner + 1, '/')) |name| return out.print("github.com/{s}", .{path[0..name]});
        }
    }
    try out.writeAll(url);
}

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

/// Held shared while writing a file that an action may run, and alone while
/// starting a process. A forked child holds every open file until it execs, and
/// Linux refuses to run a file that any process has open for writing.
pub var forking: std.Io.RwLock = .init;

/// Returns once the child has execed.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    forking.lockUncancelable(io);
    defer forking.unlock(io);
    return std.process.spawn(io, options);
}

var names_host: std.atomic.Value(enum(u8) { unknown, yes, no }) = .init(.unknown);

/// Whether a sandbox may set its host name. Docker's default system call filter
/// refuses, and bwrap then stops.
fn mayNameHost(io: std.Io) bool {
    if (names_host.load(.monotonic) == .unknown) {
        const works = blk: {
            var child = spawn(io, .{
                .argv = &.{ "bwrap", "--unshare-all", "--ro-bind", "/", "/", "--hostname", "localhost", "true" },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch break :blk true;
            const term = child.wait(io) catch break :blk true;
            break :blk term == .exited and term.exited == 0;
        };
        names_host.store(if (works) .yes else .no, .monotonic);
    }
    return names_host.load(.monotonic) == .yes;
}

fn copyFile(io: std.Io, source: []const u8, dest: []const u8, options: std.Io.Dir.CopyFileOptions) !void {
    forking.lockSharedUncancelable(io);
    defer forking.unlockShared(io);
    const cwd = std.Io.Dir.cwd();
    try cwd.copyFile(source, cwd, dest, io, options);
}

fn writeFile(io: std.Io, options: std.Io.Dir.WriteFileOptions) !void {
    forking.lockSharedUncancelable(io);
    defer forking.unlockShared(io);
    try std.Io.Dir.cwd().writeFile(io, options);
}

/// Stats a path whose parent components are real directories, not links.
/// Creates a script or copy of a pinned file at host path `place`.
fn materialize(io: std.Io, place: []const u8, input: Input) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(place)) |parent| try cwd.createDirPath(io, parent);
    if (input.source) |source| return copyFile(io, source, place, .{});
    try writeFile(io, .{ .sub_path = place, .data = input.script.?, .flags = .{ .permissions = .executable_file } });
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

/// Appends a file with the bytes of `source`.
fn tarFile(io: std.Io, a: std.mem.Allocator, w: *std.Io.Writer, path: []const u8, source: []const u8) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, source, a, .limited(64 * 1024 * 1024));
    defer a.free(bytes);
    try tarEntry(w, '0', path, "", 0o644, bytes);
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

/// Rebuilds the kept tree `host` in the fresh directory `place`, which the
/// sandbox sees as `dest`. Links are recreated, since bwrap takes too few
/// arguments to mount thousands. Other entries are mounted read-only and listed
/// in `mounted`, except directories that hold only links or lead to `inner`.
fn placeTree(io: std.Io, a: std.mem.Allocator, command: *std.ArrayList([]const u8), host: []const u8, place: []const u8, dest: []const u8, rel: []const u8, inner: []const []const u8, mounted: *std.ArrayList([]const u8)) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, place);
    var dir = try cwd.openDir(io, host, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const name = try a.dupe(u8, entry.name);
        const from = try std.fs.path.join(a, &.{ host, name });
        const at = try std.fs.path.join(a, &.{ place, name });
        const to = try std.fmt.allocPrint(a, "{s}/{s}", .{ dest, name });
        if (entry.kind == .sym_link) {
            var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try cwd.symLink(io, target[0..try dir.readLink(io, name, &target)], at, .{});
            continue;
        }
        const sub = if (rel.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ rel, name });
        const split = entry.kind == .directory and for (inner) |path| {
            if (nested(sub, path)) break true;
        } else entry.kind == .directory and try onlyLinks(io, dir, name);
        if (split) {
            try placeTree(io, a, command, from, at, to, sub, inner, mounted);
            continue;
        }
        try command.appendSlice(a, &.{ "--ro-bind", from, to });
        try mounted.append(a, to);
    }
}

/// Copies the kept tree `host` into the directory `place`, which is where the
/// sandbox has input `i`, an overlay. Its entries replace files and links that
/// are there, and its directories join those that are. The copies are the
/// action's own, so it can write over them. Each file's modification time is
/// the Unix epoch, as in an archive made to be reproduced. A file `.wh.NAME`
/// removes `NAME` in place of a copy, as in a layer of an OCI image. Nothing
/// is written through a link, or where the sandbox would have another input
/// or one of Six's own mounts.
fn layTree(io: std.Io, a: std.mem.Allocator, host: []const u8, place: []const u8, inputs: []const Input, i: usize, rooted: bool) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, place);
    const base = inputs[i].path;
    for (try treeEntries(io, a, host)) |found| {
        var entry = found;
        const name = std.fs.path.basenamePosix(entry.path);
        const removes = entry.kind == .file and name.len > whiteout.len and std.mem.startsWith(u8, name, whiteout);
        if (removes) entry.path = try std.fs.path.join(a, &.{ std.fs.path.dirnamePosix(entry.path) orelse "", name[whiteout.len..] });
        const inside = if (base.len == 0) entry.path else try std.fmt.allocPrint(a, "{s}/{s}", .{ base, entry.path });
        for (inputs) |other| {
            if (!other.overlay and (std.mem.eql(u8, other.path, inside) or nested(other.path, inside))) return error.OverlappingInputPath;
        }
        if (rooted) inline for (.{ "proc", "dev", "tmp" }) |taken| {
            if (std.mem.eql(u8, inside, taken) or nested(taken, inside)) return error.InvalidPath;
        };
        const at = try std.fs.path.join(a, &.{ place, entry.path });
        const present: ?std.Io.File.Kind = if (statEntry(io, at)) |stat| stat.kind else |err| switch (err) {
            error.FileNotFound => null,
            error.NonRegularFile => return error.OverlappingInputPath,
            else => return err,
        };
        if (removes) {
            if (present != null) try cwd.deleteTree(io, at);
            continue;
        }
        if (entry.kind == .directory) {
            if (present == null) try cwd.createDir(io, at, .default_dir) else if (present != .directory) return error.OverlappingInputPath;
            continue;
        }
        if (present == .directory) return error.OverlappingInputPath;
        if (present != null) try cwd.deleteFile(io, at);
        if (entry.kind == .sym_link) {
            try cwd.symLink(io, entry.link, at, .{});
            continue;
        }
        try copyFile(io, try std.fs.path.join(a, &.{ host, entry.path }), at, .{ .permissions = if (entry.executable) .executable_file else .default_file });
        // A tool that asks whether one installed file is newer than another, as
        // Guile does of a compiled module, gets the same answer on every run.
        try cwd.setTimestamps(io, at, .{ .modify_timestamp = .{ .new = .zero } });
    }
}

/// What the name of a file starts with if it stands for the removal of another.
const whiteout = ".wh.";

/// Gives a kept tree at `root` the modes and ages that `layTree` gives its
/// copies, so that an action sees the same whether the tree is copied or
/// mounted: directories 0755, files 0755 or 0644, no file under two names, and
/// everything as old as the Unix epoch. The age of `root` itself is last, and
/// says that the rest is done.
fn settleTree(io: std.Io, a: std.mem.Allocator, root: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const entries = try treeEntries(io, a, root);
    const spare = try std.fmt.allocPrint(a, "{s}.link", .{root});
    for (entries) |entry| {
        const at = try std.fs.path.join(a, &.{ root, entry.path });
        switch (entry.kind) {
            .directory => try cwd.setFilePermissions(io, at, .fromMode(0o755), .{}),
            .file => {
                const mode: std.Io.File.Permissions = .fromMode(if (entry.executable) 0o755 else 0o644);
                if ((try cwd.statFile(io, at, .{ .follow_symlinks = false })).nlink > 1) {
                    try copyFile(io, at, spare, .{ .permissions = mode });
                    try cwd.rename(spare, cwd, at, io);
                }
                try cwd.setFilePermissions(io, at, mode, .{});
            },
            else => {},
        }
    }
    // After every rename, which makes a directory newer.
    const epoch: std.Io.Dir.SetTimestampsOptions = .{ .follow_symlinks = false, .modify_timestamp = .{ .new = .zero } };
    for (entries) |entry| try cwd.setTimestamps(io, try std.fs.path.join(a, &.{ root, entry.path }), epoch);
    try cwd.setTimestamps(io, root, epoch);
}

/// Makes `path` a character device 0:0, which removes what a lower directory
/// of an overlay mount has under that name. Linux 5.8 and later let any user.
fn whiteOut(a: std.mem.Allocator, path: []const u8) !void {
    const linux = std.os.linux;
    if (linux.errno(linux.mknodat(linux.AT.FDCWD, try a.dupeSentinel(u8, path, 0), linux.S.IFCHR, 0)) != .SUCCESS) return error.WhiteoutFailed;
}

var mounts_layers: std.atomic.Value(enum(u8) { unknown, yes, no }) = .init(.unknown);

/// Whether a sandbox may have an overlay mount that writes beneath `scratch`,
/// and can remove a directory of a lower one there. bwrap has such mounts from
/// 0.11 on. A container's system call filter or AppArmor profile can refuse
/// them, the kernel does where `scratch` is itself in an overlay mount, and
/// tmpfs cannot record that a lower directory is gone.
fn mayMountLayers(io: std.Io, a: std.mem.Allocator, scratch: []const u8) bool {
    if (mounts_layers.load(.monotonic) == .unknown) {
        const works = probeLayers(io, a, scratch) catch false;
        mounts_layers.store(if (works) .yes else .no, .monotonic);
    }
    return mounts_layers.load(.monotonic) == .yes;
}

fn probeLayers(io: std.Io, a: std.mem.Allocator, scratch: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    const lower = try std.fmt.allocPrint(a, "{s}/probe-lower", .{scratch});
    const upper = try std.fmt.allocPrint(a, "{s}/probe-upper", .{scratch});
    const work = try std.fmt.allocPrint(a, "{s}/overlay", .{scratch});
    defer {
        dropMount(io, a, scratch);
        cwd.deleteTree(io, lower) catch {};
        cwd.deleteTree(io, upper) catch {};
    }
    try cwd.createDirPath(io, try std.fmt.allocPrint(a, "{s}/kept", .{lower}));
    try cwd.createDirPath(io, upper);
    try cwd.createDirPath(io, work);
    try whiteOut(a, try std.fmt.allocPrint(a, "{s}/gone", .{lower}));
    var child = try spawn(io, .{
        .argv = &.{ "bwrap", "--unshare-all", "--uid", "0", "--gid", "0", "--ro-bind", "/", "/", "--tmpfs", "/tmp", "--overlay-src", lower, "--overlay", upper, work, "/tmp/root", "rmdir", "/tmp/root/kept" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    return term == .exited and term.exited == 0;
}

/// Removes the work directory of an overlay mount beneath `scratch`. The
/// kernel leaves a directory in it that nobody may enter.
fn dropMount(io: std.Io, a: std.mem.Allocator, scratch: []const u8) void {
    const cwd = std.Io.Dir.cwd();
    const work = std.fmt.allocPrint(a, "{s}/overlay", .{scratch}) catch return;
    cwd.setFilePermissions(io, std.fmt.allocPrint(a, "{s}/work", .{work}) catch return, .fromMode(0o700), .{}) catch {};
    cwd.deleteTree(io, work) catch {};
}

/// An overlay mount takes its lower directories as one string of mount
/// options, which is at most a page. bwrap names each in 18 bytes or fewer.
const max_layers = 200;

/// The directories that an overlay mount reads for the root of an action whose
/// inputs are the root, lowest first: its layers as the store has them, so that
/// none is copied. Null if a sandbox may have no such mount, or if the action
/// would not see what `layTree` gives it, which then says what is wrong.
/// `scratch` is the action's own, and gets a directory after each layer that
/// removes files, to remove them from the mount, and one that holds copies of
/// the lowest layers where there are more than a mount takes.
fn mountLayers(io: std.Io, a: std.mem.Allocator, inputs: []const Input, trees: []const ?Tree, placed: []const bool, scratch: []const u8) !?[]const []const u8 {
    const cwd = std.Io.Dir.cwd();
    var last: ?usize = null;
    for (inputs, trees, placed, 0..) |input, tree, file, i| {
        if (!input.overlay or tree != null or file) continue;
        if (input.path.len > 0 or !std.mem.startsWith(u8, input.digest.?, tree_pin)) return null;
        last = i;
    }
    // Files of the workspace lie on the layers that come before them.
    for (inputs[0 .. last orelse return null], trees[0..last.?]) |input, tree| {
        if (input.overlay and tree != null and input.path.len == 0) return null;
    }
    if (!mayMountLayers(io, a, scratch)) return null;

    const Lower = struct { path: []const u8, input: ?usize };
    var lowers: std.ArrayList(Lower) = .empty;
    var kinds: std.StringHashMapUnmanaged(std.Io.File.Kind) = .empty;
    for (inputs[0 .. last.? + 1], trees[0 .. last.? + 1], placed[0 .. last.? + 1], 0..) |input, tree, file, i| {
        if (!input.overlay or tree != null or file) continue;
        const host = input.source.?;
        if ((try statEntry(io, host)).mtime.nanoseconds != 0) {
            // A tree that an earlier Six kept. No mount reads it yet.
            const lock = try lockCache(io, a, "settle");
            defer lock.close(io);
            if ((try statEntry(io, host)).mtime.nanoseconds != 0) try settleTree(io, a, host);
        }
        const entries = try treeEntries(io, a, host);
        var gone: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |entry| {
            const name = std.fs.path.basenamePosix(entry.path);
            if (entry.kind != .file or name.len <= whiteout.len or !std.mem.startsWith(u8, name, whiteout)) continue;
            try gone.put(a, try std.fs.path.join(a, &.{ std.fs.path.dirnamePosix(entry.path) orelse "", name[whiteout.len..] }), {});
        }
        for (entries) |entry| {
            const name = std.fs.path.basenamePosix(entry.path);
            const removes = entry.kind == .file and name.len > whiteout.len and std.mem.startsWith(u8, name, whiteout);
            const path = if (removes) try std.fs.path.join(a, &.{ std.fs.path.dirnamePosix(entry.path) orelse "", name[whiteout.len..] }) else entry.path;
            const joins = entry.kind == .directory;
            inline for (.{ "proc", "dev", "tmp" }) |taken| {
                if (std.mem.eql(u8, path, taken) or nested(taken, path)) return null;
            }
            for (inputs) |other| {
                if (other.overlay) continue;
                if (std.mem.eql(u8, other.path, path) or nested(other.path, path)) return null;
                if (!joins and nested(path, other.path)) return null;
            }
            if (removes) {
                if (kinds.get(path) == .directory) {
                    var below: std.ArrayList([]const u8) = .empty;
                    var it = kinds.keyIterator();
                    while (it.next()) |key| if (nested(path, key.*)) try below.append(a, key.*);
                    for (below.items) |key| _ = kinds.remove(key);
                }
                _ = kinds.remove(path);
                continue;
            }
            // What the layer has stays, and `layTree` says in which order.
            if (gone.contains(path)) return null;
            if (kinds.get(path)) |present| if ((present == .directory) != joins) return null;
            try kinds.put(a, path, entry.kind);
        }
        try lowers.append(a, .{ .path = host, .input = i });
        if (gone.count() == 0) continue;
        // Above the layer, so that its `.wh.NAME` is gone as well as `NAME`.
        const removal = try std.fmt.allocPrint(a, "{s}/gone-{d}", .{ scratch, i });
        const epoch: std.Io.Dir.SetTimestampsOptions = .{ .modify_timestamp = .{ .new = .zero } };
        var it = gone.keyIterator();
        while (it.next()) |key| {
            const parent = std.fs.path.dirnamePosix(key.*) orelse "";
            try cwd.createDirPath(io, try std.fs.path.join(a, &.{ removal, parent }));
            whiteOut(a, try std.fs.path.join(a, &.{ removal, key.* })) catch return null;
            whiteOut(a, try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ try std.fs.path.join(a, &.{ removal, parent }), whiteout, std.fs.path.basenamePosix(key.*) })) catch return null;
        }
        it = gone.keyIterator();
        while (it.next()) |key| {
            var parent = std.fs.path.dirnamePosix(key.*);
            while (parent) |dir| : (parent = std.fs.path.dirnamePosix(dir)) try cwd.setTimestamps(io, try std.fs.path.join(a, &.{ removal, dir }), epoch);
        }
        try cwd.setTimestamps(io, removal, epoch);
        try lowers.append(a, .{ .path = removal, .input = null });
    }
    // A file of the workspace takes the place of a layer's file or link. It
    // cannot be where a layer has a directory, or go through a layer's link.
    for (inputs, trees) |input, found| {
        const tree = found orelse continue;
        if (!input.overlay) continue;
        for (tree.files) |file| {
            const path = if (!tree.directory) input.path else if (input.path.len == 0) file.path else try std.fmt.allocPrint(a, "{s}/{s}", .{ input.path, file.path });
            if (kinds.get(path) == .directory) return null;
            var parent = std.fs.path.dirnamePosix(path);
            while (parent) |dir| : (parent = std.fs.path.dirnamePosix(dir)) {
                if (kinds.get(dir)) |present| if (present != .directory) return null;
            }
        }
    }
    var first: usize = 0;
    if (lowers.items.len > max_layers) {
        first = lowers.items.len - max_layers + 1;
        while (first < lowers.items.len and lowers.items[first].input == null) first += 1;
        const base = try std.fmt.allocPrint(a, "{s}/base", .{scratch});
        for (lowers.items[0..first]) |lower| if (lower.input) |i| try layTree(io, a, lower.path, base, inputs, i, true);
        try settleTree(io, a, base);
        first -= 1;
        lowers.items[first] = .{ .path = base, .input = null };
    }
    const paths = try a.alloc([]const u8, lowers.items.len - first);
    for (paths, lowers.items[first..]) |*path, lower| path.* = lower.path;
    return paths;
}

/// `placeTree` for a tree that WSL keeps unpacked at `from`: adds what the
/// sandbox needs at `place` to the skeleton archive.
fn placeArchived(a: std.mem.Allocator, command: *std.ArrayList([]const u8), skeleton: *std.Io.Writer, entries: []const TreeEntry, from: []const u8, place: []const u8, dest: []const u8, inner: []const []const u8, mounted: *std.ArrayList([]const u8)) !void {
    var solid: std.StringHashMapUnmanaged(void) = .empty; // directories with more than links
    for (entries) |entry| if (entry.kind != .sym_link) try solid.put(a, std.fs.path.dirnamePosix(entry.path) orelse "", {});
    var split: std.StringHashMapUnmanaged(void) = .empty;
    try split.put(a, "", {});
    try tarEntry(skeleton, '5', place, "", 0o755, "");
    // A directory comes before what is in it.
    for (entries) |entry| {
        if (!split.contains(std.fs.path.dirnamePosix(entry.path) orelse "")) continue;
        const at = try std.fmt.allocPrint(a, "{s}/{s}", .{ place, entry.path });
        if (entry.kind == .sym_link) {
            try tarEntry(skeleton, '2', at, entry.link, 0o777, "");
            continue;
        }
        const leads = for (inner) |path| {
            if (nested(entry.path, path)) break true;
        } else false;
        if (entry.kind == .directory and (leads or !solid.contains(entry.path))) {
            try split.put(a, entry.path, {});
            try tarEntry(skeleton, '5', at, "", 0o755, "");
            continue;
        }
        const to = try std.fmt.allocPrint(a, "{s}/{s}", .{ dest, entry.path });
        try command.appendSlice(a, &.{ "--ro-bind", try std.fmt.allocPrint(a, "{s}/{s}", .{ from, entry.path }), to });
        try mounted.append(a, to);
    }
}

fn onlyLinks(io: std.Io, parent: std.Io.Dir, name: []const u8) !bool {
    var dir = try parent.openDir(io, name, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| if (entry.kind != .sym_link) return false;
    return true;
}

/// Where the host keeps sandbox path `path`, relative to /tmp/work: in the
/// innermost copied directory that holds it, or else in the skeleton.
fn hostPlace(a: std.mem.Allocator, inputs: []const Input, trees: []const ?Tree, snapshots: []const u8, path: []const u8) ![]const u8 {
    var found: ?usize = null;
    for (inputs, trees, 0..) |input, tree, i| {
        const copy = tree orelse continue;
        if (input.overlay or !copy.directory or !nested(input.path, path)) continue;
        if (found == null or inputs[found.?].path.len < input.path.len) found = i;
    }
    const i = found orelse return std.fmt.allocPrint(a, "{s}/skeleton/{s}", .{ snapshots, path });
    return std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ snapshots, i, path[inputs[i].path.len + 1 ..] });
}

pub fn statEntry(io: std.Io, path: []const u8) !std.Io.File.Stat {
    const cwd = std.Io.Dir.cwd();
    // The user may have put the cache itself behind a link.
    const start = if (isCached(path)) cache.len + 1 else 0;
    for (path[start..], start..) |byte, i| {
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
/// Whether git tracks anything in `.out`, so that a commit can change it.
var tracked_output = false;

/// Reads `.git/index` (versions 2 to 4) of the repository holding the
/// current directory. Without a repository or index, files fall back to
/// their `#!` line; an unreadable index is an error.
pub fn loadTracked(io: std.Io, a: std.mem.Allocator) !void {
    tracked = null;
    tracked_output = false;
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
        const path = if (prefix.len == 0) name else if (std.mem.startsWith(u8, name, prefix) and name.len > prefix.len and name[prefix.len] == '/') name[prefix.len + 1 ..] else continue;
        // Windows ignores case.
        if (std.ascii.startsWithIgnoreCase(path, ".out") and (path.len == 4 or path[4] == '/')) tracked_output = true;
        if (!windows or mode & 0o170000 != 0o100000) continue;
        try modes.put(a, path, mode & 0o111 != 0);
    }
    return modes;
}

/// Windows records no execute bit: a file git tracks takes git's mode, and
/// any other script that starts with `#!` or linked Linux program counts as
/// executable.
fn windowsExecutable(io: std.Io, dir: std.Io.Dir, basename: []const u8, path: []const u8) bool {
    if (tracked) |modes| {
        var key: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (path.len <= key.len) {
            @memcpy(key[0..path.len], path);
            std.mem.replaceScalar(u8, key[0..path.len], '\\', '/');
            if (modes.get(key[0..path.len])) |exec| return exec;
        }
    }
    return runnable(io, dir, basename);
}

fn runnable(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    if (!windows) return false;
    const file = dir.openFile(io, path, .{}) catch return false;
    defer file.close(io);
    var head: [18]u8 = undefined;
    const n = file.readPositionalAll(io, &head, 0) catch return false;
    if (std.mem.startsWith(u8, head[0..n], "#!")) return true;
    // ET_EXEC or ET_DYN: linkers mark both executable, but not object files.
    return n == head.len and std.mem.startsWith(u8, &head, "\x7fELF") and (head[16] == 2 or head[16] == 3) and head[17] == 0;
}

/// An artifact or source: one regular file, or a directory of them. Only the
/// owner's execute bit survives; empty directories do not.
pub const Tree = struct {
    directory: bool,
    /// In byte order, with `/` separators. A file root has one empty path.
    files: []const File,

    /// A symlink has its text in `link`, and nothing ever follows it.
    pub const File = struct { path: []const u8, executable: bool, link: ?[]const u8 = null };

    /// Special files fail, and so does a symlink as the root or on Windows.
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
                .sym_link => {
                    // Another project's `result` changes with each of its builds.
                    if (std.mem.eql(u8, entry.basename, result_link) and try isResultLink(io, allocator, entry.dir)) continue;
                    if (windows) return error.NonRegularFile;
                    var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
                    const length = try entry.dir.readLink(io, entry.basename, &target);
                    try files.append(allocator, .{ .path = name, .executable = false, .link = try allocator.dupe(u8, target[0..length]) });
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

    /// Whether `sub`, a path relative to the root, is a link or lies beneath one.
    fn linked(self: Tree, sub: []const u8) bool {
        for (self.files) |file| {
            if (file.link != null and (std.mem.eql(u8, file.path, sub) or nested(file.path, sub))) return true;
        }
        return false;
    }

    pub fn join(self: Tree, allocator: std.mem.Allocator, root: []const u8, file: File) ![]const u8 {
        return if (self.directory) std.fs.path.join(allocator, &.{ root, file.path }) else root;
    }
};

fn syncDir(io: std.Io, path: []const u8) !void {
    if (windows or !lasting) return;
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (std.os.linux.errno(std.os.linux.fsync(dir.handle)) != .SUCCESS) return error.DirectorySyncFailed;
}

/// Takes the user's lock `name`, waiting for any thread or process that holds
/// it. Closing the file releases it, and so does the end of the process. Lock
/// files stay, since deleting one could let two processes hold "the" lock.
pub fn lockCache(io: std.Io, a: std.mem.Allocator, name: []const u8) !std.Io.File {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try inCache(a, "locks", .{}));
    return cwd.createFile(io, try inCache(a, "locks/{s}", .{name}), .{ .truncate = false, .lock = .exclusive });
}

/// Takes the same lock, or returns null if another holds it.
fn tryLockCache(io: std.Io, a: std.mem.Allocator, name: []const u8) !?std.Io.File {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try inCache(a, "locks", .{}));
    return cwd.createFile(io, try inCache(a, "locks/{s}", .{name}), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => null,
        else => err,
    };
}

/// Something in a kept tree. A file's bytes are at `offset` in the archive
/// that holds the tree on Windows.
const TreeEntry = struct {
    path: []const u8,
    kind: std.Io.File.Kind,
    link: []const u8 = "",
    executable: bool = false,
    offset: u64 = 0,
    size: u64 = 0,

    fn lessThan(_: void, a: TreeEntry, b: TreeEntry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// What a kept tree holds, in byte order. Windows cannot hold its links and
/// execute bits, so there `path` is a tar archive that WSL wrote.
pub fn treeEntries(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]const TreeEntry {
    const cwd = std.Io.Dir.cwd();
    var entries: std.ArrayList(TreeEntry) = .empty;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (windows) {
        // Native actions leave a directory, whose links would be Windows' own.
        if ((try statEntry(io, path)).kind != .file) return error.TreeOutputUnsupported;
        const archive = try cwd.openFile(io, path, .{});
        defer archive.close(io);
        var read_buffer: [64 * 1024]u8 = undefined;
        var reader = archive.reader(io, &read_buffer);
        var links: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var it = std.tar.Iterator.init(&reader.interface, .{ .file_name_buffer = &buffer, .link_name_buffer = &links });
        while (try it.next()) |entry| {
            const name = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, entry.name, "./")) entry.name[2..] else entry.name, "/");
            if (name.len == 0 or std.mem.eql(u8, name, ".")) continue;
            try entries.append(allocator, .{
                .path = try allocator.dupe(u8, name),
                .kind = switch (entry.kind) {
                    .directory => .directory,
                    .file => .file,
                    .sym_link => .sym_link,
                },
                .link = try allocator.dupe(u8, entry.link_name),
                .executable = entry.mode & 0o100 != 0,
                .offset = reader.logicalPos(),
                .size = entry.size,
            });
        }
    } else {
        if ((try statEntry(io, path)).kind != .directory) return error.TreeIsNotDirectory;
        var dir = try cwd.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            var found: TreeEntry = .{ .path = try allocator.dupe(u8, entry.path), .kind = entry.kind };
            switch (entry.kind) {
                .directory => {},
                .sym_link => found.link = try allocator.dupe(u8, buffer[0..try entry.dir.readLink(io, entry.basename, &buffer)]),
                .file => {
                    const stat = try entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false });
                    found.executable = executable(stat);
                    found.size = stat.size;
                },
                else => return error.NonRegularFile,
            }
            try entries.append(allocator, found);
        }
    }
    std.mem.sort(TreeEntry, entries.items, {}, TreeEntry.lessThan);
    return entries.items;
}

/// Hashes everything in a kept tree: directories, files with their execute
/// bit, and links, whose targets are recorded but never followed. The digest
/// is the same on every host.
fn hashTree(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![64]u8 {
    const entries = try treeEntries(io, allocator, path);
    const cwd = std.Io.Dir.cwd();
    const archive: ?std.Io.File = if (windows) try cwd.openFile(io, path, .{}) else null;
    defer if (archive) |file| file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    for (entries) |entry| {
        hashBytes(&hash, entry.path);
        switch (entry.kind) {
            .directory => hashBytes(&hash, "directory"),
            .sym_link => {
                if (entry.link.len == 0) return error.InvalidLink;
                hashBytes(&hash, "link");
                hashBytes(&hash, entry.link);
            },
            .file => {
                const file = archive orelse try cwd.openFile(io, try std.fs.path.join(allocator, &.{ path, entry.path }), .{});
                defer if (archive == null) file.close(io);
                hashBytes(&hash, if (entry.executable) "executable" else "file");
                try hashContents(io, &hash, file, entry.offset, entry.size, &buffer);
            },
            else => unreachable,
        }
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// Moves a kept tree to `root` and returns its digest. One sync of the file
/// system is far cheaper than one for each of its files.
fn stageTree(io: std.Io, allocator: std.mem.Allocator, built: []const u8, root: []const u8) ![64]u8 {
    const cwd = std.Io.Dir.cwd();
    const digest = try hashTree(io, allocator, built);
    if (!windows) try settleTree(io, allocator, built);
    try cwd.createDirPath(io, std.fs.path.dirname(root).?);
    try cwd.rename(built, cwd, root, io);
    if (windows) {
        const archive = try cwd.openFile(io, root, .{ .mode = .read_write });
        defer archive.close(io);
        if (lasting) try archive.sync(io);
        return digest;
    }
    if (!lasting) return digest;
    const dir = try cwd.openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    if (std.os.linux.errno(std.os.linux.syncfs(dir.handle)) != .SUCCESS) return error.DirectorySyncFailed;
    return digest;
}

/// Copies an output that is not a kept tree to `root`, beneath `stage`, and
/// hashes the bytes that the store will hold.
fn stageCopy(io: std.Io, allocator: std.mem.Allocator, built: []const u8, stage: []const u8, root: []const u8, hash: *std.crypto.hash.sha2.Sha256) !void {
    const cwd = std.Io.Dir.cwd();
    const tree = try Tree.list(io, allocator, built, &.{});
    hashBytes(hash, if (tree.directory) "directory" else "file");
    if (tree.directory) try cwd.createDirPath(io, root);
    var synced: std.StringHashMapUnmanaged(void) = .empty;
    var buffer: [64 * 1024]u8 = undefined;
    for (tree.files) |entry| {
        if (entry.link != null) return error.NonRegularFile;
        const staged = try tree.join(allocator, root, entry);
        // Every workspace shares it, and a change through `result` would not show.
        const mode: ?std.Io.File.Permissions = if (windows) null else .fromMode(if (entry.executable) 0o555 else 0o444);
        try copyFile(io, try tree.join(allocator, built, entry), staged, .{ .make_path = true, .permissions = mode });
        const file = try cwd.openFile(io, staged, .{ .mode = if (windows) .read_write else .read_only });
        defer file.close(io);
        hashBytes(hash, entry.path);
        hashBytes(hash, if (entry.executable) "x" else "-");
        try hashContents(io, hash, file, 0, (try file.stat(io)).size, &buffer);
        if (!lasting) continue;
        try file.sync(io);
        var parent = std.fs.path.dirname(staged).?;
        while (parent.len >= stage.len) : (parent = std.fs.path.dirname(parent).?) {
            if ((try synced.getOrPut(allocator, parent)).found_existing) break;
            try syncDir(io, parent);
        }
    }
}

/// Stores outputs from `work`, each under a digest of what it holds. `work` is
/// the caller's alone, so what is staged beside it is too.
pub fn keep(io: std.Io, allocator: std.mem.Allocator, work: []const u8, outputs: []const Output) ![]const Stored {
    const cwd = std.Io.Dir.cwd();
    const pending = try std.fmt.allocPrint(allocator, "{s}.stage", .{work});
    try cwd.deleteTree(io, pending);
    defer cwd.deleteTree(io, pending) catch {};
    const stored = try allocator.alloc(Stored, outputs.len);
    const stages = try allocator.alloc([]const u8, outputs.len);
    // Stage every output first, so a missing one leaves nothing in the store.
    for (outputs, stored, stages, 0..) |output, *result, *stage, i| {
        const built = try std.fs.path.join(allocator, &.{ work, output.path });
        stage.* = try std.fmt.allocPrint(allocator, "{s}/{d}", .{ pending, i });
        try cwd.createDirPath(io, stage.*);
        const root = try std.fs.path.join(allocator, &.{ stage.*, output.name });
        var hash = entryHash(output.name);
        var tree: ?[]const u8 = null;
        if (output.tree) {
            tree = try allocator.dupe(u8, &try stageTree(io, allocator, built, root));
            hashBytes(&hash, "tree");
            hashBytes(&hash, tree.?);
        } else try stageCopy(io, allocator, built, stage.*, root, &hash);
        result.* = .{ .name = output.name, .entry = try allocator.dupe(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower)), .tree = tree };
    }
    const store = try inCache(allocator, "store", .{});
    try cwd.createDirPath(io, store);
    // Other actions can make the same output at the same time.
    const lock = try lockCache(io, allocator, "store");
    defer lock.close(io);
    for (stored, stages) |output, stage| {
        const entry = try inCache(allocator, "store/{s}", .{output.entry});
        if (cwd.access(io, try output.path(allocator), .{})) |_| {
            try cleanup.use(io, allocator, entry);
            continue;
        } else |err| if (err != error.FileNotFound) return err;
        try cwd.deleteTree(io, entry);
        try cwd.rename(stage, cwd, entry, io);
    }
    try syncDir(io, store);
    return stored;
}

/// Records at `receipt` which outputs an action made.
fn writeReceipt(io: std.Io, allocator: std.mem.Allocator, receipt: []const u8, stored: []const Stored) !void {
    const cwd = std.Io.Dir.cwd();
    const receipts = std.fs.path.dirname(receipt).?;
    try cwd.createDirPath(io, receipts);
    var staged = try cwd.createFileAtomic(io, receipt, .{ .replace = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(allocator, stored, .{}));
    if (lasting) try staged.file.sync(io);
    try staged.replace(io);
    try syncDir(io, receipts);
}

/// What an action made, for another machine to record too.
pub const Recorded = struct { key: []const u8, outputs: []const Stored };

/// Records what an action made on another machine, unless this one already has a
/// result for it. The outputs must be in the store.
pub fn adopt(io: std.Io, allocator: std.mem.Allocator, action: Recorded) !void {
    const lock = try lockCache(io, allocator, action.key);
    defer lock.close(io);
    const receipt = try inCache(allocator, "actions/{s}", .{action.key});
    if (try recall(io, allocator, receipt) == null) try writeReceipt(io, allocator, receipt, action.outputs);
}

/// The outputs that an earlier run of an action stored, or null if it has not
/// run or the store no longer has them all.
fn recall(io: std.Io, allocator: std.mem.Allocator, receipt: []const u8) !?[]const Stored {
    const stored = try readReceipt(io, allocator, receipt) orelse return null;
    for (stored) |output| {
        const kind = (statEntry(io, try output.path(allocator)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        }).kind;
        if (kind != .file and kind != .directory) return error.NonRegularFile;
        try cleanup.use(io, allocator, try inCache(allocator, "store/{s}", .{output.entry}));
    }
    try cleanup.use(io, allocator, receipt);
    return stored;
}

/// What a receipt lists, or null if there is none.
pub fn readReceipt(io: std.Io, allocator: std.mem.Allocator, receipt: []const u8) !?[]const Stored {
    const text = std.Io.Dir.cwd().readFileAlloc(io, receipt, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return try std.json.parseFromSliceLeaky([]const Stored, allocator, text, .{});
}

fn hashBytes(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, @intCast(bytes.len), .little);
    hash.update(&length);
    hash.update(bytes);
}

/// Like `hashBytes` with the contents of a file, without holding them all.
fn hashContents(io: std.Io, hash: *std.crypto.hash.sha2.Sha256, file: std.Io.File, start: u64, size: u64, buffer: []u8) !void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, size, .little);
    hash.update(&length);
    var offset: u64 = 0;
    while (offset < size) {
        const n = try file.readPositionalAll(io, buffer[0..@min(buffer.len, size - offset)], start + offset);
        if (n == 0) return error.EndOfStream;
        hash.update(buffer[0..n]);
        offset += n;
    }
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

/// The host a toolchain lock names on its first line, as in
/// `# host windows-x86_64`. Such a lock pins one zip archive of Windows
/// tools, and its actions run natively on that host instead of in a Linux
/// sandbox. Other locks have no host line and run in bubblewrap.
pub fn lockHost(text: []const u8) !?Platform {
    const prefix = "# host ";
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    const line = std.mem.trimEnd(u8, text[prefix.len .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], "\r");
    const platform = std.meta.stringToEnum(Platform, line) orelse return error.UnknownLockHost;
    return switch (platform) {
        .@"windows-x86_64", .@"windows-aarch64" => platform,
        else => error.UnknownLockHost,
    };
}

/// A lock that pins nothing, and whose actions see their inputs as the root of
/// the sandbox in place of `/tmp/work`. A tool that an earlier action built
/// then finds its files at the paths that it was built for, such as `/usr/lib`.
pub const inputs_root = "# root inputs\n";

pub fn lockHostFile(io: std.Io, allocator: std.mem.Allocator, lock: []const u8) !?Platform {
    try checkPath(lock);
    return lockHost(try std.Io.Dir.cwd().readFileAlloc(io, lock, allocator, .limited(2048)));
}

/// Six's directory in the user cache, which `openCache` sets. A repository can
/// commit an `.out`, so Six runs only toolchains that it unpacked here itself.
///
/// All of the user's workspaces share what is here:
/// - `store/DIGEST/NAME` holds outputs, and `actions/KEY` lists those of an action.
/// - `sources` holds verified downloads.
/// - `incremental` holds what tools reuse from their last runs.
/// - `work` holds scratch space, so that a rename can move it to the store.
/// - `locks` has a file for each lock, and `roots` one for each `result` link.
/// - `lock` is for cleanups, which cleanup.zig explains with `cleaned` and `trash`.
var cache: []const u8 = "";

/// Whether what Six keeps must survive a loss of power, which means waiting for
/// the disk after each file. A machine in CI is thrown away instead.
var lasting = true;

/// Whether this is a CI server's machine, which sets `CI` to anything but `false`.
pub fn inCi(env: std.process.Environ) bool {
    const ci = env.getPosix("CI") orelse "";
    return ci.len > 0 and !std.mem.eql(u8, ci, "false");
}

/// A path in Six's user cache.
pub fn inCache(a: std.mem.Allocator, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/" ++ format, .{cache} ++ args);
}

fn isCached(path: []const u8) bool {
    return cache.len > 0 and path.len > cache.len and std.mem.startsWith(u8, path, cache) and std.fs.path.isSep(path[cache.len]);
}

/// How bwrap names a path in the cache. WSL starts it there, and may mount
/// Windows drives anywhere.
fn bindPath(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (!windows) return path;
    const relative = try a.dupe(u8, path[cache.len + 1 ..]);
    std.mem.replaceScalar(u8, relative, '\\', '/');
    return relative;
}

/// Finds the user cache, then gives every file made after it the same mode on
/// every machine, since actions inherit the umask and see their inputs' modes.
/// Call it after making `.out`: the caller's umask still decides who can enter
/// that and the cache.
pub fn openCache(io: std.Io, a: std.mem.Allocator, env: std.process.Environ) !void {
    const names = if (windows) .{.{ "LOCALAPPDATA", "" }} else .{ .{ "XDG_CACHE_HOME", "" }, .{ "HOME", ".cache" } };
    inline for (names) |name| {
        const base = env.getAlloc(a, name[0]) catch |err| switch (err) {
            error.EnvironmentVariableMissing => "",
            else => return err,
        };
        if (base.len > 0) {
            // A relative one would lie in the workspace.
            if (!std.fs.path.isAbsolute(base)) return error.RelativeCacheDirectory;
            cache = try std.fs.path.join(a, &.{ base, name[1], "six" });
            lasting = !inCi(env);
            try std.Io.Dir.cwd().createDirPath(io, cache);
            if (!windows) _ = std.os.linux.syscall1(.umask, 0o022);
            return;
        }
    }
    return error.CacheDirectoryUnknown;
}

/// Where the toolchain of a lock with this text belongs. A Linux toolchain on
/// Windows is relative to the WSL user's cache.
pub fn toolchainPath(a: std.mem.Allocator, lock: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(lock, &digest, .{});
    const place = try std.fmt.allocPrint(a, ".out/toolchains/{s}", .{std.fmt.bytesToHex(digest, .lower)});
    if (windows and try lockHost(lock) == null) return place;
    return std.fs.path.join(a, &.{ cache, place });
}

/// The links that a repository could commit in `.out` to make Six write
/// elsewhere, such as in `.git`.
pub fn refuseLinks(io: std.Io, log: *std.Io.Writer) !void {
    for ([_][]const u8{
        ".out",           ".out/actions",       ".out/locks",         ".out/platform",
        ".out/work",      ".out/configure.log", ".out/executor.lock", ".out/graph.bin",
        ".out/plan.json", ".out/provision.log", ".out/six-configure", ".out/roc-cache",
        ".out/published", ".out/offers",        times.path,
    }) |path| {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (stat.kind != .sym_link) continue;
        try log.print("{s} is a link, which Six did not make. Delete .out if it came with the repository.\n", .{path});
        return error.LinkedOutputDirectory;
    }
}

/// Drops the results in an `.out` that Six did not make here, since a repository
/// can forge them. Six's own holds a mark, `.out/owner`, and the user cache
/// records which file that is. A copy, such as a commit's, is another file. A
/// later commit could still add results beside the mark, so none count if git
/// tracks any part of `.out`.
pub fn claimOutput(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer) !void {
    try refuseLinks(io, log);
    const cwd = std.Io.Dir.cwd();
    const mark = ".out/owner";
    if (!tracked_output) if (cwd.readFileAlloc(io, mark, a, .limited(64))) |name| {
        const known = name.len == 32 and for (name) |c| {
            if (!std.ascii.isHex(c)) break false;
        } else true;
        if (known) if (cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ cache, "workspaces", name }), a, .limited(256))) |record| {
            if (std.mem.eql(u8, record, try fileIdentity(io, a, mark))) return;
        } else |_| {};
    } else |_| {};
    var dropped = false;
    for ([_][]const u8{ ".out/actions", ".out/published", ".out/roc-cache", ".out/graph.bin", mark }) |path| {
        if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |_| dropped = true else |err| if (err != error.FileNotFound) return err;
        try cwd.deleteTree(io, path);
    }
    if (tracked_output)
        try log.writeAll("Git tracks files in .out, so Six dropped the results there and will in each build. To keep them, run git rm -r --cached .out and add .out/ to .gitignore.\n")
    else if (dropped)
        try log.writeAll("Six did not make this .out, so it dropped the results there.\n");
    var random: [16]u8 = undefined;
    try io.randomSecure(&random);
    const name = std.fmt.bytesToHex(random, .lower);
    try cwd.writeFile(io, .{ .sub_path = mark, .data = &name });
    const records = try std.fs.path.join(a, &.{ cache, "workspaces" });
    try cwd.createDirPath(io, records);
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ records, &name }), .data = try fileIdentity(io, a, mark) });
}

/// Tells a file from any copy of it. No program can choose a file's change time.
fn fileIdentity(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    return std.fmt.allocPrint(a, "{d} {d}\n", .{ stat.inode, stat.ctime.nanoseconds });
}

/// What a build leaves beside the plan: a link to a directory in the store that
/// holds the group's outputs by name, as Nix does.
pub const result_link = "result";

/// An output of the group, and the task that made it.
pub const Named = struct { task: []const u8, output: Stored };

/// Whether `dir` has a `result` that leads into the store, so that Six made it.
pub fn isResultLink(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir) !bool {
    var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = dir.readLink(io, result_link, &target) catch |err| switch (err) {
        error.FileNotFound, error.NotLink => return false,
        else => return err,
    };
    const path = target[0..length];
    const store = try inCache(a, "store", .{});
    if (windows) for ([_][]u8{ path, @constCast(store) }) |text| std.mem.replaceScalar(u8, text, '\\', '/');
    return nested(store, path);
}

/// Points `result` to `outputs`. Returns each output's name and its path there.
/// What cannot be there is not an error: `log` then says where it is.
pub fn linkResult(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, outputs: []const Named) ![]const events.Output {
    var linked: std.ArrayList(Named) = .empty;
    var clashing: std.ArrayList(Named) = .empty;
    for (outputs, 0..) |one, i| {
        const again = for (outputs[0..i]) |other| {
            if (std.mem.eql(u8, one.output.name, other.output.name) and std.mem.eql(u8, one.output.entry, other.output.entry)) break true;
        } else false;
        if (again) continue;
        const clashes = for (outputs) |other| {
            const same = std.mem.eql(u8, one.output.name, other.output.name);
            if (same and !std.mem.eql(u8, one.output.entry, other.output.entry)) break true;
            if (nested(one.output.name, other.output.name) or nested(other.output.name, one.output.name)) break true;
        } else false;
        try (if (clashes) &clashing else &linked).append(a, one);
    }
    if (clashing.items.len > 0) try explainUnlinked(a, log, "Some outputs have the same name, so they are not in result:\n", clashing.items);
    if (linked.items.len == 0) return &.{};
    std.mem.sort(Named, linked.items, {}, struct {
        fn lessThan(_: void, l: Named, r: Named) bool {
            return std.mem.lessThan(u8, l.output.name, r.output.name);
        }
    }.lessThan);

    const cwd = std.Io.Dir.cwd();
    const present = if (cwd.statFile(io, result_link, .{ .follow_symlinks = false })) |_| true else |err| if (err == error.FileNotFound) false else return err;
    if (present and !try isResultLink(io, a, cwd)) {
        try explainUnlinked(a, log, "Six did not make the file result, so it left that alone. The outputs are at:\n", linked.items);
        return &.{};
    }
    pointResult(io, a, linked.items, present) catch |err| {
        try log.print("cannot make result: {s}\n", .{@errorName(err)});
        try explainUnlinked(a, log, "The outputs are at:\n", linked.items);
        return &.{};
    };
    const links = try a.alloc(events.Output, linked.items.len);
    for (linked.items, links) |one, *link| link.* = .{ .name = one.output.name, .path = try std.fmt.allocPrint(a, result_link ++ "/{s}", .{one.output.name}) };
    return links;
}

fn explainUnlinked(a: std.mem.Allocator, log: *std.Io.Writer, reason: []const u8, outputs: []const Named) !void {
    try log.writeAll(reason);
    for (outputs) |one| try log.print("  {s}  {s}\n", .{ std.mem.trimStart(u8, one.task, "/"), try one.output.path(a) });
}

fn pointResult(io: std.Io, a: std.mem.Allocator, outputs: []const Named, present: bool) !void {
    const cwd = std.Io.Dir.cwd();
    const target = try inCache(a, "store/{s}", .{if (outputs.len == 1) outputs[0].output.entry else try storeLinks(io, a, outputs)});
    // Record it first, so that no cleanup of the store can miss it.
    const place = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), result_link });
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(place, &digest, .{});
    try cwd.createDirPath(io, try inCache(a, "roots", .{}));
    try cwd.writeFile(io, .{ .sub_path = try inCache(a, "roots/{s}", .{std.fmt.bytesToHex(digest, .lower)}), .data = place });
    if (windows) {
        if (present) try cwd.deleteDir(io, result_link);
        return junction(io, a, target);
    }
    if (present) try cwd.deleteFile(io, result_link);
    try cwd.symLink(io, target, result_link, .{ .is_directory = true });
}

/// Stores a directory with a link to each output, and returns its entry.
fn storeLinks(io: std.Io, a: std.mem.Allocator, outputs: []const Named) ![]const u8 {
    // Windows allows few users to make links to files.
    if (windows) return error.LinksUnsupported;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, "six-links-v1");
    for (outputs) |one| {
        hashBytes(&hash, one.output.name);
        hashBytes(&hash, one.output.entry);
    }
    const entry = try a.dupe(u8, &std.fmt.bytesToHex(hash.finalResult(), .lower));
    const cwd = std.Io.Dir.cwd();
    const lock = try lockCache(io, a, "store");
    defer lock.close(io);
    const dest = try inCache(a, "store/{s}", .{entry});
    if (cwd.access(io, dest, .{})) |_| {
        try cleanup.use(io, a, dest);
        return entry;
    } else |err| if (err != error.FileNotFound) return err;
    const stage = try inCache(a, "work/{s}.links", .{entry});
    try cwd.deleteTree(io, stage);
    for (outputs) |one| {
        const link = try std.fs.path.join(a, &.{ stage, one.output.name });
        try cwd.createDirPath(io, std.fs.path.dirname(link).?);
        // Relative, so that a restored cache may have another place.
        var target: std.ArrayList(u8) = .empty;
        for (0..std.mem.countScalar(u8, one.output.name, '/') + 1) |_| try target.appendSlice(a, "../");
        try target.print(a, "{s}/{s}", .{ one.output.entry, one.output.name });
        try cwd.symLink(io, target.items, link, .{});
    }
    try cwd.rename(stage, cwd, dest, io);
    return entry;
}

extern "kernel32" fn CreateFileW(path: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, creation: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
extern "kernel32" fn DeviceIoControl(file: std.os.windows.HANDLE, code: u32, in: *const anyopaque, in_size: u32, out: ?*anyopaque, out_size: u32, returned: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;

/// Makes `result` a directory junction to `target`. Unlike a symlink, that needs
/// no special rights.
fn junction(io: std.Io, a: std.mem.Allocator, target: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const path = try a.dupe(u8, target);
    std.mem.replaceScalar(u8, path, '/', '\\');
    const real = try std.unicode.wtf8ToWtf16LeAllocZ(a, try std.fmt.allocPrint(a, "\\??\\{s}", .{path}));
    const shown = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    // REPARSE_DATA_BUFFER for a mount point: both names, each with a final zero.
    const real_size: u16 = @intCast(real.len * 2);
    const shown_size: u16 = @intCast(shown.len * 2);
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(a, std.mem.asBytes(&@as(u32, 0xA0000003)));
    for ([_]u16{ 8 + real_size + 2 + shown_size + 2, 0, 0, real_size, real_size + 2, shown_size }) |field| try data.appendSlice(a, std.mem.asBytes(&field));
    for ([_][:0]const u16{ real, shown }) |name| try data.appendSlice(a, std.mem.sliceAsBytes(name[0 .. name.len + 1]));

    try cwd.createDir(io, result_link, .default_dir);
    errdefer cwd.deleteDir(io, result_link) catch {};
    // GENERIC_WRITE, OPEN_EXISTING, BACKUP_SEMANTICS | OPEN_REPARSE_POINT
    const handle = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral(result_link), 0x40000000, 0, null, 3, 0x02200000, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.JunctionFailed;
    defer std.os.windows.CloseHandle(handle);
    var returned: u32 = 0;
    // FSCTL_SET_REPARSE_POINT
    if (DeviceIoControl(handle, 0x900A4, data.items.ptr, @intCast(data.items.len), null, 0, &returned, null) == 0) return error.JunctionFailed;
}

/// Downloads a Windows toolchain's archive, from the same places and with the
/// same limits as `fetch` in provision.sh.
fn fetchNative(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, archive: []const u8, sha256: []const u8, url: []const u8) !void {
    const curl = &[_][]const u8{ try systemTool(a, "curl"), "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https" };
    const official = "https://ziglang.org/download/";
    if (std.mem.startsWith(u8, url, official)) mirrors: {
        const answer = try download.output(io, a, curl ++ .{ "--max-time", "10", "--", official ++ "community-mirrors.txt" }, "") orelse break :mirrors;
        var mirrors: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeAny(u8, if (answer.ok) answer.text else provisioner, "\r\n");
        while (lines.next()) |mirror| if (std.mem.startsWith(u8, mirror, "https://")) try mirrors.append(a, mirror);
        var seed: [8]u8 = undefined;
        try io.randomSecure(&seed);
        var random: std.Random.DefaultPrng = .init(@bitCast(seed));
        random.random().shuffle([]const u8, mirrors.items);
        const tries = if (answer.ok) @min(4, mirrors.items.len) else mirrors.items.len;
        for (mirrors.items[0..tries]) |mirror| {
            const copy = try std.fmt.allocPrint(a, "{s}/{s}?source=six", .{ mirror, std.fs.path.basenamePosix(url) });
            if (try run(io, curl ++ .{ "--connect-timeout", "5", "--speed-limit", "500000", "--speed-time", "10", "--max-time", "180", "-o", archive, "--", copy }) and
                try hasDigest(io, archive, sha256)) return;
            try log.print("Zig mirror {s} failed\n", .{mirror});
            try log.flush();
        }
    }
    if (!try run(io, curl ++ .{ "--retry", "3", "--connect-timeout", "20", "--speed-limit", "1000", "--speed-time", "30", "--max-time", "900", "-o", archive, "--", url })) return error.ToolchainUnavailable;
    if (!try hasDigest(io, archive, sha256)) return error.SourceChecksumMismatch;
}

fn run(io: std.Io, argv: []const []const u8) !bool {
    var child = try spawn(io, .{ .argv = argv, .stdin = .ignore });
    const term = try child.wait(io);
    return term == .exited and term.exited == 0;
}

fn hasDigest(io: std.Io, path: []const u8, sha256: []const u8) !bool {
    return std.mem.eql(u8, &std.fmt.bytesToHex(try download.hashFile(std.crypto.hash.sha2.Sha256, io, path), .lower), sha256);
}

/// Downloads and unpacks a Windows host lock's archive into `base/root`, without
/// its top-level directory. Nothing in the archive runs here.
fn provisionNative(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, lock: []const u8, text: []const u8, base: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const complete = try std.fmt.allocPrint(allocator, "{s}/.complete", .{base});
    if (cwd.access(io, complete, .{})) |_| return cleanup.use(io, allocator, complete) else |_| {}
    // Other workspaces share the cache.
    try cwd.createDirPath(io, std.fs.path.dirname(base).?);
    const lock_file = try cwd.createFile(io, try std.fs.path.join(allocator, &.{ cache, ".out/provision.lock" }), .{ .truncate = false, .lock = .exclusive });
    defer lock_file.close(io);
    if (cwd.access(io, complete, .{})) |_| return cleanup.use(io, allocator, complete) else |_| {}
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    _ = lines.next(); // the host line
    const pin = lines.next() orelse return error.InvalidToolchainLock;
    if (lines.next() != null) return error.InvalidToolchainLock;
    const space = std.mem.indexOfScalar(u8, pin, ' ') orelse return error.InvalidToolchainLock;
    const sha256 = pin[0..space];
    const url = pin[space + 1 ..];
    if (sha256.len != 64 or !std.mem.startsWith(u8, url, "https://") or !std.mem.endsWith(u8, url, ".zip")) return error.InvalidToolchainLock;
    for (sha256) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidToolchainLock;

    const staging = try std.fmt.allocPrint(allocator, "{s}.stage", .{base});
    try cwd.deleteTree(io, staging);
    try cwd.createDirPath(io, try std.fmt.allocPrint(allocator, "{s}/unpacked", .{staging}));
    defer cwd.deleteTree(io, staging) catch {};
    const archive = try std.fmt.allocPrint(allocator, "{s}/archive.zip", .{staging});
    try log.print("Provisioning {s} in {s}\n", .{ lock, base });
    try log.flush();
    try fetchNative(io, allocator, log, archive, sha256, url);

    const file = try cwd.openFile(io, archive, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var unpacked = try cwd.openDir(io, try std.fmt.allocPrint(allocator, "{s}/unpacked", .{staging}), .{});
    defer unpacked.close(io);
    // On Windows a name such as `C:/file` leads outside the directory, which
    // std.zip allows.
    var entries = try std.zip.Iterator.init(&reader);
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    while (try entries.next()) |entry| {
        const name = try entry.getFilename(&reader, &name_buffer, .{});
        try checkPath(std.mem.trimEnd(u8, name, "/"));
    }
    var diagnostics: std.zip.Diagnostics = .{ .allocator = allocator };
    try std.zip.extract(unpacked, &reader, .{ .diagnostics = &diagnostics });
    if (diagnostics.root_dir.len == 0) return error.InvalidToolchainArchive;
    try cwd.rename(try std.fmt.allocPrint(allocator, "{s}/unpacked/{s}", .{ staging, diagnostics.root_dir }), cwd, try std.fmt.allocPrint(allocator, "{s}/root", .{staging}), io);
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/.complete", .{staging}), .data = "" });
    try cwd.deleteTree(io, try std.fmt.allocPrint(allocator, "{s}/unpacked", .{staging}));
    try cwd.deleteFile(io, archive);
    try cwd.rename(staging, cwd, base, io);
}

/// Makes a toolchain lock usable, assembling its pinned tree in the user cache
/// on first use. The lock can be the repository's own, so its archives are
/// unpacked in a sandbox. On Windows the tree of a Linux lock lives in the WSL2
/// user's cache, where actions run.
pub fn provision(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, lock: []const u8) !void {
    try checkPath(lock);
    // Actions share the provisioner's log.
    provisioning.lockUncancelable(io);
    defer provisioning.unlock(io);
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, lock, allocator, .limited(2048));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const base = try toolchainPath(allocator, bytes);
    const complete = try std.fmt.allocPrint(allocator, "{s}/.complete", .{base});
    if (try lockHost(bytes)) |host| {
        if (host != default_target) return error.ToolchainNeedsWindowsHost;
        return provisionNative(io, allocator, log, lock, bytes, base);
    }
    if (windows) {
        for (provisioned.items) |done| if (std.mem.eql(u8, &done, &digest)) return;
    } else if (cwd.access(io, complete, .{})) |_| return cleanup.use(io, allocator, complete) else |_| {}
    var argv: std.ArrayList([]const u8) = .empty;
    if (windows) try argv.appendSlice(allocator, &.{
        try systemTool(allocator, "wsl"), "--cd", try std.process.currentPathAlloc(io, allocator), "--exec",
    });
    try argv.appendSlice(allocator, &.{ "bash", "-c", provisioner, "six-provision", lock });
    try cwd.createDirPath(io, ".out");
    const log_path = ".out/provision.log";
    const term = blk: {
        const log_file = try cwd.createFile(io, log_path, .{});
        defer log_file.close(io);
        var child = spawn(io, .{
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
    if (windows) try provisioned.append(std.heap.page_allocator, digest) else try cwd.access(io, complete, .{});
}

/// Locks whose toolchains this process already found in WSL.
var provisioned: std.ArrayList([32]u8) = .empty;

var provisioning: std.Io.Mutex = .init;

var keeping: std.Io.Mutex = .init;

/// Writes a lock that no workspace file holds where provisioning can read it.
/// Every action does, to look up its result, so this must not wait for a
/// toolchain that another action is installing, nor for the disk that the
/// installation keeps busy: a name's text is the same for as long as Six runs,
/// so only the first action writes it.
pub fn keepLock(io: std.Io, a: std.mem.Allocator, name: []const u8, text: []const u8) ![]const u8 {
    keeping.lockUncancelable(io);
    defer keeping.unlock(io);
    const cwd = std.Io.Dir.cwd();
    const copy = try std.fmt.allocPrint(a, ".out/locks/{s}.lock", .{name});
    if (kept_locks.contains(name)) if (cwd.access(io, copy, .{})) |_| return copy else |_| {};
    try cwd.createDirPath(io, ".out/locks");
    var staged = try cwd.createFileAtomic(io, copy, .{ .replace = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, text);
    try staged.replace(io);
    try kept_locks.put(std.heap.page_allocator, try std.heap.page_allocator.dupe(u8, name), {});
    return copy;
}

/// The locks that `keepLock` has written.
var kept_locks: std.StringHashMapUnmanaged(void) = .empty;

/// Six's own lock of this name, for this host.
fn ownLock(name: []const u8) ?struct { name: []const u8, text: []const u8 } {
    const arm = builtin.cpu.arch == .aarch64;
    const own = if (arm)
        .{ "bootstrap-aarch64.lock", "node-aarch64.lock", "node-glibc-aarch64.lock" }
    else
        .{ "bootstrap.lock", "toolchain.lock", "node.lock", "node-glibc.lock", "windows-x86_64.lock" };
    inline for (own) |lock| {
        const plain = if (arm) lock[0 .. lock.len - "-aarch64.lock".len] ++ ".lock" else lock;
        if (std.mem.eql(u8, name, lock) or std.mem.eql(u8, name, plain)) return .{ .name = lock[0 .. lock.len - ".lock".len], .text = @embedFile(lock) };
    }
    return null;
}

/// The lock that a plan's toolchain `path` means on this host: on ARM64, its
/// `-aarch64` sibling, such as node-aarch64.lock. The workspace's own lock comes
/// first, then Six's lock of that name, so a plan can use Six's libraries
/// without copying their locks. A plan can also give the lock's text itself.
///
/// A plan's tasks on Windows itself use Six's Windows Zig for `bootstrap.lock`.
pub fn toolchainLock(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, named: []const u8, host: []const u8) ![]const u8 {
    const path = if (windows and std.mem.eql(u8, host, @tagName(default_target)) and std.mem.eql(u8, named, "bootstrap.lock")) @tagName(default_target) ++ ".lock" else named;
    if (std.mem.findScalar(u8, path, '\n') != null) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
        return keepLock(io, a, &std.fmt.bytesToHex(digest, .lower), path);
    }
    try checkPath(path);
    const cwd = std.Io.Dir.cwd();
    const arm = builtin.cpu.arch == .aarch64 and std.mem.endsWith(u8, path, ".lock") and !std.mem.endsWith(u8, path, "-aarch64.lock");
    const sibling = if (arm) try std.fmt.allocPrint(a, "{s}-aarch64.lock", .{path[0 .. path.len - ".lock".len]}) else path;
    for ([_][]const u8{ sibling, path }) |found| {
        cwd.access(io, found, .{}) catch |err| if (err == error.FileNotFound) continue else return err;
        const text = try cwd.readFileAlloc(io, found, a, .limited(2048));
        if (arm and (std.mem.find(u8, text, "x86_64") != null or std.mem.find(u8, text, "-x64") != null)) {
            try log.print("{s} pins x86-64 tools; add {s} for this ARM64 host\n", .{ found, sibling });
            return error.MissingAarch64Lock;
        }
        return found;
    }
    if (ownLock(sibling)) |own| return keepLock(io, a, own.name, own.text);
    try log.print("missing toolchain lock {s}\n", .{sibling});
    return error.FileNotFound;
}

const tree_pin = "tree:sha256:";

fn runAction(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, job: *Job, tasks: []const Task, deps: []const u32, results: []const ?Built, task: Task, declared: Action) !Built {
    // `results` are those of `deps`, in the same order.
    // A fetched source is pinned like a package's download: its digest stands
    // for its bytes, and the action mounts it in place.
    var action = declared;
    const inputs_built = try allocator.dupe(Input, declared.inputs);
    // Outputs that are copied to the action whole. Their digests stand for them,
    // so nothing reads them until it runs.
    const artifacts = try allocator.alloc(?Stored, declared.inputs.len);
    @memset(artifacts, null);
    // Entering a project reads its archive, even if the choice is cached.
    if (task.workspace) |workspace| for (task.deps, deps, results) |name, dep, built| {
        if (std.mem.eql(u8, name, workspace.files) and built.?.absent) try job.missing.append(allocator, dep);
    };
    for (inputs_built, artifacts) |*input, *artifact| {
        if (input.digest != null) return error.InvalidInput;
        if (input.producer == null) continue;
        const producer = try Plan.producerOf(tasks, deps, task, input.*);
        const built = results[std.mem.findScalar(u32, deps, @intCast(producer)).?] orelse return error.DependencyNotBuilt;
        for (built.outputs) |output| if (output.tree == null and input.exclude.len == 0 and std.mem.eql(u8, output.name, input.output.?)) {
            artifact.* = output;
        };
        for (built.outputs) |output| if (output.tree) |digest| if (std.mem.eql(u8, output.name, input.output.?)) {
            // WSL keeps a tree as it unpacked it, for mounts.
            if (input.overlay and windows) return error.UnsupportedPlatform;
            input.* = .{ .path = input.path, .source = try output.path(allocator), .digest = try std.fmt.allocPrint(allocator, "{s}{s}", .{ tree_pin, digest }), .overlay = input.overlay };
            break;
        };
        if (input.producer == null) continue;
        const digest = built.digest orelse continue;
        // A path inside an archive keys on its own bytes, not the archive's.
        if (!std.mem.eql(u8, input.output.?, "source")) continue;
        if (input.overlay) return error.InvalidInput;
        input.* = .{ .path = input.path, .source = built.path, .digest = digest, .executables = try download.Download.executables(io, allocator, built.path) };
    }
    action.inputs = inputs_built;

    if (action.argv.len == 0 or action.outputs.len == 0) return error.InvalidAction;
    // The user's locks are not for another project.
    const lock = if (task.package != null and !windows) blk: {
        const own = ownLock(action.toolchain) orelse return error.ForeignToolchain;
        break :blk try keepLock(io, allocator, own.name, own.text);
    } else try toolchainLock(io, allocator, log, action.toolchain, task.host);
    const toolchain = try std.Io.Dir.cwd().readFileAlloc(io, lock, allocator, .limited(2048));
    const rootfs = try std.fmt.allocPrint(allocator, "{s}/root", .{try toolchainPath(allocator, toolchain)});
    // A Windows host lock runs natively on that host; any other in bubblewrap.
    const lock_host = try lockHost(toolchain);
    if (windows and lock_host == null and !std.mem.eql(u8, task.host, native)) {
        try log.print("{s} pins Linux tools for {s}; set SIX_WINDOWS_ACTIONS=wsl to run this plan in WSL2\n", .{ lock, task.name });
        return error.ToolchainNeedsLinuxHost;
    }
    const expected = if (lock_host) |platform| @tagName(platform) else native;
    const rooted = std.mem.eql(u8, toolchain, inputs_root);
    // WSL's script binds the toolchain as the root.
    if (rooted and windows) return error.UnsupportedPlatform;
    // Where the sandbox has the inputs.
    const top: []const u8 = if (rooted) "" else "/tmp/work";
    // Six mounts these itself, over anything that an input put there.
    if (rooted) for (action.inputs) |input| inline for (.{ "proc", "dev", "tmp" }) |taken| {
        if (std.mem.eql(u8, input.path, taken) or nested(taken, input.path)) return error.InvalidPath;
    };
    if (lock_host != null and lock_host != default_target) return error.ToolchainNeedsWindowsHost;
    if (!std.mem.eql(u8, task.host, expected)) return error.UnsupportedPlatform;
    // A hit still counts as a use of the toolchain, which keeps it from cleanup.
    if (!job.lazy and (!windows or lock_host != null)) try provision(io, allocator, log, lock);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, "six-action-v8"); // writable private copies keeping the execute bit; the same user, host name and umask everywhere
    // The key covers what the tool can see. Names of tasks, locks and files
    // outside the sandbox only say where that came from, and exclusions only
    // shape the trees hashed below.
    var keyed = action;
    keyed.toolchain = "";
    keyed.state = null;
    const keyed_inputs = try allocator.dupe(Input, action.inputs);
    for (keyed_inputs) |*input| {
        input.exclude = &.{};
        input.executables = &.{};
        input.source = null;
        input.producer = null;
        input.output = null;
    }
    keyed.inputs = keyed_inputs;
    hashBytes(&hash, task.host);
    hashBytes(&hash, try std.json.Stringify.valueAlloc(allocator, keyed, .{}));
    hashBytes(&hash, toolchain);
    if (rooted) hashBytes(&hash, "user 0");
    if (lock_host != null) hashBytes(&hash, "native: input copies, private profile, job object");
    const cwd = std.Io.Dir.cwd();
    var inputs = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer inputs.deinit();
    const trees = try allocator.alloc(?Tree, action.inputs.len);
    const contents = try allocator.alloc([]const []const u8, action.inputs.len);
    // Workspace files can change at any time, so an action gets the very bytes
    // that were hashed. Artifacts in the store do not, and are copied from here.
    const stored = try allocator.alloc(?[]const u8, action.inputs.len);
    @memset(stored, null);
    var buffer: [64 * 1024]u8 = undefined;
    var remaining: usize = 64 * 1024 * 1024;
    for (action.inputs, 0..) |input, i| {
        const kept = input.digest != null and std.mem.startsWith(u8, input.digest.?, tree_pin);
        // A kept tree can be laid on the root itself.
        if (!(rooted and input.overlay and kept and input.path.len == 0)) try checkPath(input.path);
        if (input.overlay and input.producer == null and !kept) return error.InvalidInput;
        for (action.inputs[0..i]) |previous| {
            if (!input.overlay and !previous.overlay and std.mem.eql(u8, previous.path, input.path)) return error.DuplicateInputPath;
        }
        for (input.exclude) |skip| try checkPath(skip);
        if (input.keep != null and input.source == null) return error.InvalidInput;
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
            if (!isCached(input.source.?)) return error.InvalidInput;
            hashBytes(&hash, "pinned");
            hashBytes(&hash, digest);
            trees[i] = null;
            contents[i] = &.{};
            continue;
        }
        if (artifacts[i]) |output| {
            hashBytes(&hash, "output");
            hashBytes(&hash, output.entry);
            trees[i] = null;
            contents[i] = &.{};
            continue;
        }
        const path = if (input.source) |source| blk: {
            if (input.producer != null or input.output != null) return error.InvalidInput;
            try checkPath(source);
            break :blk source;
        } else blk: {
            const producer = try Plan.producerOf(tasks, deps, task, input);
            const built = results[std.mem.findScalar(u32, deps, @intCast(producer)).?].?;
            // Only the files say what a part of an output holds.
            if (built.absent) {
                try job.missing.append(allocator, @intCast(producer));
                continue;
            }
            break :blk built.find(allocator, input.output.?) catch |err| {
                try log.print("{s} supplies no output {s}, which {s} needs\n", .{ input.producer.?, input.output.?, task.name });
                return err;
            };
        };
        const tree = Tree.list(io, allocator, path, input.exclude) catch |err| {
            try log.print("cannot read input {s} of {s}\n", .{ path, task.name });
            return err;
        };
        trees[i] = tree;
        if (!windows and input.source == null) stored[i] = path;
        const blobs = try allocator.alloc([]const u8, tree.files.len);
        contents[i] = blobs;
        var count: [8]u8 = undefined;
        std.mem.writeInt(u64, &count, tree.files.len, .little);
        hashBytes(&hash, if (tree.directory) "tree" else "file");
        hashBytes(&hash, &count);
        for (tree.files, blobs) |file, *blob| {
            if (file.link) |target| {
                blob.* = "";
                hashBytes(&hash, file.path);
                hashBytes(&hash, "link");
                hashBytes(&hash, target);
                continue;
            }
            hashBytes(&hash, file.path);
            hashBytes(&hash, if (file.executable) "x" else "-");
            // The names it keeps are in the key above, so they settle this.
            if (tree.directory and !input.keeps(file.path)) {
                blob.* = "";
                continue;
            }
            const from = try tree.join(allocator, path, file);
            if (stored[i] != null) {
                blob.* = "";
                const artifact = try cwd.openFile(io, from, .{});
                defer artifact.close(io);
                try hashContents(io, &hash, artifact, 0, (try artifact.stat(io)).size, &buffer);
                continue;
            }
            blob.* = try cwd.readFileAlloc(io, from, inputs.allocator(), .limited(remaining));
            remaining -= blob.len;
            hashBytes(&hash, blob.*);
        }
    }
    if (job.missing.items.len > 0) return error.FilesNeeded;
    for (action.outputs, 0..) |output, i| {
        try checkPath(output.name);
        try checkPath(output.path);
        if (output.mount) |dir| {
            try checkPath(dir);
        }
        for (action.outputs[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, output.name)) return error.DuplicateOutputName;
        }
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    const key = std.fmt.bytesToHex(digest, .lower);
    const receipt = try inCache(allocator, "actions/{s}", .{key});
    // What a tool makes from its last run's state can depend on that, so it gets
    // a key of its own, which is only for that state and never leaves this
    // machine. Another repository could have put anything in its state. A result
    // that others can rely on comes first. Other people's code gets no state.
    const state = if (job.resumes and task.package == null) action.state else null;
    const state_id = if (state) |s| try stateId(io, allocator, s.name) else undefined;
    const resumed_key = if (state) |s| resumedKey(&key, &state_id, s.again) else key;
    const resumed = try inCache(allocator, "actions/{s}", .{resumed_key});
    // Another graph or workspace may be running this action. Then its result is
    // this one's too. The first receipt stays, so that everyone sees one result.
    // Never wait for this lock during a turn: whoever holds it may wait for one.
    // An action that has the turn of what it waited for keeps it if nobody holds
    // the lock, or a less urgent action would take the turn while this one looks.
    const free = if (job.heir) try tryLockCache(io, allocator, &key) else null;
    if (free == null) job.endTurn(io);
    const lock_file = free orelse try lockCache(io, allocator, &key);
    defer lock_file.close(io);
    // What this repository published before counts only here: elsewhere the user
    // has not said to trust its results.
    const republished = try std.fmt.allocPrint(allocator, ".out/actions/{s}", .{key});
    // A publisher's results fit each other, so they come before the user's own.
    const publisher: prebuilt.Place = if (task.offer == null or task.configures()) .compile else try job.prebuilt.place(io, log, task.from[0], task.offer.?, task.host);
    const work = try inCache(allocator, "work/{s}", .{key});
    const found = switch (publisher) {
        .ready => |ready| try prebuilt.obtain(io, allocator, log, ready.offer, ready.snapshot, &key, action.outputs, work),
        else => if (job.prebuilt.base) |base| published: {
            // Bytes that others may have come before any made on this machine.
            if (task.chooses) break :published null;
            const made = try prebuilt.obtain(io, allocator, log, base.offer, base.snapshot, &key, action.outputs, work) orelse break :published null;
            try writeReceipt(io, allocator, republished, made);
            break :published made;
        } else null,
    } orelse try recall(io, allocator, republished) orelse try recall(io, allocator, receipt) orelse shared: {
        // A result from the server must not hide that the user has to answer.
        if (publisher != .compile and !job.prebuilt.allows(task.package.?)) break :shared null;
        if (job.missed) break :shared null;
        // Six reads a choice at once.
        const made = try prebuilt.receive(job.prebuilt, io, allocator, log, &key, action.outputs, work, task.chooses or !job.lazy) orelse {
            job.missed = true;
            break :shared null;
        };
        if (made.absent) {
            try log.print("cache hit {s}\n", .{task.name});
            job.stats.hits += 1;
            return .{ .outputs = made.outputs, .key = try allocator.dupe(u8, &key), .absent = true };
        }
        try writeReceipt(io, allocator, receipt, made.outputs);
        break :shared made.outputs;
    };
    if (found orelse if (state != null) try recall(io, allocator, resumed) else null) |made| {
        try log.print("cache hit {s}:\n", .{task.name});
        try logOutputs(allocator, log, task, made);
        job.stats.hits += 1;
        return .{ .outputs = made, .key = try allocator.dupe(u8, if (found != null) &key else &resumed_key) };
    }
    if (publisher != .compile and !job.prebuilt.allows(task.package.?)) {
        try job.prebuilt.explain(io, log, task.package.?, task.name, task.from[0], publisher);
        return error.NotCompiled;
    }
    for (declared.inputs) |input| if (input.producer != null) {
        const producer = std.mem.findScalar(u32, deps, @intCast(try Plan.producerOf(tasks, deps, task, input))).?;
        if (results[producer].?.absent and std.mem.findScalar(u32, job.missing.items, deps[producer]) == null) try job.missing.append(allocator, deps[producer]);
    };
    if (job.missing.items.len > 0) return error.FilesNeeded;
    try job.takeTurn(io);
    if (job.lazy) try provision(io, allocator, log, lock);
    for (action.inputs, artifacts, 0..) |input, artifact, i| {
        if (input.digest != null) {
            const kind = (try statEntry(io, input.source.?)).kind;
            if (kind != .file and kind != .directory) return error.NonRegularFile;
        }
        const path = try (artifact orelse continue).path(allocator);
        const tree = try Tree.list(io, allocator, path, &.{});
        trees[i] = tree;
        if (!windows) stored[i] = path;
        const blobs = try allocator.alloc([]const u8, tree.files.len);
        contents[i] = blobs;
        for (tree.files, blobs) |file, *blob| {
            blob.* = "";
            if (!windows) continue;
            blob.* = try cwd.readFileAlloc(io, try tree.join(allocator, path, file), inputs.allocator(), .limited(remaining));
            remaining -= blob.len;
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
            if (windows and std.mem.startsWith(u8, outer.digest.?, tree_pin)) {
                for (try treeEntries(io, allocator, source)) |entry| {
                    if (std.mem.eql(u8, entry.path, sub) or entry.kind != .directory and nested(entry.path, sub)) return error.OverlappingInputPath;
                }
                continue;
            }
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
        if (!copy.directory or copy.holds(sub) or copy.linked(sub)) return error.OverlappingInputPath;
    };
    // Never create an output's directory through a source's link.
    for (action.outputs) |output| if (output.mount) |dir| for (action.inputs, trees) |input, tree| if (tree) |copy| {
        if (nested(input.path, dir) and copy.linked(dir[input.path.len + 1 ..])) return error.OverlappingInputPath;
    };
    if (task.from.len > 0 and !task.configures()) try job.compiling(io, task);

    // A miss gets fresh scratch space, including after an interruption.
    try cwd.deleteTree(io, work);
    try cwd.createDirPath(io, work);
    defer cwd.deleteTree(io, work) catch {};
    if (lock_host != null) return .{ .outputs = try runNative(io, allocator, log, job, task, action, trees, contents, work, receipt, rootfs), .key = try allocator.dupe(u8, &key) };
    // Starting WSL is slow, so only an action that runs there looks.
    if (windows) try provision(io, allocator, log, lock);
    var command: std.ArrayList([]const u8) = .empty;
    const args_path = try std.fmt.allocPrint(allocator, "{s}.args", .{work});
    if (windows) {
        // Keep the plan's arguments out of shell code. Only the digest-derived
        // toolchain path is relative to the WSL user's cache.
        try command.appendSlice(allocator, &.{
            try systemTool(allocator, "wsl"), "--cd", cache,                              "--exec",                                                                          "/bin/sh",                                                 "-c",
            \\cache="${XDG_CACHE_HOME:-$HOME/.cache}/six"
            \\root="$cache/$1" args=$2 inputs=$3 skeleton=$4; shift 4
            \\exec 9>>"$cache/lock" && flock -s 9 || exit 1
            \\touch -c "$root/../.complete"
            \\test -f "$root/../.complete" || { echo 'Missing WSL toolchain' >&2; exit 1; }
            \\rm -rf -- "$skeleton" && mkdir -p -- "$skeleton" && tar -xf "$inputs/skeleton.tar" -C "$skeleton" || exit 1
            \\while read -r n digest archive; do
            \\  tree="$cache/trees/$digest"
            \\  if ! test -d "$tree"; then
            \\    mkdir -p "$cache/trees" && part=$(mktemp -d "$cache/trees/.part.XXXXXX") || exit 1
            \\    tar -xpf "$archive" -C "$part" && sync -f "$part" || exit 1
            \\    mv -T "$part" "$tree" 2>/dev/null || { rm -rf -- "$part"; test -d "$tree" || exit 1; }
            \\  fi
            \\  touch "$tree" && ln -s "$tree" "$skeleton/tree-$n" || exit 1
            \\done <"$inputs/trees"
            \\umask 022
            \\/usr/bin/bwrap --die-with-parent --unshare-all --ro-bind "$root" / --args 3 "$@" 3<"$args" 9>&-
            \\status=$?
            \\while test "$status" = 0 && read -r n archive; do
            \\  tar --format=gnu --sort=name --hard-dereference --mtime=@0 --owner=0 --group=0 --numeric-owner -cf "$archive" -C "$skeleton/out-$n" . || status=1
            \\done <"$inputs/outputs"
            \\rm -rf -- "$inputs" "$skeleton"
            \\exit "$status"
            ,
            "six",                            rootfs, try bindPath(allocator, args_path), try std.fmt.allocPrint(allocator, "{s}.inputs", .{try bindPath(allocator, work)}), try std.fmt.allocPrint(allocator, "/tmp/six-{s}", .{key}),
        });
    } else {
        try command.appendSlice(allocator, &.{ "bwrap", "--die-with-parent", "--unshare-all" });
        if (!rooted) try command.appendSlice(allocator, &.{ "--ro-bind", rootfs, "/" });
    }
    const options_start = command.items.len;
    // Tools can record who built and where, so that is the same on every machine.
    // Where the inputs are the root, so is the user, as for those who install a
    // system. It has no capability, so a file's mode still holds.
    const user = if (rooted) "0" else "1000";
    try command.appendSlice(allocator, &.{ "--uid", user, "--gid", user });
    if (windows or mayNameHost(io)) try command.appendSlice(allocator, &.{ "--hostname", "localhost" });
    // Never reopen an editor's live path after hashing it.
    const snapshots = try std.fmt.allocPrint(allocator, "{s}.inputs", .{work});
    if (!windows) dropMount(io, allocator, snapshots);
    try cwd.deleteTree(io, snapshots);
    try cwd.createDirPath(io, snapshots);
    defer cwd.deleteTree(io, snapshots) catch {};
    defer if (!windows) dropMount(io, allocator, snapshots);
    // Links and scripts outside copied trees live in one
    // directory bound as /tmp/work: bwrap takes at most 9000 arguments,
    // fewer than a large layout's links would need one by one. On Windows,
    // WSL unpacks them from a tar into its own /tmp, where Linux symlinks and
    // execute bits work: `work` is that directory, `out-N` a kept tree that the
    // action writes, `tree-N` a link to one that WSL has unpacked, and `place-N`
    // where the sandbox sees it inside a copied directory.
    const skeleton = if (windows) try std.fmt.allocPrint(allocator, "/tmp/six-{s}", .{key}) else try std.fs.path.join(allocator, &.{ snapshots, "skeleton" });
    const skeleton_file: ?std.Io.File = if (windows) try cwd.createFile(io, try std.fmt.allocPrint(allocator, "{s}/skeleton.tar", .{snapshots}), .{}) else null;
    defer if (skeleton_file) |file| file.close(io);
    var skeleton_buffer: [64 * 1024]u8 = undefined;
    var skeleton_writer: std.Io.File.Writer = if (skeleton_file) |file| file.writerStreaming(io, &skeleton_buffer) else undefined;
    const skeleton_tar = &skeleton_writer.interface;
    if (windows) try tarEntry(skeleton_tar, '5', "work", "", 0o755, "");
    // What WSL unpacks before the action runs, and archives after it.
    var kept: std.ArrayList(u8) = .empty;
    var archived: std.ArrayList(u8) = .empty;
    if (!windows) try cwd.createDirPath(io, try std.fmt.allocPrint(allocator, "{s}/skeleton", .{snapshots}));
    const containers = try allocator.alloc(?usize, action.inputs.len);
    // Inputs that become entries of a private directory, not mounts.
    const placed = try allocator.alloc(bool, action.inputs.len);
    for (action.inputs, containers, placed) |input, *slot, *place_it| {
        slot.* = null;
        place_it.* = input.script != null or
            (input.digest != null and !std.mem.startsWith(u8, input.digest.?, tree_pin) and (try statEntry(io, input.source.?)).kind == .file);
        if (input.overlay or !place_it.*) continue;
        for (action.inputs, trees, 0..) |outer, tree, j| {
            const copy = tree orelse continue;
            if (outer.overlay or !copy.directory or !nested(outer.path, input.path)) continue;
            if (slot.* == null or action.inputs[slot.*.?].path.len < outer.path.len) slot.* = j;
        }
        if (slot.* != null) continue;
        if (windows) {
            const place = try std.fmt.allocPrint(allocator, "work/{s}", .{input.path});
            if (input.script) |bytes| try tarEntry(skeleton_tar, '0', place, "", 0o755, bytes) else try tarFile(io, inputs.allocator(), skeleton_tar, place, input.source.?);
        } else {
            const place = try std.fmt.allocPrint(allocator, "{s}/skeleton/{s}", .{ snapshots, input.path });
            try materialize(io, place, input);
        }
    }
    // The root is the skeleton, which the action writes. Its layers are mounted
    // beneath it where they can be, and are copied into it where they cannot.
    const lowers: ?[]const []const u8 = if (windows or !rooted) null else try mountLayers(io, allocator, action.inputs, trees, placed, snapshots);
    if (lowers) |layers| {
        for (layers) |layer| try command.appendSlice(allocator, &.{ "--overlay-src", layer });
        const scratch = try std.fmt.allocPrint(allocator, "{s}/overlay", .{snapshots});
        try cwd.createDirPath(io, scratch);
        try command.appendSlice(allocator, &.{ "--overlay", skeleton, scratch, "/" });
    } else if (rooted) try command.appendSlice(allocator, &.{ "--bind", skeleton, "/" });
    try command.appendSlice(allocator, &.{ "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp" });
    if (!rooted) try command.appendSlice(allocator, &.{ "--bind", if (windows) try std.fmt.allocPrint(allocator, "{s}/work", .{skeleton}) else skeleton, "/tmp/work" });
    // Mount outer directories before the inputs inside them.
    const order = try allocator.alloc(usize, action.inputs.len);
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, action.inputs, struct {
        fn lessThan(all: []const Input, l: usize, r: usize) bool {
            return std.mem.lessThan(u8, all[l].path, all[r].path);
        }
    }.lessThan);
    // Overlays bind after every input, so their files shadow copied ones.
    var read_only: std.ArrayList([]const u8) = .empty;
    for ([_]bool{ false, true }) |pass| for (order) |i| {
        const input = action.inputs[i];
        if (input.overlay != pass) continue;
        const entry = trees[i];
        const blobs = contents[i];
        const destination = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ top, input.path });
        if (placed[i]) if (containers[i]) |j| {
            // Inside a copied tree: on Linux, write it into that tree's copy.
            if (!windows) {
                try materialize(io, try std.fmt.allocPrint(allocator, "{s}/{d}/{s}", .{ snapshots, j, input.path[action.inputs[j].path.len + 1 ..] }), input);
                continue;
            }
        } else continue;
        const tree = entry orelse {
            const pinned = input.source.?;
            if (input.overlay) {
                if (lowers == null) try layTree(io, allocator, pinned, try hostPlace(allocator, action.inputs, trees, snapshots, input.path), action.inputs, i, rooted);
                continue;
            }
            const bound = try bindPath(allocator, pinned);
            if (windows and input.executables.len > 0) {
                try command.appendSlice(allocator, &.{ "--bind", bound, destination });
                for (input.executables) |file| try command.appendSlice(allocator, &.{ "--chmod", "0755", try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, file }) });
                try command.appendSlice(allocator, &.{ "--remount-ro", destination });
                continue;
            }
            var inner: std.ArrayList([]const u8) = .empty;
            for (action.inputs) |other| if (!other.overlay and nested(input.path, other.path)) try inner.append(allocator, other.path[input.path.len + 1 ..]);
            // A kept tree's own directory stays writable, so tools can add
            // caches there, such as `node_modules/.cache`.
            if (windows and std.mem.startsWith(u8, input.digest.?, tree_pin)) {
                try kept.print(allocator, "{d} {s} {s}\n", .{ i, input.digest.?[tree_pin.len..], bound });
                const copied = for (action.inputs, trees) |outer, other| {
                    if (other != null and other.?.directory and !outer.overlay and nested(outer.path, input.path)) break true;
                } else false;
                const place = if (copied) try std.fmt.allocPrint(allocator, "place-{d}", .{i}) else try std.fmt.allocPrint(allocator, "work/{s}", .{input.path});
                if (copied) try command.appendSlice(allocator, &.{ "--bind", try std.fmt.allocPrint(allocator, "{s}/{s}", .{ skeleton, place }), destination });
                try placeArchived(allocator, &command, skeleton_tar, try treeEntries(io, allocator, pinned), try std.fmt.allocPrint(allocator, "{s}/tree-{d}", .{ skeleton, i }), place, destination, inner.items, &read_only);
                continue;
            }
            if (std.mem.startsWith(u8, input.digest.?, tree_pin)) {
                try placeTree(io, allocator, &command, pinned, try hostPlace(allocator, action.inputs, trees, snapshots, input.path), destination, "", inner.items, &read_only);
                continue;
            }
            try read_only.append(allocator, destination);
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
            if (file.link) |target| {
                try cwd.symLink(io, target, snapshot, .{});
                continue;
            }
            const permissions: std.Io.File.Permissions = if (file.executable) .executable_file else .default_file;
            if (stored[i]) |artifact| {
                try copyFile(io, try tree.join(allocator, artifact, file), snapshot, .{ .permissions = permissions });
            } else {
                try writeFile(io, .{ .sub_path = snapshot, .data = bytes, .flags = .{ .permissions = permissions } });
            }
            if (!input.overlay or windows) continue;
            const inside = if (tree.directory) try std.fmt.allocPrint(allocator, "{s}/{s}", .{ destination, file.path }) else destination;
            const shadowed = for (read_only.items) |mount| {
                if (std.mem.eql(u8, mount, inside) or nested(mount, inside)) break true;
            } else false;
            if (shadowed) {
                try command.appendSlice(allocator, &.{ "--bind", snapshot, inside });
                continue;
            }
            // Never write through a link that another input placed there.
            const place = try hostPlace(allocator, action.inputs, trees, snapshots, inside[top.len + 1 ..]);
            if (statEntry(io, place)) |stat| {
                if (stat.kind == .directory) return error.OverlappingInputPath;
                try cwd.deleteFile(io, place);
            } else |err| if (err != error.FileNotFound) return err;
            try cwd.createDirPath(io, std.fs.path.dirname(place).?);
            try cwd.rename(snapshot, cwd, place, io);
        }
        if (input.overlay and !windows) continue;
        const bound = try bindPath(allocator, source);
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
    for (action.outputs, 0..) |output, i| if (output.mount) |dir| {
        // bwrap in WSL reads this path, so it uses `/` on Windows too.
        const host = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ work, output.path });
        if (windows and output.tree) {
            const out = try std.fmt.allocPrint(allocator, "out-{d}", .{i});
            try tarEntry(skeleton_tar, '5', out, "", 0o755, "");
            try archived.print(allocator, "{d} {s}\n", .{ i, try bindPath(allocator, host) });
            try cwd.createDirPath(io, std.fs.path.dirnamePosix(host).?);
            try command.appendSlice(allocator, &.{ "--bind", try std.fmt.allocPrint(allocator, "{s}/{s}", .{ skeleton, out }), try std.fmt.allocPrint(allocator, "{s}/{s}", .{ top, dir }) });
            continue;
        }
        try cwd.createDirPath(io, host);
        try command.appendSlice(allocator, &.{ "--bind", try bindPath(allocator, host), try std.fmt.allocPrint(allocator, "{s}/{s}", .{ top, dir }) });
    };
    if (action.directory) |directory| try checkPath(directory);
    const start = if (action.directory) |directory| try std.fmt.allocPrint(allocator, "{s}/{s}", .{ top, directory }) else if (rooted) "/" else top;
    try command.appendSlice(allocator, &.{
        "--bind", try bindPath(allocator, work), "/tmp/out", "--chdir", start, "--clearenv",
    });
    for (action.env) |entry| try command.appendSlice(allocator, &.{ "--setenv", entry.name, entry.value });
    if (state != null) {
        const kept_state = try inCache(allocator, "incremental/{s}", .{state_id});
        try cwd.createDirPath(io, kept_state);
        try cleanup.use(io, allocator, kept_state);
        try command.appendSlice(allocator, &.{ "--bind", kept_state, "/tmp/state" });
    }
    if (windows) {
        try skeleton_tar.splatByteAll(0, 1024);
        try skeleton_tar.flush();
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/trees", .{snapshots}), .data = kept.items });
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/outputs", .{snapshots}), .data = archived.items });
        // Windows caps a command line at 32767 characters, which a package
        // manager layout's mounts exceed, so bwrap reads its options from a
        // NUL-separated file.
        var options: std.ArrayList(u8) = .empty;
        for (command.items[options_start..]) |arg| {
            try options.appendSlice(allocator, arg);
            try options.append(allocator, 0);
        }
        cwd.deleteFile(io, args_path) catch |err| if (err != error.FileNotFound) return err;
        try cwd.writeFile(io, .{ .sub_path = args_path, .data = options.items });
        command.shrinkRetainingCapacity(options_start);
    }
    defer if (windows) cwd.deleteFile(io, args_path) catch {};
    try command.append(allocator, "--");
    try command.appendSlice(allocator, action.argv);
    if (state) |s| try command.appendSlice(allocator, s.again);
    try runTool(io, allocator, log, job, task, action, work, command.items, "pinned toolchain, network off, declared workspace files only", null);
    return .{ .outputs = try publishResults(io, allocator, log, job, task, action, work, resumed), .key = try allocator.dupe(u8, &resumed_key) };
}

/// The key of an action that uses its last run's state.
fn resumedKey(key: []const u8, state_id: []const u8, again: []const []const u8) [64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, "six-resumed-v1");
    hashBytes(&hash, key);
    hashBytes(&hash, state_id);
    for (again) |arg| hashBytes(&hash, arg);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// What the state `name` of this workspace is called in the user cache.
fn stateId(io: std.Io, allocator: std.mem.Allocator, name: []const u8) ![64]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hashBytes(&hash, try std.process.currentPathAlloc(io, allocator));
    hashBytes(&hash, name);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

/// How a native Windows tool starts: in its input copies, with its own environment.
const Native = struct { cwd: []const u8, env: *const std.process.Environ.Map };

extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn SetInformationJobObject(job: std.os.windows.HANDLE, class: c_int, info: *const anyopaque, size: u32) callconv(.winapi) i32;
extern "kernel32" fn AssignProcessToJobObject(job: std.os.windows.HANDLE, process: std.os.windows.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn ResumeThread(thread: std.os.windows.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetSystemWindowsDirectoryW(path: [*]u16, size: u32) callconv(.winapi) u32;

const JobLimits = extern struct {
    per_process_user_time: i64 = 0,
    per_job_user_time: i64 = 0,
    flags: u32,
    min_working_set: usize = 0,
    max_working_set: usize = 0,
    active_process_limit: u32 = 0,
    affinity: usize = 0,
    priority_class: u32 = 0,
    scheduling_class: u32 = 0,
    io_counters: [6]u64 = @splat(0),
    process_memory: usize = 0,
    job_memory: usize = 0,
    peak_process_memory: usize = 0,
    peak_job_memory: usize = 0,
};

/// A job object that kills every process in it once its handle closes, so
/// nothing a native tool starts outlives the action or Six.
fn killingJob() !std.os.windows.HANDLE {
    const job = CreateJobObjectW(null, null) orelse return error.JobObjectFailed;
    errdefer std.os.windows.CloseHandle(job);
    // KILL_ON_JOB_CLOSE | DIE_ON_UNHANDLED_EXCEPTION; class 9 is extended limits.
    const limits: JobLimits = .{ .flags = 0x2000 | 0x400 };
    if (SetInformationJobObject(job, 9, &limits, @sizeOf(JobLimits)) == 0) return error.JobObjectFailed;
    return job;
}

/// Runs the tool, sends its log to the caller's log and fails on a nonzero exit.
fn runTool(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, job: *Job, task: Task, action: Action, work: []const u8, argv: []const []const u8, isolation: []const u8, native_run: ?Native) !void {
    const cwd = std.Io.Dir.cwd();
    try log.print("building {s} ({s})\n", .{ task.name, isolation });
    try log.flush();
    job.start(io);
    // Tool output goes to a log in the workspace, then to the caller's log,
    // which may be a remote client.
    try cwd.createDirPath(io, ".out/work");
    const log_path = try std.fmt.allocPrint(allocator, ".out/work/{s}.log", .{std.fs.path.basename(work)});
    // Opened before the tool runs, which could put links in their place.
    var buffer: [2]Tail = undefined;
    var tails: []Tail = buffer[0..0];
    defer for (tails) |tail| tail.file.close(io);
    const term = blk: {
        // Never write through a link that came with the repository.
        cwd.deleteFile(io, log_path) catch |err| if (err != error.FileNotFound) return err;
        const log_file = try cwd.createFile(io, log_path, .{});
        defer log_file.close(io);
        job.logs = try allocator.dupe([]const u8, &.{log_path});
        const stdout_file = if (action.stdout) |path| out: {
            try checkPath(path);
            const captured = try std.fs.path.join(allocator, &.{ work, path });
            job.logs = try allocator.dupe([]const u8, &.{ log_path, captured });
            if (std.fs.path.dirname(captured)) |parent| try cwd.createDirPath(io, parent);
            break :out try cwd.createFile(io, captured, .{});
        } else null;
        defer if (stdout_file) |file| file.close(io);
        for (job.logs, 0..) |path, i| {
            buffer[i] = .{ .path = path, .held = try .initCapacity(allocator, 64 * 1024), .file = try cwd.openFile(io, path, .{}) };
            tails = buffer[0 .. i + 1];
        }
        var following = if (job.messages != null) io.concurrent(Tail.follow, .{ tails, io, job }) catch null else null;
        defer if (job.messages != null) {
            if (following) |*future| future.cancel(io);
            for (tails) |*tail| tail.read(io, job, true) catch {};
        };
        var child = spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .{ .file = stdout_file orelse log_file },
            .stderr = .{ .file = log_file },
            .cwd = if (native_run) |n| .{ .path = n.cwd } else .inherit,
            .environ_map = if (native_run) |n| n.env else null,
            .start_suspended = native_run != null,
            .create_no_window = native_run != null,
            // A group of its own lets the scheduler reach all that the tool starts.
            .pgid = if (windows) null else 0,
        }) catch |err| {
            if (windows and native_run == null and err == error.FileNotFound) return error.WslUnavailable;
            return err;
        };
        if (windows and native_run != null) {
            const limits = killingJob() catch |err| {
                child.kill(io);
                return err;
            };
            defer std.os.windows.CloseHandle(limits);
            if (AssignProcessToJobObject(limits, child.id.?) == 0 or ResumeThread(child.thread_handle) == std.math.maxInt(u32)) {
                child.kill(io);
                return error.JobObjectFailed;
            }
            break :blk try child.wait(io);
        }
        // A choice is quick, and nobody knows what waits for it.
        const ranked = !windows and job.urgency == job.rank;
        const group = child.id.?;
        if (ranked) job.turns.began(io, job.rank, group);
        defer if (ranked) job.turns.ended(io, group);
        // bwrap starts the sandbox's first process about now.
        if (ranked) {
            try std.Io.sleep(io, .fromMilliseconds(50), .awake);
            job.turns.again(io);
        }
        break :blk try child.wait(io);
    };
    const failed = term != .exited or term.exited != 0;
    // A failing check reports on its captured output, which goes with the
    // scratch directory.
    if (failed and tails.len == 2) {
        const copy = try std.fmt.allocPrint(allocator, ".out/work/{s}.stdout", .{std.fs.path.basename(work)});
        // Never write through a link that came with the repository.
        cwd.deleteFile(io, copy) catch |err| if (err != error.FileNotFound) return err;
        try copyFile(io, tails[1].path, copy, .{});
        tails[1].path = copy;
        job.logs = try allocator.dupe([]const u8, &.{ log_path, copy });
    }
    for (tails[0..if (failed) tails.len else 1]) |tail| try tail.writeEnd(io, allocator, log);
    if (failed) return error.BuildFailed;
}

fn publishResults(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, job: *Job, task: Task, action: Action, work: []const u8, receipt: []const u8) ![]const Stored {
    const stored = try keep(io, allocator, work, action.outputs);
    try writeReceipt(io, allocator, receipt, stored);
    // A tool could record the host name, as for a snapshot.
    job.sends = prebuilt.server.len > 0 and mayNameHost(io);
    try logOutputs(allocator, log, task, stored);
    return stored;
}

fn logOutputs(allocator: std.mem.Allocator, log: *std.Io.Writer, task: Task, stored: []const Stored) !void {
    for (stored) |output| try log.print("artifact {s}/{s}: {s}\n", .{ task.name, output.name, try output.path(allocator) });
}

/// The places an action's absolute paths name, as on Linux: `/tmp/work` (the
/// inputs), `/tmp/out` (the outputs), the rest of `/tmp`, and the toolchain
/// root for any other absolute path, such as `/zig` or `/lib`.
const Places = struct {
    work: []const u8,
    out: []const u8,
    tmp: []const u8,
    toolchain: []const u8,

    fn path(self: Places, allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
        const base, const rest = for ([_]struct { []const u8, []const u8 }{
            .{ "/tmp/work", self.work }, .{ "/tmp/out", self.out }, .{ "/tmp", self.tmp },
        }) |pair| {
            if (std.mem.startsWith(u8, value, pair[0]) and (value.len == pair[0].len or value[pair[0].len] == '/'))
                break .{ pair[1], value[pair[0].len..] };
        } else .{ self.toolchain, value };
        const joined = try std.mem.concat(allocator, u8, &.{ base, rest });
        std.mem.replaceScalar(u8, joined, '/', '\\');
        return joined;
    }

    /// An argument that is, or ends in after `=`, an absolute path.
    fn arg(self: Places, allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, value, "/")) return self.path(allocator, value);
        const at = std.mem.indexOf(u8, value, "=/") orelse return value;
        return std.mem.concat(allocator, u8, &.{ value[0 .. at + 1], try self.path(allocator, value[at + 1 ..]) });
    }
};

/// Runs an action with a Windows host toolchain. Windows has no mount
/// namespaces, so the tool sees its declared inputs as private copies in a
/// fresh directory, gets its own temporary and profile directories and a
/// clean environment, and runs in a job object that kills whatever it starts.
/// Unlike bubblewrap, nothing stops it from reading other files or using the
/// network, so its key records that weaker isolation.
fn runNative(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, job: *Job, task: Task, action: Action, trees: []const ?Tree, contents: []const []const []const u8, work: []const u8, receipt: []const u8, rootfs: []const u8) ![]const Stored {
    const cwd = std.Io.Dir.cwd();
    const inputs = try std.fmt.allocPrint(allocator, "{s}.inputs", .{work});
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{work});
    for ([_][]const u8{ inputs, tmp }) |dir| {
        try cwd.deleteTree(io, dir);
        try cwd.createDirPath(io, dir);
    }
    defer for ([_][]const u8{ inputs, tmp }) |dir| cwd.deleteTree(io, dir) catch {};
    // Overlays copy last, so their files replace copied ones.
    for ([_]bool{ false, true }) |pass| for (action.inputs, trees, contents) |input, entry, blobs| {
        if (input.overlay != pass) continue;
        const destination = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ inputs, input.path });
        if (entry) |tree| {
            for (tree.files, blobs) |file, bytes| {
                const copy = try tree.join(allocator, destination, file);
                if (std.fs.path.dirname(copy)) |parent| try cwd.createDirPath(io, parent);
                try writeFile(io, .{ .sub_path = copy, .data = bytes });
            }
            continue;
        }
        // A pinned source, verified when fetched: copy it as it is.
        const source = input.source.?;
        const tree = try Tree.list(io, allocator, source, &.{});
        for (tree.files) |file| {
            const copy = try tree.join(allocator, destination, file);
            if (std.fs.path.dirname(copy)) |parent| try cwd.createDirPath(io, parent);
            try copyFile(io, try tree.join(allocator, source, file), copy, .{});
        }
    };
    // An output directory replaces any copied source there, as on Linux.
    for (action.outputs) |output| if (output.mount) |dir| {
        const place = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ inputs, dir });
        try cwd.deleteTree(io, place);
        try cwd.createDirPath(io, place);
    };

    const places: Places = .{ .work = inputs, .out = work, .tmp = tmp, .toolchain = rootfs };
    const argv = try allocator.alloc([]const u8, action.argv.len);
    for (argv, action.argv) |*mapped, arg| mapped.* = try places.arg(allocator, arg);
    // The toolchain's own programs; a program among the inputs has its full name.
    if (std.mem.startsWith(u8, action.argv[0], "/") and !std.mem.startsWith(u8, action.argv[0], "/tmp/work/") and std.fs.path.extension(argv[0]).len == 0)
        argv[0] = try std.mem.concat(allocator, u8, &.{ argv[0], ".exe" });
    // A private profile: Windows programs expect these variables.
    var env = std.process.Environ.Map.init(allocator);
    var system: [32768]u16 = undefined;
    const n = if (windows) GetSystemWindowsDirectoryW(&system, system.len) else 0;
    if (windows and (n == 0 or n >= system.len)) return error.SystemDirectoryUnavailable;
    const system_root = try std.unicode.wtf16LeToWtf8Alloc(allocator, system[0..n]);
    for ([_][]const u8{ "SystemRoot", "windir" }) |name| try env.put(name, system_root);
    for ([_][]const u8{ "TEMP", "TMP", "USERPROFILE", "APPDATA", "LOCALAPPDATA", "HOME" }) |name| try env.put(name, places.tmp);
    for (action.env) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, "PATH")) {
            try env.put(entry.name, try places.arg(allocator, entry.value));
            continue;
        }
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, entry.value, ':');
        while (it.next()) |part| try parts.append(allocator, try places.arg(allocator, part));
        try env.put("PATH", try std.mem.join(allocator, ";", parts.items));
    }
    if (action.directory) |directory| try checkPath(directory);
    const start = if (action.directory) |directory| try std.fs.path.join(allocator, &.{ places.work, directory }) else places.work;
    try runTool(io, allocator, log, job, task, action, work, argv, "native Windows toolchain, declared inputs copied, network not isolated", .{ .cwd = start, .env = &env });
    for (action.outputs) |output| if (output.mount) |dir| {
        const built = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ work, output.path });
        try cwd.deleteTree(io, built);
        if (std.fs.path.dirname(built)) |parent| try cwd.createDirPath(io, parent);
        try cwd.rename(try std.fmt.allocPrint(allocator, "{s}/{s}", .{ inputs, dir }), cwd, built, io);
    };
    return publishResults(io, allocator, log, job, task, action, work, receipt);
}

/// Validates a whole plan without running it: every dependency resolves, no
/// cycle exists anywhere, and artifact inputs name declared producers' outputs.
pub fn analyze(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, tasks: []const Task, offer: ?prebuilt.Offer) !Plan {
    if (offer) |offered| try offered.check(log);
    // Deterministic internal fingerprint, not a transport or an app-side encoder.
    const data = try std.json.Stringify.valueAlloc(allocator, .{ tasks, offer }, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    for (tasks, 0..) |task, i| {
        if (task.package != null or task.offer != null) return error.InvalidTask;
        for (tasks[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, task.name)) return error.DuplicateTaskName;
        }
    }
    var plan = try graphFromPlan(io, allocator, log, tasks, digest);
    plan.offer = offer;
    const states = try allocator.alloc(u8, tasks.len);
    @memset(states, 0);
    var order: std.ArrayList(usize) = .empty;
    for (tasks, 0..) |task, i| {
        try plan.visit(states, &order, allocator, i);
        const action = task.action orelse continue;
        for (action.inputs) |input| {
            if (input.source == null and input.script == null) _ = try Plan.producerOf(tasks, plan.edges[plan.offsets[i]..plan.offsets[i + 1]], task, input);
        }
    }
    return plan;
}

pub const Options = struct {
    /// How many actions run at once.
    jobs: usize,
    /// How many downloads run at once, and how many more actions than `jobs` can
    /// wait for the cache server.
    downloads: usize,
    /// Start nothing more after a failure.
    fail_fast: bool = false,
    /// Whether the lock gains the pins that it lacks.
    locking: bool = false,
    /// Packages to compile although their repository publishes results.
    compile: []const []const u8 = &.{},
    /// Where to write what the build made, for others to download.
    snapshot: ?[]const u8 = null,
    /// Whether another machine asked for this build.
    remote: bool = false,
    /// Whether anyone wants the files that the group makes, or only to know that
    /// it builds.
    outputs: bool = true,
    /// Whether tools may reuse what their last runs left. Only for results that
    /// stay on this machine.
    resumes: bool = false,
};

/// What a group built.
pub const Outcome = struct {
    results: []const events.Result,
    outputs: []const Named,
    /// In a remote build, each action that this machine has a result for. Null if
    /// other machines can't rely on those.
    actions: ?[]const Recorded = null,
};

/// Builds the selected group from an analyzed plan. Downloads without a pin
/// fail, unless `locking` adds them to the lock. After a failure, tasks that do not need the failed one still run.
pub fn build(io: std.Io, allocator: std.mem.Allocator, log: *std.Io.Writer, stats: *Stats, plan: *const Plan, group: []const u8, report: ?Report, options: Options) !Outcome {
    const dynamic = for (plan.tasks) |task| {
        if (task.chooses) break true;
    } else false;
    const capacity = if (dynamic) @max(plan.tasks.len, max_tasks) else plan.tasks.len;
    var published: prebuilt.Session = .{ .allowed = options.compile, .publishing = options.snapshot != null, .remote_six = if (options.remote) try std.process.executablePathAlloc(io, allocator) else null };
    defer published.deinit();
    var scheduler = try Scheduler.init(io, allocator, log, stats, capacity, options);
    defer scheduler.deinit();
    defer scheduler.times.save(io) catch |err| log.print("cannot write {s}: {s}\n", .{ times.path, @errorName(err) }) catch {};
    scheduler.report = report;
    for (scheduler.jobs) |*job| {
        job.locking = options.locking;
        job.group = group;
        job.prebuilt = &published;
        job.turns = &scheduler.turns;
        job.fail_fast = options.fail_fast;
        job.resumes = options.resumes;
        job.lazy = scheduler.lazy;
        job.notices = &scheduler.workers.queue;
        if (report != null) job.messages = &scheduler.workers.queue;
    }
    var graph: Graph = .{ .a = allocator, .scheduler = &scheduler, .tasks = try .initCapacity(allocator, capacity) };
    graph.tasks.appendSliceAssumeCapacity(plan.tasks);
    for (scheduler.nodes[0..plan.tasks.len], 0..) |*node, i| node.deps = plan.edges[plan.offsets[i]..plan.offsets[i + 1]];
    if (dynamic) {
        const root = try allocator.create(Graph.Scope);
        root.* = .{ .parent = null, .depth = 0 };
        for (plan.tasks, 0..) |task, i| {
            try root.names.put(allocator, task.name, @intCast(i));
            try graph.known.put(allocator, try graph.identity(task, scheduler.nodes[i].deps), @intCast(i));
            if (task.chooses) try graph.scopes.put(allocator, @intCast(i), root);
        }
    }
    try log.print("Selected group: {s}\nBuild order:\n", .{group});
    for (plan.tasks, 0..) |task, i| {
        if (std.mem.eql(u8, task.group, group)) try scheduler.activate(plan.tasks, i);
    }
    if (scheduler.ready.items.len == 0) {
        if (report) |r| r.detail.clearRetainingCapacity();
        try log.print("The plan has no group {s}. It has:\n", .{group});
        try list(allocator, log, plan);
        return error.UnknownGroup;
    }
    try scheduler.sendChecks(plan.tasks, group);
    if (options.snapshot != null) {
        // A tool could record it, and the key would not show that.
        if (!windows and !mayNameHost(io)) {
            try log.writeAll("Six cannot set the host name that actions see here, as in Docker by default, so others could not rely on these results. Publish from another machine.\n");
            return error.HostNameNotFixed;
        }
        try published.openBase(io, log, plan.offer, native);
    }
    while (try scheduler.next(graph.tasks.items)) |i| {
        if (graph.tasks.items[i].chooses) graph.expand(@intCast(i)) catch |err| try scheduler.fail(graph.tasks.items, i, err, &.{});
    }
    if (scheduler.lazy and !scheduler.failed) {
        for ((try scheduler.outcome(graph.tasks.items, plan.tasks.len, group)).results) |result| for (result.parts) |part| {
            if (options.outputs or graph.tasks.items[part].fetch != null) try scheduler.bring(graph.tasks.items, part);
        };
        while (try scheduler.next(graph.tasks.items)) |_| {}
    }
    if (scheduler.failed) {
        // Events have said so.
        if (report) |r| r.detail.clearRetainingCapacity() else try scheduler.logFailures(graph.tasks.items);
        // An answer helps only if nothing else went wrong.
        const undecided = for (scheduler.nodes[0..graph.tasks.items.len]) |node| {
            if (node.failure) |err| if (err != error.NotCompiled) break false;
        } else try published.saveOffers(io);
        return if (undecided) error.Unanswered else error.BuildFailed;
    }
    if (options.snapshot) |dir| {
        var made: std.ArrayList(prebuilt.Made) = .empty;
        // A choice's key covers the whole plan, so others make their own.
        // What Windows runs itself can hold paths that no key covers.
        for (graph.tasks.items, scheduler.results[0..graph.tasks.items.len]) |task, result| {
            if (task.action != null and !task.chooses and result != null and std.mem.eql(u8, task.host, native)) try made.append(allocator, .{ .key = result.?.key, .name = task.name, .outputs = result.?.outputs });
        }
        try prebuilt.write(io, allocator, dir, plan.offer.?.from, native, made.items);
        try log.print("wrote the results of {d} actions to {s}\n", .{ made.items.len, dir });
    }
    var outcome = try scheduler.outcome(graph.tasks.items, plan.tasks.len, group);
    // A tool could record the host name, as for a snapshot.
    if (options.remote and mayNameHost(io)) {
        var actions: std.StringArrayHashMapUnmanaged(Recorded) = .empty;
        for (scheduler.results[0..graph.tasks.items.len]) |result| {
            const key = (result orelse continue).key;
            if (key.len == 0 or actions.contains(key)) continue;
            // What a publisher made has no receipt, as it counts for one repository.
            const outputs = try recall(io, allocator, try inCache(allocator, "actions/{s}", .{key})) orelse continue;
            try actions.put(allocator, key, .{ .key = key, .outputs = outputs });
        }
        outcome.actions = actions.values();
    }
    return outcome;
}

/// Gives downloads the pins that the workspace's lock has for them.
pub fn unlock(io: std.Io, a: std.mem.Allocator, tasks: []Task) !void {
    const text = for (tasks) |task| {
        if (task.fetch) |source| if (source.unlocked) break try download.readLock(io, a, download.lock_path);
    } else return;
    for (tasks) |*task| if (task.fetch) |*source| source.unlock(text);
}

/// Whether a task is a part of another's choice or of a CI job, which
/// `Build.choices` and Plan.roc name after it with a number.
fn isPart(tasks: []const Task, task: Task) bool {
    const slash = std.mem.findScalarLast(u8, task.name, '/') orelse return false;
    if (!task.chooses or slash + 1 == task.name.len) return false;
    for (task.name[slash + 1 ..]) |c| if (!std.ascii.isDigit(c)) return false;
    return for (tasks) |other| {
        if (std.mem.eql(u8, other.name, task.name[0..slash])) break true;
    } else false;
}

/// Whether a task is a job, which Plan.roc names `//WORKFLOW/JOB` in the group
/// `WORKFLOW/JOB`, beside a workflow `//WORKFLOW`.
fn isJob(tasks: []const Task, task: Task) bool {
    if (!std.mem.eql(u8, std.mem.cutPrefix(u8, task.name, "//") orelse return false, task.group)) return false;
    return for (tasks) |other| {
        if (other.action != null or other.fetch != null) continue;
        if (!std.mem.eql(u8, std.mem.cutPrefix(u8, other.name, "//") orelse continue, other.group)) continue;
        if (std.mem.startsWith(u8, task.group, other.group) and std.mem.startsWith(u8, task.group[other.group.len..], "/")) break true;
    } else false;
}

/// What the groups of Plan.roc's workflow triggers start with.
pub const event_prefix = "on:";

/// Prints each group that a build can name, with its tasks in the plan.
pub fn list(allocator: std.mem.Allocator, out: *std.Io.Writer, plan: *const Plan) !void {
    var groups: std.StringArrayHashMapUnmanaged(void) = .empty;
    var width: usize = 0;
    for (plan.tasks) |task| {
        if (std.mem.startsWith(u8, task.group, event_prefix)) continue;
        try groups.put(allocator, task.group, {});
        width = @max(width, task.group.len);
    }
    for (groups.keys()) |group| {
        try out.writeAll(group);
        try out.splatByteAll(' ', width - group.len);
        for (plan.tasks) |task| if (std.mem.eql(u8, task.group, group) and !isPart(plan.tasks, task)) try out.print("  {s}", .{task.name});
        try out.writeAll("\n");
    }
}

/// Grows a plan with the fragments its actions choose. Names are scoped to
/// their fragment, while identical tasks with identical dependencies are one
/// node, whichever fragment chose them.
const Graph = struct {
    const Scope = struct { names: std.StringHashMapUnmanaged(u32) = .empty, parent: ?*const Scope, depth: usize, origins: []const []const u8 = &.{}, project: ?*const Project = null };
    /// The other project that a scope belongs to.
    const Project = struct { package: []const u8, url: []const u8, directory: []const u8, lock: []const u8, offer: ?prebuilt.Offer };
    /// What the archive and the compiled plan are called in a project's scopes.
    const project_files = "//project:files";
    const project_plan = "//project:plan";
    a: std.mem.Allocator,
    scheduler: *Scheduler,
    /// Never reallocated: workers hold prefixes of it.
    tasks: std.ArrayList(Task),
    known: std.AutoHashMapUnmanaged([32]u8, u32) = .empty,
    /// The names each choosing task can see.
    scopes: std.AutoHashMapUnmanaged(u32, *const Scope) = .empty,

    fn identity(self: *Graph, task: Task, deps: []const u32) ![32]u8 {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        const spec = try std.json.Stringify.valueAlloc(self.a, task, .{});
        defer self.a.free(spec);
        hashBytes(&hash, spec);
        hashBytes(&hash, std.mem.sliceAsBytes(deps));
        return hash.finalResult();
    }

    fn visible(scope: *const Scope, name: []const u8) ?u32 {
        var at: ?*const Scope = scope;
        while (at) |s| : (at = s.parent) if (s.names.get(name)) |id| return id;
        return null;
    }

    fn expand(self: *Graph, chooser: u32) !void {
        const scheduler = self.scheduler;
        const task = self.tasks.items[chooser];
        if (scheduler.report) |r| r.detail.clearRetainingCapacity();
        errdefer scheduler.log.print("in the graph chosen by {s}\n", .{task.name}) catch {};
        const path = try scheduler.results[chooser].?.find(self.a, "graph.json");
        const bytes = try std.Io.Dir.cwd().readFileAlloc(scheduler.io, path, self.a, .limited(16 * 1024 * 1024));
        var fragment = try std.json.parseFromSliceLeaky(Fragment, self.a, bytes, .{});
        // Whose a task is decides whose prebuilt results stand in for it, so no graph says.
        for (fragment.tasks) |chosen| if (chosen.package != null or chosen.offer != null) return error.InvalidTask;

        const enclosing = self.scopes.get(chooser).?;
        if (enclosing.depth == max_depth) return error.GraphTooDeep;
        const outer = if (task.workspace) |workspace| try self.enter(chooser, workspace, enclosing, fragment.offer) else enclosing;
        const scope = try self.a.create(Scope);
        // Another project gets the origins that the graph around it has.
        scope.* = .{ .parent = outer, .depth = enclosing.depth + 1, .origins = if (task.workspace == null) task.origins else enclosing.origins, .project = outer.project };
        if (scope.project) |project| {
            const adopted = try self.a.alloc(Task, fragment.tasks.len);
            for (fragment.tasks, adopted) |chosen, *own| own.* = try self.adopt(chosen, project);
            fragment.tasks = adopted;
        } else try unlock(scheduler.io, self.a, fragment.tasks);
        var local: std.StringHashMapUnmanaged(usize) = .empty;
        for (fragment.tasks, 0..) |chosen, i| {
            if (try local.fetchPut(self.a, chosen.name, i) != null) return error.DuplicateTaskName;
        }
        // Dependencies join the graph first.
        const visiting = try self.a.alloc(bool, fragment.tasks.len);
        @memset(visiting, false);
        var stack: std.ArrayList(usize) = .empty;
        for (0..fragment.tasks.len) |i| try stack.append(self.a, i);
        while (stack.getLastOrNull()) |i| {
            const chosen = fragment.tasks[i];
            if (scope.names.contains(chosen.name)) {
                _ = stack.pop();
                continue;
            }
            const height = stack.items.len;
            for (chosen.deps) |name| {
                const j = local.get(name) orelse continue;
                if (scope.names.contains(name)) continue;
                if (visiting[j] or i == j) return error.DependencyCycle;
                try stack.append(self.a, j);
            }
            if (stack.items.len > height) {
                visiting[i] = true;
                continue;
            }
            const deps = try self.a.alloc(u32, chosen.deps.len);
            for (chosen.deps, deps) |name, *dep| {
                dep.* = scope.names.get(name) orelse visible(outer, name) orelse {
                    try scheduler.log.print("{s} needs unknown task {s}\n", .{ chosen.name, name });
                    return error.UnknownDependency;
                };
            }
            _ = stack.pop();
            try scope.names.put(self.a, chosen.name, try self.intern(chosen, deps, scope));
        }
        if (fragment.result) |name| {
            const result = scope.names.get(name) orelse visible(outer, name) orelse return error.UnknownDependency;
            for (task.expands) |output| if (!std.mem.eql(u8, output, "*")) try self.tasks.items[result].provides(output);
            try self.rejectCycle(chooser, result);
            try scheduler.redirect(self.tasks.items, chooser, result);
        } else {
            if (task.expands.len > 0) return error.NoDependencyOutput;
            scheduler.complete(chooser);
        }
        const chosen_ids = try self.a.alloc(u32, fragment.tasks.len);
        for (fragment.tasks, chosen_ids) |chosen, *id| {
            id.* = scope.names.get(chosen.name).?;
            try scheduler.activate(self.tasks.items, id.*);
        }
        try scheduler.emit(.{ .chosen = .{ .id = chooser, .result = scheduler.nodes[chooser].result, .tasks = chosen_ids } });
        try scheduler.succeed(chooser);
    }

    /// The names that another project's graph can see: its own archive and
    /// compiled plan, and what it may use. Nothing of the enclosing graphs is
    /// among them. `offer` is what the project's plan says of its prebuilt results.
    fn enter(self: *Graph, chooser: u32, workspace: Workspace, enclosing: *const Scope, offer: ?prebuilt.Offer) !*const Scope {
        if (offer) |offered| try offered.check(self.scheduler.log);
        const task = self.tasks.items[chooser];
        const scope = try self.a.create(Scope);
        scope.* = .{ .parent = null, .depth = enclosing.depth };
        const files = try self.dependency(chooser, workspace.files);
        try scope.names.put(self.a, project_files, files);
        try scope.names.put(self.a, project_plan, try self.dependency(chooser, workspace.plan));
        for (workspace.uses) |use| {
            if ((try scope.names.fetchPut(self.a, use.name, try self.dependency(chooser, use.task))) != null) return error.DuplicateTaskName;
        }
        const archive = self.tasks.items[files].fetch orelse return error.InvalidInput;
        if (workspace.directory.len > 0) try checkPath(workspace.directory);
        const project = try self.a.create(Project);
        project.* = .{
            .package = task.name,
            .url = archive.url,
            .directory = workspace.directory,
            .lock = try download.readLock(self.scheduler.io, self.a, try std.fs.path.join(self.a, &.{ self.scheduler.results[files].?.path, workspace.directory, download.lock_path })),
            .offer = offer,
        };
        scope.project = project;
        return scope;
    }

    fn dependency(self: *Graph, id: u32, name: []const u8) !u32 {
        for (self.tasks.items[id].deps, self.scheduler.nodes[id].deps) |dep, found| if (std.mem.eql(u8, dep, name)) return found;
        return error.UndeclaredDependency;
    }

    /// Makes a task that another project's plan chose read that project's files
    /// in place of the user's, and say whose it is.
    fn adopt(self: *Graph, chosen: Task, project: *const Project) !Task {
        const log = self.scheduler.log;
        for (chosen.name) |c| if (std.ascii.isControl(c)) return error.InvalidTaskName;
        var task = chosen;
        if (task.fetch) |*source| {
            source.unlock(project.lock);
            if (source.unlocked) {
                try log.print("the " ++ download.lock_path ++ " of {s} has no hash for {s}, which only that project can add\n", .{ project.url, source.url });
                return error.NotLocked;
            }
        }
        var deps: std.ArrayList([]const u8) = .empty;
        try deps.appendSlice(self.a, task.deps);
        try deps.append(self.a, project_files);
        if (task.action) |declared| {
            var action = declared;
            // Six installs a toolchain outside the sandbox, so another project
            // can only name one that Six carries.
            if (std.mem.findScalar(u8, action.toolchain, '\n') != null or ownLock(action.toolchain) == null) {
                try log.print("{s} comes from {s}, so its toolchain must be one that Six carries, not {s}\n", .{ project.package, project.url, std.mem.sliceTo(action.toolchain, '\n') });
                return error.ForeignToolchain;
            }
            const inputs = try self.a.dupe(Input, action.inputs);
            for (inputs) |*input| {
                const source = input.source orelse continue;
                if (input.producer != null or input.output != null) return error.InvalidInput;
                // Six's own platform is the same for every project.
                if (std.mem.eql(u8, source, platform_path)) continue;
                try checkPath(source);
                input.source = null;
                if (std.mem.eql(u8, source, configurer_path)) {
                    input.producer = project_plan;
                    input.output = std.fs.path.basename(configurer_path);
                    try deps.append(self.a, project_plan);
                } else {
                    input.producer = project_files;
                    // These files never change, so hiding their bytes gains nothing.
                    input.keep = null;
                    input.output = try std.mem.join(self.a, "/", if (project.directory.len > 0) &.{ "source", project.directory, source } else &.{ "source", source });
                }
            }
            action.inputs = inputs;
            task.action = action;
        }
        task.deps = deps.items;
        // What a nested project builds is its own.
        task.package = project.package;
        task.offer = project.offer;
        const from = try self.a.alloc([]const u8, 1 + chosen.from.len);
        from[0] = project.url;
        @memcpy(from[1..], chosen.from);
        task.from = from;
        return task;
    }

    fn intern(self: *Graph, task: Task, deps: []const u32, scope: *const Scope) !u32 {
        const id = try self.identity(task, deps);
        // A graph may repeat a task it can already see, whose origin was
        // checked there.
        const outer = visible(scope.parent.?, task.name);
        const repeated = if (outer) |known| self.known.get(id) == known else false;
        if (!repeated) try self.checkOrigins(task, scope);
        if (task.action) |action| for (action.inputs) |input| {
            // A digest skips hashing the file, so only Six itself may claim one.
            if (input.digest != null) return error.InvalidInput;
            if (input.producer != null) _ = try Plan.producerOf(self.tasks.items, deps, task, input);
        };
        const entry = try self.known.getOrPut(self.a, id);
        if (!entry.found_existing) {
            if (self.tasks.items.len >= max_tasks) return error.GraphTooLarge;
            const new: u32 = @intCast(self.tasks.items.len);
            entry.value_ptr.* = new;
            self.tasks.appendAssumeCapacity(task);
            self.scheduler.nodes[new].deps = deps;
            if (task.chooses) try self.scopes.put(self.a, new, scope);
        }
        // One name must not mean two tasks in nested scopes.
        if (outer) |known| if (known != entry.value_ptr.*) {
            try self.scheduler.log.print("{s} already names a different task\n", .{task.name});
            return error.DuplicateTaskName;
        };
        return entry.value_ptr.*;
    }

    fn checkOrigins(self: *Graph, task: Task, scope: *const Scope) !void {
        if (task.fetch) |source| for (scope.origins) |origin| {
            if (download.within(origin, source.url)) break;
        } else {
            try self.scheduler.log.print("{s} fetches from an undeclared origin: {s}\n", .{ task.name, source.url });
            return error.UndeclaredOrigin;
        };
        for (task.origins) |wanted| for (scope.origins) |origin| {
            if (std.mem.eql(u8, origin, wanted)) break;
        } else {
            try self.scheduler.log.print("{s} allows an undeclared origin: {s}\n", .{ task.name, wanted });
            return error.UndeclaredOrigin;
        };
    }

    /// The chooser waits for its result, which must not wait for the chooser,
    /// directly or through tasks from an enclosing graph.
    fn rejectCycle(self: *Graph, chooser: u32, result: u32) !void {
        const a = std.heap.page_allocator;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(a);
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(a);
        try stack.append(a, result);
        while (stack.pop()) |id| {
            if (id == chooser) return error.DependencyCycle;
            const node = self.scheduler.nodes[id];
            if (node.done or (try seen.getOrPut(a, id)).found_existing) continue;
            try stack.appendSlice(a, node.deps);
            if (node.result) |target| try stack.append(a, target);
        }
    }
};

/// A request may extend its plan between completions. Workers retain only
/// immutable task prefixes and completed inputs; graph rows stay on the coordinator.
pub const Scheduler = struct {
    /// What workers tell the coordinator, which alone sends events.
    const Message = union(enum) {
        finished: *Job,
        started: u32,
        /// The coordinator frees the text.
        output: struct { id: u32, text: []u8 },
        /// The same goes for this one.
        notice: []u8,
    };
    const Node = struct {
        deps: []const u32 = &.{},
        active: bool = false,
        done: bool = false,
        failure: ?anyerror = null,
        /// A failed task that this one needs, directly or not.
        blocker: ?u32 = null,
        remaining: usize = 0,
        consumers: std.ArrayList(usize) = .empty,
        /// The task whose outputs stand in for this one's, once chosen.
        result: ?u32 = null,
        /// Whether its absent files are on their way, and how many tasks' files
        /// it still waits for. `waiters` run once its own are here.
        coming: bool = false,
        waiting: usize = 0,
        waiters: std.ArrayList(u32) = .empty,
        /// Whether the cache server has no result for its key.
        missed: bool = false,
        /// Whether the server lost the files, so that the task runs after all.
        lost: bool = false,
        /// What `rank` found, until the graph changes.
        rank: ?u64 = null,
        /// What it adds to `Turns.left` until it is done.
        expects: u64 = 0,
        /// When a choosing task chose something that was still to build.
        chose: ?std.Io.Timestamp = null,
    };
    /// What an action made, for the cache server.
    const Made = struct { key: []const u8, outputs: []const Stored };
    /// A tool that ends has done its part, so what waits for it starts while its
    /// result is packed and sent. That takes a CPU for a large result, so few go
    /// at once. They have jobs of their own: an action that is ready takes any
    /// other, which would keep results from the cache server until few are left.
    const sent_at_once = 2;
    /// Tasks that share a limit. Downloads wait for the network and actions for
    /// the CPU, so neither takes the other's place.
    const Lane = struct { jobs: []Job, ready: std.ArrayList(usize) = .empty, head: usize = 0 };
    /// Which actions may use the CPU. One that waits for a cache lets another in.
    /// The most urgent action goes first.
    const Turns = struct {
        mutex: std.Io.Mutex = .init,
        freed: std.Io.Condition = .init,
        free: usize,
        /// How urgent each action is that waits for a turn.
        waiting: std.ArrayList(u64),
        /// The tools that run, other than choices.
        running: std.ArrayList(Tool),
        /// Set after a failure if nothing more may start.
        stopped: std.atomic.Value(bool) = .init(false),
        /// How many actions run at once.
        places: usize,
        /// How long the actions that have not finished took in earlier builds,
        /// in milliseconds.
        left: std.atomic.Value(u64) = .init(0),
        cpus: ?Cpus,

        /// The CPUs that Six may use, and those of them that are not on the core
        /// that is set aside.
        const Cpus = struct { every: std.os.linux.cpu_set_t, beside: std.os.linux.cpu_set_t };

        /// The CPUs of one core share its speed, whatever the priority of what
        /// runs on them. Where a core has several, this sets one such core aside,
        /// if that leaves more than one CPU. A tool can keep to one CPU itself,
        /// and no such tool then looks like one that Six keeps off the core.
        fn cores(io: std.Io) ?Cpus {
            if (windows) return null;
            const linux = std.os.linux;
            var every: linux.cpu_set_t = undefined;
            if (linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &every)) != .SUCCESS) return null;
            for (0..@bitSizeOf(linux.cpu_set_t)) |cpu| {
                if (every[cpu / @bitSizeOf(usize)] >> @intCast(cpu % @bitSizeOf(usize)) & 1 == 0) continue;
                var path: [80]u8 = undefined;
                var text: [256]u8 = undefined;
                const name = std.fmt.bufPrint(&path, "/sys/devices/system/cpu/cpu{d}/topology/thread_siblings_list", .{cpu}) catch unreachable;
                const listed = std.Io.Dir.cwd().readFile(io, name, &text) catch return null;
                var beside = every;
                var shared: usize = 0;
                var ranges = std.mem.tokenizeAny(u8, listed, ",\n");
                while (ranges.next()) |range| {
                    const dash = std.mem.indexOfScalar(u8, range, '-') orelse range.len;
                    const first = std.fmt.parseInt(usize, range[0..dash], 10) catch return null;
                    const last = if (dash == range.len) first else std.fmt.parseInt(usize, range[dash + 1 ..], 10) catch return null;
                    if (last >= @bitSizeOf(linux.cpu_set_t)) return null;
                    for (first..last + 1) |one| {
                        const bit = @as(usize, 1) << @intCast(one % @bitSizeOf(usize));
                        if (every[one / @bitSizeOf(usize)] & bit != 0) shared += 1;
                        beside[one / @bitSizeOf(usize)] &= ~bit;
                    }
                }
                if (shared < 2) continue;
                return if (linux.CPU_COUNT(beside) < 2) null else .{ .every = every, .beside = beside };
            }
            return null;
        }

        /// Moves every thread of a tool, and of what it started, from one set of
        /// CPUs to another. A thread that chose its own CPUs keeps them, and one
        /// that starts meanwhile can keep those it had, so every call repeats this.
        fn move(io: std.Io, group: std.posix.pid_t, from: *const std.os.linux.cpu_set_t, to: *const std.os.linux.cpu_set_t) void {
            const linux = std.os.linux;
            var pids: [256]std.posix.pid_t = undefined;
            pids[0] = group;
            var count: usize = 1;
            var at: usize = 0;
            while (at < count) : (at += 1) {
                var path: [64]u8 = undefined;
                const place = std.fmt.bufPrint(&path, "/proc/{d}/task", .{pids[at]}) catch unreachable;
                var threads = std.Io.Dir.openDirAbsolute(io, place, .{ .iterate = true }) catch continue;
                defer threads.close(io);
                var it = threads.iterate();
                while (it.next(io) catch null) |thread| {
                    const id = std.fmt.parseInt(linux.pid_t, thread.name, 10) catch continue;
                    var has: linux.cpu_set_t = undefined;
                    if (linux.errno(linux.sched_getaffinity(id, @sizeOf(linux.cpu_set_t), &has)) != .SUCCESS) continue;
                    if (std.mem.eql(usize, &has, from)) linux.sched_setaffinity(id, to) catch {};
                    var name: [32]u8 = undefined;
                    var text: [16 * 1024]u8 = undefined;
                    const children = threads.readFile(io, std.fmt.bufPrint(&name, "{s}/children", .{thread.name}) catch continue, &text) catch continue;
                    var each = std.mem.tokenizeScalar(u8, children, ' ');
                    while (each.next()) |child| {
                        if (count == pids.len) break;
                        pids[count] = std.fmt.parseInt(std.posix.pid_t, child, 10) catch continue;
                        count += 1;
                    }
                }
            }
        }

        fn top(ranks: []const u64) u64 {
            var best: u64 = 0;
            for (ranks) |one| best = @max(best, one);
            return best;
        }

        fn remove(ranks: *std.ArrayList(u64), one: u64) void {
            _ = ranks.swapRemove(std.mem.findScalar(u64, ranks.items, one).?);
        }

        /// Frees turns for the actions that wait.
        fn give(turns: *Turns, io: std.Io, count: usize) void {
            turns.mutex.lockUncancelable(io);
            turns.free += count;
            turns.mutex.unlock(io);
            turns.freed.broadcast(io);
        }

        /// How urgent the most urgent action is that waits for a turn.
        fn sought(turns: *Turns, io: std.Io) u64 {
            turns.mutex.lockUncancelable(io);
            defer turns.mutex.unlock(io);
            return top(turns.waiting.items);
        }

        /// A tool, in a process group of its own, and its action's rank.
        const Tool = struct { chain: u64, group: std.posix.pid_t, yields: bool };

        /// The tool that the rest of the build waits for longest keeps the CPU,
        /// and the others take what it leaves. Nobody without privileges can
        /// give a tool the CPU back, so a tool that yields does so until it ends.
        fn began(turns: *Turns, io: std.Io, chain: u64, group: std.posix.pid_t) void {
            turns.mutex.lockUncancelable(io);
            defer turns.mutex.unlock(io);
            var yields = false;
            for (turns.running.items) |*other| {
                if (other.chain > chain) yields = true else if (other.chain < chain) other.yields = true;
            }
            turns.running.appendAssumeCapacity(.{ .chain = chain, .group = group, .yields = yields });
            turns.settle(io);
        }

        fn ended(turns: *Turns, io: std.Io, group: std.posix.pid_t) void {
            turns.mutex.lockUncancelable(io);
            defer turns.mutex.unlock(io);
            for (turns.running.items, 0..) |tool, at| if (tool.group == group) {
                _ = turns.running.swapRemove(at);
                break;
            };
            turns.settle(io);
        }

        fn again(turns: *Turns, io: std.Io) void {
            turns.mutex.lockUncancelable(io);
            defer turns.mutex.unlock(io);
            turns.settle(io);
        }

        /// Lowers the priority of every thread of the tools that yield, and so
        /// of what those start. A process or thread that was only starting
        /// during an earlier call kept its priority, so every call repeats
        /// this for all of them. A tool that left its group runs as it used to.
        ///
        /// A lower priority does not keep a tool off the other CPU of the core
        /// that the longest chain's tool runs on, where it takes about a third of
        /// that tool's speed. So the others also keep off one core, which costs
        /// them a CPU. That pays while the build waits for the chain and not for
        /// its CPUs: while the chain takes longer than all the work that is left
        /// would, shared out among the places. Once it does not, or a tool's own
        /// chain is the longest, it has every CPU again.
        fn settle(turns: *Turns, io: std.Io) void {
            if (windows) return;
            const PRIO_PGRP = 1;
            var longest: u64 = 0;
            for (turns.running.items) |tool| longest = @max(longest, tool.chain);
            const waits = longest *| turns.places >= turns.left.load(.monotonic);
            for (turns.running.items) |tool| {
                if (tool.yields) _ = std.os.linux.syscall3(.setpriority, PRIO_PGRP, @intCast(tool.group), 10);
                const cpus = turns.cpus orelse continue;
                if (waits and tool.chain < longest) move(io, tool.group, &cpus.every, &cpus.beside) else move(io, tool.group, &cpus.beside, &cpus.every);
            }
        }
    };
    io: std.Io,
    allocator: std.mem.Allocator,
    log: *std.Io.Writer,
    report: ?Report = null,
    times: times.Times,
    /// How the job that `next` returned went.
    latest: struct { cached: bool = false, duration_ms: u64 = 0, bytes: ?u64 = null } = .{},
    stats: *Stats,
    workers: std.Io.Select(Message),
    results: []?Built,
    nodes: []Node,
    ready: std.ArrayList(usize),
    head: usize = 0,
    jobs: []Job,
    actions: Lane,
    downloads: Lane,
    turns: Turns,
    /// Turns of tools that something waited for. The most urgent action that can
    /// start gets one before any other action can take it.
    spare: usize = 0,
    /// What actions made that the cache server has yet to get, oldest first, and
    /// the jobs that send it.
    made: std.ArrayList(Made) = .empty,
    sent: usize = 0,
    senders: []Job,
    batches: std.ArrayList(*download.Batch) = .empty,
    /// The place in `downloads.ready` of the last batch's first item.
    batch_start: usize = 0,
    running: usize = 0,
    fail_fast: bool,
    failed: bool = false,
    /// Whether a task has more consumers than when `rank` last looked.
    stale: bool = false,
    /// Whether files that a cache holds come only once something reads them.
    /// Others rely on what these builds leave in the store.
    lazy: bool,

    pub fn init(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, stats: *Stats, capacity: usize, options: Options) !Scheduler {
        const results = try a.alloc(?Built, capacity);
        @memset(results, null);
        const nodes = try a.alloc(Node, capacity);
        @memset(nodes, .{});
        const actions = @min(capacity, options.jobs + if (prebuilt.server.len > 0) options.downloads else 0);
        const downloads = @min(capacity, options.downloads);
        const jobs = try a.alloc(Job, actions + downloads + sent_at_once);
        @memset(jobs, .{});
        return .{
            .io = io,
            .allocator = a,
            .log = log,
            .stats = stats,
            .times = try .load(io, a),
            .fail_fast = options.fail_fast,
            .lazy = prebuilt.server.len > 0 and !options.remote and !options.locking and options.snapshot == null,
            .results = results,
            .nodes = nodes,
            // A choosing task is ready twice: to choose, then to take its result.
            .ready = try .initCapacity(a, capacity * 2),
            .jobs = jobs,
            .actions = .{ .jobs = jobs[0..actions] },
            .downloads = .{ .jobs = jobs[actions..][0..downloads] },
            .senders = jobs[actions + downloads ..],
            .turns = .{ .free = options.jobs, .places = options.jobs, .cpus = Turns.cores(io), .waiting = try .initCapacity(a, jobs.len), .running = try .initCapacity(a, jobs.len) },
            .workers = .init(io, try a.alloc(Message, jobs.len)),
        };
    }

    pub fn deinit(self: *Scheduler) void {
        while (self.running != 0) switch (self.workers.await() catch unreachable) {
            .finished => self.running -= 1,
            .started => {},
            .output => |output| message_allocator.free(output.text),
            .notice => |text| message_allocator.free(text),
        };
        self.workers.group.await(self.io) catch unreachable;
        for (self.batches.items) |batch| batch.deinit(self.io);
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
            self.stale = true;
            node.remaining += 1;
            if (node.blocker == null) node.blocker = if (child.failure != null) @intCast(dep) else child.blocker;
        }
        if (node.remaining == 0) self.ready.appendAssumeCapacity(i);
        const w = self.log;
        const task = tasks[i];
        if (task.action != null) {
            node.expects = self.times.expected(task.name) orelse 500;
            _ = self.turns.left.fetchAdd(node.expects, .monotonic);
        }
        try w.print("  {s} [{s}:{s}] host={s}", .{
            task.name, task.group, if (task.fetch != null) "fetch" else if (task.action != null) "action" else "aggregate", task.host,
        });
        if (task.deps.len > 0) {
            try w.writeAll(" after ");
            for (task.deps, 0..) |dep, j| {
                if (j > 0) try w.writeAll(", ");
                try w.writeAll(dep);
            }
        }
        try w.writeAll("\n");
        const id: u32 = @intCast(i);
        const kind: events.Kind = if (task.chooses) .choose else if (task.fetch != null) .fetch else if (task.action != null) .action else .group;
        try self.emit(.{ .task = .{
            .id = id,
            .name = task.name,
            .kind = kind,
            .deps = node.deps,
            .expected_ms = if (task.action != null) self.times.expected(task.name) else null,
            .quiet = if (task.quiet or task.package != null) true else null,
        } });
        if (node.blocker) |failure| try self.emit(.{ .skipped = .{ .id = id, .needs = failure } });
    }

    fn emit(self: *Scheduler, event: events.Event) !void {
        if (self.report) |r| try r.sink.emit(event);
    }

    /// Reports the job that `next` returned, once its choice, if any, is made.
    fn succeed(self: *Scheduler, i: usize) !void {
        const r = self.report orelse return;
        const made = self.results[i].?;
        var outputs: std.ArrayList(events.Output) = .empty;
        if (made.digest != null) try outputs.append(self.allocator, .{ .name = "source", .path = made.path });
        for (made.outputs) |output| try outputs.append(self.allocator, .{ .name = output.name, .path = try output.path(self.allocator) });
        if (made.absent) outputs.clearRetainingCapacity();
        try r.sink.emit(if (self.latest.cached) .{ .cached = .{ .id = @intCast(i), .outputs = outputs.items } } else .{ .finished = .{
            .id = @intCast(i),
            .duration_ms = self.latest.duration_ms,
            .bytes = self.latest.bytes,
            .outputs = outputs.items,
        } });
    }

    /// Adds the tasks that task `i` stands for: itself, or those that an
    /// aggregate names. `choices` also follows what it chose.
    fn leaves(self: *Scheduler, tasks: []const Task, i: u32, choices: bool, found: *std.AutoArrayHashMapUnmanaged(u32, void)) !void {
        if (self.nodes[i].result) |result| {
            if (choices) return self.leaves(tasks, result, choices, found);
        } else if (tasks[i].action == null and tasks[i].fetch == null) {
            // The parts of a CI job have only numbers for names.
            if (!choices) for (self.nodes[i].deps) |dep| if (isPart(tasks, tasks[dep])) return found.put(self.allocator, i, {});
            for (self.nodes[i].deps) |dep| try self.leaves(tasks, dep, choices, found);
            return;
        }
        try found.put(self.allocator, i, {});
    }

    /// Says which tasks CI reports for a group.
    fn sendChecks(self: *Scheduler, tasks: []const Task, group: []const u8) !void {
        if (self.report == null) return;
        var sent: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for (tasks, 0..) |task, i| {
            if (std.mem.eql(u8, task.group, group) and !isPart(tasks, task)) try self.sendCheck(tasks, @intCast(i), group, &sent);
        }
    }

    fn sendCheck(self: *Scheduler, tasks: []const Task, i: u32, group: []const u8, sent: *std.AutoArrayHashMapUnmanaged(u32, void)) !void {
        if ((try sent.getOrPut(self.allocator, i)).found_existing) return;
        const task = tasks[i];
        const job = isJob(tasks, task);
        if (!job and task.action == null and task.fetch == null) {
            for (self.nodes[i].deps) |dep| try self.sendCheck(tasks, dep, group, sent);
        } else try self.emit(.{ .check = .{ .id = i, .group = if (job) task.group else group } });
    }

    fn outcome(self: *Scheduler, tasks: []const Task, planned: usize, group: []const u8) !Outcome {
        var found: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        for (tasks[0..planned], 0..) |task, i| {
            if (std.mem.eql(u8, task.group, group) and !isPart(tasks[0..planned], task)) try self.leaves(tasks, @intCast(i), false, &found);
        }
        const all = try self.allocator.alloc(events.Result, found.count());
        var outputs: std.ArrayList(Named) = .empty;
        for (all, found.keys()) |*result, id| {
            var parts: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
            try self.leaves(tasks, id, true, &parts);
            result.* = .{ .id = id, .parts = parts.keys() };
            var owner = id;
            while (tasks[owner].expands.len > 0 and std.mem.eql(u8, tasks[owner].expands[0], "*")) owner = self.nodes[owner].result orelse break;
            for (parts.keys()) |part| for (self.results[part].?.outputs) |output| {
                // A chosen result can make more than its chooser declares.
                const declared = !tasks[owner].chooses or for (tasks[owner].expands) |name| {
                    if (Task.holds(output.name, name)) break true;
                } else false;
                if (declared) try outputs.append(self.allocator, .{ .task = tasks[id].name, .output = output });
            };
        }
        return .{ .results = all, .outputs = outputs.items };
    }

    /// Completes a finished choosing task once `result` does.
    fn redirect(self: *Scheduler, tasks: []const Task, i: u32, result: u32) !void {
        const node = &self.nodes[i];
        node.result = result;
        self.stale = true;
        try self.log.print("{s} chose {s}\n", .{ tasks[i].name, tasks[result].name });
        try self.activate(tasks, result);
        const target = &self.nodes[result];
        if (target.done) return self.ready.appendAssumeCapacity(i);
        try target.consumers.append(self.allocator, i);
        node.chose = .now(self.io, .awake);
        node.remaining = 1;
        node.blocker = if (target.failure != null) result else target.blocker;
        if (node.blocker) |failure| try self.skip(i, failure);
    }

    /// Takes a task's own work off what is left.
    fn worked(self: *Scheduler, i: usize) void {
        _ = self.turns.left.fetchSub(self.nodes[i].expects, .monotonic);
        self.nodes[i].expects = 0;
    }

    fn complete(self: *Scheduler, i: usize) void {
        self.nodes[i].done = true;
        self.worked(i);
        for (self.nodes[i].consumers.items) |consumer| {
            const node = &self.nodes[consumer];
            node.remaining -= 1;
            if (node.remaining == 0) self.ready.appendAssumeCapacity(consumer);
        }
    }

    /// Starts one curl process for all downloads that wait, once those of the last
    /// batch have slots. A slot then takes over each file. curl goes through them
    /// in the same order, so it stays about as far as the slots.
    fn shareDownloads(self: *Scheduler, tasks: []const Task) !void {
        const lane = &self.downloads;
        const waiting = lane.ready.items[lane.head..];
        if (waiting.len < 2) return;
        if (self.batches.getLastOrNull()) |last| if (lane.head < self.batch_start + last.items.len) return;
        const items = try self.allocator.alloc(download.Batch.Item, waiting.len);
        for (items, waiting) |*item, i| item.* = .{ .source = tasks[i].fetch.? };
        const batch = try self.allocator.create(download.Batch);
        batch.* = .{ .items = items, .locking = lane.jobs[0].locking };
        try self.batches.ensureUnusedCapacity(self.allocator, 1);
        try batch.start(self.io, lane.jobs.len);
        self.batches.appendAssumeCapacity(batch);
        self.batch_start = lane.head;
    }

    /// The part of the last batch that is for a place in `downloads.ready`.
    fn sharedItem(self: *Scheduler, place: usize) ?*download.Batch.Item {
        const batch = self.batches.getLastOrNull() orelse return null;
        return if (place - self.batch_start < batch.items.len) &batch.items[place - self.batch_start] else null;
    }

    /// How long the build still takes once `i` starts, if nothing held it up
    /// after that: its own time in earlier builds, and the longest chain of the
    /// tasks that wait for it. What has never run counts as half a second. A
    /// choice hides what it leads to until it is made, so until then it counts
    /// as long as what it chose took in earlier builds.
    fn rank(self: *Scheduler, tasks: []const Task, i: usize) u64 {
        const node = &self.nodes[i];
        if (node.rank) |known| return known;
        var after: u64 = 0;
        for (node.consumers.items) |consumer| after = @max(after, self.rank(tasks, consumer));
        var buffer: [1024]u8 = undefined;
        if (tasks[i].chooses and node.result == null) {
            if (std.fmt.bufPrint(&buffer, led_to, .{tasks[i].name})) |key| after += self.times.expected(key) orelse 0 else |_| {}
        }
        const own: u64 = if (tasks[i].action == null) 0 else self.times.expected(tasks[i].name) orelse 500;
        node.rank = own + after;
        return own + after;
    }

    /// The order in which actions get a place and the CPU. Nobody knows what
    /// follows a choice, and it is quick, so it comes before the rest.
    fn urgency(self: *Scheduler, tasks: []const Task, i: usize) u64 {
        if (tasks[i].chooses and self.nodes[i].result == null) return std.math.maxInt(u64);
        return self.rank(tasks, i);
    }

    /// Where `times` keeps how long the build worked on what a choosing task chose.
    const led_to = "{s} led to";

    fn enqueue(self: *Scheduler, tasks: []const Task, i: usize) !void {
        try (if (tasks[i].fetch != null) &self.downloads else &self.actions).ready.append(self.allocator, i);
    }

    /// Completes a download without its file, which its pin names. Returns
    /// whether it could.
    fn postpone(self: *Scheduler, tasks: []const Task, i: usize) !bool {
        const source = tasks[i].fetch orelse return false;
        if (!self.lazy or source.unlocked) return false;
        self.results[i] = .{
            .path = source.sourcePath(self.allocator) catch return false,
            .digest = source.identity(self.allocator) catch return false,
            .absent = true,
        };
        self.stats.hits += 1;
        self.latest = .{ .cached = true };
        self.complete(i);
        try self.succeed(i);
        return true;
    }

    /// The task whose files `i` stands for.
    fn origin(self: *Scheduler, i: u32) u32 {
        var at = i;
        while (self.nodes[at].result) |result| at = result;
        return at;
    }

    /// Fetches a finished task's files, unless they are here or on their way.
    fn bring(self: *Scheduler, tasks: []const Task, i: u32) !void {
        const node = &self.nodes[i];
        if (node.coming or node.failure != null or !(self.results[i] orelse return).absent) return;
        node.coming = true;
        try self.enqueue(tasks, i);
    }

    /// Runs `i` again once the files of `missing` are here.
    fn await(self: *Scheduler, tasks: []const Task, i: u32, missing: []const u32) !void {
        const node = &self.nodes[i];
        for (missing) |dep| {
            const from = self.origin(dep);
            self.results[dep] = self.results[from];
            if (self.nodes[from].failure != null) return self.block(i, from);
            if (self.nodes[from].blocker) |failure| return self.block(i, failure);
            if (!self.results[from].?.absent) continue;
            try self.bring(tasks, from);
            try self.nodes[from].waiters.append(self.allocator, i);
            node.waiting += 1;
        }
        if (node.waiting == 0) try self.enqueue(tasks, i);
    }

    /// Marks `i` as one that cannot run, because `failure` did not give its files.
    fn block(self: *Scheduler, i: u32, failure: u32) std.Io.Writer.Error!void {
        const node = &self.nodes[i];
        if (node.blocker != null) return;
        node.blocker = failure;
        try self.emit(.{ .skipped = .{ .id = i, .needs = failure } });
        try self.skip(i, failure);
    }

    /// Takes the files of a task that had finished without them.
    fn arrive(self: *Scheduler, tasks: []const Task, i: u32, changed: bool) !void {
        const node = &self.nodes[i];
        node.coming = false;
        node.lost = false;
        for (node.waiters.items) |waiter| {
            const other = &self.nodes[waiter];
            for (other.deps) |dep| if (self.origin(dep) == i) {
                self.results[dep] = self.results[i];
            };
            // Its key has changed too.
            if (changed) other.missed = false;
            other.waiting -= 1;
            if (other.waiting == 0 and other.blocker == null) try self.enqueue(tasks, waiter);
        }
        node.waiters.clearRetainingCapacity();
        try self.succeed(i);
    }

    pub fn next(self: *Scheduler, tasks: []const Task) !?usize {
        try self.log.flush();
        while (true) {
            while (self.head < self.ready.items.len) {
                const i = self.ready.items[self.head];
                self.head += 1;
                if (self.nodes[i].result) |result| {
                    self.results[i] = self.results[result];
                    // Less is what a cache held, which says nothing of the next build.
                    if (self.nodes[i].chose) |chose| {
                        const ms: u64 = @intCast(chose.durationTo(.now(self.io, .awake)).toMilliseconds());
                        if (ms >= 500) try self.times.add(try std.fmt.allocPrint(self.allocator, led_to, .{tasks[i].name}), ms);
                    }
                }
                if ((tasks[i].action == null and tasks[i].fetch == null) or self.nodes[i].result != null)
                    self.complete(i)
                else if (!try self.postpone(tasks, i))
                    try self.enqueue(tasks, i);
            }
            if (!(self.failed and self.fail_fast)) for ([_]*Lane{ &self.actions, &self.downloads }) |lane| {
                while (lane.head < lane.ready.items.len) {
                    const job = for (lane.jobs) |*slot| {
                        if (!slot.busy) break slot;
                    } else break;
                    if (lane == &self.downloads) try self.shareDownloads(tasks) else {
                        if (self.stale) for (self.nodes[0..tasks.len]) |*node| {
                            node.rank = null;
                        };
                        self.stale = false;
                        const waiting = lane.ready.items[lane.head..];
                        var best: usize = 0;
                        for (waiting, 0..) |candidate, at| {
                            if (self.urgency(tasks, candidate) > self.urgency(tasks, waiting[best])) best = at;
                        }
                        std.mem.swap(usize, &waiting[0], &waiting[best]);
                        job.urgency = self.urgency(tasks, waiting[0]);
                        job.rank = self.rank(tasks, waiting[0]);
                        job.waited_for = job.rank > self.nodes[waiting[0]].expects;
                        // One that only fetches files runs no tool.
                        const fetches = self.nodes[waiting[0]].coming and !self.nodes[waiting[0]].lost;
                        job.heir = self.spare > 0 and !fetches and job.urgency >= self.turns.sought(self.io);
                        if (job.heir) {
                            job.has_turn = true;
                            self.spare -= 1;
                        }
                    }
                    const i = lane.ready.items[lane.head];
                    job.shared = if (lane == &self.downloads) self.sharedItem(lane.head) else null;
                    lane.head += 1;
                    job.index = i;
                    const node = &self.nodes[i];
                    job.missed = node.missed;
                    job.brings = if (node.coming and !node.lost) self.results[i] else null;
                    // Its own copy, as a lost result can change while it runs.
                    const built = try job.arena.allocator().alloc(?Built, node.deps.len);
                    for (node.deps, built) |dep, *copy| copy.* = self.results[dep];
                    try self.workers.concurrent(.finished, Job.run, .{ job, self.io, tasks, node.deps, built });
                    job.busy = true;
                    self.running += 1;
                }
            };
            if (self.spare > 0) self.turns.give(self.io, self.spare);
            self.spare = 0;
            // A failed build still sends what it made.
            while (self.sent < self.made.items.len) {
                const job = for (self.senders) |*slot| {
                    if (!slot.busy) break slot;
                } else break;
                job.sending = self.made.items[self.sent];
                self.sent += 1;
                try self.workers.concurrent(.finished, Job.run, .{ job, self.io, tasks, &.{}, &.{} });
                job.busy = true;
                self.running += 1;
            }
            if (self.running == 0) return null;
            switch (try self.workers.await()) {
                // A failed task completes nothing, so wait for another.
                .finished => |job| if (try self.finish(tasks, job)) |i| return i,
                .started => |id| try self.emit(.{ .started = .{ .id = id } }),
                .output => |output| {
                    defer message_allocator.free(output.text);
                    try self.emit(.{ .output = .{ .id = output.id, .text = output.text } });
                },
                .notice => |text| {
                    defer message_allocator.free(text);
                    if (self.report != null) try self.emit(.{ .notice = .{ .text = text } }) else {
                        try self.log.writeAll(text);
                        try self.log.flush();
                    }
                },
            }
        }
    }

    /// Records that a task failed. Tasks that need it never become ready.
    fn fail(self: *Scheduler, tasks: []const Task, i: usize, err: anyerror, logs: []const []const u8) !void {
        self.failed = true;
        self.nodes[i].failure = err;
        if (self.report) |r| {
            const detail = try events.clean(self.allocator, r.detail.written());
            defer self.allocator.free(detail);
            try r.sink.emit(.{ .finished = .{
                .id = @intCast(i),
                .duration_ms = self.latest.duration_ms,
                .@"error" = @errorName(err),
                .detail = detail,
                .logs = logs,
            } });
        }
        try self.skip(i, @intCast(i));
        try self.log.print("{s} failed: {s}\n", .{ tasks[i].name, @errorName(err) });
    }

    /// Marks what waits for `i`, which `failure` keeps from finishing.
    fn skip(self: *Scheduler, i: usize, failure: u32) std.Io.Writer.Error!void {
        for (self.nodes[i].waiters.items) |waiter| try self.block(waiter, failure);
        // Its other consumers went on without its files.
        if (self.nodes[i].done) return;
        for (self.nodes[i].consumers.items) |consumer| {
            const node = &self.nodes[consumer];
            if (node.blocker != null) continue;
            node.blocker = failure;
            // A task with a result has already finished.
            if (node.result == null) try self.emit(.{ .skipped = .{ .id = @intCast(consumer), .needs = failure } });
            try self.skip(consumer, failure);
        }
    }

    /// Lists the failed tasks, then those that never ran because of them.
    fn logFailures(self: *Scheduler, tasks: []const Task) !void {
        const out = self.log;
        for (self.nodes[0..tasks.len], tasks) |node, task| {
            if (node.failure) |err| try out.print("failed {s}: {s}\n", .{ std.mem.trimStart(u8, task.name, "/"), @errorName(err) });
        }
        var unstarted: usize = 0;
        for (self.nodes[0..tasks.len], tasks) |node, task| {
            // A group does no work, and a task with a result has already chosen it.
            if (!node.active or node.done or node.failure != null or node.result != null) continue;
            if (task.action == null and task.fetch == null) continue;
            if (node.blocker) |failure| {
                try out.print("skipped {s}: needs {s}\n", .{ std.mem.trimStart(u8, task.name, "/"), std.mem.trimStart(u8, tasks[failure].name, "/") });
            } else unstarted += 1;
        }
        if (unstarted > 0) try out.print("{d} more did not start\n", .{unstarted});
    }

    fn finish(self: *Scheduler, tasks: []const Task, job: *Job) !?usize {
        self.running -= 1;
        job.busy = false;
        defer _ = job.arena.reset(.free_all);
        if (job.sending != null) {
            job.sending = null;
            try self.log.writeAll(job.output.written());
            return null;
        }
        if (job.has_turn) {
            job.has_turn = false;
            self.spare += 1;
        }
        const i: u32 = @intCast(job.index);
        const node = &self.nodes[i];
        if (job.result) |_| {} else |err| if (err == error.FilesNeeded) {
            node.missed = job.missed;
            try self.log.writeAll(job.output.written());
            try self.await(tasks, i, job.missing.items);
            return null;
        } else if (err == error.ResultLost) {
            // Whatever `i` needs comes first, as for any other task that runs.
            try self.log.writeAll(job.output.written());
            try self.log.print("the cache server no longer has {s}, so Six runs it\n", .{tasks[i].name});
            node.lost = true;
            node.missed = true;
            try self.enqueue(tasks, i);
            return null;
        }
        // One without its files has counted as cached.
        if (!node.coming) self.stats.hits += job.stats.hits else self.stats.hits -= job.stats.misses;
        self.stats.misses += job.stats.misses;
        self.latest = .{ .cached = job.stats.misses == 0, .duration_ms = job.duration_ms, .bytes = job.bytes };
        if (self.report) |r| r.detail.clearRetainingCapacity();
        try self.log.writeAll(job.output.written());
        try self.log.flush();
        const built = job.result catch |err| {
            if (err == error.NotStarted) return null;
            try self.fail(tasks, job.index, err, job.logs);
            return null;
        };
        const task = tasks[job.index];
        if (task.action != null and job.begun != null) try self.times.add(task.name, job.duration_ms);
        const before = self.results[i];
        // The job's arena goes with the job.
        const outputs = try self.allocator.alloc(Stored, built.outputs.len);
        for (built.outputs, outputs) |output, *copy| copy.* = .{
            .name = try self.allocator.dupe(u8, output.name),
            .entry = try self.allocator.dupe(u8, output.entry),
            .tree = if (output.tree) |digest| try self.allocator.dupe(u8, digest) else null,
        };
        self.results[job.index] = .{
            .outputs = outputs,
            .path = try self.allocator.dupe(u8, built.path),
            .digest = if (built.digest) |digest| try self.allocator.dupe(u8, digest) else null,
            .key = try self.allocator.dupe(u8, built.key),
            .absent = built.absent,
        };
        if (job.sends) try self.made.append(self.allocator, .{ .key = self.results[job.index].?.key, .outputs = outputs });
        if (node.coming) {
            const changed = for (before.?.outputs, outputs) |old, new| {
                if (!std.mem.eql(u8, old.entry, new.entry)) break true;
            } else false;
            // A task that ran after all can have its result elsewhere again.
            if (built.absent) {
                node.lost = false;
                try self.enqueue(tasks, i);
            } else try self.arrive(tasks, i, changed);
            return null;
        }
        // A choosing task stays incomplete until its chosen result is built.
        if (!task.chooses) {
            self.complete(job.index);
            try self.succeed(job.index);
        } else self.worked(job.index);
        return job.index;
    }
};

/// For text that one thread allocates and another frees.
const message_allocator = std.heap.smp_allocator;

/// Follows what a tool appends to a file while it runs.
const Tail = struct {
    path: []const u8,
    file: std.Io.File,
    offset: u64 = 0,
    /// The start of a line whose end is still to come.
    held: std.ArrayList(u8),

    fn read(self: *Tail, io: std.Io, job: *Job, last: bool) !void {
        while (true) {
            const n = try self.file.readPositionalAll(io, self.held.unusedCapacitySlice(), self.offset);
            self.offset += n;
            self.held.items.len += n;
            const text = self.held.items;
            const full = text.len == self.held.capacity;
            const newline = if (std.mem.findScalarLast(u8, text, '\n')) |at| at + 1 else null;
            const end = if (last and !full) text.len else newline orelse if (full) text.len else 0;
            if (end > 0) try job.say(io, text[0..end]);
            self.held.replaceRangeAssumeCapacity(0, end, "");
            if (!full) return;
        }
    }

    /// Writes the last MiB, and where the rest is if there is more.
    fn writeEnd(self: Tail, io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer) !void {
        const size = try self.file.length(io);
        const start = size -| 1024 * 1024;
        const bytes = try a.alloc(u8, @intCast(size - start));
        const text = bytes[0..try self.file.readPositionalAll(io, bytes, start)];
        if (start == 0) return log.writeAll(text);
        // Leave out the line that `start` cuts, unless there is no other.
        const line = if (std.mem.findScalar(u8, text, '\n')) |at| at + 1 else 0;
        const shown = if (line < text.len) text[line..] else text;
        try log.writeAll(shown);
        if (!std.mem.endsWith(u8, shown, "\n")) try log.writeAll("\n");
        try log.print("(above is only the end of {s}, which has {d} bytes)\n", .{ self.path, size });
    }

    fn follow(tails: []Tail, io: std.Io, job: *Job) void {
        while (true) {
            std.Io.sleep(io, .fromMilliseconds(100), .awake) catch return;
            for (tails) |*tail| tail.read(io, job, false) catch return;
        }
    }
};

pub const Job = struct {
    busy: bool = false,
    index: usize = undefined,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    stats: Stats = .{},
    output: std.Io.Writer.Allocating = undefined,
    result: anyerror!Built = undefined,
    locking: bool = false,
    /// What the build is of.
    group: []const u8 = "",
    /// For a download, the request that a batch makes for it.
    shared: ?*download.Batch.Item = null,
    /// Set if anyone wants events.
    messages: ?*std.Io.Queue(Scheduler.Message) = null,
    /// Takes what the user must see at once, with events or without.
    notices: *std.Io.Queue(Scheduler.Message) = undefined,
    prebuilt: *prebuilt.Session = undefined,
    turns: *Scheduler.Turns = undefined,
    has_turn: bool = false,
    /// As in the scheduler.
    urgency: u64 = 0,
    rank: u64 = 0,
    /// Whether an action waits for this one.
    waited_for: bool = false,
    /// Whether it got its turn from a tool that ended, without waiting for one.
    heir: bool = false,
    /// Whether the cache server should get what the action made.
    sends: bool = false,
    /// What this job sends to the cache server, if that is all it does.
    sending: ?Scheduler.Made = null,
    fail_fast: bool = false,
    resumes: bool = false,
    /// As in the scheduler.
    lazy: bool = false,
    /// For a finished task, its result, whose files this job fetches.
    brings: ?Built = null,
    /// Tasks whose files the action needs first.
    missing: std.ArrayList(u32) = .empty,
    /// Whether the cache server has no result for the action.
    missed: bool = false,
    begun: ?std.Io.Timestamp = null,
    duration_ms: u64 = 0,
    bytes: ?u64 = null,
    logs: []const []const u8 = &.{},

    /// The task's tool or download starts.
    pub fn start(job: *Job, io: std.Io) void {
        job.begun = .now(io, .awake);
        job.stats.misses += 1;
        if (job.messages) |queue| queue.putOneUncancelable(io, .{ .started = @intCast(job.index) }) catch {};
    }

    /// Waits until this action may use the CPU.
    fn takeTurn(job: *Job, io: std.Io) error{NotStarted}!void {
        const turns = job.turns;
        if (job.has_turn) return if (turns.stopped.load(.acquire)) error.NotStarted else {};
        turns.mutex.lockUncancelable(io);
        defer turns.mutex.unlock(io);
        turns.waiting.appendAssumeCapacity(job.urgency);
        while (turns.free == 0 or job.urgency < Scheduler.Turns.top(turns.waiting.items)) turns.freed.waitUncancelable(io, &turns.mutex);
        Scheduler.Turns.remove(&turns.waiting, job.urgency);
        turns.free -= 1;
        job.has_turn = true;
        if (turns.free > 0) turns.freed.broadcast(io);
        if (turns.stopped.load(.acquire)) return error.NotStarted;
    }

    fn endTurn(job: *Job, io: std.Io) void {
        if (!job.has_turn) return;
        job.has_turn = false;
        job.turns.give(io, 1);
    }

    /// Names other people's code before a tool compiles it.
    fn compiling(job: *Job, io: std.Io, task: Task) !void {
        var text: std.Io.Writer.Allocating = .init(message_allocator);
        defer text.deinit();
        try text.writer.print("  compiling {s} from ", .{std.mem.trimStart(u8, task.package orelse task.name, "/")});
        for (task.from, 0..) |url, i| {
            if (i > 0) try text.writer.writeAll(", ");
            try printRepository(&text.writer, url);
        }
        try text.writer.writeAll("\n");
        // A package can take many actions.
        if (!try job.prebuilt.news(io, text.written())) return;
        const cleaned = try events.clean(message_allocator, text.written());
        job.notices.putOneUncancelable(io, .{ .notice = cleaned }) catch message_allocator.free(cleaned);
    }

    fn say(job: *Job, io: std.Io, text: []const u8) !void {
        const cleaned = try events.clean(message_allocator, text);
        job.messages.?.putOneUncancelable(io, .{ .output = .{ .id = @intCast(job.index), .text = cleaned } }) catch message_allocator.free(cleaned);
    }

    fn run(job: *Job, io: std.Io, tasks: []const Task, deps: []const u32, results: []const ?Built) *Job {
        const a = job.arena.allocator();
        job.output = .init(a);
        if (job.sending) |made| {
            job.send(io, a, made) catch {};
            return job;
        }
        const task = tasks[job.index];
        job.sends = false;
        job.stats = .{};
        job.begun = null;
        job.duration_ms = 0;
        job.bytes = null;
        job.logs = &.{};
        job.missing = .empty;
        defer if (job.begun) |begun| {
            job.duration_ms = @intCast(begun.durationTo(.now(io, .awake)).toMilliseconds());
        };
        job.result = if (task.fetch) |source|
            runFetch(io, a, &job.output.writer, job, task.name, source)
        else if (job.brings) |made|
            restore(io, a, &job.output.writer, job, task.action.?, made)
        else if (job.takeTurn(io))
            runAction(io, a, &job.output.writer, job, tasks, deps, results, task, task.action.?)
        else |err|
            err;
        // Before the turn ends, so that a waiting action sees it.
        if (job.fail_fast) if (job.result) |_| {} else |err| switch (err) {
            error.FilesNeeded, error.ResultLost => {},
            else => job.turns.stopped.store(true, .release),
        };
        // The scheduler gives the turn of an action that another waited for to
        // the most urgent one that can start, which may be that other only now.
        const leaves = job.waited_for and if (job.result) |_| true else |_| false;
        if (!leaves) job.endTurn(io);
        return job;
    }

    /// Gives the cache server what an action made. The action's lock keeps
    /// another Six from packing the same result in the same place.
    fn send(job: *Job, io: std.Io, a: std.mem.Allocator, made: Scheduler.Made) !void {
        const lock_file = try lockCache(io, a, made.key);
        defer lock_file.close(io);
        try prebuilt.send(job.prebuilt, io, a, &job.output.writer, made.key, made.outputs, try inCache(a, "work/{s}", .{made.key}));
    }

    /// Brings the files of an action's result from the cache server.
    fn restore(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, job: *Job, action: Action, made: Built) !Built {
        const lock_file = try lockCache(io, a, made.key);
        defer lock_file.close(io);
        const receipt = try inCache(a, "actions/{s}", .{made.key});
        const outputs = try recall(io, a, receipt) orelse brought: {
            const found = try prebuilt.receive(job.prebuilt, io, a, log, made.key, action.outputs, try inCache(a, "work/{s}", .{made.key}), true) orelse return error.ResultLost;
            try writeReceipt(io, a, receipt, found.outputs);
            break :brought found.outputs;
        };
        return .{ .outputs = outputs, .key = made.key };
    }

    /// Runs on the host, outside the sandbox, because it needs the network.
    fn runFetch(io: std.Io, a: std.mem.Allocator, log: *std.Io.Writer, job: *Job, name: []const u8, wanted: download.Download) !Built {
        errdefer log.print("cannot fetch {s} from {s}\n", .{ name, wanted.url }) catch {};
        const source = if (wanted.unlocked) locked: {
            if (job.locking) break :locked try wanted.record(io, a, log, job);
            // `six lock` takes what `six build` does, and no event.
            const group = if (std.mem.eql(u8, job.group, "runtime")) "" else if (std.mem.startsWith(u8, job.group, event_prefix)) " WORKFLOW" else try std.fmt.allocPrint(a, " {s}", .{job.group});
            try log.print(download.lock_path ++ " has no hash for it; run `six lock{s}`\n", .{group});
            return error.NotLocked;
        } else wanted;
        const fetched = try source.fetch(io, a, log, job);
        const path = try source.sourcePath(a);
        try log.print("{s} {s}: {s}\n", .{ if (fetched) "fetched" else "cache hit", name, path });
        if (job.begun == null) job.stats.hits += 1 else job.bytes = (try std.Io.Dir.cwd().statFile(io, try source.cachePath(a), .{})).size;
        return .{ .path = path, .digest = try source.identity(a) };
    }
};
