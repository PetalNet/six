//! Results that a repository publishes for its own packages, which others can
//! download instead of compiling.
//!
//! A repository suggests its cache in `six.cache`. The user answers for this
//! device, in their own settings. The cache is an OCI registry: a snapshot is one
//! manifest for each commit and platform. The manifest names every file by its
//! SHA-256, and GitHub attests the manifest's own.
const std = @import("std");
const cleanup = @import("cleanup.zig");
const engine = @import("engine.zig");
const download = @import("download.zig");
const sigstore = @import("sigstore.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const manifest_type = "application/vnd.oci.image.manifest.v1+json";
const index_type = "application/vnd.oci.image.index.v1+json";
const snapshot_type = "application/vnd.six.snapshot.v1+json";
const output_type = "application/vnd.six.output.v1.tar+gzip";
const max_text = 64 * 1024 * 1024;
const offers_path = ".out/offers";

/// What `six.cache` holds.
const Offer = struct {
    /// A registry and a name there, such as `ghcr.io/acme/tools/six`.
    from: Str,
    /// The permanent number of the repository on GitHub.
    github: u64,
    /// The workflow that signs, such as `acme/six/.github/workflows/publish.yml`.
    workflow: Str,
    /// The branch or tag that it publishes, such as `refs/heads/main`.
    ref: Str,

    /// These texts reach the terminal, URLs and the user's settings.
    fn check(self: Offer) !void {
        for ([_]Str{ self.from, self.workflow, self.ref }) |text| {
            if (text.len == 0 or text.len > 512) return error.InvalidCacheFile;
            for (text) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-:/+", c) == null) return error.InvalidCacheFile;
        }
        const slash = std.mem.findScalar(u8, self.from, '/') orelse return error.InvalidCacheFile;
        if (slash == 0 or std.mem.find(u8, self.from, "//") != null or std.mem.find(u8, self.from, "..") != null or std.mem.endsWith(u8, self.from, "/")) return error.InvalidCacheFile;
    }

    fn signer(self: Offer, a: Allocator) !Str {
        return std.fmt.allocPrint(a, "{d} {s} {s}", .{ self.github, self.workflow, self.ref });
    }
};

/// A record of the actions that a build ran.
pub const Snapshot = struct {
    version: u32 = 1,
    platform: Str,
    actions: []const Action,

    pub const Action = struct { key: Str, name: Str, outputs: []const Output };
    /// `blob` is the SHA-256 of an archive that holds the output.
    pub const Output = struct { name: Str, entry: Str, tree: ?Str = null, blob: Str };

    fn find(self: Snapshot, key: Str) ?Action {
        for (self.actions) |action| if (std.mem.eql(u8, action.key, key)) return action;
        return null;
    }
};

/// Where a package comes from: a GitHub repository at a commit.
const Source = struct {
    /// `OWNER/NAME`
    name: Str,
    commit: Str,

    fn parse(url: Str) ?Source {
        const path = std.mem.cutPrefix(u8, url, "https://codeload.github.com/") orelse return null;
        const at = std.mem.find(u8, path, "/tar.gz/") orelse return null;
        const name = path[0..at];
        if (!isPlace(name) or std.mem.countScalar(u8, name, '/') != 1) return null;
        return .{ .name = name, .commit = path[at + "/tar.gz/".len ..] };
    }

    fn pinned(self: Source) bool {
        return (self.commit.len == 40 or self.commit.len == 64) and for (self.commit) |c| {
            if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) break false;
        } else true;
    }
};

/// Whether `name` is `OWNER` or `OWNER/NAME`.
fn isPlace(name: Str) bool {
    var parts = std.mem.splitScalar(u8, name, '/');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._-", c) == null) return false;
    }
    return count == 1 or count == 2;
}

// The user's answers. Each line is `trust` or `decline`, a place such as
// `github.com/acme/tools` or `github.com/acme`, and who signs its results, once
// Six has seen that. A place can also be `ssh:HOST`, for remote builds.

/// Six's directory in the user's settings, which `openSettings` sets.
var settings: Str = "";
var answering: std.Io.Mutex = .init;

pub fn openSettings(a: Allocator, env: std.process.Environ) !void {
    const names = if (@import("builtin").os.tag == .windows) .{.{ "APPDATA", "" }} else .{ .{ "XDG_CONFIG_HOME", "" }, .{ "HOME", ".config" } };
    inline for (names) |name| {
        const base = env.getAlloc(a, name[0]) catch |err| switch (err) {
            error.EnvironmentVariableMissing => "",
            else => return err,
        };
        if (base.len > 0) {
            // A relative one would lie in the workspace, which can't answer.
            if (!std.fs.path.isAbsolute(base)) return error.RelativeSettingsDirectory;
            settings = try std.fs.path.join(a, &.{ base, name[1], "six" });
            return;
        }
    }
    return error.SettingsDirectoryUnknown;
}

pub const Answer = enum { trust, decline };
const Answered = struct { answer: Answer, place: Str, signer: Str };

fn readAnswers(io: std.Io, a: Allocator) ![]const Answered {
    const path = try std.fs.path.join(a, &.{ settings, "publishers" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_text)) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var found: std.ArrayList(Answered) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        var words = std.mem.splitScalar(u8, line, ' ');
        const answer = std.meta.stringToEnum(Answer, words.first()) orelse return error.InvalidPublishersFile;
        try found.append(a, .{ .answer = answer, .place = words.next() orelse return error.InvalidPublishersFile, .signer = words.rest() });
    }
    return found.items;
}

fn answerFor(answers: []const Answered, place: Str) ?Answered {
    for (answers) |one| if (isSame(one.place, place)) return one;
    return null;
}

/// GitHub ignores case, but user names on a machine differ by it.
fn isSame(l: Str, r: Str) bool {
    return if (std.mem.startsWith(u8, r, ssh)) std.mem.eql(u8, l, r) else std.ascii.eqlIgnoreCase(l, r);
}

const ssh = "ssh:";

