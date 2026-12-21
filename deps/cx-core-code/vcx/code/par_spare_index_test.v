module code

// par_spare_index_test.v — https://github.com/cx-home/cx-examples/issues/249: a [par] worker gives its index in the
// per-thread spare tables (g_ru_spares, g_ftab_pool, g_nbuf_pool, …) back at its end. An index was taken for good:
// each [par] map's new workers took new ones, the 257th thread of a process had none (ru_spare_slot -1: no spare
// block, no kept buffer table), and the tables were written end to end — mandelbrot 16000 interpreted on box-2
// (250 maps of 28 workers) dirtied 19 more 16 KB pages of the cli's __DATA after ten maps than after none.

// the tables' entries by address: this file reads a length of 0 for a checked
// index of the tables (V panic: fixed array index out of range (index: 0, len: 0))
fn psi_rec(e int) &RecSpares {
	base := unsafe { &RecSpares(voidptr(&g_rec_spares)) }
	return unsafe { base + e }
}

fn psi_seq(i int) &SeqSpare {
	base := unsafe { &SeqSpare(voidptr(&g_seq_spares)) }
	return unsafe { base + i }
}

fn psi_ftab(e int) &FtabStack {
	base := unsafe { &FtabStack(voidptr(&g_ftab_pool)) }
	return unsafe { base + e }
}

fn psi_nbuf(e int) &NbufStack {
	base := unsafe { &NbufStack(voidptr(&g_nbuf_pool)) }
	return unsafe { base + e }
}

fn psi_worker(out chan int, mark bool) {
	par_worker_begin()
	ix := ru_spare_slot()
	if mark && ix >= 0 {
		// what a worker's runs leave in its entries
		mut rs := psi_rec(ix / ru_spare_stride)
		rs.n = 3
		mut ss := psi_seq(ix)
		ss.cap = 7
		mut ft := psi_ftab(ix / ru_spare_stride)
		ft.n = 1
		mut nb := psi_nbuf(ix / ru_spare_stride)
		nb.n = 1
	}
	par_worker_end()
	out <- ix
}

fn psi_one(mark bool) int {
	out := chan int{cap: 1}
	t := spawn psi_worker(out, mark)
	ix := <-out
	t.wait()
	return ix
}

fn test_a_worker_past_the_table_s_256_threads_has_an_index() {
	mut top := 0
	for k in 0 .. 3 * ru_spare_threads {
		ix := psi_one(false)
		assert ix >= 0, 'worker ${k} got no index (ru_spare_slot ${ix})'
		if ix > top {
			top = ix
		}
	}
	// one worker at a time: they share one index, beside the few this process's other threads hold
	assert top / ru_spare_stride < 8, 'workers one at a time reached entry ${top / ru_spare_stride}'
}

fn test_the_next_worker_finds_the_entries_empty() {
	a := psi_one(true)
	assert a >= 0
	b := psi_one(false)
	assert b == a, 'the next worker took ${b}, the ended one held ${a}'
	e := a / ru_spare_stride
	rs := psi_rec(e)
	ss := psi_seq(a)
	ft := psi_ftab(e)
	nb := psi_nbuf(e)
	assert rs.n == 0
	assert ss.cap == 0
	assert ft.n == 0
	assert nb.n == 0
}

fn psi_hold(out chan int, release chan bool) {
	par_worker_begin()
	out <- ru_spare_slot()
	_ := <-release
	par_worker_end()
}

fn test_workers_alive_together_hold_different_indexes() {
	out := chan int{cap: 28}
	release := chan bool{cap: 28}
	mut ts := []thread{}
	for _ in 0 .. 28 {
		ts << spawn psi_hold(out, release)
	}
	mut seen := map[int]bool{}
	for _ in 0 .. 28 {
		ix := <-out
		assert ix >= 0
		assert ix !in seen, 'two live workers hold index ${ix}'
		seen[ix] = true
	}
	for _ in 0 .. 28 {
		release <- true
	}
	ts.wait()
}
