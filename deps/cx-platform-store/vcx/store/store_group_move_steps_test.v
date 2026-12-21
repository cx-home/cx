module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

// store_group_move_steps_test.v — an ownership move copies the aggregate in
// bounded steps and freezes it for a short tail only (distributed_store.md
// §5.4 Ownership move; cx-private#784 M2: at 100,000 pre-copied entries the
// freeze's answer carried the request ids of every entry the source's window
// held — 103,030 of them, one 5.7 MB move-ingest entry — whose replication
// and apply lapsed the target leaseholder's lease on every retry, each retry
// another 5.7 MB entry of the target's log: 'no leaseholder took the
// group-ingest' after ~85 s and 3.4-6.7 GB at a target voter).

fn mvs_entry(seq int) cx.Node {
	return (cx.parse('[entry seq="${seq}" hash="h${seq}"]') or { panic('parse') }).elements[0]
}

fn mvs_rid(id string, seq int) cx.Node {
	return grp_el('rid', {
		'id':  id
		'seq': '${seq}'
	})
}

fn mvs_items(req string, name string) []&cx.Element {
	doc := cx.parse(req) or { panic('a step does not parse: ${req.limit(120)}') }
	return doc.elements[0].element().items.filter(it.is_element() && it.element().name == name).map(it.element())
}

// every group-ingest step carries at most grp_move_step_items entries and at
// most as many request ids, in order, each once; the stamp rides the last
// step only, so a long window of request ids is many small log entries
fn test_an_ingest_carries_at_most_one_steps_worth_of_entries_and_request_ids() {
	assert grp_move_step_items == 256
	ents := []cx.Node{len: 1000, init: mvs_entry(index + 1)}
	rids := []cx.Node{len: 103030, init: mvs_rid('r${index}', index + 1)}
	reqs := grp_move_ingest_reqs('g2', 'g1', 't', 's', ents, rids, '17.3')
	assert reqs.len == (103030 + 255) / 256, '${reqs.len} steps'
	mut seqs := []int{}
	mut ids := []string{}
	for i, r in reqs {
		e := mvs_items(r, 'entry')
		d := mvs_items(r, 'rid')
		assert e.len <= 256 && d.len <= 256, 'step ${i}: ${e.len} entries, ${d.len} request ids'
		seqs << e.map(it.attr('seq').int())
		ids << d.map(it.attr('id'))
		head := (cx.parse(r) or { panic('parse') }).elements[0].element()
		assert head.name == 'group-ingest' && head.attr('group') == 'g2'
			&& head.attr('from') == 'g1'
		assert head.attr('stamp') == if i == reqs.len - 1 {
			'17.3'
		} else {
			''
		}, 'step ${i}: stamp'
	}
	assert seqs == []int{len: 1000, init: index + 1}
	assert ids == []string{len: 103030, init: 'r${index}'}
	// nothing to carry but a stamp: one step; nothing at all: none
	assert grp_move_ingest_reqs('g2', 'g1', 't', 's', []cx.Node{}, []cx.Node{}, '9.1').len == 1
	assert grp_move_ingest_reqs('g2', 'g1', 't', 's', []cx.Node{}, []cx.Node{}, '').len == 0
}

// a stream that keeps only its newest entry (journal.md §3.2) moves as its
// newest entry: every step names the kind, so the target keeps it so
// (distributed_store.md §5.2, §5.4); a plain stream's steps name none
fn test_a_kept_streams_move_steps_name_the_kind() {
	ents := [mvs_entry(7)]
	rids := []cx.Node{len: 300, init: mvs_rid('r${index}', 7)}
	kept := grp_move_ingest_steps('g2', 'g1', 't', 's', ents, rids, '9.1', true)
	assert kept.len == 2
	for r in kept {
		head := (cx.parse(r) or { panic('parse') }).elements[0].element()
		assert head.attr('keep') == jrn_keep_newest_kind, r.limit(120)
	}
	for r in grp_move_ingest_reqs('g2', 'g1', 't', 's', ents, rids, '9.1') {
		head := (cx.parse(r) or { panic('parse') }).elements[0].element()
		assert head.attr('keep') == '', r.limit(120)
	}
}

// the request ids of one aggregate with a seq in (after, upto], from the
// window's slots: another stream's ids, and ids outside the range, are not
fn test_the_request_ids_of_a_seq_range_of_one_aggregate() {
	caps_set_all()
	jh := jrn_open([cx.mk_string('mem://mvs-rids'), cx.mk_string('t')]) or {
		panic('journal-open unclaimed')
	}
	assert !is_err_value(jh), render_canonical(jh)
	j, _, _ := jrn_get_open(jh)
	mut ms := store_lookup(j.store_id) or { panic('store') }
	sh := grp_stream_key('agg').bytes().hex()
	oh := grp_stream_key('other').bytes().hex()
	w := u64(64)
	// slot k holds the ids of log entry k: agg's seq k+1 (one id), and every
	// fifth entry also another stream's id; slot 40 holds two of agg's
	for k in 0 .. 50 {
		mut ids := ['a${k}']
		store_alias_set_local(mut ms, '${grp_rid_alias}g1/a${k}', '${k + 1} ${sh}')
		if k % 5 == 0 {
			ids << 'o${k}'
			store_alias_set_local(mut ms, '${grp_rid_alias}g1/o${k}', '${k + 1} ${oh}')
		}
		if k == 40 {
			ids << 'b40'
			store_alias_set_local(mut ms, '${grp_rid_alias}g1/b40', '60 ${sh}')
		}
		store_alias_set_local(mut ms, '${grp_rid_slot_alias}g1/${k}', ids.join(' '))
	}
	got := grp_rids_of(ms, 'g1', sh, 10, 30, w)
	assert got.map(it.element().attr('id')) == []string{len: 20, init: 'a${index + 10}'}
	assert got.map(it.element().attr('seq').int()) == []int{len: 20, init: index + 11}
	all := grp_rids_of(ms, 'g1', sh, 0, -1, w)
	assert all.len == 51 && all.all(it.element().attr('id').starts_with('a')
		|| it.element().attr('id') == 'b40')
	after := grp_rids_of(ms, 'g1', sh, 50, -1, w)
	assert after.map(it.element().attr('id')) == ['b40']
}

