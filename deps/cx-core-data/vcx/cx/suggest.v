module cx

// suggest.v — the ONE "did you mean …?" rule (#1058 T1.5), Ring-0.
//
// Two of cx's registries are CLOSED and enumerable: the §4.1 directive set,
// and (at the point of failure) a module's export list. So a miss in either
// one can name the candidate, not just the registry — `[?foreach]` is one
// edit from `[?for]`, and `strings:spilt` is one transposition from
// `strings:split`. Naming the registry was already good; naming the candidate
// is one pass over a list the caller is already holding.
//
// It lives in Ring-0 because both consumers need it and they are in different
// rings: the program parser (`cx`) for the directive registry, and the
// evaluator (`code`) for callables. `cx-stdlib/similar`'s scorer family
// delegates its Levenshtein leg here rather than keeping a second copy — one
// edit distance in the tree.

// levenshtein_distance is the classic two-row edit distance over runes.
pub fn levenshtein_distance(a []rune, b []rune) int {
	if a.len == 0 {
		return b.len
	}
	if b.len == 0 {
		return a.len
	}
	mut prev := []int{len: b.len + 1, init: index}
	mut cur := []int{len: b.len + 1}
	for i in 1 .. a.len + 1 {
		cur[0] = i
		for j in 1 .. b.len + 1 {
			cost := if a[i - 1] == b[j - 1] { 0 } else { 1 }
			mut best := prev[j] + 1 // deletion
			if cur[j - 1] + 1 < best { // insertion
				best = cur[j - 1] + 1
			}
			if prev[j - 1] + cost < best { // substitution
				best = prev[j - 1] + cost
			}
			cur[j] = best
		}
		for j in 0 .. b.len + 1 {
			prev[j] = cur[j]
		}
	}
	return prev[b.len]
}

// nearest_name answers the single closest member of `candidates` to `name`, or
// none when nothing is close enough to be worth saying.
//
// THE THRESHOLD IS THE WHOLE DESIGN. A suggestion that is wrong is worse than
// no suggestion: it sends the reader to check a name they never wrote. Two
// signals admit a candidate, and a TIE under either answers none — two
// equally-close candidates mean the analysis does not know which was meant:
//
//   • EDIT DISTANCE ≤ 2 (3 for a name over 12 characters). Covers the ordinary
//     typo, including a transposition, which Levenshtein charges as two edits:
//     `doubel` → `double`.
//   • PREFIX. One name is a prefix of the other and the shorter is at least
//     three characters. This is the signal edit distance underweights against
//     a SHORT target: `foreach` → `for` is four edits, far outside any sane
//     budget, and is nonetheless the report's own headline case. `[?to]` stays
//     unanswered because `to-sequence` / `to-array` / `to-map` tie.
//
// Distance wins over prefix when both fire, so an exact-ish typo is never
// displaced by a longer name that happens to start the same way.
pub fn nearest_name(name string, candidates []string) ?string {
	if name.len == 0 {
		return none
	}
	nr := name.runes()
	budget := if nr.len > 12 { 3 } else { 2 }
	mut best := ''
	mut best_d := budget + 1
	mut tied := false
	mut prefix_hit := ''
	mut prefix_tied := false
	for c in candidates {
		if c == name {
			return none // an exact member: the caller's failure is not a typo
		}
		cr := c.runes()
		if name_is_prefix_pair(name, c) {
			if prefix_hit == '' {
				prefix_hit = c
			} else if prefix_hit != c {
				prefix_tied = true
			}
		}
		// Cheap reject before the O(n·m) walk: a length gap wider than the
		// budget cannot be closed by that many edits.
		if cr.len - nr.len > budget || nr.len - cr.len > budget {
			continue
		}
		d := levenshtein_distance(nr, cr)
		if d < best_d {
			best_d = d
			best = c
			tied = false
		} else if d == best_d && c != best {
			tied = true
		}
	}
	if best != '' && best_d <= budget && !tied {
		return best
	}
	if prefix_hit != '' && !prefix_tied {
		return prefix_hit
	}
	return none
}

// name_is_prefix_pair reports the prefix relation both ways, with a
// three-character floor on the shorter name so one- and two-letter names do
// not become universal suggestions.
fn name_is_prefix_pair(a string, b string) bool {
	shorter := if a.len < b.len { a } else { b }
	longer := if a.len < b.len { b } else { a }
	if shorter.len < 3 || shorter.len == longer.len {
		return false
	}
	return longer.starts_with(shorter)
}

// suggestion_suffix renders the closest candidate as a diagnostic tail, or the
// empty string when there is nothing to suggest — so a call site can append it
// unconditionally. `render` wraps the name in the surface the reader would
// actually type (`[?for]`, `strings:split`).
pub fn suggestion_suffix(name string, candidates []string, prefix string, suffix string) string {
	near := nearest_name(name, candidates) or { return '' }
	return ' — did you mean `${prefix}${near}${suffix}`?'
}
