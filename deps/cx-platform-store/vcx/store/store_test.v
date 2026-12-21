// store_test.v — the in-module tests of cx-platform-store's V module (`module store`).
//
// RS-24 (owner D28a, #1591): vcx/platform's one V package split by product,
// and a test that reaches a product's private internals moves with the
// product. The section below is carried from platform_misc_umbrella_test.v, which
// held it (the `// ── source:` stamp names the original file, as the umbrellas
// do). One spelling moved: its local `store` is `store_node`, because V refuses
// a local named for the module it sits in.

module store

import code { caps_set_all, is_err_value, ring2_registry_seal }
import cx

// testsuite_begin — in-module, no composer runs: platform's init() is not linked
// into a store test. The section below EVALUATES a `$store:source` query, so the
// store's own families register first, in the composer's two-phase order
// (vcx/platform/ring2_register.v), and the registry is sealed.
fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

// ── source: vcx/platform/live_refs_feed_test.v ──
// live_refs_feed_test.v — the W5 store-feed residual (stream 3, #675;
// live_modes L136 / the fixed `store:log` #708): `changes-since` over a
// store carrying NAMED WIRE REFS covers the refs plane — one cursor
// stream per ref (`[s source=F ref=NAME pos=]`, the profile §5.1
// per-stream form on the live cursor), a ref advance answered as the
// EXACT retract+insert pair inside the incremental sub-fragment — never
// a missed change, never a `[recompute]` marker, and the W1 CXER5012
// refs-plane refusal is LIFTED. Named wire refs are wire-created
// (`store_ref_advance_local` is the store/XSP listeners' one funnel), so
// the conformance lane cannot reach them through public local surface —
// this in-module test drives the funnel directly (the
// tests-poke-MemStore pattern; the alias-table seam comment's own
// carve-out).

const lrf_q = "[?for [in \$o [\$store:source \$orders '//order']] [yield \$o]]"

fn lrf_quote() cx.Node {
	return cx.mk_element(cx.Element{
		name:  'cx:expr'
		items: [
			cx.mk_string(lrf_q),
		]
	})
}

fn lrf_bind(store_node cx.Node) cx.Node {
	return cx.mk_map([cx.mk_entry('orders', store_node)])
}

fn lrf_empty_headset() cx.Node {
	return cx.mk_element(cx.Element{
		name: 'head-set'
	})
}

