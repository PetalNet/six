app [run!] { pf: platform "https://github.com/PetalNet/six/releases/download/0.2.0/2RtSnaL4BnBjtfUzxo3w2ebT2fjueZarWb6YUJE2nDpx.tar.zst", roc: "0.1.0", tools: "./package.roc" }

import pf.Build
import tools.Guix
import Sources

run! : Str => I32
run! = |_arg| {
	Guix.bootstrap!("gcc", "external/repo", Sources.manifest, Sources.archives)
	Build.finish!({})
}
