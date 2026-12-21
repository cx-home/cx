@[has_globals]
module store

// audit_fast_shape.v — `[$audit-fast-shape $r]`, the native half of audit.cx's
// a--fast-valid (cx-platform-store#150's one pass), for
// https://github.com/cx-home/cx-platform-connector/issues/55: the cx pass cost
// ~349 K instructions of a ~711 K emit on box-p (conn-b2, 12-14).
//
// It answers the [detail] child's element name when the record is in the class
// a--fast-valid accepted, and "" for anything else. "" is never a refusal: the
// caller sends the record through a--check unchanged, as a--fast-valid's false
// did, so a refused record gets the same finding under the same code. The two
// checks that need a table or a parser stay in audit.cx beside the call (the
// detail registry, one table; `time:parse-rfc3339` of `at`).
//
// With a second argument (a--details-padded, the registry's space-padded
// `details=` words by module) the two remaining tests run here too
// (cx-platform-store#206: they were ~53 K of the 410 K emit): `at` is read by
// audit_fast_rfc3339, a stricter subset of the strict RFC 3339 date-time
// `time:parse-rfc3339` accepts (no leap second, at most nine fraction digits,
// year 0001-9999), and the detail's name is a word of the module's row.
//
// Every test is the cx pass's own, or a stricter one (a stricter test only
// sends more records to a--check):
//   - an element named `audit` with exactly seven attributes, each core name once;
//   - module / action / actor / authority / subject / at are plain strings or
//     atoms (no other ascribed type, no reference, no metadata), so `$string`
//     of each is its value's bytes;
//   - the decision's string, read as a--sym reads it, is one of the closed five;
//   - actor starts `principal:` / `service:` / `agent:`; `at` ends `Z` or (ASCII)
//     carries `±HH:MM` as a--has-offset reads it;
//   - no CR / LF / NUL in actor, authority, subject, action; the four within
//     256 bytes together, or each within its own bound;
//   - no element below the record named `audit`;
//   - exactly one item below the record, the element `detail`, and exactly one
//     item below that, an element k; k's elements (k counted) at most 1024, k at
//     most 16 deep, k's canonical text at most 65,536 bytes, and no element of
//     k's subtree (k counted) carrying `subject=` or `nonce=`.
import cx
import code
import hash as wyh

const audit_fast_decisions = ['permit', 'deny', 'applied', 'refused', 'announced']

__global (
	// https://github.com/cx-home/cx-core-code/issues/474: a test's switch and counter — the
	// passes audit_fast_shape_name makes over a record's core values (decision, actor prefix,
	// CR / LF / NUL, lengths) and its registry word; no [par] thread writes the counter
	// unless a test set the switch
	g_audit_shape_probe          bool
	g_audit_shape_core_tests     u64
	g_audit_shape_memo_publishes u64 // the memos published (a heap AuditShapeMemo each)
	// the key of the last record the pass accepted off the memo (audit_shape_key): a miss
	// publishes a memo only when it repeats that key, so a stream of records that each
	// differ (a subject a record) allocates nothing — a memo a miss was +152 B an emit
	g_audit_shape_miss_key       u64
)

// audit_fast_plain — the bytes `$string` answers for a plain string or an atom
// (`:publish` reads `publish`); none for anything else (a reference, another
// ascribed type, metadata), which sends the record to a--check
fn audit_fast_plain(a cx.Attribute) ?string {
	if a.is_ref || !isnil(a.meta) || a.value.kind() != .string_kind {
		return none
	}
	if a.has_dtype && a.dtype != .atom_type {
		return none
	}
	return a.value.string_value()
}

fn audit_fast_clean(s string) bool {
	for c in s {
		if c == `\r` || c == `\n` || c == 0 {
			return false
		}
	}
	return true
}

fn audit_fast_has_offset(at string) bool {
	if at.ends_with('Z') {
		return true
	}
	for c in at {
		if c >= 0x80 {
			return false
		}
	}
	n := at.len
	if n < 6 {
		return false
	}
	return (at[n - 6] == `+` || at[n - 6] == `-`) && at[n - 3] == `:`
}

fn audit_fast_digits(s string, a int, b int) bool {
	for i in a .. b {
		if s[i] < `0` || s[i] > `9` {
			return false
		}
	}
	return true
}

fn audit_fast_num(s string, a int, b int) int {
	mut v := 0
	for i in a .. b {
		v = v * 10 + int(s[i] - `0`)
	}
	return v
}

