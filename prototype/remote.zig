// `six build --remote HOST` runs a whole build on another Linux machine through
// the user's own `ssh`. It sends the source and, if the machine lacks it, this
// executable. Then it fetches the outputs that the group ends in, and stores them
// here. From a host that the user trusts, it fetches the outputs of every action and
// records those, so that later builds here need not run them.
const std = @import("std");
const builtin = @import("builtin");
const cleanup = @import("cleanup.zig");
const engine = @import("engine.zig");
const events = @import("events.zig");
const prebuilt = @import("prebuilt.zig");

const system = "Linux " ++ @tagName(builtin.cpu.arch);
/// Starts the lines of the script that are for this process, since a login
/// shell's own startup files may print too.
const mark = "six-remote ";

/// Runs under `sh -c` on the remote machine, with the system, Six's digest and
/// size, the workspace's name, the source's size, the descriptor that the build
/// prints to, and then arguments for `six build`. Everything uses one connection, so
/// SSH asks for a password once. Standard input carries Six, if wanted, and the
/// source, and then stays open: if it closes, the client has gone, so everything
/// here stops. After the build comes a line, and what to send from the store, each
/// with a final zero. The workspace and the store stay for the next build. No single quotes
/// or backslashes, since login shells differ in how they read those.
const script =
    \\set -eu
    \\fail() { echo "six: $1" >&2; exit 1; }
    \\system=$(uname -sm)
    \\[ "$system" = "$1" ] || fail "the remote machine runs $system, but this six is for $1"
    \\for tool in bash bwrap curl flock sha256sum tar xz zstd; do
    \\  command -v "$tool" >/dev/null || fail "the remote machine needs $tool"
    \\done
    \\cache="${XDG_CACHE_HOME:-$HOME/.cache}/six"
    \\base="$cache/remote"
    \\six="$base/six-$2"
    \\(umask 077; mkdir -p "$base/$4")
    \\umask 022
    \\exec 3<&0
    \\if [ -x "$six" ]; then echo "six-remote have"; else
    \\  echo "six-remote need"
    \\  copy=$(mktemp "$base/copy.XXXXXX")
    \\  head -c "$3" >"$copy"
    \\  [ "$(sha256sum <"$copy")" = "$2  -" ] || { rm -f "$copy"; fail "the remote machine did not get all of six"; }
    \\  chmod 755 "$copy"
    \\  mv -f "$copy" "$six"
    \\fi
    \\cd "$base/$4"
    \\exec 9>lock
    \\touch "$six" lock
    \\flock -n 9 || { echo "six: waiting for another remote build of this workspace" >&2; flock 9; }
    \\mkdir -p source
    \\cd source
    \\find . -mindepth 1 -maxdepth 1 ! -name .out -exec rm -rf {} +
    \\head -c "$5" | tar -xf - --no-same-owner --no-same-permissions
    \\to=$6
    \\shift 6
    \\SIX_RESULTS=../results "$six" build "$@" --no-link </dev/null >&"$to" 3<&- &
    \\build=$!
    \\{ read -r go <&3 || kill 0; } >/dev/null 2>&1 9>&- &
    \\watch=$!
    \\code=0
    \\wait "$build" || code=$?
    \\[ "$code" = 0 ] || { kill "$watch"; exit "$code"; }
    \\mkdir -p "$cache/store"
    \\cat ../results
    \\wait "$watch"
    \\exec tar -C "$cache/store" -cf - --mode=u+w --null -T - <&3
;

pub const Request = struct {
    host: []const u8,
    /// The group, then a line for each package that may compile.
    group: []const u8,
    /// Print the whole log instead of events.
    verbose: bool,
    fail_fast: bool,
    /// Leave `result` as it is.
    no_link: bool,
    target: engine.Target,
};

/// Builds a group of the workspace in the current directory on `request.host`, then
/// stores its outputs here and links `result` to them. Returns the exit status of
/// the remote build. Its log goes to `out`, or its events to `sink`.
pub fn build(io: std.Io, a: std.mem.Allocator, request: Request, out: *std.Io.Writer, sink: events.Sink) !u8 {
    if (request.verbose) return transfer(io, a, request, out, null);
    var relay: Relay = .{ .a = a, .sink = sink, .host = request.host };
    const code = transfer(io, a, request, out, &relay) catch |err| {
        // The last event says why, if any came.
        if (relay.time_ms == null) return err;
        relay.finish(@errorName(err)) catch return err;
        return 1;
    };
    try relay.finish(if (code == 0) null else "RemoteDisconnected");
    return code;
}

