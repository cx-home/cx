module code

// crun_scrub_due_test.v — the outermost compiled run's entry scrub is paid by
// allocation and collection at each stack position the walker enters from,
// not at every change of position (https://github.com/cx-home/cx-core-code/issues/385,
// design https://github.com/cx-home/cx-core-code/issues/371#issuecomment-7518033304 C3).
// cx_crun_scrub_due kept ONE position a thread: the connector walk's walker
// enters compiled defs from hundreds of depths (270 entry frames in 615 entries
// over two pages), so every entry was "a new position" and scrubbed 16 KB (89
// scrubs and 20 mincore calls a page of the walk-only row, 10.2 % of the
// optimized build's CPU). The thread now keeps the stack range its entry scrubs
// zeroed since its allocation and collection marks, and an entry inside it is
// due on the #296 standard alone (crun_dead_stack_test.v keeps #286's planted
// word and #296's counts).

// crun_due_enter_at opens and closes an outermost compiled run `depth` frames
// below its caller, with no allocation: two depths are two entry positions.
@[noinline]
fn crun_due_enter_at(depth int) int {
	mut pad := [192]u8{}
	pad[depth % 192] = u8(depth)
	if depth > 0 {
		return crun_due_enter_at(depth - 1) + int(pad[depth % 192])
	}
	crun_outer_enter()
	C.cx_crun_leave()
	return int(pad[0])
}

fn test_entries_at_two_alternating_depths_with_no_allocation_scrub_once_a_position() {
	C.cx_crun_count_set(1)
	e0 := C.cx_crun_outer()
	s0 := C.cx_crun_scrubs()
	a0 := gc_thread_allocated()
	g0 := gc_cycles()
	mut t := 0
	for i in 0 .. 10000 {
		t += crun_due_enter_at(if i % 2 == 0 { 2 } else { 6 })
	}
	entries := C.cx_crun_outer() - e0
	scrubs := C.cx_crun_scrubs() - s0
	alloc := gc_thread_allocated() - a0
	cycles := gc_cycles() - g0
	C.cx_crun_count_set(0)
	assert t == 120000
	assert entries == 10000, '${entries} outermost entries, not 10,000'
	assert alloc < 64 * 1024, 'the loop allocated ${alloc} B: not the no-allocation loop this test needs'
	assert cycles == 0, '${cycles} collections in a loop that allocates nothing'
	assert scrubs <= 16, '${scrubs} entry scrubs for 10,000 outermost entries at two alternating stack positions with no allocation and no collection (cx-core-code#385: due at every change of position)'
}

// The walk row's shape: entries from 40 depths a few hundred bytes apart, in
// turn, with no allocation — 40 positions, more than any fixed set of kept
// positions holds.
fn test_entries_from_forty_depths_in_turn_with_no_allocation_scrub_a_few_times() {
	C.cx_crun_count_set(1)
	e0 := C.cx_crun_outer()
	s0 := C.cx_crun_scrubs()
	a0 := gc_thread_allocated()
	g0 := gc_cycles()
	mut t := 0
	for i in 0 .. 10000 {
		t += crun_due_enter_at(i % 40)
	}
	entries := C.cx_crun_outer() - e0
	scrubs := C.cx_crun_scrubs() - s0
	alloc := gc_thread_allocated() - a0
	cycles := gc_cycles() - g0
	C.cx_crun_count_set(0)
	assert t > 0
	assert entries == 10000, '${entries} outermost entries, not 10,000'
	assert alloc < 64 * 1024, 'the loop allocated ${alloc} B: not the no-allocation loop this test needs'
	assert cycles == 0, '${cycles} collections in a loop that allocates nothing'
	assert scrubs <= 16, '${scrubs} entry scrubs for 10,000 outermost entries from 40 stack depths in turn with no allocation and no collection (cx-core-code#385)'
}

// The walker's own shape: a [?reduce] whose step is an impure def (it runs on
// the walker) calls a compiled def at one depth on even steps and two frames
// deeper on odd ones — the connector walk's alternating entries. The walker
// allocates a little a step (~140 B), so the bound is the rule's own at two
// positions: one scrub a position, one more a collection and one more a
// megabyte at each.
fn test_a_walker_loop_entering_a_compiled_def_at_two_depths_scrubs_per_need() {
	if compiled_off_skip(@FN) {
		return
	}
	caps_set_all()
	effects_trace_disable()
	prog := '[?def leaf (\$x) [?let [= \$y [+ \$x 1]] [* \$y 2]]]\n[?def st impure (\$acc \$i) [?if [= [% \$i 2] 0] [then [+ \$acc [\$leaf \$i]]] [else [+ \$acc [+ 1 [+ 1 [\$leaf \$i]]]]]]]\n[?reduce [\$range 1 10000] [using \$st] [init 0]]'
	C.cx_crun_count_set(1)
	e0 := C.cx_crun_outer()
	s0 := C.cx_crun_scrubs()
	a0 := gc_thread_allocated()
	g0 := gc_cycles()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	alloc := gc_thread_allocated() - a0
	cycles := gc_cycles() - g0
	entries := C.cx_crun_outer() - e0
	scrubs := C.cx_crun_scrubs() - s0
	C.cx_crun_count_set(0)
	assert got.trim_space() == '100040000', got
	assert entries >= 10000, 'the leaf did not open an outermost compiled run at each step (${entries} entries)'
	due := 2 * (u64(cycles) + alloc / u64(1024 * 1024) + 1) + 2
	assert scrubs <= 16 && scrubs <= due, '${scrubs} entry scrubs for ${entries} outermost compiled runs entered by the walker at two alternating depths (${alloc} B, ${cycles} collections; the rule at two positions allows ${due}; cx-core-code#385)'
}
