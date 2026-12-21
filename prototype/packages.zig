//! Workspace packages lower to ordinary actions. Only trusted manifests supply
//! commands and paths; a scanner can request names and versions, nothing else.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");
const pnpm = @import("pnpm.zig");
const patch = @import("patch.zig");
const packlist = @import("packlist.zig");
const Str = []const u8;
const Version = std.SemanticVersion;
const Allocator = std.mem.Allocator;
const native = std.meta.stringToEnum(engine.Platform, engine.native).?;
/// The CPU sandboxes run binaries for: the host's.
const host_cpu: pnpm.Cpu = if (builtin.cpu.arch == .aarch64) .arm64 else .x64;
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
        try index.fetch(io, a, log, offline, true);
        return readJson([]const Manifest, io, a, log, try index.cachePath(a));
    }

    fn checkSource(self: Registry, url: Str) !void {
        const authority = self.url["https://".len..];
        const end = std.mem.findAny(u8, authority, "/?#") orelse authority.len;
        const origin = self.url[0 .. "https://".len + end];
        if (url.len <= origin.len or !std.mem.startsWith(u8, url, origin) or url[origin.len] != '/') return error.ForeignRegistrySource;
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
    /// A pnpm lockfile in this package whose packages become downloads,
    /// links and ignored `node_modules` directories when Six loads it.
    pnpm: ?Str = null,
    dependencies: []const Requirement = &.{},
    discover: ?Recipe = null,
    build: Recipe,
    /// Named alternatives to the root package's `build`, run by `six run NAME`.
    tasks: ?std.json.ArrayHashMap(Recipe) = null,
};
const Download = struct {
    path: Str,
    url: Str,
    /// Exactly one pin: lowercase hex SHA-256, or npm's `sha512-<base64>` integrity.
    sha256: ?Str = null,
    integrity: ?Str = null,
    /// "tar.gz": after verifying the archive, mount its files as a tree.
    unpack: ?Str = null,
    /// Leading path components to drop from each archive entry.
    strip: ?u8 = null,
    /// A git-style diff applied to the unpacked tree, such as a pnpm patch,
    /// relative to the workspace root and pinned by its SHA-256.
    patch: ?Str = null,
    patch_sha256: ?Str = null,

    /// Names the pinned bytes: the SHA-256 hex digest, or `sha512-` and hex.
    fn key(self: Download, a: Allocator) !Str {
        if (self.sha256) |hex| {
            if (self.integrity != null or hex.len != 64) return error.InvalidChecksum;
            for (hex) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidChecksum;
            return hex;
        }
        return std.fmt.allocPrint(a, "sha512-{s}", .{std.fmt.bytesToHex(try self.sha512(), .lower)});
    }

    fn sha512(self: Download) ![64]u8 {
        const sri = self.integrity orelse return error.InvalidChecksum;
        if (self.sha256 != null or !std.mem.startsWith(u8, sri, "sha512-")) return error.InvalidChecksum;
        const decoder = std.base64.standard.Decoder;
        var digest: [64]u8 = undefined;
        if ((decoder.calcSizeForSlice(sri[7..]) catch return error.InvalidChecksum) != digest.len) return error.InvalidChecksum;
        decoder.decode(&digest, sri[7..]) catch return error.InvalidChecksum;
        return digest;
    }

    fn cachePath(self: Download, a: Allocator) !Str {
        return std.fmt.allocPrint(a, ".out/sources/{s}", .{try self.key(a)});
    }

    /// What recipes mount at `path`: the file, or the tree unpacked from it.
    fn sourcePath(self: Download, a: Allocator) !Str {
        if (self.unpack == null) return self.cachePath(a);
        if (self.patch_sha256) |hash| return std.fmt.allocPrint(a, ".out/sources/{s}-{d}-patch-{s}", .{ try self.key(a), self.strip orelse 0, hash });
        return std.fmt.allocPrint(a, ".out/sources/{s}-{d}", .{ try self.key(a), self.strip orelse 0 });
    }

    /// Names the verified bytes, and the unpacked tree derived from them.
    fn identity(self: Download, a: Allocator) !Str {
        const pin = if (self.sha256 != null) try std.fmt.allocPrint(a, "sha256:{s}", .{try self.key(a)}) else try self.key(a);
        if (self.unpack) |format| {
            const patched = if (self.patch_sha256) |hash| try std.fmt.allocPrint(a, " patch=sha256:{s} patch-v1", .{hash}) else "";
            return std.fmt.allocPrint(a, "{s} {s} strip={d} unpack-v1{s}", .{ pin, format, self.strip orelse 0, patched });
        }
        return pin;
    }

    fn same(self: Download, other: Download) bool {
        return std.mem.eql(u8, self.path, other.path) and std.mem.eql(u8, self.url, other.url) and
            std.mem.eql(u8, self.sha256 orelse "", other.sha256 orelse "") and
            std.mem.eql(u8, self.integrity orelse "", other.integrity orelse "") and (self.strip orelse 0) == (other.strip orelse 0) and
            std.mem.eql(u8, self.unpack orelse "", other.unpack orelse "") and
            std.mem.eql(u8, self.patch orelse "", other.patch orelse "") and std.mem.eql(u8, self.patch_sha256 orelse "", other.patch_sha256 orelse "");
    }

    /// The patch file's bytes, after checking them against `patch_sha256`.
    fn patchText(self: Download, io: std.Io, a: Allocator) !?Str {
        const path = self.patch orelse return if (self.patch_sha256 != null) error.InvalidPatchPin else null;
        const hash = self.patch_sha256 orelse return error.InvalidPatchPin;
        try engine.checkPath(path);
        if (self.unpack == null) return error.PatchWithoutUnpack;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024));
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), hash)) return error.PatchChecksumMismatch;
        return text;
    }

    /// Unpacks the verified archive into a fresh tree, then renames it into
    /// place. Only directories and regular files with checked relative paths
    /// are created; links and special entries fail.
    fn extract(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer) !void {
        const cwd = std.Io.Dir.cwd();
        const tree = try self.sourcePath(a);
        // `<tree>.exec` lists the entries that had the execute bit, which a
        // Windows drive cannot record. A tree without one is unpacked again.
        const modes = try std.fmt.allocPrint(a, "{s}.exec", .{tree});
        if (cwd.access(io, modes, .{})) |_| return else |_| try cwd.deleteTree(io, tree);
        var exec_list: std.ArrayList(u8) = .empty;
        const tmp = ".out/sources/.unpacking";
        try cwd.deleteTree(io, tmp);
        defer cwd.deleteTree(io, tmp) catch {};
        try cwd.createDirPath(io, tmp);
        var root = try cwd.openDir(io, tmp, .{});
        defer root.close(io);
        const archive = try cwd.openFile(io, try self.cachePath(a), .{});
        defer archive.close(io);
        var read_buffer: [64 * 1024]u8 = undefined;
        var reader = archive.readerStreaming(io, &read_buffer);
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        var gzip = std.compress.flate.Decompress.init(&reader.interface, .gzip, window);
        var names: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var links: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var entries = std.tar.Iterator.init(&gzip.reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
        var budget: u64 = 1024 * 1024 * 1024;
        while (try entries.next()) |entry| {
            // Like tar, treat `.` and empty components as no-ops, never `..`.
            var parts: std.ArrayList(Str) = .empty;
            var it = std.mem.tokenizeScalar(u8, entry.name, '/');
            while (it.next()) |part| if (!std.mem.eql(u8, part, ".")) try parts.append(a, part);
            const strip = @min(self.strip orelse 0, parts.items.len);
            const name = try std.mem.join(a, "/", parts.items[strip..]);
            if (name.len == 0) {
                if (entry.kind == .directory) continue;
                return error.ArchiveEntryOutsideStrip;
            }
            engine.checkPath(name) catch |err| {
                try log.print("unsafe archive entry {s} in {s}\n", .{ entry.name, self.path });
                return err;
            };
            switch (entry.kind) {
                .directory => try root.createDirPath(io, name),
                .file => {
                    if (entry.size > budget) return error.ArchiveTooLarge;
                    budget -= entry.size;
                    if (std.fs.path.dirname(name)) |parent| try root.createDirPath(io, parent);
                    const permissions: std.Io.File.Permissions = if (entry.mode & 0o100 != 0) .executable_file else .default_file;
                    if (entry.mode & 0o100 != 0) try exec_list.print(a, "{s}\n", .{name});
                    // As with tar, a repeated entry replaces the earlier file.
                    const file = root.createFile(io, name, .{ .exclusive = true, .permissions = permissions }) catch |err| switch (err) {
                        error.PathAlreadyExists => replace: {
                            try root.deleteFile(io, name);
                            break :replace try root.createFile(io, name, .{ .exclusive = true, .permissions = permissions });
                        },
                        else => return err,
                    };
                    defer file.close(io);
                    var write_buffer: [64 * 1024]u8 = undefined;
                    var writer = file.writerStreaming(io, &write_buffer);
                    try entries.streamRemaining(entry, &writer.interface);
                    try writer.interface.flush();
                },
                .sym_link => {
                    try log.print("archive link {s} in {s} is unsupported\n", .{ entry.name, self.path });
                    return error.UnsupportedArchiveEntry;
                },
            }
        }
        if (try self.patchText(io, a)) |text| {
            const added = patch.apply(io, a, root, text) catch |err| {
                try log.print("patch {s} does not apply to {s}\n", .{ self.patch.?, self.path });
                return err;
            };
            for (added) |name| try exec_list.print(a, "{s}\n", .{name});
        }
        try cwd.rename(tmp, cwd, tree, io);
        var staged = try cwd.createFileAtomic(io, modes, .{ .replace = true });
        defer staged.deinit(io);
        try staged.file.writeStreamingAll(io, exec_list.items);
        try staged.replace(io);
        try log.print("unpacked {s}: {s}\n", .{ self.path, tree });
    }

    /// The unpacked entries that had the execute bit, which only Windows needs.
    fn executables(self: Download, io: std.Io, a: Allocator) ![]const Str {
        if (builtin.os.tag != .windows or self.unpack == null) return &.{};
        const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.exec", .{try self.sourcePath(a)}), a, .limited(16 * 1024 * 1024));
        var names: std.ArrayList(Str) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try names.append(a, line);
        return names.items;
    }

    fn verify(self: Download, io: std.Io, path: Str) !void {
        const cwd = std.Io.Dir.cwd();
        try engine.requireRegular(io, path);
        const a = std.heap.page_allocator;
        const bytes = try cwd.readFileAlloc(io, path, a, .limited(64 * 1024 * 1024));
        defer a.free(bytes);
        if (self.sha256) |hex| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), hex)) return error.SourceChecksumMismatch;
        } else {
            var digest: [64]u8 = undefined;
            std.crypto.hash.sha2.Sha512.hash(bytes, &digest, .{});
            if (!std.mem.eql(u8, &digest, &try self.sha512())) return error.SourceChecksumMismatch;
        }
    }

    fn fetch(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, offline: bool, registry: bool) !void {
        const cwd = std.Io.Dir.cwd();
        try engine.checkPath(self.path);
        // `file:` names an archive in the workspace, such as a pnpm `file:` tarball.
        const local = if (std.mem.startsWith(u8, self.url, "file:")) self.url[5..] else null;
        if (local) |path| {
            if (registry) return error.InvalidSourceUrl;
            try engine.checkPath(path);
        } else if (!std.mem.startsWith(u8, self.url, "https://") or std.mem.indexOfScalar(u8, self.url, 0) != null) return error.InvalidSourceUrl;
        _ = try self.key(a);
        if (self.unpack) |format| if (!std.mem.eql(u8, format, "tar.gz")) return error.UnsupportedArchive;
        if (self.unpack == null and self.strip != null) return error.StripWithoutUnpack;
        // A workspace archive must still match its pin, even when cached.
        if (local) |path| self.verify(io, path) catch |err| {
            try log.print("{s} does not match pnpm-lock.yaml; run pnpm install\n", .{path});
            return err;
        };
        const dest = try self.cachePath(a);
        if (self.verify(io, dest)) |_| {
            if (self.unpack != null) try self.extract(io, a, log);
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.SourceChecksumMismatch, error.StreamTooLong => if (offline) return err else try cwd.deleteFile(io, dest),
            else => return err,
        }
        if (offline and local == null) {
            try log.print("missing cached source {s}: {s}\n", .{ self.path, dest });
            return error.OfflineCacheMiss;
        }
        try cwd.createDirPath(io, ".out/sources");
        const tmp = ".out/sources/.partial";
        try cwd.deleteTree(io, tmp);
        defer cwd.deleteFile(io, tmp) catch {};
        if (local) |path| {
            try cwd.copyFile(path, cwd, tmp, io, .{});
            try self.verify(io, tmp);
            try cwd.rename(tmp, cwd, dest, io);
            if (self.unpack != null) try self.extract(io, a, log);
            return;
        }
        try log.print("fetching {s}: {s}\n", .{ self.path, dest });
        try log.flush();
        var child = try std.process.spawn(io, .{
            .argv = &.{ try engine.systemTool(a, "curl"), "-q", "-fsSL", "--globoff", "--proto", "=https", "--proto-redir", "=https", "--max-redirs", if (registry) "0" else "50", "--max-time", "120", "--max-filesize", "67108864", "-o", tmp, "--", self.url },
            .stdin = .ignore,
        });
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) return error.SourceFetchFailed;
        try self.verify(io, tmp);
        try cwd.rename(tmp, cwd, dest, io);
        if (self.unpack != null) try self.extract(io, a, log);
    }
};
const Link = struct { path: Str, target: Str };
const Copy = struct { path: Str, source: Str, exclude: []const Str };
const Shim = struct { path: Str, script: Str };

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
    /// The manifest as written, before a pnpm lockfile extends it.
    declared: Manifest,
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
    /// The downloads on the other CPU, which six.lock records too, when a
    /// pnpm layout makes them differ.
    other_downloads: ?[]const Download = null,
    /// Dependencies from a pnpm lockfile that may add `node_modules/.bin` links.
    bins: []const pnpm.Bin = &.{},
    /// `node_modules/.bin` scripts computed from `bins`.
    shims: []const Shim = &.{},
    /// Local directories copied into the dependency store, such as pnpm's
    /// `file:` dependencies, without the files `npm pack` would leave out.
    copies: []const Copy = &.{},
    /// Workspace members among the dependencies, by name. Besides
    /// `deps/<name>`, each one's `dist` mounts in its directory, and the files
    /// it generated elsewhere there overlay the copied sources.
    mounts: std.StringHashMapUnmanaged(Mount) = .empty,
    /// A workspace member built from another package's pnpm lockfile, which
    /// pins the downloads. It also publishes the files it generated.
    derived: bool = false,

    const Mount = struct { dir: Str, dist: Str };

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

    fn task(self: Package, io: std.Io, a: Allocator, recipe: Recipe, discovery: bool, deps: []const Str, target: engine.Platform) !engine.Task {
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
                try inputs.append(a, .{ .path = download.path, .source = try download.sourcePath(a), .digest = try download.identity(a), .executables = try download.executables(io, a) });
            }
            for (self.manifest.links) |link| {
                if (!covers(source, link.path)) continue;
                try engine.checkPath(link.path);
                pinned = pinned or std.mem.eql(u8, link.path, source);
                try inputs.append(a, .{ .path = link.path, .link = link.target });
            }
            for (self.copies) |copy| {
                if (!covers(source, copy.path)) continue;
                pinned = pinned or std.mem.eql(u8, copy.path, source);
                try inputs.append(a, .{ .path = copy.path, .source = try self.local(a, copy.source), .exclude = copy.exclude });
            }
            for (self.shims) |shim| {
                if (!covers(source, shim.path)) continue;
                pinned = pinned or std.mem.eql(u8, shim.path, source);
                try inputs.append(a, .{ .path = shim.path, .script = shim.script });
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
            if (self.mounts.get(name)) |m| try inputs.appendSlice(a, &.{
                .{ .path = m.dist, .producer = id, .output = "result" },
                .{ .path = m.dir, .producer = id, .output = "generated", .overlay = true },
            });
        }
        const argv = try a.dupe(Str, recipe.argv);
        var output = native;
        for (argv) |*arg| {
            if (std.mem.indexOf(u8, arg.*, "{target}") == null) continue;
            if (!discovery) output = target;
            arg.* = try std.mem.replaceOwned(u8, a, arg.*, "{target}", output.triple());
        }
        return .{
            .name = if (discovery) try std.fmt.allocPrint(a, "discover:{s}", .{self.id}) else self.id,
            .group = if (discovery) "discovery" else "package",
            .build = engine.native,
            .host = engine.native,
            .target = @tagName(output),
            .deps = deps,
            .action = .{
                .toolchain = if (std.mem.eql(u8, recipe.toolchain, "bootstrap.lock")) bootstrap_lock else try hostLock(io, a, recipe.toolchain),
                .argv = argv,
                .env = recipe.env,
                .inputs = inputs.items,
                .outputs = if (discovery) &.{.{ .name = "deps.json", .path = "deps.json" }} else if (self.derived)
                    try a.dupe(engine.Output, &.{ .{ .name = "result", .path = "result", .mount = recipe.output }, .{ .name = "generated", .path = "generated" } })
                else
                    try a.dupe(engine.Output, &.{.{ .name = "result", .path = "result", .mount = recipe.output }}),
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
        /// The downloads on x86-64 hosts.
        downloads: ?[]const Download = null,
        /// The downloads on ARM64 hosts when they differ, such as a pnpm
        /// layout's native packages.
        aarch64: ?[]const Download = null,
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
            const locked = (if (host_cpu == .arm64) p.aarch64 orelse p.downloads else p.downloads) orelse &.{};
            if (!pkg.derived) {
                if (locked.len != downloads.len) return error.StaleLock;
                for (locked, downloads) |old, d| if (!old.same(d)) return error.StaleLock;
            } else if (locked.len != 0) return error.StaleLock;
        }
        pkg.pin = pin;
        for (downloads, 0..) |d, i| {
            for (downloads[0..i]) |other| if (std.mem.eql(u8, other.path, d.path)) return error.DuplicateInputPath;
            if (pkg.remote) try self.registry.?.checkSource(d.url);
            // Lockfile imports mount one archive at many paths; check it once.
            if ((try self.fetched.getOrPut(self.a, try d.sourcePath(self.a))).found_existing) continue;
            try d.fetch(self.io, self.a, self.log, self.offline, pkg.remote);
        }
        try binLinks(self.io, self.a, pkg);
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
        var task = try pkg.task(self.io, self.a, recipe, scan, deps, self.target);
        if (named) task.name = try std.fmt.allocPrint(self.a, "{s}:{s}", .{ pkg.id, self.task_name.? });
        const toolchain = task.action.?.toolchain;
        if (!self.toolchains.contains(toolchain)) {
            try engine.provision(self.io, self.a, self.log, toolchain, self.offline);
            try self.toolchains.put(self.a, toolchain, {});
        }
        // Dependencies keep their stable `result` name for artifact mounts.
        if (pkg == root and !scan and !named and (self.target == .@"windows-x86_64" or self.target == .@"windows-aarch64")) {
            task.action.?.outputs = &.{.{ .name = "result.exe", .path = "result", .mount = recipe.output }};
        }
        try self.tasks.append(self.a, task);
        try self.scheduler.append(self.tasks.items, ids, scan or !self.discovery_only);
        self.scanners[index] = if (scan) pkg else null;
        if (scan) {
            pkg.state = .scanning;
            return;
        }
        if (pkg.pin) |p| if (p.dependencies.len != deps.len) return error.StaleLock;
        const here = pkg.manifest.downloads;
        const other = pkg.other_downloads orelse here;
        const x64, const arm64 = if (host_cpu == .arm64) .{ other, here } else .{ here, other };
        const same = x64.len == arm64.len and for (x64, arm64) |l, r| {
            if (!l.same(r)) break false;
        } else true;
        pkg.entry = .{ .id = pkg.id, .path = pkg.dir, .dependencies = deps, .downloads = if (x64.len == 0 or pkg.derived) null else x64, .aarch64 = if (same or pkg.derived) null else arm64 };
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

fn convert(a: Allocator, found: pnpm.Layout, prefix: Str) !struct { []Download, []Link, []Copy, []Str, []pnpm.Bin } {
    const at = struct {
        fn path(al: Allocator, dir: Str, p: Str) !Str {
            return if (dir.len == 0) p else std.fs.path.join(al, &.{ dir, p });
        }
    };
    const downloads = try a.alloc(Download, found.downloads.len);
    for (found.downloads, downloads) |d, *out| out.* = .{ .path = try at.path(a, prefix, d.path), .url = if (std.mem.startsWith(u8, d.url, "file:"))
        try std.fmt.allocPrint(a, "file:{s}", .{try at.path(a, prefix, try pnpm.normalize(a, d.url[5..]))})
    else
        d.url, .integrity = d.integrity, .unpack = d.unpack, .strip = d.strip, .patch_sha256 = d.patch_hash };
    const links = try a.alloc(Link, found.links.len);
    for (found.links, links) |l, *out| out.* = .{ .path = try at.path(a, prefix, l.path), .target = l.target };
    const copies = try a.alloc(Copy, found.copies.len);
    for (found.copies, copies) |c, *out| out.* = .{ .path = try at.path(a, prefix, c.path), .source = try at.path(a, prefix, c.source), .exclude = &.{} };
    const ignore = try a.alloc(Str, found.ignore.len);
    for (found.ignore, ignore) |dir, *out| out.* = try at.path(a, prefix, dir);
    const bins = try a.alloc(pnpm.Bin, found.bins.len);
    for (found.bins, bins) |b, *out| out.* = .{ .modules = try at.path(a, prefix, b.modules), .package = try at.path(a, prefix, b.package) };
    return .{ downloads, links, copies, ignore, bins };
}

/// Points each patched download at its patch file: the path the lockfile
/// records (pnpm 9), else the one `pnpm-workspace.yaml` or `package.json`'s
/// `pnpm.patchedDependencies` gives for the same key.
fn patchPaths(io: std.Io, a: Allocator, log: *std.Io.Writer, pkg: *Package, found: pnpm.Layout, prefix: Str, downloads: []Download) !void {
    var listed: []const pnpm.Patch = &.{};
    for (downloads) |*d| {
        const hash = d.patch_sha256 orelse continue;
        const entry = for (found.patches) |p| {
            if (std.mem.eql(u8, p.hash, hash)) break p;
        } else return error.InvalidPnpmLock;
        const path = entry.path orelse blk: {
            if (listed.len == 0) {
                const yaml = std.Io.Dir.cwd().readFileAlloc(io, try pkg.local(a, try std.fs.path.join(a, &.{ prefix, "pnpm-workspace.yaml" })), a, .limited(1024 * 1024)) catch "";
                listed = try pnpm.workspacePatches(a, yaml);
                const Info = struct { pnpm: ?struct { patchedDependencies: ?std.json.ArrayHashMap(Str) = null } = null };
                const json = std.Io.Dir.cwd().readFileAlloc(io, try pkg.local(a, try std.fs.path.join(a, &.{ prefix, "package.json" })), a, .limited(1024 * 1024)) catch "{}";
                const info = std.json.parseFromSliceLeaky(Info, a, json, .{ .ignore_unknown_fields = true }) catch Info{};
                if (info.pnpm) |config| if (config.patchedDependencies) |map| for (map.map.keys(), map.map.values()) |key, value| {
                    listed = try std.mem.concat(a, pnpm.Patch, &.{ listed, &.{.{ .key = key, .path = value }} });
                };
            }
            for (listed) |p| if (std.mem.eql(u8, p.key, entry.key)) break :blk p.path.?;
            try log.print("no patch file for {s} in pnpm-workspace.yaml or package.json\n", .{entry.key});
            return error.MissingPnpmPatch;
        };
        // six.lock records this path, so it uses `/` on every host.
        const joined = if (prefix.len == 0) path else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, path });
        const relative = pnpm.normalize(a, joined) catch return error.InvalidPatchPath;
        d.patch = if (std.mem.eql(u8, pkg.dir, ".")) relative else try std.fmt.allocPrint(a, "{s}/{s}", .{ pkg.dir, relative });
        // A patch edited since `pnpm install` no longer matches the lockfile.
        _ = d.patchText(io, a) catch |err| {
            try log.print("patch {s} does not match pnpm-lock.yaml; run pnpm install\n", .{d.patch.?});
            return err;
        };
    }
}

