module code

// compiled_spare_pad_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28], cx interpreted vs Python 3.12 Pool(28)): the
// per-thread spare tables (g_ru_spares, g_ru_spares2, g_kf_spares, g_fold_bufs)
// are written at every spare take and put — a flips call, a rotation. With one
// 16 B entry per thread side by side, eight threads wrote one 128 B line, and
// under 28 threads the same instructions cost several times the cycles
// (perf-297g 11-26: N=11 [par 28] user time 3.7-4.2x eleven one-thread N=10
// runs, samples spread over every function). Each thread's entry has a cache
// line of its own.

fn spare_pad_ix(ch chan int) {
	ch <- ru_spare_slot()
}

fn test_each_thread_spare_entry_is_on_a_cache_line_of_its_own() {
	ch := chan int{cap: 8}
	mut ts := []thread{}
	for _ in 0 .. 8 {
		ts << spawn spare_pad_ix(ch)
	}
	ts.wait()
	mut ixs := []int{}
	for _ in 0 .. 8 {
		ixs << <-ch
	}
	ixs << ru_spare_slot()
	mut seen := 0
	for i, a in ixs {
		if a < 0 {
			continue
		}
		seen++
		for j, b in ixs {
			if i == j || b < 0 {
				continue
			}
			assert a != b, 'two threads share spare index ${a}: ${ixs}'
			pa := u64(voidptr(unsafe { &g_ru_spares[a] }))
			pb := u64(voidptr(unsafe { &g_ru_spares[b] }))
			d := if pa > pb { pa - pb } else { pb - pa }
			assert d >= 128, 'spare entries ${a} and ${b} are ${d} B apart (a 128 B line holds both): ${ixs}'
			qa := u64(voidptr(unsafe { &g_kf_spares[a] }))
			qb := u64(voidptr(unsafe { &g_kf_spares[b] }))
			e := if qa > qb { qa - qb } else { qb - qa }
			assert e >= 128, 'kernel spare entries ${a} and ${b} are ${e} B apart: ${ixs}'
		}
	}
	assert seen >= 2, 'fewer than two threads got a spare index: ${ixs}'
}
