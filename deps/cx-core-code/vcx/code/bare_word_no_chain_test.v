module code

import cx
import os

// bare_word_no_chain_test.v — https://github.com/cx-home/cx-core-code/issues/456
// (connector 61's peak: the cx binary's own text made resident): an argless
// bare word no builtin answers (`orders` of `[tenant orders]`) is text, but it
// was put to the whole builtin chain first — both passes of the stdlib chain,
// every code dispatcher, every ring-2 pack — and the first such word made
// 1.25 MB of the binary's code resident. The rows: such a word is text with no
// chain entered; a word a builtin answers (`first` stays data only because
// `first` answers nothing argless: its own arm) still goes to it; and no word
// of the vocabulary this repository spells is answered by the chain argless
// when bare_word_names_no_builtin says none can.

fn bw_eval(src string) cx.Node {
	prog := cx.parse_program(src) or { panic('parse: ${err}') }
	caps_set_all()
	mut env := new_env()
	return eval(prog.body, mut env) or { panic('eval: ${err}') }
}

fn test_a_bare_word_no_builtin_answers_is_text_and_enters_no_chain() {
	g_br_every = 0
	g_br_probe = true
	out := bw_eval('[x [tenant orders] [principal operator] [signature s]]')
	g_br_probe = false
	assert g_br_every == 0, 'three bare words entered the stdlib chain ${g_br_every} time(s)'
	t := cx.emit_cx(cx.Document{ elements: [out] })
	for w in ['orders', 'operator', 's]'] {
		assert t.contains(w), '${w} kept as text: ${t}'
	}
}

fn test_a2_a_dashed_bare_word_no_family_declares_is_text_and_enters_no_chain() {
	g_br_every = 0
	g_br_probe = true
	out := bw_eval('[x [delegation d-orders [tenant orders]]]')
	g_br_probe = false
	assert g_br_every == 0, 'the bare word d-orders entered the stdlib chain ${g_br_every} time(s)'
	t := cx.emit_cx(cx.Document{ elements: [out] })
	assert t.contains('d-orders'), 'd-orders kept as text: ${t}'
}

fn bw_any_pack(name string, args []cx.Node) ?cx.Node {
	if name == 'zzq-any456' {
		return cx.mk_text_node(cx.TextNode{ value: 'answered' })
	}
	return none
}

fn test_b_a_bare_word_a_builtin_declares_still_dispatches() {
	for w in ['sort', 'any', 'first', 'null', 'convert', 'uuid-v4', 'cx-zzq', 'cx:zzq', 'arr-put',
		'map-get', 'env-stack', 'store-open', 'authz-open', 'io-read-file'] {
		assert !bare_word_names_no_builtin(w), '${w} has a builtin route or arm'
	}
	assert bare_word_names_no_builtin('orders')
	assert bare_word_names_no_builtin('operator')
	assert bare_word_names_no_builtin('d-orders')
	assert bare_word_names_no_builtin('zzq-none')
}

fn test_c_no_word_the_sources_spell_is_answered_argless_when_none_can_be() {
	mut words := map[string]bool{}
	for f in os.ls(os.join_path(@VMODROOT, 'code')) or { [] } {
		if !f.ends_with('.v') || f.ends_with('_test.v') {
			continue
		}
		t := os.read_file(os.join_path(@VMODROOT, 'code', f)) or { continue }
		for part in t.split("'") {
			if part.len > 0 && part.len < 40 && part.bytes().all((it >= `a` && it <= `z`)
				|| (it >= `0` && it <= `9`) || it == `-`) {
				words[part] = true
			}
		}
	}
	assert words.len > 500, '${words.len} words'
	caps_set_all()
	mut env := new_env()
	mut checked := 0
	mut wrong := []string{}
	for w, _ in words {
		if !bare_word_names_no_builtin(w) {
			continue
		}
		checked++
		clear_operand_fault()
		if _ := dispatch_call_fallback(w, [], mut env) {
			wrong << w
		}
	}
	clear_operand_fault()
	assert wrong.len == 0, 'the chain answers these bare words argless; bare_word_names_no_builtin calls them text: ${wrong}'
	assert checked > 100, '${checked} words checked'
}

// last: the pack stays registered for the process
fn test_d_a_pack_that_declares_no_prefix_is_still_asked() {
	ring2_builtin_register(bw_any_pack)
	ring2_registry_seal()
	assert !bare_word_names_no_builtin('zzq-any456'), 'a pack with no declared prefix may answer any name'
	out := bw_eval('[x zzq-any456]')
	t := cx.emit_cx(cx.Document{ elements: [out] })
	assert t.contains('answered'), 'the pack answers the word: ${t}'
}