/// The layout settings of the pnpm project at `root`: its hoisting settings,
/// and whether its pnpm puts a package's own executables in its store
/// entry's `.bin`, which pnpm 12 does and earlier releases don't. Without a
/// `packageManager` pin, Six follows current pnpm.
fn layoutOptions(io: std.Io, a: Allocator, root: Str, libc: pnpm.Libc) !pnpm.Options {
    const read = struct {
        fn file(i: std.Io, al: Allocator, dir: Str, name: Str) Str {
            const path = std.fs.path.join(al, &.{ dir, name }) catch return "";
            return std.Io.Dir.cwd().readFileAlloc(i, path, al, .limited(1024 * 1024)) catch "";
        }
    };
    var out = try pnpm.options(a, read.file(io, a, root, "pnpm-workspace.yaml"), read.file(io, a, root, ".npmrc"));
    if (pnpmMajor(io, a, root)) |major| out.own_bins = major >= 12;
    out.libc = libc;
    return out;
}

/// The C library of the Node build the recipes' toolchains pin: glibc for an
/// official nodejs.org build, musl for the unofficial musl build or when no
/// toolchain pins Node. The recipes of a package share one `node_modules`, so
/// they must agree.
fn nodeLibc(io: std.Io, a: Allocator, manifest: Manifest, cpu: pnpm.Cpu) !pnpm.Libc {
    var found: ?pnpm.Libc = null;
    var recipes: std.ArrayList(Recipe) = .empty;
    try recipes.append(a, manifest.build);
    if (manifest.tasks) |tasks| try recipes.appendSlice(a, tasks.map.values());
    for (recipes.items) |recipe| {
        const libc = try toolchainLibc(io, a, try lockFor(io, a, recipe.toolchain, cpu)) orelse continue;
        if (found != null and found.? != libc) return error.MixedNodeLibc;
        found = libc;
    }
    return found orelse .musl;
}

