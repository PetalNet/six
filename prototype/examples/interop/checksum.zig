const std = @import("std");

export fn checksum(bytes: [*]const u8, length: usize) u32 {
    return std.hash.Crc32.hash(bytes[0..length]);
}
