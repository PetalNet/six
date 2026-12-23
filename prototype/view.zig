//! Shows a build's events to people.
const std = @import("std");
const events = @import("events.zig");
const live = @import("live.zig");
const Live = live.Live;
const splitTail = @import("report.zig").splitTail;

const windows = @import("builtin").os.tag == .windows;
/// Windows consoles rarely show UTF-8.
const tick = if (windows) "ok" else "✓";
const cross = if (windows) "x" else "✗";

/// How much of a step's log to keep for a fold.
const max_log = 1024 * 1024;

pub const View = struct {
    const Task = struct {
        name: []const u8,
        kind: events.Kind,
        state: union(enum) { waiting, done, failed: []const u8, skipped: u32 } = .waiting,
        outputs: []const events.Output = &.{},
        quiet: bool,
        /// The end of what its tool printed, if the CI host can fold it.
        log: std.ArrayList(u8) = .empty,
    };

    /// Holds what later events refer to. An event's own memory is short-lived.
    a: std.mem.Allocator,
    out: *std.Io.Writer,
    /// Set in a terminal, where it draws the build instead.
    live: ?Live = null,
    /// Whether the CI host folds text between two commands, as GitHub Actions, Gitea
    /// and Forgejo do.
    folds: bool,
    /// Whether to color plain text, for a CI host whose log shows colors.
    colors: bool,
    tasks: std.AutoArrayHashMapUnmanaged(u32, Task) = .empty,
    downloads: u32 = 0,

    pub fn handle(self: *View, timed: events.Timed) std.Io.Writer.Error!void {
        (if (self.live) |*drawn| drawn.handle(timed) else self.show(timed)) catch return error.WriteFailed;
    }

    fn paint(self: *const View, comptime color: []const u8, comptime format: []const u8, args: anytype) !void {
        if (self.colors) return self.out.print(color ++ format ++ live.reset, args);
        return self.out.print(format, args);
    }

    /// Tools always print colors. Ends the last line too, so that a command can follow.
    fn writeLog(self: *const View, text: []const u8) !void {
        if (text.len == 0) return;
        const w = self.out;
        if (self.colors) {
            try w.writeAll(text);
            if (text[text.len - 1] != '\n') try w.writeAll("\n");
            return;
        }
        var lines = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, text, "\n") orelse text, '\n');
        while (lines.next()) |line| {
            try live.clean(w, line, false);
            try w.writeAll("\n");
        }
    }

    /// Prints a finished action, with what its tool printed folded.
    fn success(self: *View, task: *Task, duration_ms: u64) !void {
        const w = self.out;
        if (!self.folds) return w.print("  {s}  {d:.1} s\n", .{ task.name, seconds(duration_ms) });
        const log = task.log.items;
        if (log.len > 0) try w.writeAll("::group::");
        try self.paint(live.green, tick, .{});
        try w.print(" {f}", .{live.Name{ .text = task.name, .colors = self.colors, .command = log.len > 0 }});
        try self.paint(live.cyan, "  {d:.1} s", .{seconds(duration_ms)});
        try w.writeAll("\n");
        if (log.len == 0) return;
        const from = log.len -| max_log;
        if (from > 0) try w.writeAll("(only the end of a long log)\n");
        try self.writeLog(log[if (from == 0) 0 else if (std.mem.findScalarPos(u8, log, from, '\n')) |at| at + 1 else from..]);
        try w.writeAll("::endgroup::\n");
    }

    /// Prints why a task failed. Where logs fold, only the end stays in sight.
    /// Elsewhere all of it does, since the CI host may keep nothing else.
    fn failure(self: *View, task: *const Task, duration_ms: u64, reason: []const u8, detail: []const u8) !void {
        const w = self.out;
        if (!self.folds) return self.writeLog(detail);
        try self.paint(live.red, cross, .{});
        try w.print(" {f}", .{live.Name{ .text = task.name, .colors = self.colors }});
        try self.paint(live.red, " failed after ", .{});
        try self.paint(live.cyan, "{d:.1} s", .{seconds(duration_ms)});
        try self.paint(live.red, ": {s}", .{reason});
        try w.writeAll("\n");
        const earlier, const end = splitTail(detail);
        if (earlier.len > 0) {
            try w.print("::group::{d} earlier lines\n", .{std.mem.countScalar(u8, earlier, '\n')});
            try self.writeLog(earlier);
            try w.writeAll("::endgroup::\n");
        }
        try self.writeLog(end);
    }

    fn show(self: *View, timed: events.Timed) !void {
        const w = self.out;
        switch (timed.event) {
            .begin, .ready, .check, .started, .chosen => return,
            .output => |e| {
                const task = self.tasks.getPtr(e.id).?;
                if (!self.folds or task.kind != .action or task.quiet) return;
                try task.log.appendSlice(log_allocator, e.text);
                // Rarely, as this moves the rest.
                if (task.log.items.len > 2 * max_log) task.log.replaceRangeAssumeCapacity(0, task.log.items.len - max_log - 1, "");
                return;
            },
            .notice => |e| try w.writeAll(e.text),
            .task => |e| return self.tasks.put(self.a, e.id, .{ .name = try self.a.dupe(u8, events.label(e.name)), .kind = e.kind, .quiet = e.quiet orelse false }),
            .cached => |e| return self.keep(e.id, e.outputs),
            .skipped => |e| self.tasks.getPtr(e.id).?.state = .{ .skipped = e.needs },
            .finished => |e| {
                const task = self.tasks.getPtr(e.id).?;
                defer task.log.clearAndFree(log_allocator);
                if (e.@"error") |reason| {
                    task.state = .{ .failed = try self.a.dupe(u8, reason) };
                    try self.failure(task, e.duration_ms, reason, e.detail orelse "");
                } else {
                    try self.keep(e.id, e.outputs);
                    switch (task.kind) {
                        .fetch => {
                            self.downloads += 1;
                            if (self.downloads % 100 == 0) try w.print("  {d} downloads\n", .{self.downloads});
                        },
                        .action => try self.success(task, e.duration_ms),
                        .choose, .group => {},
                    }
                }
            },
            .done => |e| {
                if (e.@"error") |reason| {
                    try self.failures();
                    try self.writeLog(e.detail orelse "");
                    try self.paint(live.red, "six: {s}", .{reason});
                    try w.writeAll("\n");
                } else {
                    for (e.results) |result| {
                        try self.paint(live.green, tick, .{});
                        try w.print(" {f}\n", .{live.Name{ .text = self.tasks.get(result.id).?.name, .colors = self.colors }});
                    }
                    if (e.results.len == 1) for (e.results[0].parts) |id| {
                        const part = self.tasks.get(id).?;
                        if (e.results[0].parts.len > 1) try w.print("  {s}\n", .{part.name});
                        for (part.outputs) |output| try w.print("    {s}\n", .{e.shown(output.name, output.path)});
                    };
                    // `six ci` may find nothing to run.
                    if (e.results.len > 0) {
                        try self.paint(live.green, "{d} run", .{e.ran});
                        try w.writeAll(", ");
                        try self.paint(live.blue, "{d} cached", .{e.cached});
                        try w.writeAll(", ");
                        try self.paint(live.cyan, "{d:.1} s", .{seconds(timed.time_ms)});
                        try w.writeAll("\n");
                    }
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
            try self.paint(live.red, "failed", .{});
            try self.out.print(" {f}: {s}\n", .{ live.Name{ .text = task.name, .colors = self.colors }, task.state.failed });
        };
        if (!failed) return;
        var waiting: usize = 0;
        for (self.tasks.values()) |task| if (task.kind != .group) switch (task.state) {
            .skipped => |needs| try self.out.print("skipped {f}: needs {f}\n", .{ live.Name{ .text = task.name, .colors = self.colors }, live.Name{ .text = self.tasks.get(needs).?.name, .colors = self.colors } }),
            .waiting => waiting += 1,
            else => {},
        };
        if (waiting > 0) try self.out.print("{d} more did not start\n", .{waiting});
    }
};

/// The logs of running steps, which can outgrow the rest and go as steps end.
const log_allocator = std.heap.smp_allocator;

fn seconds(ms: u64) f64 {
    return @as(f64, @floatFromInt(ms)) / 1000;
}
