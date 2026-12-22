//! How long actions took in earlier builds of this workspace, by task name, to
//! estimate the next ones. A key would not do, since it changes with each edit.
//! Nothing but an estimate depends on the file, so a damaged one counts as empty.
const std = @import("std");

pub const path = ".out/times.json";
const kept_runs = 10;
const kept_days = 90;

/// The latest run is last.
const Entry = struct { name: []const u8, day: i64, ms: []const u64 };

pub const Times = struct {
    a: std.mem.Allocator,
    today: i64,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    changed: bool = false,

    pub fn load(io: std.Io, a: std.mem.Allocator) !Times {
        var self: Times = .{ .a = a, .today = @divFloor(std.Io.Timestamp.now(io, .real).toSeconds(), std.time.s_per_day) };
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch return self;
        const entries = std.json.parseFromSliceLeaky([]const Entry, a, text, .{}) catch return self;
        for (entries) |entry| try self.entries.put(a, entry.name, entry);
        return self;
    }

    /// The median of the latest runs, which one odd run does not move much.
    pub fn expected(self: *const Times, name: []const u8) ?u64 {
        const entry = self.entries.get(name) orelse return null;
        if (entry.ms.len == 0 or entry.ms.len > kept_runs) return null;
        var sorted: [kept_runs]u64 = undefined;
        const runs = sorted[0..entry.ms.len];
        @memcpy(runs, entry.ms);
        std.mem.sort(u64, runs, {}, std.sort.asc(u64));
        return runs[runs.len / 2];
    }

    /// `name` must outlive this.
    pub fn add(self: *Times, name: []const u8, ms: u64) !void {
        const old: []const u64 = if (self.entries.get(name)) |entry| entry.ms else &.{};
        const runs = try std.mem.concat(self.a, u64, &.{ old[old.len -| (kept_runs - 1)..], &.{ms} });
        try self.entries.put(self.a, name, .{ .name = name, .day = self.today, .ms = runs });
        self.changed = true;
    }

    /// Forgets actions that have not run for a while, such as deleted ones.
    pub fn save(self: *Times, io: std.Io) !void {
        if (!self.changed) return;
        var recent: std.ArrayList(Entry) = .empty;
        for (self.entries.values()) |entry| if (self.today - entry.day <= kept_days) try recent.append(self.a, entry);
        var staged = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer staged.deinit(io);
        try staged.file.writeStreamingAll(io, try std.json.Stringify.valueAlloc(self.a, recent.items, .{}));
        try staged.replace(io);
    }
};
