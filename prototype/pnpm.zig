//! Reads a pnpm v9 lockfile into pinned npm tarballs and sandbox symlinks
//! that reproduce pnpm's isolated `node_modules` layout, without running
//! pnpm or any install scripts. Only the YAML subset pnpm writes is parsed.
const std = @import("std");
const engine = @import("engine.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Download = struct { path: Str, url: Str, integrity: Str, unpack: Str = "tar.gz", strip: u8 = 1, patch_hash: ?Str = null };
/// A `patchedDependencies` entry: the SHA-256 of a patch file, and its path
/// when the lockfile records one (pnpm 9); later pnpm keeps paths in
/// `pnpm-workspace.yaml`.
pub const Patch = struct { key: Str, hash: Str = "", path: ?Str = null };
pub const Link = struct { path: Str, target: Str };
/// A `file:` directory dependency, which pnpm copies into its store entry.
pub const Copy = struct { path: Str, source: Str };
/// A direct dependency whose `package.json` may declare executables, which
/// pnpm links into the importer's `node_modules/.bin`.
pub const Bin = struct { modules: Str, package: Str };
pub const Layout = struct {
    downloads: []Download,
    links: []Link,
    copies: []Copy,
    /// Each importer's `node_modules`, which the downloads and links replace.
    ignore: []Str,
    /// The root importer's direct dependency names.
    direct: []Str,
    /// Importer directories other than the root.
    members: []Str,
    bins: []Bin,
    /// Local directories each importer needs: `workspace:` and `link:`
    /// targets, and the `file:` and `link:` directories its store entries use.
    workspace: []Edge,
    patches: []Patch,
};
pub const Edge = struct { from: Str, to: Str };

pub const Libc = enum { musl, glibc };
/// npm's names for the CPUs actions run on.
pub const Cpu = enum { x64, arm64 };

const Dep = struct { name: Str, ref: Str, optional: bool, dev: bool = false };
const Info = struct { integrity: ?Str = null, tarball: ?Str = null, directory: ?Str = null, supported: bool = true, bin: bool = false };
const Snapshot = struct { deps: std.ArrayList(Dep) = .empty };

fn unquote(text: Str) Str {
    const t = std.mem.trim(u8, text, " ");
    if (t.len >= 2 and (t[0] == '\'' or t[0] == '"') and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    return t;
}

/// Splits `key: value`, where a quoted key may contain ": ".
fn entry(body: Str) !struct { Str, Str } {
    if (body[0] == '\'' or body[0] == '"') {
        const end = std.mem.indexOfScalarPos(u8, body, 1, body[0]) orelse return error.InvalidPnpmLock;
        if (end + 1 >= body.len or body[end + 1] != ':') return error.InvalidPnpmLock;
        return .{ body[1..end], std.mem.trim(u8, body[end + 2 ..], " ") };
    }
    const colon = std.mem.indexOf(u8, body, ": ") orelse if (body[body.len - 1] == ':') body.len - 1 else return error.InvalidPnpmLock;
    return .{ body[0..colon], std.mem.trim(u8, body[colon + 1 ..], " ") };
}

/// Whether a `[a, '!b']` platform list admits `want`.
fn admits(list: Str, want: Str) bool {
    var positive = false;
    var listed = false;
    var items = std.mem.tokenizeScalar(u8, std.mem.trim(u8, list, "[] "), ',');
    while (items.next()) |raw| {
        const item = unquote(raw);
        if (item.len > 0 and item[0] == '!') {
            if (std.mem.eql(u8, item[1..], want)) return false;
        } else {
            positive = true;
            if (std.mem.eql(u8, item, want)) listed = true;
        }
    }
    return !positive or listed;
}

/// `name@version` from a snapshot key that may carry `(peer@x)` suffixes.
fn release(key: Str) Str {
    return key[0 .. std.mem.indexOfScalar(u8, key, '(') orelse key.len];
}

/// The name before the `@` that starts the version, which may be a
/// `file:` path containing `@`.
fn packageName(id: Str) !Str {
    const at = std.mem.indexOfScalarPos(u8, id, 1, '@') orelse return error.InvalidPnpmLock;
    return id[0..at];
}

/// The snapshot a dependency reference selects. An alias refers to another
/// package by its full `name@version`.
fn target(a: Allocator, dep: Dep) !Str {
    if (std.mem.startsWith(u8, dep.ref, "link:")) return error.UnsupportedPnpmDependency;
    if (std.mem.startsWith(u8, dep.ref, "file:")) return std.fmt.allocPrint(a, "{s}@{s}", .{ dep.name, dep.ref });
    const at = std.mem.lastIndexOfScalar(u8, release(dep.ref), '@');
    if (at != null and at.? > 0) return dep.ref;
    return std.fmt.allocPrint(a, "{s}@{s}", .{ dep.name, dep.ref });
}

/// pnpm-style directory name for a snapshot under `node_modules/.pnpm`.
fn flat(a: Allocator, key: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    for (key, 0..) |c, i| switch (c) {
        '/', ':' => try out.append(a, '+'),
        '(' => if (i == 0 or key[i - 1] != ')') try out.append(a, '_'),
        ')' => if (i + 1 < key.len and key[i + 1] == '(') try out.append(a, '_'),
        else => try out.append(a, c),
    };
    if (out.items.len <= 120) return out.items;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    return std.fmt.allocPrint(a, "{s}_{s}", .{ out.items[0..80], std.fmt.bytesToHex(digest, .lower)[0..32] });
}

/// Resolves `.` and `..` in a workspace-relative path that must stay inside.
pub fn normalize(a: Allocator, path: Str) !Str {
    if (path.len > 0 and path[0] == '/' or std.mem.indexOfAny(u8, path, "\\:\x00") != null) return error.UnsupportedPnpmDependency;
    var parts: std.ArrayList(Str) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (!std.mem.eql(u8, part, "..")) try parts.append(a, part) else if (parts.pop() == null) return error.UnsupportedPnpmDependency;
    }
    return std.mem.join(a, "/", parts.items);
}

/// The relative symlink target from a link at `link` to workspace path `to`.
pub fn relative(a: Allocator, link: Str, to: Str) !Str {
    var from: std.ArrayList(Str) = .empty;
    var it = std.mem.tokenizeScalar(u8, std.fs.path.dirnamePosix(link) orelse "", '/');
    while (it.next()) |part| try from.append(a, part);
    var dest: std.ArrayList(Str) = .empty;
    it = std.mem.tokenizeScalar(u8, to, '/');
    while (it.next()) |part| try dest.append(a, part);
    var common: usize = 0;
    while (common < from.items.len and common < dest.items.len and std.mem.eql(u8, from.items[common], dest.items[common])) common += 1;
    var out: std.ArrayList(u8) = .empty;
    for (from.items[common..]) |_| try out.appendSlice(a, "../");
    try out.appendSlice(a, try std.mem.join(a, "/", dest.items[common..]));
    return out.items;
}

fn store(a: Allocator, key: Str) !Str {
    return std.fmt.allocPrint(a, "node_modules/.pnpm/{s}/node_modules/{s}", .{ try flat(a, key), try packageName(release(key)) });
}

fn modules(a: Allocator, importer: Str) !Str {
    return if (std.mem.eql(u8, importer, ".")) "node_modules" else std.fmt.allocPrint(a, "{s}/node_modules", .{importer});
}

/// How pnpm lays out `node_modules` beyond what the lockfile says.
pub const Options = struct {
    /// Since pnpm 12, a store entry's `node_modules/.bin` also holds the
    /// package's own executables.
    own_bins: bool = true,
    /// The C library and CPU of the Node build actions run on, which decide
    /// the optional native packages.
    libc: Libc = .musl,
    cpu: Cpu = .x64,
    /// `hoist-pattern`: names linked in `node_modules/.pnpm/node_modules`,
    /// or null when `hoist` is false.
    private: ?[]const Str = &.{"*"},
    /// `public-hoist-pattern`: names linked in the root `node_modules`.
    public: []const Str = &.{},
    hoist_workspace_packages: bool = true,
};

/// Reads the layout settings from `pnpm-workspace.yaml` and, for those it
/// leaves out, `.npmrc`. A `nodeLinker` other than `isolated` or a custom
/// virtual store directory lays packages out differently, so it is refused.
pub fn options(a: Allocator, workspace: Str, npmrc: Str) !Options {
    var out: Options = .{};
    var private: ?std.ArrayList(Str) = null;
    var public: ?std.ArrayList(Str) = null;
    var enabled: ?bool = null;
    var shamefully = false;
    // .npmrc first, so pnpm-workspace.yaml overrides it.
    var lines = std.mem.splitScalar(u8, npmrc, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        var key = std.mem.trim(u8, line[0..eq], " ");
        const value = unquote(std.mem.trim(u8, line[eq + 1 ..], " "));
        const list = std.mem.endsWith(u8, key, "[]");
        if (list) key = key[0 .. key.len - 2];
        if (std.mem.eql(u8, key, "hoist")) enabled = !std.mem.eql(u8, value, "false");
        if (std.mem.eql(u8, key, "shamefully-hoist")) shamefully = std.mem.eql(u8, value, "true");
        if (std.mem.eql(u8, key, "hoist-workspace-packages")) out.hoist_workspace_packages = !std.mem.eql(u8, value, "false");
        if (std.mem.eql(u8, key, "node-linker") and !std.mem.eql(u8, value, "isolated")) return error.UnsupportedPnpmNodeLinker;
        if (std.mem.eql(u8, key, "virtual-store-dir") and !std.mem.eql(u8, std.mem.trimEnd(u8, value, "/"), "node_modules/.pnpm")) return error.UnsupportedPnpmVirtualStore;
        for ([_]struct { Str, *?std.ArrayList(Str) }{ .{ "hoist-pattern", &private }, .{ "public-hoist-pattern", &public } }) |pair| {
            if (!std.mem.eql(u8, key, pair[0])) continue;
            if (pair[1].* == null or !list) pair[1].* = .empty;
            if (value.len > 0) try pair[1].*.?.append(a, value);
        }
    }
    // pnpm-workspace.yaml: top-level keys, with lists inline or as `- item` lines.
    var current: ?*?std.ArrayList(Str) = null;
    var nested_hoist = false;
    lines = std.mem.splitScalar(u8, workspace, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        const body = std.mem.trimStart(u8, line, " ");
        if (body.len == 0 or body[0] == '#') continue;
        const indent = line.len - body.len;
        if (std.mem.startsWith(u8, body, "- ")) {
            if (current) |list| try list.*.?.append(a, unquote(body[2..]));
            continue;
        }
        const key, const value = entry(body) catch continue;
        if (indent > 0) {
            // pnpm 12's `hoist: { public: [...], private: [...] }`.
            if (!nested_hoist) continue;
            const slot: *?std.ArrayList(Str) = if (std.mem.eql(u8, key, "public")) &public else if (std.mem.eql(u8, key, "private")) &private else continue;
            slot.* = try inlineList(a, value);
            current = slot;
            continue;
        }
        current = null;
        nested_hoist = false;
        if (std.mem.eql(u8, key, "hoist")) {
            if (value.len == 0) {
                nested_hoist = true;
                enabled = true;
            } else enabled = !std.mem.eql(u8, value, "false");
        }
        if (std.mem.eql(u8, key, "shamefullyHoist")) shamefully = std.mem.eql(u8, value, "true");
        if (std.mem.eql(u8, key, "hoistWorkspacePackages")) out.hoist_workspace_packages = !std.mem.eql(u8, value, "false");
        if (std.mem.eql(u8, key, "nodeLinker") and !std.mem.eql(u8, unquote(value), "isolated")) return error.UnsupportedPnpmNodeLinker;
        if (std.mem.eql(u8, key, "virtualStoreDir") and !std.mem.eql(u8, std.mem.trimEnd(u8, unquote(value), "/"), "node_modules/.pnpm")) return error.UnsupportedPnpmVirtualStore;
        const slot: *?std.ArrayList(Str) = if (std.mem.eql(u8, key, "hoistPattern")) &private else if (std.mem.eql(u8, key, "publicHoistPattern")) &public else continue;
        slot.* = try inlineList(a, value);
        current = slot;
    }
    if (private) |list| out.private = list.items;
    if (enabled == false) out.private = null;
    if (public) |list| out.public = list.items;
    if (shamefully) out.public = &.{"*"};
    return out;
}

/// `[a, 'b']`, or an empty list for a block list that follows.
fn inlineList(a: Allocator, value: Str) !std.ArrayList(Str) {
    var list: std.ArrayList(Str) = .empty;
    const inner = std.mem.trim(u8, value, " ");
    if (inner.len == 0) return list;
    if (inner[0] != '[') {
        try list.append(a, unquote(inner));
        return list;
    }
    var items = std.mem.tokenizeScalar(u8, std.mem.trim(u8, inner, "[] "), ',');
    while (items.next()) |item| if (unquote(item).len > 0) try list.append(a, unquote(item));
    return list;
}

/// pnpm's name matcher: `*` matches any run of characters, and `!pattern`
/// excludes; with both kinds, the patterns apply in order.
fn matches(patterns: []const Str, name: Str) bool {
    if (patterns.len == 1 and patterns[0].len > 0 and patterns[0][0] == '!') return !wildcard(patterns[0][1..], name);
    var includes = false;
    var ignores = false;
    for (patterns) |p| if (p.len > 0 and p[0] == '!') {
        ignores = true;
    } else {
        includes = true;
    };
    if (!ignores) {
        for (patterns) |p| if (wildcard(p, name)) return true;
        return false;
    }
    if (!includes) {
        for (patterns) |p| if (wildcard(p[1..], name)) return false;
        return true;
    }
    var matched = false;
    for (patterns) |p| {
        if (p.len > 0 and p[0] == '!') {
            if (wildcard(p[1..], name)) matched = false;
        } else if (!matched and wildcard(p, name)) matched = true;
    }
    return matched;
}

fn wildcard(pattern: Str, name: Str) bool {
    if (pattern.len == 0) return name.len == 0;
    if (pattern[0] == '*') {
        var i: usize = 0;
        while (i <= name.len) : (i += 1) if (wildcard(pattern[1..], name[i..])) return true;
        return false;
    }
    return name.len > 0 and pattern[0] == name[0] and wildcard(pattern[1..], name[1..]);
}

/// `projects.name(dir)` gives a workspace project's package name, which
/// pnpm hoists like a dependency.
pub fn layout(a: Allocator, text: Str, projects: anytype, settings: Options) !Layout {
    const own_bins = settings.own_bins;
    const platform = .{ .os = "linux", .cpu = @tagName(settings.cpu), .libc = @tagName(settings.libc) };
    var packages: std.StringHashMapUnmanaged(Info) = .empty;
    var snapshots: std.StringHashMapUnmanaged(Snapshot) = .empty;
    var importers: std.StringArrayHashMapUnmanaged(std.ArrayList(Dep)) = .empty;
    var section: enum { other, importers, packages, snapshots, patches } = .other;
    var patches: std.ArrayList(Patch) = .empty;
    var direct: ?*std.ArrayList(Dep) = null;
    var group: ?bool = null; // optional dependency group, when collecting
    var dep_name: ?Str = null;
    var dev = false;
    var info: ?*Info = null;
    var snapshot: ?*Snapshot = null;
    var version_seen = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r ");
        const body = std.mem.trimStart(u8, line, " ");
        // Block lists only hold values Six ignores, such as transitivePeerDependencies.
        if (body.len == 0 or body[0] == '#' or std.mem.startsWith(u8, body, "- ")) continue;
        const indent = line.len - body.len;
        const key, const value = try entry(body);
        switch (indent) {
            0 => {
                section = if (std.mem.eql(u8, key, "importers")) .importers else if (std.mem.eql(u8, key, "packages")) .packages else if (std.mem.eql(u8, key, "snapshots")) .snapshots else if (std.mem.eql(u8, key, "patchedDependencies")) .patches else .other;
                if (std.mem.eql(u8, key, "lockfileVersion") and !std.mem.startsWith(u8, unquote(value), "9.")) return error.UnsupportedPnpmLockVersion;
                if (std.mem.eql(u8, key, "lockfileVersion")) version_seen = true;
            },
            2 => switch (section) {
                .importers => {
                    const path = try normalize(a, key);
                    if (path.len > 0) try engine.checkPath(path);
                    direct = (try importers.getOrPutValue(a, if (path.len == 0) "." else path, .empty)).value_ptr;
                    group = null;
                },
                .packages => info = (try packages.getOrPutValue(a, key, .{})).value_ptr,
                .snapshots => {
                    snapshot = (try snapshots.getOrPutValue(a, key, .{})).value_ptr;
                    group = null;
                },
                .patches => try patches.append(a, .{ .key = key, .hash = unquote(value) }),
                .other => {},
            },
            4 => switch (section) {
                .importers => if (direct != null) {
                    group = if (std.mem.eql(u8, key, "optionalDependencies")) true else if (std.mem.eql(u8, key, "dependencies") or std.mem.eql(u8, key, "devDependencies")) false else null;
                    dev = std.mem.eql(u8, key, "devDependencies");
                },
                .packages => if (info) |pkg| {
                    if (std.mem.eql(u8, key, "resolution")) {
                        var fields = std.mem.tokenizeSequence(u8, std.mem.trim(u8, value, "{} "), ", ");
                        while (fields.next()) |field| {
                            const name, const val = try entry(field);
                            if (std.mem.eql(u8, name, "integrity")) pkg.integrity = unquote(val);
                            if (std.mem.eql(u8, name, "tarball")) pkg.tarball = unquote(val);
                            if (std.mem.eql(u8, name, "directory")) pkg.directory = unquote(val);
                        }
                    }
                    if (std.mem.eql(u8, key, "hasBin") and std.mem.eql(u8, value, "true")) pkg.bin = true;
                    inline for (.{ "os", "cpu", "libc" }) |field| {
                        if (std.mem.eql(u8, key, field) and !admits(value, @field(platform, field))) pkg.supported = false;
                    }
                },
                .snapshots => group = if (std.mem.eql(u8, key, "optionalDependencies")) true else if (std.mem.eql(u8, key, "dependencies")) false else null,
                .patches => if (patches.items.len > 0) {
                    const last = &patches.items[patches.items.len - 1];
                    if (std.mem.eql(u8, key, "hash")) last.hash = unquote(value);
                    if (std.mem.eql(u8, key, "path")) last.path = unquote(value);
                },
                .other => {},
            },
            6 => switch (section) {
                .importers => dep_name = if (direct != null and group != null) key else null,
                .snapshots => if (group) |optional| try snapshot.?.deps.append(a, .{ .name = key, .ref = unquote(value), .optional = optional }),
                else => {},
            },
            8 => if (section == .importers and std.mem.eql(u8, key, "version")) {
                if (dep_name) |name| try direct.?.append(a, .{ .name = name, .ref = unquote(value), .optional = group.?, .dev = dev });
            },
            else => {},
        }
    }
    if (!version_seen) return error.UnsupportedPnpmLockVersion;

    var downloads: std.ArrayList(Download) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var copies: std.ArrayList(Copy) = .empty;
    // Local directories each store entry uses directly, by snapshot key.
    var locals: std.StringHashMapUnmanaged(std.ArrayList(Str)) = .empty;
    var names: std.ArrayList(Str) = .empty;
    var ignore: std.ArrayList(Str) = .empty;
    var members: std.ArrayList(Str) = .empty;
    var bins: std.ArrayList(Bin) = .empty;
    var workspace: std.ArrayList(Edge) = .empty;
    var queue: std.ArrayList(Str) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    // Optional packages for other platforms are dropped, as pnpm skips them.
    const Resolve = struct {
        fn edge(al: Allocator, pkgs: *std.StringHashMapUnmanaged(Info), dep: Dep) !?Str {
            const key = try target(al, dep);
            const pkg = pkgs.get(release(key)) orelse return error.MissingPnpmPackage;
            if (dep.optional and !pkg.supported) return null;
            return key;
        }
    };
    for (importers.keys(), importers.values()) |importer, deps| {
        const base = try modules(a, importer);
        try ignore.append(a, base);
        if (!std.mem.eql(u8, importer, ".")) try members.append(a, importer);
        for (deps.items) |dep| {
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ base, dep.name });
            // A workspace dependency links to the other member's directory.
            if (std.mem.startsWith(u8, dep.ref, "link:")) {
                const dir = if (std.mem.eql(u8, importer, ".")) dep.ref[5..] else try std.fmt.allocPrint(a, "{s}/{s}", .{ importer, dep.ref[5..] });
                const member = try normalize(a, dir);
                try links.append(a, .{ .path = path, .target = try relative(a, path, member) });
                try bins.append(a, .{ .modules = base, .package = member });
                try workspace.append(a, .{ .from = importer, .to = if (member.len == 0) "." else member });
                continue;
            }
            const key = try Resolve.edge(a, &packages, dep) orelse continue;
            try links.append(a, .{ .path = path, .target = try relative(a, path, try store(a, key)) });
            if (packages.get(release(key)).?.bin or packages.get(release(key)).?.directory != null) try bins.append(a, .{ .modules = base, .package = try store(a, key) });
            if (std.mem.eql(u8, importer, ".")) try names.append(a, dep.name);
            if ((try seen.getOrPut(a, key)).found_existing) continue;
            try queue.append(a, key);
        }
    }
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const key = queue.items[head];
        const id = release(key);
        const name = try packageName(id);
        const pkg = packages.get(id) orelse return error.MissingPnpmPackage;
        const own = try store(a, key);
        const dir = own[0 .. own.len - name.len - 1];
        const used = (try locals.getOrPutValue(a, key, .empty)).value_ptr;
        // Like pnpm, each store entry's own `node_modules/.bin` holds the
        // executables of its dependencies other than `link:` ones, and its
        // own when it is a `file:` directory or pnpm is 12 or later.
        const nested_bin = try std.fmt.allocPrint(a, "{s}/node_modules", .{own});
        if (pkg.directory != null or own_bins and pkg.bin) try bins.append(a, .{ .modules = nested_bin, .package = own });
        if (pkg.directory) |source| {
            // Paths in the lockfile are relative to its directory.
            const local = try normalize(a, source);
            if (local.len == 0) return error.UnsupportedPnpmDependency;
            try copies.append(a, .{ .path = own, .source = local });
            try used.append(a, local);
        }
        const snap = snapshots.get(key) orelse Snapshot{};
        for (snap.deps.items) |dep| {
            if (std.mem.eql(u8, dep.name, name)) continue;
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, dep.name });
            if (std.mem.startsWith(u8, dep.ref, "link:")) {
                const local = try normalize(a, dep.ref[5..]);
                try links.append(a, .{ .path = path, .target = try relative(a, path, local) });
                try used.append(a, if (local.len == 0) "." else local);
                continue;
            }
            const child = try Resolve.edge(a, &packages, dep) orelse continue;
            try links.append(a, .{ .path = path, .target = try relative(a, path, try store(a, child)) });
            const found = packages.get(release(child)).?;
            if (found.bin or found.directory != null) try bins.append(a, .{ .modules = nested_bin, .package = try store(a, child) });
            if ((try seen.getOrPut(a, child)).found_existing) continue;
            try queue.append(a, child);
        }
        if (pkg.directory != null) continue;
        const tarball = pkg.tarball orelse try std.fmt.allocPrint(a, "https://registry.npmjs.org/{s}/-/{s}-{s}.tgz", .{
            name, name[if (std.mem.indexOfScalar(u8, name, '/')) |slash| slash + 1 else 0..], id[name.len + 1 ..],
        });
        // A patched snapshot carries `(patch_hash=<sha256>)` among its suffixes.
        const patch_hash = if (std.mem.indexOf(u8, key, "(patch_hash=")) |i| blk: {
            const start = i + "(patch_hash=".len;
            const end = std.mem.indexOfScalarPos(u8, key, start, ')') orelse return error.InvalidPnpmLock;
            break :blk key[start..end];
        } else null;
        try downloads.append(a, .{
            .path = own,
            .url = tarball,
            .integrity = pkg.integrity orelse return error.UnpinnedPnpmPackage,
            .patch_hash = patch_hash,
        });
    }
    // An importer reaches the local directories of every store entry it
    // depends on, directly or not, so member builds copy only those.
    if (copies.items.len > 0 or hasLocal(locals)) for (importers.keys(), importers.values()) |importer, deps| {
        var reached: std.StringHashMapUnmanaged(void) = .empty;
        var todo: std.ArrayList(Str) = .empty;
        for (deps.items) |dep| {
            if (std.mem.startsWith(u8, dep.ref, "link:")) continue;
            const key = try Resolve.edge(a, &packages, dep) orelse continue;
            if (!(try reached.getOrPut(a, key)).found_existing) try todo.append(a, key);
        }
        var next: usize = 0;
        while (next < todo.items.len) : (next += 1) {
            const key = todo.items[next];
            if (locals.get(key)) |dirs| for (dirs.items) |local| try workspace.append(a, .{ .from = importer, .to = local });
            const snap = snapshots.get(key) orelse continue;
            for (snap.deps.items) |dep| {
                if (std.mem.startsWith(u8, dep.ref, "link:")) continue;
                const child = try Resolve.edge(a, &packages, dep) orelse continue;
                if (!(try reached.getOrPut(a, child)).found_existing) try todo.append(a, child);
            }
        }
    };
    if (settings.private != null or settings.public.len > 0) try hoist(a, &packages, &snapshots, &importers, &seen, projects, settings, &links, &bins);
    std.mem.sort(Download, downloads.items, {}, struct {
        fn lessThan(_: void, l: Download, r: Download) bool {
            return std.mem.lessThan(u8, l.path, r.path);
        }
    }.lessThan);
    std.mem.sort(Link, links.items, {}, struct {
        fn lessThan(_: void, l: Link, r: Link) bool {
            return std.mem.lessThan(u8, l.path, r.path);
        }
    }.lessThan);
    return .{ .downloads = downloads.items, .links = links.items, .copies = copies.items, .ignore = ignore.items, .direct = names.items, .members = members.items, .bins = bins.items, .workspace = workspace.items, .patches = patches.items };
}

