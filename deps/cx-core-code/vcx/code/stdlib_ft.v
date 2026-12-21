@[has_globals]
module code

import cx
import math

// stdlib_ft.v — native primitives backing the `cx-stdlib/ft` fulltext
// search module (spec/03-approved/stdlib/ft.md). A naive in-memory inverted index is
// built per call; tokenization (UAX-#29-ish segmentation → case-fold →
// stopword-removal → Porter2 stem), TF-IDF / BM25 scoring, phrase /
// boolean / field query evaluation, and snippet extraction all run in
// native V (none of it is expressible in pure CX). The bundle `[?def]`
// bodies (stdlib_src_ft) forward to the `ft-`-prefixed prims dispatched
// here via stdlib_dispatch.v.
//
// An Index is an OPAQUE in-memory value (§1) — a heap FtIndex registered
// in a process-global registry, referenced by an integer handle carried
// on the returned `[ft-index handle=N]` element (the same handle idiom as
// cx-platform/store). Errors are VALUES (mk_err), not exceptions.
//
// Custom tokenizers (§3.1) are CX closures and must be applied with the
// evaluator env in scope; that one path runs through the env-aware
// `ft_stdlib_builtin_env` hook called from dispatch_call_l. Everything
// else is env-free and routes through `ft_stdlib_builtin`.

// ── registry / index state ───────────────────────────────────────────

// FtDoc is one indexed document: its surface id, the flat token stream
// (for default-field search), per-field token streams (for field
// restriction), and the token count (document length, for scoring).
struct FtDoc {
mut:
	id           string
	tokens       []string
	positions    map[string][]int // token → SLOT positions (pre-stopword; ft.md §2)
	field_tokens map[string][]string
	// slots is the POSITIONAL token stream: one slot per pre-stopword
	// segmented token, in original order; a slot holds the pipelined
	// (case-folded, stemmed) token, or '' where the pipeline dropped it
	// (stopword / sub-min-length). Positions therefore survive stopword
	// configuration — ft.md §2 (decision 3a): "a removed stopword still
	// consumes its position", so slop / NEAR distances are stable.
	slots        []string
	field_slots  map[string][]string
	length       int
	own_id       bool // the document carries its own `id`; else its id is its live ordinal (d1, d2, …)
}

// FtIndex is the opaque in-memory inverted index.
@[heap]
struct FtIndex {
mut:
	docs           []FtDoc
	df             map[string]int // document frequency per term
	term_count     int            // distinct terms
	total_len      int            // sum of doc lengths (for avg_dl)
	fields         []string       // indexed field names (field restriction)
	// build options carried so `search` can tokenize the query the same way
	language       string = 'en'
	case_sensitive bool
	stemmer        string = 'en'
	stopwords_mode string = 'default' // "default" | "none" | "custom"
	stopwords_set  map[string]bool
	min_token_len  int = 2
	// ft.md §6: the postings — for each term, the ascending indexes of the
	// documents holding it in their default stream (`postings`) or in field
	// f (`fpostings`, keyed f + 0x1f + term). A search visits only the
	// documents its query's postings admit (ft_query_candidates).
	postings  map[string][]int
	fpostings map[string][]int
	// ft.md §6 maintenance: a removed document stays in place, dead, and
	// leaves the statistics (df, lengths, fields) — the Index answers what an
	// Index built over its live documents, in order, answers. `dead_bit` is a
	// Fenwick tree over the dead flags (an id-less document's id is its live
	// ordinal); `field_docs` counts the live documents holding each field.
	dead        []bool
	dead_bit    []int
	live        int
	field_docs  map[string]int
	field_set   map[string]bool // explicit + discovered field names
	explicit    map[string]bool // the fields the options named
	fields_auto bool
	custom_tok  bool // built from a custom tokenizer's streams: no document can be added
	// ft.md §6a: the compact form — the documents as term numbers in byte
	// buffers (ft_compact.v); `docs` stays empty
	compact &FtCompact = unsafe { nil }
}

__global (
	// cx-core-code#138: the locked table (handle_registry.v), allocated in code's init()
	// before any thread exists — `[par k]` workers register and look up FtIndexs concurrently.
	g_ft_reg &HandleRegistry
)

// ft_reg_init allocates this file's registry; called once from code's init().
fn ft_reg_init() {
	g_ft_reg = new_handle_registry()
}

fn ft_register(idx &FtIndex) int {
	return g_ft_reg.add(voidptr(idx))
}

fn ft_lookup(id int) ?&FtIndex {
	p := g_ft_reg.get(id)
	if p == unsafe { nil } {
		return none
	}
	return unsafe { &FtIndex(p) }
}

pub fn ft_index_of(n cx.Node) ?&FtIndex {
	if n.is_element() && n.element_head().name == 'ft-index' {
		n_el := n.element()
		for a in n_el.attrs {
			if a.name == 'handle' {
				id := cx.scalar_value_str_public(a.value).int()
				return ft_lookup(id)
			}
		}
	}
	return none
}

fn ft_index_element(id int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'ft-index'
		attrs: [cx.Attribute{
			name:  'handle'
			value: cx.sv_of(i64(id))
		}]
	})
}

// ── value builders ───────────────────────────────────────────────────

fn ft_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn ft_int(v i64) cx.Node {
	return cx.mk_int(v)
}

fn ft_float(v f64) cx.Node {
	return cx.mk_float(v)
}

fn ft_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

fn ft_map(keys []string, vals []cx.Node) cx.Node {
	mut entries := []cx.MapEntry{cap: keys.len}
	for i, k in keys {
		entries << cx.mk_entry(k, vals[i])
	}
	return cx.mk_map(entries)
}

fn ft_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	if n.is_text_node() {
		n_txt := n.text_node()
		return n_txt.value
	}
	note_operand_fault('ft', 'ft-', 'string', n)
	return none
}

// ft_node_text returns the textual value of any scalar/text node.
fn ft_node_text(n cx.Node) ?string {
	match n.kind() {
		.scalar_node {
			v := n.scalar_value()
			match v.kind() {
				.string_kind { return v.string_value() }
				.int_kind { return v.int_value().str() }
				.float_kind { return cx.scalar_value_str_public(v) }
				.bool_kind { return if v.bool_value() { 'true' } else { 'false' } }
				.null_kind { return '' }
			}
		}
		.text_node {
			n_txt := n.text_node()
			return n_txt.value
		}
		else {
			return none
		}
	}
}

fn ft_seq_items(n cx.Node) ?[]cx.Node {
	if n.is_array_node() {
		return n.array_items() // cx-examples#249: the compact array value
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == '__cx_seq__' || n_el.name == '__cx_arr__' || n_el.name == ''
			|| n_el.name == 'sequence' || n_el.name == 'array' {
			return n_el.items
		}
	}
	return none
}

fn ft_map_entries(n cx.Node) ([]string, []cx.Node, bool) {
	mut keys := []string{}
	mut vals := []cx.Node{}
	if n.is_map_node() {
		for e in n.map_entries() {
			keys << e.key_str()
			// A declaration-only entry carries NO value; the envelope's
			// empty-bodied entry read as the empty string, so it still does.
			if e.is_decl() {
				vals << ft_str('')
			} else {
				vals << e.value
			}
		}
		return keys, vals, true
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name == 'map' {
			for it in n_el.items {
				if it.is_element() {
					it_el := it.element()
					keys << it_el.name
					if it_el.items.len > 0 {
						vals << it_el.items[0]
					} else {
						vals << ft_str('')
					}
				}
			}
			// element-with-attrs map shape: `{k: v}` may parse as a map
			// element whose entries live in attrs.
			for a in n_el.attrs {
				keys << a.name
				vals << ft_str(cx.scalar_value_str_public(a.value))
			}
			return keys, vals, true
		}
	}
	return keys, vals, false
}

fn ft_map_get(n cx.Node, key string) ?cx.Node {
	keys, vals, ok := ft_map_entries(n)
	if !ok {
		return none
	}
	for i, k in keys {
		if k == key {
			return vals[i]
		}
	}
	return none
}

// ── stopwords ─────────────────────────────────────────────────────────

const ft_stopwords_en = 'a an and are as at be by for from has have he in is it its of on or that the to was were will with you your this these those they them their there here when where why how what which who whom whose'

// ft_languages_known is the set of language tags the tokenizer accepts
// (§2.1 table + bundled stopword languages). Anything else → CXER1201.
const ft_languages_known = ['en', 'es', 'fr', 'de', 'pt', 'it', 'ru', 'nl', 'ja', 'zh', 'th',
	'ko', 'ar', 'hi']

fn ft_language_known(tag string) bool {
	return tag in ft_languages_known
}

// ft_stopwords_en_set is the bundled English list as a set, built on first use
// and published once (the cx-core-code#63 pattern: no map built before main).
// The pipeline asks it for every token of every document stream and field a
// full-text index folds (cx-platform-store#57); building it per call was a
// split and fifty map inserts each time.
__global g_ft_stopwords_en voidptr

fn ft_stopwords_en_set() &map[string]bool {
	p := C.atomic_load_ptr(unsafe { voidptr(&g_ft_stopwords_en) })
	if p != unsafe { nil } {
		return unsafe { &map[string]bool(voidptr(p)) }
	}
	m := &map[string]bool{}
	unsafe {
		*m = ft_stopwords_set_of(ft_stopwords_en)
	}
	C.atomic_store_ptr(unsafe { voidptr(&g_ft_stopwords_en) }, voidptr(m))
	return m
}

fn ft_stopwords_set_of(words string) map[string]bool {
	mut set := map[string]bool{}
	for w in words.split(' ') {
		set[w] = true
	}
	return set
}

// ft_pipeline_stops answers whether the pipeline drops `tok` as a stopword:
// the bundled list for `default` (only `en` is materialized; other bundled
// languages default to no stopwords, matching the spec table's §2.1 intent
// and ft-018: a non-bundled language keeps "the"), the given set for
// `custom`, nothing otherwise.
fn ft_pipeline_stops(p FtPipeline, en &map[string]bool, tok string) bool {
	if p.stopwords_mode == 'default' {
		return p.language == 'en' && unsafe { tok in *en }
	}
	if p.stopwords_mode == 'custom' {
		return tok in p.stopwords_set
	}
	return false
}

// ── tokenization pipeline ─────────────────────────────────────────────

// ft_segment splits text into raw word tokens (UAX-#29-ish): runs of
// letters / digits, with apostrophes kept inside a word (contractions)
// and `.`/`,` kept between digits (numbers like 1,234.56). Punctuation
// otherwise drops.
fn ft_segment(text string) []string {
	for i in 0 .. text.len {
		if text[i] > 127 {
			return ft_segment_runes(text)
		}
	}
	// ASCII: the same rules over bytes, each token a slice copied once (the
	// rune path builds a rune array of the text and one per token)
	mut out := []string{}
	mut start := -1
	for i := 0; i < text.len; i++ {
		b := text[i]
		if ft_is_word_byte(b) {
			if start < 0 {
				start = i
			}
		} else if b == `'` && start >= 0 && i + 1 < text.len && ft_is_word_byte(text[i + 1]) {
			// intra-word apostrophe (don't).
		} else if (b == `.` || b == `,`) && start >= 0 && i + 1 < text.len
			&& text[i + 1] >= `0` && text[i + 1] <= `9` && text[i - 1] >= `0` && text[i - 1] <= `9` {
			// numeric separator (1,234.56).
		} else if start >= 0 {
			out << text[start..i]
			start = -1
		}
	}
	if start >= 0 {
		out << text[start..]
	}
	return out
}

fn ft_is_word_byte(b u8) bool {
	return (b >= `a` && b <= `z`) || (b >= `A` && b <= `Z`) || (b >= `0` && b <= `9`)
}

// ft_segment_runes is ft_segment over a text with a non-ASCII rune.
fn ft_segment_runes(text string) []string {
	mut out := []string{}
	runes := text.runes()
	mut cur := []rune{}
	for i, r in runes {
		if ft_is_word_rune(r) {
			cur << r
		} else if r == `'` && cur.len > 0 && i + 1 < runes.len && ft_is_word_rune(runes[i + 1]) {
			// intra-word apostrophe (don't).
			cur << r
		} else if (r == `.` || r == `,`) && cur.len > 0 && i + 1 < runes.len
			&& ft_is_digit_rune(runes[i + 1]) && ft_is_digit_rune(cur[cur.len - 1]) {
			// numeric separator (1,234.56).
			cur << r
		} else {
			if cur.len > 0 {
				out << cur.string()
				cur = []rune{}
			}
		}
	}
	if cur.len > 0 {
		out << cur.string()
	}
	return out
}

fn ft_is_word_rune(r rune) bool {
	return (r >= `a` && r <= `z`) || (r >= `A` && r <= `Z`) || (r >= `0` && r <= `9`)
		|| r > 127
}

fn ft_is_digit_rune(r rune) bool {
	return r >= `0` && r <= `9`
}

pub struct FtPipeline {
pub:
	language       string
	case_sensitive bool
	stem_lang      string // "en" | "none"
	stopwords_mode string // "default" | "none" | "custom"
	stopwords_set  map[string]bool
	min_token_len  int
}

