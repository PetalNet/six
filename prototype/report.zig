//! Writes what a build's checks came to, for CI to show: a job summary in
//! GitHub's Markdown and a JUnit XML file. Both come from the build's events.
const std = @import("std");
const Writer = std.Io.Writer;
const events = @import("events.zig");
const text = @import("live.zig");

/// GitHub drops the whole summary of a step that writes more than 1 MiB.
const max_summary = 1024 * 1024;
/// How much of a failed build's log people see at once.
pub const tail_lines = 200;
const max_tail = 64 * 1024;

const Task = struct {
    /// For people, on one line.
    name: []const u8,
    kind: events.Kind,
    /// Everything that a check on this task covers: what it needs and what it chose.
    covers: []const []const u32,
    state: enum { waiting, built, cached, failed, skipped } = .waiting,
    started_ms: ?u64 = null,
    ended_ms: u64 = 0,
    reason: []const u8 = "",
    detail: []const u8 = "",
};

const Check = struct {
    /// What `six build` takes to run it.
    group: []const u8,
    id: u32,
    outcome: Outcome = .cached,
    duration_ms: u64 = 0,
    /// The failed tasks that it covers.
    failures: []const u32 = &.{},
};

const Outcome = enum {
    passed,
    /// An earlier build did all of its work.
    cached,
    failed,
    /// Only something that it needs failed.
    blocked,
    /// The build ended first.
    unfinished,

    fn mark(self: Outcome) []const u8 {
        return switch (self) {
            .passed, .cached => "✅",
            .failed => "❌",
            .blocked, .unfinished => "⚪",
        };
    }
};