/// Whether `ssh` takes `host` as a destination, and the settings can hold it.
pub fn isHost(host: Str) bool {
    // SSH would read `-` as an option, which can run a command here. The slash
    // is from a URL, whose host is `ssh://…` as a whole.
    if (host.len == 0 or host[0] == '-' or host[0] == '/') return false;
    return for (host) |c| {
        if (std.ascii.isWhitespace(c) or std.ascii.isControl(c)) break false;
    } else true;
}

/// Whether the user trusts what `host` builds.
pub fn trustsHost(io: std.Io, a: Allocator, host: Str) !bool {
    const answered = answerFor(try readAnswers(io, a), try std.mem.concat(a, u8, &.{ ssh, host })) orelse return false;
    return answered.answer == .trust;
}

/// Saves the user's answer for a place, in the place of an earlier one.
fn save(io: std.Io, a: Allocator, answer: Answer, place: Str, signer: Str) !void {
    answering.lockUncancelable(io);
    defer answering.unlock(io);
    const cwd = std.Io.Dir.cwd();
    var text: std.ArrayList(u8) = .empty;
    for (try readAnswers(io, a)) |one| {
        if (isSame(one.place, place)) continue;
        try text.print(a, "{s} {s}{s}{s}\n", .{ @tagName(one.answer), one.place, if (one.signer.len > 0) " " else "", one.signer });
    }
    try text.print(a, "{s} {s}{s}{s}\n", .{ @tagName(answer), place, if (signer.len > 0) " " else "", signer });
    try cwd.createDirPath(io, settings);
    var staged = try cwd.createFileAtomic(io, try std.fs.path.join(a, &.{ settings, "publishers" }), .{ .replace = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, text.items);
    try staged.replace(io);
}

/// `six trust PLACE` and `six decline PLACE`.
pub fn answerCommand(io: std.Io, a: Allocator, out: *std.Io.Writer, answer: Answer, given: Str) !void {
    if (std.mem.cutPrefix(u8, given, ssh)) |host| {
        if (!isHost(host)) {
            try out.print("Write ssh:HOST, where HOST is what you give to --remote, such as ssh:builder@fast.example\n", .{});
            return error.InvalidRemoteHost;
        }
        try save(io, a, answer, given, "");
        return out.print("{s} --remote {s}\n", .{ if (answer == .trust) "Every repository here will reuse what six builds with" else "Builds here will not reuse what six builds with", host });
    }
    const place = std.mem.trimEnd(u8, std.mem.cutPrefix(u8, given, "https://") orelse given, "/");
    const name = std.mem.cutPrefix(u8, place, "github.com/") orelse "";
    if (!isPlace(name)) {
        try out.print("{s} is not a repository or an organization, such as github.com/acme/tools or github.com/acme. For a machine, write ssh:HOST.\n", .{given});
        return error.InvalidPublisher;
    }
    try save(io, a, answer, place, "");
    const whole = std.mem.findScalar(u8, name, '/') == null;
    try out.print("{s} {s}{s}\n", .{ if (answer == .trust) "Six will download the results that are signed for" else "Six will compile", if (whole) "every repository of " else "", place });
}

/// Asks about each repository that stopped the last build. Whether to repeat it.
pub fn ask(io: std.Io, a: Allocator, out: *std.Io.Writer) !bool {
    const text = std.Io.Dir.cwd().readFileAlloc(io, offers_path, a, .limited(max_text)) catch return false;
    var input_buffer: [256]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &input_buffer);
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const place, const signer = std.mem.cutScalar(u8, line, ' ') orelse return false;
        while (true) {
            try out.print("\nDownload the prebuilt results of {s}? [yes/no] ", .{place});
            try out.flush();
            const reply = (input.interface.takeDelimiter('\n') catch return false) orelse return false;
            const word = std.mem.trim(u8, reply, " \t\r");
            const answer: Answer = if (std.ascii.eqlIgnoreCase(word, "yes") or std.ascii.eqlIgnoreCase(word, "y"))
                .trust
            else if (std.ascii.eqlIgnoreCase(word, "no") or std.ascii.eqlIgnoreCase(word, "n"))
                .decline
            else
                continue;
            try save(io, a, answer, place, if (answer == .trust) signer else "");
            break;
        }
    }
    try out.writeAll("\n");
    try out.flush();
    return true;
}

/// What a build may do about packages of one repository.
pub const Place = union(enum) {
    /// The repository offers nothing, or the user declined.
    compile,
    unanswered: struct { offer: Offer, changed: bool },
    /// The user accepted, but this is why there are no results.
    missing: Str,
    ready: struct { offer: Offer, snapshot: Snapshot },
};

