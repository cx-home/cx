module code

// handle_registry_test.v — cx-core-code#138: the process-global handle registries under
// concurrent workers. `[par k]` runs k workers on k threads, and each opens and looks up handles
// of its own; before #138 the io table was a bare map + `next_id++` (two workers drew one id,
// a register raced a map grow), which crashed the #138 repro at k=8 and answered wrong at k=28.

const hr_workers = 28
const hr_per_worker = 2000

fn hr_io_worker(w int) int {
	mut bad := 0
	mut ids := []int{cap: hr_per_worker}
	for i in 0 .. hr_per_worker {
		ids << io_register(&IoHandle{
			path: 'w${w}-${i}'
		})
	}
	for i, id in ids {
		h := io_lookup(id) or {
			bad++
			continue
		}
		if h.path != 'w${w}-${i}' {
			bad++
		}
	}
	return bad
}

// Every worker's handles answer as that worker's, under the ids it was given.
fn test_io_registry_concurrent_workers_keep_their_own_handles() {
	mut ts := []thread int{}
	for w in 0 .. hr_workers {
		ts << spawn hr_io_worker(w)
	}
	bad := ts.wait()
	mut total := 0
	for b in bad {
		total += b
	}
	assert total == 0
}

fn hr_add_worker(r &HandleRegistry, w int) []int {
	mut reg := unsafe { r }
	mut ids := []int{cap: hr_per_worker}
	for _ in 0 .. hr_per_worker {
		ids << reg.add(voidptr(r))
	}
	return ids
}

// Ids drawn by concurrent workers are distinct and dense: 1 .. workers*per_worker.
fn test_handle_registry_ids_unique_under_concurrent_add() {
	mut r := new_handle_registry()
	mut ts := []thread []int{}
	for w in 0 .. hr_workers {
		ts << spawn hr_add_worker(r, w)
	}
	all := ts.wait()
	mut seen := map[int]bool{}
	for ids in all {
		for id in ids {
			assert id !in seen
			seen[id] = true
		}
	}
	assert seen.len == hr_workers * hr_per_worker
	assert r.len() == hr_workers * hr_per_worker
	for id in 1 .. hr_workers * hr_per_worker + 1 {
		assert id in seen
	}
}

fn test_handle_registry_get_or_put_keeps_the_first() {
	mut r := new_handle_registry()
	a := &IoHandle{
		path: 'a'
	}
	b := &IoHandle{
		path: 'b'
	}
	first := r.get_or_put(0, voidptr(a))
	second := r.get_or_put(0, voidptr(b))
	assert first == voidptr(a)
	assert second == voidptr(a)
	assert r.get(7) == unsafe { nil }
	r.remove(0)
	assert r.get(0) == unsafe { nil }
}

// cx-private#1923: a thread's last-lookup cache answers a repeat lookup without the lock, and
// never a removed entry or another registry's entry under the same id
fn test_handle_registry_thread_cache_never_answers_stale() {
	mut a := new_handle_registry()
	mut b := new_handle_registry()
	x := &IoHandle{
		path: 'x'
	}
	y := &IoHandle{
		path: 'y'
	}
	ia := a.add(voidptr(x))
	ib := b.add(voidptr(y))
	assert ia == ib // both tables start at 1
	assert a.get(ia) == voidptr(x)
	assert a.get(ia) == voidptr(x) // the cached answer
	assert b.get(ib) == voidptr(y) // same id, the other table
	assert a.get(ia) == voidptr(x)
	a.remove(ia)
	assert a.get(ia) == unsafe { nil }
	assert b.get(ib) == voidptr(y)
}