/// What a remote build made. `actions` is as in `engine.Outcome`.
const Made = struct { outputs: []const engine.Named, actions: ?[]const engine.Recorded };

/// Writes the script's line about what the build made to `file`. The script reads the
/// store after this build lets go of the cache, and a build can take over a day, so
/// this marks all of that as used now.
pub fn list(io: std.Io, a: std.mem.Allocator, file: []const u8, outcome: engine.Outcome) !void {
    for (outcome.outputs) |one| try markEntry(io, a, one.output);
    for (outcome.actions orelse &.{}) |action| for (action.outputs) |output| try markEntry(io, a, output);
    try cleanup.use(io, a, try std.fs.path.join(a, &.{ std.fs.path.dirname(file).?, "lock" }));
    try cleanup.use(io, a, try std.process.executablePathAlloc(io, a));
    const made: Made = .{ .outputs = outcome.outputs, .actions = outcome.actions };
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = try std.fmt.allocPrint(a, mark ++ "{f}\n", .{std.json.fmt(made, .{})}) });
}

fn markEntry(io: std.Io, a: std.mem.Allocator, output: engine.Stored) !void {
    try cleanup.use(io, a, try engine.inCache(a, "store/{s}", .{output.entry}));
}

/// Passes on the events of a remote build, but `done` only once its outputs are here.
const Relay = struct {
    a: std.mem.Allocator,
    sink: events.Sink,
    host: []const u8,
    /// When the last event came, if any did.
    time_ms: ?u64 = null,
    done: ?events.Timed = null,
    links: []const events.Output = &.{},

    fn take(self: *Relay, line: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var timed = try events.Timed.parse(a, line) orelse return error.UnknownRemoteEvent;
        self.time_ms = timed.time_ms;
        switch (timed.event) {
            .done => {
                // It keeps parts of the line.
                self.done = try events.Timed.parse(self.a, try self.a.dupe(u8, line));
                return;
            },
            inline .cached, .finished => |*event| {
                const outputs = try a.dupe(events.Output, event.outputs);
                for (outputs) |*output| output.path = try self.place(a, output.*);
                event.outputs = outputs;
            },
            else => {},
        }
        try self.sink.send(self.sink.context, timed);
    }

    /// Where an output is here once the build is done, if the group ends in it. A
    /// download stays on the remote machine, so its path names that.
    fn place(self: *Relay, a: std.mem.Allocator, output: events.Output) ![]const u8 {
        if (std.mem.cutSuffix(u8, output.path, try std.fmt.allocPrint(a, "/{s}", .{output.name}))) |entry| {
            if (std.mem.eql(u8, std.fs.path.basename(std.fs.path.dirname(entry) orelse ""), "store"))
                return (engine.Stored{ .name = output.name, .entry = std.fs.path.basename(entry) }).path(a);
        }
        return std.fmt.allocPrint(a, "{s}:{s}", .{ self.host, output.path });
    }

    fn notice(self: *Relay, text: []const u8) !void {
        if (text.len == 0) return;
        try self.sink.send(self.sink.context, .{ .time_ms = self.time_ms orelse 0, .event = .{ .notice = .{ .text = try events.clean(self.a, text) } } });
    }

    /// Ends the events, if any came. `failure` is why there are no outputs, unless
    /// the build itself said why.
    fn finish(self: *Relay, failure: ?[]const u8) !void {
        var last: events.Timed = self.done orelse .{ .time_ms = self.time_ms orelse return, .event = .{ .done = .{} } };
        const done = &last.event.done;
        done.links = self.links;
        if (failure) |reason| if (done.@"error" == null) {
            done.@"error" = reason;
            done.results = &.{};
        };
        try self.sink.send(self.sink.context, last);
    }
};

