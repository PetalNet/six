# Builds the two images that https://github.com/PetalNet/lishaduck-dev deploys,
# for 6e4920f. Copy this, Caddyfile, images.lock and six.pins to its root.
# `docker load` takes each image.tar.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Node
import pf.Plan
import pf.Pnpm

# The resume lives in a private repository, which Git's login can read. To take a
# newer one, change the commit and the hash of its archive.
resume = Build.fetch({
	name: "//resume",
	group: "resume",
	url: "https://codeload.github.com/PetalNet/lishaduck-resume/tar.gz/19f6fb396a80b8eb656c0e51242c6f29623fa99e",
	digest: Sha256("39abc6e04aa1d938315195bc111427bc192a64ec64b3c52791b894283267cb73"),
	unpack: TarGz({ strip: 1 }),
})

# Astro tries its native compiler first in spite of `env`, so that one has to go.
site = Pnpm.command(
	"site",
	["exec", "sh", "-c", "rm -r node_modules/.pnpm/@astrojs+compiler-binding-linux-x64-gnu@* && pnpm build"],
	{ reads: ["public"], writes: ["dist"], modules: Copied },
)

pages = Pnpm.workspace({
	source: Fetched(resume),
	node: Node.release("26.13.1", Glibc),
	pins: "six.pins",
	config: ["pnpm-workspace.yaml", "patches"],
	reads: ["astro.config.ts", "tsconfig.json", "src"],
	root: [site],

	# The machine that deploys it has no AVX, which the native bindings need, so
	# load the WebAssembly ones, and fail rather than fall back.
	env: [{ name: "NAPI_RS_FORCE_WASI", value: "error" }],
})

hello = image({
	name: "hello",
	files: ["/usr/bin/caddy", "etc/caddy/Caddyfile", "srv/resume"],
	inputs: [Build.source("Caddyfile", "etc/caddy/Caddyfile"), Build.artifact({ producer: "//site" }, "files/dist", "srv/resume")],
	config: "\"Cmd\":[\"/usr/bin/caddy\",\"run\",\"--adapter\",\"caddyfile\",\"--config\",\"/etc/caddy/Caddyfile\"],\"ExposedPorts\":{\"80/tcp\":{}}",
})

# The token comes from TUNNEL_TOKEN when it runs, and is never in the image.
cloudflared = image({
	name: "cloudflared",
	files: ["/usr/bin/cloudflared", "/etc/ssl/certs/ca-certificates.crt"],
	inputs: [],
	config: "\"Cmd\":[\"/usr/bin/cloudflared\",\"tunnel\",\"--no-autoupdate\",\"run\"]",
})

plan : Plan
plan = {
	outputs: pages.concat([hello, cloudflared, Build.group("//images", "runtime", [{ producer: "//hello" }, { producer: "//cloudflared" }])]),
}

# An image with one layer. `files` that start with / come from images.lock, and
# the others from `inputs`, and each keeps its path.
image = |{ name, files, inputs, config }| Build.task(
	"//${name}",
	name,
	Run({
		toolchain: "images.lock",
		argv: ["/bin/sh", "-ec", image_script, name, config].concat(files),
		env: [{ name: "PATH", value: "/usr/bin:/bin" }],
		inputs,
		outputs: [Build.output("image.tar", "image.tar")],
	}),
)

image_script = Str.join_with(
	[
		"config=\$1; shift",
		"mkdir -p /tmp/layer /tmp/image",
		"for file; do",
		"  mkdir -p \"/tmp/layer/\$(dirname \"\$file\")\"",
		"  cp -R \"\$file\" \"/tmp/layer/\$file\"",
		"done",
		"chmod -R u=rwX,go=rX /tmp/layer",
		"tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf /tmp/image/layer.tar -C /tmp/layer .",
		"layer=\$(sha256sum /tmp/image/layer.tar | cut -d ' ' -f 1)",
		"cd /tmp/image",
		"echo \"{\\\"architecture\\\":\\\"amd64\\\",\\\"os\\\":\\\"linux\\\",\\\"config\\\":{\$config},\\\"rootfs\\\":{\\\"type\\\":\\\"layers\\\",\\\"diff_ids\\\":[\\\"sha256:\$layer\\\"]}}\" >config.json",
		"echo \"[{\\\"Config\\\":\\\"config.json\\\",\\\"RepoTags\\\":[\\\"lishaduck-\$0:latest\\\"],\\\"Layers\\\":[\\\"layer.tar\\\"]}]\" >manifest.json",
		"tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf /tmp/out/image.tar config.json layer.tar manifest.json",
	],
	"\n",
)
