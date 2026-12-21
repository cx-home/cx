module cx

// ── The THROWN half of the ONE `[out-err …]` grader (RULED: 1408-a; D56a) ────
//
// 1408-a gave the `[out-err …]` channel one grader, in `code`
// (code/out_err_matches.v). Its THROWN path — a V error has no structure, so a
// refusal is read by the CXER token its message carries (R3.12 / audit F-19)
// — is pure string work over the message and the fixture body, and the `cx
// fmt` suite core needs it: that core is in Ring 0 since D56a (the `grading`
// module the data cx links, which cannot import `code`). So this half moved
// here UNCHANGED, the way CR-9 moved the fmt cone: `code` keeps the VALUE
// path (it reads a rendered `[err …]` image through render_canonical) and
// keeps its `code.out_err_matches_thrown{,_strict}` spellings as aliases of
// these, so there is still exactly one reading of each question.

// out_err_matches_thrown — R3.12 / audit F-19, UNCHANGED by 1408-a. A THROWN
// (V-error) parse/eval failure satisfies an `out-err` case only when its
// message carries the expected CXER code; with no CXER token in the body the
// whole expected string must appear. An empty body never matches a throw.
pub fn out_err_matches_thrown(msg string, out_err string) bool {
	oe := out_err.trim_space()
	if oe == '' {
		return false
	}
	tok := out_err_first_code_token(oe)
	if tok == '' {
		return msg.contains(oe)
	}
	return msg.contains(tok)
}

// out_err_matches_thrown_strict is the document runners' reading of the same
// throw: the codec and `fmt` fixtures pin the refusal's TEXT, not only its
// code, so the body must appear whole AND the code check applies. Splitting
// the two readings by name keeps both honest — neither runner carries a copy.
pub fn out_err_matches_thrown_strict(msg string, out_err string) bool {
	oe := out_err.trim_space()
	if oe == '' {
		return false
	}
	return out_err_matches_thrown(msg, oe) && msg.contains(oe)
}

// out_err_first_code_token reads the first `CXER…` token in a string, or ''.
pub fn out_err_first_code_token(s string) string {
	at := out_err_next_cxer(s, 0)
	if at < 0 {
		return ''
	}
	return out_err_code_token_at(s, at)
}

// out_err_next_cxer returns the index of the next literal `CXER`, or -1.
pub fn out_err_next_cxer(s string, from int) int {
	mut i := if from < 0 { 0 } else { from }
	for i + 4 <= s.len {
		if s[i] == `C` && s[i + 1] == `X` && s[i + 2] == `E` && s[i + 3] == `R` {
			return i
		}
		i++
	}
	return -1
}

// out_err_code_token_at reads the token starting at `at` — `CXER` plus the run
// of code characters after it. The corpus carries both numeric codes
// (`CXER0271`) and named ones (`CXER-XSP-AUTH-STATE`, `CXERLEX-RANGE`), so the
// run admits letters, digits and `-`; a trailing `-` (prose, not code) is not
// part of the token.
pub fn out_err_code_token_at(s string, at int) string {
	mut i := at + 4
	for i < s.len {
		if !out_err_is_code_char(s[i]) {
			break
		}
		i++
	}
	mut tok := s[at..i]
	for tok.ends_with('-') {
		tok = tok[..tok.len - 1]
	}
	return tok
}

fn out_err_is_code_char(c u8) bool {
	if c >= `0` && c <= `9` {
		return true
	}
	if c >= `A` && c <= `Z` {
		return true
	}
	if c >= `a` && c <= `z` {
		return true
	}
	return c == `-`
}
