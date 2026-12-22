# Builds and checks https://github.com/lishaduck/dotdev at 60f0f7d. Copy this
# and elm.pins to its root. After an elm.json changes, run `six pin elm.pins`.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Elm
import pf.Node
import pf.Pnpm

node = Node.file("pnpm-lock.yaml", Glibc)

dotdev = Pnpm.workspace({
	name: "//dotdev",
	group: "dotdev",
	root: "",
	node,
	integrity: "",
	config: ["pnpm-workspace.yaml", "patches"],
	sources: [],
	scripts: [],
	outputs: [],
	env: [{ name: "ELM_HOME", value: Build.input_path(".elm-home") }],
})

elm_packages = Build.target(
	{ name: "//elm", group: "dotdev", outputs: ["home"] },
	Elm.home({
		name: "//dotdev:elm",
		group: "dotdev",
		projects: ["elm.json", "review/elm.json", "script/elm.json"],
		pins: "elm.pins",
		node,

		# elm-pages compiles projects of its own that need these.
		extra: [
			"elm/html@1.0.0",
			"elm/json@1.1.3",
			"elm/virtual-dom@1.0.3",
			"elm-community/basics-extra@4.1.0",
			"elm-community/maybe-extra@5.3.0",
			"elm-community/result-extra@2.4.0",
			"elm-explorations/test@2.2.0",
			"jfmengels/elm-review@2.15.1",
			"lamdera/codecs@1.0.0",
			"mdgriffith/elm-codegen@6.0.1",
			"miniBill/elm-unicode@1.1.1",
			"stil4m/elm-syntax@7.3.8",
			"the-sett/elm-pretty-printer@3.1.1",
			"the-sett/elm-syntax-dsl@6.0.3",
		],
	}),
)

script = |name, modules, sources, inputs, outputs| dotdev.and_then(|workspace| Pnpm.run(workspace, { name: "//dotdev:${name}", group: "dotdev", member: ".", args: ["run", name], modules, sources, inputs, outputs }))

check = |name, sources| Build.target({ name: "//check:${name}", group: "runtime", outputs: ["log"] }, script(name, Shared, sources, [], []))

elm = ["elm.json", "app", "review", "script", "src"]

typescript = ["tsconfig.json", "index.ts", "elm-pages.config.mjs"]

markdown = [".markdownlint-cli2.jsonc", "README.md", "content"]

site = ["codegen", "style.css", "public"]

plan = [
	Build.target(
		{ name: "//site", group: "runtime", outputs: ["files"] },
		elm_packages.and_then(|home| script("build", Copied, elm.concat(typescript).concat(site).append("content"), [Build.artifact(home, "home", ".elm-home")], ["dist"])),
	),
	check("typecheck", typescript),
	check("lint:markdown", markdown),
	check("format:elm:check", elm),
	check("format:prettier:check", elm.concat(typescript).concat(markdown).concat(site).concat([".gitignore", ".prettierignore", ".prettierrc.json", ".github", ".vscode", "lychee.toml"])),
]
