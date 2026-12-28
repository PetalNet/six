app [run!] { pf: platform "runtime/main.roc", roc: "0.1.0" }

import pf.Build

run! : Str => I32
run! = |arch| {
	(target, roc_cpu, zig_sha, roc_sha) = match arch {
		"aarch64" => ("arm64musl", "arm64", "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795", "635c38a0128fdc77cfe4f225ecd2e213e24f04fe65e3ccbafea5ca20e041d01f")
		"x86_64" => ("x64musl", "x86_64", "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a", "40f3e43f762dbf18597201739a6f645badcd05edbf9ea353805c5453a9336cfd")
		_ => return 1
	}
	Build.fetch!("zig", "https://ziglang.org/download/0.17.1/zig-${arch}-linux-0.17.1.tar.xz", zig_sha, "tar.xz", 1)
	Build.fetch!("roc", "https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_${roc_cpu}-0.1.0.tar.gz", roc_sha, "tar.gz", 1)
	Build.fetch!("linker", "https://github.com/lukewilliamboswell/roc-platform-template-zig/releases/download/1.2.0/4TBg4QevEDehH29pkJ1ajYPUjJpwHifCkAXkqAdJ2SXL.tar.zst", "d0f6ad103f5dfefb455655a31074d95182bd4074884dd70c568670c1f9813237", "tar.zst", 0)
	Build.fetch!("glue", "https://raw.githubusercontent.com/roc-lang/roc/0.1.0/src/glue/src/ZigGlue.roc", "1863ef8ed10f4222f8ca4147fe8548c69cdb6618e380f7029df235704c1ca33b", "file", 0)

	zig = Build.input("zig", "source", "sdk")
	roc = Build.input("roc", "source/roc", "roc")
	runtime = [Build.source!("runtime/main.roc"), Build.source!("runtime/Kernel.roc"), Build.source!("runtime/Build.roc")]
	sources = [Build.source!("platform.zig"), Build.source!("cache.zig")]
	Build.run!("worker", ["./sdk/zig", "build-exe", "platform.zig", "-mcpu=baseline", "-O", "ReleaseSafe", "-fstrip", "-femit-bin=/tmp/out/worker"], sources.append(zig), "worker")
	Build.run!("abi", ["./roc", "glue", "ZigGlue.roc", "/tmp/out", "runtime/main.roc"], runtime.concat([roc, Build.input("glue", "source", "ZigGlue.roc")]), "roc_platform_abi.zig")
	host = sources.concat([zig, Build.source!("host.zig"), Build.source!("session.zig"), Build.input("abi", "roc_platform_abi.zig", ".six/roc_platform_abi.zig")])
	Build.run!("object", ["./sdk/zig", "build-obj", "host.zig", "-target", "${arch}-linux-musl", "-mcpu=baseline", "-O", "ReleaseSafe", "-fstrip", "-fPIC", "-fcompiler-rt", "-lc", "-femit-bin=/tmp/out/host.o"], host, "host.o")
	object = if arch == "aarch64" ".six/arm.o" else ".six/host.o"
	Build.run!("archive", ["./sdk/zig", "ar", "rcsD", "/tmp/out/libhost.a", object], [zig, Build.input("object", "host.o", object)], "libhost.a")
	linker = ["rcrt1.o", "libc.a", "libzigc.a"].map(|file| Build.input("linker", "source/targets/${target}/${file}", "runtime/targets/${target}/${file}"))
	driver = [roc, Build.source!("driver/main.roc"), Build.source!("driver/Scheduler.roc"), Build.source!("driver/Lock.roc"), Build.input("archive", "libhost.a", "runtime/targets/${target}/libhost.a")]
	Build.run!("six", ["./roc", "build", "driver/main.roc", "--opt=speed", "--output=/tmp/out/six"], driver.concat(runtime).concat(linker), "six")
	Build.finish!({})
}