/// What one build knows about publishers. Workers share it.
pub const Session = struct {
    /// Guards the rest, and the network requests that find a snapshot.
    mutex: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    places: std.StringHashMapUnmanaged(Place) = .empty,
    /// The places that the user must answer for.
    asked: std.StringArrayHashMapUnmanaged(Str) = .empty,
    /// Packages that the user lets this build compile.
    allowed: []const Str = &.{},
    /// In a remote build, this executable. The user's answers are on this machine,
    /// which may have no other Six.
    remote_six: ?Str = null,
    /// What the user has been told.
    told: std.StringHashMapUnmanaged(void) = .empty,
    /// While publishing, what was published before.
    base: ?struct { offer: Offer, snapshot: Snapshot } = null,
    /// Whether this build is for others to download. Then nothing unsigned may
    /// come into it.
    publishing: bool = false,
    /// Set once the cache server does not answer, so that the build asks it no more.
    silent: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Session) void {
        self.arena.deinit();
    }

    /// What to do about packages from the archive at `url`, unpacked at `tree`.
    pub fn place(self: *Session, io: std.Io, log: *std.Io.Writer, url: Str, tree: Str, platform: Str) !Place {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const a = self.arena.allocator();
        if (self.places.get(url)) |known| return known;
        const found = try self.look(io, a, log, url, tree, platform);
        try self.places.put(a, try a.dupe(u8, url), found);
        return found;
    }

    fn look(self: *Session, io: std.Io, a: Allocator, log: *std.Io.Writer, url: Str, tree: Str, platform: Str) !Place {
        const source = Source.parse(url) orelse return .compile;
        const offer = try readOffer(io, a, log, try std.fs.path.join(a, &.{ tree, "six.cache" })) orelse return .compile;
        const repository = try std.fmt.allocPrint(a, "github.com/{s}", .{source.name});
        const signer = try offer.signer(a);
        const answers = answers: {
            answering.lockUncancelable(io);
            defer answering.unlock(io);
            break :answers try readAnswers(io, a);
        };
        const own = answerFor(answers, repository);
        const answered = own orelse answerFor(answers, repository[0..std.mem.findScalarLast(u8, repository, '/').?]) orelse return .{ .unanswered = .{ .offer = offer, .changed = false } };
        if (answered.answer == .decline) return .compile;
        if (answered.signer.len > 0 and !std.mem.eql(u8, answered.signer, signer)) return .{ .unanswered = .{ .offer = offer, .changed = true } };
        if (!source.pinned()) return .{ .missing = "the plan names a branch or tag of it, and results belong to a commit" };

        const cached = try std.fmt.allocPrint(a, ".out/published/{s}/{s}-{s}.json", .{ source.name, source.commit, platform });
        const snapshot = if (std.Io.Dir.cwd().readFileAlloc(io, cached, a, .limited(max_text))) |text|
            try parseSnapshot(a, text)
        else |err| if (err != error.FileNotFound) return err else fetched: {
            const tag = try std.fmt.allocPrint(a, "{s}-{s}", .{ source.commit, platform });
            const text = switch (try fetchSnapshot(io, a, log, offer, tag, .{
                .repository = source.name,
                .id = try std.fmt.allocPrint(a, "{d}", .{offer.github}),
                .ref = offer.ref,
                .workflow = offer.workflow,
                .commit = source.commit,
            })) {
                .text => |text| text,
                .missing => return .{ .missing = try std.fmt.allocPrint(a, "it published nothing for commit {s} on {s}", .{ source.commit[0..12], platform }) },
                .unreachable_host => return .{ .missing = try std.fmt.allocPrint(a, "{s} did not answer", .{offer.from}) },
            };
            const parsed = try parseSnapshot(a, text);
            if (!std.mem.eql(u8, parsed.platform, platform)) return .{ .missing = "its results are for another platform" };
            try writeAtomic(io, cached, text);
            break :fetched parsed;
        };
        // The first results from a publisher settle who signs for it.
        if (own == null or answered.signer.len == 0) try save(io, a, .trust, repository, signer);
        _ = self;
        return .{ .ready = .{ .offer = offer, .snapshot = snapshot } };
    }

    /// Prepares to publish: finds the last results of this repository, so that
    /// the build reuses their exact bytes. Tools can write others the next time.
    pub fn openBase(self: *Session, io: std.Io, log: *std.Io.Writer, platform: Str) !void {
        const a = self.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        var up: Str = "";
        const offer = while (true) {
            if (try readOffer(io, a, log, try std.mem.concat(a, u8, &.{ up, "six.cache" }))) |found| break found;
            if (cwd.access(io, try std.mem.concat(a, u8, &.{ up, ".git" }), .{})) |_| up = "" else |_| {
                up = try std.mem.concat(a, u8, &.{ up, "../" });
                if (up.len < 3 * 32) continue;
            }
            try log.writeAll("Add a six.cache to the repository first, which says where its results go and who signs them.\n");
            return error.MissingCacheFile;
        };
        const found = fetchSnapshot(io, a, log, offer, try std.fmt.allocPrint(a, "latest-{s}", .{platform}), .{
            .repository = null,
            .id = try std.fmt.allocPrint(a, "{d}", .{offer.github}),
            .ref = offer.ref,
            .workflow = offer.workflow,
            .commit = null,
        }) catch |err| {
            if (err != error.UntrustedResult) return err;
            try log.writeAll("Six will not start from the last results, which fail their check.\n");
            return;
        };
        switch (found) {
            .text => |text| self.base = .{ .offer = offer, .snapshot = try parseSnapshot(a, text) },
            .missing => try log.print("{s} has no public results yet, so Six builds everything.\n", .{offer.from}),
            // Building afresh could replace results that others already use.
            .unreachable_host => return error.CacheUnreachable,
        }
    }

    /// Whether `text` is something that the user has not been told.
    pub fn news(self: *Session, io: std.Io, text: Str) !bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const a = self.arena.allocator();
        return try self.told.fetchPut(a, try a.dupe(u8, text), {}) == null;
    }

    pub fn allows(self: *const Session, task: Str) bool {
        for (self.allowed) |name| if (std.mem.eql(u8, name, packageName(task))) return true;
        return false;
    }

    /// Tells the user why Six won't compile a package.
    pub fn explain(self: *Session, io: std.Io, out: *std.Io.Writer, package: Str, task: Str, url: Str, found: Place) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const a = self.arena.allocator();
        const name = Source.parse(url).?.name;
        const repository = try std.fmt.allocPrint(a, "github.com/{s}", .{name});
        const program = self.remote_six orelse "six";
        const reason = switch (found) {
            .compile => unreachable,
            .unanswered => |new| {
                const signer = try new.offer.signer(a);
                if ((try self.asked.getOrPutValue(a, repository, signer)).found_existing) return;
                if (new.changed) try out.print("\n{s} changed who signs its prebuilt results\n", .{repository}) else try out.print("\n{s} offers prebuilt results\n", .{repository});
                try out.print(
                    \\  from       {s}
                    \\  signed by  github:{s}#{d} at {s}
                    \\  with       {s}
                    \\
                    \\{s}  {s} trust {s}     download them
                    \\  {s} decline {s}   always compile from source
                    \\
                    \\
                , .{ new.offer.from, name, new.offer.github, new.offer.ref, new.offer.workflow, if (self.remote_six != null) "Run one of these on the remote machine, then build again:\n" else "", program, repository, program, repository });
                return out.flush();
            },
            .missing => |reason| reason,
            .ready => |ready| other: {
                for (ready.snapshot.actions) |action| if (std.mem.eql(u8, action.name, task))
                    break :other "it built this from other inputs: your plan may choose other versions, another target or another version of Six";
                break :other "it did not publish this package";
            },
        };
        try out.print("\n{s} has no prebuilt result from {s}\n  {s}\n\n  six build --compile {s}     compile it in this build\n  {s} decline {s}   always compile from source{s}\n\n", .{ std.mem.trimStart(u8, package, "/"), repository, reason, packageName(package), program, repository, if (self.remote_six != null) " (run it on the remote machine)" else "" });
        try out.flush();
    }

    /// Leaves the unanswered offers for `ask`. Whether there are any.
    pub fn saveOffers(self: *Session, io: std.Io) !bool {
        if (self.asked.count() == 0) return false;
        const a = self.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (self.asked.keys(), self.asked.values()) |repository, signer| try text.print(a, "{s} {s}\n", .{ repository, signer });
        try writeAtomic(io, offers_path, text.items);
        return true;
    }
};

