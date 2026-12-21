module code

import cx

// compiled_yield_cache_test.v — cx-private#1923, sql-roundtrips on k cores. A
// walker-iterated [?for]'s impure yield (compiled_effects.v, cx-examples#302)
// looked its compiled body up under ONE process-wide mutex on every item, so `[par]`
// workers running the same yield took turns at the lock: at k = 8 a quarter of the
// run's samples sat in compiled_yield_of's mutex wait and wake (1,000,000 statements,
// box-2, Time Profiler). A thread now finds the yield it ran last in its own slot,
// lock-free, while the cache it came from is unchanged; a miss, a new entry or a
// reset still goes through the lock and the shared cache.

fn yield_cache_probe() (voidptr, cx.ProgramNode) {
	prog := cx.parse_program('[\$string [+ 1 2]]') or { panic('parse: ${err}') }
	key := yield_key(prog.body)
	assert !isnil(key), 'the probe yield has no key'
	return key, prog.body
}

fn test_a_cached_yield_is_found_without_the_lock_on_every_thread() {
	key, expr := yield_cache_probe()
	sc := &Scope{}
	want := compiled_yield_of(key, expr, sc)
	locks0 := compiled_yield_locked_lookups()
	mut ths := []thread int{}
	for _ in 0 .. 8 {
		ths << spawn fn (key voidptr, expr cx.ProgramNode, sc &Scope, want &CompiledDef) int {
			mut same := 0
			for _ in 0 .. 20_000 {
				if compiled_yield_of(key, expr, sc) == want {
					same++
				}
			}
			return same
		}(key, expr, sc, want)
	}
	mut same := 0
	for t in ths {
		same += t.wait()
	}
	assert same == 8 * 20_000, 'a lookup answered another body: ${same} of ${8 * 20_000}'
	locked := compiled_yield_locked_lookups() - locks0
	// each thread takes the lock once at most, to read the shared entry into its slot
	assert locked <= 8, '${locked} of ${8 * 20_000} lookups took the lock'
}

fn test_a_reset_is_seen_by_a_thread_that_holds_the_yield_in_its_slot() {
	key, expr := yield_cache_probe()
	sc := &Scope{}
	_ := compiled_yield_of(key, expr, sc)
	_ := compiled_yield_of(key, expr, sc)
	locks0 := compiled_yield_locked_lookups()
	_ := compiled_yield_of(key, expr, sc)
	assert compiled_yield_locked_lookups() == locks0, 'a repeat lookup on one thread took the lock'
	compiled_caches_reset()
	_ := compiled_yield_of(key, expr, sc)
	assert compiled_yield_locked_lookups() > locks0, 'after a reset the slot answered without the shared cache'
	// another scope for the same expression is another entry, never the slot's
	other := &Scope{}
	locks1 := compiled_yield_locked_lookups()
	_ := compiled_yield_of(key, expr, other)
	assert compiled_yield_locked_lookups() > locks1, 'another scope was answered from the slot'
}
