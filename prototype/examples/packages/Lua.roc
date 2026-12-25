import pf.Build
import pf.Package
import pf.Zig

## The interpreter from https://github.com/lua/lua, which has no files for Six.
Lua := [].{
	interpreter : Package
	interpreter = Package.new({ name: "lua", version: "5.4.8", outputs: ["lua"], build: |_| Lua.program })

	program : Build(Build.Built)
	program = Build.targeted.and_then(|target| source.and_then(|built| compile(target, built)))
}

compile : Build.Target, Build.Built -> Build(Build.Built)
compile = |target, built| Zig.c_program({
	name: "//lua",
	group: "lua",
	files: ["lua/onelua.c"],
	inputs: [Build.artifact(built, "source", "lua")],
	flags: ["-DMAKE_LUA", "-lm"].concat(if (target == X64Linux or target == Arm64Linux) ["-DLUA_USE_POSIX"] else []),
	from: [url],
	output: "lua",
})

url = "https://codeload.github.com/lua/lua/tar.gz/6e22fedb74cf0c9b6656e9fce8b7331db847c605"

source = Build.fetch({ name: "//lua:source", group: "source", url, digest: Locked, unpack: TarGz({ strip: 1 }) })
