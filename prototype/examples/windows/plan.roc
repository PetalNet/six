# Builds the packages that ../../Recipes.roc describes, for check-windows.cmd.
app [plan] { pf: platform ".out/platform/main.roc", roc: "0.1.0" }

import pf.Build
import pf.Package
import pf.Plan
import Recipes

welcome = Package.resolve({
	name: "//packages",
	sources: [Here(Recipes.all)],
	needs: [Package.require("welcome", "^1.0.0")],
	pins: "",
	target: "x86_64-windows-gnu",
}).and_then(|resolved| Package.build(resolved, "welcome"))

plan : Plan
plan = { outputs: [Build.target({ name: "//packages:app", group: "runtime", outputs: ["result"] }, welcome)] }
