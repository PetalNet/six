# Builds and checks https://github.com/lishaduck/dotdev at 60f0f7d. Copy this
# and elm.pins to its root. After an elm.json changes, run `six pin elm.pins`.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Elm
import pf.Node
import pf.Plan
import pf.Pnpm

node = Node.file("pnpm-lock.yaml", Glibc)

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

elm = ["elm.json", "app", "review", "script", "src"]

typescript = ["tsconfig.json", "index.ts", "elm-pages.config.mjs"]

markdown = [".markdownlint-cli2.jsonc", "README.md", "content"]

site = ["codegen", "style.css", "public"]

build = Pnpm.script(
	"build",
	{
		reads: elm.concat(typescript).concat(site).append("content"),
		inputs: elm_packages.map(|home| [Build.artifact(home, "home", ".elm-home")]),
		writes: ["dist"],
		modules: Copied,
	},
)

check = |name, files| Pnpm.script(name, { reads: files })

plan : Plan
plan = {
	outputs: Pnpm.workspace({
		node,
		config: ["pnpm-workspace.yaml", "patches"],
		env: [{ name: "ELM_HOME", value: Build.input_path(".elm-home") }],
		root: [
			build,
			check("typecheck", typescript),
			check("lint:markdown", markdown),
			check("format:elm:check", elm),
			check("format:prettier:check", elm.concat(typescript).concat(markdown).concat(site).concat([".gitignore", ".prettierignore", ".prettierrc.json", ".github", ".vscode", "lychee.toml"])),
		],
	}),
}