pub const Report = struct {
    /// An arena that lasts for the build.
    a: std.mem.Allocator,
    /// The file for the job summary, which can hold what the step wrote before.
    summary: ?[]const u8 = null,
    junit: ?[]const u8 = null,
    group: []const u8 = "",
    tasks: std.AutoArrayHashMapUnmanaged(u32, Task) = .empty,
    checks: std.ArrayList(Check) = .empty,
    done: ?struct { time_ms: u64, ran: u32, cached: u32, reason: ?[]const u8, detail: []const u8 } = null,

    /// Removes an earlier JUnit file, which would pass for this build's if Six
    /// died. That also removes a link that came with the repository.
    pub fn start(self: *const Report, io: std.Io) !void {
        const path = self.junit orelse return;
        errdefer std.debug.print("six: cannot write {s}\n", .{path});
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
        cwd.deleteFile(io, path) catch |err| if (err != error.FileNotFound) return err;
    }

    pub fn wanted(self: *const Report) bool {
        return self.summary != null or self.junit != null;
    }

    pub fn handle(self: *Report, timed: events.Timed) !void {
        if (!self.wanted()) return;
        switch (timed.event) {
            .notice, .ready, .output => {},
            // `six ci` builds the group `on:push main`.
            .begin => |e| self.group = try self.line(std.mem.cutPrefix(u8, e.group, "on:") orelse e.group),
            .task => |e| {
                const covers = try self.a.alloc([]const u32, 1);
                covers[0] = try self.a.dupe(u32, e.deps);
                try self.tasks.put(self.a, e.id, .{ .name = try self.line(events.label(e.name)), .kind = e.kind, .covers = covers });
            },
            .check => |e| try self.checks.append(self.a, .{ .id = e.id, .group = try self.line(e.group) }),
            .started => |e| self.tasks.getPtr(e.id).?.started_ms = timed.time_ms,
            .chosen => |e| {
                const task = self.tasks.getPtr(e.id).?;
                const result: []const u32 = if (e.result) |id| &.{id} else &.{};
                task.covers = try self.a.dupe([]const u32, &.{ task.covers[0], try self.a.dupe(u32, e.tasks), try self.a.dupe(u32, result) });
            },
            .cached => |e| self.tasks.getPtr(e.id).?.state = .cached,
            .skipped => |e| self.tasks.getPtr(e.id).?.state = .skipped,
            .finished => |e| {
                const task = self.tasks.getPtr(e.id).?;
                task.state = if (e.@"error" == null) .built else .failed;
                task.ended_ms = timed.time_ms;
                task.reason = try self.line(e.@"error" orelse "");
                task.detail = try self.excerpt(e.detail orelse "");
            },
            .done => |e| {
                self.done = .{
                    .time_ms = timed.time_ms,
                    .ran = e.ran,
                    .cached = e.cached,
                    .reason = if (e.@"error") |reason| try self.line(reason) else null,
                    .detail = try self.excerpt(e.detail orelse ""),
                };
                for (self.checks.items) |*check| try self.judge(check);
            },
        }
    }

    /// Text without line breaks or anything else that a terminal acts on.
    fn line(self: *Report, raw: []const u8) ![]const u8 {
        var out: Writer.Allocating = .init(self.a);
        try text.clean(&out.writer, raw, false);
        return out.written();
    }

    /// The end of a log, without colors.
    fn excerpt(self: *Report, raw: []const u8) ![]const u8 {
        var end = splitTail(raw)[1];
        // Leave out the line that the limit cuts, unless there is no other.
        if (end.len > max_tail) {
            end = end[end.len - max_tail ..];
            if (std.mem.findScalar(u8, end, '\n')) |at| end = end[at + 1 ..];
        }
        var out: Writer.Allocating = .init(self.a);
        var lines = std.mem.splitScalar(u8, end, '\n');
        while (lines.next()) |next| {
            try text.clean(&out.writer, next, false);
            if (lines.peek() != null) try out.writer.writeByte('\n');
        }
        return out.written();
    }

    fn judge(self: *Report, check: *Check) !void {
        var seen: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        try seen.put(self.a, check.id, {});
        var failures: std.ArrayList(u32) = .empty;
        var ran = false;
        var unfinished = false;
        var from: u64 = std.math.maxInt(u64);
        var to: u64 = 0;
        var at: usize = 0;
        while (at < seen.count()) : (at += 1) {
            const id = seen.keys()[at];
            const task = self.tasks.get(id) orelse continue;
            switch (task.state) {
                .built => ran = true,
                .failed => try failures.append(self.a, id),
                // A group has no events of its own.
                .waiting => unfinished = unfinished or task.kind != .group,
                .cached, .skipped => {},
            }
            if (task.started_ms) |started| {
                from = @min(from, started);
                to = @max(to, task.ended_ms);
            }
            for (task.covers) |ids| for (ids) |covered| try seen.put(self.a, covered, {});
        }
        check.failures = failures.items;
        check.duration_ms = to -| from;
        const task = self.tasks.get(check.id).?;
        // A job names what must pass together, so it fails with any part of it.
        const job = std.mem.eql(u8, task.name, check.group);
        check.outcome = if (failures.items.len > 0)
            (if (task.state == .skipped and !job) .blocked else .failed)
        else if (unfinished) .unfinished else if (ran) .passed else .cached;
    }

    /// Writes the files, unless the build broke off.
    pub fn write(self: *Report, io: std.Io) !void {
        if (self.done == null) return;
        if (self.summary) |path| self.append(io, path) catch |err| std.debug.print("six: cannot write the job summary to {s}: {s}\n", .{ path, @errorName(err) });
        if (self.junit) |path| {
            var out: Writer.Allocating = .init(self.a);
            try self.xml(&out.writer);
            errdefer std.debug.print("six: cannot write {s}\n", .{path});
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
        }
    }

    fn append(self: *Report, io: std.Io, path: []const u8) !void {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        defer file.close(io);
        const size = try file.length(io);
        var out: Writer.Allocating = .init(self.a);
        try self.markdown(&out, max_summary -| @as(usize, @intCast(size)));
        try file.writePositionalAll(io, out.written(), size);
    }

    /// The failed tasks of all checks, each once.
    fn failed(self: *Report) ![]const u32 {
        var found: std.ArrayList(u32) = .empty;
        for (self.tasks.keys(), self.tasks.values()) |id, task| if (task.state == .failed) try found.append(self.a, id);
        return found.items;
    }

    fn markdown(self: *Report, out: *Writer.Allocating, room: usize) !void {
        const done = self.done.?;
        const w = &out.writer;
        // For the closing lines.
        const limit = room -| 512;
        var part: Writer.Allocating = .init(self.a);
        const p = &part.writer;
        var omitted: usize = 0;

        try p.print("## {s} Six: ", .{if (done.reason == null) "✅" else "❌"});
        try code(p, self.group, .text);
        try p.writeAll(if (done.reason != null) " failed\n\n" else if (self.checks.items.len == 0) " has nothing to run\n\n" else " passed\n\n");
        try add(out, &part, limit, &omitted);
        if (self.checks.items.len > 0) {
            try p.writeAll("| | Check | Result | Time |\n|-|-|-|-:|\n");
            // What needs attention comes first.
            for ([_]bool{ true, false }) |bad| for (self.checks.items) |check| {
                if (bad != (check.outcome != .passed and check.outcome != .cached)) continue;
                try p.print("| {s} | ", .{check.outcome.mark()});
                try code(p, self.tasks.get(check.id).?.name, .cell);
                try p.writeAll(switch (check.outcome) {
                    .passed => " | passed",
                    .cached => " | cached",
                    .failed => " | failed",
                    .blocked => " | blocked",
                    .unfinished => " | did not finish",
                });
                for (check.failures, 0..) |id, i| {
                    if (id == check.id) continue;
                    if (i == 5) {
                        try p.writeAll(", …");
                        break;
                    }
                    try p.writeAll(if (i == 0) ": " else ", ");
                    try code(p, self.tasks.get(id).?.name, .cell);
                }
                try p.writeAll(" | ");
                if (check.duration_ms > 0) try text.writeTime(p, check.duration_ms);
                try p.writeAll(" |\n");
                try add(out, &part, limit, &omitted);
            };
        }
        const failures = try self.failed();
        for (failures) |id| {
            const task = self.tasks.get(id).?;
            try p.writeAll("\n### ❌ ");
            try code(p, task.name, .text);
            try p.writeAll("\n\n");
            try code(p, task.reason, .text);
            if (task.started_ms) |started| {
                try p.writeAll(" after ");
                try text.writeTime(p, task.ended_ms -| started);
            }
            try p.writeAll(". To reproduce it, run ");
            try code(p, try std.fmt.allocPrint(self.a, "six build {s}", .{try self.quoted(self.reproduces(id))}), .text);
            try p.writeAll(".\n");
            // The name matters more than the log, if only one fits.
            try add(out, &part, limit, &omitted);
            try log(p, task.detail);
            try add(out, &part, limit, &omitted);
        }
        if (done.reason) |reason| if (failures.len == 0) {
            try p.writeAll("\n");
            try code(p, reason, .text);
            try p.writeAll("\n");
            try log(p, done.detail);
            try add(out, &part, limit, &omitted);
        };
        if (room < 512) return;
        if (omitted > 0) try w.print("\nLeft out because of GitHub's size limit: {d} rows or logs. The log of this step has them.\n", .{omitted});
        try w.print("\n{d} run, {d} cached, ", .{ done.ran, done.cached });
        try text.writeTime(w, done.time_ms);
        try w.writeAll("\n\n");
    }

    /// Moves `part` to the end of `out`, if it fits.
    fn add(out: *Writer.Allocating, part: *Writer.Allocating, limit: usize, omitted: *usize) !void {
        if (out.written().len + part.written().len <= limit) try out.writer.writeAll(part.written()) else omitted.* += 1;
        part.clearRetainingCapacity();
    }

    /// What `six build` takes to run a failed task again.
    fn reproduces(self: *const Report, id: u32) []const u8 {
        for (self.checks.items) |check| {
            if (std.mem.findScalar(u32, check.failures, id) != null) return check.group;
        }
        return self.group;
    }

    /// A group for a shell, which could act on some names.
    fn quoted(self: *Report, name: []const u8) ![]const u8 {
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_./:@+", c) == null) break;
        } else return name;
        return std.fmt.allocPrint(self.a, "'{s}'", .{try std.mem.replaceOwned(u8, self.a, name, "'", "'\\''")});
    }

    fn xml(self: *Report, w: *Writer) !void {
        const done = self.done.?;
        var failures: usize = 0;
        var skipped: usize = 0;
        for (self.checks.items) |check| switch (check.outcome) {
            .failed, .blocked => failures += 1,
            .unfinished => skipped += 1,
            .passed, .cached => {},
        };
        // A build can also fail before it has checks, such as in plan.roc.
        const other = done.reason != null and failures == 0;
        try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites>\n<testsuite name=\"");
        try escape(w, self.group);
        try w.print("\" tests=\"{d}\" failures=\"{d}\" errors=\"0\" skipped=\"{d}\" time=\"{f}\">\n", .{
            self.checks.items.len + @intFromBool(other), failures + @intFromBool(other), skipped, Seconds{ .ms = done.time_ms },
        });
        for (self.checks.items) |check| {
            const task = self.tasks.get(check.id).?;
            try w.writeAll("<testcase classname=\"six\" name=\"");
            try escape(w, task.name);
            try w.print("\" time=\"{f}\"", .{Seconds{ .ms = check.duration_ms }});
            switch (check.outcome) {
                .passed, .cached => try w.writeAll("/>\n"),
                .unfinished => try w.writeAll("><skipped message=\"the build ended first\"/></testcase>\n"),
                .failed, .blocked => {
                    try w.writeAll(if (check.outcome == .blocked) "><failure type=\"Blocked\" message=\"needs " else "><failure type=\"Failed\" message=\"");
                    for (check.failures, 0..) |id, i| {
                        if (i > 0) try w.writeAll(", ");
                        try escape(w, self.tasks.get(id).?.name);
                    }
                    try w.writeAll(if (check.outcome == .blocked) ", which failed\">" else " failed\">");
                    for (check.failures) |id| {
                        const cause = self.tasks.get(id).?;
                        try escape(w, cause.name);
                        try w.writeAll(": ");
                        try escape(w, cause.reason);
                        try w.writeAll("\n");
                        try escape(w, cause.detail);
                    }
                    try w.writeAll("</failure></testcase>\n");
                },
            }
        }
        if (other) {
            try w.writeAll("<testcase classname=\"six\" name=\"");
            try escape(w, self.group);
            try w.writeAll("\"><failure type=\"Failed\" message=\"");
            try escape(w, done.reason.?);
            try w.writeAll("\">");
            try escape(w, done.detail);
            for (try self.failed()) |id| try escape(w, self.tasks.get(id).?.detail);
            try w.writeAll("</failure></testcase>\n");
        }
        try w.writeAll("</testsuite>\n</testsuites>\n");
    }
};

