module store

// store_group_rid_window_test.v — cx-platform-store#28: a voter's request-id
// table is a window over the log. The entry at index i names its rid by slot
// `i mod window`, and the entry that takes the slot next drops it, so after
// any number of appends a voter holds at most `window` ids; a retry inside
// the window still appends nothing and answers the first receipt.
import code { caps_set_all }
import cx
import os

fn rw_req(rid string, amount int) []u8 {
	ev := cx.mk_element(cx.Element{
		name:  'amount'
		items: [cx.mk_int(i64(amount))]
	})
	attribution := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:rw-writer')),
		cx.mk_entry('authority', cx.mk_string('operator')),
	])
	return '[journal-append group="g" tenant="ledger" rid="${rid}" [event::bytes 0x${sxj_image(ev)}] [attribution::bytes 0x${sxj_image(attribution)}]]'.bytes()
}

fn rw_count(ms &MemStore, prefix string) int {
	mut n := 0
	for a in store_alias_names(ms) {
		if a.starts_with(prefix) {
			n++
		}
	}
	return n
}

fn rw_seq(answer string) string {
	d := cx.parse(answer) or { panic('answer: ${answer}') }
	assert d.elements.len > 0 && d.elements[0].is_element(), answer
	e := d.elements[0].element()
	assert e.name == 'entry', 'an entry, not ${answer}'
	return jrn_entry_attr(e, 'seq')
}

fn test_the_request_id_table_is_bounded_by_the_window() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_rw_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{
		rid_window: 8
	}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 'ledger'
		local:  local
	}
	mut index := u64(0)
	mut first := map[string]string{}
	for i in 0 .. 40 {
		index++
		a := gs.apply('g', GrpEntry{ index: index, data: rw_req('r${i}', i) })
		first['r${i}'] = rw_seq(a)
		// a retry of a request inside the window: no append, the first receipt
		if i >= 3 && i % 5 == 0 {
			index++
			again := gs.apply('g', GrpEntry{ index: index, data: rw_req('r${i - 3}', 999) })
			assert rw_seq(again) == first['r${i - 3}'], 'a retry answers the first receipt'
		}
	}
	ms := store_for_guard(local) or { panic('store') }
	rids := rw_count(ms, '${grp_rid_alias}g/')
	slots := rw_count(ms, '${grp_rid_slot_alias}g/')
	assert rids <= 8, 'at most a window of request ids: ${rids}'
	assert slots <= 8, 'at most a window of slots: ${slots}'
	// every append landed once: 40 entries, the retries appended nothing
	assert first['r39'] == '40', 'the 40th append is seq 40: ${first['r39']}'
	// an id older than the window is gone: its retry appends again
	index++
	late := gs.apply('g', GrpEntry{ index: index, data: rw_req('r0', 0) })
	assert rw_seq(late) == '41', 'an id past the window appends anew: ${late}'
}

// the measured bound (cx-platform-store#28's acceptance): CX_RID_APPENDS
// appends (1,000,000 for the issue's row) through one voter's apply at the
// default window; the request ids held after them, printed. Off by default
// (a million appends take minutes); the row's script sets the variable.
fn test_the_request_id_table_after_many_appends() {
	n := os.getenv('CX_RID_APPENDS').int()
	if n <= 0 {
		return
	}
	out := os.getenv('CX_RID_OUT') // the row's lines (a passing test's output is not shown)
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_rw1m_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 'ledger'
		local:  local
	}
	ms := store_for_guard(local) or { panic('store') }
	for i in 0 .. n {
		a := gs.apply('g', GrpEntry{ index: u64(i + 1), data: rw_req('r${i}', i) })
		if (i + 1) % 100000 == 0 || i + 1 == n {
			rids := rw_count(ms, '${grp_rid_alias}g/')
			line := '[rid-window appends=${i + 1} rids=${rids} slots=${rw_count(ms, '${grp_rid_slot_alias}g/')} aliases=${store_alias_names(ms).len} last-seq=${rw_seq(a)}]\n'
			if out != '' {
				mut f := os.open_append(out) or { panic('CX_RID_OUT: ${err}') }
				f.write_string(line) or {}
				f.close()
			}
			assert rids <= grp_rid_window_default
		}
	}
}

// store.md §10.1 (cx-platform-store#18 T-2): a voter's apply batch that makes
// a refs checkpoint due freezes it and writes its images off the apply, as
// the group-commit leader does, instead of holding the apply (and every
// append committed meanwhile) while it writes them
fn test_a_voter_apply_checkpoints_off_its_flush() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_rwck_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	mut gs := &GroupServe{}
	gs.journals['g'] = &GroupJournal{
		group:  'g'
		tenant: 'ledger'
		local:  local
	}
	mut ms := store_for_guard(local) or { panic('store') }
	ms.refs_floor = 32
	mut off_apply := 0
	for i in 0 .. 200 {
		a := gs.apply('g', GrpEntry{ index: u64(i + 1), data: rw_req('r${i}', i) })
		assert rw_seq(a) == '${i + 1}', 'append ${i + 1}: ${a}'
		if ms.ckpt_job != unsafe { nil } {
			off_apply++
		}
	}
	assert off_apply > 0, 'no checkpoint ran off the apply'
	assert ms.cold != unsafe { nil } || ms.ckpt_job != unsafe { nil }, 'the refs were checkpointed'
}
