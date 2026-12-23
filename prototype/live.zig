//! Draws a build in a terminal: finished steps scroll away above a live area
//! that shows what is running, what comes next and how much is left.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const events = @import("events.zig");

/// The terminal's own palette, so the colors fit its theme.
pub const reset = "\x1b[0m";
const bold = "\x1b[1m";
const dim = "\x1b[2m";
/// For punctuation. GitHub ignores `dim`.
pub const gray = "\x1b[90m";
pub const red = "\x1b[31m";
pub const green = "\x1b[32m";
const yellow = "\x1b[33m";
pub const blue = "\x1b[34m";
const magenta = "\x1b[35m";
pub const cyan = "\x1b[36m";

const spinner = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

const Size = struct { cols: usize, rows: usize };

const Step = struct {
    name: []const u8,
    kind: events.Kind,
    deps: []const u32,
    expected_ms: ?u64,
    outputs: []const events.Output = &.{},
    state: enum { waiting, running, built, cached, failed, skipped } = .waiting,
    started_ms: u64 = 0,
    /// The last line that its tool printed.
    line: std.ArrayList(u8) = .empty,
    /// The failure that keeps it from running.
    needs: u32 = 0,
};

pub const Live = struct {
    /// An arena that lasts for the build.
    a: Allocator,
    io: std.Io,
    out: *Writer,
    file: std.Io.File,
    /// Held to handle an event or to draw, as a timer draws too.
    mutex: std.Io.Mutex = .init,
    timer: ?std.Io.Future(void) = null,
    start: std.Io.Timestamp = .zero,
    group: []const u8 = "",
    steps: std.AutoArrayHashMapUnmanaged(u32, Step) = .empty,
    bytes: u64 = 0,
    /// Text that scrolls away above the live area at the next draw.
    above: Writer.Allocating,
    line: Writer.Allocating,
    running: std.ArrayList(*const Step) = .empty,
    downloading: std.ArrayList(*const Step) = .empty,
    next: std.ArrayList(*const Step) = .empty,
    /// Lines of the live area on screen.
    height: usize = 0,

    pub fn init(a: Allocator, io: std.Io, file: std.Io.File, out: *Writer) Live {
        return .{ .a = a, .io = io, .file = file, .out = out, .above = .init(a), .line = .init(a) };
    }

    /// Stops drawing. A build that ends without `done` leaves its last frame.
    pub fn stop(self: *Live) void {
        if (self.timer) |*timer| timer.cancel(self.io);
        self.timer = null;
    }

    fn tick(self: *Live) void {
        while (true) {
            std.Io.sleep(self.io, .fromMilliseconds(100), .awake) catch return;
            self.mutex.lock(self.io) catch return;
            defer self.mutex.unlock(self.io);
            self.draw(self.size(), false) catch return;
        }
    }

    pub fn handle(self: *Live, timed: events.Timed) !void {
        if (timed.event == .begin) {
            self.start = .now(self.io, .awake);
            self.timer = try self.io.concurrent(tick, .{self});
        }
        if (timed.event == .done) self.stop();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.update(timed);
        if (timed.event == .done) try self.draw(self.size(), true);
    }

    fn size(self: *Live) Size {
        const fallback: Size = .{ .cols = 80, .rows = 24 };
        if (@import("builtin").os.tag == .windows) return fallback;
        var window: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const answer = self.io.operate(.{ .device_io_control = .{ .file = self.file, .code = std.posix.T.IOCGWINSZ, .arg = &window } }) catch |err| switch (err) {
            // `tick` has yet to see that it must stop.
            error.Canceled => {
                self.io.recancel();
                return fallback;
            },
        };
        if (answer.device_io_control < 0 or window.row == 0 or window.col == 0) return fallback;
        return .{ .cols = window.col, .rows = window.row };
    }

    fn update(self: *Live, timed: events.Timed) !void {
        const w = &self.above.writer;
        switch (timed.event) {
            .ready, .check, .chosen => {},
            .begin => |e| {
                // `six ci` builds the group `on:push main`.
                const name = if (std.mem.startsWith(u8, e.group, "on:")) e.group[3..] else e.group;
                self.group = try self.a.dupe(u8, name);
            },
            .notice => |e| {
                var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, e.text, "\r\n"), '\n');
                while (lines.next()) |line| {
                    try clean(w, line, true);
                    try w.writeAll(reset ++ "\n");
                }
            },
            .task => |e| {
                self.line.clearRetainingCapacity();
                try clean(&self.line.writer, events.label(e.name), false);
                try self.steps.put(self.a, e.id, .{
                    .name = try self.a.dupe(u8, self.line.written()),
                    .kind = e.kind,
                    .deps = try self.a.dupe(u32, e.deps),
                    .expected_ms = e.expected_ms,
                });
            },
            .started => |e| {
                const step = self.steps.getPtr(e.id).?;
                step.state = .running;
                step.started_ms = timed.time_ms;
            },
            .output => |e| {
                const step = self.steps.getPtr(e.id).?;
                var lines = std.mem.splitBackwardsAny(u8, e.text, "\r\n");
                while (lines.next()) |line| {
                    self.line.clearRetainingCapacity();
                    try clean(&self.line.writer, line, false);
                    const text = std.mem.trim(u8, self.line.written(), " ");
                    // Skip rules and progress bars, which say nothing alone.
                    for (text) |c| {
                        if (std.ascii.isAlphanumeric(c) or c >= 0x80) break;
                    } else continue;
                    step.line.clearRetainingCapacity();
                    // More than any terminal shows.
                    try step.line.appendSlice(self.a, fit(text, 1000));
                    break;
                }
            },
            .cached => |e| {
                const step = self.steps.getPtr(e.id).?;
                step.state = .cached;
                step.outputs = try self.copies(e.outputs);
            },
            .finished => |e| {
                const step = self.steps.getPtr(e.id).?;
                step.outputs = try self.copies(e.outputs);
                self.bytes += e.bytes orelse 0;
                const reason = e.@"error" orelse {
                    step.state = .built;
                    if (step.kind != .action) return;
                    try w.writeAll(green ++ "✓ " ++ reset);
                    try w.print("{f}", .{Name{ .text = step.name }});
                    try w.writeAll(cyan ++ "  ");
                    try writeTime(w, e.duration_ms);
                    return w.writeAll(reset ++ "\n");
                };
                step.state = .failed;
                try w.writeAll(red ++ "✗ " ++ reset);
                try w.print("{f}", .{Name{ .text = step.name }});
                try w.writeAll(red ++ " failed after " ++ cyan);
                try writeTime(w, e.duration_ms);
                if (!std.mem.eql(u8, reason, "BuildFailed")) try w.print("{s}: {s}", .{ red, reason });
                try w.writeAll(reset ++ "\n");
                try self.failure(e.detail orelse "");
            },
            .skipped => |e| {
                const step = self.steps.getPtr(e.id).?;
                step.state = .skipped;
                step.needs = e.needs;
            },
            .done => |e| try self.summary(timed.time_ms, e),
        }
    }

    fn copies(self: *Live, outputs: []const events.Output) ![]const events.Output {
        const kept = try self.a.alloc(events.Output, outputs.len);
        for (outputs, kept) |output, *copy| copy.* = .{ .name = try self.a.dupe(u8, output.name), .path = try self.a.dupe(u8, output.path) };
        return kept;
    }

    /// Writes a log beside a red bar.
    fn failure(self: *Live, detail: []const u8) !void {
        const w = &self.above.writer;
        const text = std.mem.trimEnd(u8, detail, "\r\n");
        if (text.len == 0) return;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            try w.writeAll(red ++ "│ " ++ reset);
            try clean(w, line, true);
            try w.writeAll(reset ++ "\n");
        }
    }

    const Counts = struct { built: usize = 0, cached: usize = 0, running: usize = 0, waiting: usize = 0, failed: usize = 0, skipped: usize = 0, fetched: usize = 0, fetches: usize = 0, choosing: bool = false };

    /// Choices and groups are Six's own work, so only `choosing` shows them.
    fn count(self: *const Live) Counts {
        var c: Counts = .{};
        for (self.steps.values()) |step| switch (step.kind) {
            .group => {},
            .choose => switch (step.state) {
                .waiting, .running => c.choosing = true,
                .failed => c.failed += 1,
                .skipped => c.skipped += 1,
                .built, .cached => {},
            },
            .fetch => {
                // Only downloads that this build needs: a cached file is none.
                switch (step.state) {
                    .cached, .skipped => continue,
                    .built => c.fetched += 1,
                    .failed => c.failed += 1,
                    else => {},
                }
                c.fetches += 1;
            },
            .action => switch (step.state) {
                .waiting => c.waiting += 1,
                .running => c.running += 1,
                .built => c.built += 1,
                .cached => c.cached += 1,
                .failed => c.failed += 1,
                .skipped => c.skipped += 1,
            },
        };
        return c;
    }

    fn summary(self: *Live, now: u64, done: events.Done) !void {
        const w = &self.above.writer;
        // `six ci` may find nothing to run.
        if (done.results.len == 0 and done.@"error" == null) return;
        const c = self.count();
        if (c.failed == 0) try self.failure(done.detail orelse "");
        try w.writeAll("\n");
        for (done.results) |result| {
            try w.writeAll(green ++ "✓ " ++ reset);
            try w.print("{f}", .{Name{ .text = self.steps.get(result.id).?.name }});
            try w.writeAll("\n");
            // Where the outputs are, if the group built one thing.
            if (done.results.len == 1) for (result.parts) |id| {
                const step = self.steps.get(id).?;
                if (result.parts.len > 1) try w.print("  {s}\n", .{step.name});
                for (step.outputs) |output| try w.print("    {s}\n", .{done.shown(output.name, output.path)});
            };
        }
        for (self.steps.keys(), self.steps.values()) |id, step| if (step.state == .failed) {
            try w.writeAll(red ++ "✗ " ++ reset);
            try w.print("{f}", .{Name{ .text = step.name }});
            try w.writeAll("\n" ++ dim);
            var skipped: usize = 0;
            for (self.steps.values()) |other| {
                if (other.state != .skipped or other.needs != id or other.kind == .fetch or other.kind == .group) continue;
                try w.writeAll(if (skipped == 0) "    skipped " else ", ");
                if (skipped == 5) {
                    try w.writeAll("…");
                    break;
                }
                try w.writeAll(other.name);
                skipped += 1;
            }
            try w.writeAll(if (skipped > 0) reset ++ "\n" else reset);
        };
        const failed = done.@"error" != null;
        try w.print("{s}{s} {s}{s}{s} in ", .{ bold, self.group, if (failed) red ++ "failed" else green ++ "finished", reset, bold });
        try w.writeAll(cyan);
        try writeTime(w, now);
        try w.writeAll(reset);
        if (failed and c.failed == 0) try w.print("  {s}{s}{s}", .{ red, done.@"error".?, reset });
        try part(w, green, c.built, "built");
        try part(w, blue, c.cached, "cached");
        try part(w, cyan, c.fetched, "downloaded");
        try self.writeBytes(w);
        try part(w, red, c.failed, "failed");
        try part(w, dim, c.skipped, "skipped");
        // `--fail-fast` ended the build first.
        try part(w, dim, c.waiting, "not started");
        try w.writeAll("\n");
    }

    fn writeBytes(self: *const Live, w: *Writer) !void {
        if (self.bytes > 0) try w.print(" {s}{Bi:.1}{s}", .{ dim, self.bytes, reset });
    }

    fn part(w: *Writer, color: []const u8, n: usize, what: []const u8) !void {
        if (n > 0) try w.print("  {s}{d} {s}{s}", .{ color, n, what, reset });
    }

    /// Replaces the live area on screen, below any text that scrolls away.
    fn draw(self: *Live, terminal: Size, last: bool) !void {
        const out = self.out;
        const now: u64 = @intCast(@max(0, self.start.durationTo(.now(self.io, .awake)).toMilliseconds()));
        // Draw the frame at once, where the terminal can. Without wrapping, a
        // line always takes one row.
        try out.writeAll("\x1b[?2026h\r");
        if (self.height > 0) try out.print("\x1b[{d}A", .{self.height});
        try out.writeAll("\x1b[J");
        try out.writeAll(self.above.written());
        self.above.clearRetainingCapacity();
        self.height = 0;
        if (!last) {
            try out.writeAll("\x1b[?7l");
            try self.live(now, terminal);
            try out.writeAll("\x1b[?7h");
        }
        try out.writeAll("\x1b[?2026l");
        try out.flush();
    }

    fn live(self: *Live, now: u64, terminal: Size) !void {
        const out = self.out;
        const c = self.count();
        const frame = spinner[now / 100 % spinner.len];
        try out.writeAll("\n" ++ blue ++ "╭─" ++ reset ++ " ");
        try out.print("{s}{s}{s}", .{ bold, self.group, reset });
        if (self.steps.count() == 0) try out.print("  {s}{s}{s} {s}reading plan.roc{s}", .{ yellow, frame, reset, dim, reset });
        try out.writeAll("\n");
        self.height += 2;

        // The oldest steps first, so a row stays in place while it runs.
        const running, const downloading, const next = .{ &self.running, &self.downloading, &self.next };
        for ([_]*std.ArrayList(*const Step){ running, downloading, next }) |steps| steps.clearRetainingCapacity();
        var choosing: ?*const Step = null;
        for (self.steps.values()) |*step| if (step.state == .running) switch (step.kind) {
            .action => try running.append(self.a, step),
            .fetch => try downloading.append(self.a, step),
            .choose => if (choosing == null or step.started_ms < choosing.?.started_ms) {
                choosing = step;
            },
            .group => {},
        };
        std.mem.sort(*const Step, running.items, {}, struct {
            fn lessThan(_: void, l: *const Step, r: *const Step) bool {
                return l.started_ms < r.started_ms;
            }
        }.lessThan);
        const room = @max(1, terminal.rows -| 8);
        const shown = if (running.items.len <= room) running.items else running.items[0 .. room - 1];
        var names: usize = 0;
        for (shown) |step| names = @max(names, @min(width(step.name), terminal.cols * 2 / 5));
        for (shown) |step| {
            try self.row(out);
            try out.print("{s}{s}{s} ", .{ yellow, frame, reset });
            // The end of a long name says the most.
            const cut = width(step.name) > names;
            var name = step.name;
            while (cut and width(name) >= names) name = name[std.unicode.utf8ByteSequenceLength(name[0]) catch 1 ..];
            if (cut) try out.writeAll(dim ++ "…" ++ reset);
            try out.print("{f}", .{Name{ .text = step.name, .from = step.name.len - name.len }});
            try out.splatByteAll(' ', names - width(name) - @intFromBool(cut));
            var time_buffer: [48]u8 = undefined;
            var time: Writer = .fixed(&time_buffer);
            try writeTime(&time, now -| step.started_ms);
            try out.splatByteAll(' ', 8 -| time.end);
            try out.print("{s}{s}{s}", .{ yellow, time.buffered(), reset });
            var used = 4 + names + @max(8, time.end);
            if (step.expected_ms) |expected| {
                time.end = 0;
                try time.writeAll(" of ~");
                try writeTime(&time, expected);
                try out.print("{s}{s}{s}", .{ dim, time.buffered(), reset });
                used += time.end;
            }
            try out.print("  {s}{s}{s}\n", .{ dim, fit(step.line.items, terminal.cols -| used -| 3), reset });
        }
        if (shown.len < running.items.len) {
            try self.row(out);
            try out.print("{s}  and {d} more{s}\n", .{ dim, running.items.len - shown.len, reset });
        }
        if (choosing) |step| if (now -| step.started_ms > 300) {
            try self.row(out);
            try out.print("{s}{s} planning{s} {s}{s}{s}\n", .{ magenta, frame, reset, dim, fit(step.name, terminal.cols -| 14), reset });
        };
        if (downloading.items.len > 0) {
            try self.row(out);
            var title: [64]u8 = undefined;
            const counts = try std.fmt.bufPrint(&title, "↓ {d} of {d} downloads", .{ c.fetched, c.fetches });
            try out.print("{s}{s}{s}", .{ cyan, counts, reset });
            try self.writeBytes(out);
            try out.writeAll("  " ++ dim);
            try self.list(out, downloading.items, terminal.cols -| width(counts) -| 16);
        }
        if (running.items.len + downloading.items.len == 0 and choosing == null and c.waiting > 0) {
            // Such as unpacking a toolchain, which belongs to no step.
            try self.row(out);
            try out.print("{s}{s}{s} {s}preparing{s}\n", .{ yellow, frame, reset, dim, reset });
        }
        for (self.steps.values()) |*step| {
            if (step.kind == .action and step.state == .waiting and self.soon(step)) try next.append(self.a, step);
        }
        if (next.items.len > 0) {
            try self.row(out);
            try out.print("{s}◌ next  ", .{dim});
            try self.list(out, next.items, terminal.cols -| 11);
        }

        try out.writeAll(blue ++ "╰─ " ++ reset);
        if (self.steps.count() > 0) {
            const total = c.built + c.cached + c.running + c.waiting + c.failed + c.skipped;
            const cells: usize = @min(30, terminal.cols / 4);
            var drawn: usize = 0;
            var sum: usize = 0;
            for ([_]struct { []const u8, usize }{ .{ red, c.failed }, .{ green, c.built }, .{ blue, c.cached }, .{ yellow, c.running } }) |segment| {
                sum += segment[1];
                const end = if (total == 0) 0 else sum * cells / total;
                try out.writeAll(segment[0]);
                while (drawn < end) : (drawn += 1) try out.writeAll("━");
            }
            try out.writeAll(reset ++ dim);
            while (drawn < cells) : (drawn += 1) try out.writeAll("─");
            try out.writeAll(reset);
            try part(out, red, c.failed, "failed");
            try part(out, green, c.built, "built");
            try part(out, blue, c.cached, "cached");
            try part(out, yellow, c.running, "running");
            // A choice that is still open can add steps.
            if (c.waiting > 0) {
                try out.print("  {s}{d}{s} to go{s}", .{ dim, c.waiting, if (c.choosing) "+" else "", reset });
            } else if (c.choosing) try out.writeAll("  " ++ dim ++ "more to come" ++ reset);
            try out.writeAll("  ");
        }
        try out.writeAll(bold ++ cyan);
        try writeTime(out, now);
        try out.writeAll(reset ++ "\n");
        self.height += 1;
    }

    fn row(self: *Live, out: *Writer) !void {
        self.height += 1;
        try out.writeAll(blue ++ "│ " ++ reset);
    }

    /// Whether everything that a waiting step still needs is running.
    fn soon(self: *const Live, step: *const Step) bool {
        var needs = false;
        for (step.deps) |id| {
            const dep = self.steps.get(id) orelse continue;
            switch (dep.state) {
                .built, .cached => {},
                .running => needs = true,
                else => return false,
            }
        }
        return needs;
    }

    /// Ends the row with as many names as fit in `cols`.
    fn list(_: *const Live, out: *Writer, steps: []const *const Step, cols: usize) !void {
        var used: usize = 0;
        for (steps, 0..) |step, i| {
            const wanted = width(step.name) + 2;
            if (i > 0 and used + wanted + 2 > cols) {
                try out.writeAll(", …");
                break;
            }
            if (i > 0) try out.writeAll(", ");
            try out.writeAll(fit(step.name, cols));
            used += wanted;
        }
        try out.writeAll(reset ++ "\n");
    }
};

