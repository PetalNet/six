app [run!] { pf: platform "../runtime/main.roc", roc: "0.1.0" }

import pf.Kernel
import Scheduler
import Lock

run! : Str => I32
run! = |command| {
	if command == "cache" {
		_ = Kernel.call!("cache")
		return 0
	}
	if command != "build" and command != "lock" and command != "update" {
		return 2
	}
	if Kernel.call!("restore\t${command}") == "hit" {
		return 0
	}
	if command == "update" {
		_ = Kernel.call!("update-header")
	}
	_ = Kernel.call!("compile")
	lock = Kernel.call!("read-lock")
	if !Lock.valid(lock) {
		_ = Kernel.call!("invalid-lock")
		return 1
	}
	if command != "build" {
		status = Lock.write!(command, lock)
		if command == "update" and status == 0 {
			_ = Kernel.call!("write-header")
		}
		return status
	}
	for line in lock.split_on("\n") {
		if line.starts_with("pending\t") {
			arch = line.split_on("\t").get(2) ?? ""
			_ = Kernel.call!("needs-scan\t${arch}")
			return 1
		}
	}
	var $nodes = []
	var $query = Kernel.call!("plan")
	while $query != "done" {
		graph = if $query.starts_with("@package\t") or $query.starts_with("@scan\t") {
			Lock.graph!(lock, $query)
		} else if $query.starts_with("\t") {
			$query.drop_prefix("\t")
		} else {
			key = Kernel.call!("identify\t${$query}")
			cached = Kernel.call!("lookup\t${key}")
			if cached == "" {
				response = Kernel.call!("choose")
				_ = Kernel.call!("save\t${key}\t+${response}")
				response
			} else cached.drop_prefix("+")
		}
		for line in graph.split_on("\n") {
			if line != "" {
				parts = line.split_on("\t")
				name = parts.first() ?? ""
				if parts.len() != 2 or name == "" {
					_ = Kernel.call!("invalid")
					return 1
				}
				action = parts.last() ?? ""
				if Kernel.call!("declare\t${name}\t${action}") != "shared" {
					$nodes = $nodes.append(name)
				}
			}
		}
		$query = Kernel.call!("next")
	}
	var $tasks = []
	for name in $nodes {
		dependencies = Kernel.call!("inputs\t${name}")
		var $deps = []
		for d in dependencies.split_on(",") {
			if d != "" {
				$deps = $deps.append(U64.from_str(d) ?? crash "invalid producer index")
			}
		}
		$tasks = $tasks.append($deps)
	}
	tasks = $tasks
	var $state = match Scheduler.prepare(tasks) {
		Err(_) => {
			_ = Kernel.call!("invalid")
			return 1
		}
		Ok(s) => s
	}
	_ = Kernel.call!("validated")
	while $state.left != 0 {
		match Scheduler.dispatch($state, 4) {
			Err(_) => {
				_ = Kernel.call!("invalid")
				return 1
			}
			Ok((state, batch)) => {
				for id in batch {
					_ = Kernel.call!("start\t${id.to_str()}")
				}
				completed = Kernel.call!("wait")
				match U64.from_str(completed) {
					Err(_) => return 1
					Ok(id) => {
						$state = Scheduler.finish(state, id)
					}
				}
			}
		}
	}
	_ = Kernel.call!("commit")
	0
}
