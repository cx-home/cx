module store

import code {
	caps_set_all,
	render_canonical,
}
import crypto.ed25519
import cx
import os

// cx-private#2035 row D3 (the design §4.9; cx-private#784 issuecomment-6171102024):
// a shred reaches every substrate an aggregate touched — the nodes of its
// group, a moved-from node, a cold object, a registered offline replica —
// within 24 h, and a legal hold blocks it.
//
// Each substrate here is its own store with its own journal, holding the
// subject's data: the copy that substrate keeps. The placement journal names
// the substrates ([substrate …], row D2). grp_shred_reach_start records the
// erasure in the placement ([shred-start …]) and drives the shred to every
// substrate, each writing a [shred-report … status=destroyed|held]; a
// registered replica is shredded when it next pulls. grp_shred_reach_check is
// the scheduled `shred-reach` pass: it re-drives every substrate with no
// report, and one still without a report 24 h after the erasure gets one
// [shred-overdue …] entry (the loud alert) and stays in the answer until its
// report lands.

const sr_kek = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'
const sr_subject = 'did:ex:dana'
const sr_t0 = i64(1_763_280_000)

struct SrWorld {
mut:
	root    string
	ph      cx.Node
	place   &GrpPlacement = unsafe { nil }
	custody ShredCustody
	stores  map[string]cx.Node // '<kind> <id>' -> store handle
	docs    map[string]string  // '<kind> <id>' -> the subject doc's address there
}

fn sr_attr(n cx.Node, name string) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == name {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

fn sr_code(n cx.Node) string {
	return sr_attr(n, 'code')
}

// sr_world — a placement journal naming five substrates of aggregate
// acme/orders-7 (nodes a and b, moved-from c, cold obj-7f3a, replica
// laptop-9), each a store holding one subject doc of dana's and one doc of bob's
fn sr_world(tag string) SrWorld {
	caps_set_all()
	os.setenv('CX_STORE_KEK_tenant_a', sr_kek, true)
	root := os.join_path(os.temp_dir(), 'cx_shred_reach_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}/placement')]) or {
		panic('open')
	}
	ph := jrn_attach([h, cx.mk_string(grp_placement_tenant)]) or { panic('attach: ${err}') }
	mut w := SrWorld{
		root:  root
		ph:    ph
		place: &GrpPlacement{}
	}
	subs := [['node', 'a'], ['node', 'b'], ['moved-from', 'c'],
		['cold', 'obj-7f3a'], ['replica', 'laptop-9']]
	for i, s in subs {
		dir := os.join_path(root, '${s[0]}-${s[1]}')
		sh := store_open_impl('file://${dir}', '', '', false, true, {
			'encrypt-key-id': 'tenant_a'
		})
		assert sr_code(sh) == '', 'open ${dir}: ${render_canonical(sh)}'
		jh := journal_stdlib_builtin('journal-attach', [sh, store_str('acme')]) or {
			panic('attach')
		}
		assert sr_code(jh) == '', 'attach: ${render_canonical(jh)}'
		key := '${s[0]} ${s[1]}'
		doc := cx.parse('[order subject="${sr_subject}" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e${i}f" [id 7] [customer [name "Dana"]]]') or {
			panic(err)
		}
		r := store_stdlib_builtin_inner('store-put-doc', [sh, doc.elements[0]]) or { panic('put') }
		assert sr_code(r) == '', 'put: ${render_canonical(r)}'
		w.docs[key] = cx.scalar_value_str_public(r.scalar_node().value)
		bob := cx.parse('[order subject="did:ex:bob" nonce="0badc0de0badc0de0badc0de0badc0${i}e" [id 8]]') or {
			panic(err)
		}
		rb := store_stdlib_builtin_inner('store-put-doc', [sh, bob.elements[0]]) or { panic('put') }
		w.docs['bob ${key}'] = cx.scalar_value_str_public(rb.scalar_node().value)
		w.stores[key] = sh
		w.custody.journals[key] = jh
		if s[0] == 'cold' {
			w.custody.roots[key] = dir
		}
		grp_move_note(ph, grp_substrate_el('substrate', 'acme', 'orders-7', s[0], s[1]),
			w.place.position()) or { panic('note: ${err}') }
		grp_placement_fold_journal(mut w.place, ph)
	}
	return w
}

fn (mut w SrWorld) close() {
	for _, jh in w.custody.journals {
		jrn_close([jh]) or {}
	}
	for _, sh in w.stores {
		store_stdlib_builtin_inner('store-close', [sh]) or { cx.mk_string('') }
	}
	jrn_close([w.ph]) or {}
	os.rmdir_all(w.root) or {}
	os.unsetenv('CX_STORE_KEK_tenant_a')
}