/// `acme/parser` for `//packages:acme/parser@1.2.3`.
fn packageName(task: Str) Str {
    const at = std.mem.findScalar(u8, task, '@') orelse return task;
    return task[if (std.mem.findScalarLast(u8, task[0..at], ':')) |i| i + 1 else 0..at];
}

fn readOffer(io: std.Io, a: Allocator, log: *std.Io.Writer, path: Str) !?Offer {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer log.print("cannot use {s}\n", .{path}) catch {};
    const offer = std.json.parseFromSliceLeaky(Offer, a, text, .{}) catch return error.InvalidCacheFile;
    try offer.check();
    return offer;
}

fn parseSnapshot(a: Allocator, text: Str) !Snapshot {
    const snapshot = std.json.parseFromSliceLeaky(Snapshot, a, text, .{}) catch return error.InvalidSnapshot;
    if (snapshot.version != 1) return error.InvalidSnapshot;
    return snapshot;
}

fn writeAtomic(io: std.Io, path: Str, text: Str) !void {
    var staged = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, text);
    try staged.replace(io);
}

// Downloads. Everything but the first manifest is named by its digest, and
// GitHub's attestation covers that one.

const Descriptor = struct { mediaType: Str = "", artifactType: Str = "", digest: Str, size: u64 = 0 };
const Manifest = struct { config: Descriptor, layers: []const Descriptor };
const Index = struct { manifests: []const Descriptor = &.{} };

/// The text of the snapshot at `tag`, once `signer`'s attestation of it holds.
fn fetchSnapshot(io: std.Io, a: Allocator, log: *std.Io.Writer, offer: Offer, tag: Str, signer: sigstore.Signer) !Fetched {
    return fetchAttested(io, a, log, offer, tag, signer) catch |err| {
        if (err == error.UntrustedResult) try log.print("SECURITY: the results at {s}:{s} fail their check, so Six will not use them\n", .{ offer.from, tag });
        return err;
    };
}

fn fetchAttested(io: std.Io, a: Allocator, log: *std.Io.Writer, offer: Offer, tag: Str, signer: sigstore.Signer) !Fetched {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const manifest = switch (try fetchText(io, a, offer.from, "manifests", tag, manifest_type)) {
        .text => |text| text,
        .missing => return .missing,
        .unreachable_host => return .unreachable_host,
    };
    var hash: [32]u8 = undefined;
    Sha256.hash(manifest, &hash, .{});
    const digest = std.fmt.bytesToHex(hash, .lower);

    // Registries that can't list what refers to a file keep it at this tag.
    const index = switch (try fetchText(io, a, offer.from, "manifests", try std.fmt.allocPrint(a, "sha256-{s}", .{digest}), index_type)) {
        .text => |text| std.json.parseFromSliceLeaky(Index, a, text, options) catch Index{},
        .missing => Index{},
        .unreachable_host => return .unreachable_host,
    };
    var problems: std.Io.Writer.Allocating = .init(a);
    for (index.manifests) |one| {
        if (!std.mem.startsWith(u8, one.artifactType, "application/vnd.dev.sigstore.bundle")) continue;
        const holder = try fetchNamed(io, a, offer.from, "manifests", one.digest) orelse return .unreachable_host;
        const parsed = std.json.parseFromSliceLeaky(Manifest, a, holder, options) catch continue;
        if (parsed.layers.len != 1) continue;
        const bundle = try fetchNamed(io, a, offer.from, "blobs", parsed.layers[0].digest) orelse return .unreachable_host;
        sigstore.verify(a, &problems.writer, bundle, &digest, signer) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        break;
    } else {
        try log.writeAll(if (problems.written().len > 0) problems.written() else "  nothing attests them\n");
        return error.UntrustedResult;
    }
    const parsed = std.json.parseFromSliceLeaky(Manifest, a, manifest, options) catch return error.InvalidSnapshot;
    if (!std.mem.eql(u8, parsed.config.mediaType, snapshot_type)) return error.InvalidSnapshot;
    return .{ .text = try fetchNamed(io, a, offer.from, "blobs", parsed.config.digest) orelse return .unreachable_host };
}

const Fetched = union(enum) { text: Str, missing, unreachable_host };

fn fetchText(io: std.Io, a: Allocator, from: Str, kind: Str, name: Str, accept: Str) !Fetched {
    const tmp = ".out/work/.snapshot";
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, ".out/work");
    defer cwd.deleteFile(io, tmp) catch {};
    return switch (try fetchFile(io, a, from, kind, name, accept, tmp, max_text)) {
        .done => .{ .text = try cwd.readFileAlloc(io, tmp, a, .limited(max_text)) },
        .refused => .missing,
        .failed => .unreachable_host,
    };
}

/// A file named by its digest, or null if the registry doesn't send it.
fn fetchNamed(io: std.Io, a: Allocator, from: Str, kind: Str, digest: Str) !?Str {
    const hex = std.mem.cutPrefix(u8, digest, "sha256:") orelse return error.InvalidSnapshot;
    if (!isDigest(hex)) return error.InvalidSnapshot;
    const text = switch (try fetchText(io, a, from, kind, digest, manifest_type)) {
        .text => |text| text,
        else => return null,
    };
    var hash: [32]u8 = undefined;
    Sha256.hash(text, &hash, .{});
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), hex)) return error.UntrustedResult;
    return text;
}

