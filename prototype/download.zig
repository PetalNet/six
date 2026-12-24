//! Downloads pinned by digest: verified, kept in `sources` in the user cache, and
//! optionally unpacked.
const std = @import("std");
const builtin = @import("builtin");
const cleanup = @import("cleanup.zig");
const engine = @import("engine.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

/// Whether `url` lies under `origin`, which is exactly `https://` and an
/// authority, such as `https://static.crates.io`.
pub fn within(origin: Str, url: Str) bool {
    if (!std.mem.startsWith(u8, origin, "https://") or origin.len == "https://".len) return false;
    if (std.mem.findAny(u8, origin["https://".len..], "/?#@\\") != null) return false;
    return url.len > origin.len and std.mem.startsWith(u8, url, origin) and url[origin.len] == '/';
}

/// `six pin` records one download at a time.
var pinning: std.Io.Mutex = .init;

/// Android's NDK is 689 MiB.
const max_bytes = 1024 * 1024 * 1024;

pub const Download = struct {
    path: Str,
    url: Str,
    /// Exactly one pin: lowercase hex SHA-256, or npm's `sha512-<base64>` integrity.
    sha256: ?Str = null,
    integrity: ?Str = null,
    /// Instead of a pin, the file of the workspace that lacks one for this URL.
    unpinned: ?Str = null,
    /// "tar.gz": after verifying the archive, mount its files as a tree.
    unpack: ?Str = null,
    /// Leading path components to drop from each archive entry.
    strip: ?u8 = null,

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
        return engine.inCache(a, "sources/{s}", .{try self.key(a)});
    }

    /// What actions mount at `path`: the file, or the tree unpacked from it.
    pub fn sourcePath(self: Download, a: Allocator) !Str {
        if (self.unpack == null) return self.cachePath(a);
        return engine.inCache(a, "sources/{s}-{d}", .{ try self.key(a), self.strip orelse 0 });
    }

    /// Names the verified bytes, and the unpacked tree derived from them.
    pub fn identity(self: Download, a: Allocator) !Str {
        const pin = if (self.sha256 != null) try std.fmt.allocPrint(a, "sha256:{s}", .{try self.key(a)}) else try self.key(a);
        if (self.unpack) |format| return std.fmt.allocPrint(a, "{s} {s} strip={d} unpack-v1", .{ pin, format, self.strip orelse 0 });
        return pin;
    }

    /// Unpacks the verified archive into a fresh tree, then renames it into
    /// place. Only directories and regular files with checked relative paths
    /// are created. A link to a file of the tree becomes a copy of that file, so
    /// that nothing ever follows one; other links and special entries fail. The
    /// caller holds the archive's lock.
    fn extract(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer) !void {
        const cwd = std.Io.Dir.cwd();
        const tree = try self.sourcePath(a);
        // `<tree>.exec` lists the entries that had the execute bit, which a
        // Windows drive cannot record. A tree without one is unpacked again.
        const modes = try std.fmt.allocPrint(a, "{s}.exec", .{tree});
        if (cwd.access(io, modes, .{})) |_| return else |_| try cwd.deleteTree(io, tree);
        var executable: std.StringArrayHashMapUnmanaged(void) = .empty;
        const tmp = try std.fmt.allocPrint(a, "{s}.part", .{tree});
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
        var pending: std.ArrayList(struct { name: Str, target: Str }) = .empty;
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
                    if (entry.mode & 0o100 != 0) try executable.put(a, name, {});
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
                .sym_link => try pending.append(a, .{
                    .name = name,
                    .target = try linkTarget(a, name, entry.link_name) orelse return unsupported(log, name, self.path),
                }),
            }
        }
        // A link can name another, which must come first.
        while (pending.items.len > 0) {
            const before = pending.items.len;
            var i: usize = 0;
            while (i < pending.items.len) {
                const link = pending.items[i];
                const stat = root.statFile(io, link.target, .{ .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound, error.NotDir => {
                        i += 1;
                        continue;
                    },
                    else => return err,
                };
                if (stat.kind != .file) return unsupported(log, link.name, self.path);
                if (stat.size > budget) return error.ArchiveTooLarge;
                budget -= stat.size;
                if (std.fs.path.dirname(link.name)) |parent| try root.createDirPath(io, parent);
                engine.forking.lockSharedUncancelable(io);
                defer engine.forking.unlockShared(io);
                try root.copyFile(link.target, root, link.name, io, .{});
                if (executable.contains(link.target)) try executable.put(a, link.name, {});
                _ = pending.swapRemove(i);
            }
            if (pending.items.len == before) return unsupported(log, pending.items[0].name, self.path);
        }
        try cwd.rename(tmp, cwd, tree, io);
        var staged = try cwd.createFileAtomic(io, modes, .{ .replace = true });
        defer staged.deinit(io);
        for (executable.keys()) |name| try staged.file.writeStreamingAll(io, try std.mem.concat(a, u8, &.{ name, "\n" }));
        try staged.replace(io);
        try log.print("unpacked {s}: {s}\n", .{ self.path, tree });
    }

    fn unsupported(log: *std.Io.Writer, name: Str, path: Str) error{ UnsupportedArchiveEntry, WriteFailed } {
        try log.print("archive link {s} in {s} does not lead to a file of that archive\n", .{ name, path });
        return error.UnsupportedArchiveEntry;
    }

    /// Where a link of the tree leads, or null if that is outside of it.
    fn linkTarget(a: Allocator, name: Str, target: Str) !?Str {
        if (target.len == 0 or target[0] == '/') return null;
        var parts: std.ArrayList(Str) = .empty;
        var it = std.mem.tokenizeScalar(u8, std.fs.path.dirname(name) orelse "", '/');
        while (it.next()) |part| try parts.append(a, part);
        it = std.mem.tokenizeScalar(u8, target, '/');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (parts.pop() == null) return null;
            } else try parts.append(a, part);
        }
        const path = try std.mem.join(a, "/", parts.items);
        engine.checkPath(path) catch return null;
        return path;
    }

    /// The entries of the tree unpacked at `path` that had the execute bit,
    /// which only Windows needs. A file has none.
    pub fn executables(io: std.Io, a: Allocator, path: Str) ![]const Str {
        if (builtin.os.tag != .windows) return &.{};
        const text = std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(a, "{s}.exec", .{path}), a, .limited(16 * 1024 * 1024)) catch |err| {
            if (err == error.FileNotFound) return &.{};
            return err;
        };
        var names: std.ArrayList(Str) = .empty;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try names.append(a, line);
        return names.items;
    }

    fn verify(self: Download, io: std.Io, path: Str) !void {
        try engine.requireRegular(io, path);
        if (self.sha256) |hex| {
            const digest = try hashFile(std.crypto.hash.sha2.Sha256, io, path);
            if (!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), hex)) return error.SourceChecksumMismatch;
        } else {
            const digest = try hashFile(std.crypto.hash.sha2.Sha512, io, path);
            if (!std.mem.eql(u8, &digest, &try self.sha512())) return error.SourceChecksumMismatch;
        }
    }

    /// Makes the verified source available at `sourcePath`. Returns whether it
    /// had to be downloaded.
    pub fn fetch(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, job: *engine.Job) !bool {
        const cwd = std.Io.Dir.cwd();
        try engine.checkPath(self.path);
        if (!std.mem.startsWith(u8, self.url, "https://") or std.mem.indexOfScalar(u8, self.url, 0) != null) return error.InvalidSourceUrl;
        const id = try self.key(a);
        if (self.unpack) |format| if (!std.mem.eql(u8, format, "tar.gz")) return error.UnsupportedArchive;
        if (self.unpack == null and self.strip != null) return error.StripWithoutUnpack;
        const dest = try self.cachePath(a);
        // Another workspace may be fetching the same bytes.
        const lock = try engine.lockCache(io, a, id);
        defer lock.close(io);
        if (self.verify(io, dest)) |_| {
            try cleanup.use(io, a, dest);
            if (self.unpack != null) try self.extract(io, a, log);
            return false;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.SourceChecksumMismatch => {}, // replaced below
            else => return err,
        }
        const tmp = try std.fmt.allocPrint(a, "{s}.partial", .{dest});
        defer cwd.deleteFile(io, tmp) catch {};
        try log.print("fetching {s}: {s}\n", .{ self.path, dest });
        try log.flush();
        job.start(io);
        try self.transfer(io, a, log, tmp);
        try self.verify(io, tmp);
        try cwd.rename(tmp, cwd, dest, io);
        if (self.unpack != null) try self.extract(io, a, log);
        return true;
    }

    /// Trusts what the URL serves now, and records its SHA-256 in the file of
    /// pins at `unpinned`, whose lines are `<sha256> <url>`.
    pub fn record(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, job: *engine.Job) !Download {
        const file = self.unpinned.?;
        const cwd = std.Io.Dir.cwd();
        try engine.checkPath(file);
        if (!std.mem.startsWith(u8, self.url, "https://") or std.mem.findAny(u8, self.url, "\x00\n ") != null) return error.InvalidSourceUrl;
        const id = try std.fmt.allocPrint(a, "pinning-{x}", .{std.hash.Wyhash.hash(0, self.url)});
        const lock = try engine.lockCache(io, a, id);
        defer lock.close(io);
        const tmp = try engine.inCache(a, "sources/{s}", .{id});
        defer cwd.deleteFile(io, tmp) catch {};
        job.start(io);
        try self.transfer(io, a, log, tmp);
        const digest = try hashFile(std.crypto.hash.sha2.Sha256, io, tmp);
        var pinned = self;
        pinned.unpinned = null;
        pinned.sha256 = try a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
        const dest = try pinned.cachePath(a);
        try cwd.rename(tmp, cwd, dest, io);

        pinning.lockUncancelable(io);
        defer pinning.unlock(io);
        var lines: std.ArrayList(Str) = .empty;
        const line = try std.fmt.allocPrint(a, "{s} {s}", .{ pinned.sha256.?, self.url });
        try lines.append(a, line);
        var old = std.mem.tokenizeAny(u8, try cwd.readFileAlloc(io, file, a, .limited(16 * 1024 * 1024)), "\r\n");
        while (old.next()) |other| if (!std.mem.eql(u8, other, line)) try lines.append(a, other);
        std.mem.sort(Str, lines.items, {}, struct {
            fn lessThan(_: void, l: Str, r: Str) bool {
                return std.mem.lessThan(u8, l[@min(l.len, 65)..], r[@min(r.len, 65)..]);
            }
        }.lessThan);
        var staged = try cwd.createFileAtomic(io, file, .{ .replace = true });
        defer staged.deinit(io);
        try staged.file.writeStreamingAll(io, try std.mem.concat(a, u8, &.{ try std.mem.join(a, "\n", lines.items), "\n" }));
        try staged.replace(io);
        try log.print("pinned {s} in {s}: {s}\n", .{ self.url, file, pinned.sha256.? });
        return pinned;
    }

    /// Follows no redirects, so only the URL's own origin can answer. Sends the
    /// login that Git has for it, if any. A server may refuse an expired login
    /// even for a public file, so then asks without one.
    fn transfer(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, tmp: Str) !void {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, std.fs.path.dirname(tmp).?);
        try cwd.deleteTree(io, tmp);
        const host = loginHost(self.url);
        if (host) |name| if (try login(io, a, name)) |user| switch (try self.attempt(io, a, log, tmp, user)) {
            .done => return,
            .failed => return error.SourceFetchFailed,
            .refused => forget(io, name),
        };
        if (try self.attempt(io, a, log, tmp, null) != .done) return error.SourceFetchFailed;
    }

    /// Repeats a request that fails, but not one that the server refuses.
    fn attempt(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, tmp: Str, user: ?Str) !Answer {
        for (0..3) |_| {
            const answer = try self.request(io, a, log, tmp, user);
            if (answer != .failed) return answer;
            try std.Io.sleep(io, .fromMilliseconds(1000), .awake);
        }
        return self.request(io, a, log, tmp, user);
    }

    /// `user` is a curl option, which goes to its standard input because other
    /// users of the machine can read arguments. Why curl failed goes to `log`.
    fn request(self: Download, io: std.Io, a: Allocator, log: *std.Io.Writer, tmp: Str, user: ?Str) !Answer {
        const status = try output(io, a, &.{
            try engine.systemTool(a, "curl"), "-q",                                       "-fsSL",
            "--globoff",                      "--proto",                                  "=https",
            "--proto-redir",                  "=https",                                   "--max-redirs",
            "0",                              "--connect-timeout",                        "20",
            "--speed-limit",                  "1000",                                     "--speed-time",
            "30",                             "--max-time",                               "600",
            "--max-filesize",                 std.fmt.comptimePrint("{d}", .{max_bytes}), "--write-out",
            "\\n%{http_code}",                "--config",                                 "-",
            "--stderr",                       "-",                                        "-o",
            tmp,                              "--",                                       self.url,
        }, user orelse "") orelse return .failed;
        if (status.ok) return .done;
        // curl's message, then a line with the status code.
        const end = std.mem.findScalarLast(u8, status.text, '\n') orelse 0;
        const message = std.mem.trim(u8, status.text[0..end], "\r\n");
        if (message.len > 0) try log.print("{s}\n", .{message});
        const answer = std.mem.trim(u8, status.text[end..], "\r\n");
        // GitHub says 404 for a private repository.
        for ([_]Str{ "401", "403", "404" }) |code| if (std.mem.eql(u8, answer, code)) return .refused;
        return .failed;
    }
};

