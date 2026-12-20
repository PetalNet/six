//! Workspace packages lower to ordinary actions. Only trusted manifests supply
//! commands and paths; a scanner can request names and versions, nothing else.
const std = @import("std");
const engine = @import("engine.zig");
const Str = []const u8;
const Version = std.SemanticVersion;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();

const Workspace = struct { root: Requirement, members: []const Str };
const Manifest = struct {
    name: Str,
    version: Str,
    dependencies: []const Requirement = &.{},
    discover: ?Recipe = null,
    build: Recipe,
};
const Recipe = struct {
    toolchain: Str,
    argv: []const Str,
    sources: []const Str = &.{},
    env: []const engine.Env = &.{},
};
const Requirement = struct {
    name: Str,
    version: Str,

    fn lessThan(_: void, a: Requirement, b: Requirement) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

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

fn matches(v: Version, minimum: Version, caret: bool) bool {
    if (!caret) return v.order(minimum) == .eq;
    if (v.order(minimum) == .lt or v.major != minimum.major) return false;
    if (minimum.major != 0) return true;
    if (v.minor != minimum.minor) return false;
    return minimum.minor != 0 or v.patch == minimum.patch;
}

fn readJson(comptime T: type, io: std.Io, a: Allocator, log: *std.Io.Writer, path: Str) !T {
    errdefer log.print("while reading {s}\n", .{path}) catch {};
    try engine.requireRegular(io, path);
    const bytes = try cwd.readFileAlloc(io, path, a, .limited(1024 * 1024));
    return std.json.parseFromSliceLeaky(T, a, bytes, .{});
}

const Package = struct {
    dir: Str,
    manifest: Manifest,
    id: Str,
    version: Version,
    state: enum { pending, visiting, ready } = .pending,

    fn task(self: Package, a: Allocator, recipe: Recipe, discovery: bool, deps: []const Str) !engine.Task {
        const inputs = try a.alloc(engine.Input, recipe.sources.len + deps.len);
        for (recipe.sources, 0..) |source, i| {
            try engine.checkPath(source);
            if (std.mem.startsWith(u8, source, "deps/") or std.mem.eql(u8, source, "deps")) return error.ReservedInputPath;
            inputs[i] = .{ .path = source, .source = try std.fs.path.join(a, &.{ self.dir, source }) };
        }
        for (deps, inputs[recipe.sources.len..]) |id, *input| {
            const name = id[0..std.mem.indexOfScalar(u8, id, '@').?];
            input.* = .{ .path = try std.fs.path.join(a, &.{ "deps", name }), .producer = id, .output = "result" };
        }
        const platform = "linux-x86_64";
        return .{
            .name = if (discovery) try std.fmt.allocPrint(a, "discover:{s}", .{self.id}) else self.id,
            .group = if (discovery) "discovery" else "package",
            .build = platform,
            .host = platform,
            .target = platform,
            .deps = deps,
            .action = .{
                .toolchain = recipe.toolchain,
                .argv = recipe.argv,
                .env = recipe.env,
                .inputs = inputs,
                .outputs = if (discovery) &.{.{ .name = "deps.json", .path = "deps.json" }} else &.{.{ .name = "result", .path = "result" }},
            },
        };
    }
};

const Lock = struct {
    format: u32,
    root: Str,
    packages: []const Entry,

    const Entry = struct {
        id: Str,
        path: Str,
        dependencies: []const Str,

        fn dependency(self: Entry, name: Str) !Str {
            for (self.dependencies) |id| {
                if (id.len > name.len and id[name.len] == '@' and std.mem.startsWith(u8, id, name)) return id;
            }
            return error.StaleLock;
        }
    };

    fn entry(self: Lock, id: Str) !Entry {
        for (self.packages) |item| if (std.mem.eql(u8, item.id, id)) return item;
        return error.StaleLock;
    }
};

const Resolver = struct {
    io: std.Io,
    a: Allocator,
    log: *std.Io.Writer,
    stats: *engine.Stats,
    members: []Package,
    pins: ?Lock,
    results: []?Str,
    tasks: std.ArrayList(engine.Task) = .empty,
    entries: std.ArrayList(Lock.Entry) = .empty,

    fn select(self: *Resolver, req: Requirement, pin: ?Str) !*Package {
        try checkName(req.name);
        const caret = std.mem.startsWith(u8, req.version, "^");
        const minimum = try parseVersion(req.version[@intFromBool(caret)..]);
        var best: ?*Package = null;
        for (self.members) |*candidate| {
            if (!std.mem.eql(u8, candidate.manifest.name, req.name)) continue;
            if (pin) |id| if (!std.mem.eql(u8, id, candidate.id)) continue;
            if (!matches(candidate.version, minimum, caret)) continue;
            if (best == null or candidate.version.order(best.?.version) == .gt) best = candidate;
        }
        if (best) |pkg| return pkg;
        try self.log.print("no match for {s}@{s}\n", .{ req.name, req.version });
        return if (pin != null) error.StaleLock else error.UnresolvedPackage;
    }

    fn resolve(self: *Resolver, requests: []Requirement, pin: ?Lock.Entry, depth: usize) anyerror![]const Str {
        // Scanner iteration order must not affect lock bytes or action keys.
        std.mem.sort(Requirement, requests, {}, Requirement.lessThan);
        const deps = try self.a.alloc(Str, requests.len);
        for (requests, 0..) |req, i| {
            if (i != 0 and std.mem.eql(u8, requests[i - 1].name, req.name)) return error.DuplicateDependency;
            const child = try self.select(req, if (pin) |p| try p.dependency(req.name) else null);
            try self.visit(child, depth + 1);
            deps[i] = child.id;
        }
        return deps;
    }

    fn discover(self: *Resolver, scan: engine.Task) ![]const Requirement {
        const index = self.tasks.items.len;
        try self.tasks.append(self.a, scan);
        // Partial analyses are disposable; keep only the task list and results.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const plan = try engine.analyze(self.io, scratch.allocator(), self.log, self.tasks.items);
        try engine.buildInto(self.io, self.a, self.log, self.stats, &plan, scan.group, self.results[0 .. index + 1]);
        const path = try std.fs.path.join(self.a, &.{ self.results[index].?, "deps.json" });
        return readJson([]const Requirement, self.io, self.a, self.log, path);
    }

    fn visit(self: *Resolver, pkg: *Package, depth: usize) !void {
        errdefer self.log.print("required by {s}\n", .{pkg.id}) catch {};
        switch (pkg.state) {
            .ready => return,
            .visiting => return error.DependencyCycle,
            .pending => pkg.state = .visiting,
        }
        if (depth >= 256) return error.PackageGraphTooDeep;
        const pin = if (self.pins) |pins| try pins.entry(pkg.id) else null;
        if (pin) |p| if (!std.mem.eql(u8, p.path, pkg.dir)) return error.StaleLock;

        const declared = try self.a.dupe(Requirement, pkg.manifest.dependencies);
        var deps = try self.resolve(declared, pin, depth);
        if (pkg.manifest.discover) |recipe| {
            const found = try self.discover(try pkg.task(self.a, recipe, true, deps));
            const combined = try std.mem.concat(self.a, Requirement, &.{ declared, found });
            deps = try self.resolve(combined, pin, depth);
        }
        if (pin) |p| if (p.dependencies.len != deps.len) return error.StaleLock;
        try self.entries.append(self.a, .{ .id = pkg.id, .path = pkg.dir, .dependencies = deps });
        try self.tasks.append(self.a, try pkg.task(self.a, pkg.manifest.build, false, deps));
        pkg.state = .ready;
    }
};

pub fn run(io: std.Io, a: Allocator, log: *std.Io.Writer, stats: *engine.Stats, mode: enum { build, lock, locked }) !void {
    const workspace = try readJson(Workspace, io, a, log, "six.json");
    const members = try a.alloc(Package, workspace.members.len);
    for (workspace.members, 0..) |dir, i| {
        try engine.checkPath(dir);
        const path = try std.fs.path.join(a, &.{ dir, "six.json" });
        const manifest = try readJson(Manifest, io, a, log, path);
        try checkName(manifest.name);
        const id = try std.fmt.allocPrint(a, "{s}@{s}", .{ manifest.name, manifest.version });
        for (members[0..i]) |other| {
            if (std.mem.eql(u8, id, other.id)) {
                try log.print("{s} in both {s} and {s}\n", .{ id, dir, other.dir });
                return error.DuplicatePackage;
            }
        }
        members[i] = .{ .dir = dir, .manifest = manifest, .id = id, .version = try parseVersion(manifest.version) };
    }
    const pins = if (mode == .locked) try readJson(Lock, io, a, log, "six.lock") else null;
    if (pins) |lock| if (lock.format != 1) return error.UnknownLockFormat;
    const results = try a.alloc(?Str, members.len * 2);
    @memset(results, null);
    var resolver = Resolver{ .io = io, .a = a, .log = log, .stats = stats, .members = members, .pins = pins, .results = results };
    const root = try resolver.select(workspace.root, if (pins) |lock| lock.root else null);
    try resolver.visit(root, 0);
    const closure = Lock{ .format = 1, .root = root.id, .packages = resolver.entries.items };
    if (pins) |lock| if (lock.packages.len != closure.packages.len) return error.StaleLock;
    const plan = try engine.analyze(io, a, log, resolver.tasks.items);
    if (mode == .lock) {
        const data = try std.json.Stringify.valueAlloc(a, closure, .{ .whitespace = .indent_2 });
        if (data.len >= 1024 * 1024) return error.LockTooLarge;
        const tmp = ".out/six.lock.tmp";
        try cwd.writeFile(io, .{ .sub_path = tmp, .data = try std.mem.concat(a, u8, &.{ data, "\n" }) });
        try cwd.rename(tmp, cwd, "six.lock", io);
        return log.print("locked {d} packages for {s} in six.lock\n", .{ closure.packages.len, root.id });
    }
    try engine.buildInto(io, a, log, stats, &plan, "package", results[0..plan.tasks.len]);
}