fn isDigest(hex: Str) bool {
    return hex.len == 64 and for (hex) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) break false;
    } else true;
}

/// Tokens for each cache, which last for a few minutes.
var tokens: std.StringHashMapUnmanaged(Str) = .empty;
var asking: std.Io.Mutex = .init;

/// Downloads `kind/name` of the registry at `from`. GHCR wants a token even for
/// public files, and sends large ones from another host.
fn fetchFile(io: std.Io, a: Allocator, from: Str, kind: Str, name: Str, accept: Str, dest: Str, limit: u64) !download.Answer {
    const slash = std.mem.findScalar(u8, from, '/').?;
    const url = try std.fmt.allocPrint(a, "https://{s}/v2/{s}/{s}/{s}", .{ from[0..slash], from[slash + 1 ..], kind, name });
    for (0..4) |attempt| {
        if (attempt > 0) try std.Io.sleep(io, .fromMilliseconds(1000), .awake);
        const token = try registryToken(io, a, from[0..slash], from[slash + 1 ..], attempt > 0);
        var reply = try request(io, a, url, token, accept, dest, limit);
        // The other host must not see the token, and may not send us on.
        if (reply.status >= 300 and reply.status < 400 and std.mem.startsWith(u8, reply.location, "https://")) {
            reply = try request(io, a, reply.location, null, accept, dest, limit);
        } else if (reply.status == 401 and attempt == 0) continue;
        switch (reply.status) {
            200 => return .done,
            401, 403, 404 => return .refused,
            else => {},
        }
    }
    return .failed;
}

/// A token to read a public repository of a registry, or null if it gives none.
fn registryToken(io: std.Io, a: Allocator, host: Str, name: Str, again: bool) !?Str {
    asking.lockUncancelable(io);
    defer asking.unlock(io);
    const gpa = std.heap.page_allocator;
    const id = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ host, name });
    if (!again) if (tokens.get(id)) |known| return known;
    const tmp = ".out/work/.token";
    try std.Io.Dir.cwd().createDirPath(io, ".out/work");
    defer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
    const reply = try request(io, a, try std.fmt.allocPrint(a, "https://{s}/token?service={s}&scope=repository:{s}:pull", .{ host, host, name }), null, "application/json", tmp, 64 * 1024);
    if (reply.status != 200) return null;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, tmp, a, .limited(64 * 1024));
    const parsed = std.json.parseFromSliceLeaky(struct { token: Str }, a, text, .{ .ignore_unknown_fields = true }) catch return null;
    // It becomes part of curl's configuration.
    for (parsed.token) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._~+/=-", c) == null) return null;
    const kept = try gpa.dupe(u8, parsed.token);
    try tokens.put(gpa, id, kept);
    return kept;
}

/// One request that follows no redirect. The status is 0 if there was no answer.
fn request(io: std.Io, a: Allocator, url: Str, token: ?Str, accept: Str, dest: Str, limit: u64) !struct { status: u16, location: Str } {
    var config: std.ArrayList(u8) = .empty;
    try config.print(a, "header = \"Accept: {s}\"\n", .{accept});
    if (token) |text| try config.print(a, "header = \"Authorization: Bearer {s}\"\n", .{text});
    const result = try download.output(io, a, &.{
        try engine.systemTool(a, "curl"), "-q",                           "-s",
        "--globoff",                      "--proto",                      "=https",
        "--max-redirs",                   "0",                            "--connect-timeout",
        "20",                             "--speed-limit",                "1000",
        "--speed-time",                   "30",                           "--max-time",
        "3600",                           "--max-filesize",               try std.fmt.allocPrint(a, "{d}", .{limit}),
        "--write-out",                    "%{http_code} %{redirect_url}", "--config",
        "-",                              "-o",                           dest,
        "--",                             url,
    }, config.items) orelse return error.CurlUnavailable;
    const code, const location = std.mem.cutScalar(u8, result.text, ' ') orelse return .{ .status = 0, .location = "" };
    return .{ .status = if (result.ok) std.fmt.parseInt(u16, code, 10) catch 0 else 0, .location = location };
}

/// Brings an action's published outputs into the store, or returns null if the
/// snapshot doesn't have the action. `work` is scratch space for this action.
pub fn obtain(io: std.Io, a: Allocator, log: *std.Io.Writer, offer: Offer, snapshot: Snapshot, key: Str, outputs: []const engine.Output, work: Str) !?[]const engine.Stored {
    const action = snapshot.find(key) orelse return null;
    const cwd = std.Io.Dir.cwd();
    const stored = try a.alloc(engine.Stored, outputs.len);
    for (outputs, stored) |output, *result| {
        const published = for (action.outputs) |one| {
            if (std.mem.eql(u8, one.name, output.name)) break one;
        } else return error.InvalidSnapshot;
        if (!isDigest(published.entry) or !isDigest(published.blob) or (published.tree != null) != output.tree) return error.InvalidSnapshot;
        result.* = .{ .name = output.name, .entry = published.entry, .tree = published.tree };
        // A stored output skips the checks below, and vouches only for its entry.
        if (!result.matches()) return untrusted(log, "its record names a tree that is not the one it stores");
        if (cwd.access(io, try result.path(a), .{})) |_| {
            try cleanup.use(io, a, try engine.inCache(a, "store/{s}", .{result.entry}));
            continue;
        } else |err| if (err != error.FileNotFound) return err;

        errdefer log.print("cannot use the output {s} from {s}\n", .{ output.name, offer.from }) catch {};
        try cwd.deleteTree(io, work);
        try cwd.createDirPath(io, work);
        defer cwd.deleteTree(io, work) catch {};
        const archive = try std.fmt.allocPrint(a, "{s}.blob", .{work});
        defer cwd.deleteFile(io, archive) catch {};
        const name = try std.fmt.allocPrint(a, "sha256:{s}", .{published.blob});
        switch (try fetchFile(io, a, offer.from, "blobs", name, "*/*", archive, 10 * 1024 * 1024 * 1024)) {
            .done => {},
            .refused => return error.PublishedOutputMissing,
            .failed => return error.CacheUnreachable,
        }
        if (!std.mem.eql(u8, &std.fmt.bytesToHex(try download.hashFile(Sha256, io, archive), .lower), published.blob)) return untrusted(log, "it does not have the digest that its publisher signed");
        try unpack(io, a, archive, work, std.math.maxInt(u64));
        const kept = (try engine.keep(io, a, work, &.{.{ .name = output.name, .path = output.name, .tree = output.tree }}))[0];
        if (!std.mem.eql(u8, kept.entry, published.entry) or !std.mem.eql(u8, kept.tree orelse "", published.tree orelse "")) return untrusted(log, "its files do not have the digest that its publisher signed");
        try log.print("downloaded {s}: {s}\n", .{ output.name, try result.path(a) });
    }
    return stored;
}

