//! The files `npm pack` would include from a package directory, as
//! npm-packlist 5.1.3 picks them: pnpm 10 and 11 copy exactly these for a
//! `file:` directory dependency. It reproduces ignore-walk's per-directory
//! rule chain, where `.npmignore` replaces `.gitignore` in its directory and
//! every directory's rules see paths relative to it, and minimatch's
//! `matchBase`, `dot` and `nocase` matching with `*`, `?`, `**`, classes,
//! escapes and `{a,b}` braces. Extended globs and brace ranges are refused.
//! Symlinks are never followed or included.
const std = @import("std");
const Str = []const u8;
const Allocator = std.mem.Allocator;

const Segment = union(enum) { globstar, text: Str };
const Rule = struct {
    negate: bool,
    /// Brace-expanded alternatives, each split on `/`.
    set: []const []const Segment,
    /// npm-packlist's `@(readme|copying|license|licence){,.*[^~$]}`.
    must_have: bool = false,
};

const default_rules = [_]Str{
    ".npmignore",     ".gitignore",         "**/.git",            "**/.svn",         "**/.hg",
    "**/CVS",         "**/.git/**",         "**/.svn/**",         "**/.hg/**",       "**/CVS/**",
    "/.lock-wscript", "/.wafpickle-*",      "/build/config.gypi", "npm-debug.log",   "**/.npmrc",
    ".*.swp",         ".DS_Store",          "**/.DS_Store/**",    "._*",             "**/._*/**",
    "*.orig",         "/package-lock.json", "/yarn.lock",         "/pnpm-lock.yaml", "/archived-packages/**",
};
const must_have_pattern = "\x00must-have";

/// `^(readme|copying|license|licence)(\..*[^~$])?$`, ignoring case.
fn mustHave(name: Str) bool {
    for ([_]Str{ "readme", "copying", "license", "licence" }) |stem| {
        if (name.len < stem.len or !std.ascii.eqlIgnoreCase(name[0..stem.len], stem)) continue;
        const rest = name[stem.len..];
        if (rest.len == 0) return true;
        if (rest[0] == '.' and rest.len >= 2 and rest[rest.len - 1] != '~' and rest[rest.len - 1] != '$') return true;
    }
    return false;
}

fn parse(a: Allocator, raw: Str) !Rule {
    if (std.mem.eql(u8, raw, must_have_pattern)) return .{ .negate = false, .set = &.{}, .must_have = true };
    var bangs: usize = 0;
    while (bangs < raw.len and raw[bangs] == '!') bangs += 1;
    const pattern = raw[bangs..];
    var alternatives: std.ArrayList(Str) = .empty;
    try expand(a, pattern, &alternatives);
    var set: std.ArrayList([]const Segment) = .empty;
    for (alternatives.items) |alternative| {
        var segments: std.ArrayList(Segment) = .empty;
        // JavaScript's split(/\/+/): runs of slashes are one separator.
        var start: usize = 0;
        var i: usize = 0;
        while (i <= alternative.len) : (i += 1) {
            if (i < alternative.len and alternative[i] != '/') continue;
            const part = alternative[start..i];
            try segments.append(a, if (std.mem.eql(u8, part, "**")) .globstar else .{ .text = part });
            while (i + 1 < alternative.len and alternative[i + 1] == '/') i += 1;
            start = i + 1;
        }
        try set.append(a, segments.items);
    }
    return .{ .negate = bangs % 2 == 1, .set = set.items };
}

/// minimatch's brace expansion for `{a,b}` lists, which may nest.
fn expand(a: Allocator, pattern: Str, out: *std.ArrayList(Str)) !void {
    var depth: usize = 0;
    var open: ?usize = null;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) switch (pattern[i]) {
        '\\' => i += 1,
        '{' => {
            if (depth == 0) open = i;
            depth += 1;
        },
        '}' => if (depth > 0) {
            depth -= 1;
            if (depth > 0) continue;
            const body = pattern[open.? + 1 .. i];
            var parts: std.ArrayList(Str) = .empty;
            var level: usize = 0;
            var from: usize = 0;
            var j: usize = 0;
            while (j < body.len) : (j += 1) switch (body[j]) {
                '\\' => j += 1,
                '{' => level += 1,
                '}' => level -|= 1,
                ',' => if (level == 0) {
                    try parts.append(a, body[from..j]);
                    from = j + 1;
                },
                else => {},
            };
            if (parts.items.len == 0) {
                const items = try range(a, body) orelse continue; // `{x}` stays literal
                for (items) |item| try expand(a, try std.mem.concat(a, u8, &.{ pattern[0..open.?], item, pattern[i + 1 ..] }), out);
                return;
            }
            try parts.append(a, body[from..]);
            for (parts.items) |part| try expand(a, try std.mem.concat(a, u8, &.{ pattern[0..open.?], part, pattern[i + 1 ..] }), out);
            return;
        },
        else => {},
    };
    try out.append(a, pattern);
}