fn toolchainLibc(io: std.Io, a: Allocator, lock: Str) !?pnpm.Libc {
    const text = std.Io.Dir.cwd().readFileAlloc(io, lock, a, .limited(64 * 1024)) catch return null;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const url = line[(std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue) + 1 ..];
        const file = url[(std.mem.lastIndexOfScalar(u8, url, '/') orelse continue) + 1 ..];
        if (!std.mem.startsWith(u8, file, "node-v")) continue;
        for ([_]Str{ "x64", "arm64" }) |cpu| {
            if (std.mem.endsWith(u8, file, try std.fmt.allocPrint(a, "-linux-{s}-musl.tar.xz", .{cpu}))) return .musl;
            if (std.mem.endsWith(u8, file, try std.fmt.allocPrint(a, "-linux-{s}.tar.xz", .{cpu}))) return .glibc;
        }
    }
    return null;
}

/// The toolchain lock that stands for `lock` on `cpu`: on ARM64, its
/// `-aarch64` sibling, such as node-aarch64.lock, when the workspace has one.
fn lockFor(io: std.Io, a: Allocator, lock: Str, cpu: pnpm.Cpu) !Str {
    if (cpu != .arm64 or !std.mem.endsWith(u8, lock, ".lock")) return lock;
    const sibling = try std.fmt.allocPrint(a, "{s}-aarch64.lock", .{lock[0 .. lock.len - ".lock".len]});
    std.Io.Dir.cwd().access(io, sibling, .{}) catch return lock;
    return sibling;
}

