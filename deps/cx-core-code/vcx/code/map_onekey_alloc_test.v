module code

import cx

// map_onekey_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/373
// (and #384, design C2 on https://github.com/cx-home/cx-core-code/issues/371):
// a one-key map verb reads the map's own key storage and builds nothing. The
// verbs that take ONE key and answer from the map — map-get and map-contains —
// are asked 100,000 times of a 6-key and a 600-key map, plain (a literal's
// carrier) and shape-shared (a decoded record's), for a present and an absent
// key; the thread's allocated bytes over the calls must be flat in the map's
// width and under 64 B a call. The answers are checked too, and a declared
// entry (MSS-4) still reads ABSENT to get and PRESENT to contains.

const mok_calls = 100_000

fn mok_names(n int) []string {
	mut out := []string{cap: n}
	base := ['a', 'b', 'c', 'd', 'e', 'f']
	for i in 0 .. n {
		out << if i < base.len { base[i] } else { 'k${i}' }
	}
	return out
}

fn mok_plain(n int) cx.Node {
	mut es := []cx.MapEntry{cap: n}
	for i, nm in mok_names(n) {
		es << cx.mk_entry_kind('string', nm, cx.mk_int(i64(i + 1)))
	}
	return cx.mk_map(es)
}

fn mok_shaped(n int) cx.Node {
	sh := cx.mk_map_shape_strings(mok_names(n)) or { panic('no shape for ${n} keys') }
	mut vals := []cx.Node{cap: n}
	for i in 0 .. n {
		vals << cx.mk_int(i64(i + 1))
	}
	m := cx.mk_shaped_map(sh, vals)
	assert !isnil(m.map_shape_or_nil()), 'the ${n}-key record is not shape-shared'
	return m
}

// mok_bytes calls `verb` of map `m` and key `k` `mok_calls` times and answers
// the last answer's text and the thread's bytes a call.
fn mok_bytes(verb string, m cx.Node, k cx.Node) (string, u64) {
	mut env := MatchEnv{}
	args := [m, k]
	mut last := cx.mk_null()
	// warm: a first call's one-time tables
	last = eval_map_builtin(verb, args, mut env) or { panic('${verb} not answered') }
	a0 := gc_thread_allocated()
	for _ in 0 .. mok_calls {
		last = eval_map_builtin(verb, args, mut env) or { panic('${verb} not answered') }
	}
	a := gc_thread_allocated() - a0
	return mok_text(last), a / u64(mok_calls)
}

fn mok_text(v cx.Node) string {
	if v.is_scalar_node() {
		return cx.scalar_value_str_public(v.scalar_value())
	}
	if is_absence_node(v) {
		return '()'
	}
	return v.str()
}

fn test_one_key_map_verbs_build_nothing_and_are_flat_in_the_width() {
	caps_set_all()
	effects_trace_disable()
	present := cx.mk_string('c')
	absent := cx.mk_string('zz')
	mut fails := []string{}
	mut rows := []string{}
	// bytes a call by verb/shape/key at 6 keys, to compare the 600-key read with
	mut narrow := map[string]u64{}
	for shape in ['plain', 'shaped'] {
		for n in [6, 600] {
			m := if shape == 'plain' { mok_plain(n) } else { mok_shaped(n) }
			for verb in ['map-get', 'map-contains'] {
				for kname, k in {
					'present': present
					'absent':  absent
				} {
					got, per := mok_bytes(verb, m, k)
					want := match verb {
						'map-get' { if kname == 'present' { '3' } else { '()' } }
						else { if kname == 'present' { 'true' } else { 'false' } }
					}
					row := '${verb} ${shape} ${n} keys ${kname}: ${per} B a call, answer ${got}'
					rows << row
					if got != want {
						fails << '${row} (want ${want})'
					}
					if per >= 64 {
						fails << row
					}
					at := '${verb} ${shape} ${kname}'
					if n == 6 {
						narrow[at] = per
					} else if per > narrow[at] + 8 {
						fails << '${row} (not flat in the width: ${narrow[at]} B a call at 6 keys)'
					}
				}
			}
		}
	}
	println(rows.join('\n'))
	assert fails.len == 0, 'one-key map verbs that build per call or answer wrong:\n' + fails.join('\n')
}

fn test_a_declared_entry_reads_absent_to_get_and_present_to_contains() {
	mut env := MatchEnv{}
	m := cx.mk_map([cx.mk_entry_kind('string', 'a', cx.mk_int(1)),
		cx.mk_entry_decl('d', 'int')])
	got := eval_map_builtin('map-get', [m, cx.mk_string('d')], mut env) or { panic('no answer') }
	assert mok_text(got) == '()', 'a declared entry read a value: ${got}'
	has := eval_map_builtin('map-contains', [m, cx.mk_string('d')], mut env) or { panic('no answer') }
	assert mok_text(has) == 'true', 'a declared entry read absent to contains: ${has}'
}

// A narrow map's probe compares each stored key with the argument's image;
// a stored ASCII key that differs is no match (its NFC form is itself), so it
// is never normalized to be compared (cx-core-code#373: the NFC call and the
// key kind's name compared as a string cost ~315 instructions an entry, so a
// map-get of a 6-key record's last key paid ~1,600 before it answered).
fn test_a_narrow_probe_never_normalizes_an_ascii_key() {
	mut env := MatchEnv{}
	for m in [mok_plain(6), mok_shaped(6)] {
		for k in ['f', 'zz'] {
			g_map_nfc_probe = true
			c0 := g_map_nfc_keys
			for _ in 0 .. 1000 {
				eval_map_builtin('map-get', [m, cx.mk_string(k)], mut env) or { panic('no answer') }
				eval_map_builtin('map-contains', [m, cx.mk_string(k)], mut env) or { panic('no answer') }
			}
			g_map_nfc_probe = false
			n := g_map_nfc_keys - c0
			assert n == 0, '2,000 probes for "${k}" of a 6-key ASCII map NFC-normalized ${n} stored keys'
		}
	}
	// a stored key that is not NFC still answers its NFC argument
	dec := 'é'
	nfc := cx.cx_nfc_name(dec)
	assert nfc != dec
	m := cx.mk_map([cx.mk_entry_kind('string', 'a', cx.mk_int(1)),
		cx.MapEntry{
		key_type:  cx.ScalarType.string_type
		key_value: cx.mk_string(dec).scalar_value()
		value:     cx.mk_int(9)
	}])
	got := eval_map_builtin('map-get', [m, cx.mk_string(nfc)], mut env) or { panic('no answer') }
	assert mok_text(got) == '9', 'a non-NFC stored key did not answer its NFC argument: ${got}'
}