/// brace-expansion's sequences: `{1..3}`, `{01..10..3}` and `{a..e..2}`,
/// counting down when the end comes first.
fn range(a: Allocator, body: Str) !?[]const Str {
    var bounds = std.mem.splitSequence(u8, body, "..");
    const first = bounds.next().?;
    const last = bounds.next() orelse return null;
    const by = bounds.next();
    if (bounds.next() != null) return null;
    const step: u64 = if (by) |text| @abs(std.fmt.parseInt(i64, text, 10) catch return null) else 1;
    var items: std.ArrayList(Str) = .empty;
    if (std.fmt.parseInt(i64, first, 10)) |x| {
        const y = std.fmt.parseInt(i64, last, 10) catch return null;
        const padded = for ([_]Str{ first, last }) |bound| {
            const digits = if (bound.len > 0 and bound[0] == '-') bound[1..] else bound;
            if (digits.len > 1 and digits[0] == '0') break true;
        } else false;
        const width = if (padded) @max(first.len, last.len) else 0;
        var at = x;
        while (if (x <= y) at <= y else at >= y) : (at = if (x <= y) at + @as(i64, @intCast(@max(step, 1))) else at - @as(i64, @intCast(@max(step, 1)))) {
            const digits = try std.fmt.allocPrint(a, "{d}", .{@abs(at)});
            const sign: Str = if (at < 0) "-" else "";
            const zeros = try a.alloc(u8, width -| (digits.len + sign.len));
            @memset(zeros, '0');
            try items.append(a, try std.mem.concat(a, u8, &.{ sign, zeros, digits }));
        }
    } else |_| {
        if (first.len != 1 or last.len != 1) return null;
        const x = first[0];
        const y = last[0];
        var at: i32 = x;
        const delta: i32 = @intCast(@max(step, 1));
        while (if (x <= y) at <= y else at >= y) : (at = if (x <= y) at + delta else at - delta) {
            const c: u8 = @intCast(at);
            // A backslash in an alphabetic range stays escaped.
            try items.append(a, if (c == '\\') "\\\\" else try a.dupe(u8, &.{c}));
        }
    }
    return items.items;
}

fn magic(segment: Str) bool {
    return std.mem.indexOfAny(u8, segment, "*?[\\") != null or
        std.mem.indexOf(u8, segment, "@(") != null or std.mem.indexOf(u8, segment, "+(") != null or std.mem.indexOf(u8, segment, "!(") != null;
}

/// The extended glob `@(a|b)`, `?(…)`, `*(…)`, `+(…)` or `!(…)` that starts
/// `pattern`: its kind, its alternatives, and the pattern after it.
fn extglob(a: Allocator, pattern: Str) ?struct { u8, []const Str, Str } {
    if (pattern.len < 2 or std.mem.indexOfScalar(u8, "@?*+!", pattern[0]) == null or pattern[1] != '(') return null;
    var alternatives: std.ArrayList(Str) = .empty;
    var depth: usize = 0;
    var from: usize = 2;
    var i: usize = 2;
    while (i < pattern.len) : (i += 1) switch (pattern[i]) {
        '\\' => i += 1,
        '(' => depth += 1,
        '|' => if (depth == 0) {
            alternatives.append(a, pattern[from..i]) catch return null;
            from = i + 1;
        },
        ')' => if (depth == 0) {
            alternatives.append(a, pattern[from..i]) catch return null;
            return .{ pattern[0], alternatives.items, pattern[i + 1 ..] };
        } else {
            depth -= 1;
        },
        else => {},
    };
    return null;
}

/// Whether one of `alternatives` matches `name[0..k]` and `rest` the remainder.
fn oneThen(alternatives: []const Str, rest: Str, name: Str, nocase: bool, from: usize) bool {
    var k = from;
    while (k <= name.len) : (k += 1) for (alternatives) |alternative| {
        if (segmentMatch(alternative, name[0..k], nocase) and segmentMatch(rest, name[k..], nocase)) return true;
    };
    return false;
}

/// `+(…)`: one or more alternatives in a row, then `rest`.
fn repeated(alternatives: []const Str, rest: Str, name: Str, nocase: bool) bool {
    var k: usize = 1;
    while (k <= name.len) : (k += 1) for (alternatives) |alternative| {
        if (!segmentMatch(alternative, name[0..k], nocase)) continue;
        if (segmentMatch(rest, name[k..], nocase) or repeated(alternatives, rest, name[k..], nocase)) return true;
    };
    return false;
}