// ft_run_pipeline runs case-fold → stopword-removal → stem over a list of
// already-segmented raw tokens, dropping tokens below min length.
fn ft_run_pipeline(raw []string, p FtPipeline) []string {
	mut out := []string{}
	en := if p.stopwords_mode == 'default' && p.language == 'en' {
		ft_stopwords_en_set()
	} else {
		unsafe { &map[string]bool(nil) }
	}
	for tok0 in raw {
		mut tok := tok0
		if !p.case_sensitive {
			tok = tok.to_lower()
		}
		if ft_pipeline_stops(p, en, tok) {
			continue
		}
		if p.stem_lang == 'en' {
			tok = ft_porter2(tok)
		}
		if tok.len == 0 {
			continue
		}
		// min-token-length is measured in runes; stopwords already removed.
		if tok.runes().len < p.min_token_len {
			continue
		}
		out << tok
	}
	return out
}

// ft_tokenize_full = segment + pipeline (the §3.5 tokenize surface).
pub fn ft_tokenize_full(text string, p FtPipeline) []string {
	return ft_run_pipeline(ft_segment(text), p)
}

// ft_run_pipeline_slots runs the pipeline preserving POSITIONS: the
// result is parallel to `raw` — one slot per input token, holding the
// pipelined token or '' where the pipeline dropped it (stopword /
// sub-min-length). Positions are assigned before stopword removal
// (ft.md §2): a removed stopword still consumes its slot.
fn ft_run_pipeline_slots(raw []string, p FtPipeline) []string {
	mut out := []string{cap: raw.len}
	en := if p.stopwords_mode == 'default' && p.language == 'en' {
		ft_stopwords_en_set()
	} else {
		unsafe { &map[string]bool(nil) }
	}
	for tok0 in raw {
		mut tok := tok0
		if !p.case_sensitive {
			tok = tok.to_lower()
		}
		if ft_pipeline_stops(p, en, tok) {
			out << ''
			continue
		}
		if p.stem_lang == 'en' {
			tok = ft_porter2(tok)
		}
		if tok.len == 0 || (tok.len < p.min_token_len * 4 && tok.runes().len < p.min_token_len) {
			out << ''
			continue
		}
		out << tok
	}
	return out
}

// ft_slots_compact drops the '' placeholders — the compact token stream
// (frequency / keyword surface) derived from a slot stream.
fn ft_slots_compact(slots []string) []string {
	mut out := []string{cap: slots.len}
	for s in slots {
		if s.len > 0 {
			out << s
		}
	}
	return out
}

// ── Porter2 (English Snowball) stemmer ────────────────────────────────
// A faithful implementation of the Snowball English (Porter2) algorithm,
// sufficient for the conformance family-collapse fixtures and general use.

fn ft_is_vowel(s string, i int) bool {
	if i < 0 || i >= s.len {
		return false
	}
	c := s[i]
	if c == `a` || c == `e` || c == `i` || c == `o` || c == `u` {
		return true
	}
	if c == `y` {
		// y is a vowel unless preceded by a vowel.
		if i == 0 {
			return false
		}
		return !ft_is_vowel(s, i - 1)
	}
	return false
}

fn ft_porter2(word0 string) string {
	if word0.len <= 2 {
		return word0
	}
	mut w := word0
	// step 0a: leading apostrophe removal handled by segmenter; strip
	// trailing 's apostrophe forms.
	if w.starts_with("'") {
		w = w[1..]
	}
	// replace initial y or y-after-vowel with Y (treated as consonant)
	mut bytes := w.bytes()
	if bytes.len > 0 && bytes[0] == `y` {
		bytes[0] = `Y`
	}
	for i := 1; i < bytes.len; i++ {
		if bytes[i] == `y` && ft_byte_is_vowel(bytes[i - 1]) {
			bytes[i] = `Y`
		}
	}
	w = bytes.bytestr()

	r1, _ := ft_compute_r1r2(w)

	// step 0: possessive suffixes
	if w.ends_with("'s'") {
		w = w[..w.len - 3]
	} else if w.ends_with("'s") {
		w = w[..w.len - 2]
	} else if w.ends_with("'") {
		w = w[..w.len - 1]
	}

	// step 1a
	if w.ends_with('sses') {
		w = w[..w.len - 4] + 'ss'
	} else if w.ends_with('ied') || w.ends_with('ies') {
		stem := w[..w.len - 3]
		if stem.len > 1 {
			w = stem + 'i'
		} else {
			w = stem + 'ie'
		}
	} else if w.ends_with('ss') || w.ends_with('us') {
		// keep
	} else if w.ends_with('s') {
		// delete s if the preceding word part contains a vowel not
		// immediately before the s.
		mut has_vowel := false
		for i in 0 .. w.len - 2 {
			if ft_byte_is_vowel_y(w, i) {
				has_vowel = true
				break
			}
		}
		if has_vowel {
			w = w[..w.len - 1]
		}
	}

	// step 1b
	w = ft_porter2_step1b(w, r1)

	// step 1c: replace y/Y by i if preceded by a consonant and not the
	// first letter.
	if w.len > 2 {
		last := w[w.len - 1]
		if (last == `y` || last == `Y`) && !ft_byte_is_vowel(w[w.len - 2]) {
			w = w[..w.len - 1] + 'i'
		}
	}

	// recompute regions after 1a/1b edits
	r1b, _ := ft_compute_r1r2(w)

	// step 2
	w = ft_porter2_step2(w, r1b)
	r1c, r2c := ft_compute_r1r2(w)

	// step 3
	w = ft_porter2_step3(w, r1c, r2c)
	_, r2d := ft_compute_r1r2(w)

	// step 4
	w = ft_porter2_step4(w, r2d)

	// step 5
	w = ft_porter2_step5(w)

	// turn Y back to y
	w = w.replace('Y', 'y')
	return w
}

fn ft_byte_is_vowel(c u8) bool {
	return c == `a` || c == `e` || c == `i` || c == `o` || c == `u`
}

fn ft_byte_is_vowel_y(s string, i int) bool {
	c := s[i]
	if ft_byte_is_vowel(c) {
		return true
	}
	if c == `y` || c == `Y` {
		if i == 0 {
			return true
		}
		return !ft_byte_is_vowel_y(s, i - 1)
	}
	return false
}

// ft_compute_r1r2 returns the byte offsets where R1 and R2 begin.
fn ft_compute_r1r2(w string) (int, int) {
	// special exceptions for R1
	mut r1 := w.len
	mut start := 0
	for pfx in ft_porter2_r1_prefixes {
		if w.starts_with(pfx) {
			r1 = pfx.len
			start = pfx.len
			break
		}
	}
	if start == 0 {
		r1 = ft_region_after(w, 0)
	}
	r2 := ft_region_after(w, r1)
	return r1, r2
}

// ft_region_after returns the offset of the region after a vowel→consonant
// boundary starting the search at `from`.
fn ft_region_after(w string, from int) int {
	mut i := from
	// find first vowel
	for i < w.len && !ft_byte_is_vowel_y(w, i) {
		i++
	}
	// then first non-vowel after it
	for i < w.len && ft_byte_is_vowel_y(w, i) {
		i++
	}
	if i < w.len {
		return i + 1
	}
	return w.len
}

fn ft_ends_short_syllable(w string) bool {
	// (a) consonant-vowel-consonant where final is not w/x/Y, or
	// (b) at the start: vowel-consonant.
	n := w.len
	if n >= 3 {
		c1 := w[n - 1]
		if !ft_byte_is_vowel(c1) && c1 != `w` && c1 != `x` && c1 != `Y`
			&& ft_byte_is_vowel_y(w, n - 2) && !ft_byte_is_vowel_y(w, n - 3) {
			return true
		}
	}
	if n == 2 {
		return ft_byte_is_vowel_y(w, 0) && !ft_byte_is_vowel_y(w, 1)
	}
	return false
}

fn ft_is_short(w string, r1 int) bool {
	return r1 >= w.len && ft_ends_short_syllable(w)
}

fn ft_porter2_step1b(w0 string, r1 int) string {
	mut w := w0
	if w.ends_with('eed') || w.ends_with('eedly') {
		suf := if w.ends_with('eedly') { 'eedly' } else { 'eed' }
		pos := w.len - suf.len
		if pos >= r1 {
			w = w[..w.len - suf.len] + 'ee'
		}
		return w
	}
	mut matched := false
	mut stem := w
	for suf in ft_porter2_step1b_sufs {
		if w.ends_with(suf) {
			cand := w[..w.len - suf.len]
			// test contains a vowel
			mut has_vowel := false
			for i in 0 .. cand.len {
				if ft_byte_is_vowel_y(cand, i) {
					has_vowel = true
					break
				}
			}
			if has_vowel {
				stem = cand
				matched = true
			}
			break
		}
	}
	if !matched {
		return w
	}
	w = stem
	if w.ends_with('at') || w.ends_with('bl') || w.ends_with('iz') {
		return w + 'e'
	}
	if ft_ends_double(w) {
		return w[..w.len - 1]
	}
	r1n := ft_region_after(w, 0)
	if ft_is_short(w, r1n) {
		return w + 'e'
	}
	return w
}

fn ft_ends_double(w string) bool {
	n := w.len
	if n < 2 {
		return false
	}
	a := w[n - 1]
	b := w[n - 2]
	if a != b {
		return false
	}
	return a == `b` || a == `d` || a == `f` || a == `g` || a == `m` || a == `n` || a == `p`
		|| a == `r` || a == `t`
}

// ft_porter2_r1_prefixes are R1's exception prefixes and ft_porter2_step1b_sufs
// step 1b's suffixes (cx-core-code#227: both were array literals built per word).
const ft_porter2_r1_prefixes = ['gener', 'commun', 'arsen']
const ft_porter2_step1b_sufs = ['ingly', 'edly', 'ing', 'ed']

// The Porter2 suffix tables are module constants (cx-core-code#227: each was
// an array literal built on every call, once per word stemmed).
const ft_porter2_step2_pairs = [
	['ational', 'ate'],
	['tional', 'tion'],
	['enci', 'ence'],
	['anci', 'ance'],
	['abli', 'able'],
	['entli', 'ent'],
	['izer', 'ize'],
	['ization', 'ize'],
	['ation', 'ate'],
	['ator', 'ate'],
	['alism', 'al'],
	['aliti', 'al'],
	['alli', 'al'],
	['fulness', 'ful'],
	['ousli', 'ous'],
	['ousness', 'ous'],
	['iveness', 'ive'],
	['iviti', 'ive'],
	['biliti', 'ble'],
	['bli', 'ble'],
	['fulli', 'ful'],
	['lessli', 'less'],
	['ogi', 'og'],
	['li', ''],
]

fn ft_porter2_step2(w0 string, r1 int) string {
	mut w := w0
	for pr in ft_porter2_step2_pairs {
		suf := pr[0]
		rep := pr[1]
		if w.ends_with(suf) {
			pos := w.len - suf.len
			if pos < r1 {
				return w
			}
			if suf == 'ogi' {
				if pos > 0 && w[pos - 1] == `l` {
					return w[..pos] + rep
				}
				return w
			}
			if suf == 'li' {
				// delete li only when preceded by a valid li-ending.
				if pos > 0 && ft_is_li_ending(w[pos - 1]) {
					return w[..pos]
				}
				return w
			}
			return w[..pos] + rep
		}
	}
	return w
}

fn ft_is_li_ending(c u8) bool {
	return c == `c` || c == `d` || c == `e` || c == `g` || c == `h` || c == `k` || c == `m`
		|| c == `n` || c == `r` || c == `t`
}

const ft_porter2_step3_pairs = [
	['ational', 'ate'],
	['tional', 'tion'],
	['alize', 'al'],
	['icate', 'ic'],
	['iciti', 'ic'],
	['ical', 'ic'],
	['ful', ''],
	['ness', ''],
]

fn ft_porter2_step3(w0 string, r1 int, r2 int) string {
	mut w := w0
	for pr in ft_porter2_step3_pairs {
		suf := pr[0]
		rep := pr[1]
		if w.ends_with(suf) {
			pos := w.len - suf.len
			if pos < r1 {
				return w
			}
			return w[..pos] + rep
		}
	}
	if w.ends_with('ative') {
		pos := w.len - 'ative'.len
		if pos >= r2 {
			return w[..pos]
		}
	}
	return w
}

const ft_porter2_step4_sufs = ['ement', 'ance', 'ence', 'able', 'ible', 'ment', 'ant', 'ent', 'ism', 'ate',
	'iti', 'ous', 'ive', 'ize', 'al', 'er', 'ic']

fn ft_porter2_step4(w0 string, r2 int) string {
	mut w := w0
	for suf in ft_porter2_step4_sufs {
		if w.ends_with(suf) {
			pos := w.len - suf.len
			if pos >= r2 {
				return w[..pos]
			}
			return w
		}
	}
	// special: ion preceded by s or t
	if w.ends_with('ion') {
		pos := w.len - 3
		if pos >= r2 && pos > 0 && (w[pos - 1] == `s` || w[pos - 1] == `t`) {
			return w[..pos]
		}
	}
	return w
}

