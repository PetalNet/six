## Chooses one release of each package that a set of requirements reaches, with
## the PubGrub algorithm, or explains why no choice meets them all.
## https://github.com/dart-lang/pub/blob/master/doc/solver.md describes it.
PubGrub := [].{
	Version : { major : U64, minor : U64, patch : U64 }

	## The versions from `from` until `to`, which is not one of them.
	Span : { from : Version, to : Version }

	## Spans in order, with a gap between each two.
	Versions : List(Span)

	Need : { name : Str, range : Versions }
	Release : { version : Version, needs : List(Need) }

	## Reads `1.2.3`.
	version : Str -> Try(Version, Str)
	version = |text| match text.split_on(".").map(number) {
		[Ok(major), Ok(minor), Ok(patch)] => Ok({ major, minor, patch })
		_ => Err("${text} is not a version such as 1.2.3")
	}

	version_text : Version -> Str
	version_text = |{ major, minor, patch }| "${major.to_str()}.${minor.to_str()}.${patch.to_str()}"

	## Reads `1.2.3`, which is only that version, or `^1.2.3`, which is also the
	## later ones that promise to be compatible: those before 2.0.0. `^0.2.3`
	## stops before 0.3.0, and `^0.0.3` before 0.0.4. `*` is every version.
	range : Str -> Try(Versions, Str)
	range = |text| match PubGrub.version(text.drop_prefix("^")) {
		_ if text == "*" => Ok(anything.range)
		Ok(from) => Ok([{ from, to: if (text.starts_with("^")) compatible_until(from) else following(from) }])
		Err(_) => Err("${text} is not a version requirement such as 1.2.3 or ^1.2.3")
	}

	holds : Versions, Version -> Bool
	holds = |spans, wanted| spans.any(|{ from, to }| !older(wanted, from) and older(wanted, to))

	older : Version, Version -> Bool
	older = |a, b| if (a.major != b.major) a.major < b.major else if (a.minor != b.minor) a.minor < b.minor else a.patch < b.patch

	## The newest releases that work together, as far as one choice does not
	## hold back another. The result has no order. The same arguments always
	## give the same result.
	solve : List(Need), Dict(Str, List(Release)) -> Try(List({ name : Str, version : Version }), Str)
	solve = |needs, releases| {
		sorted = releases.insert(root, [{ version: first, needs }]).to_list().map(
			|(name, listed)| (name, listed.sort_with(|a, b| if (older(a.version, b.version)) After else if (older(b.version, a.version)) Before else Same)),
		)
		start = learn(
			{ releases: Dict.from_list(sorted), facts: [], about: Dict.empty(), steps: [], held: Dict.empty(), names: [], chosen: Dict.empty() },
			{ terms: [{ name: root, state: { range: [], absent: Bool.True } }], cause: Asked },
		)
		var $solver = index(start, 0)
		var $changed = root
		var $done = Bool.False
		while !$done {
			match propagate($solver, $changed) {
				Err({ solver, fact }) => {
					return Err(explain(solver, fact))
				}
				Ok(solver) => match decide(solver) {
					Next(next) => {
						$solver = next.solver
						$changed = next.name
					}
					Finished => {
						$solver = solver
						$done = Bool.True
					}
				}
			}
		}
		Ok($solver.steps.keep_if(|step| step.cause == Chosen and step.name != root).map(|{ name, .. }| { name, version: $solver.chosen.get(name) ?? first }))
	}
}

## What `needs` in `solve` belong to: a package with one release.
root = ""

first : PubGrub.Version
first = { major: 0, minor: 0, patch: 0 }

## Later than every version, as `number` refuses this one.
end : PubGrub.Version
end = { major: 18446744073709551615, minor: 0, patch: 0 }

number : Str -> Try(U64, [BadNumStr])
number = |text| match U64.from_str(text) {
	Ok(value) if value < end.major and value.to_str() == text => Ok(value)
	_ => Err(BadNumStr)
}

following : PubGrub.Version -> PubGrub.Version
following = |{ major, minor, patch }| { major, minor, patch: patch + 1 }

compatible_until : PubGrub.Version -> PubGrub.Version
compatible_until = |{ major, minor, patch }| if (major > 0) { major: major + 1, minor: 0, patch: 0 } else if (minor > 0) { major, minor: minor + 1, patch: 0 } else { major, minor, patch: patch + 1 }