/// One path segment against a glob segment: `*`, `?`, `[...]` and `\` escapes.
fn segmentMatch(pattern: Str, name: Str, nocase: bool) bool {
    if (pattern.len == 0) return name.len == 0;
    var buffer: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    if (extglob(fixed.allocator(), pattern)) |found| {
        const kind, const alternatives, const rest = found;
        return switch (kind) {
            '@' => oneThen(alternatives, rest, name, nocase, 0),
            '?' => segmentMatch(rest, name, nocase) or oneThen(alternatives, rest, name, nocase, 0),
            '+' => repeated(alternatives, rest, name, nocase),
            '*' => segmentMatch(rest, name, nocase) or repeated(alternatives, rest, name, nocase),
            // Like minimatch's lookahead: no alternative followed by `rest`
            // may match here, and some tail must match `rest`.
            else => !oneThen(alternatives, rest, name, nocase, 0) and for (0..name.len + 1) |q| {
                if (segmentMatch(rest, name[q..], nocase)) break true;
            } else false,
        };
    }
    switch (pattern[0]) {
        '*' => {
            var i: usize = 0;
            while (i <= name.len) : (i += 1) if (segmentMatch(pattern[1..], name[i..], nocase)) return true;
            return false;
        },
        '?' => return name.len > 0 and segmentMatch(pattern[1..], name[1..], nocase),
        '[' => if (classEnd(pattern)) |end| {
            if (name.len == 0) return false;
            const negated = end > 1 and (pattern[1] == '!' or pattern[1] == '^');
            var hit = false;
            var i: usize = if (negated) 2 else 1;
            while (i < end) {
                var low = pattern[i];
                if (low == '\\' and i + 1 < end) {
                    i += 1;
                    low = pattern[i];
                }
                var high = low;
                if (i + 2 < end and pattern[i + 1] == '-') {
                    high = pattern[i + 2];
                    i += 2;
                }
                i += 1;
                const c = name[0];
                if (c >= low and c <= high) hit = true;
                if (nocase and std.ascii.toLower(c) >= std.ascii.toLower(low) and std.ascii.toLower(c) <= std.ascii.toLower(high)) hit = true;
            }
            return hit != negated and segmentMatch(pattern[end + 1 ..], name[1..], nocase);
        },
        '\\' => if (pattern.len > 1) return name.len > 0 and same(pattern[1], name[0], nocase) and segmentMatch(pattern[2..], name[1..], nocase),
        else => {},
    }
    return name.len > 0 and same(pattern[0], name[0], nocase) and segmentMatch(pattern[1..], name[1..], nocase);
}

/// The index of a class's closing `]`, or null when `[` is literal.
fn classEnd(pattern: Str) ?usize {
    var i: usize = 1;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) i += 1;
    if (i < pattern.len and pattern[i] == ']') i += 1;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\') {
            i += 1;
            continue;
        }
        if (pattern[i] == '[' and i + 1 < pattern.len and pattern[i + 1] == ':') return null;
        if (pattern[i] == ']') return i;
    }
    return null;
}

fn same(p: u8, c: u8, nocase: bool) bool {
    return if (nocase) std.ascii.toLower(p) == std.ascii.toLower(c) else p == c;
}

const Mode = struct {
    match_base: bool,
    literal_nocase: bool,
    /// Whether a glob segment such as `*` or `!(x)` matches an empty one, as
    /// in `src/`. JavaScript's minimatch never lets it; pnpm 12's port does.
    empty_magic: bool = false,
};

/// minimatch's `match` with `flipNegate`: whether the pattern itself matches.
fn match(a: Allocator, rule: Rule, path: Str, partial: bool, mode: Mode) bool {
    if (partial and std.mem.eql(u8, path, "/")) return true;
    var file: std.ArrayList(Str) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= path.len) : (i += 1) {
        if (i < path.len and path[i] != '/') continue;
        file.append(a, path[start..i]) catch return false;
        while (i + 1 < path.len and path[i + 1] == '/') i += 1;
        start = i + 1;
    }
    var filename: Str = "";
    var k = file.items.len;
    while (k > 0) : (k -= 1) if (file.items[k - 1].len > 0) {
        filename = file.items[k - 1];
        break;
    };
    if (rule.must_have) return mustHave(filename) and (mode.match_base or file.items.len == 1);
    for (rule.set) |segments| {
        const subject: []const Str = if (mode.match_base and segments.len == 1) &.{filename} else file.items;
        if (matchOne(subject, segments, partial, mode)) return true;
    }
    return false;
}

