module code

import cx

// ── The ONE `[out-err …]` grader (RULED: 1408-a) ─────────────────────────────
//
// Every fixture runner used to carry its own copy of this decision, and every
// copy said the same weak thing: `rendered.contains(body)`. Containment over
// the WHOLE rendered image means a case pinning `cx-err:CXER0271` passes on
// `[err code=cx-err:CXER5306 … [cause [err code=cx-err:CXER0271 …]]]` — the
// wrap is invisible to the corpus, which is how an implementation can start
// restating another layer's answer with nobody noticing. 1408-a closes it:
//
//   • a body carrying a `cx-err:CXERnnnn` token pins the TOP-LEVEL `code` of
//     the rendered err by EQUALITY;
//   • a `cause=cx-err:CXERmmmm` token in the same body pins the code of a
//     `[cause]` descendant — the declarative form of the out-text pair-reading
//     idiom (`session-065`), which stays legal;
//   • a body with no CXER token keeps whole-string containment, read over the
//     TOP-LEVEL image (the `[cause …]` subtrees elided), so prose cannot be
//     satisfied by a cause's message either;
//   • the THROWN path (R3.12) is unchanged — a V error has no structure.
//
// A rendered value that is not a top-level `[err …]` element has no top-level
// code to pin; it keeps containment over its cause-elided image. The rule is
// about WHICH err's code the token names, and a non-err result names none.

// out_err_matches grades a rendered result image against an `[out-err …]`
// body. `rendered` is `render_canonical`'s image (the §11.1a EV-RESULT-IMAGE);
// `out_err` is the fixture section verbatim.
pub fn out_err_matches(rendered string, out_err string) bool {
	oe := out_err.trim_space()
	if oe == '' {
		// An empty expectation never matches: a case that declares the
		// negative channel must say what it expects.
		return false
	}
	cause_tok, residual := out_err_split_cause(oe)
	top_tok := out_err_leading_code_token(residual)
	node := cx.parse_data_node(rendered.trim_space()) or {
		// Not a readable image (a subprocess tail, a thrown message that
		// reached this path): no structure to read, containment stands.
		return cause_tok == '' && rendered.contains(residual)
	}
	// An image with no `[cause]` to elide is read as the runner handed it
	// over: re-rendering a re-parsed image is a round trip this grader has no
	// business depending on (a bare scalar's kind is decided on READ — R6 /
	// 831-1a′), so it is taken only when there is actually a cause to remove.
	image := if out_err_has_cause(node) { out_err_top_image(node) } else { rendered }
	if cause_tok != '' && !out_err_cause_carries(node, cause_tok) {
		return false
	}
	if top_tok != '' {
		top_code := out_err_top_code(node)
		if top_code != '' && cx.out_err_first_code_token(top_code) != top_tok {
			return false
		}
	}
	if residual == '' {
		return true
	}
	if image.contains(residual) {
		return true
	}
	// cx-private#1821 §18 (gap-294, RULED: GAPS-2): an expected text that
	// spans lines is compared with the err's MESSAGE VALUE, not with its
	// escaped rendering — the canonical image writes a newline inside the
	// message as the two characters `\n`, so a body holding a real newline
	// could never be found there and a multi-line refusal was ungradable.
	if residual.contains('\n') {
		msg := out_err_top_message(node)
		if msg != '' && msg.contains(residual) {
			return true
		}
		return image.contains(residual.replace('\r\n', '\n').replace('\n', '\\n'))
	}
	return false
}

// out_err_top_message reads the `message` attribute VALUE of a top-level
// `[err …]` (the unescaped text), or '' when the image is not an err element.
fn out_err_top_message(n cx.Node) string {
	if !n.is_element() {
		return ''
	}
	el := n.element()
	if el.name != 'err' {
		return ''
	}
	sv := el.attr_val('message') or { return '' }
	return cx.scalar_value_str_public(sv)
}

// ── The THROWN path (R3.12 / audit F-19, UNCHANGED by 1408-a) ────────────────
//
// A V error has no structure, so the thrown reading is pure string work — and
// since D56a the `cx fmt` suite core that needs it is Ring 0 (cx-core-data's
// `grading` module, which cannot import this one). So that half moved,
// unchanged, to Ring 0 (cx/out_err_thrown.v in the cx-core-data pin), the way
// CR-9 moved the fmt cone, and these two keep their `code.`-qualified
// spellings as ALIASES: one reading of each question, two spellings.