fn ft_porter2_step5(w0 string) string {
	mut w := w0
	r1, r2 := ft_compute_r1r2(w)
	if w.ends_with('e') {
		pos := w.len - 1
		if pos >= r2 {
			return w[..pos]
		}
		if pos >= r1 && !ft_ends_short_syllable(w[..pos]) {
			return w[..pos]
		}
		return w
	}
	if w.ends_with('l') {
		pos := w.len - 1
		if pos >= r2 && pos > 0 && w[pos - 1] == `l` {
			return w[..pos]
		}
	}
	return w
}

// ── doc parsing / indexing ────────────────────────────────────────────

// ft_doc_id reads the `id` attr of a doc element, else generates a
// positional id `d<n>` (1-based).
//
// `keep`: the id is kept past the call (an FtDoc a plain Index holds), so it is
// a copy of the attribute's string. A string value of a cx.parse_view tree is a
// view into the text it was read from, and a kept view keeps that whole text
// alive (https://github.com/cx-home/cx-core-code/issues/422 S7; cx_text_hash_doc,
// which the store's writes index from, answers such a tree after S3). The
// compact Index copies the id's bytes into its records at the append
// (ftc_append), so its lean build reads the string as it is.
fn ft_doc_id(doc cx.Node, ordinal int, keep bool) string {
	if doc.is_element() {
		doc_el := doc.element()
		for a in doc_el.attrs {
			if a.name == 'id' {
				s := cx.scalar_value_str_public(a.value)
				return if keep { s.clone() } else { s }
			}
		}
	}
	return 'd${ordinal}'
}

fn ft_doc_has_id(doc cx.Node) bool {
	return doc.is_element() && doc.element().attrs.any(it.name == 'id')
}

// doc_build tokenizes one document through the Index's pipeline (§2.1): its
// default stream and each field it holds that the Index keeps (every field
// under `fields: :auto`, discovered in document order). `lean` (the compact
// Index's append, which reads the slot streams alone) leaves the token streams
// (tokens, field_tokens) empty.
//
// Each item's text is segmented and run through the pipeline once: the default
// stream is its items' streams in order, as the segmentation of their texts
// joined with ' ' is (ft_segment looks one rune ahead, and a space ends a
// token and starts none). The default stream was the joined text tokenized
// again, so every field's words were tokenized twice — half a compact
// append's allocation (cx-platform-store#60: a put to a store with the text
// index allocated ~15.9 KB here, a third of the put).
//
// It writes nothing to the Index and reads only what no append changes (the
// pipeline; the declared fields of an Index that discovers none), so several
// threads may build against one Index at once (ft_index_doc_build,
// cx-platform-store#57). The fields an `:auto` Index discovers are registered
// by the append (doc_fields_note), in the document's order.
fn (idx &FtIndex) doc_build(doc cx.Node, ordinal int, p FtPipeline, lean bool) FtDoc {
	mut fdoc := FtDoc{
		id:           ft_doc_id(doc, ordinal, !lean)
		own_id:       ft_doc_has_id(doc)
		positions:    map[string][]int{}
		field_tokens: map[string][]string{}
		field_slots:  map[string][]string{}
	}
	mut has_field_children := false
	if doc.is_element() {
		for it in doc.element().items {
			if it.is_element() {
				has_field_children = true
				break
			}
		}
	}
	if !has_field_children {
		default_text, _ := ft_doc_field_texts(doc)
		fdoc.slots = ft_run_pipeline_slots(ft_segment(default_text), p)
	} else {
		mut slots := []string{}
		for it in doc.element().items {
			if it.is_element() {
				fname := it.element().name
				fslots := ft_run_pipeline_slots(ft_segment(ft_collect_text(it)), p)
				slots << fslots
				if !(idx.fields_auto || fname in idx.field_set) {
					continue
				}
				if prev := fdoc.field_slots[fname] {
					// a repeated field: its texts were joined with ' '
					mut joined := []string{cap: prev.len + fslots.len}
					joined << prev
					joined << fslots
					fdoc.field_slots[fname] = joined
				} else {
					fdoc.field_slots[fname] = fslots
				}
			} else if s := ft_node_text(it) {
				slots << ft_run_pipeline_slots(ft_segment(s), p)
			}
		}
		fdoc.slots = slots
	}
	if !lean {
		fdoc.tokens = ft_slots_compact(fdoc.slots)
		for fname, fslots in fdoc.field_slots {
			fdoc.field_tokens[fname] = ft_slots_compact(fslots)
		}
	}
	return fdoc
}

// doc_field_note registers a field an `:auto` Index meets for the first time
// (the appends call it for each field of the document, in its order).
@[inline]
fn (mut idx FtIndex) doc_field_note(fname string) {
	if idx.fields_auto && fname !in idx.field_set {
		idx.field_set[fname] = true
		idx.fields << fname
	}
}

// doc_append adds a built document at the end: its positions (slot indexes,
// ft.md §2), the statistics, the postings.
fn (mut idx FtIndex) doc_append(mut fdoc FtDoc) {
	di := idx.docs.len
	mut seen := map[string]bool{}
	for pos, t in fdoc.slots {
		if t.len == 0 {
			continue
		}
		fdoc.positions[t] << pos
		seen[t] = true
	}
	for t, _ in seen {
		idx.df[t]++
		idx.postings[t] << di
	}
	for fname, fslots in fdoc.field_slots {
		idx.doc_field_note(fname)
		idx.field_docs[fname]++
		mut fseen := map[string]bool{}
		for t in fslots {
			if t.len > 0 && t !in fseen {
				fseen[t] = true
				idx.fpostings[fname + '\x1f' + t] << di
			}
		}
	}
	fdoc.length = fdoc.tokens.len
	idx.total_len += fdoc.length
	idx.docs << fdoc
	idx.dead << false
	idx.dead_bit << 0
	// the new Fenwick node covers (di - lowbit(di+1), di]: carry the dead
	// count of that range in
	i := di + 1
	lb := i & -i
	mut c := 0
	mut j := i - 1
	for j > i - lb {
		c += idx.dead_bit[j - 1]
		j -= j & -j
	}
	idx.dead_bit[di] = c
	idx.live++
	idx.term_count = idx.df.len
}

// dead_before answers how many of the documents before `di` are removed.
fn (idx &FtIndex) dead_before(di int) int {
	mut c := 0
	mut i := di
	for i > 0 {
		c += idx.dead_bit[i - 1]
		i -= i & -i
	}
	return c
}

// doc_id_of answers a document's id as an Index over the live documents
// answers it: its own `id`, else `d` + its live ordinal.
fn (idx &FtIndex) doc_id_of(di int) string {
	if !isnil(idx.compact) {
		return idx.ftc_doc_id_of(di)
	}
	if idx.docs[di].own_id {
		return idx.docs[di].id
	}
	return 'd${di - idx.dead_before(di) + 1}'
}

// ft_index_add appends a document to an Index built with the default
// tokenizer (ft.md §6 maintenance) and answers its index; none for an Index
// built from a custom tokenizer's streams.
pub fn ft_index_add(idx_node cx.Node, doc cx.Node) ?int {
	mut idx := ft_index_of(idx_node) or { return none }
	if idx.custom_tok {
		return none
	}
	p := ft_pipeline_for_search(idx)
	mut fdoc := idx.doc_build(doc, idx.live + 1, p, !isnil(idx.compact))
	if !isnil(idx.compact) {
		idx.ftc_append(fdoc)
		return idx.dead.len - 1
	}
	idx.doc_append(mut fdoc)
	return idx.docs.len - 1
}

// FtBuilt is a document tokenized through an Index's pipeline and not yet in
// that Index (ft_index_doc_build): what ft_index_add_built appends.
pub struct FtBuilt {
mut:
	fdoc FtDoc
}

// ft_index_doc_build is ft_index_add's tokenizing alone: `doc` run through
// the Index's pipeline, nothing written to the Index. It reads nothing an
// append changes, so a batch's documents can be built on several threads at
// once, also while another thread appends to the same Index
// (cx-platform-store#57: a put-docs batch's fold); ft_index_add_built appends
// one. none as ft_index_add answers it.
pub fn ft_index_doc_build(idx_node cx.Node, doc cx.Node) ?FtBuilt {
	idx := ft_index_of(idx_node) or { return none }
	if idx.custom_tok {
		return none
	}
	p := ft_pipeline_for_search(idx)
	return FtBuilt{
		fdoc: idx.doc_build(doc, 0, p, !isnil(idx.compact))
	}
}

// ft_index_add_built appends a document ft_index_doc_build built against this
// Index and answers its index: the Index is then the one ft_index_add of the
// same document makes (an id-less document's id is its live ordinal here).
pub fn ft_index_add_built(idx_node cx.Node, b FtBuilt) ?int {
	mut idx := ft_index_of(idx_node) or { return none }
	if idx.custom_tok {
		return none
	}
	mut fdoc := b.fdoc
	if !isnil(idx.compact) {
		idx.ftc_append(fdoc)
		return idx.dead.len - 1
	}
	if !fdoc.own_id {
		fdoc.id = 'd${idx.live + 1}'
	}
	idx.doc_append(mut fdoc)
	return idx.docs.len - 1
}

// ft_index_counts answers an Index's places (documents added, removed ones
// included) and its live documents; (0, 0) for a value that is no Index.
pub fn ft_index_counts(idx_node cx.Node) (int, int) {
	idx := ft_index_of(idx_node) or { return 0, 0 }
	return idx.dead.len, idx.live
}

// ft_index_remove removes document `di`: it leaves the statistics and every
// search; later documents keep their places (ft.md §6 maintenance).
pub fn ft_index_remove(idx_node cx.Node, di int) bool {
	mut idx := ft_index_of(idx_node) or { return false }
	if !isnil(idx.compact) {
		return idx.ftc_remove(di)
	}
	if di < 0 || di >= idx.docs.len || idx.dead[di] {
		return false
	}
	idx.dead[di] = true
	mut i := di + 1
	for i <= idx.dead_bit.len {
		idx.dead_bit[i - 1]++
		i += i & -i
	}
	idx.live--
	fdoc := idx.docs[di]
	for t, _ in fdoc.positions {
		n := idx.df[t] - 1
		if n <= 0 {
			idx.df.delete(t)
		} else {
			idx.df[t] = n
		}
	}
	for fname, _ in fdoc.field_slots {
		idx.field_docs[fname]--
	}
	idx.total_len -= fdoc.length
	idx.term_count = idx.df.len
	idx.docs[di] = FtDoc{
		id: fdoc.id
	}
	return true
}

// fields_avail answers the fields a [field] node may name: those the
// options named, and the discovered ones a live document still holds.
fn (idx &FtIndex) fields_avail() map[string]bool {
	mut out := map[string]bool{}
	for f in idx.fields {
		if f in idx.explicit || idx.field_docs[f] > 0 {
			out[f] = true
		}
	}
	return out
}

// ft_doc_field_texts returns the per-field text of a doc element. A doc
// with child elements exposes each child-element name as a field whose
// text is the concatenation of that child's textual descendants. The
// "default" field collects ALL textual content (used when no field
// restriction is given).
fn ft_doc_field_texts(doc cx.Node) (string, map[string]string) {
	mut default_text := []string{}
	mut fields := map[string]string{}
	if doc.is_element() {
		doc_el := doc.element()
		// direct text children
		mut has_field_children := false
		for it in doc_el.items {
			if it.is_element() {
				has_field_children = true
				break
			}
		}
		if has_field_children {
			for it in doc_el.items {
				if it.is_element() {
					it_el := it.element()
					ftext := ft_collect_text(it)
					if it_el.name in fields {
						fields[it_el.name] = fields[it_el.name] + ' ' + ftext
					} else {
						fields[it_el.name] = ftext
					}
					default_text << ftext
				} else if s := ft_node_text(it) {
					default_text << s
				}
			}
		} else {
			for it in doc_el.items {
				if s := ft_node_text(it) {
					default_text << s
				}
			}
		}
	} else if s := ft_node_text(doc) {
		default_text << s
	}
	return default_text.join(' '), fields
}

// ft_collect_text concatenates all text/scalar descendants of a node.
fn ft_collect_text(n cx.Node) string {
	mut parts := []string{}
	match n.kind() {
		.element {
			n_el := n.element()
			for it in n_el.items {
				parts << ft_collect_text(it)
			}
		}
		else {
			if s := ft_node_text(n) {
				parts << s
			}
		}
	}
	return parts.join(' ')
}

// FtBuildOpts carries the resolved index-with-opts configuration.
pub struct FtBuildOpts {
mut:
	language        string = 'en'
	case_sensitive  bool
	stemmer         string = 'en'
	stopwords_mode  string = 'default'
	stopwords_set   map[string]bool
	min_token_len   int = 2
	fields          []string
	fields_auto     bool = true
	pre_tokenized   bool             // a custom tokenizer already produced per-doc token streams
	doc_tokens      [][]string       // pre-tokenized doc token streams (parallel to docs)
}

fn (o FtBuildOpts) pipeline() FtPipeline {
	return FtPipeline{
		language:       o.language
		case_sensitive: o.case_sensitive
		stem_lang:      o.stemmer
		stopwords_mode: o.stopwords_mode
		stopwords_set:  o.stopwords_set
		min_token_len:  o.min_token_len
	}
}