earliest : PubGrub.Version, PubGrub.Version -> PubGrub.Version
earliest = |a, b| if (PubGrub.older(a, b)) a else b

latest : PubGrub.Version, PubGrub.Version -> PubGrub.Version
latest = |a, b| if (PubGrub.older(a, b)) b else a

outside : PubGrub.Versions -> PubGrub.Versions
outside = |spans| {
	gaps = spans.fold(
		{ from: first, found: [] },
		|{ from, found }, span| { from: span.to, found: found.append({ from, to: span.from }) },
	)
	gaps.found.append({ from: gaps.from, to: end }).keep_if(|{ from, to }| PubGrub.older(from, to))
}

shared : PubGrub.Versions, PubGrub.Versions -> PubGrub.Versions
shared = |spans, others| spans.map(
	|a| others.map(|b| { from: latest(a.from, b.from), to: earliest(a.to, b.to) }).keep_if(|{ from, to }| PubGrub.older(from, to)),
).join()

range_text : PubGrub.Versions -> Str
range_text = |spans| Str.join_with(
	spans.map(
		|{ from, to }| if to == following(from) {
			PubGrub.version_text(from)
		} else if from != first and to == compatible_until(from) {
			"^${PubGrub.version_text(from)}"
		} else if to == end {
			if (from == first) "of any version" else ">=${PubGrub.version_text(from)}"
		} else if from == first {
			"<${PubGrub.version_text(to)}"
		} else {
			">=${PubGrub.version_text(from)} <${PubGrub.version_text(to)}"
		},
	),
	" or ",
)

## What may be true of a package: that it has one of these versions, or, if
## `absent`, that the solution leaves it out.
State : { range : PubGrub.Versions, absent : Bool }

anything : State
anything = { range: [{ from: first, to: end }], absent: Bool.True }

not : State -> State
not = |{ range, absent }| { range: outside(range), absent: !absent }

both : State, State -> State
both = |a, b| { range: shared(a.range, b.range), absent: a.absent and b.absent }

either : State, State -> State
either = |a, b| not(both(not(a), not(b)))

impossible : State -> Bool
impossible = |{ range, absent }| range.is_empty() and !absent

implies : State, State -> Bool
implies = |a, b| impossible(both(a, not(b)))

Term : { name : Str, state : State }

## Terms that cannot all be true, and why.
Fact : { terms : List(Term), cause : [Asked, Needs, NoRelease, Both(U64, U64)] }

## One thing learned about a package: a choice, or what a fact leaves over.
Step : { name : Str, state : State, level : U64, cause : [Chosen, From(U64)] }

Solver : {
	## Newest first.
	releases : Dict(Str, List(PubGrub.Release)),
	facts : List(Fact),

	## The facts to check when a package changes.
	about : Dict(Str, List(U64)),
	steps : List(Step),

	## What the steps say together, of which packages, and those that chose a
	## version.
	held : Dict(Str, State),
	names : List(Str),
	chosen : Dict(Str, PubGrub.Version),
}

learn : Solver, Fact -> Solver
learn = |solver, fact| { ..solver, facts: solver.facts.append(fact) }

## Puts a fact to use.
index : Solver, U64 -> Solver
index = |solver, id| {
	about = fact_at(solver, id).terms.fold(
		solver.about,
		|all, { name, .. }| {
			known = all.get(name) ?? []
			if (known.contains(id)) all else all.insert(name, known.append(id))
		},
	)
	{ ..solver, about }
}

fact_at : Solver, U64 -> Fact
fact_at = |solver, id| solver.facts.get(id) ?? { terms: [], cause: Asked }

held_of : Solver, Str -> State
held_of = |solver, name| solver.held.get(name) ?? anything

take : Solver, Step -> Solver
take = |solver, step| {
	state = both(held_of(solver, step.name), step.state)
	chosen = match (step.cause, step.state.range) {
		(Chosen, [{ from, .. }]) => solver.chosen.insert(step.name, from)
		_ => solver.chosen
	}
	names = if (solver.held.contains(step.name)) solver.names else solver.names.append(step.name)
	{ ..solver, names, steps: solver.steps.append(step), held: solver.held.insert(step.name, state), chosen }
}