/// The toolchain an action on this host runs. An x86-64 Node lock without an
/// ARM64 sibling fails on ARM64; `six import pnpm` adds the sibling.
fn hostLock(io: std.Io, a: Allocator, lock: Str) !Str {
    const found = try lockFor(io, a, lock, host_cpu);
    if (host_cpu == .arm64 and found.ptr == lock.ptr and try toolchainLibc(io, a, lock) != null) {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, lock, a, .limited(64 * 1024));
        if (std.mem.indexOf(u8, text, "-linux-x64") != null) return error.MissingAarch64NodeLock;
    }
    return found;
}

/// The major version of the pnpm that `root`'s `packageManager` pins.
fn pnpmMajor(io: std.Io, a: Allocator, root: Str) ?u32 {
    const path = std.fs.path.join(a, &.{ root, "package.json" }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch return null;
    const Info = struct { packageManager: ?Str = null };
    const info = std.json.parseFromSliceLeaky(Info, a, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const spec = info.packageManager orelse return null;
    if (!std.mem.startsWith(u8, spec, "pnpm@")) return null;
    const rest = spec["pnpm@".len..];
    return std.fmt.parseInt(u32, rest[0 .. std.mem.indexOfScalar(u8, rest, '.') orelse rest.len], 10) catch null;
}

/// Workspace project names from each importer's `package.json`.
const Projects = struct {
    io: std.Io,
    a: Allocator,
    root: Str,

    pub fn name(self: Projects, dir: Str) !?Str {
        const path = try std.fs.path.join(self.a, &.{ self.root, dir, "package.json" });
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(1024 * 1024)) catch return null;
        const Info = struct { name: ?Str = null };
        const info = std.json.parseFromSliceLeaky(Info, self.a, bytes, .{ .ignore_unknown_fields = true }) catch return null;
        const found = info.name orelse return null;
        // Like an npm alias: a name, or a scope and a name.
        engine.checkPath(found) catch return null;
        if (found.len == 0 or std.mem.count(u8, found, "/") > @intFromBool(found[0] == '@')) return null;
        return found;
    }
};

/// Points a layout's downloads at their patches and local tarballs.
fn pnpmDownloads(io: std.Io, a: Allocator, log: *std.Io.Writer, pkg: *Package, found: pnpm.Layout, prefix: Str, downloads: []Download) !void {
    try patchPaths(io, a, log, pkg, found, prefix, downloads);
    for (downloads) |*d| if (std.mem.startsWith(u8, d.url, "file:")) {
        // six.lock records this path, so it uses `/` on every host.
        d.url = if (std.mem.eql(u8, pkg.dir, ".")) d.url else try std.fmt.allocPrint(a, "file:{s}/{s}", .{ pkg.dir, d.url[5..] });
    };
}

/// Extends a manifest with its pnpm lockfile's layout, relative to the lockfile.
fn withPnpm(io: std.Io, a: Allocator, log: *std.Io.Writer, pkg: *Package, lock: Str) !pnpm.Layout {
    errdefer log.print("while reading {s}\n", .{lock}) catch {};
    try engine.requireRegular(io, lock);
    const prefix = std.fs.path.dirnamePosix(pkg.manifest.pnpm.?) orelse "";
    const root = try pkg.local(a, if (prefix.len == 0) "." else prefix);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, lock, a, .limited(64 * 1024 * 1024));
    const projects = Projects{ .io = io, .a = a, .root = root };
    var options = try layoutOptions(io, a, root, try nodeLibc(io, a, pkg.manifest, host_cpu));
    options.cpu = host_cpu;
    const found = try pnpm.layout(a, text, projects, options);
    const downloads, const links, const copies, const ignore, pkg.bins = try convert(a, found, prefix);
    try pnpmDownloads(io, a, log, pkg, found, prefix, downloads);
    // The other CPU's native packages, so one six.lock serves both hosts.
    options.cpu = if (host_cpu == .arm64) .x64 else .arm64;
    options.libc = try nodeLibc(io, a, pkg.manifest, options.cpu);
    const other = try pnpm.layout(a, text, projects, options);
    const other_downloads = (try convert(a, other, prefix))[0];
    try pnpmDownloads(io, a, log, pkg, other, prefix, other_downloads);
    pkg.other_downloads = try std.mem.concat(a, Download, &.{ pkg.manifest.downloads, other_downloads });
    // pnpm 11 moved to npm-packlist 10's rules and pnpm 12 to its own port;
    // without a pin, Six follows current pnpm.
    const major = pnpmMajor(io, a, root) orelse 12;
    const rules: packlist.Rules = if (major <= 10) .npm_packlist_5 else if (major == 11) .npm_packlist_10 else .pnpm_12;
    var copied_links: std.ArrayList(Link) = .empty;
    for (copies) |*c| {
        const packed_copy = packExcludes(io, a, try pkg.local(a, c.source), rules) catch |err| {
            try log.print("cannot copy file: dependency {s}\n", .{c.source});
            return err;
        };
        c.exclude = packed_copy.exclude;
        for (packed_copy.links) |link| try copied_links.append(a, .{ .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ c.path, link.path }), .target = link.target });
    }
    pkg.copies = copies;
    const manifest = &pkg.manifest;
    manifest.downloads = try std.mem.concat(a, Download, &.{ manifest.downloads, downloads });
    manifest.links = try std.mem.concat(a, Link, &.{ manifest.links, links, copied_links.items });
    manifest.ignore = try std.mem.concat(a, Str, &.{ manifest.ignore, ignore });
    // A hash-pinned `packageManager` puts that pnpm on the recipe's PATH, for
    // tools such as turbo that run member scripts through it.
    const Info = struct { packageManager: ?Str = null };
    const json = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ std.fs.path.dirname(lock) orelse ".", "package.json" }), a, .limited(1024 * 1024)) catch return found;
    const info = std.json.parseFromSliceLeaky(Info, a, json, .{ .ignore_unknown_fields = true }) catch return found;
    const spec = info.packageManager orelse return found;
    if (!std.mem.startsWith(u8, spec, "pnpm@")) return found;
    const plus = std.mem.indexOf(u8, spec, "+sha512.") orelse return found;
    const version = spec["pnpm@".len..plus];
    _ = parseVersion(version) catch return found;
    var digest: [64]u8 = undefined;
    const hex = spec[plus + "+sha512.".len ..];
    if (hex.len != 128) return error.InvalidPackageManager;
    _ = std.fmt.hexToBytes(&digest, hex) catch return error.InvalidPackageManager;
    var encoded: [std.base64.standard.Encoder.calcSize(64)]u8 = undefined;
    const modules = if (prefix.len == 0) "node_modules" else try std.fs.path.join(a, &.{ prefix, "node_modules" });
    const path = try std.fmt.allocPrint(a, "{s}/.six/pnpm", .{modules});
    const tool: Download = .{
        .path = path,
        .url = try std.fmt.allocPrint(a, "https://registry.npmjs.org/pnpm/-/pnpm-{s}.tgz", .{version}),
        .integrity = try std.fmt.allocPrint(a, "sha512-{s}", .{std.base64.standard.Encoder.encode(&encoded, &digest)}),
        .unpack = "tar.gz",
        .strip = 1,
    };
    manifest.downloads = try std.mem.concat(a, Download, &.{ manifest.downloads, &.{tool} });
    pkg.other_downloads = try std.mem.concat(a, Download, &.{ pkg.other_downloads.?, &.{tool} });
    pkg.bins = try std.mem.concat(a, pnpm.Bin, &.{ pkg.bins, &.{.{ .modules = modules, .package = path }} });
    return found;
}

