platform "six prototype"
	requires {
		plan : Plan
	}
	exposes [Build, Cargo, Ci, Elm, Node, Oils, Package, Plan, Pnpm, Pub, Zig]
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
import Ci
import Elm
import Host
import Node
import Oils
import Package
import Plan
import Pnpm
import Pub
import Zig

main_for_host! : {} => I32
main_for_host! = |{}| {
	trail = Host.trail!({})
	match Host.graph(Plan.entries(plan, trail.names.first() ?? "", trail.target), Plan.offer(plan), trail) {
		Ok(graph) => Host.configure!(graph)
		Err(message) => Host.fail!(message)
	}
}