fn matchOne(file: []const Str, pattern: []const Segment, partial: bool, mode: Mode) bool {
    var fi: usize = 0;
    var pi: usize = 0;
    while (fi < file.len and pi < pattern.len) : ({
        fi += 1;
        pi += 1;
    }) switch (pattern[pi]) {
        .globstar => {
            if (pi + 1 == pattern.len) {
                for (file[fi..]) |f| if (std.mem.eql(u8, f, ".") or std.mem.eql(u8, f, "..")) return false;
                return true;
            }
            var fr = fi;
            while (fr < file.len) : (fr += 1) {
                if (matchOne(file[fr..], pattern[pi + 1 ..], partial, mode)) return true;
                if (std.mem.eql(u8, file[fr], ".") or std.mem.eql(u8, file[fr], "..")) break;
            }
            return partial and fr == file.len;
        },
        .text => |p| {
            const f = file[fi];
            const hit = if (magic(p))
                (f.len > 0 or mode.empty_magic) and !std.mem.eql(u8, f, ".") and !std.mem.eql(u8, f, "..") and segmentMatch(p, f, true)
            else if (mode.literal_nocase) std.ascii.eqlIgnoreCase(p, f) else std.mem.eql(u8, p, f);
            if (!hit) return false;
        },
    };
    if (fi == file.len and pi == pattern.len) return true;
    if (fi == file.len) return partial;
    return fi == file.len - 1 and file[fi].len == 0;
}

const ignore_rules = Mode{ .match_base = true, .literal_nocase = true };

const Walker = struct {
    parent: ?*const Walker,
    basename: Str,
    host: Str,
    rel: Str,
    project: bool,
    /// ignore-walk's rule files in order: npm-packlist's defaults,
    /// package.json's `files`, `.npmignore`, `.gitignore`, and the files a
    /// package always keeps.
    rules: [5][]const Rule = .{ &.{}, &.{}, &.{}, &.{}, &.{} },
    has_npmignore: bool = false,

    fn filterEntry(w: *const Walker, a: Allocator, entry: Str, partial: bool) bool {
        if (w.project) {
            if (std.mem.eql(u8, entry, "node_modules") or std.mem.startsWith(u8, entry, "node_modules/")) return false;
            if (std.mem.eql(u8, entry, "package.json")) return true;
        }
        if (mustHave(entry)) return true;
        if (w.project and std.mem.eql(u8, entry, "npm-shrinkwrap.json")) return true;
        if (w.project and std.mem.eql(u8, entry, "package-lock.json")) return false;
        var included = true;
        if (w.parent) |parent| included = parent.filterEntry(a, std.fmt.allocPrint(a, "{s}/{s}", .{ w.basename, entry }) catch return false, partial);
        for (w.rules, 0..) |rules, slot| {
            // A directory's .npmignore replaces its .gitignore.
            if (slot == 3 and w.has_npmignore) continue;
            for (rules) |rule| {
                if (rule.negate == included) continue;
                const slashed = std.fmt.allocPrint(a, "/{s}", .{entry}) catch return false;
                const hit = match(a, rule, slashed, false, ignore_rules) or match(a, rule, entry, false, ignore_rules) or
                    (partial and (match(a, rule, std.fmt.allocPrint(a, "/{s}/", .{entry}) catch return false, false, ignore_rules) or
                        match(a, rule, std.fmt.allocPrint(a, "{s}/", .{entry}) catch return false, false, ignore_rules))) or
                    (partial and rule.negate and (match(a, rule, slashed, true, ignore_rules) or match(a, rule, entry, true, ignore_rules)));
                if (hit) included = rule.negate;
            }
        }
        return included;
    }
};

fn ignoreFile(a: Allocator, text: Str) ![]const Rule {
    var rules: std.ArrayList(Rule) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, std.mem.trimEnd(u8, raw, "\r"), " \t\x0b\x0c");
        if (line.len == 0 or line[0] == '#') continue;
        try rules.append(a, try parse(a, line));
    }
    return rules.items;
}

fn rulesOf(a: Allocator, patterns: []const Str) ![]const Rule {
    const rules = try a.alloc(Rule, patterns.len);
    for (patterns, rules) |pattern, *rule| rule.* = try parse(a, pattern);
    return rules;
}

const Manifest = struct {
    files: ?[]const Str = null,
    main: ?Str = null,
    browser: ?Str = null,
    bin: ?[]const Str = null,
    /// The `bin` paths as written, which npm-packlist 10 keeps.
    bin_raw: []const Str = &.{},
    /// `bundleDependencies` names, which npm-packlist packs from the
    /// package's own `node_modules`.
    bundled: []const Str = &.{},
};

