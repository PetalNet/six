import Kernel

Build := [].{
	quote : Str -> Str
	quote = |value| {
		var $escaped = value
		for (from, to) in [("\\", "\\\\"), ("\"", "\\\""), ("\n", "\\n"), ("\t", "\\t"), ("\r", "\\r")] {
			$escaped = Str.join_with($escaped.split_on(from), to)
		}
		"\"${$escaped}\""
	}

	task! : Str, Str => {}
	task! = |name, json| {
		_ = Kernel.call!("\t${name}\t${json}")
		{}
	}

	fetch! : Str, Str, Str, Str, U8 => {}
	fetch! = |name, url, sha, format, strip| {
		task!(name, "{\"fetch\":{\"url\":${quote(url)},\"sha256\":${quote(sha)},\"format\":${quote(format)},\"strip\":${strip.to_str()}}}")
	}

	github! : Str, Str, Str => {}
	github! = |name, repo, selector| {
		_ = Kernel.call!("@package\t${name}\t${repo}\t${selector}")
		{}
	}

	scan! : Str, Str, Str, List(Str) => {}
	scan! = |name, library, argument, reads| {
		_ = Kernel.call!(Str.join_with(["@scan", name, library, argument].concat(reads), "\t"))
		{}
	}

	input : Str, Str, Str -> Str
	input = |name, output, path| {
		ref = "@${name}"
		"{\"key\":${quote(ref)},\"output\":${quote(output)},\"path\":${quote(path)}}"
	}

	source! : Str => Str
	source! = |path| {
		name = "source:${path}"
		task!(name, "{\"text\":{\"path\":${quote(path)}}}")
		input(name, "source", path)
	}

	run! : Str, List(Str), List(Str), Str => {}
	run! = |name, args, mounts, output| {
		action!(name, args, mounts, { output, root: Work, env: [("HOME", "/tmp")], result: File })
	}

	action! : Str, List(Str), List(Str), { output : Str, root : [Work, ReadOnly, Writable], env : List((Str, Str)), result : [File, Stdout, Tree(Str)] } => {}
	action! = |name, args, mounts, options| {
		argv = Str.join_with(args.map(quote), ",")
		inputs = Str.join_with(mounts, ",")
		env = Str.join_with(options.env.map(|(k, v)| "{\"name\":${quote(k)},\"value\":${quote(v)}}"), ",")
		root = match options.root {
			Work => "work"
			ReadOnly => "readonly"
			Writable => "writable"
		}
		result = match options.result {
			File => "\"capture\":false"
			Stdout => "\"capture\":true"
			Tree(path) => "\"capture\":false,\"tree\":${quote(path)}"
		}
		task!(name, "{\"run\":{\"argv\":[${argv}],\"inputs\":[${inputs}],\"env\":[${env}],\"output\":${quote(options.output)},\"root\":\"${root}\",${result}}}")
	}

	finish! : {} => I32
	finish! = |_| {
		_ = Kernel.call!("done")
		0
	}
}
