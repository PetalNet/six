# Builds the web apps of https://github.com/PetalNet/monorepo at 9ea30d9. Copy
# this and six.pins to its root.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Pnpm

node = Node.file("pnpm-lock.yaml", Glibc)

petalnet = sqlite.and_then(
	|built| Pnpm.workspace_with(
		{
			name: "//petalnet",
			group: "petalnet",
			root: "",
			node,
			pins: "six.pins",
			config: ["pnpm-workspace.yaml", "patches"],
			sources: ["tsconfig.json", "tools/verify-grove-production-boundary.ts"],
			scripts: ["prepare", "build"],
			outputs: ["build", "dist", "storybook-static"],
			env: [{ name: "DATABASE_URL", value: "file:/tmp/build.db" }],
		},
		{
			env: [{ name: "npm_config_better_sqlite3_local_prebuilds", value: Build.input_path("prebuilds") }],
			inputs: [Build.artifact(built, "prebuilds", "prebuilds")],
		},
	),
)

web = |name| Build.target({ name: "//${name}", group: name, outputs: ["files"] }, petalnet.and_then(|workspace| Pnpm.build(workspace, "apps/${name}")))

apps = ["astrolabe", "chaos", "clarity-mcp", "collegemap", "github-plantuml", "grove", "label-studio", "numbat-sheet", "petalboard", "slide", "storybook", "tasks", "turbo-cache", "whoami"].map(web)

plan = [Build.all(apps).and_then(|built| Build.group("//apps", "runtime", built))].concat(apps)

# `better-sqlite3` 12, which Prisma's adapter uses, downloads a binary when it
# installs. This builds that binary from the package's own sources, as its
# binding.gyp does, and packs it the way `prebuild-install` looks for it. After the
# lockfile moves to another 12.x, change the version and hash here too.
sqlite_version = "12.11.1"

sqlite_source = Build.fetch({
	name: "//sqlite:source",
	group: "sqlite",
	url: "https://registry.npmjs.org/better-sqlite3/-/better-sqlite3-${sqlite_version}.tgz",
	digest: Integrity("sha512-dq9AtApgg5PGFtBzPFSBl3HZQjHok5gaQCM6zh2Yk0aSmDCs1CbnVI8/HgASQkNKsWFpseIO9beg5xxpYhbIfA=="),
	unpack: TarGz({ strip: 1 }),
})

sqlite = node.and_then(
	|toolchain| Build.all([
		sqlite_source,
		shell(toolchain, "//sqlite:headers", "cp -R /usr/local/include/node /tmp/out/node", [], "node"),
	]).and_then(
		|made| match made {
			[source, headers] => {
				amalgamation = Build.artifact(source, "source/deps/sqlite3", "sqlite3")
				zig(
					"//sqlite:object",
					["cc", "-c", "sqlite3/sqlite3.c", "-std=c99"].concat(sqlite_defines.map(|define| "-D${define}")),
					[amalgamation],
					"sqlite3.o",
				).and_then(
					|object| zig(
						"//sqlite:addon",
						["c++", "-shared", "-Wl,-Bsymbolic", "src/better_sqlite3.cpp", "sqlite3.o", "-std=c++20", "-Isqlite3", "-Inode"],
						[amalgamation, Build.artifact(source, "source/src", "src"), Build.artifact(object, "sqlite3.o", "sqlite3.o"), Build.artifact(headers, "node", "node")],
						"better_sqlite3.node",
					),
				).and_then(
					|addon| shell(
						toolchain,
						"//sqlite:prebuilds",
						"mkdir /tmp/out/prebuilds && touch -d @0 build/Release/better_sqlite3.node && tar -czf /tmp/out/prebuilds/better-sqlite3-v${sqlite_version}-node-v$(node -p process.versions.modules)-linux-x64.tar.gz build/Release/better_sqlite3.node",
						[Build.artifact(addon, "better_sqlite3.node", "build/Release/better_sqlite3.node")],
						"prebuilds",
					),
				)
			}
			_ => Build.fail("the sources of better-sqlite3 are incomplete")
		},
	),
).with_origins(["https://registry.npmjs.org"])

shell = |toolchain, name, command, inputs, output| Build.task(
	name,
	"sqlite",
	Run({
		toolchain,
		argv: ["/bin/sh", "-c", command],
		env: [{ name: "PATH", value: "/usr/local/bin:/usr/bin:/bin" }],
		inputs,
		outputs: [Build.output(output, output)],
	}),
)

zig = |name, args, inputs, output| Build.task(
	name,
	"sqlite",
	Run({
		toolchain: "bootstrap.lock",
		argv: ["/zig"].concat(args).concat(["-w", "-O3", "-DNDEBUG", "-fPIC", "-fvisibility=hidden", "-target", "x86_64-linux-gnu.2.28", "-mcpu=baseline", "-o", Build.output_path(output)]),
		env: [{ name: "HOME", value: "/tmp" }, { name: "ZIG_LIB_DIR", value: "/lib" }],
		inputs,
		outputs: [Build.output(output, output)],
	}),
)

# From deps/defines.gypi in the package.
sqlite_defines = [
	"HAVE_INT16_T=1",
	"HAVE_INT32_T=1",
	"HAVE_INT8_T=1",
	"HAVE_STDINT_H=1",
	"HAVE_UINT16_T=1",
	"HAVE_UINT32_T=1",
	"HAVE_UINT8_T=1",
	"HAVE_USLEEP=1",
	"SQLITE_DEFAULT_CACHE_SIZE=-16000",
	"SQLITE_DEFAULT_FOREIGN_KEYS=1",
	"SQLITE_DEFAULT_MEMSTATUS=0",
	"SQLITE_DEFAULT_WAL_SYNCHRONOUS=1",
	"SQLITE_DQS=0",
	"SQLITE_ENABLE_COLUMN_METADATA",
	"SQLITE_ENABLE_DBSTAT_VTAB",
	"SQLITE_ENABLE_DESERIALIZE",
	"SQLITE_ENABLE_FTS3",
	"SQLITE_ENABLE_FTS3_PARENTHESIS",
	"SQLITE_ENABLE_FTS4",
	"SQLITE_ENABLE_FTS5",
	"SQLITE_ENABLE_GEOPOLY",
	"SQLITE_ENABLE_JSON1",
	"SQLITE_ENABLE_MATH_FUNCTIONS",
	"SQLITE_ENABLE_PERCENTILE",
	"SQLITE_ENABLE_RTREE",
	"SQLITE_ENABLE_STAT4",
	"SQLITE_ENABLE_UPDATE_DELETE_LIMIT",
	"SQLITE_LIKE_DOESNT_MATCH_BLOBS",
	"SQLITE_OMIT_DEPRECATED",
	"SQLITE_OMIT_PROGRESS_CALLBACK",
	"SQLITE_OMIT_SHARED_CACHE",
	"SQLITE_OMIT_TCL_VARIABLE",
	"SQLITE_SOUNDEX",
	"SQLITE_THREADSAFE=2",
	"SQLITE_TRACE_SIZE_LIMIT=32",
	"SQLITE_USE_URI=0",
]