/// Red and green say how a step ended, and yellow is for versions.
const component_colors = [_][]const u8{ cyan, magenta, blue, "\x1b[96m", "\x1b[95m", "\x1b[94m" };

/// A task's name, whose component is bold in a color of its own, the same in each
/// build. That is the package in `cargo:loom-core@0.1.0/clippy`, whatever its
/// version, and else what comes before the first colon, as in `workspace/app:run:build`.
pub const Name = struct {
    text: []const u8,
    /// Where to start, if a row has no room for all of it.
    from: usize = 0,
    colors: bool = true,
    /// Whether it is in a command of the CI host, where `%` starts an escape and a
    /// line break ends it.
    command: bool = false,

    pub fn format(self: Name, w: *Writer) Writer.Error!void {
        const name = self.text;
        const at = std.mem.findScalarLast(u8, name, '@') orelse 0;
        const package = at > 0 and name[at - 1] != ':' and name[at - 1] != '/';
        const start = if (!package) 0 else if (std.mem.findScalarLast(u8, name[0..at], ':')) |colon| colon + 1 else 0;
        const end = if (package) std.mem.findScalarPos(u8, name, at, '/') orelse name.len else std.mem.findScalar(u8, name, ':') orelse name.len;
        const component = name[start..if (package) at else end];
        const color = component_colors[std.hash.Wyhash.hash(0, component) % component_colors.len];
        var i = self.from;
        while (i < name.len) {
            const from = i;
            const mark = isMark(name[i]);
            while (i < name.len and isMark(name[i]) == mark) i += 1;
            const styles: [2][]const u8 = if (mark or from < start) .{ gray, "" } else if (from >= end) .{ "", "" } else if (package and from > at) .{ yellow, "" } else .{ bold, color };
            const colored = self.colors and styles[0].len > 0;
            if (colored) for (styles) |style| try w.writeAll(style);
            try self.write(w, name[from..i]);
            if (colored) try w.writeAll(reset);
        }
    }

    fn isMark(c: u8) bool {
        return c == ':' or c == '/' or c == '@';
    }

    fn write(self: Name, w: *Writer, text: []const u8) !void {
        if (!self.command) return w.writeAll(text);
        for (text) |c| switch (c) {
            '%' => try w.writeAll("%25"),
            '\r' => try w.writeAll("%0D"),
            '\n' => try w.writeAll("%0A"),
            else => try w.writeByte(c),
        };
    }
};