fn transfer(io: std.Io, a: std.mem.Allocator, request: Request, log_out: *std.Io.Writer, relay: ?*Relay) !u8 {
    if (builtin.os.tag == .windows) return error.RemoteUnavailableOnWindows;
    if (!prebuilt.isHost(request.host)) return error.InvalidRemoteHost;
    const trusted = try prebuilt.trustsHost(io, a, request.host);
    const cwd = std.Io.Dir.cwd();
    const workspace = try workspaceName(io, a);
    const held = try cleanup.hold(io, a);
    defer held.close(io);
    try cwd.createDirPath(io, try engine.inCache(a, "locks", .{}));
    // The kernel releases the lock however this process dies.
    const lock = try cwd.createFile(io, try engine.inCache(a, "locks/remote-{s}", .{workspace}), .{ .truncate = false });
    defer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) {
        std.debug.print("six: waiting for another remote build of this workspace\n", .{});
        try lock.lock(io, .exclusive);
    }
    try cwd.createDirPath(io, try engine.inCache(a, "work", .{}));
    const work = try engine.inCache(a, "work/remote-{s}", .{workspace});
    try cwd.deleteTree(io, work);
    // Other users may be able to enter the cache, but not the workspace.
    try cwd.createDir(io, work, .fromMode(0o700));
    defer cwd.deleteTree(io, work) catch {};

    const archive = try std.fs.path.join(a, &.{ work, "source.tar" });
    try pack(io, a, archive, try std.fs.path.join(a, &.{ work, "files" }));
    const source = try cwd.openFile(io, archive, .{});
    defer source.close(io);
    const source_size = (try source.stat(io)).size;
    const six = try cwd.readFileAlloc(io, "/proc/self/exe", a, .limited(256 * 1024 * 1024));

    var command: std.Io.Writer.Allocating = .init(a);
    const w = &command.writer;
    try w.print("sh -c '{s}' six '{s}' {s} {d} {s} {d} {d} ", .{ script, system, hex(six), six.len, workspace, source_size, @as(u8, if (relay != null) 1 else 2) });
    var words = std.mem.splitScalar(u8, request.group, '\n');
    try quote(w, words.first());
    while (words.next()) |package| {
        try w.writeAll(" --compile ");
        try quote(w, package);
    }
    if (request.verbose) try w.writeAll(" -v");
    if (request.fail_fast) try w.writeAll(" --fail-fast");
    try w.print(" --target {s}", .{@tagName(request.target)});
    if (relay != null) try w.writeAll(" --json");
    // Without events, the log arrives as the error output of `ssh`, and goes where a
    // build here prints. That takes a second descriptor, since the results replace
    // the first.
    const log: ?std.Io.File = if (relay != null) null else blk: {
        const copied = std.os.linux.fcntl(1, std.os.linux.F.DUPFD_CLOEXEC, 3);
        if (std.os.linux.errno(copied) != .SUCCESS) return error.OutputUnavailable;
        break :blk .{ .handle = @intCast(copied), .flags = .{ .nonblocking = false } };
    };
    defer if (log) |file| file.close(io);
    var ssh = try engine.spawn(io, .{ .argv = &.{ "ssh", "-T", "--", request.host, command.written() }, .stdin = .pipe, .stdout = .pipe, .stderr = if (log) |file| .{ .file = file } else .inherit });
    errdefer ssh.kill(io);

    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = ssh.stdout.?.readerStreaming(io, &read_buffer);
    const out = &reader.interface;
    const copy = try answer(a, out, null) orelse return stopped(io, &ssh);
    var write_buffer: [64 * 1024]u8 = undefined;
    var sender = ssh.stdin.?.writerStreaming(io, &write_buffer);
    send(io, &sender.interface, if (std.mem.eql(u8, copy, "need")) six else "", source) catch return stopped(io, &ssh);
    const line = try answer(a, out, relay) orelse return stopped(io, &ssh);
    const made = std.json.parseFromSliceLeaky(Made, a, line, .{}) catch return error.RemoteResultsInvalid;
    const actions = if (trusted) made.actions orelse &.{} else &.{};
    var wanted: Wanted = .empty;
    for (made.outputs) |one| try want(io, a, &wanted, one.output);
    for (actions) |action| {
        if (!isDigest(action.key)) return error.RemoteResultsInvalid;
        for (action.outputs) |output| try want(io, a, &wanted, output);
    }
    order(&sender.interface, wanted) catch return stopped(io, &ssh);
    ssh.stdin.?.close(io);
    ssh.stdin = null;

    const results = try std.fs.path.join(a, &.{ work, "results" });
    try cwd.createDir(io, results, .default_dir);
    var tar = try engine.spawn(io, .{ .argv = &.{ "tar", "-xf", "-", "-C", results, "--no-same-owner", "--no-same-permissions" }, .stdin = .pipe });
    errdefer tar.kill(io);
    var tar_buffer: [64 * 1024]u8 = undefined;
    var unpack = tar.stdin.?.writerStreaming(io, &tar_buffer);
    _ = try out.streamRemaining(&unpack.interface);
    try unpack.interface.flush();
    tar.stdin.?.close(io);
    tar.stdin = null;
    if (!(try tar.wait(io)).success()) return error.RemoteResultsInvalid;
    const code = try finish(io, &ssh);
    if (code != 0) return code;

    try store(io, a, results, wanted);
    for (actions) |action| try engine.adopt(io, a, action);
    var text: std.Io.Writer.Allocating = .init(a);
    if (trusted and made.actions == null)
        try text.writer.print("{s} cannot set the host name that actions see, as in Docker by default, so builds here will not reuse its results.\n", .{request.host});
    const links = if (request.no_link) &.{} else try engine.linkResult(io, a, &text.writer, made.outputs);
    if (relay) |r| {
        r.links = links;
        try r.notice(text.written());
        return 0;
    }
    // The log above names the remote machine's store.
    for (made.outputs) |one| try log_out.print("copied {s}\n", .{try one.output.path(a)});
    try log_out.writeAll(text.written());
    for (links) |link| try log_out.print("linked {s}\n", .{link.path});
    try log_out.flush();
    return 0;
}

