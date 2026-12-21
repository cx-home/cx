module main

import cx

// CXLS002 suppression under `[of TypeName]` — RULED: EN-1 P6.
//
// These are the FIRST tests for the CXLS002 surface. It shipped
// untested, which is how it kept a message that W2's `[of]` clause made
// false: "non-matching values silently yield ()" is exactly what stops
// being true under `[of]`, where a fall-through raises the NO_MATCH-class
// refusal instead (code.md §8.2).
//
// The suppression matters twice over. The hint's STATEMENT would be
// wrong, and its ADVICE would be harmful: `[else]` is the opt-OUT of
// exhaustiveness, so following the nudge silences CX-L009's by-name
// missing-member report (cli.md §3.5) — the feedback the author asked
// for by writing `[of]` at all. A hint that cannot name the missing
// members should not talk an author out of the checker that can.
//
// `match_diagnostics` is module-private, so these live in `vcx/cmd`
// beside it (the scaffold_test.v precedent) rather than in vcx/tests.

fn diag_codes(source string) []string {
	mut out := []string{}
	for d in match_diagnostics(source) {
		m := d.as_map()
		if c := m['code'] {
			out << c.str()
		}
	}
	return out
}

fn test_cxls002_fires_without_of_clause() {
	// The baseline the hint exists for: a plain multi-arm match with no
	// `[else]` DOES silently yield `()`, so the hint is true and useful.
	codes := diag_codes("[?match \$s\n  [case :ok 'done']\n  [case :err 'failed']]")
	assert 'CXLS002' in codes, 'plain match without [else] must still get the hint: ${codes}'
}

fn test_cxls002_suppressed_under_of_clause() {
	// Same shape plus `[of status]`: the hint must NOT fire.
	codes := diag_codes("[?match \$s [of status]\n  [case :ok 'done']\n  [case :err 'failed']]")
	assert 'CXLS002' !in codes,
		'CXLS002 must be suppressed under [of …] — the message is false there and the advice defeats CX-L009: ${codes}'
}

fn test_cxls002_still_suppressed_by_catchall_without_of() {
	// The pre-existing suppression is unchanged.
	codes := diag_codes("[?match \$s\n  [case :ok 'done']\n  [case _ 'other']]")
	assert 'CXLS002' !in codes, 'a catch-all arm still suppresses the hint: ${codes}'
}

fn test_of_clause_is_not_mistaken_for_an_arm() {
	// The `of` slot is skipped, not counted. Were it treated as an arm —
	// in particular as an `[else]` — every following arm would be
	// reported unreachable (CXLS001), turning a correct match into a
	// wall of false positives.
	codes := diag_codes("[?match \$s [of status]\n  [case :ok 'a']\n  [else 'b']]")
	assert 'CXLS001' !in codes,
		'[of …] must not be read as an arm — arms after it are reachable: ${codes}'
	assert 'CXLS002' !in codes, 'this match has an [else]: ${codes}'
}

fn test_of_clause_alone_does_not_emit_diagnostics() {
	// An `[of]`-bearing match with a catch-all is fully covered and
	// should be silent at this layer; coverage-by-name is CX-L009's job.
	codes := diag_codes("[?match \$s [of status]\n  [case :ok 'a']\n  [case _ 'b']]")
	assert codes.len == 0, 'expected no diagnostics: ${codes}'
}

// ── CXLS001 / CXLS003 pattern-text keying (#1179) ───────────────────────
//
// diagnostics.md keys CXLS001's reuse half on "[case …] PATTERN SOURCE
// TEXT" and CXLS003 on "byte-identical PREDICATE source text". The arm's
// BODY is not part of either key. The original extractor walked forward to
// the next top-level `:` or `]`, which broke three ways at once — and the
// `key_text != ''` guard made every one of them silent:
//
//   1. an ATOM begins with the scan's own terminator, so `:ok` keyed as ''
//      and the check was skipped (the filed symptom);
//   2. the scan ran past the pattern into the body, so one pattern with two
//      different bodies never matched — that is the real unreachable-arm
//      class, and it was exactly what got missed;
//   3. a typed bind truncated at the `::`, so `$v::int` and `$v::string`
//      keyed alike and were reported as an unreachable duplicate — a FALSE
//      diagnostic on correct code.
//
// So the check was not dead. It fired only where pattern AND body were both
// identical, plus that false positive. Each test below names the shape it
// pins, because the failure mode here is silence rather than a wrong answer.