// ft_build_index constructs an FtIndex from the doc sequence + opts.
pub fn ft_build_index(docs []cx.Node, opts FtBuildOpts) cx.Node {
	mut idx := &FtIndex{
		df:             map[string]int{}
		language:       opts.language
		case_sensitive: opts.case_sensitive
		stemmer:        opts.stemmer
		stopwords_mode: opts.stopwords_mode
		stopwords_set:  opts.stopwords_set.clone()
		min_token_len:  opts.min_token_len
		fields:         opts.fields.clone()
		fields_auto:    opts.fields_auto
		custom_tok:     opts.pre_tokenized
	}
	p := opts.pipeline()
	for fname in opts.fields {
		idx.field_set[fname] = true
		idx.explicit[fname] = true
	}
	for di, doc in docs {
		if opts.pre_tokenized {
			// custom tokenizer output already run through downstream stages
			// by the env hook; tokens are the doc's full token stream. A
			// custom stream carries no elision information, so the slot
			// stream equals the compact stream (positions are contiguous).
			mut fdoc := FtDoc{
				id:           ft_doc_id(doc, di + 1, true)
				own_id:       ft_doc_has_id(doc)
				positions:    map[string][]int{}
				field_tokens: map[string][]string{}
				field_slots:  map[string][]string{}
			}
			fdoc.tokens = if di < opts.doc_tokens.len {
				opts.doc_tokens[di].clone()
			} else {
				[]string{}
			}
			fdoc.slots = fdoc.tokens.clone()
			idx.doc_append(mut fdoc)
		} else {
			mut fdoc := idx.doc_build(doc, di + 1, p, false)
			idx.doc_append(mut fdoc)
		}
	}
	idx.term_count = idx.df.len
	id := ft_register(idx)
	return ft_index_element(id)
}

// ── query parsing ─────────────────────────────────────────────────────

enum FtQueryKind {
	keyword
	phrase
	field
	group
	negation
	and_op
	or_op
	near // proximity — operands within near_n slots (ft.md §2.2.2)
}

struct FtQueryNode {
mut:
	kind     FtQueryKind
	text     string        // keyword / field-name
	terms    []string      // phrase tokens (raw, pre-pipeline)
	field    string        // field name for field restriction
	children []FtQueryNode // for groups / field sub-term / negation / near operands
	slop     int           // phrase slop (ft.md §2.2.2); 0 = exact adjacency
	near_n   int           // near window width in slots
	ordered  bool          // near ordered variant
	// the search pipeline's reading of `text`, kept once per search
	// (ft_prepare_terms): a keyword's terms; a phrase's terms and their
	// slot offsets
	prepared bool
	pre      []string
	pre_off  []int
}

// ft_prepare_terms runs each keyword's and phrase's text through the search
// pipeline once and keeps the terms on the node, so evaluating a document
// reads them instead of re-running the pipeline per document (ft.md §6).
fn ft_prepare_terms(mut nodes []FtQueryNode, p FtPipeline) {
	for mut node in nodes {
		match node.kind {
			.keyword {
				node.pre = ft_run_pipeline([node.text], p)
				node.prepared = true
			}
			.phrase {
				node.pre, node.pre_off = ft_query_slot_terms(node.text, p)
				node.prepared = true
			}
			else {}
		}
		if node.children.len > 0 {
			ft_prepare_terms(mut node.children, p)
		}
	}
}

// ft_keyword_terms: a keyword node's terms — the prepared ones, else the
// pipeline's reading of its text.
fn ft_keyword_terms(node FtQueryNode, p FtPipeline) []string {
	if node.prepared {
		return node.pre
	}
	return ft_run_pipeline([node.text], p)
}

// ft_phrase_terms: a phrase node's terms and slot offsets — the prepared
// ones, else the pipeline's reading of its text.
fn ft_phrase_terms(node FtQueryNode, p FtPipeline) ([]string, []int) {
	if node.prepared {
		return node.pre, node.pre_off
	}
	return ft_query_slot_terms(node.text, p)
}

struct FtParser {
mut:
	src string
	pos int
}

// ft_parse_query parses the §2.2 query grammar. Returns the parsed clause
// list (implicitly AND-joined) or an error message on a malformed query.
fn ft_parse_query(q string) ([]FtQueryNode, string) {
	mut p := FtParser{
		src: q
	}
	nodes, err := p.parse_sequence(false)
	if err != '' {
		return []FtQueryNode{}, err
	}
	return nodes, ''
}

fn (mut p FtParser) skip_ws() {
	for p.pos < p.src.len && (p.src[p.pos] == ` ` || p.src[p.pos] == `\t`) {
		p.pos++
	}
}

fn (mut p FtParser) parse_sequence(in_group bool) ([]FtQueryNode, string) {
	mut nodes := []FtQueryNode{}
	for {
		p.skip_ws()
		if p.pos >= p.src.len {
			break
		}
		c := p.src[p.pos]
		if c == `)` {
			if in_group {
				break
			}
			return []FtQueryNode{}, 'unexpected )'
		}
		// connective?
		word := p.peek_word()
		if word == 'AND' || word == 'OR' {
			p.pos += word.len
			nodes << FtQueryNode{
				kind: if word == 'AND' { FtQueryKind.and_op } else { FtQueryKind.or_op }
			}
			continue
		}
		// Proximity `A NEAR/n B` / `A ONEAR/n B` (ft.md §2.2.1) — binds
		// tighter than the connectives; the left operand is the node
		// just parsed.
		if (word.starts_with('NEAR/') || word.starts_with('ONEAR/')) && nodes.len > 0 {
			last := nodes.last()
			if last.kind == FtQueryKind.keyword || last.kind == FtQueryKind.phrase {
				ordered := word.starts_with('ONEAR/')
				digits := if ordered { word[6..] } else { word[5..] }
				if digits.len == 0 {
					return []FtQueryNode{}, 'expected integer after ${word.all_before('/')}/ '
				}
				for ch in digits {
					if ch < `0` || ch > `9` {
						return []FtQueryNode{}, 'expected integer after ${word.all_before('/')}/'
					}
				}
				p.pos += word.len
				right, rerr := p.parse_term()
				if rerr != '' {
					return []FtQueryNode{}, rerr
				}
				if right.kind != FtQueryKind.keyword && right.kind != FtQueryKind.phrase {
					return []FtQueryNode{}, 'proximity operands must be terms or phrases'
				}
				nodes.pop()
				nodes << FtQueryNode{
					kind:     FtQueryKind.near
					near_n:   digits.int()
					ordered:  ordered
					children: [last, right]
				}
				continue
			}
			return []FtQueryNode{}, 'proximity operands must be terms or phrases'
		}
		term, err := p.parse_term()
		if err != '' {
			return []FtQueryNode{}, err
		}
		nodes << term
	}
	return nodes, ''
}

fn (mut p FtParser) peek_word() string {
	mut i := p.pos
	for i < p.src.len {
		c := p.src[i]
		if c == ` ` || c == `\t` || c == `(` || c == `)` || c == `"` {
			break
		}
		i++
	}
	return p.src[p.pos..i]
}

fn (mut p FtParser) parse_term() (FtQueryNode, string) {
	p.skip_ws()
	if p.pos >= p.src.len {
		return FtQueryNode{}, 'unexpected end of query'
	}
	c := p.src[p.pos]
	// negation
	if c == `-` {
		p.pos++
		inner, err := p.parse_term()
		if err != '' {
			return FtQueryNode{}, err
		}
		return FtQueryNode{
			kind:     FtQueryKind.negation
			children: [inner]
		}, ''
	}
	if c == `(` {
		p.pos++
		inner, err := p.parse_sequence(true)
		if err != '' {
			return FtQueryNode{}, err
		}
		if p.pos >= p.src.len || p.src[p.pos] != `)` {
			return FtQueryNode{}, 'unterminated group'
		}
		p.pos++
		return FtQueryNode{
			kind:     FtQueryKind.group
			children: inner
		}, ''
	}
	if c == `"` {
		return p.parse_phrase()
	}
	// keyword or NOT or field
	word := p.peek_word()
	if word == 'NOT' {
		p.pos += word.len
		inner, err := p.parse_term()
		if err != '' {
			return FtQueryNode{}, err
		}
		return FtQueryNode{
			kind:     FtQueryKind.negation
			children: [inner]
		}, ''
	}
	// field restriction: name:term
	if ci := word.index(':') {
		fname := word[..ci]
		if ci > 0 && ft_is_field_name(fname) {
			// consume up to and including the colon, then parse the term.
			p.pos += ci + 1
			inner, err := p.parse_term()
			if err != '' {
				return FtQueryNode{}, err
			}
			return FtQueryNode{
				kind:     FtQueryKind.field
				field:    fname
				children: [inner]
			}, ''
		}
	}
	// plain keyword
	p.pos += word.len
	if word == '' {
		return FtQueryNode{}, 'empty term'
	}
	return FtQueryNode{
		kind: FtQueryKind.keyword
		text: word
	}, ''
}

fn ft_is_field_name(s string) bool {
	if s.len == 0 {
		return false
	}
	c0 := s[0]
	if !((c0 >= `a` && c0 <= `z`) || (c0 >= `A` && c0 <= `Z`)) {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c == `_` || c == `-`) {
			return false
		}
	}
	return true
}

fn (mut p FtParser) parse_phrase() (FtQueryNode, string) {
	// opening quote
	p.pos++
	mut buf := []u8{}
	mut closed := false
	for p.pos < p.src.len {
		c := p.src[p.pos]
		if c == `"` {
			closed = true
			p.pos++
			break
		}
		buf << c
		p.pos++
	}
	if !closed {
		return FtQueryNode{}, 'unterminated phrase'
	}
	// Optional phrase slop `"…"~N` (ft.md §2.2.1) — `~` = approximately,
	// per the CX-wide doctrine; grades positional tolerance.
	mut slop := 0
	if p.pos < p.src.len && p.src[p.pos] == `~` {
		p.pos++
		start := p.pos
		for p.pos < p.src.len && p.src[p.pos] >= `0` && p.src[p.pos] <= `9` {
			p.pos++
		}
		if p.pos == start {
			return FtQueryNode{}, 'expected integer slop after `~`'
		}
		slop = p.src[start..p.pos].int()
	}
	return FtQueryNode{
		kind: FtQueryKind.phrase
		text: buf.bytestr()
		slop: slop
	}, ''
}

// ── canonical query element (ft.md §2.2) ─────────────────────────────
//
// The query TYPE is the `[query Node]` element; the string format is a
// DATA FORMAT consumed only by `[$ft:parse-query]` (§2.2.1). Search
// functions accept the element only — a string is CXER1205.

// ft_query_from_element converts a canonical `[query …]` element into
// the internal clause list. Returns (clauses, '') or ([], shape-error).
// An EMPTY `[query]` is the empty-match query (matches nothing).
fn ft_query_from_element(n cx.Node) ([]FtQueryNode, string) {
	if !n.is_element() {
		return []FtQueryNode{}, 'query must be a [query …] element'
	}
	root := n.element()
	if root.name != 'query' {
		return []FtQueryNode{}, 'query root must be [query …], got [${root.name}]'
	}
	kids := ft_element_children(root)
	if kids.len == 0 {
		return []FtQueryNode{}, ''
	}
	if kids.len != 1 {
		return []FtQueryNode{}, '[query] must hold exactly one node (got ${kids.len})'
	}
	node, err := ft_query_node_from_element(kids[0])
	if err != '' {
		return []FtQueryNode{}, err
	}
	return [node], ''
}

fn ft_element_children(el cx.Element) []cx.Element {
	mut out := []cx.Element{}
	for c in el.items {
		if c.is_element() {
			out << c.element()
		}
	}
	return out
}