/// npm-packlist's manifest: `files` when it is a list of strings, and the
/// `main`, `browser` and `bin` paths it always keeps.
fn readManifest(a: Allocator, json: Str) !Manifest {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (value != .object) return .{};
    const obj = value.object;
    var out: Manifest = .{};
    if (obj.get("files")) |listed| if (listed == .array) {
        var list: std.ArrayList(Str) = .empty;
        for (listed.array.items) |item| if (item == .string) try list.append(a, item.string);
        out.files = list.items;
    };
    if (obj.get("main")) |v| if (v == .string) {
        out.main = v.string;
    };
    if (obj.get("browser")) |v| if (v == .string) {
        out.browser = v.string;
    };
    var bins: std.ArrayList(Str) = .empty;
    if (obj.get("bin")) |bin| switch (bin) {
        .string => |file| try bins.append(a, file),
        .object => |map| for (map.values()) |file| if (file == .string) try bins.append(a, file.string),
        else => {},
    };
    out.bin_raw = try a.dupe(Str, bins.items);
    // npm-normalize-package-bin keeps each path inside the package.
    for (bins.items) |*file| file.* = try normalizeBin(a, file.*);
    out.bin = bins.items;
    var bundled: std.ArrayList(Str) = .empty;
    for ([_]Str{ "bundleDependencies", "bundledDependencies" }) |key| if (obj.get(key)) |v| switch (v) {
        .bool => |all| if (all) if (obj.get("dependencies")) |deps| if (deps == .object) try bundled.appendSlice(a, deps.object.keys()),
        .array => |names| for (names.items) |name| if (name == .string) try bundled.append(a, name.string),
        else => {},
    };
    out.bundled = bundled.items;
    return out;
}

fn normalizeBin(a: Allocator, file: Str) !Str {
    var parts: std.ArrayList(Str) = .empty;
    var it = std.mem.tokenizeAny(u8, file, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(a, part);
    }
    return std.mem.join(a, "/", parts.items);
}

const Entry = struct { rel: Str, kind: std.Io.File.Kind };

/// Every path under `host` that glob 8 can reach (it does not descend into
/// symlinks), skipping directories `pattern` cannot match inside.
fn globFiles(io: std.Io, a: Allocator, host: Str, rule: Rule, out: *std.ArrayList(Str)) !void {
    if (rule.must_have) {
        var dir = try std.Io.Dir.cwd().openDir(io, host, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| if (mustHave(entry.name)) try out.append(a, try a.dupe(u8, entry.name));
        return;
    }
    const glob = Mode{ .match_base = false, .literal_nocase = false };
    var stack: std.ArrayList(Str) = .empty;
    try stack.append(a, "");
    while (stack.pop()) |prefix| {
        var dir = try std.Io.Dir.cwd().openDir(io, if (prefix.len == 0) host else try std.fs.path.join(a, &.{ host, prefix }), .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const rel = if (prefix.len == 0) try a.dupe(u8, entry.name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, entry.name });
            const is_dir = entry.kind == .directory;
            if (match(a, rule, rel, false, glob) or (is_dir and match(a, rule, try std.fmt.allocPrint(a, "{s}/", .{rel}), false, glob))) try out.append(a, rel);
            if (is_dir and match(a, rule, rel, true, glob)) try stack.append(a, rel);
        }
    }
}

/// Which npm-packlist's rules pick the files: pnpm 10 bundles 5.1.3, pnpm 11
/// bundles 10.0.4, and pnpm 12 ports 10.0.4 with its own glob matching.
pub const Rules = enum { npm_packlist_5, npm_packlist_10, pnpm_12 };

/// The files npm-packlist would pack from `host`, relative to it with `/`.
pub fn files(io: std.Io, a: Allocator, host: Str, rules: Rules) ![]Str {
    // Bundled packages come from a local install inside the package, so a
    // fresh checkout has none and packs as if it bundled nothing.
    const manifest = try readManifest(a, try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ host, "package.json" }), a, .limited(1024 * 1024)));
    for (manifest.bundled) |name| {
        if (std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ host, "node_modules", name }), .{})) |_| return error.UnsupportedBundledDependencies else |_| {}
    }
    return switch (rules) {
        .npm_packlist_5 => files5(io, a, host),
        .npm_packlist_10 => files10(io, a, host, false),
        .pnpm_12 => files10(io, a, host, true),
    };
}