/// A Six package name for an npm name: `@scope/pkg` becomes `scope-pkg`.
fn sixName(a: Allocator, npm: Str) !?Str {
    var name: std.ArrayList(u8) = .empty;
    for (npm) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') try name.append(a, std.ascii.toLower(c)) else if (c == '/' and name.items.len > 0) try name.append(a, '-');
    }
    while (name.items.len > 0 and !std.ascii.isLower(name.items[0])) _ = name.orderedRemove(0);
    checkName(name.items) catch return null;
    return name.items;
}

/// A member-relative path from a turbo.json `outputs` entry such as
/// `src/typegen.d.ts` or `generated/**`. Globs and paths leaving the member,
/// or naming `dist` or `node_modules`, are refused.
fn memberOutput(a: Allocator, raw: Str) !Str {
    var entry = raw;
    for ([_]Str{ "/**", "/" }) |suffix| if (std.mem.endsWith(u8, entry, suffix)) {
        entry = entry[0 .. entry.len - suffix.len];
    };
    if (entry.len == 0 or entry[0] == '/' or std.mem.indexOfAny(u8, entry, "*?[]{}!'\\\"$`\n") != null) return error.UnsupportedTurboOutput;
    const path = pnpm.normalize(a, entry) catch return error.UnsupportedTurboOutput;
    try engine.checkPath(path);
    for ([_]Str{ "dist", "node_modules" }) |reserved| if (covers(reserved, path)) return error.UnsupportedTurboOutput;
    return path;
}

/// The patterns of a .gitignore, or none when it is absent or negates any
/// pattern, since a negation could re-include a checkout file.
fn ignorePatterns(io: std.Io, a: Allocator, path: Str) ![]const Str {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch return &.{};
    var patterns: std.ArrayList(Str) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '!') return &.{};
        try patterns.append(a, line);
    }
    return patterns.items;
}

/// What pnpm copies of local directory `root` for a `file:` dependency:
/// `exclude` lists everything npm-packlist would not pack, and every symlink,
/// so the copied tree holds exactly the packed files. `links` holds the packed
/// symlinks, relative to `root`, that stay inside it, which pnpm keeps as links.
fn packExcludes(io: std.Io, a: Allocator, root: Str, rules: packlist.Rules) !struct { exclude: []const Str, links: []const Link } {
    var packed_files: std.StringHashMapUnmanaged(void) = .empty;
    var packed_dirs: std.StringHashMapUnmanaged(void) = .empty;
    for (try packlist.files(io, a, root, rules)) |file| {
        try packed_files.put(a, file, {});
        var at = file.len;
        while (std.mem.lastIndexOfScalar(u8, file[0..at], '/')) |slash| : (at = slash) try packed_dirs.put(a, file[0..slash], {});
    }
    var exclude: std.ArrayList(Str) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const rel = try a.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, rel, '\\', '/');
        switch (entry.kind) {
            .directory => if (packed_dirs.contains(rel)) try walker.enter(io, entry) else try exclude.append(a, rel),
            .file => if (!packed_files.contains(rel)) try exclude.append(a, rel),
            else => {
                try exclude.append(a, rel);
                if (entry.kind == .sym_link and packed_files.contains(rel)) if (try internalLink(io, a, root, rel)) |target| try links.append(a, .{ .path = rel, .target = target });
            },
        }
    }
    return .{ .exclude = exclude.items, .links = links.items };
}

/// The target pnpm writes for symlink `rel` in `root`: it must resolve to a
/// regular file inside `root`, and an absolute target becomes relative.
fn internalLink(io: std.Io, a: Allocator, root: Str, rel: Str) !?Str {
    const cwd = std.Io.Dir.cwd();
    const host = try std.fs.path.join(a, &.{ root, rel });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const target = try a.dupe(u8, buffer[0..try cwd.readLink(io, host, &buffer)]);
    const absolute = std.fs.path.isAbsolute(target);
    if (!absolute) _ = pnpm.normalize(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ std.fs.path.dirnamePosix(rel) orelse ".", target })) catch return null;
    const real_root = try cwd.realPathFileAlloc(io, root, a);
    const real = cwd.realPathFileAlloc(io, host, a) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    if (real.len <= real_root.len or !std.mem.startsWith(u8, real, real_root) or real[real_root.len] != std.fs.path.sep) return null;
    if ((try cwd.statFile(io, real, .{})).kind != .file) return null;
    if (!absolute) return target;
    const inside = try a.dupe(u8, real[real_root.len + 1 ..]);
    std.mem.replaceScalar(u8, inside, '\\', '/');
    return try pnpm.relative(a, rel, inside);
}

/// Matches `*` and `?` within one path segment.
fn globSegment(pattern: Str, name: Str) bool {
    if (pattern.len == 0) return name.len == 0;
    if (pattern[0] == '*') {
        var i: usize = 0;
        while (i <= name.len) : (i += 1) if (globSegment(pattern[1..], name[i..])) return true;
        return false;
    }
    if (name.len == 0 or (pattern[0] != '?' and pattern[0] != name[0])) return false;
    return globSegment(pattern[1..], name[1..]);
}

/// Whether a .gitignore pattern covers `rel`, a file path relative to that
/// .gitignore. Patterns with `**`, classes or escapes never match.
fn ignores(a: Allocator, raw: Str, rel: Str) bool {
    const dir_only = std.mem.endsWith(u8, raw, "/");
    const pattern = std.mem.trim(u8, raw, "/");
    if (pattern.len == 0 or std.mem.indexOf(u8, pattern, "**") != null or std.mem.indexOfAny(u8, pattern, "[\\") != null) return false;
    var parts: std.ArrayList(Str) = .empty;
    var it = std.mem.tokenizeScalar(u8, rel, '/');
    while (it.next()) |part| parts.append(a, part) catch return false;
    const names = parts.items;
    if (raw[0] == '/' or std.mem.indexOfScalar(u8, pattern, '/') != null) {
        var segments = std.mem.tokenizeScalar(u8, pattern, '/');
        var i: usize = 0;
        while (segments.next()) |segment| : (i += 1) {
            if (i >= names.len or !globSegment(segment, names[i])) return false;
        }
        return i < names.len or !dir_only;
    }
    for (names, 0..) |name, i| {
        if (dir_only and i + 1 == names.len) continue;
        if (globSegment(pattern, name)) return true;
    }
    return false;
}

/// Appends checkout copies of `.d.ts` files in member `dir` that the root or
/// member .gitignore covers, outside `node_modules` and `dist`.
fn ignoredDeclarations(io: std.Io, a: Allocator, owner: *Package, prefix: Str, dir: Str, root: []const Str, member: []const Str, out: *std.ArrayList(Str)) !void {
    if (root.len == 0 and member.len == 0) return;
    var handle = std.Io.Dir.cwd().openDir(io, try owner.local(a, dir), .{ .iterate = true }) catch return;
    defer handle.close(io);
    var walker = try handle.walkSelectively(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        const name = try a.dupe(u8, entry.path);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, name, '\\', '/');
        switch (entry.kind) {
            .directory => if (!std.mem.eql(u8, entry.basename, "node_modules") and !std.mem.eql(u8, name, "dist")) try walker.enter(io, entry),
            .file => if (std.mem.endsWith(u8, name, ".d.ts")) {
                const from_root = if (prefix.len == 0) try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }) else try std.fmt.allocPrint(a, "{s}/{s}", .{ dir[prefix.len + 1 ..], name });
                const hit = for (root) |p| {
                    if (ignores(a, p, from_root)) break true;
                } else for (member) |p| {
                    if (ignores(a, p, name)) break true;
                } else false;
                if (hit) try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }));
            },
            else => {},
        }
    }
}

