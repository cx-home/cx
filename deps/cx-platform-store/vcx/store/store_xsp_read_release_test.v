module store

import code { caps_set_all, is_err_value, render_canonical }
import cxstore
import os

// store.md §10.1 Resident memory (cx-platform-store#88): a daemon that has served a burst of reads
// gives back what the burst left resident when the reading connection closes, as a bulk writer's
// close does (cx-platform-store#58). Three passes of a 120,000-entry stream read through a voter
// left it at 117 MB resident over a 13 MB live heap (39 MB before the reads): the stores' mapped
// files kept the 71 MB of pages the reads faulted in (packs 42, refs levels 28), and the collector
// its pool — an idle daemon adopts nothing and runs no cycle that would renew or trim them.

fn rr_rss_kb() i64 {
	return os.execute('ps -o rss= -p ${os.getpid()}').output.trim_space().i64()
}

// a read burst's garbage: entries decoded, imaged and framed, then dropped once sent
fn rr_burst(mb int) {
	mut held := [][]string{}
	for _ in 0 .. mb * 16 {
		mut xs := []string{cap: 512}
		for j in 0 .. 512 {
			xs << 'entry-${j}-padding-padding-padding-padding-padding-padding-padding-padding-padding-padding-padding'
		}
		held << xs
	}
	assert held.len == mb * 16
	held = [][]string{}
	mut churn := 0
	for _ in 0 .. 4096 {
		churn += 'x${churn}'.len
	}
	assert churn > 0
}

fn rr_doc(k int) string {
	mut pad := []string{}
	for j in 0 .. 24 {
		pad << 'w${(k * 31 + j * 7) % 100003}-padding-padding-padding'
	}
	return '[doc id=r${k:07} [body \'${pad.join(' ')}\']]'
}

// a connection that read a stream in bulk returns the collector's idle pages when it closes
fn test_a_bulk_readers_close_returns_the_collectors_idle_pages() {
	mut c := &SxConn{
		id:   3
		open: true
	}
	rr_burst(256)
	sx_conn_read_mark(mut c, 500) // a page: no release of its own
	sx_conn_closed_release(c)
	before := rr_rss_kb()
	assert before > 200 * 1024, 'the burst left ${before / 1024} MB resident (the test needs a pool to return)'
	mut d := &SxConn{
		id:   4
		open: true
	}
	for _ in 0 .. 9 {
		sx_conn_read_mark(mut d, 500) // nine pages of a stream: 4,500 entries
	}
	sx_conn_closed_release(d)
	after := rr_rss_kb()
	assert after < before / 2, 'after a bulk reader closed the daemon is still ${after / 1024} MB resident (was ${before / 1024} MB)'
}

// a connection that read in bulk returns the pages its reads faulted in of the store's mapped
// files: a reopened file store reads its documents through its mapped packs and refs levels, and
// nothing renews those mappings while no one writes
fn test_a_bulk_readers_close_returns_the_stores_mapped_pages() {
	$if !(linux || macos) {
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_read_release_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h0 := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h0), 'open: ${render_canonical(h0)}'
	// cx-platform-store#178 slice 2: the resident pages are read, not the device flush — at the
	// default `full` each of the 40,000 puts waited on its F_FULLFSYNC; the puts go at `none`
	// but the last (below), so the full-flush path still runs here
	if e := durability_apply(h0, 'none') {
		panic('durability: ${render_canonical(e)}')
	}
	// cx-platform-store#225 S1: the puts, gets and closes go through the funnel (store_stdlib_builtin),
	// as a program's do: it takes the op-lock the background fold worker commits under
	mut ms0 := store_for_guard(h0) or { panic('no store behind the handle') }
	ms0.refs_floor = 256
	ms0.obj_pack.set_active_seal(512)
	n := 40000
	mut hashes := []string{cap: n}
	for k in 0 .. n {
		if k == n - 1 {
			// the last put at the default, `full`: one device flush of that path
			if e := durability_apply(h0, 'full') {
				panic('durability: ${render_canonical(e)}')
			}
		}
		r := store_stdlib_builtin('store-put-doc-text', [h0, store_str(rr_doc(k))]) or {
			panic(err)
		}
		assert !is_err_value(r), 'put: ${render_canonical(r)}'
		hashes << sw_scalar(r)
	}
	store_stdlib_builtin('store-close', [h0]) or {}
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'reopen: ${render_canonical(h)}'
	for hs in hashes {
		g := store_stdlib_builtin('store-get-doc', [h, store_str(hs)]) or { panic(err) }
		assert !is_err_value(g), 'get: ${render_canonical(g)}'
	}
	// the collector's pool returned first: what stays is the mapped files' pages
	gc_collect()
	gc_collect()
	before := rr_rss_kb()
	mut c := &SxConn{
		id:   5
		open: true
	}
	sx_conn_read_mark(mut c, n)
	sx_conn_closed_release(c)
	gc_collect()
	after := rr_rss_kb()
	eprintln('read release: ${n} documents read, ${before / 1024} MB resident before the release, ${after / 1024} MB after')
	_, packs_mapped := cxstore.pack_fd_counts()
	if packs_mapped == 0 {
		// cx-private#2037 P10X (CX_2037_PACKFD on): the packs are read by pread
		// and never mapped, so the burst faulted in none of their pages and the
		// close has none to return (box-2 12-04: 102 MB before and after, against
		// 138 MB before / 93 MB after with the switch off); what is asked then is
		// that nothing of theirs is mapped and the close leaves no more resident
		assert after <= before + 2 * 1024, 'a bulk reader closed and the resident grew: ${before / 1024} MB before, ${after / 1024} MB after'
	} else {
		assert before - after > 16 * 1024, 'a bulk reader closed and the mapped pages stayed: ${before / 1024} MB resident before, ${after / 1024} MB after'
	}
	// the renewed mappings answer as before
	g := store_stdlib_builtin('store-get-doc', [h, store_str(hashes[n / 2])]) or {
		panic(err)
	}
	assert !is_err_value(g) && g.is_element()
	store_stdlib_builtin('store-close', [h]) or {}
}
