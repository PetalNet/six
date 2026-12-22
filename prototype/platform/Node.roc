import Build
import NodeReleases

## Toolchains with an official Node release, a C library and busybox's `sh`.
Node := [].{

	## The C library that Node runs on. Some native packages, such as
	## `@duckdb/node-api` 1.x, only have builds for glibc.
	Libc : [Musl, Glibc]

	## The release that a file such as `.nvmrc` or `.node-version` names, or
	## that a pnpm-lock.yaml pins for `devEngines.runtime`.
	file : Str, Libc -> Build(Str)
	file = |path, libc| Build.read_source(path, |text| named(path, text)).and_then(|version| release(version, libc))

	## A release by its version, such as `25.2.1`. `25` or `25.2` means the
	## newest one that this copy of Six knows.
	release : Str, Libc -> Build(Str)
	release = |version, libc| match find(version) {
		Err(message) => Build.fail(message)
		Ok({ found, sums }) => for_cpu(|arm| toolchain(found, sums, libc, arm))
	}

	## A toolchain of your own with glibc and busybox, given the lines of its
	## lock for each CPU. An empty one means that there is no build for it.
	glibc : { x64 : Str, arm64 : Str } -> Build(Str)
	glibc = |{ x64, arm64 }| for_cpu(
		|arm| if ((if (arm) arm64 else x64) == "") Err("the plan's toolchain has no build for ${if (arm) "ARM64" else "x86-64"}") else Ok(if (arm) "${glibc_arm64}${arm64}" else "${glibc_x64}${x64}"),
	)
}

for_cpu : (Bool -> Try(Str, Str)) -> Build(Str)
for_cpu = |choose| Build.task("//node:cpu", "internal", probe).and_then(
	|built| Build.read(built, "env", |text| choose(text.contains(".target = \"aarch64"))),
)

named : Str, Str -> Try(Str, Str)
named = |path, text| if !path.ends_with("pnpm-lock.yaml") {
	Ok(text.trim())
} else {
	match text.split_first("\n  node@runtime:") {
		Ok({ after, .. }) => Ok(after.split_on(":").first() ?? "")
		Err(_) => Err("${path} pins no Node. Set `devEngines.runtime` in package.json with `onFail` as `download`, or name a release in the plan.")
	}
}

# Zig comes with Six, so asking it for the host's CPU downloads nothing.
probe = Capture({
	toolchain: "bootstrap.lock",
	argv: ["/zig", "env"],
	env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
	inputs: [],
	output: "env",
})

find : Str -> Try({ found : Str, sums : List(Str) }, Str)
find = |wanted| {
	version = wanted.drop_prefix("v")
	partial = version != "" and version.split_on(".").len() < 3
	rows = NodeReleases.table.split_on("\n").keep_if(|row| row.starts_with("${version} ") or (partial and row.starts_with("${version}.")))
	match rows.last() {
		Ok(row) => match row.split_on(" ") {
			[found, .. as sums] => Ok({ found, sums })
			_ => Err("the table of Node releases is damaged")
		}
		Err(_) => Err("Six knows no Node release ${wanted}. Name a version such as 25.2.1, update Six, or give the plan a toolchain lock of your own.")
	}
}

## The text of a toolchain lock.
toolchain : Str, List(Str), Node.Libc, Bool -> Try(Str, Str)
toolchain = |version, sums, libc, arm| {
	sum = match (sums, libc, arm) {
		([found, _, _, _], Glibc, False) => found
		([_, found, _, _], Musl, False) => found
		([_, _, found, _], Glibc, True) => found
		([_, _, _, found], Musl, True) => found
		_ => "-"
	}
	cpu = if (arm) "arm64" else "x64"
	(url, base) = match libc {
		Glibc => ("https://nodejs.org/dist/v${version}/node-v${version}-linux-${cpu}.tar.xz", if (arm) glibc_arm64 else glibc_x64)
		Musl => ("https://unofficial-builds.nodejs.org/download/release/v${version}/node-v${version}-linux-${cpu}-musl.tar.xz", if (arm) musl_arm64 else musl_x64)
	}
	atomic = match libc {
		Glibc if !["18", "19", "20", "21", "22", "23", "24"].contains(version.split_on(".").first() ?? "") => if (arm) atomic_arm64 else atomic_x64
		_ => ""
	}
	if (sum == "-") Err("Node ${version} has no musl build for ${cpu}; use Glibc") else Ok("${sum} ${url}\n${base}${atomic}")
}

