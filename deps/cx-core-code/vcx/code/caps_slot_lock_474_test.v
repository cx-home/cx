module code

// caps_slot_lock_474_test.v — https://github.com/cx-home/cx-core-code/issues/474
// slice S4a. The thread's capability slot was kept alive for the collector
// by a process map written under a lock: every narrowing (caps_tl_set) and
// every restore to an empty slot (caps_tl_restore(caps_tl_off)) took
// g_tl_caps_roots_lock and wrote the map, so a call of a def with [effects]
// took the lock twice (the audit:emit route, pc474-p3a's S3c samples). A
// thread now registers ONE root cell once and later narrowings and restores
// store into that cell without the lock. The cell is dropped when the thread
// ends (caps_thread_unadopt). What the collector sees is unchanged: a set
// that only the slot holds stays alive.

struct CslOwner {
	n int
}

fn csl_owner() voidptr {
	return voidptr(&CslOwner{
		n: 2
	})
}

fn csl_lock_takes(allowed []string, owner voidptr, n int) u64 {
	t0 := C.atomic_load_u64(&g_caps_roots_lock_takes)
	for _ in 0 .. n {
		s := caps_push_effects_narrowed(allowed, owner)
		caps_restore(s)
	}
	return C.atomic_load_u64(&g_caps_roots_lock_takes) - t0
}

// red on f043ed71d: 20,000 takes (a set and a delete a call)
fn test_ten_thousand_narrowings_take_the_roots_lock_at_most_twice() {
	caps_set_all()
	effects_trace_disable()
	owner := csl_owner()
	allowed := ['clock', 'read']
	// under the process grant: the slot is empty between calls (the emit1 loop)
	t := csl_lock_takes(allowed, owner, 10_000)
	println('474 S4a read: 10,000 narrowings under the process grant took the roots lock ${t} times')
	assert t <= 2, '10,000 narrowings under the process grant took the roots lock ${t} times'
	// under a caller that is itself a narrowing: the slot is never empty
	outer := caps_push_effects_narrowed(['clock', 'read', 'write'], csl_owner())
	tn := csl_lock_takes(allowed, owner, 10_000)
	caps_restore(outer)
	println('474 S4a read: 10,000 narrowings under a narrowed caller took the roots lock ${tn} times')
	assert tn <= 2, '10,000 narrowings under a narrowed caller took the roots lock ${tn} times'
	caps_set_empty()
}

// the program form: a def with [effects] called 10,000 times on the walker
fn test_a_def_with_effects_called_ten_thousand_times_takes_the_lock_at_most_twice() {
	caps_set_all()
	effects_trace_disable()
	prog := "[?lib 'cx-stdlib/time' as=time]
[?def tick impure [effects [clock]] (\$i) [+ \$i [?if [> [\$time:monotonic-now] 0] [then 0] [else 1]]]]
[\$sum [?for [in \$i [\$range 1 10000]] [yield [\$tick \$i]]]]"
	t0 := C.atomic_load_u64(&g_caps_roots_lock_takes)
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '50005000', got
	t := C.atomic_load_u64(&g_caps_roots_lock_takes) - t0
	println('474 S4a read: 10,000 calls of a def with [effects] took the roots lock ${t} times')
	assert t <= 2, '10,000 calls of a def with [effects] took the roots lock ${t} times'
	caps_set_empty()
}

fn csl_churn(round int) int {
	mut keep := []string{}
	for i in 0 .. 20_000 {
		keep << 'csl-churn-${round}-${i}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
	}
	return keep.len
}

// green before and after: a narrowed set that ONLY the slot holds (no caller
// set to keep a memo on: the deny-all grant) survives collections with churn,
// and a second narrowing reads it through caps_cur (the flow act's SIGBUS case)
fn test_a_set_only_the_slot_holds_survives_a_collection() {
	caps_set_empty()
	effects_trace_disable()
	owner := csl_owner()
	s1 := caps_push_effects_narrowed(['clock'], owner)
	held := caps_cur()
	assert held != unsafe { nil }
	for r in 0 .. 3 {
		gc_collect()
		_ := csl_churn(r)
	}
	gc_collect()
	p := unsafe { &CapSet(caps_cur()) }
	assert voidptr(p) == held
	assert p.narrowed_by == owner
	assert p.narrowed_list == ['clock']
	assert p.memo_depth == 1
	s2 := caps_push_effects_narrowed(['clock'], csl_owner())
	q := unsafe { &CapSet(caps_cur()) }
	assert q.narrowed_from == held
	caps_restore(s2)
	caps_restore(s1)
	assert !g_tl_caps_on
}

fn csl_thread_body(done chan bool) {
	s := caps_push_effects_narrowed(['clock'], csl_owner())
	caps_restore(s)
	caps_thread_unadopt()
	done <- true
}

// a thread that narrowed and ended leaves no root cell behind
fn test_an_ended_thread_leaves_no_root_cell() {
	caps_set_all()
	effects_trace_disable()
	n0 := csl_roots_len()
	done := chan bool{cap: 4}
	mut ts := []thread{}
	for _ in 0 .. 4 {
		ts << spawn csl_thread_body(done)
	}
	ts.wait()
	n1 := csl_roots_len()
	println('474 S4a read: root cells before ${n0}, after 4 threads ended ${n1}')
	assert n1 == n0, 'root cells ${n0} -> ${n1} after 4 threads narrowed and ended'
	caps_set_empty()
}

fn csl_roots_len() int {
	mut l := unsafe { g_tl_caps_roots_lock }
	l.rlock()
	n := g_tl_caps_roots.len
	l.runlock()
	return n
}