## Draws every conclusion that follows from a change to one package.
propagate : Solver, Str -> Try(Solver, { solver : Solver, fact : U64 })
propagate = |start, name| {
	var $solver = start
	var $changed = [name]
	var $facts = []
	while !$changed.is_empty() or !$facts.is_empty() {
		match $facts.last() {
			Err(_) => {
				$facts = $solver.about.get($changed.first() ?? "") ?? []
				$changed = $changed.drop_first(1)
			}
			Ok(id) => {
				$facts = $facts.drop_last(1)
				match judge($solver, id) {
					Open => {}
					Leaves({ name: other, state }) => {
						$solver = take($solver, { name: other, state: not(state), level: $solver.chosen.len(), cause: From(id) })
						$changed = if ($changed.contains(other)) $changed else $changed.append(other)
					}
					Broken => match resolve($solver, id) {
						Err(failure) => {
							return Err(failure)
						}
						Ok(next) => {
							$solver = next.solver
							$changed = [next.name]
							$facts = []
						}
					}
				}
			}
		}
	}
	Ok($solver)
}

judge : Solver, U64 -> [Open, Broken, Leaves(Term)]
judge = |solver, id| match fact_at(solver, id).terms.drop_if(|{ name, state }| implies(held_of(solver, name), state)) {
	[] => Broken
	[{ name, state }] if !impossible(both(held_of(solver, name), state)) => Leaves({ name, state })
	_ => Open
}

## How many steps it takes until those about a package imply `wanted`.
steps_until : List(Step), Str, State, State -> U64
steps_until = |steps, name, start, wanted| if implies(start, wanted) {
	0
} else {
	steps.fold_until(
		{ count: 0, state: start },
		|{ count, state }, step| {
			next = { count: count + 1, state: if (step.name == name) both(state, step.state) else state }
			if (step.name == name and implies(next.state, wanted)) Break(next) else Continue(next)
		},
	).count
}

## Learns why a broken fact came about, then goes back to where that leaves
## something to conclude about the package `name`.
resolve : Solver, U64 -> Try({ solver : Solver, name : Str }, { solver : Solver, fact : U64 })
resolve = |solver, id| {
	terms = fact_at(solver, id).terms
	counted = terms.map(|term| { term, count: steps_until(solver.steps, term.name, anything, term.state) })
	most = counted.fold({ term: { name: root, state: anything }, count: 0 }, |kept, next| if (next.count > kept.count) next else kept)
	match solver.steps.take_first(most.count).last() {
		Ok(step) if !terms.is_empty() => {
			before = counted.fold(
				steps_until(solver.steps, step.name, step.state, most.term.state),
				|kept, { term, count }| if (term.name != step.name and count > kept) count else kept,
			)
			level = solver.steps.take_first(before).last().map_ok(|earlier| earlier.level) ?? 0
			match step.cause {
				From(cause) if level == step.level => {
					learned = learn(solver, { terms: merged(terms, fact_at(solver, cause).terms, step.name), cause: Both(id, cause) })
					resolve(learned, solver.facts.len())
				}
				_ => {
					kept = solver.steps.keep_if(|earlier| earlier.level <= level)
					back = kept.fold({ ..solver, steps: [], held: Dict.empty(), names: [], chosen: Dict.empty() }, take)
					Ok({ solver: index(back, id), name: step.name })
				}
			}
		}
		_ => Err({ solver, fact: id })
	}
}

## What two facts say together without the conclusion about `name` that links them.
merged : List(Term), List(Term), Str -> List(Term)
merged = |terms, others, name| {
	joined = terms.map(
		|term| match others.find_first(|other| other.name == term.name) {
			Ok(other) => { name: term.name, state: if (term.name == name) either(term.state, other.state) else both(term.state, other.state) }
			Err(_) => term
		},
	)
	joined.concat(others.drop_if(|other| terms.any(|term| term.name == other.name))).drop_if(|{ state, .. }| implies(anything, state))
}