fn files5(io: std.Io, a: Allocator, host: Str) ![]Str {
    const cwd = std.Io.Dir.cwd();
    const manifest = try readManifest(a, try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ host, "package.json" }), a, .limited(1024 * 1024)));
    var must: std.ArrayList(Str) = .empty;
    if (manifest.browser) |file| try must.append(a, try std.fmt.allocPrint(a, "/{s}", .{stripDotSlash(file)}));
    if (manifest.main) |file| try must.append(a, try std.fmt.allocPrint(a, "/{s}", .{stripDotSlash(file)}));
    for (manifest.bin orelse &.{}) |file| try must.append(a, try std.fmt.allocPrint(a, "/{s}", .{file}));
    try must.appendSlice(a, &.{ "/package.json", "/npm-shrinkwrap.json", "!/package-lock.json", must_have_pattern });

    var root = Walker{ .parent = null, .basename = std.fs.path.basename(host), .host = host, .rel = "", .project = true };
    root.rules[0] = try rulesOf(a, &default_rules);
    var result: std.StringArrayHashMapUnmanaged(void) = .empty;
    var entries: ?[]const Str = null;
    if (manifest.files) |listed| {
        // The `files` globs, in order, replace the root's directory listing.
        var patterns: std.ArrayList(Str) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for ([_][]const Str{ listed, must.items }) |group| for (group) |p| if (!(try seen.getOrPut(a, p)).found_existing) try patterns.append(a, p);
        var set: std.StringArrayHashMapUnmanaged(void) = .empty;
        var negates: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (patterns.items) |raw| {
            var bangs: usize = 0;
            while (bangs < raw.len and raw[bangs] == '!') bangs += 1;
            var pattern = raw[bangs..];
            if (std.mem.startsWith(u8, pattern, ".")) pattern = if (pattern.len > 1 and pattern[1] == '/') pattern[1..] else pattern;
            pattern = std.mem.trimStart(u8, pattern, "/");
            if (pattern.len == 0) continue;
            var found: std.ArrayList(Str) = .empty;
            try globFiles(io, a, host, try parse(a, pattern), &found);
            for (found.items) |f| {
                if (bangs % 2 == 1) {
                    _ = set.orderedRemove(f);
                    try negates.put(a, f, {});
                } else {
                    try set.put(a, f, {});
                    _ = negates.orderedRemove(f);
                }
            }
        }
        var rules: std.ArrayList(Str) = .empty;
        for (set.keys()) |f| try rules.append(a, try std.fmt.allocPrint(a, "!{s}", .{f}));
        for (negates.keys()) |f| try rules.append(a, try std.fmt.allocPrint(a, "!!{s}", .{f}));
        root.rules[1] = try rulesOf(a, rules.items);
        entries = set.keys();
    } else {
        var rules: std.ArrayList(Str) = .empty;
        for (must.items) |p| try rules.append(a, if (std.mem.eql(u8, p, must_have_pattern)) p else try std.fmt.allocPrint(a, "!{s}", .{p}));
        root.rules[4] = try rulesOf(a, rules.items);
        // The must-have pattern re-includes like a negation.
        for (@constCast(root.rules[4])) |*rule| if (rule.must_have) {
            rule.negate = true;
        };
    }
    try walk(io, a, &root, entries, &result);
    return result.keys();
}

fn walk(io: std.Io, a: Allocator, w: *Walker, listed: ?[]const Str, result: *std.StringArrayHashMapUnmanaged(void)) !void {
    const cwd = std.Io.Dir.cwd();
    var names: std.ArrayList(Str) = .empty;
    if (listed) |l| try names.appendSlice(a, l) else {
        var dir = try cwd.openDir(io, w.host, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (w.project and (std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, "node_modules"))) continue;
            try names.append(a, try a.dupe(u8, entry.name));
        }
    }
    // Ignore files among this directory's entries add their rules first.
    for (names.items) |name| {
        const slot: usize = if (std.mem.eql(u8, name, ".npmignore")) 2 else if (std.mem.eql(u8, name, ".gitignore")) 3 else continue;
        const text = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ w.host, name }), a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.IsDir => continue,
            else => return err,
        };
        w.rules[slot] = try ignoreFile(a, text);
        if (slot == 2) w.has_npmignore = true;
    }
    for (names.items) |name| {
        const pass_file = w.filterEntry(a, name, false);
        const pass_dir = w.filterEntry(a, name, true);
        if (!pass_file and !pass_dir) continue;
        if (std.mem.indexOfScalar(u8, name, '*') != null) continue;
        const host = try std.fs.path.join(a, &.{ w.host, name });
        const stat = cwd.statFile(io, host, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const rel = if (w.rel.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ w.rel, name });
        switch (stat.kind) {
            .sym_link => {},
            .directory => if (pass_dir) {
                var child = Walker{ .parent = w, .basename = std.fs.path.basename(name), .host = host, .rel = rel, .project = false };
                try walk(io, a, &child, null, result);
            },
            else => if (pass_file) try result.put(a, rel, {}),
        }
    }
}

