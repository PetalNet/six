const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Ed = std.crypto.sign.Ed25519;
const Sha = std.crypto.hash.sha2.Sha256;
// An archive of a result must be smaller than this: what a store unpacks.
// Results pass through files a piece at a time, so their size costs disk and
// not memory.
const limit = 2 << 30;
// Archives with more entries are refused when a result is unpacked.
const max_entries = 200_000;
// A peer that moves no byte for this long has stalled: `Timeout`. A result may
// take one second more for every 8 MiB it announces; one that keeps moving and
// still takes longer is `TooSlow`. Either way the step then runs here.
const header_ms = 2_000;
const exchange_ms = 5_000;
// What uploads may hold on the server's disk, all together, before the key has
// vouched for them.
const unverified_limit = 2 * limit;

// A socket whose reads and writes give up at one deadline, or sooner when the
// peer goes quiet.
const Conn = struct {
    fd: linux.fd_t,
    deadline: i64,
    /// How long the peer may move no byte.
    quiet: i64 = exchange_ms,
    /// Whether the deadline allows for the size of a result.
    sized: bool = false,

    fn now() i64 {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }

    fn connect(path: Str) !Conn {
        var addr: linux.sockaddr.un = .{ .path = @splat(0) };
        if (path.len >= addr.path.len) return error.NameTooLong;
        @memcpy(addr.path[0..path.len], path);
        const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        // A full backlog answers EAGAIN, which is a miss like any other failure.
        if (linux.errno(linux.connect(fd, &addr, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.ConnectFailed;
        return .{ .fd = fd, .deadline = now() + exchange_ms };
    }

    // For a result of `size` bytes on its way.
    fn extended(c: Conn, size: usize) Conn {
        return .{ .fd = c.fd, .deadline = now() + exchange_ms + @as(i64, @intCast(size >> 13)), .sized = true };
    }

    // For the answer of a peer that first goes through `size` bytes without a word.
    fn answer(c: Conn, size: usize) Conn {
        const patience = exchange_ms + @as(i64, @intCast(size >> 13));
        return .{ .fd = c.fd, .deadline = now() + patience, .quiet = patience };
    }

    fn wait(c: Conn, events: i16) error{ Timeout, TooSlow, PollFailed }!void {
        const left = c.deadline - now();
        if (left <= 0) return if (c.sized) error.TooSlow else error.Timeout;
        const quiet = @min(left, c.quiet);
        var fds = [_]linux.pollfd{.{ .fd = c.fd, .events = events }};
        const ready = linux.poll(&fds, 1, @intCast(quiet));
        switch (linux.errno(ready)) {
            // Out of time for the size is slow only if the peer was not quiet that long too.
            .SUCCESS => if (ready == 0) return if (quiet == c.quiet or !c.sized) error.Timeout else error.TooSlow,
            .INTR => {},
            else => return error.PollFailed,
        }
    }

    fn read(c: Conn, buf: []u8) !void {
        var done: usize = 0;
        while (done < buf.len) {
            const n = linux.recvfrom(c.fd, buf.ptr + done, buf.len - done, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.EndOfStream;
                    done += n;
                },
                .AGAIN => try c.wait(linux.POLL.IN),
                .INTR => {},
                else => return error.ReadFailed,
            }
        }
    }

    fn write(c: Conn, bytes: Str) !void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = linux.sendto(c.fd, bytes.ptr + done, bytes.len - done, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(n)) {
                .SUCCESS => done += n,
                .AGAIN => try c.wait(linux.POLL.OUT),
                .INTR => {},
                else => return error.WriteFailed,
            }
        }
    }

    // What comes before a result: the length of its signature and archive.
    fn readSize(c: Conn) !usize {
        var size: [4]u8 = undefined;
        try c.read(&size);
        const n = std.mem.readInt(u32, &size, .little);
        if (n <= 64 or n >= limit + 64) return error.BadSize;
        return n - 64;
    }

    fn writeSize(c: Conn, archive: usize) !void {
        var size: [4]u8 = undefined;
        std.mem.writeInt(u32, &size, @intCast(archive + 64), .little);
        try c.write(&size);
    }

    // The next `size` bytes go to the file and into the hash, within `budget` if there is one.
    fn readTo(c: Conn, io: Io, file: Io.File, size: usize, hash: *Sha, budget: ?*Budget) !void {
        var buf: [1 << 16]u8 = undefined;
        var left = size;
        while (left != 0) {
            const piece = buf[0..@min(left, buf.len)];
            try c.read(piece);
            if (budget) |b| try b.take(piece.len);
            hash.update(piece);
            try file.writeStreamingAll(io, piece);
            left -= piece.len;
        }
    }

    fn writeFrom(c: Conn, source: *Io.Reader, size: usize) !void {
        var buf: [1 << 16]u8 = undefined;
        var left = size;
        while (left != 0) {
            const piece = buf[0..@min(left, buf.len)];
            try source.readSliceAll(piece);
            try c.write(piece);
            left -= piece.len;
        }
    }
};

