# One line for each unit in the order Cargo numbers them, then the units it was asked for.
def placed: sub("^/tmp/v/"; "/crates/");
(.units[]
 | [ "U", .pkg_id, .target.kind[0], (.target.crate_types | join(",")), .target.name, (.target.src_path | placed), .target.edition,
     .mode, (.platform // ""), (.features | join(",")),
     .profile.opt_level, (.profile.debuginfo // 0 | tostring), (.profile.debug_assertions | tostring),
     (.profile.overflow_checks | tostring), .profile.panic, .profile.lto, (.profile.codegen_units // "" | tostring),
     (.profile.strip.resolved | if type == "object" then (to_entries[0].value | tostring) else (. // "" | tostring) end),
     .profile.name, (.profile.rpath | tostring), (.profile.split_debuginfo // ""),
     (.dependencies | map("\(.index):\(.extern_crate_name):\(.noprelude)") | join(",")) ]
 | join("\t")),
(["R"] + (.roots | map(tostring)) | join("\t"))
