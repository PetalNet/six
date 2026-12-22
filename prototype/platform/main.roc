platform "six prototype"
	requires {
		plan : List(Build(Build.Built))
	}
	exposes [Build, Cargo, Elm, Node, Package, Pnpm, Pub, Recipe, Zig]
	packages {}
	provides { "roc_main": main_for_host! }
	hosted {
		"roc_configure": Host.configure!,
		"roc_fail": Host.fail!,
		"roc_trail": Host.trail!,
	}
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a"] },
		x64v1musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a"] },
		x64mingw: { inputs: ["host.lib", app, "kernel32.lib", "ntdll.lib"] },
		arm64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a"] },
	}

import Build
import Cargo
import Elm
import Host
import Node
import Package
import Pnpm
import Pub
import Recipe
import Zig

main_for_host! : {} => I32
main_for_host! = |{}| match Host.graph(plan, Host.trail!({})) {
	Ok(graph) => Host.configure!(graph)
	Err(message) => Host.fail!(message)
}