## Chooses the newest release of a package that something needs, starting with
## the one that has the fewest to choose from.
decide : Solver -> [Next({ solver : Solver, name : Str }), Finished]
decide = |solver| {
	open = solver.names.drop_if(|name| held_of(solver, name).absent or solver.chosen.contains(name)).map(
		|name| {
			range = held_of(solver, name).range
			listed = solver.releases.get(name) ?? []
			fitting = listed.keep_if(|release| PubGrub.holds(range, release.version))
			{ name, range, listed, fitting }
		},
	)
	fewest = open.fold(
		Err(NotFound),
		|kept, next| match kept {
			Ok(least) if next.fitting.len() >= least.fitting.len() => kept
			_ => Ok(next)
		},
	)
	match fewest {
		Err(_) => Finished
		Ok({ name, range, listed, fitting }) => match fitting.first() {
			Err(_) => {
				learned = learn(solver, { terms: [{ name, state: { range, absent: Bool.False } }], cause: NoRelease })
				Next({ solver: index(learned, solver.facts.len()), name })
			}
			Ok(release) => {
				# A package that needs itself is for whoever orders the work.
				stated = release.needs.drop_if(|need| need.name == name).fold(
					solver,
					|known, need| {
						terms = [
							{ name, state: { range: span_with(listed, release, need), absent: Bool.False } },
							{ name: need.name, state: not({ range: need.range, absent: Bool.False }) },
						]
						ids = known.about.get(name) ?? []
						if (ids.any(|id| fact_at(known, id).terms == terms)) known else index(learn(known, { terms, cause: Needs }), known.facts.len())
					},
				)
				state = { range: [{ from: release.version, to: following(release.version) }], absent: Bool.False }
				Next({ solver: take(stated, { name, state, level: solver.chosen.len() + 1, cause: Chosen }), name })
			}
		}
	}
}

## The versions around a release whose releases all have the same need, so that
## one fact covers them.
span_with : List(PubGrub.Release), PubGrub.Release, PubGrub.Need -> PubGrub.Versions
span_with = |listed, release, need| {
	# From the newest to the oldest.
	found = listed.fold(
		{ to: end, from: end, done: Bool.False },
		|{ to, from, done }, other| if done {
			{ to, from, done }
		} else if other.needs.contains(need) {
			{ to, from: other.version, done }
		} else if from != end and !PubGrub.older(release.version, from) {
			{ to, from, done: Bool.True }
		} else {
			{ to: other.version, from: end, done }
		},
	)
	[{ from: if (found.done) found.from else first, to: found.to }]
}

explain : Solver, U64 -> Str
explain = |solver, id| Str.join_with(reasons(solver, id, { seen: Set.empty(), lines: [] }).lines, "\n")

## The steps that lead to a fact, each after those it builds on.
reasons : Solver, U64, { seen : Set(U64), lines : List(Str) } -> { seen : Set(U64), lines : List(Str) }
reasons = |solver, id, told| match fact_at(solver, id).cause {
	# The first fact, which only starts the search, explains nothing.
	Both(a, 0) => reasons(solver, a, told)
	Both(a, b) if !told.seen.contains(id) => {
		after = reasons(solver, b, reasons(solver, a, { ..told, seen: told.seen.insert(id) }))
		given = [a, b].drop_if(|cause| is_derived(solver, cause)).map(|cause| say(solver, cause))
		conclusion = say(solver, id)
		line = if (given.is_empty()) "So ${conclusion}." else "Because ${Str.join_with(given, " and ")}, ${conclusion}."
		{ ..after, lines: after.lines.append(line) }
	}
	_ => told
}

is_derived : Solver, U64 -> Bool
is_derived = |solver, id| match fact_at(solver, id).cause {
	Both(_, _) => Bool.True
	_ => Bool.False
}

say : Solver, U64 -> Str
say = |solver, id| {
	{ terms, cause } = fact_at(solver, id)
	named = |{ name, state }| if (name == root) "the plan" else if (state.range == anything.range) name else "${name} ${range_text(state.range)}"
	used = terms.drop_if(|{ state, .. }| state.absent)
	wanted = terms.keep_if(|{ state, .. }| state.absent).map(|{ name, state }| named({ name, state: not(state) }))
	subject = Str.join_with(used.map(named), " and ")
	verb = if (used.len() == 1) "needs" else "need"
	match cause {
		NoRelease => match used.first() {
			Ok({ name, .. }) if (solver.releases.get(name) ?? []).is_empty() => "no source has ${name}"
			_ => "there is no ${subject}"
		}
		_ if !wanted.is_empty() => if (used.is_empty()) "the plan needs ${Str.join_with(wanted, " or ")}" else "${subject} ${verb} ${Str.join_with(wanted, " or ")}"
		_ if used.all(|{ name, .. }| name == root) => "the plan's requirements cannot be met"
		_ => if (used.len() == 1) "${subject} cannot be used" else "${subject} cannot be used together"
	}
}

