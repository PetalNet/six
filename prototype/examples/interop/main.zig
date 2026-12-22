const std = @import("std");

extern fn count_characters(bytes: [*]const u8, length: usize) usize;

pub fn main() void {
    const text = "built by Rust, called from Zig: \u{e9}";
    std.debug.print("{s} has {d} characters\n", .{ text, count_characters(text, text.len) });
}