fn ft_element_text(el cx.Element) string {
	for c in el.items {
		if c.is_scalar_node() {
			sc := c.scalar_node()
			v := sc.value
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	return ''
}

fn ft_element_attr(el cx.Element, name string) ?string {
	for a in el.attrs {
		if a.name == name {
			v := a.value
			return match v.kind() {
				.string_kind { v.string_value() }
				.int_kind { v.int_value().str() }
				.float_kind { v.float_value().str() }
				.bool_kind { v.bool_value().str() }
				else { '' }
			}
		}
	}
	return none
}

fn ft_query_node_from_element(el cx.Element) (FtQueryNode, string) {
	match el.name {
		'term' {
			t := ft_element_text(el)
			if t.len == 0 {
				return FtQueryNode{}, '[term] needs a keyword string'
			}
			return FtQueryNode{ kind: .keyword, text: t }, ''
		}
		'phrase' {
			t := ft_element_text(el)
			if t.len == 0 {
				return FtQueryNode{}, '[phrase] needs a phrase string'
			}
			mut slop := 0
			if sv := ft_element_attr(el, 'slop') {
				slop = sv.int()
				if slop < 0 {
					return FtQueryNode{}, '[phrase] slop must be ≥ 0'
				}
			}
			return FtQueryNode{ kind: .phrase, text: t, slop: slop }, ''
		}
		'near' {
			nv := ft_element_attr(el, 'n') or {
				return FtQueryNode{}, '[near] needs an n=N attribute'
			}
			n := nv.int()
			if n < 0 {
				return FtQueryNode{}, '[near] n must be ≥ 0'
			}
			mut ordered := false
			if ov := ft_element_attr(el, 'ordered') {
				ordered = ov == 'true'
			}
			kids := ft_element_children(el)
			if kids.len < 2 {
				return FtQueryNode{}, '[near] needs two or more operands'
			}
			mut ops := []FtQueryNode{}
			for k in kids {
				op, err := ft_query_node_from_element(k)
				if err != '' {
					return FtQueryNode{}, err
				}
				if op.kind != .keyword && op.kind != .phrase {
					return FtQueryNode{}, '[near] operands must be positional ([term]/[phrase]); got [${k.name}]'
				}
				ops << op
			}
			return FtQueryNode{ kind: .near, near_n: n, ordered: ordered, children: ops }, ''
		}
		'field' {
			fname := ft_element_attr(el, 'name') or {
				return FtQueryNode{}, '[field] needs a name="…" attribute'
			}
			kids := ft_element_children(el)
			if kids.len != 1 {
				return FtQueryNode{}, '[field] holds exactly one node'
			}
			child, err := ft_query_node_from_element(kids[0])
			if err != '' {
				return FtQueryNode{}, err
			}
			return FtQueryNode{ kind: .field, field: fname, children: [child] }, ''
		}
		'all', 'any', 'none' {
			kids := ft_element_children(el)
			if kids.len == 0 {
				return FtQueryNode{}, '[${el.name}] needs at least one operand'
			}
			mut children := []FtQueryNode{}
			for i, k in kids {
				child, err := ft_query_node_from_element(k)
				if err != '' {
					return FtQueryNode{}, err
				}
				match el.name {
					'any' {
						if i > 0 {
							children << FtQueryNode{ kind: .or_op }
						}
						children << child
					}
					'none' {
						children << FtQueryNode{ kind: .negation, children: [child] }
					}
					else {
						children << child
					}
				}
			}
			return FtQueryNode{ kind: .group, children: children }, ''
		}
		else {
			return FtQueryNode{}, 'unknown query node [${el.name}]'
		}
	}
}

// ft_query_to_element converts a parsed clause list back to the
// canonical `[query …]` element — the `[$ft:parse-query]` output.
fn ft_query_to_element(clauses []FtQueryNode) cx.Node {
	if clauses.len == 0 {
		return cx.mk_element(cx.Element{ name: 'query' })
	}
	body := if clauses.len == 1 && clauses[0].kind != .and_op && clauses[0].kind != .or_op {
		ft_query_node_to_element(clauses[0])
	} else {
		ft_clause_list_to_element(clauses)
	}
	return cx.mk_element(cx.Element{ name: 'query', items: [body] })
}

// ft_clause_list_to_element folds a connective-interleaved clause list
// into nested [all]/[any] elements (OR binds looser than the implicit
// AND, matching ft_eval_clause_list's semantics).
fn ft_clause_list_to_element(clauses []FtQueryNode) cx.Node {
	// Split on or_op → OR groups of AND runs.
	mut or_groups := [][]FtQueryNode{}
	mut cur := []FtQueryNode{}
	for n in clauses {
		if n.kind == .or_op {
			or_groups << cur
			cur = []FtQueryNode{}
			continue
		}
		if n.kind == .and_op {
			continue
		}
		cur << n
	}
	or_groups << cur
	mut group_nodes := []cx.Node{}
	for g in or_groups {
		if g.len == 0 {
			continue
		}
		if g.len == 1 {
			group_nodes << ft_query_node_to_element(g[0])
		} else {
			mut items := []cx.Node{}
			for n in g {
				items << ft_query_node_to_element(n)
			}
			group_nodes << cx.mk_element(cx.Element{ name: 'all', items: items })
		}
	}
	if group_nodes.len == 1 {
		return group_nodes[0]
	}
	return cx.mk_element(cx.Element{ name: 'any', items: group_nodes })
}

fn ft_query_node_to_element(n FtQueryNode) cx.Node {
	match n.kind {
		.keyword {
			return cx.mk_element(cx.Element{ name: 'term', items: [cx.mk_string(n.text)] })
		}
		.phrase {
			mut attrs := []cx.Attribute{}
			if n.slop > 0 {
				attrs << cx.new_attribute('slop', cx.sv_of(i64(n.slop)), cx.AttributeMeta{ data_type: ?string('int') })
			}
			return cx.mk_element(cx.Element{ name: 'phrase', attrs: attrs, items: [cx.mk_string(n.text)] })
		}
		.near {
			mut attrs := []cx.Attribute{}
			attrs << cx.new_attribute('n', cx.sv_of(i64(n.near_n)), cx.AttributeMeta{ data_type: ?string('int') })
			if n.ordered {
				attrs << cx.new_attribute('ordered', cx.sv_of(true), cx.AttributeMeta{ data_type: ?string('bool') })
			}
			mut items := []cx.Node{}
			for c in n.children {
				items << ft_query_node_to_element(c)
			}
			return cx.mk_element(cx.Element{ name: 'near', attrs: attrs, items: items })
		}
		.field {
			mut items := []cx.Node{}
			for c in n.children {
				items << ft_query_node_to_element(c)
			}
			return cx.mk_element(cx.Element{
				name:  'field'
				attrs: [cx.new_attribute('name', cx.sv_of(n.field), cx.AttributeMeta{})]
				items: items
			})
		}
		.negation {
			mut items := []cx.Node{}
			for c in n.children {
				items << ft_query_node_to_element(c)
			}
			return cx.mk_element(cx.Element{ name: 'none', items: items })
		}
		.group {
			return ft_clause_list_to_element(n.children)
		}
		.and_op, .or_op {
			// Structural connectives never appear standalone.
			return cx.mk_element(cx.Element{ name: 'all' })
		}
	}
}

// ── positional matching (slots — ft.md §2.2.2) ───────────────────────

// ft_doc_slots_for returns the positional slot stream for the doc
// (default or field-restricted).
fn ft_doc_slots_for(idx &FtIndex, di int, field string) []string {
	if field == '' {
		return idx.docs[di].slots
	}
	return idx.docs[di].field_slots[field] or { []string{} }
}

// ft_query_slot_terms tokenizes a phrase WITH positional slots and
// returns (terms, offsets): the surviving pipelined terms and their
// slot offsets within the phrase (so a stopword inside the query
// phrase consumes a slot, mirroring the doc side).
fn ft_query_slot_terms(text string, p FtPipeline) ([]string, []int) {
	slots := ft_run_pipeline_slots(ft_segment(text), p)
	mut terms := []string{}
	mut offsets := []int{}
	for i, s in slots {
		if s.len > 0 {
			terms << s
			offsets << i
		}
	}
	return terms, offsets
}

// ft_phrase_hits_slots counts phrase occurrences over a slot stream.
// The anchor is PINNED at the first term's occurrence d_0; each later
// term_j must sit at a slot d_j > d_{j-1} within `slop` positional
// moves of its expected slot d_0 + (q_j − q_0). slop 0 ≡ exact
// positional adjacency (ft.md §2.2.2); elided stopwords consume
// positions on both the doc and query sides.
fn ft_phrase_hits_slots(slots []string, terms []string, offsets []int, slop int) int {
	if terms.len == 0 || slots.len == 0 {
		return 0
	}
	mut hits := 0
	for d0 in 0 .. slots.len {
		if slots[d0] != terms[0] {
			continue
		}
		mut prev := d0
		mut ok := true
		for j in 1 .. terms.len {
			want := d0 + offsets[j] - offsets[0]
			mut found := -1
			mut d := if want - slop > prev + 1 { want - slop } else { prev + 1 }
			for d <= want + slop && d < slots.len {
				if slots[d] == terms[j] {
					found = d
					break
				}
				d++
			}
			if found < 0 {
				ok = false
				break
			}
			prev = found
		}
		if ok {
			hits++
		}
	}
	return hits
}

// ft_near_positions returns each operand's occurrence-anchor list over
// the slot stream (keyword → term slots; phrase → exact anchors).
fn ft_near_positions(slots []string, op FtQueryNode, p FtPipeline) [][]int {
	mut out := [][]int{}
	match op.kind {
		.keyword {
			terms := ft_keyword_terms(op, p)
			mut positions := []int{}
			for t in terms {
				for i, s in slots {
					if s == t {
						positions << i
					}
				}
			}
			positions.sort()
			out << positions
		}
		.phrase {
			terms, offsets := ft_phrase_terms(op, p)
			mut anchors := []int{}
			for s in 0 .. slots.len {
				mut ok := terms.len > 0
				for j, t in terms {
					want := s + offsets[j]
					if want >= slots.len || slots[want] != t {
						ok = false
						break
					}
				}
				if ok {
					anchors << s
				}
			}
			out << anchors
		}
		else {}
	}
	return out
}

// ft_near_matches reports whether one occurrence of every operand fits
// in a window ≤ n slots wide (ordered variant: occurrences in operand
// order). Standard k-list sliding minspan.
fn ft_near_matches(slots []string, ops []FtQueryNode, n int, ordered bool, p FtPipeline) bool {
	mut lists := [][]int{}
	for op in ops {
		ls := ft_near_positions(slots, op, p)
		if ls.len == 0 || ls[0].len == 0 {
			return false
		}
		lists << ls[0]
	}
	if ordered {
		// Ordered: greedy increasing pick, then check span.
		return ft_near_ordered_span(lists) <= n
	}
	return ft_min_span(lists) <= n
}

// ft_min_span computes the smallest window width (max−min) containing
// one element from each sorted list; returns a huge span when any list
// is empty.
fn ft_min_span(lists [][]int) int {
	mut idxs := []int{len: lists.len, init: 0}
	mut best := 1 << 30
	for {
		mut lo := 1 << 30
		mut hi := -(1 << 30)
		mut lo_k := 0
		for k, l in lists {
			v := l[idxs[k]]
			if v < lo {
				lo = v
				lo_k = k
			}
			if v > hi {
				hi = v
			}
		}
		span := hi - lo
		if span < best {
			best = span
		}
		idxs[lo_k]++
		if idxs[lo_k] >= lists[lo_k].len {
			break
		}
	}
	return best
}

// ft_near_ordered_span finds the smallest span of an in-order pick
// (p_0 < p_1 < … < p_{k-1}) across the lists; 1<<30 when impossible.
fn ft_near_ordered_span(lists [][]int) int {
	mut best := 1 << 30
	first := lists[0]
	for start in first {
		mut prev := start
		mut ok := true
		mut last := start
		for k in 1 .. lists.len {
			mut nxt := -1
			for v in lists[k] {
				if v > prev {
					nxt = v
					break
				}
			}
			if nxt < 0 {
				ok = false
				break
			}
			prev = nxt
			last = nxt
		}
		if ok {
			span := last - start
			if span < best {
				best = span
			}
		}
	}
	return best
}

// FtMatch records a matching doc with its score + match count.
struct FtMatch {
mut:
	doc_idx int
	score   f64
	matches int
}

// ft_doc_field_set returns the token stream of a doc to search against: a
// field-restricted set uses the field's tokens, else the full stream.
fn ft_doc_tokens_for(idx &FtIndex, di int, field string) []string {
	if field == '' {
		return idx.docs[di].tokens
	}
	return idx.docs[di].field_tokens[field] or { []string{} }
}

// ft_query_terms_for tokenizes a keyword/phrase using the search pipeline.
fn ft_pipeline_for_search(idx &FtIndex) FtPipeline {
	return FtPipeline{
		language:       idx.language
		case_sensitive: idx.case_sensitive
		stem_lang:      idx.stemmer
		stopwords_mode: idx.stopwords_mode
		stopwords_set:  idx.stopwords_set
		min_token_len:  idx.min_token_len
	}
}

// ft_doc_matches_node evaluates whether a single doc satisfies the query
// node, and returns (matched, hit_count). Scoring terms are accumulated
// separately by the caller.
fn ft_eval_node(idx &FtIndex, di int, node FtQueryNode, p FtPipeline, field string, fields_avail map[string]bool) (bool, int, string) {
	match node.kind {
		.keyword {
			terms := ft_keyword_terms(node, p)
			if terms.len == 0 {
				return false, 0, ''
			}
			toks := ft_doc_tokens_for(idx, di, field)
			mut hits := 0
			for t in terms {
				for tok in toks {
					if tok == t {
						hits++
					}
				}
			}
			return hits > 0, hits, ''
		}
		.phrase {
			terms, offsets := ft_phrase_terms(node, p)
			if terms.len == 0 {
				return false, 0, ''
			}
			slots := ft_doc_slots_for(idx, di, field)
			hits := ft_phrase_hits_slots(slots, terms, offsets, node.slop)
			return hits > 0, hits, ''
		}
		.near {
			slots := ft_doc_slots_for(idx, di, field)
			m := ft_near_matches(slots, node.children, node.near_n, node.ordered, p)
			return m, if m { 1 } else { 0 }, ''
		}
		.field {
			fname := node.field
			if fname !in fields_avail {
				return false, 0, fname
			}
			return ft_eval_node(idx, di, node.children[0], p, fname, fields_avail)
		}
		.negation {
			m, _, ferr := ft_eval_node(idx, di, node.children[0], p, field, fields_avail)
			if ferr != '' {
				return false, 0, ferr
			}
			return !m, 0, ''
		}
		.group {
			return ft_eval_clause_list(idx, di, node.children, p, field, fields_avail)
		}
		else {
			return false, 0, ''
		}
	}
}

// ft_phrase_hits counts contiguous occurrences of `terms` in `toks`.
fn ft_phrase_hits(toks []string, terms []string) int {
	if terms.len == 0 || toks.len < terms.len {
		return 0
	}
	mut hits := 0
	for i in 0 .. toks.len - terms.len + 1 {
		mut ok := true
		for j, t in terms {
			if toks[i + j] != t {
				ok = false
				break
			}
		}
		if ok {
			hits++
		}
	}
	return hits
}

// ft_eval_clause_list evaluates an AND/OR-connected clause sequence with
// default-AND semantics + negation. Returns (matched, total_hits, ferr).
fn ft_eval_clause_list(idx &FtIndex, di int, clauses []FtQueryNode, p FtPipeline, field string, fields_avail map[string]bool) (bool, int, string) {
	if clauses.len == 0 {
		return false, 0, ''
	}
	mut result := true
	mut have_result := false
	mut pending_or := false
	mut total_hits := 0
	for node in clauses {
		if node.kind == .and_op {
			pending_or = false
			continue
		}
		if node.kind == .or_op {
			pending_or = true
			continue
		}
		m, hits, ferr := ft_eval_node(idx, di, node, p, field, fields_avail)
		if ferr != '' {
			return false, 0, ferr
		}
		total_hits += hits
		if !have_result {
			result = m
			have_result = true
		} else if pending_or {
			result = result || m
		} else {
			result = result && m
		}
		pending_or = false
	}
	return result, total_hits, ''
}

// ── scoring ───────────────────────────────────────────────────────────

// ft_score computes the TF-IDF or BM25 score of a doc against the set of
// scoring terms (the positive keyword/phrase terms of the query).
fn ft_score(idx &FtIndex, di int, terms []string, mode string) f64 {
	return ft_score_on(idx, di, terms, mode, unsafe { nil })
}

// FtStats is what a score reads beyond the document itself: the number of
// live documents, their summed length and each scoring term's document
// frequency. A search over a store spread over groups (distributed_store.md
// §5.5 Ranked text) sums the groups' statistics and scores each group's
// documents with the sums, so every score is the one store's.
pub struct FtStats {
pub mut:
	live      int
	total_len int
	df        map[string]int
}

// ft_index_stats answers the Index's statistics for `query`'s scoring terms
// (the positive keyword and phrase terms, through the Index's own pipeline);
// none when the query is not one
pub fn ft_index_stats(idx_node cx.Node, query cx.Node) ?FtStats {
	idx := ft_index_of(idx_node)?
	clauses, qerr := ft_query_from_element(query)
	if qerr != '' {
		return none
	}
	p := ft_pipeline_for_search(idx)
	mut terms := []string{}
	ft_collect_positive_terms(clauses, p, mut terms)
	mut df := map[string]int{}
	for t in terms {
		df[t] = idx.df[t] or { 0 }
	}
	return FtStats{
		live:      idx.live
		total_len: idx.total_len
		df:        df
	}
}

// ft_score_on scores with `st`'s statistics in place of the Index's own when
// `st` is set (FtSearchOpts.stats)
fn ft_score_on(idx &FtIndex, di int, terms []string, mode string, st &FtStats) f64 {
	doc := idx.docs[di]
	if doc.length == 0 {
		return 0.0
	}
	live := if isnil(st) { idx.live } else { st.live }
	total_len := if isnil(st) { idx.total_len } else { st.total_len }
	n := f64(live)
	mut score := 0.0
	k1 := 1.2
	b := 0.75
	avg_dl := if live > 0 { f64(total_len) / n } else { 1.0 }
	for t in terms {
		// read in place: a missed read built an error value (cx-core-code#225)
		dfp := if isnil(st) { unsafe { &int(idx.df.value_ptr(t)) } } else { unsafe { &int(st.df.value_ptr(t)) } }
		df := if isnil(dfp) { 0 } else { *dfp }
		if df == 0 {
			continue
		}
		tfp := unsafe { &[]int(doc.positions.value_ptr(t)) }
		tf_count := if isnil(tfp) { 0 } else { tfp.len }
		if tf_count == 0 {
			continue
		}
		if mode == 'bm25' {
			idf := math.log((n - f64(df) + 0.5) / (f64(df) + 0.5) + 1.0)
			tf := f64(tf_count)
			denom := tf + k1 * (1.0 - b + b * f64(doc.length) / avg_dl)
			score += idf * (tf * (k1 + 1.0)) / denom
		} else {
			tf := f64(tf_count) / f64(doc.length)
			idf := math.log(n / f64(df))
			// guard the degenerate single-doc / all-docs case where idf=0:
			// fall back to a tiny positive so a sole match still scores > 0.
			eff_idf := if idf <= 0.0 { 1e-9 } else { idf }
			score += tf * eff_idf
		}
	}
	return score
}

// ft_collect_positive_terms gathers the keyword/phrase scoring terms from
// the query tree (negations excluded).
fn ft_collect_positive_terms(nodes []FtQueryNode, p FtPipeline, mut out []string) {
	for node in nodes {
		match node.kind {
			.keyword {
				for t in ft_run_pipeline([node.text], p) {
					out << t
				}
			}
			.phrase {
				for t in ft_run_pipeline(ft_segment(node.text), p) {
					out << t
				}
			}
			.field {
				ft_collect_positive_terms(node.children, p, mut out)
			}
			.group {
				ft_collect_positive_terms(node.children, p, mut out)
			}
			.near {
				ft_collect_positive_terms(node.children, p, mut out)
			}
			else {}
		}
	}
}

// ft_query_arg accepts the canonical [query …] element argument; none
// for any other shape (the caller raises CXER1205).
pub fn ft_query_arg(n cx.Node) ?cx.Node {
	if n.is_element() {
		if (n.element()).name == 'query' {
			return n
		}
	}
	return none
}

// ft_query_shape_err is the CXER1205 for a non-[query] argument — the
// string format is a data format consumed only by [$ft:parse-query]
// (ft.md §2.2/§3.2a).
pub fn ft_query_shape_err(n cx.Node) cx.Node {
	got := if n.is_scalar_node() { 'a string (use [\$ft:parse-query])' } else { 'a non-[query] value' }
	return mk_err('cx-err:CXER1205',
		'E_FT_QUERY_SHAPE: search takes the canonical [query …] element, got ${got}')
}

// ── search ────────────────────────────────────────────────────────────

// ── candidates (ft.md §6) ──────────────────────────────────────────────

// FtCand is the set of documents a query node can match: `all` when the
// postings cannot bound it (a negation), else the ascending indexes `docs`
// — always a superset of the documents the node matches, so evaluating the
// query over the candidates alone answers what evaluating every document
// answers.
struct FtCand {
	all  bool
	docs []int
}

fn ft_cand_and(a FtCand, b FtCand) FtCand {
	if a.all {
		return b
	}
	if b.all {
		return a
	}
	mut out := []int{cap: if a.docs.len < b.docs.len { a.docs.len } else { b.docs.len }}
	mut i := 0
	mut j := 0
	for i < a.docs.len && j < b.docs.len {
		if a.docs[i] == b.docs[j] {
			out << a.docs[i]
			i++
			j++
		} else if a.docs[i] < b.docs[j] {
			i++
		} else {
			j++
		}
	}
	return FtCand{
		docs: out
	}
}

fn ft_cand_or(a FtCand, b FtCand) FtCand {
	if a.all || b.all {
		return FtCand{
			all: true
		}
	}
	mut out := []int{cap: a.docs.len + b.docs.len}
	mut i := 0
	mut j := 0
	for i < a.docs.len || j < b.docs.len {
		if j >= b.docs.len || (i < a.docs.len && a.docs[i] < b.docs[j]) {
			out << a.docs[i]
			i++
		} else if i >= a.docs.len || b.docs[j] < a.docs[i] {
			out << b.docs[j]
			j++
		} else {
			out << a.docs[i]
			i++
			j++
		}
	}
	return FtCand{
		docs: out
	}
}

// ft_term_docs: the documents holding `t` in `field` ('' = the default stream).
fn ft_term_docs(idx &FtIndex, field string, t string) []int {
	if field == '' {
		return idx.postings[t] or { []int{} }
	}
	return idx.fpostings[field + '\x1f' + t] or { []int{} }
}

// ft_node_cands mirrors ft_eval_node: a keyword matches only a document
// holding one of its terms, a phrase or a near only one holding every one of
// its terms, a field restriction only within the field's postings; a
// negation is unbounded.
fn ft_node_cands(idx &FtIndex, node FtQueryNode, p FtPipeline, field string) FtCand {
	match node.kind {
		.keyword {
			mut c := FtCand{}
			for t in ft_keyword_terms(node, p) {
				c = ft_cand_or(c, FtCand{ docs: ft_term_docs(idx, field, t) })
			}
			return c
		}
		.phrase {
			terms, _ := ft_phrase_terms(node, p)
			if terms.len == 0 {
				return FtCand{}
			}
			mut c := FtCand{
				all: true
			}
			for t in terms {
				c = ft_cand_and(c, FtCand{ docs: ft_term_docs(idx, field, t) })
			}
			return c
		}
		.near {
			mut c := FtCand{
				all: true
			}
			for op in node.children {
				c = ft_cand_and(c, ft_node_cands(idx, op, p, field))
			}
			return c
		}
		.field {
			return ft_node_cands(idx, node.children[0], p, node.field)
		}
		.group {
			return ft_clause_cands(idx, node.children, p, field)
		}
		else {
			return FtCand{
				all: true
			}
		}
	}
}

// ft_clause_cands mirrors ft_eval_clause_list's left fold: AND narrows to
// the intersection, OR widens to the union; an empty list matches nothing.
fn ft_clause_cands(idx &FtIndex, clauses []FtQueryNode, p FtPipeline, field string) FtCand {
	mut c := FtCand{}
	mut have := false
	mut pending_or := false
	for node in clauses {
		if node.kind == .and_op {
			pending_or = false
			continue
		}
		if node.kind == .or_op {
			pending_or = true
			continue
		}
		nc := ft_node_cands(idx, node, p, field)
		if !have {
			c = nc
			have = true
		} else if pending_or {
			c = ft_cand_or(c, nc)
		} else {
			c = ft_cand_and(c, nc)
		}
		pending_or = false
	}
	return c
}

// ft_unindexed_field answers the first field a query restricts to that the
// index does not hold ('' when none): evaluating any document reaches every
// field node of the query, so this is the field the scan of a non-empty
// index refuses (CXER1202) — raised before any candidate is visited.
fn ft_unindexed_field(nodes []FtQueryNode, fields_avail map[string]bool) string {
	for node in nodes {
		if node.kind == .field && node.field !in fields_avail {
			return node.field
		}
		f := ft_unindexed_field(node.children, fields_avail)
		if f != '' {
			return f
		}
	}
	return ''
}

pub struct FtSearchOpts {
pub mut:
	limit           int = 10
	offset          int
	scoring         string = 'tf-idf'
	min_score       f64
	language        string
	case_sensitive  bool
	cs_present      bool
	lang_present    bool
	proximity_boost f64 = 0.25 // §5.3 β; 0.0 disables
	// the statistics to score with in place of the Index's own (FtStats; a
	// store over groups, distributed_store.md §5.5 Ranked text)
	stats &FtStats = unsafe { nil }
	// each result also names its document's place among the Index's
	// documents (`doc-index=`, 0-based): a group's answer maps a hit back to
	// its document (distributed_store.md §5.5 Ranked text)
	doc_index bool
}

pub fn ft_search_impl(idx &FtIndex, query cx.Node, opts FtSearchOpts) cx.Node {
	// §3.2 compatibility check: a language / case-sensitive mismatch raises
	// CXER1203.
	if opts.lang_present && opts.language != idx.language {
		return mk_err('cx-err:CXER1203',
			'E_FT_INDEX_INCOMPATIBLE: search language "${opts.language}" differs from index "${idx.language}"')
	}
	if opts.cs_present && opts.case_sensitive != idx.case_sensitive {
		return mk_err('cx-err:CXER1203',
			'E_FT_INDEX_INCOMPATIBLE: search case-sensitive differs from index')
	}
	if !isnil(idx.compact) {
		return idx.ftc_search_impl(query, opts)
	}
	places, hit_counts, pos_terms, merr := ft_matched(idx, query, true)
	if is_err_value(merr) {
		return merr
	}
	mut matches := []FtMatch{}
	for k, di in places {
		hits := hit_counts[k]
		mut sc := ft_score_on(idx, di, pos_terms, opts.scoring, opts.stats)
		// §5.3 proximity boost — multi-atom queries scale by co-occurrence
		// closeness: score' = score × (1 + β / minspan). Ranking
		// perturbation only: a doc missing an atom keeps its base score;
		// single-atom queries are unaffected.
		if opts.proximity_boost > 0 && pos_terms.len >= 2 {
			mut lists := [][]int{}
			mut all_present := true
			for t in pos_terms {
				ps := idx.docs[di].positions[t] or {
					all_present = false
					break
				}
				lists << ps
			}
			if all_present {
				span := ft_min_span(lists)
				if span > 0 && span < (1 << 29) {
					sc *= 1.0 + opts.proximity_boost / f64(span)
				} else if span == 0 {
					// Degenerate identical-position case (single distinct
					// slot) — treat as the closest possible window.
					sc *= 1.0 + opts.proximity_boost
				}
			}
		}
		if sc < opts.min_score {
			continue
		}
		matches << FtMatch{
			doc_idx: di
			score:   sc
			matches: hits
		}
	}
	// score descending; ties keep document order (the matches are collected
	// in document order, so this is the stable order by score)
	matches.sort_with_compare(fn (a &FtMatch, b &FtMatch) int {
		if a.score > b.score {
			return -1
		}
		if a.score < b.score {
			return 1
		}
		return a.doc_idx - b.doc_idx
	})
	// offset + limit
	mut out := []cx.Node{}
	mut start := opts.offset
	if start < 0 {
		start = 0
	}
	mut emitted := 0
	for k in start .. matches.len {
		if opts.limit >= 0 && emitted >= opts.limit {
			break
		}
		m := matches[k]
		r := ft_result_element(idx.doc_id_of(m.doc_idx), m.score, m.matches)
		if opts.doc_index {
			mut el := *r.element()
			el.attrs << cx.Attribute{
				name:  'doc-index'
				value: cx.sv_of(i64(m.doc_idx))
			}
			out << cx.mk_element(el)
		} else {
			out << r
		}
		emitted++
	}
	return ft_seq(out)
}

// ft_matched answers the places of the Index `query` matches, in place order,
// each one's hit count, and the query's positive terms (its score's), or an
// error value. §3.2 — the query is the canonical [query …] element; the
// string format lives behind [$ft:parse-query] only (§2.2.1). ft.md §6: only
// the documents the postings admit are evaluated — a superset of the matching
// ones, in document order, so the matches and their hits are the full scan's;
// a removed document (§6 maintenance) is in no search.
// count_hits false: the hit counts are not wanted (ft_match_places).
fn ft_matched(idx &FtIndex, query cx.Node, count_hits bool) ([]int, []int, []string, cx.Node) {
	mut clauses, qerr := ft_query_from_element(query)
	if qerr != '' {
		return []int{}, []int{}, []string{}, mk_err('cx-err:CXER1205', 'E_FT_QUERY_SHAPE: ${qerr}')
	}
	if clauses.len == 0 {
		return []int{}, []int{}, []string{}, cx.mk_null()
	}
	p := ft_pipeline_for_search(idx)
	ft_prepare_terms(mut clauses, p)
	fields_avail := idx.fields_avail()
	mut pos_terms := []string{}
	ft_collect_positive_terms(clauses, p, mut pos_terms)
	if idx.live > 0 {
		ferr0 := ft_unindexed_field(clauses, fields_avail)
		if ferr0 != '' {
			return []int{}, []int{}, []string{}, mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr0}" not in index')
		}
	}
	cand := ft_clause_cands(idx, clauses, p, '')
	// a lone keyword's candidates are its terms' postings (ft_node_cands): exactly
	// the documents it matches, so a caller that needs no hit counts takes
	// them without evaluating each one
	if !count_hits && clauses.len == 1 && clauses[0].kind == .keyword && !cand.all {
		mut lone := []int{cap: cand.docs.len}
		for di in cand.docs {
			if !idx.dead[di] {
				lone << di
			}
		}
		return lone, []int{}, pos_terms, cx.mk_null()
	}
	visit := if cand.all { []int{len: idx.docs.len, init: index} } else { cand.docs }
	mut places := []int{}
	mut hit_counts := []int{}
	for di in visit {
		if idx.dead[di] {
			continue
		}
		matched, hits, ferr := ft_eval_clause_list(idx, di, clauses, p, '', fields_avail)
		if ferr != '' {
			return []int{}, []int{}, []string{}, mk_err('cx-err:CXER1202', 'E_FT_FIELD_NOT_INDEXED: field "${ferr}" not in index')
		}
		if matched {
			places << di
			hit_counts << hits
		}
	}
	return places, hit_counts, pos_terms, cx.mk_null()
}

// ft_match_places answers the places of the Index `query` matches, in place
// order, without scores, order or result elements: the doc-index set of the
// search with no limit and the default min-score (store.md §6.5b — a facet
// over a text query's documents needs only which places match), or the
// search's refusal as an error value.
pub fn ft_match_places(idx &FtIndex, query cx.Node) ([]int, cx.Node) {
	if !isnil(idx.compact) {
		places, _, _, _, merr := idx.ftc_matched(query, false)
		return places, merr
	}
	places, _, _, merr := ft_matched(idx, query, false)
	return places, merr
}

fn ft_result_element(doc_id string, score f64, matches int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'result'
		attrs: [
			cx.Attribute{
				name:  'doc-id'
				value: cx.sv_of(doc_id)
			},
			cx.Attribute{
				name:  'score'
				value: cx.sv_of(score)
			},
			cx.Attribute{
				name:  'matches'
				value: cx.sv_of(i64(matches))
			},
		]
	})
}