/// The digest of a file, without holding all of it.
pub fn hashFile(comptime Hash: type, io: std.Io, path: Str) ![Hash.digest_length]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    var hash = Hash.init(.{});
    while (true) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        hash.update(chunk);
        reader.interface.toss(chunk.len);
    }
    var digest: [Hash.digest_length]u8 = undefined;
    hash.final(&digest);
    return digest;
}

/// What a host tool wrote, or null if there is no such tool.
pub fn output(io: std.Io, a: Allocator, argv: []const Str, input: Str) !?struct { ok: bool, text: Str } {
    var child = engine.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    errdefer child.kill(io);
    child.stdin.?.writeStreamingAll(io, input) catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const text = try reader.interface.allocRemaining(a, .limited(64 * 1024));
    const term = try child.wait(io);
    return .{ .ok = term == .exited and term.exited == 0, .text = text };
}

pub const Answer = enum { done, refused, failed };

/// The host whose login a URL needs, or null if its name is odd.
fn loginHost(url: Str) ?Str {
    const rest = url["https://".len..];
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
    for (authority) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".-:[]", c) == null) return null;
    // GitHub serves archives from a host of their own, with the same logins.
    return if (std.mem.eql(u8, authority, "codeload.github.com")) "github.com" else authority;
}

/// What Git answered for each host, so that a build asks once.
var logins: std.StringHashMapUnmanaged(?Str) = .empty;
var asking: std.Io.Mutex = .init;

