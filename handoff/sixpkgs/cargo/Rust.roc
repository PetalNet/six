# The Rust toolchain as pinned upstream downloads, and where a step mounts them.
Rust := [].{
	version : Str
	version = "1.100.1"

	glibc : Str
	glibc = "2.41"

	Pin : { name : Str, url : Str, sha256 : Str, format : Str, strip : U8 }
	Mount : { step : Str, output : Str, path : Str }

	# Rust's and Debian's names for the machine.
	triple : Str -> Str
	triple = |arch| "${arch}-unknown-linux-gnu"

	multiarch : Str -> Str
	multiarch = |arch| "${arch}-linux-gnu"

	loader : Str -> Str
	loader = |arch| if arch == "aarch64" "/lib/ld-linux-aarch64.so.1" else "/lib64/ld-linux-x86-64.so.2"

	pins : Str -> List(Pin)
	pins = |arch| {
		arm = arch == "aarch64"
		rust = |name, file, x86, arm64| {
			name: "rust:${name}",
			url: "https://static.rust-lang.org/dist/2026-11-27/${file}-${version}-${triple(arch)}.tar.xz",
			sha256: if arm arm64 else x86,
			format: "tar.xz",
			strip: 1,
		}
		# Debian keeps every package version at snapshot.debian.org.
		debian = |name, x86_path, x86, arm_path, arm64| {
			name: "rust:${name}",
			url: "https://snapshot.debian.org/archive/${if arm arm_path else x86_path}",
			sha256: if arm arm64 else x86,
			format: "deb",
			strip: 0,
		}
		[
			rust("rustc", "rustc", "e8e8f0a79da23a7526aea34f2da59e96ea8f51e4ef5e5a3831f71f41e63a495e", "1c195c642704e29d908f784e4df6b3fd90bc792f8ac8a1b222b1dfa36c8f9e40"),
			rust("cargo", "cargo", "f0a81f7ea2e3238e85fadb3b9f5bc03111ed368697a04dd350567f6ed836d638", "c1996df187de68a3b637a211424ad17988c78eed483199067333081f38989ee9"),
			rust("rust-std", "rust-std", "27c6ff8ce7d6a968dc98c74e0c214a92a1e7b61d7c2b027189040bc649a4bdc1", "0d3133492cb063e54073458f05dc59d7ec05a944f6942f47854b6aef74b6ec26"),
			rust("clippy", "clippy", "b52b5e99cefde12a46f861c39f335a4fc441e5c56bddf1f4884536ebf29a6fd7", "36a39a923464d01444ec50b61704abbeefff2f226ad1b0b12e3081f6852aad9c"),
			rust("rustfmt", "rustfmt", "26c96dbf9253c9be9c340233d91ca9e385095335fd8a97a2698373e188620461", "c6a64e6b7fd254fb1aa30c64dc41df583f55a3366f42831b1a2d3103701eeea4"),
			rust("llvm-tools", "llvm-tools", "0b5daa0ac9606041741552495a5bd8824623afe723a05d7f5deb657264c696bd", "9d5ffafd47bbdc409ec6e8ae7c8ed12f9b056da495d4af9d1d0ebd9f7e6ca9fa"),
			debian(
				"libc6",
				"debian-security/20261208T173612Z/pool/updates/main/g/glibc/libc6_2.41-12%2Bdeb13u6_amd64.deb",
				"e9bb3497fa0def62266ef6300d07ce830ef52d52922352723417d3719ef87f0e",
				"debian-security/20261208T173612Z/pool/updates/main/g/glibc/libc6_2.41-12%2Bdeb13u6_arm64.deb",
				"ebcfd639bfc151e63d4826ea573aebc2a1cda2e0558b544fe712ea0fbd58ac30",
			),
			debian(
				"libc6-dev",
				"debian-security/20261208T173612Z/pool/updates/main/g/glibc/libc6-dev_2.41-12%2Bdeb13u6_amd64.deb",
				"42cd121817d11f30cf61dde1c7697a7e011264f41f349aef184b221e73190dd1",
				"debian-security/20261208T173612Z/pool/updates/main/g/glibc/libc6-dev_2.41-12%2Bdeb13u6_arm64.deb",
				"8d673c98e7eace49037a0133dbb17dd0387ce7d23bee6d9b717df0c4f0e04a77",
			),
			debian(
				"libgcc-s1",
				"debian/20250315T204837Z/pool/main/g/gcc-14/libgcc-s1_14.2.0-19_amd64.deb",
				"3c71917b490d1a17aed43196a2787a256ecf060526cdb20216a74bedc061b150",
				"debian/20250317T031857Z/pool/main/g/gcc-14/libgcc-s1_14.2.0-19_arm64.deb",
				"1108bc87879833d6d9a145f22a4a15cddb34e065b4b5f4b97bee586adbac2851",
			),
			debian(
				"zlib1g",
				"debian-security/20261107T075304Z/pool/updates/main/z/zlib/zlib1g_1.3.dfsg%2Breally1.3.1-1%2Bdeb13u1_amd64.deb",
				"8c27c342230503b73dfde629642c3b352e87b554e06d60cf58772f236a305ceb",
				"debian-security/20261107T075304Z/pool/updates/main/z/zlib/zlib1g_1.3.dfsg%2Breally1.3.1-1%2Bdeb13u1_arm64.deb",
				"0e41b3d7ad8ad7fcd36dd4d61ca91a70018478fc4af652e044f4be770784ddff",
			),
			debian(
				"busybox",
				"debian/20260306T144028Z/pool/main/b/busybox/busybox-static_1.37.0-10.1_amd64.deb",
				"a11c07257c58830f2d8cd40c50730f061d29d412af5534b9d702f726b1be7d0f",
				"debian/20260306T144028Z/pool/main/b/busybox/busybox-static_1.37.0-10.1_arm64.deb",
				"0864df82bcca64d8a188b655ce6f7993a3effec0d4e71172473f00c9a053665a",
			),
			debian(
				"ca-certificates",
				"debian/20261130T143322Z/pool/main/c/ca-certificates/ca-certificates_20261130_all.deb",
				"fb2acc3639081faf3aee727860bfcf8b2b8e83e59a63d8ddbd1d71f10dd76e5f",
				"debian/20261130T143322Z/pool/main/c/ca-certificates/ca-certificates_20261130_all.deb",
				"fb2acc3639081faf3aee727860bfcf8b2b8e83e59a63d8ddbd1d71f10dd76e5f",
			),
			{
				name: "rust:zig",
				url: "https://ziglang.org/download/0.17.1/zig-${arch}-linux-0.17.1.tar.xz",
				sha256: if arm "a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795" else "3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a",
				format: "tar.xz",
				strip: 1,
			},
			{
				name: "rust:jq",
				url: "https://github.com/jqlang/jq/releases/download/jq-1.8.1/jq-linux-${if arm "arm64" else "amd64"}",
				sha256: if arm "6bc62f25981328edd3cfcfe6fe51b073f2d7e7710d7ef7fcdac28d4e384fc3d4" else "020468de7539ce70ef1bceaf7cde2e8c4f2ca6c3afb84642aabc5c97d9fc2a0d",
				format: "executable",
				strip: 0,
			},
		]
	}

	# What every Rust step mounts: the compiler, Cargo for macros that ask it
	# where the workspace is, and the C library both were built against.
	compiler : Str -> List(Mount)
	compiler = |arch| {
		lib = "source/usr/lib/${multiarch(arch)}"
		[
			{ step: "rust:rustc", output: "source/rustc", path: "/rust" },
			{ step: "rust:cargo", output: "source/cargo/bin/cargo", path: "/bin/cargo" },
			shared(arch),
		].concat(runtime(arch)).append({ step: "rust:zlib1g", output: lib, path: "/lib/z" })
	}

	# Rust's own library as a shared one, for a program linked against it that way.
	shared : Str -> Mount
	shared = |arch| { step: "rust:rust-std", output: "source/rust-std-${triple(arch)}/lib/rustlib/${triple(arch)}/lib", path: "/std/lib/rustlib/${triple(arch)}/lib" }

	# What a program built by these steps needs to start.
	runtime : Str -> List(Mount)
	runtime = |arch| {
		lib = "source/usr/lib/${multiarch(arch)}"
		[
			{ step: "rust:libc6", output: lib, path: "/lib/${multiarch(arch)}" },
			{ step: "rust:libc6", output: "${lib}/${loader(arch).split_on("/").last() ?? ""}", path: loader(arch) },
			{ step: "rust:libgcc-s1", output: "${lib}/libgcc_s.so.1", path: "/lib/gcc/libgcc_s.so.1" },
		]
	}

	# What a step that links also mounts.
	linking : Str -> List(Mount)
	linking = |arch| {
		lib = "source/usr/lib/${multiarch(arch)}"
		[
			{ step: "rust:libc6-dev", output: lib, path: "/usr/lib/${multiarch(arch)}" },
			{ step: "rust:libgcc-s1", output: "${lib}/libgcc_s.so.1", path: "/lib/gcc/libgcc_s.so" },
		]
	}

	shell : List(Mount)
	shell = [{ step: "rust:busybox", output: "source/usr/bin/busybox", path: "/bin/sh" }]

	# The C compiler that build scripts call through the wrappers in /tools.
	zig : List(Mount)
	zig = [{ step: "rust:zig", output: "source", path: "/zig" }]

	jq : List(Mount)
	jq = [{ step: "rust:jq", output: "source", path: "/bin/jq" }]

	clippy : List(Mount)
	clippy = [{ step: "rust:clippy", output: "source/clippy-preview/bin/clippy-driver", path: "/bin/clippy-driver" }]

	rustfmt : List(Mount)
	rustfmt = [{ step: "rust:rustfmt", output: "source/rustfmt-preview/bin/rustfmt", path: "/bin/rustfmt" }]

	# The tools that read the profiles of instrumented programs.
	llvm : Str -> List(Mount)
	llvm = |arch| [{ step: "rust:llvm-tools", output: "source/llvm-tools-preview/lib/rustlib/${triple(arch)}", path: "/llvm" }]

	certificates : List(Mount)
	certificates = [{ step: "rust:ca-certificates", output: "source/usr/share/ca-certificates/mozilla", path: "/etc/ssl/certs" }]

	# Where the programs above find the libraries they were linked against.
	library_path : Str
	library_path = "/lib/gcc:/lib/z:/rust/lib"

	# The linker and what it gets besides the crate: where glibc is, and for a
	# program the code that starts it, which rustc expects a C compiler to add.
	link_flags : Str, Bool -> List(Str)
	link_flags = |arch, program| {
		lib = "/usr/lib/${multiarch(arch)}"
		start = if program ["${lib}/Scrt1.o", "${lib}/crti.o", "${lib}/crtn.o"] else []
		args = ["-L${lib}", "-L/lib/gcc", "--dynamic-linker=${loader(arch)}"].concat(start)
		["-C", "linker=/rust/lib/rustlib/${triple(arch)}/bin/rust-lld", "-C", "linker-flavor=ld.lld"].concat(args.join_map(|arg| ["-C", "link-arg=${arg}"]))
	}
}
