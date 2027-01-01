# The text handling a library needs to read what Six sends and write steps back.
Text := [].{
	hex_digit : U8 -> U8
	hex_digit = |n| if n < 10 n + 48 else n + 87

	# A JSON string.
	quote : Str -> Str
	quote = |value| {
		bytes = value.to_utf8()
		if !bytes.any(|b| b < 32 or b == 34 or b == 92) {
			return "\"${value}\""
		}
		var $out = [34]
		for b in bytes {
			if b == 34 or b == 92 {
				$out = $out.append(92).append(b)
			} else if b == 10 {
				$out = $out.append(92).append(110)
			} else if b == 9 {
				$out = $out.append(92).append(116)
			} else if b < 32 {
				$out = $out.concat([92, 117, 48, 48, hex_digit(b // 16), hex_digit(b % 16)])
			} else {
				$out = $out.append(b)
			}
		}
		Str.from_utf8_lossy($out.append(34))
	}

	# One word for a shell.
	shell : Str -> Str
	shell = |word| {
		plain = |b| (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 45 or b == 46 or b == 47 or b == 95 or b == 61 or b == 58 or b == 44
		if word != "" and word.to_utf8().all(plain) {
			word
		} else {
			"'${word.replace_each("'", "'\\''")}'"
		}
	}

	# A feature or a setting of the compiler as Cargo names it in a variable for
	# build scripts: in capitals, with a hyphen as an underscore.
	variable : Str -> Str
	variable = |name| name.with_ascii_uppercased().replace_each("-", "_")

	# Orders strings by their bytes.
	compare : Str, Str -> [Before, Same, After]
	compare = |a, b| {
		left = a.to_utf8()
		right = b.to_utf8()
		var $i = 0
		while $i < left.len() and $i < right.len() {
			x = left.get($i) ?? 0
			y = right.get($i) ?? 0
			if x < y {
				return Before
			}
			if x > y {
				return After
			}
			$i = $i + 1
		}
		if left.len() < right.len() Before else if left.len() > right.len() After else Same
	}

	digest : Str -> Str
	digest = |value| Crypto.SHA256.hash(value.to_utf8()).to_hex()

	# The number that up to 16 hexadecimal digits spell.
	hex : Str -> U64
	hex = |digits| {
		var $n = 0
		for b in digits.to_utf8() {
			$n = $n * 16 + (if b < 58 b - 48 else b - 87).to_u64()
		}
		$n
	}

	# The bytes of a file that Six read for a request. It sends each one as
	# `{"path":…,"bytes":…}`.
	content : Str -> Str
	content = |read| match read.split_first("\",\"bytes\":\"") {
		Ok({ after, .. }) => unescape(after.drop_suffix("\"}"))
		Err(_) => ""
	}

	# The text between the quotes of a JSON string.
	unescape : Str -> Str
	unescape = |escaped| {
		parts = escaped.split_on("\\")
		if parts.len() < 2 {
			return escaped
		}
		var $out = [parts.first() ?? ""]
		# After an escaped backslash, the next part is plain text again.
		var $plain = Bool.False
		for part in parts.drop_first(1) {
			if $plain {
				$out = $out.append(part)
				$plain = Bool.False
			} else if part == "" {
				$out = $out.append("\\")
				$plain = Bool.True
			} else {
				bytes = part.to_utf8()
				code = bytes.first() ?? 0
				rest = Str.from_utf8_lossy(bytes.drop_first(1))
				if code == 117 {
					point = hex(Str.from_utf8_lossy(bytes.sublist({ start: 1, len: 4 })))
					encoded = if point < 128 {
						[point.to_u8_wrap()]
					} else if point < 2048 {
						[(192 + point // 64).to_u8_wrap(), (128 + point % 64).to_u8_wrap()]
					} else {
						[(224 + point // 4096).to_u8_wrap(), (128 + (point // 64) % 64).to_u8_wrap(), (128 + point % 64).to_u8_wrap()]
					}
					$out = $out.append(Str.from_utf8_lossy(encoded.concat(bytes.drop_first(5))))
				} else {
					$out = $out.append(
						match code {
							110 => "\n"
							116 => "\t"
							114 => "\r"
							98 => "\u(8)"
							102 => "\u(c)"
							_ => Str.from_utf8_lossy([code])
						},
					).append(rest)
				}
			}
		}
		Str.join_with($out, "")
	}
}

expect Text.quote("a\"b\\c\u(1f)\n\t\r") == "\"a\\\"b\\\\c\\u001f\\n\\t\\u000d\""
expect Text.shell("-p") == "-p" and Text.shell("a b'c") == "'a b'\\''c'" and Text.shell("") == "''"
expect Text.variable("perf-literal") == "PERF_LITERAL"
expect ["b", "a", "ab"].sort_with(Text.compare) == ["a", "ab", "b"]
expect Text.hex("ff") == 255 and Text.hex("ffffffffffffffff") == 18446744073709551615
expect Text.unescape("a\\tb\\\\n\\\"c\\u001f\\u00e9\\\\") == "a\tb\\n\"c\u(1f)é\\"
expect Text.content("{\"path\":\"@a/b\",\"bytes\":\"x\\ny\"}") == "x\ny"
