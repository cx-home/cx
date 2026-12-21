module store

import code { caps_set_all, caps_set_list, is_err_value, render_canonical }
import cx
import encoding.hex
import os

// store_group_read_fault_test.v (cx-private#2061) — a group read that no voter serves names the
// last transport fault, not only "no voter served the read". Found by
// cx-private#2036 S7 (the operator's narrowest grant): under a bare
// --allow-net every dial to a loopback or private voter is refused by the
// §4.5 private-range deny set (E_NET_FORBIDDEN_ADDRESS), and the read's error
// said only "no voter served the read", which reads as a cluster fault.

fn test_a_group_read_no_voter_serves_names_the_last_fault() {
	caps_set_all()
	seed := []u8{len: 32, init: 7}
	did := code.did_key_from_seed(seed) or { panic(err) }
	os.setenv('CX_GRF_SEED', hex.encode(seed), true)
	opts := cx.mk_map([cx.mk_entry('group', cx.mk_string('placement')),
		cx.mk_entry('group-voters', cx.mk_string('xsp://127.0.0.1:9')),
		cx.mk_entry('xsp-did', cx.mk_string(did)),
		cx.mk_entry('xsp-seed-env',
			cx.mk_string('CX_GRF_SEED'))])
	ph := journal_stdlib_builtin('journal-open', [
		store_str('cx-store+xsp://127.0.0.1:9/m'),
		store_str('system'),
		opts,
	]) or { panic('journal-open unclaimed') }
	assert !is_err_value(ph), 'journal-open refused: ${render_canonical(ph)}'
	// a bare net grant: loopback is in the §4.5 deny set
	caps_set_list(['net']) or { panic(err) }
	r := journal_stdlib_builtin_op('journal-since', [ph, cx.mk_int(1),
		store_str(grp_placement_stream)]) or { panic('journal-since unclaimed') }
	caps_set_all()
	msg := render_canonical(r)
	assert is_err_value(r), msg
	assert msg.contains('no voter served the read'), msg
	assert msg.contains('E_NET_FORBIDDEN_ADDRESS'), 'the read hid its cause: ${msg}'
}
