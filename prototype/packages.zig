//! Workspace packages lower to ordinary actions. Only trusted manifests supply
//! commands and paths; a scanner can request names and versions, nothing else.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");
const Download = @import("download.zig").Download;
const within = @import("download.zig").within;
const Str = []const u8;
const Version = std.SemanticVersion;
const Allocator = std.mem.Allocator;
const native = std.meta.stringToEnum(engine.Platform, engine.native).?;
/// On a Windows host, `bootstrap.lock` recipes use this native Zig instead
/// of WSL2's, when the workspace has it, unless `SIX_WINDOWS_ACTIONS=wsl`
/// sets `use_wsl`.
pub var use_wsl = false;
const windows_lock = "windows-" ++ @tagName(builtin.cpu.arch) ++ ".lock";
const bootstrap_lock = switch (native) {
    .@"linux-x86_64" => "bootstrap.lock",
    .@"linux-aarch64" => "bootstrap-aarch64.lock",
    .@"linux-riscv64" => "bootstrap-riscv64.lock",
    .@"windows-x86_64", .@"windows-aarch64" => unreachable,
};

const Workspace = struct {
    root: Requirement,
    members: []const Str = &.{},
    registry: ?Registry = null,
};

const Registry = struct {
    url: Str,
    sha256: Str,

    fn load(self: Registry, io: std.Io, a: Allocator, log: *std.Io.Writer, offline: bool) ![]const Manifest {
        if (!std.mem.startsWith(u8, self.url, "https://")) return error.InvalidSourceUrl;
        const uri = std.Uri.parse(self.url) catch return error.InvalidSourceUrl;
        if (uri.host == null or uri.user != null or uri.password != null) return error.InvalidSourceUrl;
        const index = Download{ .path = "index.json", .url = self.url, .sha256 = self.sha256 };
        _ = try index.fetch(io, a, log, offline, true);
        return readJson([]const Manifest, io, a, log, try index.cachePath(a));
    }

    fn checkSource(self: Registry, url: Str) !void {
        const authority = self.url["https://".len..];
        const end = std.mem.findAny(u8, authority, "/?#") orelse authority.len;
        if (!within(self.url[0 .. "https://".len + end], url)) return error.ForeignRegistrySource;
    }
};
const Manifest = struct {
    name: Str,
    version: Str,
    downloads: []const Download = &.{},
    /// Symlinks that recipes see, such as a `node_modules` layout.
    links: []const Link = &.{},
    /// Local directories that downloads and links stand in for, such as a
    /// `node_modules` left by a package manager. Six never reads them.
    ignore: []const Str = &.{},
    dependencies: []const Requirement = &.{},
    discover: ?Recipe = null,
    build: Recipe,
    /// Named alternatives to the root package's `build`, run by `six run NAME`.
    tasks: ?std.json.ArrayHashMap(Recipe) = null,
};
const Link = struct { path: Str, target: Str };

const Recipe = struct {
    toolchain: Str,
    argv: []const Str,
    sources: []const Str = &.{},
    env: []const engine.Env = &.{},
    /// Save the tool's standard output as the result (or deps.json).
    stdout: ?bool = null,
    /// A directory the tool writes, such as `dist`, published as the result.
    output: ?Str = null,
};
const Requirement = struct {
    name: Str,
    version: Str,
};

fn exists(io: std.Io, path: Str) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn covers(source: Str, path: Str) bool {
    return std.mem.startsWith(u8, path, source) and (path.len == source.len or path[source.len] == '/');
}

fn checkName(name: Str) !void {
    if (name.len == 0 or name.len > 128 or !std.ascii.isLower(name[0])) return error.InvalidPackageName;
    for (name) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '_') return error.InvalidPackageName;
    }
}

fn parseVersion(text: Str) !Version {
    for (text) |c| {
        if (c != '.' and !std.ascii.isDigit(c)) return error.InvalidVersion;
    }
    return Version.parse(text) catch error.InvalidVersion;
}