/// One cached package per pnpm workspace member with a `build` script, so a
/// member rebuilds only when its own files, the workspace's top-level files or
/// an upstream member's results change. Scripts that turbo.json's `build`
/// task depends on within the same package, such as `typegen`, run first.
/// The owner depends on every member, so its tasks see each `dist` in place.
///
/// Besides `dist`, a member publishes what those scripts generate elsewhere
/// in its directory: the paths turbo.json lists as their `outputs`, or, when
/// a script lists none, the `.d.ts` files the action creates or changes.
/// Checkout copies of declared outputs, of built members' `dist`, and of
/// `.d.ts` files that .gitignore covers in any member never become inputs.
fn memberBuilds(io: std.Io, a: Allocator, owner: *Package, found: pnpm.Layout, prefix: Str) ![]Package {
    const at = struct {
        fn path(al: Allocator, dir: Str, p: Str) !Str {
            if (std.mem.eql(u8, p, ".")) return if (dir.len == 0) "." else dir;
            return if (dir.len == 0) p else std.fs.path.join(al, &.{ dir, p });
        }
    };
    const Scripts = std.json.ArrayHashMap(std.json.Value);
    const Info = struct { name: Str = "", version: Str = "0.0.0", scripts: ?Scripts = null };
    const TurboTask = struct { dependsOn: []const Str = &.{}, outputs: ?[]const Str = null };
    const Turbo = struct { tasks: ?std.json.ArrayHashMap(TurboTask) = null };
    var tasks: std.json.ArrayHashMap(TurboTask) = .{};
    if (std.Io.Dir.cwd().readFileAlloc(io, try owner.local(a, try at.path(a, prefix, "turbo.json")), a, .limited(1024 * 1024))) |bytes| {
        const turbo = std.json.parseFromSliceLeaky(Turbo, a, bytes, .{ .ignore_unknown_fields = true }) catch Turbo{};
        if (turbo.tasks) |t| tasks = t;
    } else |_| {}
    var first: std.ArrayList(Str) = .empty;
    if (tasks.map.get("build")) |build| for (build.dependsOn) |dep| if (std.mem.indexOfAny(u8, dep, "^#$") == null) try first.append(a, dep);
    const root_ignore = try ignorePatterns(io, a, try owner.local(a, try at.path(a, prefix, ".gitignore")));
    var excluded: std.ArrayList(Str) = .empty;
    const Member = struct { dir: Str, name: Str, version: Str, script: Str };
    var built: std.ArrayList(Member) = .empty;
    for (found.members) |importer| {
        const dir = try at.path(a, prefix, importer);
        if (std.mem.indexOfAny(u8, dir, "'\\") != null) continue;
        const member_ignore = try ignorePatterns(io, a, try owner.local(a, try std.fs.path.join(a, &.{ dir, ".gitignore" })));
        try ignoredDeclarations(io, a, owner, prefix, dir, root_ignore, member_ignore, &excluded);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, try owner.local(a, try std.fs.path.join(a, &.{ dir, "package.json" })), a, .limited(1024 * 1024)) catch continue;
        const info = std.json.parseFromSliceLeaky(Info, a, bytes, .{ .ignore_unknown_fields = true }) catch continue;
        const scripts = info.scripts orelse continue;
        const build = scripts.map.get("build") orelse continue;
        if (build != .string) continue;
        const name = try sixName(a, info.name) orelse continue;
        var steps: std.ArrayList(u8) = .empty;
        var declared: std.ArrayList(Str) = .empty;
        var scan = false;
        for (first.items) |pre| if (scripts.map.get(pre)) |text| if (text == .string) {
            try steps.print(a, "{{ {s}\n}} || exit\n", .{text.string});
            const outputs = (tasks.map.get(pre) orelse TurboTask{}).outputs orelse {
                scan = true;
                continue;
            };
            for (outputs) |raw| try declared.append(a, try memberOutput(a, raw));
        };
        // `set -e` ignores a failure inside an `&&` list, so check each script.
        try steps.print(a, "{{ {s}\n}} || exit\n", .{build.string});
        var script: std.ArrayList(u8) = .empty;
        try script.print(a,
            \\set -e
            \\cd '{s}'
            \\export PATH="$PWD/node_modules/.bin:$PATH"
            \\out=/tmp/out/generated
            \\mkdir -p "$out"
            \\declarations() {{ find . -name node_modules -prune -o -path ./dist -prune -o -name '*.d.ts' -type f -exec sha256sum {{}} + | sort; }}
            \\
        , .{dir});
        // busybox grep -v -f drops every line when the pattern file is empty.
        if (scan) try script.appendSlice(a, "{ echo six; declarations; } > /tmp/six-before\n");
        try script.appendSlice(a, steps.items);
        for (declared.items) |path| {
            try script.print(a, "if [ -e '{s}' ]; then mkdir -p \"$out/$(dirname '{s}')\"; cp -R '{s}' \"$out/{s}\"; fi\n", .{ path, path, path, path });
            try excluded.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, path }));
        }
        if (scan) {
            try script.appendSlice(a,
                \\declarations > /tmp/six-after
                \\grep -vxFf /tmp/six-before /tmp/six-after | while read -r sum path; do
                \\  mkdir -p "$out/$(dirname "$path")"
                \\  cp "$path" "$out/$path"
                \\done
                \\
            );
        }
        try built.append(a, .{ .dir = dir, .name = name, .version = if (parseVersion(info.version)) |_| info.version else |_| "0.0.0", .script = script.items });
    }
    if (built.items.len == 0) return &.{};
    // Built members' `dist` comes from their results, never the checkout.
    var mounts: std.StringHashMapUnmanaged(Package.Mount) = .empty;
    for (built.items) |m| {
        const dist = try std.fmt.allocPrint(a, "{s}/dist", .{m.dir});
        try excluded.append(a, dist);
        try mounts.put(a, m.name, .{ .dir = m.dir, .dist = dist });
    }
    owner.manifest.ignore = try std.mem.concat(a, Str, &.{ owner.manifest.ignore, excluded.items });
    // Top-level files such as tsconfig.json; directories other than the
    // dependency store would tie every member to unrelated changes.
    var shared: std.ArrayList(Str) = .empty;
    for (owner.manifest.build.sources) |source| {
        if (std.mem.eql(u8, source, try at.path(a, prefix, "node_modules"))) {
            try shared.append(a, source);
            continue;
        }
        const stat = std.Io.Dir.cwd().statFile(io, try owner.local(a, source), .{ .follow_symlinks = false }) catch continue;
        if (stat.kind == .file) try shared.append(a, source);
    }
    const packages = try a.alloc(Package, built.items.len);
    var requires: std.ArrayList(Requirement) = .empty;
    for (built.items, packages) |m, *pkg| {
        // Every member this one reaches through workspace links.
        var reach: std.ArrayList(Str) = .empty;
        try reach.append(a, m.dir);
        var head: usize = 0;
        while (head < reach.items.len) : (head += 1) for (found.workspace) |edge| {
            if (!std.mem.eql(u8, try at.path(a, prefix, edge.from), reach.items[head])) continue;
            const to = try at.path(a, prefix, edge.to);
            for (reach.items) |seen| {
                if (std.mem.eql(u8, seen, to)) break;
            } else try reach.append(a, to);
        };
        var deps: std.ArrayList(Requirement) = .empty;
        for (reach.items[1..]) |dir| for (built.items) |other| if (std.mem.eql(u8, other.dir, dir)) try deps.append(a, .{ .name = other.name, .version = other.version });
        // Copies of the `file:` directories this member reaches, and each
        // reached directory once, leaving out those inside another.
        var copies: std.ArrayList(Copy) = .empty;
        for (owner.copies) |c| for (reach.items) |dir| if (std.mem.eql(u8, c.source, dir)) {
            try copies.append(a, c);
            break;
        };
        var dirs: std.ArrayList(Str) = .empty;
        next: for (reach.items) |dir| {
            for (reach.items) |other| if (!std.mem.eql(u8, other, dir) and covers(other, dir)) continue :next;
            if (!std.mem.eql(u8, dir, m.dir)) for (owner.copies) |c| if (std.mem.eql(u8, c.source, dir)) continue :next;
            try dirs.append(a, dir);
        }
        const owner_build = owner.manifest.build;
        const manifest = Manifest{
            .name = m.name,
            .version = m.version,
            .downloads = owner.manifest.downloads,
            .links = owner.manifest.links,
            .ignore = owner.manifest.ignore,
            .dependencies = deps.items,
            .build = .{
                .toolchain = owner_build.toolchain,
                .argv = try a.dupe(Str, &.{ "/bin/sh", "-c", m.script }),
                .env = owner_build.env,
                .sources = try std.mem.concat(a, Str, &.{ shared.items, dirs.items }),
                .output = try std.fmt.allocPrint(a, "{s}/dist", .{m.dir}),
            },
        };
        pkg.* = .{ .dir = owner.dir, .remote = false, .manifest = manifest, .declared = manifest, .id = try std.fmt.allocPrint(a, "{s}@{s}", .{ m.name, m.version }), .version = try parseVersion(m.version), .bins = owner.bins, .copies = copies.items, .mounts = mounts, .derived = true };
        try requires.append(a, .{ .name = m.name, .version = m.version });
    }
    owner.manifest.dependencies = try std.mem.concat(a, Requirement, &.{ owner.manifest.dependencies, requires.items });
    owner.mounts = mounts;
    return packages;
}