fn lrf_put(store_node cx.Node, text string) string {
	doc := cx.parse(text) or { panic('parse: ${err}') }
	r := store_stdlib_builtin('store-put-doc', [store_node, doc.elements[0]]) or { panic('put-doc') }
	if r.is_scalar_node() {
		v := r.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	panic('put-doc did not answer a hash: ${r}')
}

fn lrf_frames(ch cx.Node) []cx.Element {
	mut out := []cx.Element{}
	if ch.is_element() {
		for it in ch.element().items {
			if it.is_element() {
				if it.element().name != 'head-set' {
					out << it.element()
				}
			}
		}
	}
	return out
}

fn lrf_headset_pos(ch cx.Node, source string, ref string) i64 {
	if ch.is_element() {
		for it in ch.element().items {
			if it.is_element() {
				if it.element().name == 'head-set' {
					for s0 in it.element().items {
						if s0.is_element() {
							if s0.element().name == 's' && s0.element().attr('source') == source
								&& s0.element().attr('ref') == ref {
								return s0.element().attr('pos').i64()
							}
						}
					}
				}
			}
		}
	}
	return -1
}

fn test_refs_plane_cursor_exact_delta() {
	caps_set_all()
	mut env := code.new_env()
	store_node := store_stdlib_builtin('store-open', [
		jrn_str('mem://live-refs-feed-1'),
	]) or { panic('store-open') }
	assert !is_err_value(store_node)
	// two plain docs (the docs plane) + two CONTENT docs whose object roots
	// back the named wire ref's two positions.
	h1 := lrf_put(store_node, '[order id=1 kind=doc]')
	c1 := lrf_put(store_node, '[order id=90 kind=ref-v1]')
	c2 := lrf_put(store_node, '[order id=91 kind=ref-v2]')
	ms, _, ok := store_get_open(store_node)
	assert ok
	mut m := unsafe { ms }
	root1 := ms.obj_roots[c1] or { panic('no root for ${c1}') }
	root2 := ms.obj_roots[c2] or { panic('no root for ${c2}') }
	// the wire funnel: the ref `head` is born pointing at content v1.
	store_ref_advance_local(mut m, 'head', root1)

	// (1) the empty cursor sees the WHOLE relation — docs AND the ref's
	// content — and the head-set carries the per-ref stream.
	ch1 := live_changes_since([lrf_quote(), lrf_bind(store_node), lrf_empty_headset()], mut env)
	assert !is_err_value(ch1), 'W1 refused ref-carrying stores; W5 must not: ${ch1}'
	f1 := lrf_frames(ch1)
	assert f1.len == 4, 'expected 4 inserts (3 docs + the ref content), got ${f1.len}'
	assert lrf_headset_pos(ch1, 'orders', 'head') == 1
	assert lrf_headset_pos(ch1, 'orders', '') == 3

	// (2) quiescence from the returned cursor is the exact empty ∂.
	hs1 := (ch1.element()).items[0]
	ch2 := live_changes_since([lrf_quote(), lrf_bind(store_node), hs1], mut env)
	assert !is_err_value(ch2)
	assert lrf_frames(ch2).len == 0, 'quiescent ∂ must be empty: ${ch2}'

	// (3) a ref ADVANCE inside the window answers the EXACT
	// retract+insert pair — no [recompute] marker, no missed change.
	store_ref_advance_local(mut m, 'head', root2)
	ch3 := live_changes_since([lrf_quote(), lrf_bind(store_node), hs1], mut env)
	assert !is_err_value(ch3)
	f3 := lrf_frames(ch3)
	assert f3.len == 2, 'expected retract+insert for the ref advance, got ${f3.len}: ${ch3.element()}'
	assert f3[0].name == 'retract'
	assert f3[1].name == 'insert'
	assert lrf_headset_pos(ch3, 'orders', 'head') == 2
	// the inserted row is the ref's NEW content.
	ins := f3[1]
	assert ins.items.len == 1
	row := ins.items[0]
	assert row.is_element()
	assert (row.element()).attr('kind') == 'ref-v2'

	// (4) mixed window: a docs-plane put AND a ref advance both land.
	hs3 := (ch3.element()).items[0]
	_ = lrf_put(store_node, '[order id=2 kind=doc]')
	store_ref_advance_local(mut m, 'head', root1)
	ch4 := live_changes_since([lrf_quote(), lrf_bind(store_node), hs3], mut env)
	assert !is_err_value(ch4)
	f4 := lrf_frames(ch4)
	// docs insert + ref retract + ref insert = 3 frames.
	assert f4.len == 3, 'expected 3 frames (doc insert + ref retract/insert), got ${f4.len}: ${ch4}'
	assert lrf_headset_pos(ch4, 'orders', '') == 4
	assert lrf_headset_pos(ch4, 'orders', 'head') == 3
}

fn test_refs_plane_cursor_roundtrip_spelling() {
	caps_set_all()
	mut env := code.new_env()
	store_node := store_stdlib_builtin('store-open', [
		jrn_str('mem://live-refs-feed-2'),
	]) or { panic('store-open') }
	c1 := lrf_put(store_node, '[order id=90 kind=ref-v1]')
	ms, _, ok := store_get_open(store_node)
	assert ok
	mut m := unsafe { ms }
	root1 := ms.obj_roots[c1] or { panic('no root') }
	store_ref_advance_local(mut m, 'head', root1)
	ch1 := live_changes_since([lrf_quote(), lrf_bind(store_node), lrf_empty_headset()], mut env)
	assert !is_err_value(ch1)
	// the RETURNED head-set round-trips verbatim as the next cursor — the
	// ref= spelling is parsed back into the per-ref stream.
	hs := (ch1.element()).items[0]
	ch2 := live_changes_since([lrf_quote(), lrf_bind(store_node), hs], mut env)
	assert !is_err_value(ch2), 'the ref= head-set spelling must round-trip: ${ch2}'
	assert lrf_frames(ch2).len == 0
	// an unknown ref name in the cursor refuses CXER5072.
	bad := cx.mk_element(cx.Element{
		name:  'head-set'
		items: [
			cx.mk_element(cx.Element{
				name:  's'
				attrs: [
					cx.Attribute{
						name:  'source'
						value: cx.sv_of('orders')
					},
					cx.Attribute{
						name:  'ref'
						value: cx.sv_of('nope')
					},
					cx.Attribute{
						name:  'pos'
						value: cx.sv_of(i64(1))
					},
				]
			}),
		]
	})
	ch3 := live_changes_since([lrf_quote(), lrf_bind(store_node), bad], mut env)
	assert is_err_value(ch3)
	if ch3.is_element() {
		assert ch3.element().attr('code') == 'cx-err:CXER5072', 'unknown ref stream must refuse CXER5072: ${ch3.element()}'
	}
}
