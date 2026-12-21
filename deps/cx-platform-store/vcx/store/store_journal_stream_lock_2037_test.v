module store

// cx-private#2037 rows W1 (64 writers, a stream each) and W2 (64 writers over
// 10 M aggregates): every append of a handle staged under the handle's ONE jmu,
// so appends to disjoint streams — independent chains (journal.md §2.1.1: a
// stream is the unit of ordering) — went one behind the other: W2's writers
// spent 73 % of their time waiting for it, and a group commit carried a
// median 16 of the 64. An append takes the jmu SHARED and its stream's own
// lock; every other verb takes the jmu whole, as before, and so excludes
// every append.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic
import time

fn jsl_at(stream string) cx.Node {
	return cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
}

fn jsl_ev(i int) cx.Node {
	return (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
}

struct JslDone {
mut:
	n   u64
	bad u64
}

fn jsl_append(j cx.Node, stream string, i int, mut d JslDone) {
	r := journal_stdlib_builtin('journal-append', [j, jsl_ev(i), jsl_at(stream)]) or {
		stdatomic.add_u64(&d.bad, 1)
		return
	}
	if is_err_value(r) {
		stdatomic.add_u64(&d.bad, 1)
	}
	stdatomic.add_u64(&d.n, 1)
}

fn jsl_head(j cx.Node, stream string, mut d JslDone) {
	journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { cx.mk_null() }
	stdatomic.add_u64(&d.n, 1)
}

fn jsl_writer(j cx.Node, stream string, per int) []string {
	mut bad := []string{}
	for i in 0 .. per {
		r := journal_stdlib_builtin('journal-append', [j, jsl_ev(i), jsl_at(stream)]) or {
			bad << '${stream} ${i}: none'
			continue
		}
		if is_err_value(r) {
			bad << '${stream} ${i}: ${render_canonical(r)}'
		}
	}
	return bad
}

fn jsl_wait(d &JslDone, n u64, ms int) bool {
	until := time.sys_mono_now() + i64(ms) * 1_000_000
	for time.sys_mono_now() < until {
		if stdatomic.load_u64(&d.n) >= n {
			return true
		}
		time.sleep(200 * time.microsecond)
	}
	return stdatomic.load_u64(&d.n) >= n
}

fn jsl_open(root string) (cx.Node, &Journal) {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return j, jj
}

fn test_an_append_waits_for_its_own_streams_lock_and_for_no_other_streams_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_slk_a_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j, mut jj := jsl_open(root)
	// two streams whose locks are two (the handle's stream locks are a fixed
	// set a stream's name picks from)
	mut other := 'b'
	for k in 0 .. 64 {
		if jrn_stripe_of('b${k}') != jrn_stripe_of('a') {
			other = 'b${k}'
			break
		}
	}
	assert jrn_stripe_of(other) != jrn_stripe_of('a')
	// this thread holds stream a's lock, as an append on a does while it stages
	jj.jmu.rlock()
	mut sa := jj.jmu.stripe('a')
	sa.lk.@lock()
	mut da := &JslDone{}
	mut db := &JslDone{}
	ta := spawn jsl_append(j, 'a', 1, mut da)
	tb := spawn jsl_append(j, other, 1, mut db)
	// the append to the other stream stages and returns; the one to a waits
	assert jsl_wait(db, 1, 10_000), 'an append to another stream waited for stream a'
	assert stdatomic.load_u64(&db.bad) == 0
	time.sleep(30 * time.millisecond)
	assert stdatomic.load_u64(&da.n) == 0, 'an append to a staged while its stream lock was held'
	sa.lk.unlock()
	jj.jmu.runlock()
	assert jsl_wait(da, 1, 10_000)
	ta.wait()
	tb.wait()
	assert stdatomic.load_u64(&da.bad) == 0
	assert stdatomic.load_u64(&g_jrn_stream_takes) >= 2
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn test_every_other_verb_takes_the_jmu_whole_and_no_append_stages_meanwhile_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_slk_b_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j, mut jj := jsl_open(root)
	// a shared holder (an append staging) keeps a whole-handle verb out
	jj.jmu.rlock()
	mut dh := &JslDone{}
	th := spawn jsl_head(j, 'a', mut dh)
	time.sleep(30 * time.millisecond)
	assert stdatomic.load_u64(&dh.n) == 0, 'a head read ran while an append held the jmu shared'
	jj.jmu.runlock()
	assert jsl_wait(dh, 1, 10_000)
	th.wait()
	// the jmu held whole keeps every append out, whatever its stream
	jj.jmu.@lock()
	mut da := &JslDone{}
	ta := spawn jsl_append(j, 'a', 1, mut da)
	tb := spawn jsl_append(j, 'zz', 1, mut da)
	time.sleep(30 * time.millisecond)
	assert stdatomic.load_u64(&da.n) == 0, 'an append staged while the jmu was held whole'
	jj.jmu.unlock()
	assert jsl_wait(da, 2, 10_000)
	ta.wait()
	tb.wait()
	assert stdatomic.load_u64(&da.bad) == 0
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn test_chains_hold_with_writers_on_their_own_streams_and_on_one_shared_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_slk_c_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j, mut jj := jsl_open(root)
	own := 24
	together := 6
	per := 30
	mut ts := []thread []string{}
	for w in 0 .. own {
		ts << spawn jsl_writer(j, 'w${w}', per)
	}
	for _ in 0 .. together {
		ts << spawn jsl_writer(j, 'all', per)
	}
	// the default stream beside them (its own lock, as a named stream's)
	ts << spawn jsl_writer(j, ':default', per)
	mut bad := []string{}
	for th in ts {
		bad << th.wait()
	}
	assert bad.len == 0, '${bad.len} appends refused, first: ${bad[0] or { '' }}'
	for w in 0 .. own {
		assert jmo_head_seq_of(j, 'w${w}') == '${per}', 'stream w${w}'
	}
	assert jmo_head_seq_of(j, 'all') == '${together * per}'
	v := journal_stdlib_builtin('journal-verify', [j]) or { panic('verify') }
	assert !is_err_value(v), render_canonical(v)
	assert jrn_pend_count(jj) == 0
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	// a reopen reads the same heads, and each chain goes on from its head
	j2, _ := jsl_open(root)
	assert jmo_head_seq_of(j2, 'all') == '${together * per}'
	assert jmo_head_seq_of(j2, 'w3') == '${per}'
	mut ts2 := []thread []string{}
	for w in 0 .. own {
		ts2 << spawn jsl_writer(j2, 'w${w}', 3)
	}
	for th in ts2 {
		bad << th.wait()
	}
	assert bad.len == 0, '${bad.len} appends refused after the reopen, first: ${bad[0] or { '' }}'
	for w in 0 .. own {
		assert jmo_head_seq_of(j2, 'w${w}') == '${per + 3}', 'stream w${w} after the reopen'
	}
	v2 := journal_stdlib_builtin('journal-verify', [j2]) or { panic('verify') }
	assert !is_err_value(v2), render_canonical(v2)
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
}

fn jmo_head_seq_of(j cx.Node, stream string) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { panic('head') }
	if !h.is_element() {
		return render_canonical(h)
	}
	return jrn_entry_attr(h.element(), 'seq')
}