/// pnpm's `node_modules/.bin` entries for direct dependencies, read from each
/// unpacked or local `package.json`. The first dependency to claim a name wins.
/// Like pnpm's shims, each runs its target through the target's `#!` line, so
/// the target needs no execute bit.
fn binLinks(io: std.Io, a: Allocator, pkg: *Package) !void {
    var shims: std.ArrayList(Shim) = .empty;
    var claimed: std.StringHashMapUnmanaged(void) = .empty;
    for (pkg.bins) |candidate| {
        const dir = for (pkg.manifest.downloads) |d| {
            if (std.mem.eql(u8, d.path, candidate.package)) break try d.sourcePath(a);
        } else for (pkg.copies) |c| {
            if (std.mem.eql(u8, c.path, candidate.package)) break try pkg.local(a, c.source);
        } else try pkg.local(a, candidate.package);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "package.json" }), a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const Info = struct { name: Str = "", bin: ?std.json.Value = null };
        const info = std.json.parseFromSliceLeaky(Info, a, bytes, .{ .ignore_unknown_fields = true }) catch continue;
        var entries: std.ArrayList(struct { Str, Str }) = .empty;
        switch (info.bin orelse continue) {
            .string => |file| try entries.append(a, .{ info.name[if (std.mem.indexOfScalar(u8, info.name, '/')) |i| i + 1 else 0..], file }),
            // pnpm keeps URI-safe names, `$`, and scoped names, whose scope it drops.
            .object => |map| for (map.keys(), map.values()) |name, file| {
                if (file != .string) continue;
                const safe = for (name) |c| {
                    if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.!~*'()", c) == null) break false;
                } else true;
                if (safe or std.mem.eql(u8, name, "$")) {
                    try entries.append(a, .{ name, file.string });
                } else if (name.len > 0 and name[0] == '@') {
                    try entries.append(a, .{ name[if (std.mem.indexOfScalar(u8, name, '/')) |i| i + 1 else 0..], file.string });
                }
            },
            else => continue,
        }
        for (entries.items) |item| {
            const name, const file = item;
            if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\\x00") != null or name[0] == '.') continue;
            const resolved = pnpm.normalize(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ candidate.package, file })) catch continue;
            if (!covers(candidate.package, resolved) or resolved.len == candidate.package.len) continue;
            const path = try std.fmt.allocPrint(a, "{s}/.bin/{s}", .{ candidate.modules, name });
            if (claimed.contains(path)) continue;
            const script = try shimScript(io, a, try std.fs.path.join(a, &.{ dir, resolved[candidate.package.len + 1 ..] }), try pnpm.relative(a, path, resolved)) orelse continue;
            try claimed.put(a, path, {});
            try shims.append(a, .{ .path = path, .script = script });
        }
    }
    pkg.shims = shims.items;
}

/// A `/bin/sh` script that runs `relative`, beside it, with the interpreter
/// its first line names; JavaScript without one runs with `node`.
fn shimScript(io: std.Io, a: Allocator, host: Str, relative: Str) !?Str {
    if (std.mem.indexOfAny(u8, relative, "\"$`\\\n") != null) return null;
    var head: [256]u8 = undefined;
    const file = std.Io.Dir.cwd().openFile(io, host, .{}) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, &head, 0) catch return null;
    const line = head[0 .. std.mem.indexOfScalar(u8, head[0..n], '\n') orelse n];
    var interpreter: Str = "";
    if (std.mem.startsWith(u8, line, "#!")) {
        var words = std.mem.tokenizeAny(u8, std.mem.trimEnd(u8, line[2..], "\r"), " \t");
        var parts: std.ArrayList(Str) = .empty;
        while (words.next()) |word| try parts.append(a, word);
        var start: usize = 0;
        if (parts.items.len > 0 and std.mem.endsWith(u8, parts.items[0], "/env")) start = 1;
        if (start < parts.items.len and std.mem.eql(u8, parts.items[start], "-S")) start += 1;
        for (parts.items[start..]) |word| for (word) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_./=-", c) == null) return null;
        };
        interpreter = try std.mem.join(a, " ", parts.items[start..]);
    } else for ([_]Str{ ".js", ".mjs", ".cjs" }) |ext| {
        if (std.mem.endsWith(u8, relative, ext)) interpreter = "node";
    }
    const sep = if (interpreter.len == 0) "" else " ";
    return try std.fmt.allocPrint(a, "#!/bin/sh\nexec {s}{s}\"$(dirname \"$0\")/{s}\" \"$@\"\n", .{ interpreter, sep, relative });
}

/// The embedded lock for Node with `libc` on `cpu`, such as node.lock or
/// node-glibc-aarch64.lock, with Node replaced by the exact version a
/// `.nvmrc` or `.node-version` names, pinned by its published SHA-256. Null
/// when no ARM64 build of that version exists, which only ARM64 hosts need.
fn nodeLock(io: std.Io, a: Allocator, log: *std.Io.Writer, libc: pnpm.Libc, cpu: pnpm.Cpu) !?Str {
    const name = if (cpu == .x64) "node.lock" else "node-aarch64.lock";
    const embedded = switch (cpu) {
        .x64 => switch (libc) {
            .musl => @embedFile("node.lock"),
            .glibc => @embedFile("node-glibc.lock"),
        },
        .arm64 => switch (libc) {
            .musl => @embedFile("node-aarch64.lock"),
            .glibc => @embedFile("node-glibc-aarch64.lock"),
        },
    };
    const cwd = std.Io.Dir.cwd();
    const file, const pinned = for ([_]Str{ ".nvmrc", ".node-version" }) |file| {
        const text = cwd.readFileAlloc(io, file, a, .limited(256)) catch continue;
        break .{ file, std.mem.trim(u8, text, " \t\r\n") };
    } else {
        // unofficial-builds has no ARM64 musl build of Node 22 before 22.21.1.
        if (cpu == .arm64) try log.print("{s} pins Node {s}\n", .{ name, if (libc == .musl) "22.21.1, the first musl build of Node 22 for ARM64" else "22.12.0" });
        return embedded;
    };
    const version = if (std.mem.startsWith(u8, pinned, "v")) pinned[1..] else pinned;
    if (std.mem.count(u8, version, ".") != 2) return embedded;
    _ = parseVersion(version) catch return embedded;
    const arch = @tagName(cpu);
    const tarball, const url = switch (libc) {
        .musl => .{ try std.fmt.allocPrint(a, "node-v{s}-linux-{s}-musl.tar.xz", .{ version, arch }), try std.fmt.allocPrint(a, "https://unofficial-builds.nodejs.org/download/release/v{s}/", .{version}) },
        .glibc => .{ try std.fmt.allocPrint(a, "node-v{s}-linux-{s}.tar.xz", .{ version, arch }), try std.fmt.allocPrint(a, "https://nodejs.org/dist/v{s}/", .{version}) },
    };
    try cwd.createDirPath(io, ".out");
    const tmp = ".out/SHASUMS256.txt";
    defer cwd.deleteFile(io, tmp) catch {};
    var child = try std.process.spawn(io, .{
        .argv = &.{ try engine.systemTool(a, "curl"), "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "--max-time", "60", "-o", tmp, "--", try std.mem.concat(a, u8, &.{ url, "SHASUMS256.txt" }) },
        .stdin = .ignore,
    });
    const term = try child.wait(io);
    const sums = if (term == .exited and term.exited == 0) try cwd.readFileAlloc(io, tmp, a, .limited(1024 * 1024)) else "";
    var lines = std.mem.tokenizeAny(u8, sums, "\r\n");
    const checksum = while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const sum = fields.next() orelse continue;
        if (std.mem.eql(u8, fields.next() orelse continue, tarball) and sum.len == 64) break sum;
    } else {
        if (cpu == .arm64) {
            try log.print("no checksum for {s} at {s}, so ARM64 hosts have no {s}\n", .{ tarball, url, name });
            return null;
        }
        try log.print("no checksum for {s} at {s}; write node.lock by hand\n", .{ tarball, url });
        return error.NodeVersionUnavailable;
    };
    for (checksum) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.NodeVersionUnavailable;
    const rest = embedded[std.mem.indexOfScalar(u8, embedded, '\n').? + 1 ..];
    try log.print("{s} pins Node {s} from {s}\n", .{ name, version, file });
    return try std.fmt.allocPrint(a, "{s} {s}{s}\n{s}", .{ checksum, url, tarball, rest });
}