fn login(io: std.Io, a: Allocator, host: Str) !?Str {
    asking.lockUncancelable(io);
    defer asking.unlock(io);
    if (logins.get(host)) |known| return if (known) |user| try a.dupe(u8, user) else null;
    const found = try askGit(io, a, host);
    const gpa = std.heap.page_allocator;
    try logins.put(gpa, try gpa.dupe(u8, host), if (found) |user| try gpa.dupe(u8, user) else null);
    return found;
}

/// Asks Git again next time, as the login may have expired.
fn forget(io: std.Io, host: Str) void {
    asking.lockUncancelable(io);
    defer asking.unlock(io);
    _ = logins.remove(host);
}

/// The login that Git's credential helpers have for a host, as a line of
/// curl's configuration. Git must not ask the user, who may not be there.
fn askGit(io: std.Io, a: Allocator, host: Str) !?Str {
    const found = try output(
        io,
        a,
        &.{ "git", "-c", "core.askPass=true", "-c", "credential.interactive=false", "credential", "fill" },
        try std.fmt.allocPrint(a, "protocol=https\nhost={s}\n\n", .{host}),
    ) orelse return null;
    if (!found.ok) return null;
    var name: Str = "";
    var password: Str = "";
    var lines = std.mem.tokenizeAny(u8, found.text, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "username=")) |value| name = value;
        if (std.mem.cutPrefix(u8, line, "password=")) |value| password = value;
    }
    if (password.len == 0) return null;
    var config: std.ArrayList(u8) = .empty;
    try config.appendSlice(a, "user = \"");
    for ([_]Str{ name, ":", password }) |part| for (part) |c| {
        if (c == '"' or c == '\\') try config.append(a, '\\');
        try config.append(a, c);
    };
    try config.appendSlice(a, "\"\n");
    return config.items;
}