fn untrusted(log: *std.Io.Writer, reason: Str) error{ UntrustedResult, WriteFailed } {
    try log.print("SECURITY: {s}\n", .{reason});
    return error.UntrustedResult;
}

/// Unpacks what `pack` wrote into `dest`, if its files have at most `limit` bytes.
fn unpack(io: std.Io, a: Allocator, archive: Str, dest: Str, limit: u64) !void {
    var budget = limit;
    var root = try std.Io.Dir.cwd().openDir(io, dest, .{});
    defer root.close(io);
    const file = try std.Io.Dir.cwd().openFile(io, archive, .{});
    defer file.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buffer);
    var gzip = std.compress.flate.Decompress.init(&reader.interface, .gzip, try a.alloc(u8, std.compress.flate.max_window_len));
    var names: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var targets: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var entries = std.tar.Iterator.init(&gzip.reader, .{ .file_name_buffer = &names, .link_name_buffer = &targets });
    // Links come last, so that nothing is written through one.
    var links: std.ArrayList(struct { Str, Str }) = .empty;
    while (try entries.next()) |entry| {
        const name = std.mem.trimEnd(u8, entry.name, "/");
        try engine.checkPath(name);
        if (std.fs.path.dirname(name)) |parent| try root.createDirPath(io, parent);
        switch (entry.kind) {
            .directory => try root.createDirPath(io, name),
            .sym_link => try links.append(a, .{ try a.dupe(u8, name), try a.dupe(u8, entry.link_name) }),
            .file => {
                if (entry.size > budget) return error.ArchiveTooLarge;
                budget -= entry.size;
                engine.forking.lockSharedUncancelable(io);
                defer engine.forking.unlockShared(io);
                const out = try root.createFile(io, name, .{ .exclusive = true, .permissions = if (entry.mode & 0o100 != 0) .executable_file else .default_file });
                defer out.close(io);
                var write_buffer: [64 * 1024]u8 = undefined;
                var writer = out.writerStreaming(io, &write_buffer);
                try entries.streamRemaining(entry, &writer.interface);
                try writer.interface.flush();
            },
        }
    }
    for (links.items) |link| try root.symLink(io, link[1], link[0], .{});
}

/// Writes outputs from the store as an archive that `unpack` reads. Their names
/// there start with `prefix`. A `record` becomes a file of that name.
fn pack(io: std.Io, a: Allocator, outputs: []const engine.Stored, prefix: Str, record: ?Str, dest: Str) !void {
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(io, dest, .{});
    defer file.close(io);
    var write_buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(io, &write_buffer);
    var gzip = try std.compress.flate.Compress.init(&writer.interface, try a.alloc(u8, std.compress.flate.max_window_len), .gzip, if (record == null) .default else .fastest);
    var tar: std.tar.Writer = .{ .underlying_writer = &gzip.writer };
    if (record) |text| try tar.writeFileBytes("record", text, .{ .mode = 0o644 });
    for (outputs) |output| try packOutput(io, a, &tar, output, try std.mem.concat(a, u8, &.{ prefix, output.name }));
    try tar.finishPedantically();
    try gzip.finish();
    try writer.interface.flush();
}

fn packOutput(io: std.Io, a: Allocator, tar: *std.tar.Writer, output: engine.Stored, place: Str) !void {
    const root = try output.path(a);
    if (output.tree != null) {
        try tar.writeDir(place, .{ .mode = 0o755 });
        for (try engine.treeEntries(io, a, root)) |entry| {
            const name = try std.fmt.allocPrint(a, "{s}/{s}", .{ place, entry.path });
            switch (entry.kind) {
                .directory => try tar.writeDir(name, .{ .mode = 0o755 }),
                .sym_link => try tar.writeLink(name, entry.link, .{ .mode = 0o777 }),
                else => try packFile(io, tar, name, try std.fs.path.join(a, &.{ root, entry.path }), entry.executable),
            }
        }
    } else {
        const tree = try engine.Tree.list(io, a, root, &.{});
        if (tree.directory) try tar.writeDir(place, .{ .mode = 0o755 });
        for (tree.files) |entry| {
            const name = if (tree.directory) try std.fmt.allocPrint(a, "{s}/{s}", .{ place, entry.path }) else place;
            try packFile(io, tar, name, try tree.join(a, root, entry), entry.executable);
        }
    }
}

fn packFile(io: std.Io, tar: *std.tar.Writer, name: Str, path: Str, executable: bool) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    try tar.writeFileStream(name, (try file.stat(io)).size, &reader.interface, .{ .mode = if (executable) 0o755 else 0o644 });
}

// A cache server on this machine, such as one that a CI action starts to keep
// each result in its host's cache. Whoever runs Six names it, never a plan, so
// its results count as the user's own. Nothing signs them.

/// What an archive on the server says that it holds.
const Record = struct { version: u32 = 1, key: Str, outputs: []const engine.Stored };

/// The most that Six unpacks for one action, since nobody vouches for the size.
const max_unpacked = 16 * 1024 * 1024 * 1024;