var unverified: std.atomic.Value(u64) = .init(0);

// One upload's share of the bytes the server holds unverified.
const Budget = struct {
    held: u64 = 0,

    fn take(b: *Budget, n: usize) !void {
        b.held += n;
        if (unverified.fetchAdd(n, .monotonic) + n > unverified_limit) return error.Busy;
    }

    fn release(b: *Budget) void {
        _ = unverified.fetchSub(b.held, .monotonic);
    }
};

fn publicKey(hex: Str) !Ed.PublicKey {
    var bytes: [32]u8 = undefined;
    if (hex.len != 64) return error.BadPublicKey;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    return Ed.PublicKey.fromBytes(bytes);
}

// The signature covers the action key, so a result cannot be served for another action.
fn message(key: [64]u8) Sha {
    var hash = Sha.init(.{});
    hash.update("six:cache:v1:");
    hash.update(&key);
    return hash;
}

fn verify(public: Ed.PublicKey, signature: [64]u8, hash: *Sha) !void {
    try Ed.Signature.fromBytes(signature).verifyStrict(&hash.finalResult(), public);
}

// The rest of what the reader holds, into the hash.
fn digest(source: *Io.Reader, hash: *Sha) !usize {
    var buf: [1 << 16]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = try source.readSliceShort(&buf);
        hash.update(buf[0..n]);
        total += n;
        if (n < buf.len) return total;
    }
}

// Serves one request per connection, each on its own thread: `G` or `P`, a hex
// action key, and for `P` a blob. It stores only blobs the trusted key signed for
// that action, and replaces an entry only if that entry does not verify.
pub fn serve(io: Io, alloc: Allocator, path: Str, public_hex: Str) !void {
    const public = try publicKey(public_hex);
    const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    const lock = try dir.createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true });
    defer lock.close(io);
    const addr = try Io.net.UnixAddress.init(try std.fs.path.join(alloc, &.{ path, "socket" }));
    dir.deleteFile(io, "socket") catch |err| if (err != error.FileNotFound) return err;
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    while (true) {
        const connection = server.accept(io) catch |err| switch (err) {
            // Too many clients at once is no reason to stop serving the next ones.
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                var pause: linux.timespec = .{ .sec = 0, .nsec = 50_000_000 };
                _ = linux.nanosleep(&pause, null);
                continue;
            },
            else => return err,
        };
        // Without a thread to spare, the connection is served here and others wait.
        const thread = std.Thread.spawn(.{}, connected, .{ io, dir, public, connection }) catch {
            connected(io, dir, public, connection);
            continue;
        };
        thread.detach();
    }
}

fn connected(io: Io, dir: Io.Dir, public: Ed.PublicKey, connection: Io.net.Stream) void {
    defer connection.close(io);
    handle(io, dir, public, connection.socket.handle) catch {};
}

