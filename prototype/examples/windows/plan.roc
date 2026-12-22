# Builds the packages that ../../packages describes, for check-windows.cmd.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Package

welcome = Package.resolve({
	name: "//packages",
	sources: [Local("")],
	needs: [Package.require("welcome", "^1.0.0")],
	pins: "",
	target: "x86_64-windows-gnu",
}).and_then(|resolved| Package.build(resolved, "welcome"))

plan = [Build.target({ name: "//packages:app", group: "runtime", outputs: ["result"] }, welcome)]
