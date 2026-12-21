module store

// cx-private#2037 row W1 at 64 writers (one journal handle, a stream a writer,
// a flush per ack): the writers were on CPU 2 % of the time and in a mutex wait
// 25 % of it — the handle's jmu taken THREE times an append: by the env-aware
// funnel, only to learn it has no arm for journal-append (11 % of the writers'
// time waiting); by the append's funnel; and by the append's own thread after
// its group commit, to advance the handle's head (8 %), every writer a flush
// answered one behind the other. An append takes the jmu once: the env-aware
// funnel takes it for its own verbs only, and the head advance is made by the
// next op that holds the jmu (or at once by the append when nobody holds it).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic
import time

fn jmo_at(stream string) cx.Node {
	return cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('full')),
	])
}

fn jmo_ev(i int) cx.Node {
	return (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
}

fn jmo_writer(j cx.Node, w int, per int) []string {
	mut bad := []string{}
	for i in 0 .. per {
		r := journal_stdlib_builtin('journal-append', [j, jmo_ev(i), jmo_at('w${w}')]) or {
			bad << 'w${w} ${i}: none'
			continue
		}
		if is_err_value(r) {
			bad << 'w${w} ${i}: ${render_canonical(r)}'
		}
	}
	return bad
}

fn jmo_head_seq(j cx.Node, stream string) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { panic('head') }
	if !h.is_element() {
		return render_canonical(h)
	}
	return jrn_entry_attr(h.element(), 'seq')
}

fn test_the_env_funnel_takes_no_jmu_for_a_verb_it_has_no_arm_for_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_jmu_env_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
	id := jrn_handle_of(j) or { panic('handle') }
	mut jj := journal_lookup(id) or { panic('journal') }
	mut env := code.new_env()
	stdatomic.store_u64(&g_jrn_jmu_takes, 0)
	// with the jmu HELD by this thread the env funnel still answers: it does
	// not wait for a lock it has no use for
	jj.jmu.@lock()
	for name in ['journal-append', 'journal-read', 'journal-head', 'journal-since', 'journal-close'] {
		if r := journal_stdlib_builtin_env(name, [j, jmo_ev(0), jmo_at('s')], mut env) {
			assert false, '${name}: the env funnel answered ${render_canonical(r)}'
		}
	}
	jj.jmu.unlock()
	assert stdatomic.load_u64(&g_jrn_jmu_takes) == 0
	// a verb of its own takes it, once
	journal_stdlib_builtin_env('journal-coherence', [j], mut env) or { cx.mk_null() }
	assert stdatomic.load_u64(&g_jrn_jmu_takes) == 1
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn test_an_append_takes_its_handles_jmu_once_and_its_head_is_seen_by_the_next_op_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_jmu_once_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
	id := jrn_handle_of(j) or { panic('handle') }
	mut jj := journal_lookup(id) or { panic('journal') }
	// one thread: the head is advanced by the time the append returns (nobody
	// holds the jmu, the append makes the advance itself)
	for i in 0 .. 5 {
		r := journal_stdlib_builtin('journal-append', [j, jmo_ev(i), jmo_at('solo')]) or {
			panic('append')
		}
		assert !is_err_value(r), render_canonical(r)
		st := jj.named['solo'] or { panic('solo not loaded') }
		assert st.head_seq == i + 1
		assert jj.pend.len == 0
	}
	// an advance owed to the handle (an append whose commit answered while
	// another op held the jmu) is made by the next holder: not while the
	// append still waits, once when its commit answered, never for a failed
	// flush, and never backwards
	mut waiting := &JrnPend{
		stream: 'solo'
		seq:    9
		hash:   'h9'
		dhash:  'd9'
	}
	mut failed := &JrnPend{
		stream: 'solo'
		seq:    12
		hash:   'h12'
		dhash:  'd12'
		state:  2
	}
	mut older := &JrnPend{
		stream: 'solo'
		seq:    7
		hash:   'h7'
		dhash:  'd7'
		state:  1
	}
	jj.jmu.@lock()
	jj.pend << waiting
	jj.pend << failed
	jrn_pend_sweep(mut jj)
	assert jj.pend.len == 1
	assert (jj.named['solo'] or { panic('solo') }).head_seq == 5
	stdatomic.store_u64(&waiting.state, 1)
	jj.pend << older
	jrn_pend_sweep(mut jj)
	assert jj.pend.len == 0
	st9 := jj.named['solo'] or { panic('solo') }
	assert st9.head_seq == 9 && st9.head_hash == 'h9'
	// put the real head back for the rest of the test
	mut back := jj.named['solo'] or { panic('solo') }
	back.head_seq = 5
	jj.head_seen.delete(jrn_head_alias_s(jj.tenant, 'solo'))
	jj.jmu.unlock()
	// 16 writers, a stream each: every append takes the jmu once in its funnel,
	// and at most once more for an advance nobody else was there to make
	writers := 16
	per := 25
	stdatomic.store_u64(&g_jrn_jmu_takes, 0)
	mut ts := []thread []string{}
	for w in 0 .. writers {
		ts << spawn jmo_writer(j, w, per)
	}
	mut bad := []string{}
	for th in ts {
		bad << th.wait()
	}
	assert bad.len == 0, '${bad.len} appends refused, first: ${bad[0] or { '' }}'
	takes := stdatomic.load_u64(&g_jrn_jmu_takes)
	assert takes >= u64(writers * per) && takes <= u64(2 * writers * per), '${takes} jmu takes for ${writers * per} appends'
	for w in 0 .. writers {
		assert jmo_head_seq(j, 'w${w}') == '${per}', 'stream w${w}'
	}
	assert jj.pend.len == 0
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn test_an_appends_payload_is_hashed_before_its_funnel_takes_the_jmu_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_jmu_pre_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
	id := jrn_handle_of(j) or { panic('handle') }
	mut jj := journal_lookup(id) or { panic('journal') }
	stdatomic.store_u64(&g_jrn_pre_preps, 0)
	// this thread HOLDS the jmu: the writer cannot stage, yet its event's
	// render and hash — a sixth of the work an append did under the jmu, and
	// the event's alone — are done while it waits
	jj.jmu.@lock()
	t := spawn jmo_writer(j, 7, 1)
	mut seen := false
	for _ in 0 .. 2000 {
		if stdatomic.load_u64(&g_jrn_pre_preps) == 1 {
			seen = true
			break
		}
		time.sleep(1 * time.millisecond)
	}
	assert 'w7' !in jj.named
	jj.jmu.unlock()
	bad := t.wait()
	assert seen, 'the payload was not prepared while the jmu was held by another thread'
	assert bad.len == 0, bad[0]
	// and the append lands as any other
	assert jmo_head_seq(j, 'w7') == '1'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