// Within each name, newest first. The lower bound of the allowed ceiling
// is the highest compatible release if it also meets the minimum.
const Release = struct {
    name: Str,
    version: Version,

    fn compare(self: Release, pkg: Package) std.math.Order {
        const order = std.mem.order(u8, self.name, pkg.manifest.name);
        return if (order == .eq) pkg.version.order(self.version) else order;
    }

    fn lessThan(_: void, lhs: Package, rhs: Package) bool {
        const key = Release{ .name = lhs.manifest.name, .version = lhs.version };
        return key.compare(rhs) == .lt;
    }
};

const max_json = 16 * 1024 * 1024;

fn readJson(comptime T: type, io: std.Io, a: Allocator, log: *std.Io.Writer, path: Str) !T {
    const cwd = std.Io.Dir.cwd();
    errdefer log.print("while reading {s}\n", .{path}) catch {};
    try engine.requireRegular(io, path);
    const bytes = try cwd.readFileAlloc(io, path, a, .limited(max_json));
    return std.json.parseFromSliceLeaky(T, a, bytes, .{});
}

const Package = struct {
    dir: Str,
    remote: bool,
    manifest: Manifest,
    id: Str,
    version: Version,
    state: enum { pending, visiting, waiting, scanning, ready } = .pending,
    pin: ?Lock.Entry = null,
    pinned_deps: std.StringHashMapUnmanaged(Str) = .empty,
    children: []Edge = &.{},
    parents: std.ArrayList(*Package) = .empty,
    remaining: usize = 0,
    height: usize = 1,
    build_id: u32 = undefined,
    entry: ?Lock.Entry = null,
    const Edge = struct {
        child: *Package,
        declared: bool,

        fn lessThan(_: void, a: Edge, b: Edge) bool {
            return std.mem.lessThan(u8, a.child.manifest.name, b.child.manifest.name);
        }
    };

    /// A workspace-relative path inside a local package; "." is the root.
    fn local(self: Package, a: Allocator, path: Str) !Str {
        return if (std.mem.eql(u8, self.dir, ".")) path else std.mem.join(a, "/", &.{ self.dir, path });
    }

    fn task(self: Package, io: std.Io, a: Allocator, log: *std.Io.Writer, recipe: Recipe, discovery: bool, deps: []const Str, target: engine.Platform) !engine.Task {
        if (recipe.argv.len == 0 or recipe.argv[0].len == 0) return error.InvalidAction;
        if (recipe.output != null and recipe.stdout orelse false) return error.InvalidAction;
        for (recipe.argv) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidAction;
        for (recipe.env) |entry| {
            if (entry.name.len == 0 or std.mem.findAny(u8, entry.name, "=\x00") != null or
                std.mem.indexOfScalar(u8, entry.value, 0) != null) return error.InvalidAction;
        }
        if (self.remote and !std.mem.eql(u8, recipe.toolchain, "bootstrap.lock") and
            !std.mem.eql(u8, recipe.toolchain, "toolchain.lock")) return error.UnknownRegistryToolchain;
        var inputs: std.ArrayList(engine.Input) = .empty;
        for (recipe.sources) |source| {
            const start = inputs.items.len;
            try engine.checkPath(source);
            if (std.mem.startsWith(u8, source, "deps/") or std.mem.eql(u8, source, "deps")) return error.ReservedInputPath;
            // Downloads and links at or beneath a source mount in place of
            // local files, and so do ignored directories' contents.
            var pinned = false;
            for (self.manifest.downloads) |download| {
                if (!covers(source, download.path)) continue;
                pinned = pinned or std.mem.eql(u8, download.path, source);
                try inputs.append(a, .{ .path = download.path, .source = try download.sourcePath(a), .digest = try download.identity(a), .executables = try Download.executables(io, a, try download.sourcePath(a)) });
            }
            for (self.manifest.links) |link| {
                if (!covers(source, link.path)) continue;
                try engine.checkPath(link.path);
                pinned = pinned or std.mem.eql(u8, link.path, source);
                try inputs.append(a, .{ .path = link.path, .link = link.target });
            }
            var exclude: std.ArrayList(Str) = .empty;
            for (self.manifest.ignore) |dir| {
                try engine.checkPath(dir);
                if (covers(dir, source)) pinned = true else if (covers(source, dir)) try exclude.append(a, dir[source.len + 1 ..]);
            }
            const path = try self.local(a, source);
            const mounted = inputs.items.len > start;
            if (pinned or mounted and !exists(io, path)) continue;
            if (self.remote) return error.UnpinnedRegistrySource;
            try inputs.append(a, .{ .path = source, .source = path, .exclude = exclude.items });
        }
        for (deps) |id| {
            const name = id[0..std.mem.indexOfScalar(u8, id, '@').?];
            try inputs.append(a, .{ .path = try std.fmt.allocPrint(a, "deps/{s}", .{name}), .producer = id, .output = "result" });
        }
        const toolchain = if (!std.mem.eql(u8, recipe.toolchain, "bootstrap.lock"))
            try engine.toolchainLock(io, a, log, recipe.toolchain, engine.native)
        else if (builtin.os.tag == .windows and !use_wsl and exists(io, windows_lock))
            windows_lock
        else
            bootstrap_lock;
        // A Windows host lock's tools run natively and build for that host.
        const host = try engine.lockHostFile(io, a, toolchain);
        const argv = try a.dupe(Str, recipe.argv);
        var output = host orelse native;
        for (argv) |*arg| {
            if (std.mem.indexOf(u8, arg.*, "{target}") == null) continue;
            if (!discovery) output = target;
            arg.* = try std.mem.replaceOwned(u8, a, arg.*, "{target}", output.triple());
        }
        return .{
            .name = if (discovery) try std.fmt.allocPrint(a, "discover:{s}", .{self.id}) else self.id,
            .group = if (discovery) "discovery" else "package",
            .build = if (host) |platform| @tagName(platform) else engine.native,
            .host = if (host) |platform| @tagName(platform) else engine.native,
            .target = @tagName(output),
            .deps = deps,
            .action = .{
                .toolchain = toolchain,
                .argv = argv,
                .env = recipe.env,
                .inputs = inputs.items,
                .outputs = if (discovery) &.{.{ .name = "deps.json", .path = "deps.json" }} else try a.dupe(engine.Output, &.{.{ .name = "result", .path = "result", .mount = recipe.output }}),
                .stdout = if (!(recipe.stdout orelse false)) null else if (discovery) "deps.json" else "result",
            },
        };
    }
};