// a source that takes appends while it is copied: each window read appends
// `grow` entries more, for the first `growing` reads
struct MvsSource {
mut:
	head         int
	grow         int
	growing      int
	window_reads int
	rid_ranges   [][]int
}

fn (mut s MvsSource) read_window(from int) ![]cx.Node {
	s.window_reads++
	if s.growing > 0 {
		s.growing--
		s.head += s.grow
	}
	if from > s.head {
		return []cx.Node{}
	}
	end := if from + grp_move_read_window - 1 < s.head {
		from + grp_move_read_window - 1
	} else {
		s.head
	}
	return []cx.Node{len: end - from + 1, init: mvs_entry(from + index)}
}

fn (mut s MvsSource) rids(after int, upto int) ![]cx.Node {
	s.rid_ranges << [after, upto]
	return []cx.Node{len: upto - after, init: mvs_rid('r${after + index + 1}', after + index + 1)}
}

struct MvsTarget {
mut:
	seqs     []int
	ids      []string
	max_ents int
	max_rids int
}

fn (mut t MvsTarget) ingest(ents []cx.Node, rids []cx.Node) ! {
	if ents.len > t.max_ents {
		t.max_ents = ents.len
	}
	if rids.len > t.max_rids {
		t.max_rids = rids.len
	}
	t.seqs << ents.map(jrn_entry_attr(it.element(), 'seq').int())
	t.ids << rids.map(it.element().attr('id'))
}

// the pre-copy streams the source window by window (never the whole
// aggregate at once), carries the request ids of what it copied, ends a round
// at a window shorter than the window (the head as it stood then), and copies
// again from there while a round copied more than one step, so the freeze
// holds the aggregate for about one step's tail
fn test_the_pre_copy_streams_windows_and_leaves_one_steps_tail_to_the_freeze() {
	mut src := &MvsSource{
		head:    100000
		grow:    40
		growing: 1000000
	}
	mut dst := &MvsTarget{}
	copied := grp_move_precopy(mut src, mut dst, 1, grp_move_round_reads)!
	// every entry the copy read, in order, once, with its request id
	assert dst.seqs == []int{len: copied, init: index + 1}
	assert dst.ids == []string{len: copied, init: 'r${index + 1}'}
	// one window in memory at a time; the request ids in ranges that tile 1..copied
	assert dst.max_ents <= grp_move_read_window
	mut at := 0
	for r in src.rid_ranges {
		assert r[0] == at && r[1] > at
		at = r[1]
	}
	assert at == copied
	// the source kept growing (40 entries a window read): the rounds caught up
	// to within one step of its head
	assert src.head > 100000 && src.head - copied <= grp_move_step_items, 'the freeze would hold ${src.head - copied} entries'
	assert src.rid_ranges.len >= 2
	// a source that takes no appends: one round
	mut s2 := &MvsSource{
		head: 3000
	}
	mut d2 := &MvsTarget{}
	c2 := grp_move_precopy(mut s2, mut d2, 1, grp_move_round_reads)!
	assert c2 == 3000 && d2.seqs.len == 3000 && s2.rid_ranges == [[0, 3000]]
	// (its second round reads the head once and finds nothing more)
	assert s2.window_reads == 4
	// copied already (a resumed move): the copy starts after it
	mut s4 := &MvsSource{
		head: 3000
	}
	mut d4 := &MvsTarget{}
	c4 := grp_move_precopy(mut s4, mut d4, 2049, grp_move_round_reads)!
	assert c4 == 3000 && d4.seqs == []int{len: 952, init: index + 2049}
		&& s4.rid_ranges == [[2048, 3000]]
	// a source that outgrows every window: a round ends after max_reads reads,
	// the copy after grp_move_rounds rounds
	mut s3 := &MvsSource{
		head:    10000
		grow:    2000
		growing: 1000000
	}
	mut d3 := &MvsTarget{}
	c3 := grp_move_precopy(mut s3, mut d3, 1, 4)!
	assert s3.rid_ranges.len == grp_move_rounds && c3 == d3.seqs.len
	assert s3.window_reads == 4 * grp_move_rounds
	// nothing to copy
	mut s5 := &MvsSource{}
	mut d5 := &MvsTarget{}
	assert grp_move_precopy(mut s5, mut d5, 1, grp_move_round_reads)! == 0
	assert s5.rid_ranges.len == 0 && d5.seqs.len == 0
}