# Tests, with releases such as "a 1.0.0: b ^1.0.0, c 2.0.0".
solved : Str, List(Str) -> Try(Set(Str), Str)
solved = |wanted, lines| {
	needs = |text| text.split_on(", ").drop_if(|need| need == "").map_try(
		|need| match need.split_on(" ") {
			[name, versions] => PubGrub.range(versions).map_ok(|range| { name, range })
			_ => Err(need)
		},
	)
	releases = lines.fold_try(
		Dict.empty(),
		|all, line| {
			(id, listed) = match line.split_first(": ") {
				Ok({ before, after }) => (before, after)
				Err(_) => (line, "")
			}
			match id.split_on(" ") {
				[name, text] => Ok(all.insert(name, (all.get(name) ?? []).append({ version: PubGrub.version(text)?, needs: needs(listed)? })))
				_ => Err(line)
			}
		},
	)?
	PubGrub.solve(needs(wanted)?, releases).map_ok(|found| found.map(|{ name, version }| "${name} ${PubGrub.version_text(version)}")).map_ok(Set.from_list)
}

# The newest release of `a` needs one of `b` that `c` rules out.
expect solved(
	"a ^1.0.0, c ^1.0.0",
	["a 1.0.0: b ^1.0.0", "a 1.1.0: b ^2.0.0", "b 1.0.0", "b 1.4.0", "b 2.0.0", "c 1.0.0: b ^1.0.0"],
) == Ok(Set.from_list(["a 1.0.0", "b 1.4.0", "c 1.0.0"]))

# The newest that every requirement allows, however releases are listed, and
# comparing numbers: 1.10.0 is newer than 1.9.0.
expect solved(
	"a ^1.0.0, b ^1.0.0, d ^1.0.0",
	["c 1.9.0", "c 1.10.0", "c 2.0.0", "c 1.2.0", "a 1.0.0", "a 1.2.0: c ^1.0.0", "a 1.1.0", "b 1.0.0: c ^1.3.0", "d 1.0.0: e ^1.0.0", "d 1.3.0: e 1.4.0", "e 1.4.0", "e 1.5.0"],
) == Ok(Set.from_list(["a 1.2.0", "b 1.0.0", "c 1.10.0", "d 1.3.0", "e 1.4.0"]))

# An older release of `a`, which has to give way, leaves the others at their newest.
expect solved(
	"a ^1.0.0, b ^1.0.0, c ^1.0.0",
	["a 1.0.0: d ^1.0.0", "a 1.1.0: d ^1.0.0", "a 1.2.0: d ^2.0.0", "b 1.0.0", "b 1.1.0: d ^1.1.0", "c 1.0.0: d 1.1.0", "c 1.1.0: d ^1.0.0", "d 1.1.0", "d 1.2.0", "d 2.0.0"],
) == Ok(Set.from_list(["a 1.1.0", "b 1.1.0", "c 1.1.0", "d 1.2.0"]))

# A package that only a rejected release needs is left out.
expect solved("a ^1.0.0", ["a 1.0.0", "a 1.1.0: b 1.0.0, c 1.0.0", "b 1.0.0: c 2.0.0", "c 1.0.0", "c 2.0.0"]) == Ok(Set.from_list(["a 1.0.0"]))

# `^` promises less before 1.0.0, and nothing but the version itself before 0.1.0.
expect solved("a ^0.2.3, b ^0.0.3", ["a 0.2.4", "a 0.3.0", "b 0.0.3", "b 0.0.4"]) == Ok(Set.from_list(["a 0.2.4", "b 0.0.3"]))

expect solved("a ^1.0.0", ["a 1.0.0: b ^1.0.0", "b 1.0.0: a ^1.0.0"]) == Ok(Set.from_list(["a 1.0.0", "b 1.0.0"]))

expect solved("a ^1.0.0, b ^1.0.0", ["a 1.0.0: c ^1.0.0", "b 1.0.0: c ^2.0.0", "c 1.0.0", "c 2.0.0"]) == Err(
	\\Because b needs c ^2.0.0 and a needs c ^1.0.0, b and a cannot be used together.
	\\Because the plan needs a ^1.0.0, b and the plan cannot be used together.
	\\Because the plan needs b ^1.0.0, the plan's requirements cannot be met.
)

expect solved("a ^1.0.0", ["a 1.0.0: b ^1.0.0", "a 2.0.0"]) == Err(
	\\Because the plan needs a ^1.0.0 and a <2.0.0 needs b ^1.0.0, the plan needs b ^1.0.0.
	\\Because no source has b, the plan's requirements cannot be met.
)