/// The server's URL, or empty if there is none. `openServer` sets it.
pub var server: Str = "";

pub fn openServer(a: Allocator, env: std.process.Environ) !void {
    const url = env.getAlloc(a, "SIX_CACHE_SERVER") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return,
        else => return err,
    };
    if (url.len == 0) return;
    const rest = std.mem.cutPrefix(u8, url, "http://127.0.0.1:") orelse return error.InvalidCacheServer;
    const port, const path = std.mem.cutScalar(u8, rest, '/') orelse .{ rest, "" };
    if ((std.fmt.parseInt(u16, port, 10) catch 0) == 0) return error.InvalidCacheServer;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_-/", c) == null) return error.InvalidCacheServer;
    // A tree on Windows is one archive, which `pack` cannot read.
    if (@import("builtin").os.tag == .windows) return error.CacheServerUnsupported;
    server = std.mem.trimEnd(u8, url, "/");
}

/// How much of an archive Six asks for first. Its record is at the start, and
/// many archives are no larger.
const head_size = 64 * 1024;

/// Sends or receives the archive of the action `key`, or with `peek` its first
/// `head_size` bytes. The status is 0 if the server did not answer.
fn exchange(io: std.Io, a: Allocator, key: Str, way: enum { get, peek, put }, file: Str) !u16 {
    const head = std.fmt.comptimePrint("0-{d}", .{head_size - 1});
    const result = try download.output(io, a, &.{
        try engine.systemTool(a, "curl"),                               "-q",                                                        "-s",
        "--globoff",                                                    "--proto",                                                   "=http",
        "--noproxy",                                                    "*",                                                         "--connect-timeout",
        "5",                                                            "--speed-limit",                                             "1000",
        "--speed-time",                                                 "60",                                                        "--write-out",
        "%{http_code}",                                                 "-o",                                                        if (way == .put) "/dev/null" else file,
        if (way == .put) "-T" else "--range",                           if (way == .put) file else if (way == .peek) head else "0-", "--",
        try std.fmt.allocPrint(a, "{s}/actions/{s}", .{ server, key }),
    }, "") orelse return error.CurlUnavailable;
    return if (result.ok) std.fmt.parseInt(u16, result.text, 10) catch 0 else 0;
}

fn unanswered(session: *Session, log: *std.Io.Writer) !void {
    if (!session.silent.swap(true, .monotonic)) try log.print("The cache server at {s} does not answer, so Six goes on without it.\n", .{server});
}

/// What the cache server has for an action. If the outputs are `absent` from the
/// store, only their digests came.
pub const Found = struct { outputs: []const engine.Stored, absent: bool = false };

/// Brings an action's outputs from the cache server into the store, or returns
/// null if it has none that Six can use. Unless Six needs the outputs `whole`,
/// those of a large archive stay there. `work` is scratch space.
pub fn receive(session: *Session, io: std.Io, a: Allocator, log: *std.Io.Writer, key: Str, outputs: []const engine.Output, work: Str, whole: bool) !?Found {
    if (server.len == 0 or session.publishing or session.silent.load(.monotonic)) return null;
    return unpackAction(session, io, a, log, key, outputs, work, whole) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {
            try log.print("cannot use what the cache server has for {s}: {s}\n", .{ key, @errorName(err) });
            return null;
        },
    };
}

/// What the record at the start of an archive says that the action `key` made.
/// The rest of the archive may be missing.
fn readRecord(io: std.Io, a: Allocator, archive: Str, key: Str, outputs: []const engine.Output) ![]const engine.Stored {
    const file = try std.Io.Dir.cwd().openFile(io, archive, .{});
    defer file.close(io);
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buffer);
    var gzip = std.compress.flate.Decompress.init(&reader.interface, .gzip, try a.alloc(u8, std.compress.flate.max_window_len));
    var names: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var targets: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var entries = std.tar.Iterator.init(&gzip.reader, .{ .file_name_buffer = &names, .link_name_buffer = &targets });
    const entry = try entries.next() orelse return error.DamagedResult;
    if (entry.kind != .file or !std.mem.eql(u8, entry.name, "record") or entry.size > max_text) return error.DamagedResult;
    var text: std.Io.Writer.Allocating = .init(a);
    try entries.streamRemaining(entry, &text.writer);
    const record = try std.json.parseFromSliceLeaky(Record, a, text.written(), .{});
    if (record.version != 1 or !std.mem.eql(u8, record.key, key)) return error.OtherResult;
    if (record.outputs.len != outputs.len) return error.DamagedResult;
    // Entries become paths, and later actions key on them.
    for (record.outputs, outputs) |sent, wanted| {
        if (!std.mem.eql(u8, sent.name, wanted.name) or (sent.tree != null) != wanted.tree) return error.DamagedResult;
        if (!isDigest(sent.entry) or !isDigest(sent.tree orelse sent.entry) or !sent.matches()) return error.DamagedResult;
    }
    return record.outputs;
}

fn unpackAction(session: *Session, io: std.Io, a: Allocator, log: *std.Io.Writer, key: Str, outputs: []const engine.Output, work: Str, whole: bool) !?Found {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(io, work);
    try cwd.createDirPath(io, work);
    defer cwd.deleteTree(io, work) catch {};
    const archive = try std.fmt.allocPrint(a, "{s}.blob", .{work});
    defer cwd.deleteFile(io, archive) catch {};
    switch (try exchange(io, a, key, if (whole) .get else .peek, archive)) {
        200 => {},
        206 => if (!whole and (try cwd.statFile(io, archive, .{})).size >= head_size) {
            const sent = readRecord(io, a, archive, key, outputs) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                // The whole archive may still do, and says so if not.
                else => return unpackAction(session, io, a, log, key, outputs, work, true),
            };
            return .{ .outputs = sent, .absent = true };
        },
        0 => {
            try unanswered(session, log);
            return null;
        },
        else => return null,
    }
    try unpack(io, a, archive, work, max_unpacked);
    const text = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/record", .{work}), a, .limited(max_text));
    const record = try std.json.parseFromSliceLeaky(Record, a, text, .{});
    if (record.version != 1 or !std.mem.eql(u8, record.key, key)) return error.OtherResult;
    const places = try a.alloc(engine.Output, outputs.len);
    for (outputs, places) |output, *place| place.* = .{ .name = output.name, .path = try std.fmt.allocPrint(a, "outputs/{s}", .{output.name}), .tree = output.tree };
    const kept = try engine.keep(io, a, work, places);
    // The transfer may have damaged them.
    if (record.outputs.len != kept.len) return error.DamagedResult;
    for (record.outputs, kept) |sent, got| {
        if (!std.mem.eql(u8, sent.name, got.name) or !std.mem.eql(u8, sent.entry, got.entry) or !std.mem.eql(u8, sent.tree orelse "", got.tree orelse "")) return error.DamagedResult;
    }
    return .{ .outputs = kept };
}

