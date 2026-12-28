import pf.Kernel
import pf.Build

Lock := [].{
	hex : Str, U64 -> Bool
	hex = |value, length| {
		bytes = value.to_utf8()
		if bytes.len() != length {
			return Bool.False
		}
		for c in bytes {
			if (c < 48 or c > 57) and (c < 97 or c > 102) {
				return Bool.False
			}
		}
		Bool.True
	}

	valid_package : Str, Str -> Bool
	valid_package = |repo, selector| {
		if repo.split_on("/").len() != 2 or selector == "" {
			return Bool.False
		}
		for component in repo.split_on("/") {
			if component == "" or component == "." or component == ".." {
				return Bool.False
			}
		}
		for c in repo.to_utf8() {
			if !((c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122) or "./_-".to_utf8().contains(c)) {
				return Bool.False
			}
		}
		for c in selector.to_utf8() {
			if c <= 32 or c == 127 {
				return Bool.False
			}
		}
		Bool.True
	}

	valid : Str -> Bool
	valid = |contents| {
		if contents == "" {
			return Bool.True
		}
		if !contents.starts_with("six 1\n") or !contents.ends_with("\n") {
			return Bool.False
		}
		var $seen = []
		for line in contents.split_on("\n").drop_first(1).drop_last(1) {
			fields = line.split_on("\t")
			if fields.len() != 4 {
				return Bool.False
			}
			if line.starts_with("pending\t") {
				arch = fields.get(2) ?? ""
				if !hex(fields.get(1) ?? "", 64) or (arch != "aarch64" and arch != "x86_64") or (fields.last() ?? "") != "scan" {
					return Bool.False
				}
			} else if line.starts_with("scan\t") {
				if !hex(fields.get(1) ?? "", 64) or !valid_package(fields.get(2) ?? "", fields.get(3) ?? "") {
					return Bool.False
				}
			} else {
				selector = fields.get(1) ?? ""
				rev = fields.get(2) ?? ""
				if !valid_package(fields.first() ?? "", selector) or !hex(rev, 40) or !hex(fields.get(3) ?? "", 64) or (hex(selector, 40) and selector != rev) {
					return Bool.False
				}
			}
			key = Str.join_with(fields.take_first(2), "\t")
			if $seen.contains(key) {
				return Bool.False
			}
			$seen = $seen.append(key)
		}
		Bool.True
	}

	find : Str, Str -> Str
	find = |contents, key| {
		prefix = "${key}\t"
		for line in contents.split_on("\n") {
			if line.starts_with(prefix) {
				return line.drop_prefix(prefix)
			}
		}
		""
	}

	Version : { major : U64, minor : U64, patch : U64 }

	version : Str -> Try(Version, [Invalid])
	version = |text| {
		parts = text.drop_prefix("v").split_on(".")
		if parts.len() != 3 {
			return Err(Invalid)
		}
		var $numbers = []
		for piece in parts {
			n = U64.from_str(piece) ?? 0
			if n.to_str() != piece {
				return Err(Invalid)
			}
			$numbers = $numbers.append(n)
		}
		Ok({ major: $numbers.get(0) ?? 0, minor: $numbers.get(1) ?? 0, patch: $numbers.get(2) ?? 0 })
	}

	select : Str, Str -> Str
	select = |selector, tags| {
		if !selector.starts_with("^") and !selector.starts_with("~") {
			for ref in ["refs/heads/${selector}", "refs/tags/${selector}^{}", "refs/tags/${selector}", selector] {
				commit = find(tags, ref)
				if commit != "" {
					return commit
				}
			}
			return ""
		}
		min = match version(selector.drop_prefix("^").drop_prefix("~")) {
			Err(_) => return ""
			Ok(v) => v
		}
		var $best = min
		var $tag = ""
		for row in tags.split_on("\n") {
			fields = row.split_on("\t")
			tag = fields.first() ?? ""
			match version(tag.drop_prefix("refs/tags/")) {
				Err(_) => {}
				Ok(v) => {
					minor_ok = v.minor == min.minor or (selector.starts_with("^") and min.major > 0)
					patch_ok = selector.starts_with("~") or min.major > 0 or min.minor > 0 or v.patch == min.patch
					newer = v.minor > $best.minor or (v.minor == $best.minor and v.patch > $best.patch) or (v == $best and ($tag == "" or !tag.starts_with("refs/tags/v")))
					if v.major == min.major and minor_ok and patch_ok and newer {
						$best = v
						$tag = tag
					}
				}
			}
		}
		tag = $tag
		peeled = find(tags, "${tag}^{}")
		if peeled != "" peeled else find(tags, tag)
	}

	scan_key! : Str => Str
	scan_key! = |query| {
		request = Str.join_with(query.split_on("\t").drop_first(2), "\t")
		Kernel.call!("scan\t${request}")
	}

	write! : Str, Str => I32
	write! = |command, prior| {
		var $lock = "six 1\n"
		var $missing = ""
		for arch in ["x86_64", "aarch64"] {
			var $query = Kernel.call!("plan\tguest:${arch}")
			while $query != "done" {
				if $query.starts_with("@scan\t") {
					scan = scan_key!($query)
					name = $query.split_on("\t").get(1) ?? ""
					cached = find($lock, scan)
					dependency = if cached == "" {
						old_scan = find(prior, scan)
						host = if old_scan == "" Kernel.call!("scan-host") else ""
						if host != "" {
							$missing = host
							digest = scan.drop_prefix("scan\t")
							if find($lock, "pending\t${digest}") == "" {
								$lock = "${$lock}pending\t${digest}\t${host}\tscan\n"
							}
							""
						} else {
							result = if old_scan != "" old_scan else Kernel.call!("choose")
							if result.contains("\n") or result.split_on("\t").len() != 2 {
								_ = Kernel.call!("invalid-package")
								return 1
							}
							$lock = "${$lock}${scan}\t${result}\n"
							result
						}
					} else cached
					if dependency != "" {
						$query = "@package\t${name}\t${dependency}"
					}
				}
				if $query.starts_with("@package\t") {
					parts = $query.split_on("\t")
					repo = parts.get(2) ?? ""
					selector = parts.last() ?? ""
					if parts.len() != 4 or (parts.get(1) ?? "") == "" or $query.contains("\n") or !valid_package(repo, selector) {
						_ = Kernel.call!("invalid-package")
						return 1
					}
					key = Str.join_with(parts.drop_first(2), "\t")
					if find($lock, key) == "" {
						old = find(prior, key)
						fixed = hex(selector, 40)
						pin = if (command == "update" and !fixed) or old == "" {
							ref = if fixed selector else select(selector, Kernel.call!("refs\t${repo}"))
							if ref == "" {
								_ = Kernel.call!("no-match")
								return 1
							}
							Kernel.call!("resolve\t${repo}\t${ref}")
						} else old
						$lock = "${$lock}${key}\t${pin}\n"
					}
				}
				$query = Kernel.call!("next")
			}
		}
		if $lock != prior and ($missing == "" or command == "lock") {
			if !valid($lock) {
				_ = Kernel.call!("invalid-lock")
				return 1
			}
			_ = Kernel.call!("write-lock\t${$lock}")
		}
		if $missing != "" {
			_ = Kernel.call!("needs-scan\t${$missing}")
			return 1
		}
		0
	}

	graph! : Str, Str => Str
	graph! = |lock, query| {
		parts = query.split_on("\t")
		if (parts.get(1) ?? "") == "" or query.contains("\n") or (query.starts_with("@package\t") and (parts.len() != 4 or !valid_package(parts.get(2) ?? "", parts.last() ?? ""))) {
			return Kernel.call!("invalid-package")
		}
		key = if query.starts_with("@scan\t") find(lock, scan_key!(query)) else Str.join_with(parts.drop_first(2), "\t")
		pin = find(lock, key).split_on("\t")
		if key.split_on("\t").len() != 2 or pin.len() != 2 or query.contains("\n") {
			return Kernel.call!("unlocked")
		}
		name = parts.get(1) ?? ""
		repo = key.split_on("\t").first() ?? ""
		rev = pin.first() ?? ""
		sha = pin.last() ?? ""
		url = "https://codeload.github.com/${repo}/tar.gz/${rev}"
		"${name}\t{\"fetch\":{\"url\":${Build.quote(url)},\"sha256\":${Build.quote(sha)},\"strip\":1}}"
	}
}

expect Lock.find("a/b\tmain2\twrong\na/b\tmain\tright\n", "a/b\tmain") == "right"

expect {
	tags = "v1.10.0\ta\n1.9.3\tb\n1.9.0\tc\n1.11.0-rc1\td\n2.0.0\te"
	Lock.select("^1.9.1", tags) == "a" and Lock.select("~1.9.1", tags) == "b" and Lock.select("~1.9.4", tags) == ""
}

expect Lock.select("^0.0.1", "0.0.2\tb\n0.0.1\ta") == "a"
