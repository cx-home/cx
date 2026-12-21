module store

import cx
import cxstore
import os
import time

// distributed_store.md §5.2 (decision 95 (a), cx-platform-fabric#5): the node's
// group log flushes `full` by default; `[xsp [group log-durability=barrier]]`
// names the barrier flush (macOS F_BARRIERFSYNC: ordered and crash-consistent,
// the last appends may be lost on power loss), the setting that matches the
// references' synced writes in the comparison rows. Anything else is refused.

struct NoNet {}

fn (mut t NoNet) send(to u32, payload []u8) {}

fn ld_parse(attr string) string {
	src := '[group name=g node=1 mount=m tenant=t dir="/tmp/g"${attr} [voter id=1 did="did:key:z1"]]'
	doc := cx.parse(src) or { return 'unparsed: ${err.msg()}' }
	g := svc_parse_xsp_group(doc.elements[0].element()) or { return err.msg() }
	return 'ok ${g.log_durability.name()}'
}

fn test_the_group_log_durability_is_full_by_default_barrier_by_name_and_nothing_else() {
	assert ld_parse('') == 'ok full'
	assert ld_parse(' log-durability=full') == 'ok full'
	assert ld_parse(' log-durability=barrier') == 'ok barrier'
	e := ld_parse(' log-durability=none')
	assert e.contains('log-durability is full or barrier'), e
	e2 := ld_parse(' log-durability=fast')
	assert e2.contains('log-durability is full or barrier'), e2
}

// ld_flushes proposes n entries on a one-voter group whose log flushes at
// `level`; the device flushes made, by kind (full, barrier)
fn ld_flushes(tag string, level cxstore.Durability, n int) (u64, u64) {
	root := os.join_path(os.temp_dir(), 'cx_grp_ld_${tag}_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut h := group_host_open_flushed(1, root, GrpCfg{}, level, NoNet{}, fn (g string, e GrpEntry) string {
		return ''
	}) or { panic(err) }
	h.add_group('g', [u32(1)], 0)
	h.start()
	defer {
		h.stop()
	}
	limit := time.now().add(3 * time.second)
	for time.now() < limit {
		if st := h.status('g') {
			if st.leaseholder {
				break
			}
		}
		time.sleep(10 * time.millisecond)
	}
	full0 := cxstore.sync_count_full()
	bar0 := cxstore.sync_count_barrier()
	for i in 0 .. n {
		h.propose('g', 'e${i}'.bytes(), 5 * time.second) or { panic('propose ${i}: ${err.msg()}') }
	}
	return cxstore.sync_count_full() - full0, cxstore.sync_count_barrier() - bar0
}

fn test_a_barrier_group_log_makes_barrier_flushes_and_no_full_flush() {
	$if macos {
		ff, fb := ld_flushes('full', .full, 20)
		assert ff >= 1 && fb == 0, 'full: ${ff} full, ${fb} barrier'
		bf, bb := ld_flushes('barrier', .barrier, 20)
		assert bf == 0 && bb >= 1, 'barrier: ${bf} full, ${bb} barrier'
	}
}