/// Outputs to fetch, by entry.
const Wanted = std.StringArrayHashMapUnmanaged(engine.Output);

/// Adds the outputs that the store here lacks.
fn want(io: std.Io, a: std.mem.Allocator, wanted: *Wanted, output: engine.Stored) !void {
    try engine.checkPath(output.name);
    // A stored output skips the checks below, and vouches only for its entry.
    if (!isDigest(output.entry) or !output.matches()) return error.RemoteResultsInvalid;
    if (std.Io.Dir.cwd().access(io, try output.path(a), .{})) |_|
        return markEntry(io, a, output)
    else |err| if (err != error.FileNotFound) return err;
    const path = try std.fs.path.join(a, &.{ output.entry, output.name });
    try wanted.put(a, output.entry, .{ .name = output.name, .path = path, .tree = output.tree != null });
}

/// Stores what the remote machine sent, under digests that this one computes. An
/// entry's covers that of a kept tree.
fn store(io: std.Io, a: std.mem.Allocator, work: []const u8, wanted: Wanted) !void {
    for (try engine.keep(io, a, work, wanted.values()), wanted.keys()) |stored, entry|
        if (!std.mem.eql(u8, stored.entry, entry)) return error.RemoteResultsInvalid;
}

fn isDigest(text: []const u8) bool {
    return text.len == 64 and for (text) |c| {
        if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) break false;
    } else true;
}

/// The rest of the script's next line for this process, or null if it ended.
/// Gives `relay` the events that come before it.
fn answer(a: std.mem.Allocator, out: *std.Io.Reader, relay: ?*Relay) !?[]const u8 {
    var text: std.Io.Writer.Allocating = .init(a);
    while (true) {
        text.clearRetainingCapacity();
        _ = out.streamDelimiter(&text.writer, '\n') catch |err| return if (err == error.EndOfStream) null else err;
        out.toss(1);
        const line = text.written();
        if (std.mem.cutPrefix(u8, line, mark)) |rest| return rest;
        if (relay) |r| try r.take(line);
    }
}

fn send(io: std.Io, w: *std.Io.Writer, six: []const u8, source: std.Io.File) !void {
    try w.writeAll(six);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = source.readerStreaming(io, &buffer);
    _ = try reader.interface.streamRemaining(w);
    try w.flush();
}

/// Asks for outputs from the remote machine's store.
fn order(w: *std.Io.Writer, wanted: Wanted) !void {
    try w.writeByte('\n');
    for (wanted.values()) |output| try w.print("{s}\x00", .{output.path});
    try w.flush();
}

/// The exit status of a build that ended without results. A machine that never
/// ran the script, such as one that allows a single command, may report success.
fn stopped(io: std.Io, ssh: *std.process.Child) !u8 {
    const code = try finish(io, ssh);
    return if (code == 0) error.RemoteDidNotBuild else code;
}