pub fn writeTime(w: *Writer, ms: u64) !void {
    const seconds = ms / 1000;
    if (seconds < 10) return w.print("{d}.{d}s", .{ seconds, ms % 1000 / 100 });
    if (seconds < 60) return w.print("{d}s", .{seconds});
    if (seconds < 3600) return w.print("{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 });
    return w.print("{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 });
}

/// Copies a tool's text without anything that moves the cursor or changes the
/// terminal. `colors` keeps its colors.
pub fn clean(w: *Writer, text: []const u8, colors: bool) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == 0x1b) {
            const from = i;
            i += 1;
            if (i == text.len) return;
            if (text[i] == '[') {
                i += 1;
                while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) i += 1;
                if (i == text.len) return;
                i += 1;
                if (colors and text[i - 1] == 'm') try w.writeAll(text[from..i]);
            } else if (std.mem.findScalar(u8, "]PX^_", text[i]) != null) {
                // A string, such as a title or a link, up to BEL or ESC \.
                while (i < text.len and text[i] != 7 and text[i] != 0x1b) i += 1;
                if (i < text.len and text[i] == 7) i += 1;
            } else i += 1;
            continue;
        }
        const length = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const end = @min(text.len, i + length);
        const point = std.unicode.utf8Decode(text[i..end]) catch {
            try w.writeAll("�");
            i += 1;
            continue;
        };
        if (point == '\t') try w.writeAll("    ") else if (point >= 0x20 and (point < 0x7f or point >= 0xa0)) try w.writeAll(text[i..end]);
        i = end;
    }
}

fn columns(point: u21) usize {
    // Combining marks, then the blocks of wide characters and emoji.
    if (point >= 0x300 and point < 0x370 or point == 0x200d or point >= 0xfe00 and point < 0xfe10) return 0;
    return if (point >= 0x1100 and point < 0x1160 or point >= 0x2e80 and point < 0xa4d0 or point >= 0xac00 and point < 0xd7a4 or
        point >= 0xf900 and point < 0xfb00 or point >= 0xff00 and point < 0xff61 or point >= 0x1f300) 2 else 1;
}

fn width(text: []const u8) usize {
    var total: usize = 0;
    var points = (std.unicode.Utf8View.init(text) catch return text.len).iterator();
    while (points.nextCodepoint()) |point| total += columns(point);
    return total;
}

/// The start of `text` that takes at most `cols` columns.
fn fit(text: []const u8, cols: usize) []const u8 {
    var used: usize = 0;
    var points = (std.unicode.Utf8View.init(text) catch return text[0..@min(text.len, cols)]).iterator();
    while (true) {
        const from = points.i;
        used += columns(points.nextCodepoint() orelse return text);
        if (used > cols) return text[0..from];
    }
}