fn test_cxls001_fires_for_duplicate_atom_patterns() {
	// The filed repro: `:ok` twice. Keyed '' before, so nothing fired.
	codes := diag_codes("[?match \$s\n  [case :ok 'a']\n  [case :ok 'b']]")
	assert 'CXLS001' in codes, 'duplicate atom pattern must be unreachable: ${codes}'
}

fn test_cxls001_fires_when_only_the_body_differs() {
	// The class the old keying could not see at all: same pattern, different
	// bodies. This is what an unreachable arm actually looks like in real code.
	codes := diag_codes("[?match \$s\n  [case 1 'a']\n  [case 1 'b']]")
	assert 'CXLS001' in codes, 'same pattern with differing bodies is still a duplicate: ${codes}'
}

fn test_cxls001_fires_for_duplicate_string_and_element_patterns() {
	s := diag_codes("[?match \$s\n  [case 'x' 'a']\n  [case 'x' 'b']]")
	assert 'CXLS001' in s, 'duplicate string pattern: ${s}'
	e := diag_codes("[?match \$s\n  [case [err \$e] 'a']\n  [case [err \$e] 'b']]")
	assert 'CXLS001' in e, 'duplicate element pattern: ${e}'
}

fn test_cxls001_silent_on_distinct_patterns() {
	// The other half of the contract — distinct patterns must stay quiet.
	for src in [
		"[?match \$s\n  [case :ok 'a']\n  [case :err 'b']]",
		"[?match \$s\n  [case 1 'a']\n  [case 2 'b']]",
		"[?match \$s\n  [case [err \$e] 'a']\n  [case [ok \$v] 'b']]",
	] {
		codes := diag_codes(src)
		assert 'CXLS001' !in codes, 'distinct patterns must not warn: ${src} -> ${codes}'
	}
}

fn test_cxls001_does_not_conflate_typed_binds() {
	// The false positive. `$v::int` and `$v::string` are different patterns;
	// truncating at the `::` made them one and warned about correct code.
	codes := diag_codes("[?match \$s\n  [case \$v::int 'a']\n  [case \$v::string 'b']]")
	assert 'CXLS001' !in codes, 'differently-typed binds are distinct patterns: ${codes}'
	// The genuine duplicate of that shape must still warn.
	same := diag_codes("[?match \$s\n  [case \$v::int 'a']\n  [case \$v::int 'b']]")
	assert 'CXLS001' in same, 'identically-typed binds ARE a duplicate: ${same}'
}

fn test_cxls003_fires_for_duplicate_when_predicates() {
	// CXLS003 keys on the same extractor, so it was equally blind: the body
	// was in the key, and two `[when]` arms differing only in body never
	// consolidated.
	codes := diag_codes("[?match \$s\n  [when [> \$x 1] 'a']\n  [when [> \$x 1] 'b']]")
	assert 'CXLS003' in codes, 'byte-identical [when] predicates should consolidate: ${codes}'
	distinct := diag_codes("[?match \$s\n  [when [> \$x 1] 'a']\n  [when [< \$x 9] 'b']]")
	assert 'CXLS003' !in distinct, 'distinct predicates must not consolidate: ${distinct}'
}

fn test_pattern_key_stops_at_the_pattern() {
	// Directly on the extractor, so a regression names the cause rather than
	// a downstream symptom. Offsets are the pattern start in each source.
	src := "[?match \$s [case :ok 'body']]"
	pos := cx.Position{ offset: src.index(":ok") or { -1 }, line: 1, col: 1 }
	assert source_slice_around(src, pos) == ':ok', 'key must be the pattern alone, got `${source_slice_around(src, pos)}`'
}
