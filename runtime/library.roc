platform "six-library"
	requires {
		choose : Str -> Str
	}
	exposes []
	packages {}
	provides { "roc_driver": serve! }
	hosted { "roc_call": Kernel.call! }
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a"] },
		arm64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a"] },
	}

import Kernel

serve! : Str => I32
serve! = |_arg| {
	var $request = Kernel.call!("ready")
	while $request != "done" {
		$request = Kernel.call!(choose($request.drop_prefix("+")))
	}
	0
}
