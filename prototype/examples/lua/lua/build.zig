//! Builds upstream Lua's library, headers and interpreter into the install prefix.
const std = @import("std");

const core = [_][]const u8{
    "lapi.c",     "lcode.c",    "lctype.c",   "ldebug.c",  "ldo.c",      "ldump.c",   "lfunc.c",
    "lgc.c",      "llex.c",     "lmem.c",     "lobject.c", "lopcodes.c", "lparser.c", "lstate.c",
    "lstring.c",  "ltable.c",   "ltm.c",      "lundump.c", "lvm.c",      "lzio.c",    "lauxlib.c",
    "lbaselib.c", "lcorolib.c", "ldblib.c",   "liolib.c",  "lmathlib.c", "loadlib.c", "loslib.c",
    "lstrlib.c",  "ltablib.c",  "lutf8lib.c", "linit.c",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const src = b.path("upstream/src");
    const lib = b.addLibrary(.{
        .name = "lua",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    lib.root_module.addCSourceFiles(.{ .root = src, .files = &core, .flags = &.{"-std=gnu99"} });
    for ([_][]const u8{ "lua.h", "luaconf.h", "lualib.h", "lauxlib.h", "lua.hpp" }) |header| {
        lib.installHeader(src.path(b, header), header);
    }
    b.installArtifact(lib);

    const exe = b.addExecutable(.{
        .name = "lua",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    exe.root_module.addCSourceFiles(.{ .root = src, .files = &.{"lua.c"}, .flags = &.{"-std=gnu99"} });
    exe.root_module.linkLibrary(lib);
    b.installArtifact(exe);
}