const Lock = struct {
    format: u32,
    registry: ?Registry = null,
    root: Str,
    packages: []const Entry,

    const Entry = struct {
        id: Str,
        path: Str,
        dependencies: []const Str,
        downloads: ?[]const Download = null,
    };
};

const Resolver = struct {
    io: std.Io,
    a: Allocator,
    log: *std.Io.Writer,
    members: []Package,
    registry: ?Registry,
    offline: bool,
    target: engine.Platform,
    pins: std.StringHashMapUnmanaged(Lock.Entry) = .empty,
    locked: bool,
    tasks: std.ArrayList(engine.Task),
    scheduler: *engine.Scheduler,
    scanners: []?*Package,
    discovery_only: bool,
    ready: std.ArrayList(*Package) = .empty,
    entries: std.ArrayList(Lock.Entry) = .empty,
    task_name: ?Str,
    toolchains: std.StringHashMapUnmanaged(void) = .empty,
    fetched: std.StringHashMapUnmanaged(void) = .empty,

    fn select(self: *Resolver, req: Requirement, pin: ?Str) !*Package {
        try checkName(req.name);
        const caret = std.mem.startsWith(u8, req.version, "^");
        const minimum = try parseVersion(req.version[@intFromBool(caret)..]);
        var ceiling = minimum;
        if (caret and minimum.major != 0) ceiling.minor = std.math.maxInt(usize);
        if (caret and (minimum.major != 0 or minimum.minor != 0)) ceiling.patch = std.math.maxInt(usize);
        if (pin) |id| {
            const at = std.mem.indexOfScalar(u8, id, '@') orelse return error.StaleLock;
            const version = parseVersion(id[at + 1 ..]) catch return error.StaleLock;
            if (version.order(ceiling) == .gt) return error.StaleLock;
            ceiling = version;
        }
        const key = Release{ .name = req.name, .version = ceiling };
        const i = std.sort.lowerBound(Package, self.members, key, Release.compare);
        if (i < self.members.len) {
            const pkg = &self.members[i];
            if (std.mem.eql(u8, pkg.manifest.name, req.name) and pkg.version.order(minimum) != .lt and
                (pin == null or std.mem.eql(u8, pin.?, pkg.id))) return pkg;
        }
        try self.log.print("no match for {s}@{s}\n", .{ req.name, req.version });
        return if (pin != null) error.StaleLock else error.UnresolvedPackage;
    }

    fn resolve(self: *Resolver, pkg: *Package, requests: []const Requirement, depth: usize) anyerror!void {
        const edges = try self.a.alloc(Package.Edge, pkg.children.len + requests.len);
        @memcpy(edges[0..pkg.children.len], pkg.children);
        for (requests, edges[pkg.children.len..]) |req, *edge| {
            const pin = if (self.locked) pkg.pinned_deps.get(req.name) orelse return error.StaleLock else null;
            const child = try self.select(req, pin);
            if (pkg.remote and !child.remote) return error.RegistryRequiresLocalPackage;
            edge.* = .{ .child = child, .declared = pkg.state != .scanning };
        }
        std.mem.sort(Package.Edge, edges, {}, Package.Edge.lessThan);
        for (edges, 0..) |edge, i| {
            const child = edge.child;
            if (i != 0 and std.mem.eql(u8, edges[i - 1].child.manifest.name, child.manifest.name)) return error.DuplicateDependency;
            if (edge.declared and pkg.state == .scanning) continue;
            try self.visit(child, depth + 1);
            if (child.state != .ready) {
                try child.parents.append(self.a, pkg);
                pkg.remaining += 1;
            }
        }
        pkg.children = edges;
        if (pkg.state == .visiting) pkg.state = .waiting;
        if (pkg.remaining == 0) try self.ready.append(self.a, pkg);
    }

    fn discovered(self: *Resolver, pkg: *Package, store: Str) !void {
        errdefer self.log.print("required by {s}\n", .{pkg.id}) catch {};
        const path = try std.fs.path.join(self.a, &.{ store, "deps.json" });
        const found = try readJson([]const Requirement, self.io, self.a, self.log, path);
        try self.resolve(pkg, found, 0);
    }

    // Emit declared dependencies before discovered ones, independent of which
    // scanner won the race. Consume each entry once for shared dependencies.
    fn collect(self: *Resolver, pkg: *Package) !void {
        const entry = pkg.entry orelse return;
        pkg.entry = null;
        for ([_]bool{ true, false }) |declared| {
            for (pkg.children) |edge| {
                if (edge.declared == declared) try self.collect(edge.child);
            }
        }
        try self.entries.append(self.a, entry);
    }

    fn visit(self: *Resolver, pkg: *Package, depth: usize) !void {
        errdefer self.log.print("required by {s}\n", .{pkg.id}) catch {};
        switch (pkg.state) {
            .ready, .waiting, .scanning => return,
            .visiting => return error.DependencyCycle,
            .pending => pkg.state = .visiting,
        }
        if (depth >= 256) return error.PackageGraphTooDeep;
        const pin = if (self.locked) self.pins.get(pkg.id) orelse return error.StaleLock else null;
        if (pin) |p| if (!std.mem.eql(u8, p.path, pkg.dir)) return error.StaleLock;
        const downloads = pkg.manifest.downloads;
        if (pin) |p| {
            for (p.dependencies) |id| {
                const at = std.mem.indexOfScalar(u8, id, '@') orelse return error.StaleLock;
                if (try pkg.pinned_deps.fetchPut(self.a, id[0..at], id) != null) return error.StaleLock;
            }
            const locked = p.downloads orelse &.{};
            if (locked.len != downloads.len) return error.StaleLock;
            for (locked, downloads) |old, d| if (!old.same(d)) return error.StaleLock;
        }
        pkg.pin = pin;
        for (downloads, 0..) |d, i| {
            for (downloads[0..i]) |other| if (std.mem.eql(u8, other.path, d.path)) return error.DuplicateInputPath;
            if (pkg.remote) try self.registry.?.checkSource(d.url);
            // A manifest can mount one archive at many paths; check it once.
            if ((try self.fetched.getOrPut(self.a, try d.sourcePath(self.a))).found_existing) continue;
            _ = try d.fetch(self.io, self.a, self.log, self.offline, pkg.remote);
        }
        try self.resolve(pkg, pkg.manifest.dependencies, depth);
    }

    // A package can publish its build task as soon as its children have IDs.
    // The scheduler separately waits for their artifacts before running it.
    fn publish(self: *Resolver, pkg: *Package, root: *Package) !void {
        errdefer self.log.print("required by {s}\n", .{pkg.id}) catch {};
        const deps = try self.a.alloc(Str, pkg.children.len);
        const ids = try self.a.alloc(u32, deps.len);
        for (pkg.children, deps, ids) |edge, *name, *id| {
            name.* = edge.child.id;
            id.* = edge.child.build_id;
            pkg.height = @max(pkg.height, edge.child.height + 1);
        }
        if (pkg.height > 256) return error.PackageGraphTooDeep;
        const scan = pkg.manifest.discover != null and pkg.state == .waiting;
        const index = self.tasks.items.len;
        const named = pkg == root and !scan and self.task_name != null;
        const recipe = if (scan) pkg.manifest.discover.? else if (named) (if (pkg.manifest.tasks) |tasks| tasks.map.get(self.task_name.?) else null) orelse {
            try self.log.print("{s} has no task {s}\n", .{ pkg.id, self.task_name.? });
            return error.UnknownTask;
        } else pkg.manifest.build;
        var task = try pkg.task(self.io, self.a, self.log, recipe, scan, deps, self.target);
        if (named) task.name = try std.fmt.allocPrint(self.a, "{s}:{s}", .{ pkg.id, self.task_name.? });
        const toolchain = task.action.?.toolchain;
        if (!self.toolchains.contains(toolchain)) {
            try engine.provision(self.io, self.a, self.log, toolchain, self.offline);
            try self.toolchains.put(self.a, toolchain, {});
        }
        // Dependencies keep their stable `result` name for artifact mounts.
        if (pkg == root and !scan and !named and std.mem.startsWith(u8, task.target, "windows-")) {
            task.action.?.outputs = try self.a.dupe(engine.Output, &.{.{ .name = "result.exe", .path = "result", .mount = recipe.output }});
        }
        try self.tasks.append(self.a, task);
        try self.scheduler.append(self.tasks.items, ids, scan or !self.discovery_only);
        self.scanners[index] = if (scan) pkg else null;
        if (scan) {
            pkg.state = .scanning;
            return;
        }
        if (pkg.pin) |p| if (p.dependencies.len != deps.len) return error.StaleLock;
        const downloads = pkg.manifest.downloads;
        pkg.entry = .{ .id = pkg.id, .path = pkg.dir, .dependencies = deps, .downloads = if (downloads.len == 0) null else downloads };
        pkg.build_id = @intCast(index);
        pkg.state = .ready;
        for (pkg.parents.items) |parent| {
            parent.remaining -= 1;
            if (parent.remaining == 0) try self.ready.append(self.a, parent);
        }
    }
};

