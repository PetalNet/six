//! Shows a build's events to people.
const std = @import("std");
const events = @import("events.zig");
const Live = @import("live.zig").Live;

/// Windows consoles rarely show UTF-8.
const tick = if (@import("builtin").os.tag == .windows) "ok" else "✓";

pub const View = struct {
    const Task = struct {
        name: []const u8,
        kind: events.Kind,
        state: union(enum) { waiting, done, failed: []const u8, skipped: u32 } = .waiting,
        outputs: []const events.Output = &.{},
    };

    /// Holds what later events refer to. An event's own memory is short-lived.
    a: std.mem.Allocator,
    out: *std.Io.Writer,
    /// Set in a terminal, where it draws the build instead.
    live: ?Live = null,
    tasks: std.AutoArrayHashMapUnmanaged(u32, Task) = .empty,
    downloads: u32 = 0,

    pub fn handle(self: *View, timed: events.Timed) std.Io.Writer.Error!void {
        (if (self.live) |*live| live.handle(timed) else self.show(timed)) catch return error.WriteFailed;
    }

    fn show(self: *View, timed: events.Timed) !void {
        const w = self.out;
        switch (timed.event) {
            .begin, .ready, .started, .output, .chosen => return,
            .notice => |e| try w.writeAll(e.text),
            .task => |e| return self.tasks.put(self.a, e.id, .{ .name = try self.a.dupe(u8, std.mem.trimStart(u8, e.name, "/")), .kind = e.kind }),
            .cached => |e| return self.keep(e.id, e.outputs),
            .skipped => |e| self.tasks.getPtr(e.id).?.state = .{ .skipped = e.needs },
            .finished => |e| {
                const task = self.tasks.getPtr(e.id).?;
                if (e.@"error") |reason| {
                    task.state = .{ .failed = try self.a.dupe(u8, reason) };
                    try w.writeAll(e.detail orelse "");
                } else {
                    try self.keep(e.id, e.outputs);
                    switch (task.kind) {
                        .fetch => {
                            self.downloads += 1;
                            if (self.downloads % 100 == 0) try w.print("  {d} downloads\n", .{self.downloads});
                        },
                        .action => try w.print("  {s}  {d:.1} s\n", .{ task.name, seconds(e.duration_ms) }),
                        .choose, .group => {},
                    }
                }
            },
            .done => |e| {
                if (e.@"error") |reason| {
                    try self.failures();
                    try w.print("{s}six: {s}\n", .{ e.detail orelse "", reason });
                } else {
                    for (e.results) |result| try w.print("{s} {s}\n", .{ tick, self.tasks.get(result.id).?.name });
                    if (e.results.len == 1) for (e.results[0].parts) |id| {
                        const part = self.tasks.get(id).?;
                        if (e.results[0].parts.len > 1) try w.print("  {s}\n", .{part.name});
                        for (part.outputs) |output| try w.print("    {s}\n", .{e.shown(output.name, output.path)});
                    };
                    // `six ci` may find nothing to run.
                    if (e.results.len > 0) try w.print("{d} run, {d} cached, {d:.1} s\n", .{ e.ran, e.cached, seconds(timed.time_ms) });
                }
            },
        }
        try w.flush();
    }

    fn keep(self: *View, id: u32, outputs: []const events.Output) !void {
        const task = self.tasks.getPtr(id).?;
        const kept = try self.a.alloc(events.Output, outputs.len);
        for (outputs, kept) |output, *copy| copy.* = .{ .name = try self.a.dupe(u8, output.name), .path = try self.a.dupe(u8, output.path) };
        task.outputs = kept;
        task.state = .done;
    }

    /// Lists the failed tasks, then those that did not run.
    fn failures(self: *View) !void {
        var failed = false;
        for (self.tasks.values()) |task| if (task.state == .failed) {
            failed = true;
            try self.out.print("failed {s}: {s}\n", .{ task.name, task.state.failed });
        };
        if (!failed) return;
        var waiting: usize = 0;
        for (self.tasks.values()) |task| if (task.kind != .group) switch (task.state) {
            .skipped => |needs| try self.out.print("skipped {s}: needs {s}\n", .{ task.name, self.tasks.get(needs).?.name }),
            .waiting => waiting += 1,
            else => {},
        };
        if (waiting > 0) try self.out.print("{d} more did not start\n", .{waiting});
    }
};

fn seconds(ms: u64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000;
}
