//! Downloads pinned by digest: verified, cached in `.out/sources`, and
//! optionally unpacked and patched.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");
const patch = @import("patch.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

/// Whether `url` lies under `origin`, which is exactly `https://` and an
/// authority, such as `https://static.crates.io`.
pub fn within(origin: Str, url: Str) bool {
    if (!std.mem.startsWith(u8, origin, "https://") or origin.len == "https://".len) return false;
    if (std.mem.findAny(u8, origin["https://".len..], "/?#@\\") != null) return false;
    return url.len > origin.len and std.mem.startsWith(u8, url, origin) and url[origin.len] == '/';
}

/// Unpacking shares one staging directory, and pins may share an archive.
var unpacking: std.Io.Mutex = .init;

pub const Download = struct {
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

    pub fn cachePath(self: Download, a: Allocator) !Str {
        return std.fmt.allocPrint(a, ".out/sources/{s}", .{try self.key(a)});
    }

    /// What recipes mount at `path`: the file, or the tree unpacked from it.
    pub fn sourcePath(self: Download, a: Allocator) !Str {
        if (self.unpack == null) return self.cachePath(a);
        if (self.patch_sha256) |hash| return std.fmt.allocPrint(a, ".out/sources/{s}-{d}-patch-{s}", .{ try self.key(a), self.strip orelse 0, hash });
        return std.fmt.allocPrint(a, ".out/sources/{s}-{d}", .{ try self.key(a), self.strip orelse 0 });
    }

    /// Names the verified bytes, and the unpacked tree derived from them.
    pub fn identity(self: Download, a: Allocator) !Str {
        const pin = if (self.sha256 != null) try std.fmt.allocPrint(a, "sha256:{s}", .{try self.key(a)}) else try self.key(a);
        if (self.unpack) |format| {
            const patched = if (self.patch_sha256) |hash| try std.fmt.allocPrint(a, " patch=sha256:{s} patch-v1", .{hash}) else "";
            return std.fmt.allocPrint(a, "{s} {s} strip={d} unpack-v1{s}", .{ pin, format, self.strip orelse 0, patched });
        }
        return pin;
    }

    pub fn same(self: Download, other: Download) bool {
        return std.mem.eql(u8, self.path, other.path) and std.mem.eql(u8, self.url, other.url) and
            std.mem.eql(u8, self.sha256 orelse "", other.sha256 orelse "") and
            std.mem.eql(u8, self.integrity orelse "", other.integrity orelse "") and (self.strip orelse 0) == (other.strip orelse 0) and
            std.mem.eql(u8, self.unpack orelse "", other.unpack orelse "") and
            std.mem.eql(u8, self.patch orelse "", other.patch orelse "") and std.mem.eql(u8, self.patch_sha256 orelse "", other.patch_sha256 orelse "");
    }

    /// The patch file's bytes, after checking them against `patch_sha256`.
    pub fn patchText(self: Download, io: std.Io, a: Allocator) !?Str {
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
        unpacking.lockUncancelable(io);
        defer unpacking.unlock(io);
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
                    engine.forking.lockSharedUncancelable(io);
                    defer engine.forking.unlockShared(io);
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
            engine.forking.lockSharedUncancelable(io);
            defer engine.forking.unlockShared(io);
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
    pub fn executables(self: Download, io: std.Io, a: Allocator) ![]const Str {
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

    /// Makes the verified source available at `sourcePath`. Returns whether it
    /// had to be copied or downloaded. `strict` allows neither redirects nor
    /// workspace files, so only the URL's own origin can answer.
    pub fn fetch(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, offline: bool, strict: bool) !bool {
        const cwd = std.Io.Dir.cwd();
        try engine.checkPath(self.path);
        // `file:` names an archive in the workspace, such as a pnpm `file:` tarball.
        const local = if (std.mem.startsWith(u8, self.url, "file:")) self.url[5..] else null;
        if (local) |path| {
            if (strict) return error.InvalidSourceUrl;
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
            return false;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.SourceChecksumMismatch, error.StreamTooLong => if (offline) return err, // else replaced below
            else => return err,
        }
        if (offline and local == null) {
            try log.print("missing cached source {s}: {s}\n", .{ self.path, dest });
            return error.OfflineCacheMiss;
        }
        try cwd.createDirPath(io, ".out/sources");
        // Different downloads may run at once, even of the same bytes.
        const id = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, self.url), try self.sourcePath(a));
        const tmp = try std.fmt.allocPrint(a, ".out/sources/.partial-{x}", .{id});
        try cwd.deleteTree(io, tmp);
        defer cwd.deleteFile(io, tmp) catch {};
        if (local) |path| {
            try cwd.copyFile(path, cwd, tmp, io, .{});
            try self.verify(io, tmp);
            try cwd.rename(tmp, cwd, dest, io);
            if (self.unpack != null) try self.extract(io, a, log);
            return true;
        }
        try log.print("fetching {s}: {s}\n", .{ self.path, dest });
        try log.flush();
        var child = try engine.spawn(io, .{
            .argv = &.{ try engine.systemTool(a, "curl"), "-q", "-fsSL", "--globoff", "--proto", "=https", "--proto-redir", "=https", "--max-redirs", if (strict) "0" else "50", "--max-time", "120", "--max-filesize", "67108864", "-o", tmp, "--", self.url },
            .stdin = .ignore,
        });
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) return error.SourceFetchFailed;
        try self.verify(io, tmp);
        try cwd.rename(tmp, cwd, dest, io);
        if (self.unpack != null) try self.extract(io, a, log);
        return true;
    }
};