// ── snippets ──────────────────────────────────────────────────────────

struct FtSnippetOpts {
mut:
	context_chars int = 80
	max_snippets  int = 3
	ellipsis      string = '…'
	mark_prefix   string = '<mark>'
	mark_suffix   string = '</mark>'
}

fn ft_snippet_impl(doc cx.Node, query cx.Node, opts FtSnippetOpts) cx.Node {
	text, _ := ft_doc_field_texts(doc)
	// derive query terms (lowercased keywords/phrases, raw — snippet match
	// is on the surface text, case-insensitively). The query is the
	// canonical [query …] element (§2.2).
	clauses, qerr := ft_query_from_element(query)
	if qerr != '' {
		return mk_err('cx-err:CXER1205', 'E_FT_QUERY_SHAPE: ${qerr}')
	}
	mut terms := []string{}
	ft_collect_query_surface(clauses, mut terms)
	if terms.len == 0 {
		// no terms → leading context window.
		if text.runes().len <= opts.context_chars {
			return ft_str(text)
		}
		return ft_str(text.runes()[..opts.context_chars].string() + opts.ellipsis)
	}
	lower := text.to_lower()
	// find first match offset
	mut first := -1
	mut first_len := 0
	for t in terms {
		lt := t.to_lower()
		if lt == '' {
			continue
		}
		idx := lower.index(lt) or { continue }
		if first < 0 || idx < first {
			first = idx
			first_len = lt.len
		}
	}
	if first < 0 {
		// no match found in surface text — return leading window.
		if text.runes().len <= opts.context_chars {
			return ft_str(text)
		}
		return ft_str(text.runes()[..opts.context_chars].string() + opts.ellipsis)
	}
	half := opts.context_chars / 2
	mut start := first - half
	if start < 0 {
		start = 0
	}
	mut end := first + first_len + half
	if end > text.len {
		end = text.len
	}
	mut window := text[start..end]
	// highlight every term in the window (case-insensitive).
	for t in terms {
		window = ft_highlight(window, t, opts.mark_prefix, opts.mark_suffix)
	}
	mut prefix := ''
	mut suffix := ''
	if start > 0 {
		prefix = opts.ellipsis
	}
	if end < text.len {
		suffix = opts.ellipsis
	}
	return ft_str(prefix + window + suffix)
}

