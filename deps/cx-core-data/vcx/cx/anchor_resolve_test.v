module cx

import time

// Strict-canonical anchor/alias/merge expansion (spec/03-approved/core/canonical.md §2.8,
// Tier-1 completion #82). The lossless form preserves &/*/[*]; the STRICT form
// (cx_text_canonical / cx_text_hash / cx_text_eq) must expand them so that two
// documents differing only in how they share data have identical Tier-1 bytes.

fn test_alias_expands_to_anchored_content() {
	src := '[root [defaults &def timeout=30 retries=3] [*def]]'
	got := cx_text_canonical(src) or {
		assert false, 'canonical: ${err}'
		return
	}
	// No anchor/alias/merge structure survives strict canonical.
	assert !got.contains('&def'), 'anchor must be stripped: ${got}'
	assert !got.contains('[*def]'), 'alias must be expanded: ${got}'
	// The alias became a copy of the anchored element: the defaults element
	// (anchor-free) appears twice.
	assert got.count('[defaults timeout=30 retries=3]') == 2, got
}

fn test_alias_equivalent_to_inline() {
	aliased := '[root [defaults &def timeout=30 retries=3] [*def]]'
	inline := '[root [defaults timeout=30 retries=3] [defaults timeout=30 retries=3]]'
	eq := cx_text_eq(aliased, inline) or {
		assert false, 'eq: ${err}'
		return
	}
	assert eq, 'an aliased doc must be Tier-1-identical to its inlined form'
	ha := cx_text_hash(aliased) or { panic(err) }
	hi := cx_text_hash(inline) or { panic(err) }
	assert ha == hi, 'alias-equivalent docs must hash identically'
}

fn test_merge_inlines_with_host_override() {
	src := '[root [defaults &def timeout=30 retries=3] [production *def host=prod retries=5]]'
	got := cx_text_canonical(src) or {
		assert false, 'canonical: ${err}'
		return
	}
	assert !got.contains('*def'), 'merge ref must be inlined: ${got}'
	// base in anchor order (timeout, retries), host override in place (retries=5),
	// host-only appended (host=prod).
	assert got.contains('[production timeout=30 retries=5 host=prod]'), got
}

fn test_merge_equivalent_to_inline() {
	merged := '[root [defaults &def timeout=30 retries=3] [production *def host=prod retries=5]]'
	inline := '[root [defaults timeout=30 retries=3] [production timeout=30 retries=5 host=prod]]'
	eq := cx_text_eq(merged, inline) or {
		assert false, 'eq: ${err}'
		return
	}
	assert eq, 'a merged doc must be Tier-1-identical to its inlined form'
}

fn test_nested_anchor_inside_anchor() {
	// An anchored element whose body references another anchor; an alias to it
	// must expand fully (no residual alias).
	src := '[root [inner &i [leaf v=1]] [outer &o [*i]] [*o]]'
	got := cx_text_canonical(src) or {
		assert false, 'canonical: ${err}'
		return
	}
	assert !got.contains('[*'), 'all aliases must expand: ${got}'
	assert !got.contains('&'), 'all anchors must strip: ${got}'
	// Fully expanded: format-independent structural equivalence to the inlined form.
	inline := '[root [inner [leaf v=1]] [outer [inner [leaf v=1]]] [outer [inner [leaf v=1]]]]'
	eq := cx_text_eq(src, inline) or {
		assert false, 'eq: ${err}'
		return
	}
	assert eq, 'nested anchors must fully expand to the inlined form'
}

fn test_anchor_and_comment_stripped_from_identity() {
	withmeta := '[; a comment ;]\n[item &a v=42]'
	plain := '[item v=42]'
	eq := cx_text_eq(withmeta, plain) or {
		assert false, 'eq: ${err}'
		return
	}
	assert eq, 'comments + anchors are invisible to Tier-1'
}

fn test_dangling_alias_is_error() {
	if _ := cx_text_canonical('[root [*missing]]') {
		assert false, 'a dangling alias must be a hard canonical error'
	}
}

fn test_dangling_merge_is_noop_strip() {
	// L003 is warn-level: a merge to a missing anchor strips the ref, inlines
	// nothing — the host stands alone.
	got := cx_text_canonical('[root [production *missing host=prod]]') or {
		assert false, 'dangling merge must not error: ${err}'
		return
	}
	assert !got.contains('*missing'), 'dangling merge ref must be stripped: ${got}'
	assert got.contains('[production host=prod]'), got
}

fn test_cyclic_alias_is_error() {
	if _ := cx_text_canonical('[root [a &x [*x]]]') {
		assert false, 'a cyclic anchor reference must be a hard error'
	}
}

// ── #1233: aliases are shared, and expansion is bounded ──────────────────────
//
// Two aliases per level referencing the previous anchor double the resolved
// tree per level: depth 8 is a few hundred nodes and resolves; depth 20 would
// be ~2^20 × the anchor and must refuse naming the bound in bounded time —
// the resolver counts as it shares, so the refusal comes long before any
// exponential work is done. The canonical text of a legitimate reuse is
// unchanged (test_alias_equivalent_to_inline above is the identity proof).
fn doubling_alias_doc(depth int) string {
	mut src := '[root [a0 &l0 x=1]'
	for i in 1 .. depth + 1 {
		src += ' [a${i} &l${i} [*l${i - 1}] [*l${i - 1}]]'
	}
	return src + ' [*l${depth}]]'
}

fn test_doubling_aliases_resolve_inside_the_bound() {
	got := cx_text_canonical(doubling_alias_doc(8)) or {
		assert false, 'depth-8 doubling must resolve: ${err}'
		return
	}
	// Every copy reaches the canonical text — sharing changes the work, not the
	// bytes: a_i holds 2^i leaves, so a0..a8 inline is 2^9 - 1 = 511, plus 2^8
	// under the root's [*l8] = 767.
	assert got.count('[a0 x=1]') == 767, 'expected 767 leaf copies (511 inline + 256 under the root alias), got ${got.count('[a0 x=1]')}'
}

fn test_doubling_aliases_refuse_past_the_bound() {
	sw := time.new_stopwatch()
	mut refused := false
	got := cx_text_canonical(doubling_alias_doc(20)) or {
		msg := err.msg()
		assert msg.contains('amplification bound'), 'refusal must name the bound: ${msg}'
		assert msg.contains('4096'), 'refusal must name the factor: ${msg}'
		assert msg.contains('limits.md'), 'refusal must cite limits.md: ${msg}'
		refused = true
		''
	}
	elapsed := sw.elapsed().milliseconds()
	assert refused, 'depth-20 doubling (~2^21 nodes from a ~1 KB document) must refuse, got ${got.len} bytes'
	assert elapsed < 2000, 'the refusal must come before the exponential work, took ${elapsed} ms'
}