// Whoever can write the directory must not make the server read elsewhere or wait.
fn stored(io: Io, dir: Io.Dir, key: [64]u8) !struct { Io.File, usize } {
    // Opening something that is not a file could wait for ever.
    if ((try dir.statFile(io, &key, .{ .follow_symlinks = false })).kind != .file) return error.InvalidEntry;
    const file = try dir.openFile(io, &key, .{ .follow_symlinks = false, .allow_directory = false });
    errdefer file.close(io);
    // The size is that of the file now open, whatever has taken its name since.
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size <= 64 or stat.size >= limit + 64) return error.InvalidEntry;
    return .{ file, @intCast(stat.size - 64) };
}

// Whether the entry in place is a result the trusted key signed for the action.
fn kept(io: Io, dir: Io.Dir, public: Ed.PublicKey, key: [64]u8) !bool {
    const file, _ = stored(io, dir, key) catch |unreadable| switch (unreadable) {
        // An entry this server may not read can never be served either.
        error.InvalidEntry, error.FileNotFound, error.AccessDenied, error.PermissionDenied => return false,
        // Too busy to look is no reason to drop a result that may be good.
        else => return unreadable,
    };
    defer file.close(io);
    var buf: [1 << 16]u8 = undefined;
    var reader = file.reader(io, &buf);
    var signature: [64]u8 = undefined;
    reader.interface.readSliceAll(&signature) catch |err| switch (err) {
        error.EndOfStream => return false,
        // A disk that fails now says nothing about the entry.
        else => return err,
    };
    var hash = message(key);
    _ = try digest(&reader.interface, &hash);
    verify(public, signature, &hash) catch return false;
    return true;
}

fn handle(io: Io, dir: Io.Dir, public: Ed.PublicKey, fd: linux.fd_t) !void {
    var conn: Conn = .{ .fd = fd, .deadline = Conn.now() + header_ms };
    var head: [65]u8 = undefined;
    try conn.read(&head);
    conn.deadline = Conn.now() + exchange_ms;
    const key = head[1..65].*;
    for (key) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return error.InvalidKey,
    };
    switch (head[0]) {
        'G' => {
            const file, const size = try stored(io, dir, key);
            defer file.close(io);
            var buf: [1 << 16]u8 = undefined;
            var reader = file.reader(io, &buf);
            try conn.writeSize(size);
            try conn.extended(size).writeFrom(&reader.interface, size + 64);
        },
        'P' => {
            const size = try conn.readSize();
            var signature: [64]u8 = undefined;
            try conn.read(&signature);
            var file = try dir.createFileAtomic(io, &key, .{});
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, &signature);
            var hash = message(key);
            var budget: Budget = .{};
            defer budget.release();
            try conn.extended(size).readTo(io, file.file, size, &hash, &budget);
            try verify(public, signature, &hash);
            file.link(io) catch |err| {
                if (err != error.PathAlreadyExists) return err;
                // The first result stays, unless what is there could never be served.
                if (!try kept(io, dir, public, key)) {
                    // Whatever is there, and whoever else is repairing it at the same time.
                    try dir.deleteTree(io, &key);
                    file.link(io) catch |again| if (again != error.PathAlreadyExists) return again;
                }
            };
            try conn.extended(0).write(&.{1});
        },
        else => return error.BadOperation,
    }
}