# What Node needs besides itself, as in node.lock and its siblings.
musl_x64 : Str
musl_x64 =
	\\b255cdcf4f64eb301f4dbd40d1fbdc0fcb021613b3f0d124a41eeff62e2bc7d8 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/x86_64/musl-1.2.5-r4.apk
	\\f348d99e10b5267566afe6f80861661b08cb5aa43a6d4d1c8f1792b5001d0995 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/x86_64/libgcc-13.2.1_git20240309-r1.apk
	\\af0fe894ef5051116e321bf4753a10fffa85abc2b71f30b2e949467775421ace https://dl-cdn.alpinelinux.org/alpine/v3.20/main/x86_64/libstdc++-13.2.1_git20240309-r1.apk
	\\a7c2c34d0e1c60684d3f0a27e1c939c9e25a60514fe2294dfbe7a6534fe531c4 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/x86_64/busybox-1.36.1-r31.apk
	\\

glibc_x64 : Str
glibc_x64 =
	\\be03bd0d30cc6acd155a542bb4f8cf42f095903598ebacf683b0af939df5743e https://archive.archlinux.org/packages/g/glibc/glibc-2.44%2Br95%2Bga19add984c22-1-x86_64.pkg.tar.zst
	\\7367dad49fc3229bde804816d412ab77306d433b1f92e4126b8b3ba3502c67d6 https://archive.archlinux.org/packages/l/libgcc/libgcc-16.2.1%2Br23%2Bgd564253eb6c8-1-x86_64.pkg.tar.zst
	\\15dc6bd2f3a2ee17fcd79a14325e9e0037722a592b2bdc55e1665d92112eaa51 https://archive.archlinux.org/packages/l/libstdc++/libstdc%2B%2B-16.2.1%2Br23%2Bgd564253eb6c8-1-x86_64.pkg.tar.zst
	\\b255cdcf4f64eb301f4dbd40d1fbdc0fcb021613b3f0d124a41eeff62e2bc7d8 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/x86_64/musl-1.2.5-r4.apk
	\\a7c2c34d0e1c60684d3f0a27e1c939c9e25a60514fe2294dfbe7a6534fe531c4 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/x86_64/busybox-1.36.1-r31.apk
	\\

musl_arm64 : Str
musl_arm64 =
	\\71d53cd568d014bf71fa3f76819ddcd68d4f2ec5d9e9203e8ad4dd44667b9e9f https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/musl-1.2.5-r4.apk
	\\0d6aabf922c91c8bfc62cf625366a6669d67048c3a4fef2318a1246f152de2c0 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/libgcc-13.2.1_git20240309-r1.apk
	\\ee68ab3af02350f2135b6c0de393a55be88fbb20171e6182cdda6517c38b60a0 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/libstdc++-13.2.1_git20240309-r1.apk
	\\fbf0585c77cc323e3cb9440ebfba4316fad0c4e9f95d960a5441fc5b76f1fc91 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/busybox-1.36.1-r31.apk
	\\

glibc_arm64 : Str
glibc_arm64 =
	\\9b25c7c2aaa9328b2cfd92b47cc48b24631bfdff0c61afe05cba937911fcf239 https://snapshot.debian.org/archive/debian/20250308T025545Z/pool/main/g/glibc/libc6_2.36-9%2Bdeb12u10_arm64.deb
	\\576926b283613db80168ddf76380a3bd877602778cf0d226caa7bfbfa71eacf3 https://snapshot.debian.org/archive/debian/20250415T025012Z/pool/main/g/gcc-12/libgcc-s1_12.2.0-14%2Bdeb12u1_arm64.deb
	\\26e138c677a985775331373828a6c286c551ff397cb735d00e2383cb273d1cb2 https://snapshot.debian.org/archive/debian/20250415T025012Z/pool/main/g/gcc-12/libstdc%2B%2B6_12.2.0-14%2Bdeb12u1_arm64.deb
	\\71d53cd568d014bf71fa3f76819ddcd68d4f2ec5d9e9203e8ad4dd44667b9e9f https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/musl-1.2.5-r4.apk
	\\fbf0585c77cc323e3cb9440ebfba4316fad0c4e9f95d960a5441fc5b76f1fc91 https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/busybox-1.36.1-r31.apk
	\\

# Builds for glibc also load libatomic from Node 25 on.
atomic_x64 = "920cfea3dcac82e3d7c8ebbf64dfe341821c1118277d55b6c1e96035cd943656 https://archive.archlinux.org/packages/l/libatomic/libatomic-16.2.1%2Br23%2Bgd564253eb6c8-1-x86_64.pkg.tar.zst\n"

atomic_arm64 = "1693aa13ce2b30d061a519fc28b77b9bab8c8e45804ced5969d99821e1bc2159 https://snapshot.debian.org/archive/debian/20250415T025012Z/pool/main/g/gcc-12/libatomic1_12.2.0-14%2Bdeb12u1_arm64.deb\n"