fn jsonBytes(a: Allocator, value: anytype) !Str {
    const data = try std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    if (data.len >= max_json) return error.JsonTooLarge;
    return std.mem.concat(a, u8, &.{ data, "\n" });
}

fn create(io: std.Io, path: Str, bytes: Str) !void {
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    errdefer cwd.deleteFile(io, path) catch {};
    try file.writeStreamingAll(io, bytes);
}

pub fn init(io: std.Io, a: Allocator, name: Str) !void {
    const cwd = std.Io.Dir.cwd();
    try checkName(name);
    const req = Requirement{ .name = name, .version = "0.1.0" };
    const id = try std.fmt.allocPrint(a, "{s}@{s}", .{ name, req.version });
    const manifest = Manifest{ .name = name, .version = req.version, .build = .{
        .toolchain = "bootstrap.lock",
        .argv = &.{ "/zig", "build-exe", "main.zig", "-target", "{target}", "-O", "ReleaseSmall", "-femit-bin=/tmp/out/result" },
        .sources = &.{"main.zig"},
        .env = &.{ .{ .name = "HOME", .value = "/tmp" }, .{ .name = "ZIG_LIB_DIR", .value = "/lib" } },
    } };
    const lock = Lock{ .format = 1, .root = id, .packages = &.{.{ .id = id, .path = "app", .dependencies = &.{} }} };
    try cwd.createDir(io, "app", .default_dir);
    errdefer cwd.deleteDir(io, "app") catch {};
    try create(io, "app/main.zig", "pub fn main() void { @import(\"std\").debug.print(\"Hello, Six!\\n\", .{}); }\n");
    errdefer cwd.deleteFile(io, "app/main.zig") catch {};
    try create(io, "app/six.json", try jsonBytes(a, manifest));
    errdefer cwd.deleteFile(io, "app/six.json") catch {};
    // Every host's compiler lock, so a clone builds on any supported host.
    try create(io, "bootstrap.lock", @embedFile("bootstrap.lock"));
    errdefer cwd.deleteFile(io, "bootstrap.lock") catch {};
    try create(io, "bootstrap-aarch64.lock", @embedFile("bootstrap-aarch64.lock"));
    errdefer cwd.deleteFile(io, "bootstrap-aarch64.lock") catch {};
    try create(io, "bootstrap-riscv64.lock", @embedFile("bootstrap-riscv64.lock"));
    errdefer cwd.deleteFile(io, "bootstrap-riscv64.lock") catch {};
    try create(io, "windows-x86_64.lock", @embedFile("windows-x86_64.lock"));
    errdefer cwd.deleteFile(io, "windows-x86_64.lock") catch {};
    try create(io, "windows-aarch64.lock", @embedFile("windows-aarch64.lock"));
    errdefer cwd.deleteFile(io, "windows-aarch64.lock") catch {};
    try create(io, "six.lock", try jsonBytes(a, lock));
    errdefer cwd.deleteFile(io, "six.lock") catch {};
    try cwd.createDir(io, ".out", .default_dir);
    errdefer cwd.deleteDir(io, ".out") catch {};
    try create(io, "six.json", try jsonBytes(a, Workspace{ .root = req, .members = &.{"app"} }));
    errdefer cwd.deleteFile(io, "six.json") catch {};
    try ignoreStore(io, a);
}

