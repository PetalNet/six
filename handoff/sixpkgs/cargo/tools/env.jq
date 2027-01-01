# One line for each variable that Cargo's configuration sets for what it runs.
# A path given relative to the configuration is taken from the project's root.
.env // {} | to_entries[]
| (if (.value | type) == "object" then .value else { value: .value } end) as $v
| [ "E", .key, (if $v.relative then "/src/" + $v.value else $v.value end | tojson) ]
| join("\t")
