module store

// cx-private#2037 row W2 (64 writers, 10 M aggregates, a flush per ack): a
// stream's first touch on a handle after a reopen reads its head entry from the
// store's packs, and that read ran under the handle's jmu and the store's
// op-lock — one writer at a time on the device, 44 % of the writers' on-CPU
// time (issuecomment-7314238432; page-cache-warm against cold ~2.2x ops). The
// index blocks its lookup reads and the entry's own bytes are now read into
// the page cache with neither lock held, so
// the first touches of the writers on one handle read side by side; the head
// read under the locks, which follows, decides the append as before.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

fn jfw_append(j cx.Node, stream string, i int, level string) string {
	ev := (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string(level)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn jfw_writer(j cx.Node, w int, writers int, n int) []string {
	mut bad := []string{}
	for k := w; k < n; k += writers {
		e := jfw_append(j, 'agg-${k}', 1, 'full')
		if e != '' {
			bad << e
		}
	}
	return bad
}

fn jfw_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn test_first_touches_read_their_heads_side_by_side_off_the_locks_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_warm_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 64
	writers := 8
	j := jfw_open(root)
	// the load seals its log into packs every few objects, so the streams'
	// head entries are in packs when the store is opened again — where a
	// loaded store's are (the default seal point is 16,384 objects)
	id0 := jrn_handle_of(j) or { panic('handle') }
	j0 := journal_lookup(id0) or { panic('journal') }
	mut ms0 := store_lookup(j0.store_id) or { panic('store') }
	assert ms0.obj_pack != unsafe { nil }
	ms0.obj_pack.set_active_seal(8)
	for k in 0 .. n {
		assert jfw_append(j, 'agg-${k}', 0, 'none') == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := jfw_open(root)
	id := jrn_handle_of(j2) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	mut msh := store_lookup(jj.store_id) or { panic('store') }
	assert msh.obj_pack != unsafe { nil } && msh.obj_pack.pack_count() > 0, 'the reopened store holds no pack: the head entries are not on the read path this test is about'
	assert jj.named.len == 0
	stdatomic.store_u64(&g_jrn_warm_reads, 0)
	stdatomic.store_u64(&g_jrn_warm_peak, 0)
	cxstore.pack_warm_reset()
	pack_reads0 := cxstore.pack_reads()
	pre0 := stdatomic.load_u64(&g_jrn_pre_heads)
	// each off-lock read lasts 20 ms here: eight writers' reads overlap only
	// if the handle's jmu and the store's op-lock are let go for them
	g_jrn_warm_test_ns = 20 * time.millisecond
	stdatomic.store_u64(&g_jrn_warm_test_slept, 0)
	t0 := time.sys_mono_now()
	mut ts := []thread []string{}
	for w in 0 .. writers {
		ts << spawn jfw_writer(j2, w, writers, n)
	}
	mut bad := []string{}
	for t in ts {
		bad << t.wait()
	}
	wall_ns := time.sys_mono_now() - t0
	wall_ms := wall_ns / 1_000_000
	g_jrn_warm_test_ns = 0
	slept := stdatomic.load_u64(&g_jrn_warm_test_slept)
	assert bad.len == 0, '${bad.len} of ${n} appends refused, first: ${bad[0] or { '' }}'
	reads := stdatomic.load_u64(&g_jrn_warm_reads)
	peak := stdatomic.load_u64(&g_jrn_warm_peak)
	// a head still in the log's unsealed tail is in memory and is not read
	assert reads >= u64(n / 2) && reads <= u64(n), '${reads} of ${n} first touches read their head entry off the locks'
	assert peak >= 4, 'at most ${peak} of ${writers} writers read a head at once: the read is still serialized'
	// and what they read was the entry: the pack's index record of the head
	// was in the stretch read off the lock, and the entry it names after it
	_, found := cxstore.pack_warm_counts()
	assert found * 10 >= reads * 9, 'the head entry was found and read off the locks for ${found} of ${reads} first touches'
	// and the head each load took was the one decoded from that entry, off the
	// locks too: under the store's lock the load read the head alias alone
	// (the doc's decode, render and parse were ~70 us of an append under it)
	pre := stdatomic.load_u64(&g_jrn_pre_heads) - pre0
	assert pre * 10 >= found * 9, '${pre} of ${found} loads took the head their first touch decoded off the locks'
	// and the head read under the locks then reads no pack: the entry's object
	// was kept as read (it is verified against its address), so neither the
	// pack's index block nor its entry is touched through the mapping
	pack_reads1 := cxstore.pack_reads() - pack_reads0
	assert pack_reads1 * 5 <= reads, '${pack_reads1} lookups in the packs under the store\'s lock for ${reads} first touches whose entries were read off it'
	// one at a time the reads alone would take their own summed time: the wall stays
	// under three quarters of it (https://github.com/cx-home/cx-platform-store/issues/205:
	// the sum is measured, so a loaded box's longer sleeps lengthen both sides)
	assert slept >= u64(reads) * u64(20 * time.millisecond), 'the ${reads} test reads slept ${slept} ns in all'
	assert u64(wall_ns) * 4 < slept * 3, '${reads} first touches by ${writers} writers took ${wall_ms} ms against ${slept / 1_000_000} ms of their reads one at a time'
	// every stream continued its own chain from its durable head
	for k in [0, 7, n - 1] {
		h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == '2', 'stream agg-${k}: ${render_canonical(h)}'
	}
	// a stream already loaded is not read again
	assert jfw_append(j2, 'agg-3', 2, 'full') == ''
	assert stdatomic.load_u64(&g_jrn_warm_reads) == reads
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