const defaults_10 = [_]Str{
    ".npmignore",     ".gitignore",            "**/.git",            "**/.svn",       "**/.hg",
    "**/CVS",         "**/.git/**",            "**/.svn/**",         "**/.hg/**",     "**/CVS/**",
    "/.lock-wscript", "/.wafpickle-*",         "/build/config.gypi", "npm-debug.log", "**/.npmrc",
    ".*.swp",         ".DS_Store",             "**/.DS_Store/**",    "._*",           "**/._*/**",
    "*.orig",         "/archived-packages/**",
};

/// npm-packlist 10's walker over one directory, on ignore-walk 8: rule
/// files in the order defaults, package.json's `files`, `.npmignore`,
/// `.gitignore`, then the strict rules no other file can override.
const Walker10 = struct {
    parent: ?*const Walker10,
    basename: Str,
    host: Str,
    rel: Str,
    /// Whether this directory matched a rule exactly, so a parent's
    /// exclusion does not decide for its entries.
    exact: bool,
    /// Files `files` names directly inside this directory.
    required: []const Str,
    rules: [5]?[]const Rule = .{ null, null, null, null, null },
    empty_magic: bool,

    fn filterEntry(w: *const Walker10, a: Allocator, entry: Str, partial: bool, base: ?Str) bool {
        var included = true;
        if (w.parent) |parent| {
            included = parent.filterEntry(a, std.fmt.allocPrint(a, "{s}/{s}", .{ w.basename, entry }) catch return false, partial, base orelse entry);
            if (!included and !w.exact) return false;
        }
        for (w.rules) |maybe| for (maybe orelse continue) |rule| {
            if (rule.negate == included) continue;
            // A one-segment rule also matches a directory by its basename.
            const relative = base != null and for (rule.set) |segments| {
                const last_empty = segments.len > 0 and segments[segments.len - 1] == .text and segments[segments.len - 1].text.len == 0;
                if (segments.len <= @as(usize, if (last_empty) 2 else 1)) break true;
            } else false;
            const mode = Mode{ .match_base = true, .literal_nocase = true, .empty_magic = w.empty_magic };
            const m = struct {
                fn one(al: Allocator, md: Mode, r: Rule, comptime fmt: Str, name: Str, p: bool) bool {
                    return match(al, r, std.fmt.allocPrint(al, fmt, .{name}) catch return false, p, md);
                }
            }.one;
            const hit = m(a, mode, rule, "/{s}", entry, false) or m(a, mode, rule, "{s}", entry, false) or partial and
                (m(a, mode, rule, "/{s}/", entry, false) or m(a, mode, rule, "{s}/", entry, false) or
                    rule.negate and (m(a, mode, rule, "/{s}", entry, true) or m(a, mode, rule, "{s}", entry, true)) or
                    relative and (m(a, mode, rule, "/{s}/", base.?, false) or m(a, mode, rule, "{s}/", base.?, false) or
                        rule.negate and (m(a, mode, rule, "/{s}", base.?, true) or m(a, mode, rule, "{s}", base.?, true))));
            if (hit) included = rule.negate;
        };
        return included;
    }
};

fn rulesFromText(a: Allocator, patterns: []const Str) ![]const Rule {
    var rules: std.ArrayList(Rule) = .empty;
    for (patterns) |p| {
        const line = std.mem.trim(u8, p, " \t\r\x0b\x0c");
        if (line.len == 0 or line[0] == '#') continue;
        try rules.append(a, try parse(a, line));
    }
    return rules.items;
}

fn stripDotSlash(path: Str) Str {
    return if (std.mem.startsWith(u8, path, "./") or std.mem.startsWith(u8, path, ".\\")) path[2..] else path;
}