/// Splits a log before its last `tail_lines` lines.
pub fn splitTail(all: []const u8) [2][]const u8 {
    var at = std.mem.trimEnd(u8, all, "\r\n").len;
    for (0..tail_lines) |_| at = std.mem.findScalarLast(u8, all[0..at], '\n') orelse return .{ "", all };
    return .{ all[0 .. at + 1], all[at + 1 ..] };
}

const Seconds = struct {
    ms: u64,

    pub fn format(self: Seconds, w: *Writer) Writer.Error!void {
        try w.print("{d}.{d:0>3}", .{ self.ms / 1000, self.ms % 1000 });
    }
};

/// Writes a name as code. A `|` would end its cell in a table.
fn code(w: *Writer, name: []const u8, place: enum { text, cell }) !void {
    if (name.len == 0) return;
    const ticks = longestTicks(name) + 1;
    // Markdown drops one space at each end.
    const pad = if (name[0] == '`' or name[name.len - 1] == '`') " " else "";
    try w.splatByteAll('`', ticks);
    try w.writeAll(pad);
    for (name) |c| {
        if (c == '|' and place == .cell) try w.writeByte('\\');
        try w.writeByte(c);
    }
    try w.writeAll(pad);
    try w.splatByteAll('`', ticks);
}

/// Folds a log. Its fence is longer than any in the log, which so cannot end it.
fn log(w: *Writer, detail: []const u8) !void {
    const shown = std.mem.trim(u8, detail, "\n");
    if (shown.len == 0) return;
    const ticks = @max(3, longestTicks(shown) + 1);
    try w.writeAll("\n<details><summary>End of the log</summary>\n\n");
    try w.splatByteAll('`', ticks);
    try w.print("text\n{s}\n", .{shown});
    try w.splatByteAll('`', ticks);
    try w.writeAll("\n\n</details>\n");
}

fn longestTicks(raw: []const u8) usize {
    var longest: usize = 0;
    var run: usize = 0;
    for (raw) |c| {
        run = if (c == '`') run + 1 else 0;
        longest = @max(longest, run);
    }
    return longest;
}

/// For XML, in text or between double quotes.
fn escape(w: *Writer, raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) switch (raw[i]) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        // XML has no place for U+FFFE and U+FFFF.
        0xef => if (std.mem.startsWith(u8, raw[i..], "\xef\xbf\xbe") or std.mem.startsWith(u8, raw[i..], "\xef\xbf\xbf")) {
            try w.writeAll("�");
            i += 2;
        } else try w.writeByte(0xef),
        else => |c| try w.writeByte(c),
    };
}