// out_err_matches_thrown — a THROWN (V-error) parse/eval failure satisfies an
// `out-err` case only when its message carries the expected CXER code; with no
// CXER token in the body the whole expected string must appear. An empty body
// never matches a throw. See cx.out_err_matches_thrown.
pub fn out_err_matches_thrown(msg string, out_err string) bool {
	return cx.out_err_matches_thrown(msg, out_err)
}

// out_err_matches_thrown_strict is the document runners' reading of the same
// throw: the codec and `fmt` fixtures pin the refusal's TEXT, not only its
// code. See cx.out_err_matches_thrown_strict.
pub fn out_err_matches_thrown_strict(msg string, out_err string) bool {
	return cx.out_err_matches_thrown_strict(msg, out_err)
}

// ── body reading ─────────────────────────────────────────────────────────────

// out_err_split_cause lifts a `cause=cx-err:CXERmmmm` token out of the body,
// returning (the cause token, the body without it). Only the token span is
// removed, so the rest of the body reads exactly as it always did.
fn out_err_split_cause(oe string) (string, string) {
	at := oe.index('cause=') or { return '', oe }
	start := at + 'cause='.len
	c := cx.out_err_next_cxer(oe, start)
	if c < 0 {
		return '', oe
	}
	tok := cx.out_err_code_token_at(oe, c)
	rest := (oe[..at] + oe[c + tok.len..]).trim_space()
	return tok, rest
}

// out_err_leading_code_token reads the body's OWN code token: the one it
// OPENS with, optionally spelled with the `cx-err:` prefix. Position is the
// whole rule — `cx-err:CXER3106 E_JSON_DUPLICATE_KEY: 3:9: a` names a code and
// then quotes the message, while `… and 1 further refusal: tighten verb=create
// consequence=reversible (cx-err:CXER4878)` QUOTES a code inside prose about
// the message and asserts nothing about the top-level. Reading a token from
// anywhere would turn the second into a claim its author never made.
fn out_err_leading_code_token(s string) string {
	t := s.trim_space()
	if t.starts_with('cx-err:CXER') {
		return cx.out_err_code_token_at(t, 'cx-err:'.len)
	}
	if t.starts_with('CXER') {
		return cx.out_err_code_token_at(t, 0)
	}
	return ''
}

// The token readers — the first `CXER…` token of a string, the next literal
// `CXER`, the token at an index — moved to Ring 0 with the thrown path
// (cx.out_err_first_code_token, cx.out_err_next_cxer, cx.out_err_code_token_at;
// D56a); the value path above and below reads them there, unchanged.

// ── image reading ────────────────────────────────────────────────────────────

// out_err_top_code reads the `code` attribute of a top-level `[err …]`, or ''
// when the image is not an err element.
fn out_err_top_code(n cx.Node) string {
	if !n.is_element() {
		return ''
	}
	el := n.element()
	if el.name != 'err' {
		return ''
	}
	sv := el.attr_val('code') or { return '' }
	return cx.scalar_value_str_public(sv)
}

// out_err_has_cause reports whether the image carries a `[cause …]` anywhere.
fn out_err_has_cause(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	el := n.element()
	for it in el.items {
		if it.is_element() && it.element_head().name == 'cause' {
			return true
		}
		if out_err_has_cause(it) {
			return true
		}
	}
	return false
}

// out_err_top_image renders the value with every `[cause …]` subtree elided —
// the image the body's prose is read over.
fn out_err_top_image(n cx.Node) string {
	return render_canonical(out_err_strip_causes(n))
}

fn out_err_strip_causes(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	el := n.element()
	mut items := []cx.Node{}
	for it in el.items {
		if it.is_element() && it.element_head().name == 'cause' {
			continue
		}
		items << out_err_strip_causes(it)
	}
	mut e2 := *el
	e2.items = items
	return cx.mk_element(e2)
}

// out_err_cause_carries reports whether some `[cause]` descendant carries an
// err whose code is `tok`.
fn out_err_cause_carries(n cx.Node, tok string) bool {
	if !n.is_element() {
		return false
	}
	el := n.element()
	if el.name == 'cause' {
		if out_err_subtree_has_code(n, tok) {
			return true
		}
	}
	for it in el.items {
		if out_err_cause_carries(it, tok) {
			return true
		}
	}
	return false
}

fn out_err_subtree_has_code(n cx.Node, tok string) bool {
	if !n.is_element() {
		return false
	}
	el := n.element()
	if el.name == 'err' {
		if sv := el.attr_val('code') {
			if cx.out_err_first_code_token(cx.scalar_value_str_public(sv)) == tok {
				return true
			}
		}
	}
	for it in el.items {
		if out_err_subtree_has_code(it, tok) {
			return true
		}
	}
	return false
}
