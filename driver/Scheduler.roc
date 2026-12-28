Scheduler := [].{
	State : { waiting : List(U64), children : List(List(U64)), ready : List(U64), running : List(U64), left : U64 }

	prepare : List(List(U64)) -> Try(State, [Cycle])
	prepare = |tasks| {
		var $children = tasks.map(|_| [])
		var $waiting = []
		var $ready = []
		for deps in tasks {
			id = $waiting.len()
			if deps.is_empty() {
				$ready = $ready.append(id)
			}
			$waiting = $waiting.append(deps.len())
			for dep in deps {
				old = $children.get(dep) ?? []
				$children = $children.set(dep, old.append(id)) ?? []
			}
		}
		initial = { waiting: $waiting, children: $children, ready: $ready, running: [], left: tasks.len() }
		var $probe = initial
		while $probe.left != 0 {
			match dispatch($probe, 1) {
				Err(_) => return Err(Cycle)
				Ok((s, batch)) => {
					$probe = finish(s, batch.first() ?? 0)
				}
			}
		}
		Ok(initial)
	}

	dispatch : State, U64 -> Try((State, List(U64)), [Cycle])
	dispatch = |state, slots| {
		batch = state.ready.take_first(slots - state.running.len())
		running = state.running.concat(batch)
		if running.is_empty() and state.left != 0 {
			return Err(Cycle)
		}
		Ok((
			{
				waiting: state.waiting,
				children: state.children,
				left: state.left,
				ready: state.ready.drop_first(batch.len()),
				running,
			},
			batch,
		))
	}

	finish : State, U64 -> State
	finish = |state, id| {
		var $waiting = state.waiting
		var $ready = state.ready
		for child in (state.children.get(id) ?? []) {
			count = ($waiting.get(child) ?? 0) - 1
			$waiting = $waiting.set(child, count) ?? []
			if count == 0 {
				$ready = $ready.append(child)
			}
		}
		{ children: state.children, waiting: $waiting, ready: $ready, running: state.running.drop_if(|n| n == id), left: state.left - 1 }
	}
}

expect {
	graph = [[1, 2], [], []]
	match Scheduler.prepare(graph) {
		Err(_) => Bool.False
		Ok(s) => {
			(start, batch) = Scheduler.dispatch(s, 2) ?? (s, [])
			mid = Scheduler.finish(start, 2)
			batch == [1, 2] and mid.ready.is_empty() and Scheduler.finish(mid, 1).ready == [0]
		}
	}
}

expect {
	Scheduler.prepare([[1], [0], []]) == Err(Cycle)
}
