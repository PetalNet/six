//! What a build reports while it runs. The terminal view and `--json` read the
//! same events, whether the build runs in this process or in a server.
//!
//! As JSON, an event is one flat object:
//!
//!     {"time_ms":412,"event":"started","id":3}
//!
//! `time_ms` counts from `begin`. A field without a value is left out. Readers
//! ignore events and fields that they do not know, so adding one keeps `version`.
//! All text is valid UTF-8.
//!
//! A build sends `begin`, then `ready` once it has a plan, and always ends with
//! `done`. Each task that the build needs gets one `task`, after those of its
//! `deps`, and then:
//!
//! - `cached`, or `started`, any number of `output`, and `finished`. A task can
//!   also fail without `started`, such as when a lock is missing or when Six
//!   refuses what it chose.
//! - `skipped`, if something that it needs failed.
//! - with a cache server, `cached` without outputs if only the server has them.
//!   If the build then needs them, another `cached` or the events of a task that
//!   runs follow, or `skipped` if it cannot run.
//! - nothing, if it is a group, which does no work, or if `--fail-fast` ended the
//!   build first.
//!
//! After the first `task` events comes one `check` for each result that CI reports. A
//! check covers its task, the `deps` of that task and what they choose, and so on. It
//! fails if any of them does.
//!
//! The task count grows during a build. A task of the kind `choose` picks more:
//! their `task` events come first, then its `chosen`, then its `cached` or
//! `finished`.
const std = @import("std");

pub const version = 1;

pub const Kind = enum { action, fetch, choose, group };

pub const Output = struct { name: []const u8, path: []const u8 };

/// Something that the requested group built. `parts` are the tasks that hold its
/// outputs: itself, or what it chose.
pub const Result = struct { id: u32, parts: []const u32 };

pub const Event = union(enum) {
    begin: struct { version: u32 = version, group: []const u8 },
    /// Text for people, such as Roc's warnings, or whose code Six will compile.
    notice: struct { text: []const u8 },
    /// `jobs` actions and `downloads` downloads can run at once.
    ready: struct { jobs: usize, downloads: usize },
    /// Names are not unique, since each choice names its own tasks. IDs are.
    /// `expected_ms` is how long an action of that name usually takes to run.
    /// `quiet` is true if what it prints matters only when it fails, as for a dependency.
    task: struct { id: u32, name: []const u8, kind: Kind, deps: []const u32, expected_ms: ?u64 = null, quiet: ?bool = null },
    /// A job if the group is a workflow or an event, or else a target that the group
    /// requests. `six build GROUP` runs it again, with `group` for GROUP.
    check: struct { id: u32, group: []const u8 },
    /// The task's tool or download starts.
    started: struct { id: u32 },
    /// Whole lines that the tool printed, unless a line exceeds 64 KiB or the last
    /// one has no end.
    output: struct { id: u32, text: []const u8 },
    /// An earlier build made the outputs.
    cached: struct { id: u32, outputs: []const Output },
    /// The tasks that `id` picked. `result`, if any, supplies its outputs, so what
    /// needs `id` also waits for `result`.
    chosen: struct { id: u32, result: ?u32 = null, tasks: []const u32 },
    finished: struct {
        id: u32,
        /// From `started`.
        duration_ms: u64,
        /// The size of a download.
        bytes: ?u64 = null,
        outputs: []const Output = &.{},
        /// Why the task failed, such as `BuildFailed`. The rest is set only then.
        @"error": ?[]const u8 = null,
        /// What to show for the failure, including the tool's log.
        detail: ?[]const u8 = null,
        /// Files with what the tool printed.
        logs: []const []const u8 = &.{},
    },
    /// The task cannot run, because `needs` failed.
    skipped: struct { id: u32, needs: u32 },
    done: Done,
};

pub const Done = struct {
    /// Why the build failed.
    @"error": ?[]const u8 = null,
    /// What to show for a failure that belongs to no task.
    detail: ?[]const u8 = null,
    /// Tasks that started, including those that then failed.
    ran: u32 = 0,
    cached: u32 = 0,
    results: []const Result = &.{},
    /// The outputs that the link `result` holds, and where: `result/NAME`.
    links: []const Output = &.{},

    /// Where people find an output that is at `path` in the store.
    pub fn shown(self: Done, name: []const u8, path: []const u8) []const u8 {
        for (self.links) |link| if (std.mem.eql(u8, link.name, name)) return link.path;
        return path;
    }
};

pub const Timed = struct {
    time_ms: u64,
    event: Event,

    pub fn jsonStringify(self: Timed, w: anytype) !void {
        try w.beginObject();
        try w.objectField("time_ms");
        try w.write(self.time_ms);
        try w.objectField("event");
        try w.write(@tagName(self.event));
        switch (self.event) {
            inline else => |payload| inline for (@typeInfo(@TypeOf(payload)).@"struct".field_names) |name| {
                const value = @field(payload, name);
                if (@typeInfo(@TypeOf(value)) != .optional or value != null) {
                    try w.objectField(name);
                    try w.write(value);
                }
            },
        }
        try w.endObject();
    }

    /// Returns null for an event that this version does not know.
    pub fn parse(a: std.mem.Allocator, json: []const u8) !?Timed {
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const head = try std.json.parseFromSliceLeaky(struct { time_ms: u64, event: []const u8 }, a, json, options);
        const info = @typeInfo(Event).@"union";
        inline for (info.field_names, info.field_types) |name, Payload| {
            if (std.mem.eql(u8, head.event, name))
                return .{ .time_ms = head.time_ms, .event = @unionInit(Event, name, try std.json.parseFromSliceLeaky(Payload, a, json, options)) };
        }
        return null;
    }
};

/// Where a build sends its events. Only one thread sends.
pub const Sink = struct {
    io: std.Io,
    start: std.Io.Timestamp,
    context: *anyopaque,
    send: *const fn (*anyopaque, Timed) std.Io.Writer.Error!void,

    pub fn emit(self: Sink, event: Event) !void {
        const elapsed = self.start.durationTo(.now(self.io, .awake)).toMilliseconds();
        try self.send(self.context, .{ .time_ms = @intCast(elapsed), .event = event });
    }
};

/// Replaces what is not UTF-8, as JSON has no place for it.
pub fn clean(a: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(text)});
}

/// A task's name for people. Cargo.roc adds `:chosen` to tell a step from the task
/// that picks it, which no line shows.
pub fn label(name: []const u8) []const u8 {
    const plain = std.mem.trimStart(u8, name, "/");
    return std.mem.cutSuffix(u8, plain, ":chosen") orelse plain;
}