/// npm-packlist 10.0.4 as pnpm 11 runs it on a `file:` directory.
fn files10(io: std.Io, a: Allocator, host: Str, empty_magic: bool) ![]Str {
    const cwd = std.Io.Dir.cwd();
    const manifest = try readManifest(a, try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ host, "package.json" }), a, .limited(1024 * 1024)));
    var root = Walker10{ .parent = null, .basename = std.fs.path.basename(host), .host = host, .rel = "", .exact = false, .required = &.{}, .empty_magic = empty_magic };
    // processPackage: `files` entries that are files become strict rules,
    // directories include their contents, and anything else is a pattern.
    var strict: std.ArrayList(Str) = .empty;
    var required: std.ArrayList(Str) = .empty;
    if (manifest.files) |listed| {
        var ignores: std.ArrayList(Str) = .empty;
        try ignores.append(a, "*");
        for (listed) |raw| {
            var file = raw;
            if (std.mem.startsWith(u8, file, "./")) file = file[1..];
            if (std.mem.endsWith(u8, file, "/*")) file = try std.mem.concat(a, u8, &.{ file, "*" });
            const inverse = try std.mem.concat(a, u8, &.{ "!", file });
            const target = try std.fs.path.join(a, &.{ host, std.mem.trimStart(u8, file, "!") });
            const stat = cwd.statFile(io, target, .{ .follow_symlinks = false }) catch {
                try ignores.append(a, inverse);
                continue;
            };
            if (std.mem.endsWith(u8, file, "/") and stat.kind != .directory) {
                try ignores.append(a, inverse);
            } else switch (stat.kind) {
                .file => {
                    try strict.insert(a, 0, inverse);
                    try required.append(a, std.mem.trimStart(u8, file, "/"));
                },
                .directory => try ignores.appendSlice(a, &.{ inverse, try std.mem.concat(a, u8, &.{ inverse, "/**" }) }),
                // pnpm also keeps a symlink that `files` names.
                .sym_link => if (file[0] != '!') {
                    try strict.insert(a, 0, inverse);
                    try required.append(a, std.mem.trimStart(u8, file, "/"));
                },
                else => {},
            }
        }
        root.rules[1] = try rulesFromText(a, ignores.items);
    }
    try strict.appendSlice(a, &.{
        "/.git",               "!/package.json",  "!/readme{,.*[^~$]}", "!/copying{,.*[^~$]}", "!/license{,.*[^~$]}",
        "!/licence{,.*[^~$]}", "/.git",           "/node_modules",      ".npmrc",              "/package-lock.json",
        "/yarn.lock",          "/pnpm-lock.yaml", "/bun.lockb",
    });
    if (manifest.browser) |file| try strict.append(a, try std.mem.concat(a, u8, &.{ "!/", stripDotSlash(file) }));
    if (manifest.main) |file| try strict.append(a, try std.mem.concat(a, u8, &.{ "!/", stripDotSlash(file) }));
    for (manifest.bin_raw) |file| try strict.append(a, try std.mem.concat(a, u8, &.{ "!/", stripDotSlash(file) }));
    try strict.appendSlice(a, &.{ "!/package.yaml", "!/package.json5" });
    root.rules[4] = try rulesFromText(a, strict.items);
    root.required = required.items;
    var result: std.StringArrayHashMapUnmanaged(void) = .empty;
    try walk10(io, a, &root, &result);
    return result.keys();
}

fn walk10(io: std.Io, a: Allocator, w: *Walker10, result: *std.StringArrayHashMapUnmanaged(void)) !void {
    const cwd = std.Io.Dir.cwd();
    var names: std.ArrayList(Str) = .empty;
    {
        var dir = try cwd.openDir(io, w.host, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| try names.append(a, try a.dupe(u8, entry.name));
    }
    w.rules[0] = try rulesFromText(a, &defaults_10);
    if (w.parent != null) {
        var strict: std.ArrayList(Str) = .empty;
        try strict.append(a, "/.git");
        for (w.required) |file| try strict.append(a, try std.mem.concat(a, u8, &.{ "!", file }));
        w.rules[4] = try rulesFromText(a, strict.items);
    }
    for (names.items) |name| {
        const slot: usize = if (std.mem.eql(u8, name, ".npmignore")) 2 else if (std.mem.eql(u8, name, ".gitignore")) 3 else continue;
        const text = cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ w.host, name }), a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.IsDir => continue,
            else => return err,
        };
        w.rules[slot] = try ignoreFile(a, text);
    }
    // package.json's `files` replaces the ignore files; .npmignore replaces .gitignore.
    if (w.rules[1] != null) {
        w.rules[2] = null;
        w.rules[3] = null;
    } else if (w.rules[2] != null) w.rules[3] = null;
    for (names.items) |name| {
        const pass_file = w.filterEntry(a, name, false, null);
        const pass_dir = w.filterEntry(a, name, true, null);
        if (!pass_file and !pass_dir) continue;
        if (std.mem.indexOfScalar(u8, name, '*') != null) continue;
        const host = try std.fs.path.join(a, &.{ w.host, name });
        const stat = cwd.statFile(io, host, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const rel = if (w.rel.len == 0) name else try std.fmt.allocPrint(a, "{s}/{s}", .{ w.rel, name });
        switch (stat.kind) {
            .directory => if (pass_dir) {
                var required: std.ArrayList(Str) = .empty;
                for (w.required) |file| if (std.mem.eql(u8, std.fs.path.dirnamePosix(file) orelse "", name)) try required.append(a, std.fs.path.basenamePosix(file));
                const exact = pass_file or w.filterEntry(a, try std.mem.concat(a, u8, &.{ name, "/" }), false, null);
                var child = Walker10{ .parent = w, .basename = name, .host = host, .rel = rel, .exact = exact, .required = required.items, .empty_magic = w.empty_magic };
                try walk10(io, a, &child, result);
            },
            .file, .sym_link => if (pass_file) try result.put(a, rel, {}),
            else => {},
        }
    }
}