pub const Client = struct {
    io: Io,
    alloc: Allocator,
    socket: Str,
    public: Ed.PublicKey,
    signer: ?Ed.KeyPair,

    pub fn init(io: Io, alloc: Allocator, env: *const std.process.Environ.Map) !?Client {
        const path = env.get("SIX_CACHE") orelse return null;
        const socket = try std.fs.path.join(alloc, &.{ path, "socket" });
        if (socket.len >= 108) return error.NameTooLong;
        const signer = if (env.get("SIX_CACHE_SIGNING_KEY")) |file| blk: {
            // The limit must exceed the size, so a longer file fails here too.
            const seed = try Io.Dir.cwd().readFileAlloc(io, file, alloc, .limited(33));
            if (seed.len != 32) return error.BadSeed;
            break :blk try Ed.KeyPair.generateDeterministic(seed[0..32].*);
        } else null;
        const public = if (env.get("SIX_CACHE_PUBLIC_KEY")) |hex| try publicKey(hex) else if (signer) |pair| pair.public_key else return error.MissingCacheKey;
        if (signer) |pair| if (!std.mem.eql(u8, &pair.public_key.toBytes(), &public.toBytes())) return error.KeyMismatch;
        return .{ .io = io, .alloc = alloc, .socket = socket, .public = public, .signer = signer };
    }

    // The archive of a result this client's key signed for `key`. It passes
    // through a file in `tmp` that has no name by then, so that nothing can
    // change what was verified and nothing is left behind.
    pub fn get(c: Client, key: [64]u8, tmp: Io.Dir) !Str {
        const conn = try Conn.connect(c.socket);
        defer _ = linux.close(conn.fd);
        try conn.write("G" ++ key);
        const size = try conn.readSize();
        var signature: [64]u8 = undefined;
        try conn.read(&signature);
        const file = try tmp.createFile(c.io, "download", .{ .read = true });
        defer file.close(c.io);
        try tmp.deleteFile(c.io, "download");
        var hash = message(key);
        try conn.extended(size).readTo(c.io, file, size, &hash, null);
        try verify(c.public, signature, &hash);
        return std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
    }

    // Publishes the result in `dir`. Its archive passes through a file in
    // `tmp` that has no name by then.
    pub fn put(c: Client, key: [64]u8, dir: Io.Dir, tmp: Io.Dir) !void {
        const signer = c.signer orelse return;
        const file = try tmp.createFile(c.io, "upload", .{ .read = true });
        defer file.close(c.io);
        try tmp.deleteFile(c.io, "upload");
        var out: [1 << 16]u8 = undefined;
        var writer = file.writer(c.io, &out);
        var tar: std.tar.Writer = .{ .underlying_writer = &writer.interface };
        var walker = try dir.walk(c.alloc);
        defer walker.deinit();
        var buf: [8192]u8 = undefined;
        var entries: usize = 0;
        // A result the cache would refuse is not sent, nor archived any further
        // than it takes to know. Every entry has a header, and an archive an end.
        var total: u64 = 1024;
        while (try walker.next(c.io)) |entry| {
            entries += 1;
            if (entries > max_entries) return error.TooManyEntries;
            total += 512;
            switch (entry.kind) {
                .directory => try tar.writeDir(entry.path, .{ .mode = 0o755 }),
                .file => {
                    const member = try dir.openFile(c.io, entry.path, .{ .follow_symlinks = false });
                    defer member.close(c.io);
                    const st = try member.stat(c.io);
                    total += std.mem.alignForward(u64, st.size, 512);
                    if (total >= limit) return error.TooLarge;
                    var reader = member.reader(c.io, &buf);
                    try tar.writeFileStream(entry.path, st.size, &reader.interface, .{ .mode = st.permissions.toMode() });
                },
                else => return error.InvalidTreeEntry,
            }
        }
        try tar.finishPedantically();
        try writer.interface.flush();
        var in: [1 << 16]u8 = undefined;
        var archive = file.reader(c.io, &in);
        var hash = message(key);
        const size = try digest(&archive.interface, &hash);
        // Long names take room that the count above leaves out.
        if (size >= limit) return error.TooLarge;
        const signature = try signer.sign(&hash.finalResult(), null);
        try archive.seekTo(0);
        const conn = try Conn.connect(c.socket);
        defer _ = linux.close(conn.fd);
        try conn.write("P" ++ key);
        try conn.writeSize(size);
        try conn.write(&signature.toBytes());
        try conn.extended(size).writeFrom(&archive.interface, size);
        // The server verifies and stores the result before it answers.
        var reply: [1]u8 = undefined;
        try conn.answer(size).read(&reply);
        if (reply[0] != 1) return error.UploadFailed;
    }
};