// audit_fast_rfc3339 — `YYYY-MM-DDTHH:MM:SS[.f{1,9}](Z|±HH:MM)` (`t` / `z`
// admitted, as the parser admits them), a real calendar date, hour <= 23,
// minute and second <= 59, offset hour <= 23 and minute <= 59. Every text it
// accepts, time:parse-rfc3339 accepts; it refuses some the parser takes (a
// leap second, a tenth fraction digit), which then go through a--check.
fn audit_fast_rfc3339(s string) bool {
	if s.len < 20 || !audit_fast_digits(s, 0, 4) || s[4] != `-`
		|| !audit_fast_digits(s, 5, 7) || s[7] != `-` || !audit_fast_digits(s, 8, 10)
		|| (s[10] != `T` && s[10] != `t`) || !audit_fast_digits(s, 11, 13)
		|| s[13] != `:` || !audit_fast_digits(s, 14, 16) || s[16] != `:`
		|| !audit_fast_digits(s, 17, 19) {
		return false
	}
	y := audit_fast_num(s, 0, 4)
	mo := audit_fast_num(s, 5, 7)
	d := audit_fast_num(s, 8, 10)
	if y < 1 || mo < 1 || mo > 12 || d < 1 {
		return false
	}
	leap := (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
	dim := match mo {
		2 {
			if leap { 29 } else { 28 }
		}
		4, 6, 9, 11 {
			30
		}
		else {
			31
		}
	}

	if d > dim || audit_fast_num(s, 11, 13) > 23 || audit_fast_num(s, 14, 16) > 59
		|| audit_fast_num(s, 17, 19) > 59 {
		return false
	}
	mut i := 19
	if s[i] == `.` {
		j := i + 1
		i = j
		for i < s.len && s[i] >= `0` && s[i] <= `9` {
			i++
		}
		if i == j || i - j > 9 {
			return false
		}
	}
	if i >= s.len {
		return false
	}
	if s[i] == `Z` || s[i] == `z` {
		return i + 1 == s.len
	}
	if s[i] != `+` && s[i] != `-` {
		return false
	}
	return i + 6 == s.len && audit_fast_digits(s, i + 1, i + 3) && s[i + 3] == `:`
		&& audit_fast_digits(s, i + 4, i + 6) && audit_fast_num(s, i + 1, i + 3) <= 23
		&& audit_fast_num(s, i + 4, i + 6) <= 59
}

struct AuditFastWalk {
mut:
	count int
	depth int
}

// audit_fast_walk — counts el's subtree's elements (el counted) and its depth (a
// leaf is 1); false when an element below el is named `audit`, or (when erasure)
// any element of the subtree carries `subject=` / `nonce=`, or the count passes
// 1024.
fn audit_fast_walk(el &cx.Element, erasure bool, mut w AuditFastWalk, depth int) bool {
	w.count++
	if depth > w.depth {
		w.depth = depth
	}
	if w.count > 1024 {
		return false
	}
	if erasure {
		for a in el.attrs {
			if a.name == 'subject' || a.name == 'nonce' {
				return false
			}
		}
	}
	for it in el.items {
		if it.is_element() {
			ce := it.element()
			if ce.name == 'audit' {
				return false
			}
			if !audit_fast_walk(ce, erasure, mut w, depth + 1) {
				return false
			}
		}
	}
	return true
}

// audit_fast_canon_bound — an upper bound on the bytes of el's canonical text,
// past 65,536 as soon as it is known to be (or for anything it does not size:
// metadata, a table, an item that is not an element, text or a scalar). A
// string's bytes count ten times (an escape writes at most ten bytes for one:
// `\u{10FFFF}` for four), every name, attribute and item adds a fixed slack
// for its brackets, quotes, sigils and indent. It only decides whether the
// text is rendered: over the bound, audit_fast_shape renders and reads the
// exact length.
fn audit_fast_canon_bound(el &cx.Element, depth int) int {
	big := 65537
	if !isnil(el.meta) || !isnil(el.table) {
		return big
	}
	mut n := 10 * el.name.len + 16 + 4 * depth
	for a in el.attrs {
		if !isnil(a.meta) {
			return big
		}
		n += 10 * a.name.len + 48
		match a.value.kind() {
			.string_kind { n += 10 * a.value.string_value().len }
			.int_kind, .float_kind, .bool_kind { n += 48 }
			else { n += 10 * cx.scalar_value_str_public(a.value).len + 48 }
		}

		if n > 65536 {
			return big
		}
	}
	for it in el.items {
		if it.is_element() {
			n += audit_fast_canon_bound(it.element(), depth + 1)
		} else if it.is_text_node() {
			n += 10 * it.text_node().value.len + 16
		} else if it.is_scalar_node() {
			n += 10 * cx.scalar_value_str_public(it.scalar_value()).len + 48
		} else {
			return big
		}
		if n > 65536 {
			return big
		}
	}
	return n
}

fn audit_fast_shape(args []cx.Node) cx.Node {
	if args.len < 1 || args.len > 2 {
		return cx.mk_string('')
	}
	return cx.mk_string(audit_fast_shape_name(args[0], if args.len == 2 { args[1] } else { cx.mk_null() },
		args.len == 2))
}

// audit_fast_shape_name — audit_fast_shape's answer as a V string; `reg` is read when `has_reg`
fn audit_fast_shape_name(rec cx.Node, reg cx.Node, has_reg bool) string {
	if !rec.is_element() {
		return ''
	}
	r := rec.element()
	if r.name != 'audit' || r.attrs.len != 7 || !isnil(r.meta) || !isnil(r.table) {
		return ''
	}
	mut vals := [7]string{}
	mut seen := 0
	for a in r.attrs {
		i := audit_core.index(a.name)
		if i < 0 || seen & (1 << i) != 0 {
			return ''
		}
		seen |= 1 << i
		vals[i] = audit_fast_plain(a) or { return '' }
	}
	action, actor, authority, subject, at := vals[1], vals[2], vals[3], vals[4], vals[6]
	// the memo (https://github.com/cx-home/cx-core-code/issues/474): the record's six core
	// values are those of the last record this pass accepted, against the same registry
	reg_id := audit_shape_reg_id(reg, has_reg)
	memo := unsafe { &AuditShapeMemo(C.atomic_load_ptr(voidptr(&g_audit_shape_memo))) }
	known := memo != unsafe { nil } && memo.has_reg == has_reg && memo.reg_id == reg_id
		&& (!has_reg || (reg_id != unsafe { nil } && memo.reg_len == reg.map_len()))
		&& audit_shape_same(vals[0], memo.mod) && audit_shape_same(action, memo.action)
		&& audit_shape_same(actor, memo.actor) && audit_shape_same(authority, memo.authority)
		&& audit_shape_same(subject, memo.subject) && audit_shape_same(vals[5], memo.decision)
	if !known {
		if g_audit_shape_probe {
			g_audit_shape_core_tests++
		}
		d := vals[5]
		if d.trim_left(':') !in audit_fast_decisions || d.starts_with('::') {
			return ''
		}
		if !(actor.starts_with('principal:') || actor.starts_with('service:')
			|| actor.starts_with('agent:')) {
			return ''
		}
		if !(audit_fast_clean(actor) && audit_fast_clean(authority) && audit_fast_clean(subject)
			&& audit_fast_clean(action)) {
			return ''
		}
		if actor.len + authority.len + subject.len + action.len > 256
			&& (actor.len > 1024 || authority.len > 1024 || subject.len > 1024 || action.len > 256) {
			return ''
		}
	}
	if !audit_fast_has_offset(at) {
		return ''
	}
	if r.items.len != 1 || !r.items[0].is_element() {
		return ''
	}
	det := r.items[0].element()
	if det.name != 'detail' || det.items.len != 1 || !det.items[0].is_element() {
		return ''
	}
	k := det.items[0].element()
	if k.name == 'audit' {
		return ''
	}
	mut w := AuditFastWalk{}
	if !audit_fast_walk(k, true, mut w, 1) || w.depth > 16 {
		return ''
	}
	// the canonical text's bytes: an upper bound from the walk first; the text
	// is rendered only when the bound passes 65,536 (cx-platform-store#206: the
	// render was most of the native pass's ~25 K instructions an emit)
	if audit_fast_canon_bound(k, 1) > 65536 && code.render_canonical(det.items[0]).len > 65536 {
		return ''
	}
	if has_reg {
		// the registry and the time tests (a--fast-valid's two cx tests)
		if !audit_fast_rfc3339(at) {
			return ''
		}
		if !known || !audit_shape_same(k.name, memo.kname) {
			row := reg.map_get(vals[0]) or { return '' }
			if !row.is_string() || !audit_shape_word(row.string_value(), k.name) {
				return ''
			}
		}
	}
	if !known || !audit_shape_same(k.name, memo.kname) {
		// a record off the memo takes it only when there is none, or when it is the
		// second accepted record in a row with these values (the miss key, no allocation)
		if memo != unsafe { nil } {
			key := audit_shape_key(vals[0], action, actor, authority, subject, vals[5], k.name,
				reg_id, has_reg)
			if C.atomic_load_u64(voidptr(&g_audit_shape_miss_key)) != key {
				C.atomic_store_u64(voidptr(&g_audit_shape_miss_key), key)
				return k.name
			}
		}
		m := &AuditShapeMemo{
			mod:       vals[0]
			action:    action
			actor:     actor
			authority: authority
			subject:   subject
			decision:  vals[5]
			kname:     k.name
			has_reg:   has_reg
			reg:       reg
			reg_id:    reg_id
			reg_len:   if reg_id != unsafe { nil } { reg.map_len() } else { 0 }
		}
		C.atomic_store_ptr(voidptr(&g_audit_shape_memo), voidptr(m))
		if g_audit_shape_probe {
			g_audit_shape_memo_publishes++
		}
	}
	return k.name
}

fn C.atomic_load_u64(voidptr) u64
fn C.atomic_store_u64(voidptr, u64)

// audit_shape_key — a 64-bit key of the values a memo holds (wyhash, no allocation); equal
// keys only decide whether a memo is published, never whether a record is accepted
fn audit_shape_key(mod string, action string, actor string, authority string, subject string, decision string, kname string, reg_id voidptr, has_reg bool) u64 {
	mut h := wyh.sum64_string(mod, u64(reg_id) ^ (if has_reg { u64(1) } else { u64(0) }))
	h = wyh.sum64_string(action, h)
	h = wyh.sum64_string(actor, h)
	h = wyh.sum64_string(authority, h)
	h = wyh.sum64_string(subject, h)
	h = wyh.sum64_string(decision, h)
	return wyh.sum64_string(kname, h)
}

// AuditShapeMemo — the last record audit_fast_shape_name accepted: its six core values
// (module, action, actor, authority, subject, decision, as `$string` reads them), its
// detail's name and the registry it was read against. Never written after it is made:
// a newer record replaces the pointer (g_audit_shape_memo, an atomic load and store), so
// a [par] thread reads one whole memo or the one before it. `reg` holds the registry map
// alive, so its payload's address (reg_id) names that map and no later one.
@[heap]
struct AuditShapeMemo {
	mod       string
	action    string
	actor     string
	authority string
	subject   string
	decision  string
	kname     string
	has_reg   bool
	reg       cx.Node
	reg_id    voidptr
	reg_len   int
}

__global (
	g_audit_shape_memo voidptr
)

// audit_shape_reg_id — the registry map's payload address, or nil when the record's
// registry word is never memoized (no registry, not a map, or a logged map, whose entries
// can move under one payload: cx-core-code#411)
fn audit_shape_reg_id(reg cx.Node, has_reg bool) voidptr {
	if !has_reg || !reg.is_map_node() {
		return unsafe { nil }
	}
	if reg.map_is_shaped() {
		return voidptr(reg.shaped_map())
	}
	if cx.map_is_logged(reg) {
		return unsafe { nil }
	}
	return voidptr(reg.map_raw())
}

@[inline]
fn audit_shape_same(a string, b string) bool {
	return a.len == b.len && (a.str == b.str || unsafe { C.memcmp(a.str, b.str, a.len) } == 0)
}

// audit_shape_word — `row` contains ` name ` (the registry's padded words), with no string built
fn audit_shape_word(row string, name string) bool {
	n := name.len
	if row.len < n + 2 {
		return false
	}
	for i := 0; i + n + 2 <= row.len; i++ {
		if row[i] == ` ` && row[i + n + 1] == ` `
			&& unsafe { C.memcmp(row.str + i + 1, name.str, n) } == 0 {
			return true
		}
	}
	return false
}

// audit_emit_bound_fast — `[$audit-emit-bound $record]`, emit's bound path in one
// call for the plain case (https://github.com/cx-home/cx-platform-connector/issues/55):
// a binding whose journal is held, a record that passed a--refuse with a plain
// actor and authority, and no opts. It makes the same append a--emit-bound makes
// (the journal's [journal] element, attribution {actor authority stream}, no ts
// opts, checked), marks the binding emitted and answers the same
// [audit-receipt bound=true stream tenant seq hash at]. A refused append answers
// the append's own [err]. Anything else answers null and emit takes a--emit-bound
// unchanged (no binding, a released handle, an opt, an attribution value that is
// not a plain string or atom). The cx path read the binding's head-seq on every
// emit and built three elements and a map around the append; ~56 K instructions
// of an emit on box-p (conn-b2, 12-14).
//
// The three-argument form `[$audit-emit-bound $record $opts $padded]`
// (https://github.com/cx-home/cx-platform-store/issues/213 piece D) is the first
// call of `emit`: it makes a--refuse's one pass itself (audit_fast_shape with the
// registry's padded rows, a--details-padded) and answers null for a record that
// pass does not accept, for any opt, and with CX_STORE_213_D=0, so emit's cx body
// runs only then — a refused record gets a--check's finding there, as before. The
// body cost ~33 K instructions an emit on mem:// (ps213-p4a, 12-17): a--refuse's
// frame, the record handed to two calls, and the ?match / map-size glue between them.
//
// THE NULL CONTRACT (https://github.com/cx-home/cx-core-code/issues/474): an answer of null
// means this call did nothing and wrote nothing, for any arguments. Every null return below
// comes before audit_privileged_append_x; after the append it answers the receipt, the
// append's own [err], or the append's answer as it stands. The name is in
// ring2_first_register on this contract: the core calls it ahead of emit's frame and, on a
// null, runs emit's body, which calls it again and appends at most once.
fn audit_emit_bound_fast(args []cx.Node) cx.Node {
	if args.len == 3 {
		if !g_audit_213_d || !args[1].is_map_node() || args[1].map_len() != 0
			|| !args[2].is_map_node() {
			return cx.mk_null()
		}
		if audit_fast_shape_name(args[0], args[2], true) == '' {
			return cx.mk_null()
		}
	} else if args.len != 1 {
		return cx.mk_null()
	}
	if !args[0].is_element() {
		return cx.mk_null()
	}
	r := args[0].element()
	mut actor := ?string(none)
	mut authority := ?string(none)
	mut at := ?string(none)
	for a in r.attrs {
		match a.name {
			'actor' { actor = audit_fast_plain(a) }
			'authority' { authority = audit_fast_plain(a) }
			'at' { at = audit_fast_plain(a) }
			else {}
		}
	}
	ac := actor or { return cx.mk_null() }
	au := authority or { return cx.mk_null() }
	at_s := at or { return cx.mk_null() }
	mut l := unsafe { g_audit_binding_lock }
	l.@lock()
	st := audit_binding_state()
	bound := st.bound
	handle := st.handle
	tenant := st.tenant
	stream := st.stream
	l.unlock()
	if !bound {
		return cx.mk_null()
	}
	journal_lookup(handle) or { return cx.mk_null() }
	// the append reads the handle alone: not the head, tenant and algo jrn_handle_element
	// writes beside it (cx-platform-store#213)
	jel := cx.mk_element(cx.Element{
		name:  'journal'
		attrs: [cx.Attribute{
			name:  'handle'
			value: cx.sv_of(i64(handle))
		}]
	})
	attribution := cx.mk_map([cx.mk_entry('actor', cx.mk_string(ac)),
		cx.mk_entry('authority', cx.mk_string(au)), cx.mk_entry('stream', cx.mk_string(stream))])
	res := audit_privileged_append_x([jel, args[0], attribution, cx.mk_empty_map(),
		cx.mk_bool(true)], true)
	if !res.is_element() || res.element().name == 'err' {
		return res
	}
	re := res.element()
	mut seq := cx.ScalarValue{}
	mut has_seq := false
	mut hash := ''
	for a in re.attrs {
		if a.name == 'seq' {
			seq = a.value
			has_seq = true
		} else if a.name == 'hash' {
			hash = cx.scalar_value_str_public(a.value)
		}
	}
	if !has_seq {
		// the append was made: never null here (emit's body would append the record again)
		return res
	}
	audit_mark_emitted()
	return cx.mk_element(cx.Element{
		name:  'audit-receipt'
		attrs: [
			cx.Attribute{
				name:  'bound'
				value: cx.sv_bool(true)
			},
			audit_attr('stream', stream),
			audit_attr('tenant', tenant),
			cx.Attribute{
				name:  'seq'
				value: seq
			},
			audit_attr('hash', hash),
			audit_attr('at', at_s),
		]
	})
}