fn (w SrWorld) reach() ShredReach {
	return ShredReach{
		tenant:  'acme'
		stream:  'orders-7'
		subject: sr_subject
		erasure: 'shred-dana-1'
		actor:   'dpo'
		auth:    'rtbf-9'
		at:      sr_t0
	}
}

// sr_read — what substrate `key`'s store answers for the subject doc now
fn (w SrWorld) sr_read(key string) string {
	sh := w.stores[key] or { return 'no store' }
	g := store_stdlib_builtin_inner('store-get-doc', [sh, store_str(w.docs[key])]) or {
		return 'none'
	}
	return if g.is_element() { g.element().name } else { render_canonical(g) }
}

fn test_a_shred_reaches_every_substrate_and_each_reports() {
	mut w := sr_world('all')
	defer {
		w.close()
	}
	// the replica pulled once since it registered: it is reachable now
	w.custody.pulled['laptop-9'] = true
	r := grp_shred_reach_start(w.ph, mut w.place, w.reach(), mut w.custody)
	assert sr_code(r) == '', 'start: ${render_canonical(r)}'
	want := ['cold obj-7f3a', 'moved-from c', 'node a', 'node b', 'replica laptop-9']
	assert w.place.shred_reports('acme', 'orders-7', 'shred-dana-1') == want.map('${it} destroyed'), '${w.place.shred_reports('acme',
		'orders-7', 'shred-dana-1')}'

	assert grp_shred_reach_check(w.ph, mut w.place, sr_t0 + 60, mut w.custody) == []string{}
	// every live substrate answers the subject doc shredded; bob's doc still reads
	for k in ['node a', 'node b', 'moved-from c', 'replica laptop-9'] {
		assert w.sr_read(k) == 'erased', '${k} answers ${w.sr_read(k)} for the shredded doc'
		sh := w.stores[k] or { panic(k) }
		gb := store_stdlib_builtin_inner('store-get-doc', [sh, store_str(w.docs['bob ${k}'])]) or {
			panic('bob')
		}
		assert gb.is_element() && gb.element().name == 'order', '${k}: bob reads ${render_canonical(gb)}'
	}
	// the cold object is shredded and gone
	assert !os.exists(w.custody.roots['cold obj-7f3a'] or { '' }), 'the cold object is deleted'
	// the reports replay with the placement, byte for byte
	mut replay := &GrpPlacement{}
	grp_placement_fold_journal(mut replay, w.ph)
	assert replay.text() == w.place.text(), 'replay:\n${replay.text()}\nlive:\n${w.place.text()}'
	assert w.place.text().contains('[shred-report tenant="acme" stream="orders-7" erasure="shred-dana-1" kind="node" id="a" status="destroyed"]'), w.place.text()
	// starting the same erasure again re-drives nothing and writes nothing
	pos := w.place.position()
	r2 := grp_shred_reach_start(w.ph, mut w.place, w.reach(), mut w.custody)
	assert sr_code(r2) == ''
	assert w.place.position() == pos, 'a re-run of a reached erasure wrote ${w.place.position() - pos} entries'
}

fn test_an_offline_replica_is_alerted_at_24_hours_and_reports_when_it_pulls() {
	mut w := sr_world('24h')
	defer {
		w.close()
	}
	// laptop-9 has not pulled since the erasure: it holds its copy
	r := grp_shred_reach_start(w.ph, mut w.place, w.reach(), mut w.custody)
	assert sr_code(r) == '', 'start: ${render_canonical(r)}'
	assert w.place.shred_reports('acme', 'orders-7', 'shred-dana-1').len == 4
	assert w.sr_read('replica laptop-9') == 'order', 'the offline replica still holds its copy'
	// before 24 h: re-driven, no alert
	assert grp_shred_reach_check(w.ph, mut w.place, sr_t0 + 86_399, mut w.custody) == []string{}
	assert !w.place.text().contains('shred-overdue')
	// at 24 h: one loud alert naming the substrate
	assert grp_shred_reach_check(w.ph, mut w.place, sr_t0 + 86_400, mut w.custody) == [
		'acme orders-7 shred-dana-1 replica laptop-9',
	]
	assert w.place.text().count('[shred-overdue') == 1, w.place.text()
	// the next pass alerts again but writes the entry once
	assert grp_shred_reach_check(w.ph, mut w.place, sr_t0 + 90_000, mut w.custody).len == 1
	assert w.place.text().count('[shred-overdue') == 1, w.place.text()
	// the replica pulls: the re-drive shreds its copy and reports
	w.custody.pulled['laptop-9'] = true
	assert grp_shred_reach_check(w.ph, mut w.place, sr_t0 + 93_600, mut w.custody) == []string{}
	assert w.sr_read('replica laptop-9') == 'erased'
	assert w.place.shred_reports('acme', 'orders-7', 'shred-dana-1').len == 5
	mut replay := &GrpPlacement{}
	grp_placement_fold_journal(mut replay, w.ph)
	assert replay.text() == w.place.text()
}