/// Points the `six.json` package here at `pnpm-lock.yaml`, so its npm packages
/// mount as pnpm would lay them out. Without a manifest, it starts one from
/// `package.json` that runs `tsc` when TypeScript is a dependency.
pub fn importPnpm(io: std.Io, a: Allocator, log: *std.Io.Writer, glibc: bool) !void {
    const cwd = std.Io.Dir.cwd();
    try engine.requireRegular(io, "pnpm-lock.yaml");
    // An existing node.lock decides; --glibc only writes a new one.
    const pinned = try toolchainLibc(io, a, "node.lock");
    if (glibc and pinned == .musl) {
        try log.print("node.lock pins Node's musl build; remove it to import with --glibc\n", .{});
        return error.NodeLibcPinned;
    }
    const libc: pnpm.Libc = pinned orelse if (glibc) .glibc else .musl;
    if (try toolchainLibc(io, a, "node-aarch64.lock")) |arm| if (arm != libc) {
        try log.print("node.lock and node-aarch64.lock pin Node for different C libraries\n", .{});
        return error.MixedNodeLibc;
    };
    const found = try pnpm.layout(a, try cwd.readFileAlloc(io, "pnpm-lock.yaml", a, .limited(64 * 1024 * 1024)), Projects{ .io = io, .a = a, .root = "." }, opts: {
        var options = try layoutOptions(io, a, ".", libc);
        options.cpu = host_cpu;
        break :opts options;
    });
    var manifest = if (cwd.access(io, "six.json", .{})) |_| try readJson(Manifest, io, a, log, "six.json") else |_| blk: {
        const Info = struct { name: Str = "app", version: Str = "0.0.0", scripts: ?std.json.Value = null };
        const info = std.json.parseFromSliceLeaky(Info, a, try cwd.readFileAlloc(io, "package.json", a, .limited(1024 * 1024)), .{ .ignore_unknown_fields = true }) catch Info{};
        // npm names such as @scope/pkg become scope-pkg.
        var name: std.ArrayList(u8) = .empty;
        for (info.name) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') try name.append(a, std.ascii.toLower(c)) else if (c == '/' and name.items.len > 0) try name.append(a, '-');
        }
        while (name.items.len > 0 and !std.ascii.isLower(name.items[0])) _ = name.orderedRemove(0);
        if (checkName(name.items)) |_| {} else |_| name = .fromOwnedSlice(try a.dupe(u8, "app"));
        // Every top-level entry that .gitignore does not name, so configs
        // such as tsdown.config.ts reach the build. `dist` is its output.
        var skip: std.ArrayList(Str) = .empty;
        try skip.appendSlice(a, &.{ ".git", ".out", "node_modules", "dist", "six.json", "six.lock", "node.lock", "node-aarch64.lock" });
        const gitignore = cwd.readFileAlloc(io, ".gitignore", a, .limited(1024 * 1024)) catch "";
        var patterns = std.mem.tokenizeAny(u8, gitignore, "\r\n");
        while (patterns.next()) |line| {
            const pattern = std.mem.trim(u8, std.mem.trim(u8, line, " "), "/");
            if (pattern.len > 0 and std.mem.indexOfAny(u8, pattern, "/*?[!#\\") == null) try skip.append(a, pattern);
        }
        var sources: std.ArrayList(Str) = .empty;
        var dir = try cwd.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        while (try entries.next(io)) |item| {
            for (skip.items) |known| {
                if (std.mem.eql(u8, item.name, known)) break;
            } else try sources.append(a, try a.dupe(u8, item.name));
        }
        try sources.append(a, "node_modules");
        std.mem.sort(Str, sources.items, {}, struct {
            fn lessThan(_: void, l: Str, r: Str) bool {
                return std.mem.lessThan(u8, l, r);
            }
        }.lessThan);
        // Six installs node_modules, so pnpm must not try to reinstall it.
        const env: []const engine.Env = &.{
            .{ .name = "HOME", .value = "/tmp" },
            .{ .name = "PATH", .value = "/tmp/work/node_modules/.bin:/usr/local/bin:/usr/bin:/bin" },
            .{ .name = "pnpm_config_verify_deps_before_run", .value = "false" },
        };
        const Script = struct {
            fn recipe(al: Allocator, text: Str, srcs: []const Str, vars: []const engine.Env) !Recipe {
                return .{ .toolchain = "node.lock", .argv = try al.dupe(Str, &.{ "/bin/sh", "-c", text }), .env = vars, .sources = srcs };
            }
        };
        // The `build` script builds the package; other scripts become tasks.
        var build: ?Recipe = null;
        var tasks: std.json.ArrayHashMap(Recipe) = .{};
        if (info.scripts) |scripts| if (scripts == .object) for (scripts.object.keys(), scripts.object.values()) |key, value| {
            if (value != .string) continue;
            var recipe = try Script.recipe(a, value.string, sources.items, env);
            if (std.mem.eql(u8, key, "build")) {
                recipe.output = "dist";
                build = recipe;
            } else {
                recipe.stdout = true;
                try tasks.map.put(a, key, recipe);
            }
        };
        const tsc = for (found.direct) |dep| {
            if (std.mem.eql(u8, dep, "typescript")) break true;
        } else false;
        break :blk Manifest{
            .name = name.items,
            .version = if (parseVersion(info.version)) |_| info.version else |_| "0.0.0",
            .build = build orelse .{
                .toolchain = "node.lock",
                .argv = if (tsc)
                    &.{ "/usr/local/bin/node", "node_modules/typescript/lib/tsc.js", "--outDir", "/tmp/out/result" }
                else
                    &.{ "/usr/local/bin/node", "-e", "throw new Error('Set build.argv in six.json')" },
                .env = env,
                .sources = sources.items,
            },
            .tasks = if (tasks.map.count() > 0) tasks else null,
        };
    };
    manifest.pnpm = "pnpm-lock.yaml";
    var staged = try cwd.createFileAtomic(io, "six.json", .{ .replace = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, try jsonBytes(a, manifest));
    try staged.replace(io);
    if (cwd.access(io, "node.lock", .{})) |_| {} else |_| try create(io, "node.lock", (try nodeLock(io, a, log, libc, .x64)).?);
    if (cwd.access(io, "node-aarch64.lock", .{})) |_| {} else |_| if (try nodeLock(io, a, log, libc, .arm64)) |bytes| try create(io, "node-aarch64.lock", bytes);
    try ignoreStore(io, a);
    try log.print("six.json now reads pnpm-lock.yaml: {d} npm packages and {d} links; run six lock\n", .{ found.downloads.len, found.links.len });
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
    const loaded = try a.alloc(Package, workspace.members.len + releases.len);
    var derived: std.ArrayList(Package) = .empty;
    for (loaded, 0..) |*member, i| {
        const remote = i >= workspace.members.len;
        const dir = if (remote) workspace.registry.?.url else workspace.members[i];
        const manifest = if (remote) releases[i - workspace.members.len] else blk: {
            if (!std.mem.eql(u8, dir, ".")) try engine.checkPath(dir);
            const path = if (std.mem.eql(u8, dir, ".")) "six.json" else try std.fs.path.join(a, &.{ dir, "six.json" });
            break :blk try readJson(Manifest, io, a, log, path);
        };
        try checkName(manifest.name);
        const id = try std.fmt.allocPrint(a, "{s}@{s}", .{ manifest.name, manifest.version });
        member.* = .{ .dir = dir, .remote = remote, .manifest = manifest, .declared = manifest, .id = id, .version = try parseVersion(manifest.version) };
        if (manifest.pnpm) |lock| {
            if (remote) return error.RegistryPnpmLock;
            try engine.checkPath(lock);
            const found = try withPnpm(io, a, log, member, try member.local(a, lock));
            try derived.appendSlice(a, try memberBuilds(io, a, member, found, std.fs.path.dirnamePosix(lock) orelse ""));
        }
    }
    const members = try std.mem.concat(a, Package, &.{ loaded, derived.items });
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
    const original = root.declared;
    if (add) |spec| {
        if (root.remote) return error.RegistryRootReadOnly;
        const at = std.mem.indexOfScalar(u8, spec, '@') orelse return error.ExpectedNameAtVersion;
        const req = Requirement{ .name = spec[0..at], .version = spec[at + 1 ..] };
        root.manifest.dependencies = try std.mem.concat(a, Requirement, &.{ root.manifest.dependencies, &.{req} });
        root.declared.dependencies = root.manifest.dependencies;
    }
    try resolver.visit(root, 0);
    var head: usize = 0;
    while (true) {
        while (head < resolver.ready.items.len) : (head += 1) try resolver.publish(resolver.ready.items[head], root);
        if (root.state == .ready) break;
        const index = try scheduler.next(resolver.tasks.items) orelse return error.DependencyCycle;
        if (resolver.scanners[index]) |pkg| try resolver.discovered(pkg, scheduler.results[index].?);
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
        try edit.file.writeStreamingAll(io, try jsonBytes(a, root.declared));
        try edit.replace(io);
        staged.replace(io) catch |err| {
            try restore.replace(io);
            return err;
        };
    } else try staged.replace(io);
    return log.print("locked {d} packages for {s} in six.lock\n", .{ closure.packages.len, root.id });
}