const hoisted_modules = "node_modules/.pnpm/node_modules";

/// pnpm's default `hoist-pattern: ['*']`: links in `node_modules/.pnpm/node_modules`
/// let store packages resolve dependencies they never declared, and its
/// `.bin` holds their executables. This mirrors pnpm's graph walker: every
/// importer's direct dependencies first, then workspace projects by name,
/// then transitive dependencies by depth and store directory, with the first
/// claim of a name winning. The root's direct dependencies are never hoisted.
fn hoist(
    a: Allocator,
    packages: *std.StringHashMapUnmanaged(Info),
    snapshots: *std.StringHashMapUnmanaged(Snapshot),
    importers: *std.StringArrayHashMapUnmanaged(std.ArrayList(Dep)),
    installed: *std.StringHashMapUnmanaged(void),
    projects: anytype,
    settings: Options,
    links: *std.ArrayList(Link),
    bins: *std.ArrayList(Bin),
) !void {
    const Child = struct { alias: Str, key: Str };
    const Graph = struct {
        fn ordered(al: Allocator, deps: []const Dep, comptime direct: bool) ![]Child {
            var out: std.ArrayList(Child) = .empty;
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            // pnpm orders importers' devDependencies, dependencies, then
            // optionalDependencies, and snapshots' dependencies before
            // optionalDependencies, each by name.
            for ([_]u2{ 0, 1, 2 }) |rank| {
                var group: std.ArrayList(Dep) = .empty;
                for (deps) |dep| {
                    const of: u2 = if (dep.optional) 2 else if (direct and dep.dev) 0 else 1;
                    if (of == rank and !std.mem.startsWith(u8, dep.ref, "link:")) try group.append(al, dep);
                }
                std.mem.sort(Dep, group.items, {}, struct {
                    fn lessThan(_: void, l: Dep, r: Dep) bool {
                        return std.mem.lessThan(u8, l.name, r.name);
                    }
                }.lessThan);
                for (group.items) |dep| if (!(try seen.getOrPut(al, dep.name)).found_existing)
                    try out.append(al, .{ .alias = dep.name, .key = try target(al, dep) });
            }
            return out.items;
        }
    };
    const Entry = struct { depth: i32, sort: Str, children: []const Child };
    var children: std.StringHashMapUnmanaged([]Child) = .empty;
    var keys = snapshots.keyIterator();
    while (keys.next()) |key| if (packages.contains(release(key.*)))
        try children.put(a, key.*, try Graph.ordered(a, snapshots.get(key.*).?.deps.items, false));

    var order: std.ArrayList(Str) = .empty;
    try order.appendSlice(a, importers.keys());
    std.mem.sort(Str, order.items, {}, struct {
        fn lessThan(_: void, l: Str, r: Str) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.lessThan);
    var merged: std.ArrayList(Child) = .empty;
    var merged_names: std.StringHashMapUnmanaged(void) = .empty;
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    var direct_nodes: std.ArrayList(Str) = .empty;
    for (order.items) |importer| for (try Graph.ordered(a, importers.get(importer).?.items, true)) |child| {
        if (!(try merged_names.getOrPut(a, child.alias)).found_existing) try merged.append(a, child);
    };
    for (order.items) |importer| for (try Graph.ordered(a, importers.get(importer).?.items, true)) |child| {
        if (children.contains(child.key) and !(try visited.getOrPut(a, child.key)).found_existing) try direct_nodes.append(a, child.key);
    };

    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(a, .{ .depth = -1, .sort = "", .children = merged.items });
    const Step = struct { nodes: []const Str, depth: i32 };
    var steps: std.ArrayList(Step) = .empty;
    if (direct_nodes.items.len > 0) try steps.append(a, .{ .nodes = direct_nodes.items, .depth = 0 });
    while (steps.pop()) |step| {
        for (step.nodes) |node| try entries.append(a, .{ .depth = step.depth, .sort = try flat(a, node), .children = children.get(node).? });
        var next: std.ArrayList(Step) = .empty;
        for (step.nodes) |node| {
            var found: std.ArrayList(Str) = .empty;
            for (children.get(node).?) |child| {
                if (children.contains(child.key) and !(try visited.getOrPut(a, child.key)).found_existing) try found.append(a, child.key);
            }
            if (found.items.len > 0) try next.append(a, .{ .nodes = found.items, .depth = step.depth + 1 });
        }
        var i = next.items.len;
        while (i > 0) : (i -= 1) try steps.append(a, next.items[i - 1]);
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lessThan(_: void, l: Entry, r: Entry) bool {
            if (l.depth != r.depth) return l.depth < r.depth;
            return std.mem.lessThan(u8, l.sort, r.sort);
        }
    }.lessThan);

    var claimed: std.StringHashMapUnmanaged(void) = .empty;
    if (importers.get(".")) |root| for (try Graph.ordered(a, root.items, true)) |child| try claimed.put(a, try std.ascii.allocLowerString(a, child.alias), {});
    var projects_done = false;
    for (entries.items) |walked| {
        if (!projects_done and walked.depth >= 0) {
            if (settings.hoist_workspace_packages) try hoistProjects(a, order.items, projects, settings, &claimed, links);
            projects_done = true;
        }
        for (walked.children) |child| {
            const into = place(settings, child.alias) orelse continue;
            const lower = try std.ascii.allocLowerString(a, child.alias);
            if (claimed.contains(lower)) continue;
            // A skipped optional package, or one Six never installs, leaves
            // the name for a later candidate.
            const info = packages.get(release(child.key)) orelse continue;
            if (!info.supported or !installed.contains(child.key) or !children.contains(child.key)) continue;
            try claimed.put(a, lower, {});
            const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ into, child.alias });
            try links.append(a, .{ .path = path, .target = try relative(a, path, try store(a, child.key)) });
            if (info.bin or info.directory != null) try bins.append(a, .{ .modules = into, .package = try store(a, child.key) });
        }
    }
    if (!projects_done and settings.hoist_workspace_packages) try hoistProjects(a, order.items, projects, settings, &claimed, links);
}