fn test_a_legal_hold_blocks_the_shred_on_every_substrate() {
	mut w := sr_world('hold')
	defer {
		w.close()
	}
	w.custody.pulled['laptop-9'] = true
	// a signed hold on dana, journaled on the aggregate's leaseholder (node a)
	seed := []u8{len: 32, init: u8(index + 1)}
	priv := ed25519.new_key_from_seed(seed)
	pubk := priv.public_key()
	claim := '[legal-hold [subject "${sr_subject}"] [signer "did:ex:counsel"] [at "2026-11-16"]]'
	pre := cx.cx_text_canonical(claim) or { panic(err) }
	sig := ed25519.sign(priv, pre.bytes()) or { panic(err) }
	held := cx.parse('[legal-hold [subject "${sr_subject}"] [signer "did:ex:counsel"] [at "2026-11-16"] [sig alg=:ed25519 value="${sig.hex()}" key="${pubk.hex()}"]]') or {
		panic(err)
	}
	origin := w.custody.journals['node a'] or { panic('a') }
	e := journal_stdlib_builtin('journal-append', [origin, held.elements[0],
		cx.mk_map([cx.mk_entry('actor', cx.mk_string('counsel')),
			cx.mk_entry('authority', cx.mk_string('h-1')),
			cx.mk_entry('stream',
				cx.mk_string('cx:legal-hold'))])]) or {
		panic('hold')
	}
	assert sr_code(e) == '', 'hold: ${render_canonical(e)}'
	w.custody.origin = 'node a'
	r := grp_shred_reach_start(w.ph, mut w.place, w.reach(), mut w.custody)
	assert sr_code(r) == 'cx-err:CXER4621', 'a held subject answers CXER4621, got ${render_canonical(r)}'
	// zero destroys: every substrate still holds its copy, the cold object is there
	for k in ['node a', 'node b', 'moved-from c', 'replica laptop-9'] {
		assert w.sr_read(k) == 'order', '${k} answers ${w.sr_read(k)} under a hold'
	}
	assert os.exists(w.custody.roots['cold obj-7f3a'] or { '' })
	// every substrate reports held
	assert w.place.shred_reports('acme', 'orders-7', 'shred-dana-1') == [
		'cold obj-7f3a held',
		'moved-from c held',
		'node a held',
		'node b held',
		'replica laptop-9 held',
	]
	// a held substrate is reported, so the 24 h pass raises nothing and destroys nothing
	assert grp_shred_reach_check(w.ph, mut w.place, sr_t0 + 200_000, mut w.custody) == []string{}
	assert w.sr_read('node b') == 'order'
}

fn test_a_move_notes_its_substrates() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_shred_reach_move_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	ph := jrn_attach([h, cx.mk_string(grp_placement_tenant)]) or { panic('attach: ${err}') }
	mut place := &GrpPlacement{}
	grp_move_note(ph, cx.parse('[slot-map b="1" [range from="0" to="1" group="g1"] [group name="g1" voters="c d e"] [group name="g2" voters="a b d"]]') or {
		panic(err)
	}.elements[0], 0) or { panic(err) }
	grp_placement_fold_journal(mut place, ph)
	// the aggregate's first touch notes its group's voters
	grp_substrates_note_group(ph, mut place, 'acme', 'orders-7', 'g1') or { panic(err) }
	assert place.substrates_of('acme', 'orders-7') == ['node c', 'node d', 'node e']
	// a move g1 -> g2 done: g1's voters outside g2 are moved-from, g2's are nodes
	grp_substrates_note_move(ph, mut place, 'acme', 'orders-7', 'g1', 'g2') or { panic(err) }
	assert place.substrates_of('acme', 'orders-7') == ['moved-from c', 'moved-from e', 'node a',
		'node b', 'node d'], '${place.substrates_of('acme', 'orders-7')}'
	// noting again writes nothing
	pos := place.position()
	grp_substrates_note_move(ph, mut place, 'acme', 'orders-7', 'g1', 'g2') or { panic(err) }
	assert place.position() == pos
	jrn_close([ph]) or {}
	store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_string('') }
}
