module code

// fused_closure_release_test.v — cx-platform-store#93: a fused pass's closure is released when
// the pass returns.
//
// Every pass that splits its rows over workers hands them a closure of what it reads and writes
// (fw_run, fw_run_pass, fw_run_part, fm_run: `fw_run(t, fn [parts, out, …] (w int) { … })`). V
// keeps a closure's captured values in a block the collector never frees (memdup_uncollectable:
// the only word naming it is in the closure's own page, which the collector does not read) until
// the closure is destroyed — and nothing destroyed a closure passed as an argument. So each pass
// left its captured arrays live for the life of the process. box-p (arm64), kit m94a (core
// 428893c1, store e3d00530), a store daemon over 1 M orders, VGC_GCTRACE=1: the grouped join
// `SELECT c.city, count(*), sum(o.total) FROM orders o JOIN customers c … GROUP BY c.city` run
// 200 times in one session left 113 MB marked (119 MB with -d vgc_rootdiag, 61 MB of it and
// 722,053 objects under g_closure) and 279 MB resident, from 100 MB; with CX_FUSED_GROUP_FOLD=0
// 6,645 MB marked and 14.7 GB resident — 33 MB a statement.
//
// Now the pass releases its closure once every part has returned (fw_release). Here: 200 passes,
// each capturing a fresh 1 MB array, leave the heap where it was — through each entry and with
// the pool off (the spawned path).

fn fcr_live_mb() i64 {
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size - u.free_bytes) >> 20
}

fn fcr_plain(i int) {
	_ = i
}

@[noinline]
fn fcr_pass(kind int, t int, mut sums []i64) {
	a := []u8{len: 1 << 20, init: u8(index)}
	match kind {
		0 {
			fw_run(t, fn [a, mut sums] (w int) {
				sums[w] += i64(a[w + 1])
			})
		}
		1 {
			fw_run_pass(t, fn [a, mut sums] (w int) {
				sums[w] += i64(a[w + 1])
			})
		}
		2 {
			fw_run_part(t, fn [a, mut sums] (w int) {
				sums[w] += i64(a[w + 1])
			})
		}
		else {
			fm_run(t, fn [a, mut sums] (w int) {
				sums[w] += i64(a[w + 1])
			})
		}
	}
}

fn fcr_entries(what string) {
	names := ['fw_run', 'fw_run_pass', 'fw_run_part', 'fm_run']
	for kind in 0 .. 4 {
		for t in [1, 4] {
			mut sums := []i64{len: 4}
			before := fcr_live_mb()
			for _ in 0 .. 200 {
				fcr_pass(kind, t, mut sums)
			}
			grew := fcr_live_mb() - before
			for w in 0 .. t {
				assert sums[w] == 200 * i64(w + 1), '${what} ${names[kind]} t=${t}: part ${w} ran ${sums[w]}'
			}
			assert grew < 32, '${what} ${names[kind]} t=${t}: 200 passes, each capturing 1 MB, left ${grew} MB live'
		}
	}
}

fn test_a_pass_on_the_kept_workers_releases_its_closure() {
	fcr_entries('pool')
}

fn test_a_pass_that_spawns_releases_its_closure() {
	g_fw_pool_off = true
	g_fw_part_off = true
	g_fw_pass_off = true
	g_fm_pool_off = true
	defer {
		g_fw_pool_off = false
		g_fw_part_off = false
		g_fw_pass_off = false
		g_fm_pool_off = false
	}
	fcr_entries('spawned')
}

fn test_a_plain_function_and_a_closure_run_twice_are_left_alone() {
	// a function that is no closure: nothing to release
	fw_run(4, fcr_plain)
	fw_run_pass(1, fcr_plain)
	// a part's own pass (the pool is busy: it spawns) releases its own closure only
	mut sums := []i64{len: 4}
	fw_run(4, fn [mut sums] (w int) {
		mut inner := []i64{len: 2}
		fw_run(2, fn [mut inner] (k int) {
			inner[k] = k + 1
		})
		sums[w] = inner[0] + inner[1]
	})
	assert sums == [i64(3), 3, 3, 3]
}