/// Where the patterns hoist `alias`: public patterns win over private ones.
fn place(settings: Options, alias: Str) ?Str {
    if (matches(settings.public, alias)) return "node_modules";
    if (settings.private) |private| if (matches(private, alias)) return hoisted_modules;
    return null;
}

fn hoistProjects(a: Allocator, importers: []const Str, projects: anytype, settings: Options, claimed: *std.StringHashMapUnmanaged(void), links: *std.ArrayList(Link)) !void {
    for (importers) |dir| {
        if (std.mem.eql(u8, dir, ".")) continue;
        const name = (try projects.name(dir)) orelse continue;
        const into = place(settings, name) orelse continue;
        const lower = try std.ascii.allocLowerString(a, name);
        if ((try claimed.getOrPut(a, lower)).found_existing) continue;
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ into, name });
        try links.append(a, .{ .path = path, .target = try relative(a, path, dir) });
    }
}

fn hasLocal(locals: std.StringHashMapUnmanaged(std.ArrayList(Str))) bool {
    var it = locals.valueIterator();
    while (it.next()) |dirs| if (dirs.items.len > 0) return true;
    return false;
}

/// The `patchedDependencies` paths a `pnpm-workspace.yaml` lists, as
/// `name@version: patches/name@version.patch` entries.
pub fn workspacePatches(a: Allocator, text: Str) ![]Patch {
    var patches: std.ArrayList(Patch) = .empty;
    var inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r ");
        const body = std.mem.trimStart(u8, line, " ");
        if (body.len == 0 or body[0] == '#') continue;
        if (body.len == line.len) {
            inside = std.mem.eql(u8, line, "patchedDependencies:");
            continue;
        }
        if (!inside) continue;
        const key, const value = try entry(body);
        try patches.append(a, .{ .key = key, .path = unquote(value) });
    }
    return patches.items;
}
