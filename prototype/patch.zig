//! Applies a git-style unified diff, such as one `pnpm patch-commit` writes,
//! to an unpacked package tree. Hunks must match their context exactly but
//! may sit at another line, as with `patch`. Renames, copies and binary
//! patches are refused.
const std = @import("std");
const engine = @import("engine.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

const File = struct {
    old: ?Str,
    new: ?Str,
    executable: bool = false,
    hunks: std.ArrayList(Hunk) = .empty,
};
const Hunk = struct {
    start: usize,
    lines: std.ArrayList(Str) = .empty,
};

/// `a/index.js` as `index.js`; `/dev/null` as null.
fn side(a: Allocator, raw: Str, prefix: Str) !?Str {
    const path = std.mem.trimEnd(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '\t') orelse raw.len], "\r");
    if (std.mem.eql(u8, path, "/dev/null")) return null;
    if (!std.mem.startsWith(u8, path, prefix)) return error.InvalidPatch;
    const name = try a.dupe(u8, path[prefix.len..]);
    try engine.checkPath(name);
    return name;
}

fn parse(a: Allocator, text: Str) ![]File {
    var files: std.ArrayList(File) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var current: ?*File = null;
    var hunk: ?*Hunk = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            try files.append(a, .{ .old = null, .new = null });
            current = &files.items[files.items.len - 1];
            hunk = null;
            continue;
        }
        const file = current orelse continue;
        if (hunk) |h| {
            if (line.len > 0 and (line[0] == ' ' or line[0] == '-' or line[0] == '+' or line[0] == '\\')) {
                try h.lines.append(a, line);
                continue;
            }
            // A context line for an empty source line may lose its space.
            if (line.len == 0 and lines.peek() != null) {
                try h.lines.append(a, " ");
                continue;
            }
            hunk = null;
        }
        if (std.mem.startsWith(u8, line, "--- ")) {
            file.old = try side(a, line[4..], "a/");
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            file.new = try side(a, line[4..], "b/");
        } else if (std.mem.startsWith(u8, line, "new file mode ") or std.mem.startsWith(u8, line, "new mode ")) {
            file.executable = std.mem.endsWith(u8, line, "755");
        } else if (std.mem.startsWith(u8, line, "@@ -")) {
            const comma = std.mem.indexOfAnyPos(u8, line, 4, ", ") orelse return error.InvalidPatch;
            const start = try std.fmt.parseUnsigned(usize, line[4..comma], 10);
            try file.hunks.append(a, .{ .start = start });
            hunk = &file.hunks.items[file.hunks.items.len - 1];
        } else if (std.mem.startsWith(u8, line, "rename ") or std.mem.startsWith(u8, line, "copy ") or
            std.mem.startsWith(u8, line, "GIT binary patch") or std.mem.startsWith(u8, line, "Binary files "))
        {
            return error.UnsupportedPatch;
        }
    }
    return files.items;
}

fn matchAt(lines: []const Str, at: usize, want: []const Str) bool {
    if (at + want.len > lines.len) return false;
    for (want, lines[at..][0..want.len]) |w, l| if (!std.mem.eql(u8, w, l)) return false;
    return true;
}

/// Applies `text` to the tree at `root`. Returns the paths it made executable.
pub fn apply(io: std.Io, a: Allocator, root: std.Io.Dir, text: Str) ![]Str {
    var executables: std.ArrayList(Str) = .empty;
    for (try parse(a, text)) |file| {
        if (file.old == null and file.new == null) return error.InvalidPatch;
        if (file.old != null and file.new != null and !std.mem.eql(u8, file.old.?, file.new.?)) return error.UnsupportedPatch;
        var lines: std.ArrayList(Str) = .empty;
        var newline = true;
        if (file.old) |path| {
            const bytes = root.readFileAlloc(io, path, a, .limited(64 * 1024 * 1024)) catch return error.PatchTargetMissing;
            newline = bytes.len == 0 or bytes[bytes.len - 1] == '\n';
            var it = std.mem.splitScalar(u8, if (newline and bytes.len > 0) bytes[0 .. bytes.len - 1] else bytes, '\n');
            if (bytes.len > 0) while (it.next()) |line| try lines.append(a, line);
        }
        // Later hunks shift by the lines earlier ones added or removed.
        var shift: isize = 0;
        for (file.hunks.items) |hunk| {
            var old: std.ArrayList(Str) = .empty;
            var new: std.ArrayList(Str) = .empty;
            // "\ No newline at end of file" after a context or added line
            // means the patched file ends without one.
            var new_ends_bare = false;
            var last: u8 = ' ';
            for (hunk.lines.items) |line| switch (line[0]) {
                ' ' => {
                    try old.append(a, line[1..]);
                    try new.append(a, line[1..]);
                    last = ' ';
                },
                '-' => {
                    try old.append(a, line[1..]);
                    last = '-';
                },
                '+' => {
                    try new.append(a, line[1..]);
                    last = '+';
                },
                else => if (last != '-') {
                    new_ends_bare = true;
                },
            };
            const expected: usize = @intCast(@max(0, @as(isize, @intCast(hunk.start)) - @as(isize, @intFromBool(old.items.len > 0)) + shift));
            const at = for (0..lines.items.len + 1) |distance| {
                if (expected >= distance and matchAt(lines.items, expected - distance, old.items)) break expected - distance;
                if (matchAt(lines.items, expected + distance, old.items)) break expected + distance;
            } else return error.PatchDoesNotApply;
            if (at + old.items.len == lines.items.len) newline = !new_ends_bare;
            try lines.replaceRange(a, at, old.items.len, new.items);
            shift += @as(isize, @intCast(new.items.len)) - @as(isize, @intCast(old.items.len));
        }
        const path = file.new orelse {
            try root.deleteFile(io, file.old.?);
            continue;
        };
        var out: std.ArrayList(u8) = .empty;
        for (lines.items, 0..) |line, i| {
            try out.appendSlice(a, line);
            if (i + 1 < lines.items.len or newline) try out.append(a, '\n');
        }
        if (std.fs.path.dirname(path)) |parent| try root.createDirPath(io, parent);
        try root.writeFile(io, .{ .sub_path = path, .data = out.items, .flags = .{ .permissions = if (file.executable) .executable_file else .default_file } });
        if (file.executable) try executables.append(a, path);
    }
    return executables.items;
}