/// Keeps the private store out of version control, extending an existing ignore file.
fn ignoreStore(io: std.Io, a: Allocator) !void {
    const cwd = std.Io.Dir.cwd();
    const ignore = cwd.readFileAlloc(io, ".gitignore", a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return create(io, ".gitignore", ".out/\n"),
        else => return err,
    };
    var lines = std.mem.tokenizeAny(u8, ignore, "\r\n");
    while (lines.next()) |line| {
        for ([_]Str{ ".out", ".out/", "/.out", "/.out/" }) |entry| if (std.mem.eql(u8, line, entry)) return;
    }
    const file = try cwd.openFile(io, ".gitignore", .{ .mode = .write_only });
    defer file.close(io);
    const separator = if (ignore.len > 0 and ignore[ignore.len - 1] != '\n') "\n" else "";
    try file.writePositionalAll(io, try std.mem.concat(a, u8, &.{ separator, ".out/\n" }), ignore.len);
}

pub fn run(io: std.Io, a: Allocator, log: *std.Io.Writer, stats: *engine.Stats, jobs: usize, mode: enum { build, lock, locked, frozen, fetch }, add: ?Str, requested: ?engine.Platform, task_name: ?Str) !void {
    const cwd = std.Io.Dir.cwd();
    // A root six.json without `root` is the workspace's only package.
    const top = try readJson(std.json.Value, io, a, log, "six.json");
    if (top != .object) return error.InvalidManifest;
    const workspace = if (top.object.contains("root"))
        try readJson(Workspace, io, a, log, "six.json")
    else blk: {
        const manifest = try readJson(Manifest, io, a, log, "six.json");
        break :blk Workspace{ .root = .{ .name = manifest.name, .version = manifest.version }, .members = &.{"."} };
    };
    const offline = mode == .frozen;
    if (builtin.os.tag == .windows) try engine.loadTracked(io, a);
    const pins = if (mode == .locked or offline or mode == .fetch) try readJson(Lock, io, a, log, "six.lock") else null;
    if (pins) |lock| {
        if (lock.format != 1) return error.UnknownLockFormat;
        if (lock.registry) |old| {
            const current = workspace.registry orelse return error.StaleLock;
            if (!std.mem.eql(u8, old.url, current.url) or !std.mem.eql(u8, old.sha256, current.sha256)) return error.StaleLock;
        } else if (workspace.registry != null) return error.StaleLock;
    }
    const releases = if (workspace.registry) |registry| try registry.load(io, a, log, offline) else &.{};
    const members = try a.alloc(Package, workspace.members.len + releases.len);
    for (members, 0..) |*member, i| {
        const remote = i >= workspace.members.len;
        const dir = if (remote) workspace.registry.?.url else workspace.members[i];
        const manifest = if (remote) releases[i - workspace.members.len] else blk: {
            if (!std.mem.eql(u8, dir, ".")) try engine.checkPath(dir);
            const path = if (std.mem.eql(u8, dir, ".")) "six.json" else try std.fs.path.join(a, &.{ dir, "six.json" });
            break :blk try readJson(Manifest, io, a, log, path);
        };
        try checkName(manifest.name);
        const id = try std.fmt.allocPrint(a, "{s}@{s}", .{ manifest.name, manifest.version });
        member.* = .{ .dir = dir, .remote = remote, .manifest = manifest, .id = id, .version = try parseVersion(manifest.version) };
    }
    std.mem.sort(Package, members, {}, Release.lessThan);
    for (members, 0..) |member, i| {
        if (i == 0) continue;
        const other = members[i - 1];
        if (member.remote != other.remote and std.mem.eql(u8, member.manifest.name, other.manifest.name)) return error.PackageSourceConflict;
        if (std.mem.eql(u8, member.id, other.id)) {
            try log.print("{s} in both {s} and {s}\n", .{ member.id, member.dir, other.dir });
            return error.DuplicatePackage;
        }
    }
    // Reserve one scanner and one build per member. Appending never moves
    // the task prefix still in use by an independent worker.
    const capacity = members.len * 2;
    var scheduler = try engine.Scheduler.init(io, a, log, stats, capacity, jobs);
    defer scheduler.deinit();
    const discovery_only = mode == .lock or mode == .fetch;
    var resolver = Resolver{
        .io = io,
        .a = a,
        .log = log,
        .members = members,
        .locked = pins != null,
        .tasks = try .initCapacity(a, capacity),
        .registry = workspace.registry,
        .offline = offline,
        .target = requested orelse engine.default_target,
        .scheduler = &scheduler,
        .scanners = try a.alloc(?*Package, capacity),
        .discovery_only = discovery_only,
        .task_name = task_name,
    };
    if (pins) |lock| for (lock.packages) |entry| {
        if (try resolver.pins.fetchPut(a, entry.id, entry) != null) return error.StaleLock;
    };
    const root = try resolver.select(workspace.root, if (pins) |lock| lock.root else null);
    // A root recipe without {target} builds the same Linux output on every
    // host, so only an explicit --target other than Linux rejects it.
    for (root.manifest.build.argv) |arg| {
        if (std.mem.indexOf(u8, arg, "{target}") != null) break;
    } else if (requested == null) {
        resolver.target = native;
    } else if (requested.? != native) return error.RootRecipeMissingTarget;
    const original = root.manifest;
    if (add) |spec| {
        if (root.remote) return error.RegistryRootReadOnly;
        const at = std.mem.indexOfScalar(u8, spec, '@') orelse return error.ExpectedNameAtVersion;
        const req = Requirement{ .name = spec[0..at], .version = spec[at + 1 ..] };
        root.manifest.dependencies = try std.mem.concat(a, Requirement, &.{ root.manifest.dependencies, &.{req} });
    }
    try resolver.visit(root, 0);
    var head: usize = 0;
    while (true) {
        while (head < resolver.ready.items.len) : (head += 1) try resolver.publish(resolver.ready.items[head], root);
        if (root.state == .ready) break;
        const index = try scheduler.next(resolver.tasks.items) orelse return error.DependencyCycle;
        if (resolver.scanners[index]) |pkg| try resolver.discovered(pkg, scheduler.results[index].?.path);
    }
    try resolver.collect(root);
    if (pins) |lock| if (lock.packages.len != resolver.entries.items.len) return error.StaleLock;
    if (!discovery_only) {
        while (try scheduler.next(resolver.tasks.items)) |_| {}
        return;
    }
    const closure = Lock{ .format = 1, .root = root.id, .packages = resolver.entries.items, .registry = workspace.registry };
    if (mode == .fetch) return log.print("verified sources for {d} packages\n", .{closure.packages.len});
    var staged = try cwd.createFileAtomic(io, "six.lock", .{ .replace = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, try jsonBytes(a, closure));
    if (add != null) {
        const path = try root.local(a, "six.json");
        try engine.requireRegular(io, path);
        const bytes = try cwd.readFileAlloc(io, path, a, .limited(max_json));
        const current = try std.json.parseFromSliceLeaky(Manifest, a, bytes, .{});
        if (!std.mem.eql(u8, try jsonBytes(a, original), try jsonBytes(a, current))) return error.ManifestChanged;
        const options = std.Io.Dir.CreateFileAtomicOptions{ .replace = true, .permissions = (try cwd.statFile(io, path, .{})).permissions };
        var restore = try cwd.createFileAtomic(io, path, options);
        defer restore.deinit(io);
        try restore.file.writeStreamingAll(io, bytes);
        var edit = try cwd.createFileAtomic(io, path, options);
        defer edit.deinit(io);
        try edit.file.writeStreamingAll(io, try jsonBytes(a, root.manifest));
        try edit.replace(io);
        staged.replace(io) catch |err| {
            try restore.replace(io);
            return err;
        };
    } else try staged.replace(io);
    return log.print("locked {d} packages for {s} in six.lock\n", .{ closure.packages.len, root.id });
}