/// Gives the cache server what an action made. A failure costs only a later
/// build's time.
pub fn send(session: *Session, io: std.Io, a: Allocator, log: *std.Io.Writer, key: Str, made: []const engine.Stored, work: Str) !void {
    if (server.len == 0 or session.publishing or session.silent.load(.monotonic)) return;
    packAction(session, io, a, log, key, made, work) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => try log.print("cannot give the cache server {s}: {s}\n", .{ key, @errorName(err) }),
    };
}

fn packAction(session: *Session, io: std.Io, a: Allocator, log: *std.Io.Writer, key: Str, made: []const engine.Stored, work: Str) !void {
    const cwd = std.Io.Dir.cwd();
    const archive = try std.fmt.allocPrint(a, "{s}.blob", .{work});
    defer cwd.deleteFile(io, archive) catch {};
    try pack(io, a, made, "outputs/", try std.json.Stringify.valueAlloc(a, Record{ .key = key, .outputs = made }, .{}), archive);
    switch (try exchange(io, a, key, .put, archive)) {
        200...299 => {},
        0 => try unanswered(session, log),
        else => |status| try log.print("the cache server refused {s} with status {d}\n", .{ key, status }),
    }
}

pub const Made = struct { key: Str, name: Str, outputs: []const engine.Stored };

/// Writes a snapshot of what a build made to the new directory `dir`, as an OCI
/// image layout. The same results always give the same digest.
pub fn write(io: std.Io, a: Allocator, dir: Str, platform: Str, made: []Made) !void {
    if (made.len == 0) return error.NothingToPublish;
    const cwd = std.Io.Dir.cwd();
    const blobs = try std.fs.path.join(a, &.{ dir, "blobs", "sha256" });
    if (cwd.access(io, dir, .{})) |_| return error.PathAlreadyExists else |err| if (err != error.FileNotFound) return err;
    try cwd.createDirPath(io, blobs);
    std.mem.sort(Made, made, {}, struct {
        fn lessThan(_: void, l: Made, r: Made) bool {
            return std.mem.lessThan(u8, l.key, r.key);
        }
    }.lessThan);
    var packed_entries: std.StringArrayHashMapUnmanaged(Descriptor) = .empty;
    var actions: std.ArrayList(Snapshot.Action) = .empty;
    for (made, 0..) |action, i| {
        // Several tasks can be one action.
        if (i > 0 and std.mem.eql(u8, made[i - 1].key, action.key)) continue;
        const outputs = try a.alloc(Snapshot.Output, action.outputs.len);
        for (action.outputs, outputs) |output, *result| {
            const found = try packed_entries.getOrPut(a, output.entry);
            if (!found.found_existing) {
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                const tmp = try std.fs.path.join(a, &.{ dir, ".part" });
                try pack(io, scratch.allocator(), &.{output}, "", null, tmp);
                const hex = std.fmt.bytesToHex(try download.hashFile(Sha256, io, tmp), .lower);
                const size = (try cwd.statFile(io, tmp, .{})).size;
                try cwd.rename(tmp, cwd, try std.fs.path.join(a, &.{ blobs, &hex }), io);
                found.value_ptr.* = .{ .mediaType = output_type, .digest = try std.fmt.allocPrint(a, "sha256:{s}", .{hex}), .size = size };
            }
            result.* = .{ .name = output.name, .entry = output.entry, .tree = output.tree, .blob = found.value_ptr.digest["sha256:".len..] };
        }
        try actions.append(a, .{ .key = action.key, .name = action.name, .outputs = outputs });
    }
    const config = try writeBlob(io, a, blobs, snapshot_type, try std.json.Stringify.valueAlloc(a, Snapshot{ .platform = platform, .actions = actions.items }, .{ .emit_null_optional_fields = false }));
    const Plain = struct { mediaType: Str, digest: Str, size: u64 };
    var layers: std.ArrayList(Plain) = .empty;
    for (packed_entries.values()) |layer| try layers.append(a, .{ .mediaType = layer.mediaType, .digest = layer.digest, .size = layer.size });
    const manifest = try writeBlob(io, a, blobs, manifest_type, try std.json.Stringify.valueAlloc(a, .{
        .schemaVersion = 2,
        .mediaType = manifest_type,
        .config = Plain{ .mediaType = snapshot_type, .digest = config.digest, .size = config.size },
        .layers = layers.items,
    }, .{}));
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "oci-layout" }), .data = "{\"imageLayoutVersion\":\"1.0.0\"}" });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "index.json" }), .data = try std.json.Stringify.valueAlloc(a, .{
        .schemaVersion = 2,
        .mediaType = index_type,
        .manifests = [_]Plain{.{ .mediaType = manifest_type, .digest = manifest.digest, .size = manifest.size }},
    }, .{}) });
}

fn writeBlob(io: std.Io, a: Allocator, blobs: Str, media_type: Str, text: Str) !Descriptor {
    var hash: [32]u8 = undefined;
    Sha256.hash(text, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ blobs, &hex }), .data = text });
    return .{ .mediaType = media_type, .digest = try std.fmt.allocPrint(a, "sha256:{s}", .{hex}), .size = text.len };
}