/// Waits for `ssh`, which has already said what went wrong, if anything did.
fn finish(io: std.Io, ssh: *std.process.Child) !u8 {
    const term = try ssh.wait(io);
    return if (term == .exited) term.exited else error.RemoteDisconnected;
}

/// Writes the workspace to a tar archive, without `.out` and any `result` that Six
/// made. In a Git repository that means the files that Git tracks or would add, so
/// what `.gitignore` names, such as secrets and `node_modules`, stays here.
fn pack(io: std.Io, a: std.mem.Allocator, archive: []const u8, names_file: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var files: std.StringArrayHashMapUnmanaged(void) = .empty;
    if (!try inRepository(io, a)) {
        var dir = try cwd.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walkSelectively(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (std.mem.eql(u8, entry.path, ".out")) continue;
            try files.put(a, try a.dupe(u8, entry.path), {});
            if (entry.kind == .directory) try walker.enter(io, entry);
        }
    } else for ([_][]const []const u8{ &.{ "--cached", "--recurse-submodules" }, &.{ "--others", "--exclude-standard" } }) |which| {
        // Git lists other files only for the repository itself, not its submodules.
        // A repository's own configuration could name a program to run here.
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ "git", "-c", "core.fsmonitor=false", "ls-files", "-z" }, which });
        var git = engine.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .pipe }) catch |err|
            return if (err == error.FileNotFound) error.GitUnavailable else err;
        errdefer git.kill(io);
        var buffer: [4096]u8 = undefined;
        var reader = git.stdout.?.readerStreaming(io, &buffer);
        const names = try reader.interface.allocRemaining(a, .limited(256 * 1024 * 1024));
        if (!(try git.wait(io)).success()) return error.GitFailed;
        var each = std.mem.tokenizeScalar(u8, names, 0);
        while (each.next()) |name| {
            if (std.mem.startsWith(u8, name, ".out/")) continue;
            try files.put(a, name, {});
        }
    }
    // Git ignores these in Six's own checkout, whose plan links them.
    for ([_][]const u8{ "x64musl", "x64v1musl" }) |target| for ([_][]const u8{ "rcrt1.o", "libc.a", "libhost.a" }) |name|
        try files.put(a, try std.fmt.allocPrint(a, "platform/targets/{s}/{s}", .{ target, name }), {});
    var names: std.Io.Writer.Allocating = .init(a);
    for (files.keys()) |name| {
        // Git still lists a tracked file that was deleted, or that now lies beyond a link.
        _ = engine.statEntry(io, name) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.NonRegularFile => continue,
            else => return err,
        };
        if (std.mem.eql(u8, std.fs.path.basename(name), engine.result_link)) {
            var dir = try cwd.openDir(io, std.fs.path.dirname(name) orelse ".", .{});
            defer dir.close(io);
            if (try engine.isResultLink(io, a, dir)) continue;
        }
        try names.writer.print("./{s}\x00", .{name});
    }
    try cwd.writeFile(io, .{ .sub_path = names_file, .data = names.written() });
    var tar = try engine.spawn(io, .{ .argv = &.{ "tar", "-cf", archive, "--no-recursion", "--null", "-T", names_file }, .stdin = .ignore });
    if (!(try tar.wait(io)).success()) return error.SourceUnreadable;
}

fn inRepository(io: std.Io, a: std.mem.Allocator) !bool {
    var dir: []const u8 = try std.process.currentPathAlloc(io, a);
    while (true) {
        if (std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ dir, ".git" }), .{})) |_| return true else |err| if (err != error.FileNotFound) return err;
        dir = std.fs.path.dirname(dir) orelse return false;
    }
}

/// Tells this workspace from others that build on the same remote account.
fn workspaceName(io: std.Io, a: std.mem.Allocator) ![64]u8 {
    const machine = std.posix.uname();
    return hex(try std.fmt.allocPrint(a, "{s}\x00{s}", .{ std.mem.sliceTo(&machine.nodename, 0), try std.process.currentPathAlloc(io, a) }));
}

fn hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn quote(w: *std.Io.Writer, word: []const u8) !void {
    try w.writeByte('\'');
    for (word) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    try w.writeByte('\'');
}