// ft_highlight wraps case-insensitive occurrences of `term` in the
// supplied mark prefix/suffix, preserving the original text casing.
fn ft_highlight(text string, term string, pfx string, sfx string) string {
	if term == '' {
		return text
	}
	lower := text.to_lower()
	lt := term.to_lower()
	mut out := []u8{}
	mut i := 0
	for i < text.len {
		if i + lt.len <= text.len && lower[i..i + lt.len] == lt {
			out << pfx.bytes()
			out << text[i..i + lt.len].bytes()
			out << sfx.bytes()
			i += lt.len
		} else {
			out << text[i]
			i++
		}
	}
	return out.bytestr()
}

// ft_collect_query_surface gathers surface (raw, un-stemmed) query terms
// for snippet highlighting.
fn ft_collect_query_surface(nodes []FtQueryNode, mut out []string) {
	for node in nodes {
		match node.kind {
			.keyword {
				out << node.text
			}
			.phrase {
				for w in ft_segment(node.text) {
					out << w
				}
			}
			.field {
				ft_collect_query_surface(node.children, mut out)
			}
			.group {
				ft_collect_query_surface(node.children, mut out)
			}
			.near {
				ft_collect_query_surface(node.children, mut out)
			}
			else {}
		}
	}
}

// ── option parsing ────────────────────────────────────────────────────

// cx-private#1812 section 1 (RULED: GAPS-1; stdlib README §4.1): each
// *-with-opts map has a CLOSED key set — a key the verb does not take is
// refused by name under cx-err:CXER0100 (ft.md §7 has no options-error row),
// never ignored. The sets are ft.md's per-verb tables: §3.1 (index), §3.2 /
// §3.2a / §5.2 (search — `stemmer`, `bm25-k1` and `bm25-b` are documented
// there but not yet read: admitted, a spec/impl gap), §3.4 (snippet).
const ft_index_opt_keys = ['language', 'stopwords', 'stemmer', 'tokenizer', 'case-sensitive',
	'min-token-length', 'fields']
// ft_search_with_opts runs `search-with-opts` (§3.2) — the options map read
// against the Index `idx_node` (none when it is no Index), a key the verb does not take refused by name
// (CXER0100, `verb` named). The store's `search-store-with-opts` (§3.3) runs
// the same reading over the store's Index.
pub fn ft_search_with_opts(idx_node cx.Node, query cx.Node, opts cx.Node, verb string) ?cx.Node {
	idx := ft_index_of(idx_node)?
	so, e, ok := ft_search_opts_of(idx, opts, verb)
	if !ok {
		return e
	}
	return ft_search_impl(idx, query, so)
}

// ft_search_opts_of reads search-with-opts's options (§3.2) against the
// Index; an unknown key answers its refusal (ok false). A store over groups
// reads them so on each group (distributed_store.md §5.5 Ranked text).
pub fn ft_search_opts_of(idx &FtIndex, opts cx.Node, verb string) (FtSearchOpts, cx.Node, bool) {
	if e := opts_refuse_unknown(verb, 'cx-err:CXER0100', opts, ft_search_opt_keys) {
		return FtSearchOpts{}, e, false
	}
	mut so := FtSearchOpts{}
	so.limit = ft_opt_int(opts, 'limit', 10)
	so.offset = ft_opt_int(opts, 'offset', 0)
	so.scoring = ft_opt_str(opts, 'scoring', 'tf-idf')
	so.min_score = ft_opt_float(opts, 'min-score', 0.0)
	so.proximity_boost = ft_opt_float(opts, 'proximity-boost', 0.25)
	if ft_opt_present(opts, 'language') {
		so.language = ft_opt_str(opts, 'language', idx.language)
		so.lang_present = true
	}
	if ft_opt_present(opts, 'case-sensitive') {
		so.case_sensitive = ft_opt_bool(opts, 'case-sensitive', idx.case_sensitive)
		so.cs_present = true
	}
	return so, cx.mk_null(), true
}

const ft_search_opt_keys = ['limit', 'scoring', 'offset', 'min-score', 'proximity-boost', 'language',
	'case-sensitive', 'stemmer', 'bm25-k1', 'bm25-b']
const ft_snippet_opt_keys = ['context-chars', 'max-snippets', 'ellipsis', 'mark-prefix', 'mark-suffix']

fn ft_opt_str(opts cx.Node, key string, def string) string {
	v := ft_map_get(opts, key) or { return def }
	return ft_node_text(v) or { def }
}

fn ft_opt_int(opts cx.Node, key string, def int) int {
	v := ft_map_get(opts, key) or { return def }
	if v.is_scalar_node() {
		iv := v.scalar_value()
		if iv.is_int() {
			return int(iv.int_value())
		}
		if iv.is_string() {
			return iv.string_value().int()
		}
	}
	return def
}

fn ft_opt_float(opts cx.Node, key string, def f64) f64 {
	v := ft_map_get(opts, key) or { return def }
	if v.is_scalar_node() {
		fv := v.scalar_value()
		if fv.is_float() {
			return fv.float_value()
		}
		if fv.is_int() {
			return f64(fv.int_value())
		}
		if fv.is_string() {
			return fv.string_value().f64()
		}
	}
	return def
}

fn ft_opt_bool(opts cx.Node, key string, def bool) bool {
	v := ft_map_get(opts, key) or { return def }
	if v.is_scalar_node() {
		bv := v.scalar_value()
		if bv.is_bool() {
			return bv.bool_value()
		}
		if bv.is_string() {
			return bv.string_value() == 'true'
		}
	}
	return def
}

fn ft_opt_present(opts cx.Node, key string) bool {
	ft_map_get(opts, key) or { return false }
	return true
}

