module store

import code { is_err_value, render_canonical }
import cx

// store_group_docs_shared_mount_test.v — a group's document view holds the
// group's own documents (cx-platform-store#97; distributed_store.md §5.5 "A
// group's documents"). The groups a daemon votes in for one tenant share its
// mount and so ONE journal (store_group_test.v's daemons: g1 and g2 of tenant
// t on mount m): its `doc:` and `alias:` streams are both groups'. A view is
// rebuilt from that journal when it is missing — at the group's first put, or
// after a restart — and its handle then reads every stream the journal holds
// (jrn_named_all), so the rebuild took the other group's documents too, and a
// placed store's query answered them twice (store_group_test.v :1093,
// `srows == mrows`, rows of 7,748 vs 7,382 characters: the first two puts
// answered by both groups). The entries go through GroupServe.apply on a
// mem:// journal, as store_group_docs_test.v does.

struct SmNull {}

fn (mut n SmNull) send(to u32, payload []u8) {}

@[heap]
struct SmDisk {
mut:
	data []u8
}

fn (mut d SmDisk) read_all() ![]u8 {
	if d.data.len == 0 {
		d.data = grp_log_magic.bytes()
	}
	return d.data.clone()
}

fn (mut d SmDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d SmDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d SmDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d SmDisk) close() {}

struct SmRig {
mut:
	gs    &GroupServe = unsafe { nil }
	local cx.Node
	index map[string]u64
}

// a daemon voting in groups g1 and g2, both replicating tenant t on the
// daemon's one mount
fn sm_rig() SmRig {
	mut h := group_host_open_on(1, &SmDisk{}, GrpCfg{}, SmNull{}, unsafe { nil }, 1) or {
		panic(err)
	}
	local := store_open_impl('mem://', '', '', false, true, map[string]string{})
	mut gs := &GroupServe{
		host: h
	}
	for g in ['g1', 'g2'] {
		h.add_group_at(g, [u32(1)], 0, 0)
		gs.journals[g] = &GroupJournal{
			group:  g
			tenant: 't'
			local:  local
		}
	}
	return SmRig{
		gs:    gs
		local: local
	}
}

// the daemon restarted: each group's journal handle and view are new, on the
// same mount
fn (mut r SmRig) restart() {
	mut gs := r.gs
	for g in ['g1', 'g2'] {
		gs.journals[g] = &GroupJournal{
			group:  g
			tenant: 't'
			local:  r.local
		}
	}
}

fn sm_doc(text string) cx.Node {
	d := cx.parse(text) or { panic('parse ${text}') }
	return d.elements[0]
}

fn sm_addr(text string) string {
	h := store_open_impl('mem://', '', '', false, true, map[string]string{})
	r := store_stdlib_builtin('store-put-doc', [h, sm_doc(text)]) or { panic('put none') }
	assert !is_err_value(r), render_canonical(r)
	return r.string_value()
}

fn (mut r SmRig) apply(group string, wall i64, stream string, event string) string {
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('store')),
		cx.mk_entry('authority', cx.mk_string('placement')),
		cx.mk_entry('stream', cx.mk_string(stream))])
	text := '[journal-append group=${group} tenant=t [event::bytes 0x${sxj_image(sm_doc(event))}] [attribution::bytes 0x${sxj_image(attr)}]]'
	r.index[group] = (r.index[group] or { u64(0) }) + 1
	mut gs := r.gs
	return gs.apply(group, GrpEntry{
		term:  1
		index: r.index[group]
		kind:  .data
		data:  grp_stamp_data(GrpHlc{ wall: wall }, text.bytes())
	})
}

fn (mut r SmRig) put(group string, wall i64, doc string) string {
	return r.apply(group, wall, 'doc:' + sm_addr(doc), '[doc-put ${doc}]')
}

fn (mut r SmRig) docs(group string) []string {
	mut gs := r.gs
	v := gs.doc_view(group) or { panic(err) }
	l := store_stdlib_builtin('store-list-docs', [v]) or { panic('list none') }
	assert !is_err_value(l), render_canonical(l)
	mut out := []string{}
	for it in l.element().items {
		out << it.string_value()
	}
	return out
}

fn (mut r SmRig) alias(group string, name string) string {
	mut gs := r.gs
	v := gs.doc_view(group) or { panic(err) }
	g := store_stdlib_builtin('store-get-alias', [v, store_str(name)]) or { return 'none' }
	return render_canonical(g)
}

// the rows the group answers for //line at a T past every put
fn (mut r SmRig) rows(group string) []string {
	mut gs := r.gs
	rows, e, ok := gs.doc_query_at(group, '//line', GrpHlc{
		wall: 1_000_000
	})
	assert ok, render_canonical(e)
	return rows.map('${it.addr} ${render_canonical(it.row)}')
}

const sm_a = '[order id=1 [line sku=s1] [line n=1]]'
const sm_b = '[order id=2 [line sku=s2] [line n=2]]'
const sm_c = '[order id=3 [line sku=s3] [line n=3]]'

// g1 takes the first put; g2's first put, after it, rebuilds g2's view from
// the journal the two share: g2 answers its own document only
fn test_a_groups_first_put_rebuilds_its_view_without_the_other_groups_documents() {
	mut r := sm_rig()
	a := sm_addr(sm_a)
	b := sm_addr(sm_b)
	assert r.put('g1', 1000, sm_a).starts_with('[entry ')
	assert r.put('g2', 1100, sm_b).starts_with('[entry ')
	assert r.docs('g1') == [a]
	assert r.docs('g2') == [b], 'g2 holds g1\'s document: ${r.docs('g2')}'
	assert r.rows('g1').len == 2, r.rows('g1').str()
	assert r.rows('g2').len == 2, r.rows('g2').str()
	assert r.rows('g2').all(it.starts_with(b + ' '))
}

// after a restart each view is rebuilt from the shared journal: each group
// answers its own documents and aliases, every one of them, and no other's
fn test_after_a_restart_each_group_rebuilds_its_own_documents_and_aliases() {
	mut r := sm_rig()
	a := sm_addr(sm_a)
	b := sm_addr(sm_b)
	c := sm_addr(sm_c)
	assert r.put('g1', 1000, sm_a).starts_with('[entry ')
	assert r.put('g2', 1100, sm_b).starts_with('[entry ')
	assert r.put('g1', 1200, sm_c).starts_with('[entry ')
	assert r.apply('g2', 1300, 'alias:latest', '[alias-set target=${b}]').starts_with('[entry ')
	r.restart()
	assert r.docs('g1') == [a, c], r.docs('g1').str()
	assert r.docs('g2') == [b], r.docs('g2').str()
	assert r.alias('g2', 'latest') == render_canonical(store_str(b))
	assert r.alias('g1', 'latest') == '()', r.alias('g1', 'latest')
	assert r.rows('g1').len == 4, r.rows('g1').str()
	assert r.rows('g2').len == 2, r.rows('g2').str()
}
