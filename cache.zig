const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Ed = std.crypto.sign.Ed25519;
const Sha = std.crypto.hash.sha2.Sha256;
const limit = 256 << 20;

// The server stores opaque signed blobs. Only builders have the signing key.
// Each connection carries one operation, a hex action key and a length-prefixed blob.
pub fn serve(io: Io, alloc: Allocator, path: Str) !void {
    const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    const lock = try dir.createFile(io, "lock", .{ .lock = .exclusive, .lock_nonblocking = true });
    defer lock.close(io);
    const addr = try Io.net.UnixAddress.init(try std.fs.path.join(alloc, &.{ path, "socket" }));
    dir.deleteFile(io, "socket") catch |err| if (err != error.FileNotFound) return err;
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    while (true) {
        const connection = try server.accept(io);
        defer connection.close(io);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        handle(io, arena.allocator(), dir, connection) catch continue;
    }
}

fn readBlob(alloc: Allocator, reader: *Io.Reader) !Str {
    const size = try reader.takeInt(u32, .little);
    if (size <= 64 or size > limit) return error.BadSize;
    const bytes = try alloc.alloc(u8, size);
    try reader.readSliceAll(bytes);
    return bytes;
}

fn handle(io: Io, alloc: Allocator, dir: Io.Dir, connection: Io.net.Stream) !void {
    var input: [8192]u8 = undefined;
    var output: [8192]u8 = undefined;
    var reader = connection.reader(io, &input);
    var writer = connection.writer(io, &output);
    const op = try reader.interface.takeByte();
    var key: [64]u8 = undefined;
    try reader.interface.readSliceAll(&key);
    for (key) |c| if (!std.ascii.isHex(c)) return error.InvalidKey;
    switch (op) {
        'G' => {
            const blob = try dir.readFileAlloc(io, &key, alloc, .limited(limit + 1));
            try writer.interface.writeInt(u32, @intCast(blob.len), .little);
            try writer.interface.writeAll(blob);
        },
        'P' => {
            const blob = try readBlob(alloc, &reader.interface);
            var file = try dir.createFileAtomic(io, &key, .{ .replace = true });
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, blob);
            try file.replace(io);
            try writer.interface.writeByte(1);
        },
        else => return error.BadOperation,
    }
    try writer.interface.flush();
}

pub const Client = struct {
    io: Io,
    alloc: Allocator,
    address: Io.net.UnixAddress,
    public: Ed.PublicKey,
    signer: ?Ed.KeyPair,

    pub fn init(io: Io, alloc: Allocator, env: *const std.process.Environ.Map) !?Client {
        const path = env.get("SIX_CACHE") orelse return null;
        const addr = try Io.net.UnixAddress.init(try std.fs.path.join(alloc, &.{ path, "socket" }));
        const signer = if (env.get("SIX_CACHE_SIGNING_KEY")) |file| blk: {
            // The limit must exceed the size, so a longer file fails here too.
            const seed = try Io.Dir.cwd().readFileAlloc(io, file, alloc, .limited(33));
            if (seed.len != 32) return error.BadSeed;
            break :blk try Ed.KeyPair.generateDeterministic(seed[0..32].*);
        } else null;
        const public = if (env.get("SIX_CACHE_PUBLIC_KEY")) |hex| blk: {
            var bytes: [32]u8 = undefined;
            if (hex.len != 64) return error.BadPublicKey;
            _ = try std.fmt.hexToBytes(&bytes, hex);
            break :blk try Ed.PublicKey.fromBytes(bytes);
        } else if (signer) |pair| pair.public_key else return error.MissingCacheKey;
        if (signer) |pair| if (!std.mem.eql(u8, &pair.public_key.toBytes(), &public.toBytes())) return error.KeyMismatch;
        return .{ .io = io, .alloc = alloc, .address = addr, .public = public, .signer = signer };
    }

    fn message(key: [64]u8, payload: Str) [32]u8 {
        var hash = Sha.init(.{});
        hash.update("six:cache:v1:");
        hash.update(&key);
        hash.update(payload);
        return hash.finalResult();
    }

    pub fn get(c: Client, key: [64]u8) !Str {
        const stream = try c.address.connect(c.io);
        defer stream.close(c.io);
        var buf: [8192]u8 = undefined;
        var writer = stream.writer(c.io, &buf);
        try writer.interface.writeAll("G" ++ key);
        try writer.interface.flush();
        var reader = stream.reader(c.io, &buf);
        const blob = try readBlob(c.alloc, &reader.interface);
        const sig = Ed.Signature.fromBytes(blob[0..64].*);
        try sig.verifyStrict(&message(key, blob[64..]), c.public);
        return blob[64..];
    }

    pub fn put(c: Client, key: [64]u8, dir: Io.Dir) !void {
        const signer = c.signer orelse return;
        const mem = try std.heap.page_allocator.alloc(u8, limit - 64);
        defer std.heap.page_allocator.free(mem);
        var archive = Io.Writer.fixed(mem);
        var tar: std.tar.Writer = .{ .underlying_writer = &archive };
        var walker = try dir.walk(c.alloc);
        defer walker.deinit();
        var buf: [8192]u8 = undefined;
        while (try walker.next(c.io)) |entry| {
            switch (entry.kind) {
                .directory => try tar.writeDir(entry.path, .{ .mode = 0o755 }),
                .file => {
                    const file = try dir.openFile(c.io, entry.path, .{ .follow_symlinks = false });
                    defer file.close(c.io);
                    const st = try file.stat(c.io);
                    var reader = file.reader(c.io, &buf);
                    try tar.writeFileStream(entry.path, st.size, &reader.interface, .{ .mode = st.permissions.toMode() });
                },
                else => return error.InvalidTreeEntry,
            }
        }
        try tar.finishPedantically();
        const payload = archive.buffered();
        const signature = try signer.sign(&message(key, payload), null);
        const stream = try c.address.connect(c.io);
        defer stream.close(c.io);
        var writer = stream.writer(c.io, &buf);
        try writer.interface.writeAll("P" ++ key);
        try writer.interface.writeInt(u32, @intCast(payload.len + 64), .little);
        try writer.interface.writeAll(&signature.toBytes());
        try writer.interface.writeAll(payload);
        try writer.interface.flush();
        var reader = stream.reader(c.io, &buf);
        if (try reader.interface.takeByte() != 1) return error.UploadFailed;
    }
};
