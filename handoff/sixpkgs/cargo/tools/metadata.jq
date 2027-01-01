# One line for each package: what a rustc command line and its environment need.
# Then one line for each target of the workspace's own packages. Crates are
# planned in a directory of links and compiled where they are mounted.
def placed: sub("^/tmp/v/"; "/crates/");
.workspace_members as $members
| (.packages[]
   | [ "P", .id, .name, .version, (.manifest_path | placed | sub("/Cargo.toml$"; "")),
       (if .source then "registry" else "path" end),
       (if .id | IN($members[]) then "member" else "other" end),
       (.links // ""), (.features | keys | join(",")),
       (if any(.targets[]; .kind[0] | IN("lib", "rlib", "dylib", "cdylib", "staticlib", "proc-macro")) then "library" else "programs" end),
       (.authors | join(":") | tojson), (.description // "" | tojson), (.homepage // "" | tojson),
       (.repository // "" | tojson), (.license // "" | tojson), (.license_file // "" | tojson),
       (.rust_version // "" | tojson), (.readme // "" | tojson) ]
   | join("\t")),
  (.packages[]
   | select(.id | IN($members[]))
   | .id as $id
   | .targets[]
   | [ "T", $id, .kind[0], .name, (.src_path | placed), .edition ]
   | join("\t"))