// ft_resolve_build_opts builds FtBuildOpts from an opts map, validating
// the language tag (CXER1201). Returns (opts, ?err-node).
fn ft_resolve_build_opts(opts cx.Node) (FtBuildOpts, ?cx.Node) {
	mut o := FtBuildOpts{}
	// one check for both index paths (env-free and custom-tokenizer).
	if e := opts_refuse_unknown('[\$ft:index-with-opts]', 'cx-err:CXER0100', opts, ft_index_opt_keys) {
		return o, e
	}
	o.language = ft_opt_str(opts, 'language', 'en')
	if !ft_language_known(o.language) {
		return o, mk_err('cx-err:CXER1201', 'E_FT_UNKNOWN_LANGUAGE: "${o.language}"')
	}
	o.case_sensitive = ft_opt_bool(opts, 'case-sensitive', false)
	o.min_token_len = ft_opt_int(opts, 'min-token-length', 2)
	// stemmer: :default → "en" when language=="en", else "none".
	stemmer := ft_opt_str(opts, 'stemmer', 'default')
	if stemmer == 'default' || stemmer == ':default' {
		o.stemmer = if o.language == 'en' { 'en' } else { 'none' }
	} else if stemmer == 'none' {
		o.stemmer = 'none'
	} else {
		o.stemmer = stemmer
	}
	// stopwords: :none / :default / sequence of strings.
	if sw := ft_map_get(opts, 'stopwords') {
		if sw.is_scalar_node() {
			swv := sw.scalar_value()
			if swv.is_string() {
				match swv.string_value() {
					'none' { o.stopwords_mode = 'none' }
					'default' { o.stopwords_mode = 'default' }
					else { o.stopwords_mode = 'default' }
				}
			}
		} else if items := ft_seq_items(sw) {
			o.stopwords_mode = 'custom'
			for it in items {
				if s := ft_node_text(it) {
					o.stopwords_set[if o.case_sensitive { s } else { s.to_lower() }] = true
				}
			}
		}
	}
	// fields: :auto or a sequence of field names.
	if fv := ft_map_get(opts, 'fields') {
		if fv.is_scalar_node() {
			fvv := fv.scalar_value()
			if fvv.is_string() && (fvv.string_value() == 'auto' || fvv.string_value() == ':auto') {
				o.fields_auto = true
			}
		} else if items := ft_seq_items(fv) {
			o.fields_auto = false
			for it in items {
				if s := ft_node_text(it) {
					o.fields << s
				}
			}
		}
	}
	return o, none
}

// ── primitive dispatch (env-free) ─────────────────────────────────────

fn ft_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'ft-index' {
			docs := ft_seq_items(args[0]) or { []cx.Node{} }
			return ft_build_index(docs, FtBuildOpts{})
		}
		'ft-index-with-opts' {
			// Reached for the no-tokenizer path; the tokenizer path is
			// handled by the env-aware hook before this dispatch.
			docs := ft_seq_items(args[0]) or { []cx.Node{} }
			o, oerr := ft_resolve_build_opts(args[1])
			if e := oerr {
				return e
			}
			return ft_build_index(docs, o)
		}
		'ft-search' {
			idx := ft_index_of(args[0]) or { return none }
			query := ft_query_arg(args[1]) or { return ft_query_shape_err(args[1]) }
			limit := if args.len > 2 { ft_int_arg(args[2], 10) } else { 10 }
			return ft_search_impl(idx, query, FtSearchOpts{
				limit: limit
			})
		}
		'ft-search-with-opts' {
			_ := ft_index_of(args[0]) or { return none }
			query := ft_query_arg(args[1]) or { return ft_query_shape_err(args[1]) }
			return ft_search_with_opts(args[0], query, args[2], '[\$ft:search-with-opts]')
		}
		'ft-snippet' {
			doc := args[0]
			query := ft_query_arg(args[1]) or { return ft_query_shape_err(args[1]) }
			cc := if args.len > 2 { ft_int_arg(args[2], 80) } else { 80 }
			return ft_snippet_impl(doc, query, FtSnippetOpts{
				context_chars: cc
			})
		}
		'ft-snippet-with-opts' {
			doc := args[0]
			query := ft_query_arg(args[1]) or { return ft_query_shape_err(args[1]) }
			opts := args[2]
			if e := opts_refuse_unknown('[\$ft:snippet-with-opts]', 'cx-err:CXER0100', opts,
				ft_snippet_opt_keys) {
				return e
			}
			mut so := FtSnippetOpts{}
			so.context_chars = ft_opt_int(opts, 'context-chars', 80)
			so.max_snippets = ft_opt_int(opts, 'max-snippets', 3)
			so.ellipsis = ft_opt_str(opts, 'ellipsis', '…')
			so.mark_prefix = ft_opt_str(opts, 'mark-prefix', '<mark>')
			so.mark_suffix = ft_opt_str(opts, 'mark-suffix', '</mark>')
			return ft_snippet_impl(doc, query, so)
		}
		'ft-parse-query' {
			// §3.2a — the ONLY consumer of the query-string data format
			// (§2.2.1). Returns the canonical [query …] element;
			// malformed input is CXER1200.
			q := ft_arg_str(args[0]) or { return none }
			if q.trim_space() == '' {
				return cx.mk_element(cx.Element{ name: 'query' })
			}
			clauses, perr := ft_parse_query(q)
			if perr != '' {
				return mk_err('cx-err:CXER1200', 'E_FT_QUERY_PARSE: ${perr}')
			}
			return ft_query_to_element(clauses)
		}
		'ft-tokenize' {
			text := ft_arg_str(args[0]) or { return none }
			language := ft_arg_str(args[1]) or { return none }
			if !ft_language_known(language) {
				return mk_err('cx-err:CXER1201', 'E_FT_UNKNOWN_LANGUAGE: "${language}"')
			}
			stem := if language == 'en' { 'en' } else { 'none' }
			p := FtPipeline{
				language:       language
				case_sensitive: false
				stem_lang:      stem
				stopwords_mode: 'default'
				min_token_len:  2
			}
			toks := ft_tokenize_full(text, p)
			mut out := []cx.Node{}
			for t in toks {
				out << ft_str(t)
			}
			return ft_seq(out)
		}
		'ft-doc-ids' {
			results := ft_seq_items(args[0]) or { return ft_seq([]cx.Node{}) }
			mut out := []cx.Node{}
			for r in results {
				if r.is_element() {
					r_el := r.element()
					for a in r_el.attrs {
						if a.name == 'doc-id' {
							out << ft_str(cx.scalar_value_str_public(a.value))
						}
					}
				}
			}
			return ft_seq(out)
		}
		'ft-score-of' {
			r := args[0]
			if r.is_element() {
				r_el := r.element()
				for a in r_el.attrs {
					if a.name == 'score' {
						av := a.value
						if av.is_float() {
							return ft_float(av.float_value())
						}
						if av.is_int() {
							return ft_float(f64(av.int_value()))
						}
						return ft_float(cx.scalar_value_str_public(av).f64())
					}
				}
			}
			return ft_float(0.0)
		}
		'ft-index-stats' {
			idx := ft_index_of(args[0]) or { return none }
			mut langs := []cx.Node{}
			if idx.live > 0 {
				langs << ft_str(idx.language)
			}
			// size-bytes: a representative in-memory footprint estimate
			// (a removed document holds no tokens).
			mut size := if isnil(idx.compact) { 0 } else { idx.ftc_size() }
			for d in idx.docs {
				for t in d.tokens {
					size += t.len
				}
			}
			keys := ['doc-count', 'term-count', 'size-bytes', 'languages']
			vals := [
				ft_int(i64(idx.live)),
				ft_int(i64(idx.term_count)),
				ft_int(i64(size)),
				ft_seq(langs),
			]
			return ft_map(keys, vals)
		}
		// ── generic helpers (shared idiom: csv `keys`, re `map-get`) ──
		// Referenced by the ft conformance fixtures but not language-core
		// callables; reached here only when the core builtin set declines
		// (the stdlib chain runs after invoke_builtin, so a core builtin
		// always wins on a name clash). See SPEC-FINDINGS §Q.
		'gte' {
			if args.len != 2 {
				return none
			}
			a := ft_num(args[0]) or { return none }
			b := ft_num(args[1]) or { return none }
			return ft_bool(a >= b)
		}
		'equal' {
			if args.len != 2 {
				return none
			}
			return ft_bool(ft_nodes_equal(args[0], args[1]))
		}
		'contains' {
			if args.len != 2 {
				return none
			}
			// This bare arm sits ahead of similar's in the builtin chain, so
			// it IS `[$contains seq x]` for every caller: membership reads a
			// member by `=` (nodes_equal), never by its text — 0.0 and 0, 5.0e0
			// and 5 are contained, the string '1' is not the int 1 (GAPS-2,
			// cx-private#1818 §11; ft.cx's own token checks are strings, which
			// `=` reads the same).
			items := ft_seq_items(args[0]) or { return none }
			needle := args[1]
			for it in items {
				if nodes_equal(it, needle) {
					return ft_bool(true)
				}
			}
			return ft_bool(false)
		}
		'first' {
			if args.len != 1 {
				return none
			}
			items := ft_seq_items(args[0]) or { return none }
			if items.len == 0 {
				return none
			}
			return items[0]
		}
		else {
			return none
		}
	}
}

fn ft_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

fn ft_num(n cx.Node) ?f64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_float() {
			return v.float_value()
		}
		if v.is_int() {
			return f64(v.int_value())
		}
		if v.is_string() {
			return v.string_value().f64()
		}
	}
	return none
}

// ft_nodes_equal compares two value nodes structurally, coercing scalar
// text for cross-kind compares (mirrors the eval nodes_equal contract).
fn ft_nodes_equal(a cx.Node, b cx.Node) bool {
	if a.is_array_node() || b.is_array_node() {
		return ft_nodes_equal(arr_marker_view(a), arr_marker_view(b)) // cx-examples#249
	}
	ai := ft_seq_items(a) or { []cx.Node{} }
	bi := ft_seq_items(b) or { []cx.Node{} }
	a_is_seq := a.is_element() && ((a.element()).name == '__cx_seq__'
		|| (a.element()).name == '__cx_arr__' || (a.element()).name == 'sequence'
		|| (a.element()).name == 'array')
	b_is_seq := b.is_element() && ((b.element()).name == '__cx_seq__'
		|| (b.element()).name == '__cx_arr__' || (b.element()).name == 'sequence'
		|| (b.element()).name == 'array')
	if a_is_seq && b_is_seq {
		if ai.len != bi.len {
			return false
		}
		for i in 0 .. ai.len {
			if !ft_nodes_equal(ai[i], bi[i]) {
				return false
			}
		}
		return true
	}
	at := ft_node_text(a) or { return false }
	bt := ft_node_text(b) or { return false }
	return at == bt
}

pub fn ft_int_arg(n cx.Node, def int) int {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_int() {
			return int(v.int_value())
		}
		if v.is_string() {
			return v.string_value().int()
		}
	}
	return def
}

// ── store integration ─────────────────────────────────────────────────
// ft_search_store (the §3.3 store-coupled surface) lives on the Ring-2
// side (store_ft.v) since the I3 split — it resolves Store handles, so
// it cannot stay in the Ring-1 ft pack. Its verb name dispatches via
// the I3 registry (ring2_register.v), which the stdlib chain probes
// BEFORE this pack.

// ── env-aware hook (custom tokenizer) ─────────────────────────────────

// ft_stdlib_builtin_env handles the one ft surface that needs the
// evaluator env: `index-with-opts` carrying a custom `tokenizer` closure
// (§3.1 / §4.4). The closure is applied per-doc to produce the raw token
// stream, then the downstream pipeline stages (case-fold / stopwords /
// stem) run unless disabled. A tokenizer that returns a non-sequence or
// non-string elements raises CXER1204. Returns none when the name is not
// the tokenizer path so the env-free chain handles it.
fn ft_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if name != 'ft-index-with-opts' {
		return none
	}
	if args.len < 2 {
		return none
	}
	tok_node := ft_map_get(args[1], 'tokenizer') or { return none }
	if !is_fn_value(tok_node) {
		// `:default` / absent → not a closure; env-free path handles it.
		return none
	}
	o, oerr := ft_resolve_build_opts(args[1])
	if e := oerr {
		return e
	}
	docs := ft_seq_items(args[0]) or { []cx.Node{} }
	p := o.pipeline()
	mut doc_tokens := [][]string{}
	for doc in docs {
		text, _ := ft_doc_field_texts(doc)
		res := apply_fn_value(tok_node, [ft_str(text)], mut env) or {
			return mk_err('cx-err:CXER1204', 'E_FT_TOKENIZER_INVALID: tokenizer raised: ${err.msg()}')
		}
		raw := ft_seq_items(res) or {
			return mk_err('cx-err:CXER1204',
				'E_FT_TOKENIZER_INVALID: tokenizer did not return a sequence')
		}
		mut toks := []string{}
		for it in raw {
			s := ft_arg_str(it) or {
				return mk_err('cx-err:CXER1204',
					'E_FT_TOKENIZER_INVALID: tokenizer returned a non-string element')
			}
			toks << s
		}
		// downstream pipeline stages still run on the tokenizer output.
		doc_tokens << ft_run_pipeline(toks, p)
	}
	mut o2 := o
	o2.pre_tokenized = true
	o2.doc_tokens = doc_tokens
	return ft_build_index(docs, o2)
}

// ── bundled module source ────────────────────────────────────────────
//
// ft is Ring 1, so its CX source lives beside this V half in the core's
// stdlib/ (cx-core-code#103, D76c: the ring decides where a module's code
// lives). It had left with cx-platform-store (RS-12, K3) and was embedded
// from the front door's deps/ checkout, so `code` did not compile from
// cx-core-code + cx-core-data alone; registry/modules.cxd's ft row names it.

