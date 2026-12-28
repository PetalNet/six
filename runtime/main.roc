platform "six"
	requires {
		run! : Str => I32
	}
	exposes [Kernel]
	packages {}
	provides { "roc_driver": enter! }
	hosted { "roc_call": Kernel.call! }
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a"] },
	}

import Kernel

enter! : Str => I32
enter! = |request| run!(request)
