import pf.Build

Guix := [].{
	tcc! : {} => Str
	tcc! = |_| {
		bootstrap!("tinycc", "usr", "build: checksum-transcriber-1.0\nbuild: simple-patch-1.0\nbuild: mes-0.28\nbuild: tcc-0.9.26\nbuild: tcc-0.9.27\n", [])
		Build.input("tinycc", "usr", "usr")
	}

	bootstrap! : Str, Str, Str, List((Str, Str, Str)) => {}
	bootstrap! = |name, tree, manifest, archives| {
		repos = [
			("stage0-posix", "45d90f5955b6907dc6cdea9ebafce558359edcd3", "b01db7535d2b3389ebfe386d693a69e6e4c0e070f6d238fd27dc071ce7656414", "."),
			("stage0-posix-x86", "3b9c2bb6d4155e4f2e5f642b5e0f59255dfc5934", "561b40bfe81dde93fdbe5d2141108805f3fbcbbff11bcfd30a685da4a7a43e44", "x86"),
			("M2-Mesoplanet", "4b011a85da73a7c97212468d41f17e806ba99547", "3a6909d5f8b81c43e86815f121384b03ed7ce219fc53ebe56a69a9aa609540db", "M2-Mesoplanet"),
			("M2-Planet", "bd2fe4b0659fd0ad3f476a5ad0ef801bd134665d", "22f938f979db691cceb1a5a9047b96cc1a4cab48bf1ddf0e07cc1a7b9b3661eb", "M2-Planet"),
			("M2libc", "68a23cfd05d5a355ba7a30c770d684cbe86fcc4e", "0c31bb2bab10283ce7f5fdac75819f42ebe92f1aea75b0b4281f0b1cd76200ec", "M2libc"),
			("mescc-tools", "5adfbf3364261a77109878a56b100aeeb6ef9ac4", "023a6ffb3c42cf2e3b390bfce0248d7188885945a0a7ec17e4204682676315ec", "mescc-tools"),
			("mescc-tools-extra", "a151c245e512076971a3c85bb1502cf92cfa83b6", "03c33bbccbb1a53ef592be23a147ce93aa2330bbf0128d859b03c1e16c4335db", "mescc-tools-extra"),
		]
		var $inputs = []
		for (repo, rev, sha, path) in repos {
			Build.fetch!(repo, "https://codeload.github.com/oriansj/${repo}/tar.gz/${rev}", sha, "tar.gz", 1)
			$inputs = $inputs.append(Build.input(repo, "source", path))
		}
		Build.fetch!("seed", "https://codeload.github.com/oriansj/bootstrap-seeds/tar.gz/cedec6b8066d1db229b6c77d42d120a23c6980ed", "257cf7d7b7b1e9440e7b3f843b223db21e059545e37392bfa27662acc5ea843f", "tar.gz", 1)
		Build.run!("hex0", ["./seed", "hex", "/tmp/out/hex0"], [Build.input("seed", "source/POSIX/x86/hex0-seed", "seed"), Build.input("stage0-posix-x86", "source/hex0_x86.hex0", "hex")], "hex0")
		Build.run!("kaem", ["./hex0", "hex", "/tmp/out/kaem"], [Build.input("hex0", "hex0", "hex0"), Build.input("stage0-posix-x86", "source/kaem-minimal.hex0", "hex")], "kaem")
		Build.fetch!("live", "https://codeload.github.com/fosslinux/live-bootstrap/tar.gz/390b0f2633f1fbcf0da8120fae580df6ab81e178", "3ebda2e0c464c106b029be1b03f16dbf5ab21aba56cf7550af70f883e9cb23fd", "tar.gz", 1)
		$inputs = $inputs.concat([Build.input("hex0", "hex0", "x86/artifact/hex0"), Build.input("kaem", "kaem", "x86/artifact/kaem-0"), Build.input("live", "source/seed", "."), Build.input("live", "source/steps", "steps")])
		distfiles = [
			("mes-0.28.tar.gz", "https://mirrors.kernel.org/gnu/mes/mes-0.28.tar.gz", "22d92e0b76d413dacd2eaa6db864093926f111389aa515a447555d4a2ff07842"),
			("nyacc-1.00.2-lb1.tar.gz", "https://github.com/Googulator/nyacc/releases/download/V1.00.2-lb1/nyacc-1.00.2-lb1.tar.gz", "708c943f89c972910e9544ee077771acbd0a2c0fc6d33496fe158264ddb65327"),
			("tcc-0.9.26.tar.gz", "https://lilypond.org/janneke/tcc/tcc-0.9.26-1147-gee75a10c.tar.gz", "6b8cbd0a5fed0636d4f0f763a603247bc1935e206e1cc5bda6a2818bab6e819f"),
			("tcc-0.9.27.tar.bz2", "https://mirror.marwan.ma/savannah/tinycc/tcc-0.9.27.tar.bz2", "de23af78fca90ce32dff2dd45b3432b2334740bb9bb7b05bf60fdbfc396ceb9c"),
		]
		for (file, url, sha) in distfiles.concat(archives) {
			Build.fetch!(file, url, sha, "file", 0)
			$inputs = $inputs.append(Build.input(file, "source", "external/distfiles/${file}"))
		}
		for (path, content) in [
			("start", "./x86/artifact/kaem-0 ./x86/mescc-tools-mini-kaem.kaem\n./x86/bin/kaem --verbose --strict --file ./x86/kaem.run\n"),
			("steps/bootstrap.cfg", "ARCH=x86\nARCH_DIR=x86\nFORCE_TIMESTAMPS=False\nCHROOT=True\nUPDATE_CHECKSUMS=False\nJOBS=4\nFINAL_JOBS=4\nSWAP_SIZE=0\nINTERNAL_CI=False\nINTERACTIVE=False\nQEMU=False\nBARE_METAL=False\nDISK=sda1\nKERNEL_BOOTSTRAP=False\nBUILD_KERNELS=False\nCONFIGURATOR=False\n"),
			("steps/manifest", manifest),
		] {
			id = "guix:${name}:${path}"
			Build.task!(id, "{\"text\":{\"bytes\":${Build.quote(content)}}}")
			$inputs = $inputs.append(Build.input(id, "source", path))
		}
		Build.action!(name, ["/x86/artifact/kaem-0", "./start"], $inputs, { root: Writable, result: Tree(tree), output: "usr", env: [] })
	}
}
