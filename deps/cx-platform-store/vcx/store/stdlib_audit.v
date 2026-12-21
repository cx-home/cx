@[has_globals]
module store

import cx
import os
import sync
import code {
	decode_datetime,
	effects_trace_note,
	time_datetime_node,
}

// stdlib_audit.v — the native half of `cx-platform/audit`, the audit sink
// (spec/03-approved/platform/audit.md; RULED: 1422-a, 1422-b).
//
// The module's LOGIC is CX: `stdlib/audit.cx` holds the record shape, the
// closed core, the closed decision five, the §11 registry, the §7 bounds, the
// eight attack classes, the filter fold, the order, the windowing, the
// summary, the verification finding and the export — all of it over shipped
// primitives (`journal-*`, `str-*`, `time-*`, `format-canonical`), the
// `cx-platform/flow` posture of a thin module that adds no engine.
//
// FOUR things a CX body cannot do are here, and nothing else:
//
//   1. the PROCESS BINDING (§2.6) — one sink per process, installed at boot.
//      A binding is mutable process-scoped state with a lifetime longer than
//      any one evaluation, which CX has no expression for.
//   2. the PRIVILEGED APPEND (§2.5, RULED: 1422-b) — `cx:audit` is a
//      reserved journal stream: a direct `[$journal:append]` to it refuses
//      `CXER4623`, exactly as `cx:erasure` refuses `CXER4622`. `emit`
//      reaches the stream the way `erase-subject` reaches `cx:erasure` —
//      through `jrn_append_privileged`, the privilege carried by the CALL
//      (store#4) — never a flag on the shared handle — which only a module
//      caller can reach.
//   3. the UNBOUND FALLBACK LINE (§2.7) — the effects-trace witness channel
//      under the `audit:` prefix (RULED: 1085-c). The channel is the
//      evaluator's, not a value.
//   4. the `[audit-sink]` handle's live head — read through journal's own
//      per-stream head so a binding value never caches a stale position.
//
// Every refusal code raised here is `audit.md` §8's, EXCEPT the ones that are
// journal's: a closed handle stays `CXER4612` and a capability denial stays
// `CXER0271`, propagated verbatim (§8 "reused, never re-coded").

const audit_err_unbound = 'cx-err:CXER6202' // E_AUDIT_UNBOUND
const audit_err_sink_invalid = 'cx-err:CXER6204' // E_AUDIT_SINK_INVALID

// audit_default_stream is the reserved sink stream of §2.5 and the one name
// `journal` reserves (journal.md §2.11). A deployment may bind another
// `cx:`-prefixed stream (§5.1); journal reserves only this one, which is why
// `audit`'s reads still report `[foreign]` rows on an alternate stream.
const audit_default_stream = 'cx:audit'

// AuditBinding — the process's one audit binding (§1.2 invariant 2).
// `emitted` is what makes the re-bind rule enforceable: re-pointing the sink
// before any record exists is a deployment still configuring itself; after
// one exists it would split the record across two orders.
struct AuditBinding {
mut:
	bound   bool
	handle  int
	tenant  string
	stream  string
	url     string
	emitted bool
	// cx-platform-store#89: the bound handle as its close left it. A close
	// releases the handle from the journal registry (cx-platform-store#87),
	// and the binding still names it until `unbind` (§5.1: unbind "does NOT
	// close the journal", and a close does not unbind) — so a read over it
	// reaches the journal and answers CXER4612 verbatim (§5.4, §8), never
	// CXER6202. One element and one int, not the journal's state.
	released_handle int
	released_head   int
	released_elem   cx.Node
}

__global (
	g_audit_binding voidptr
	// https://github.com/cx-home/cx-platform-store/issues/213 piece D: `$audit-emit-bound`'s
	// three-argument form makes emit's shape check (audit_fast_shape.v); CX_STORE_213_D=0
	// answers null there, so every emit takes the cx body as before the piece
	g_audit_213_d = bool(os.getenv('CX_STORE_213_D') != '0')
)

// g_audit_binding_lock guards the one binding — `bind` at boot and `emit`
// from a serving thread are concurrent in exactly the deployments this
// module exists for.
const g_audit_binding_lock = &sync.Mutex(sync.new_mutex())

fn audit_binding_state() &AuditBinding {
	if g_audit_binding == unsafe { nil } {
		b := &AuditBinding{}
		g_audit_binding = voidptr(b)
	}
	return unsafe { &AuditBinding(g_audit_binding) }
}

// ── value helpers (journal's, reused rather than re-written) ──────────────

fn audit_err(errcode string, message string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'err'
		attrs: [
			cx.Attribute{
				name:  'code'
				value: cx.sv_of(errcode)
			},
			cx.Attribute{
				name:  'message'
				value: cx.sv_of(message)
			},
		]
	})
}

fn audit_attr(name string, value string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

fn audit_attr_int(name string, value i64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(value)
	}
}

// ── the binding ───────────────────────────────────────────────────────────

// audit_bind_install is `bind`'s handle half (§2.6): everything that needs
// the journal's own state — open/closed, read-only, tenant — plus the
// invariant-2 re-bind rule. The `[audit-sink]` VALUE is built in CX from what
// this returns, so the shape lives with the rest of the module.
fn audit_bind_install(args []cx.Node) cx.Node {
	if args.len < 3 {
		return audit_err(audit_err_sink_invalid, 'E_AUDIT_SINK_INVALID: bind expects (journal, tenant, stream)')
	}
	j, errn, ok := jrn_get_open(args[0])
	if !ok {
		// A closed journal is CXER4612 VERBATIM (audit.md §8, §5.1).
		return errn
	}
	id := jrn_handle_of(args[0]) or {
		return audit_err(audit_err_sink_invalid, 'E_AUDIT_SINK_INVALID: bind expects an open [journal] handle, never a URL (audit.md §2.6, RULED: 1395-a)')
	}
	if j.read_only {
		return audit_err(audit_err_sink_invalid, 'E_AUDIT_SINK_INVALID: the journal is read-only — a sink that cannot append is refused at BOOT, not at the first record (audit.md §5.1)')
	}
	mut tenant := jrn_arg_str(args[1]) or { '' }
	if tenant == '' {
		tenant = j.tenant
	}
	if tenant != j.tenant {
		return audit_err(audit_err_sink_invalid, 'E_AUDIT_SINK_INVALID: opts.tenant `${tenant}` disagrees with the journal handle\'s tenant `${j.tenant}` — a sink pointed at the wrong tenant\'s chain is a cross-tenant leak every subsequent read would repeat (audit.md §3.6)')
	}
	mut stream := jrn_arg_str(args[2]) or { '' }
	if stream == '' {
		stream = audit_default_stream
	}
	if !stream.starts_with('cx:') {
		return audit_err(audit_err_sink_invalid, 'E_AUDIT_SINK_INVALID: stream `${stream}` is not reserved — an audit sink on an ordinary aggregate would contend with a module\'s own appends (audit.md §5.1)')
	}
	mut l := unsafe { g_audit_binding_lock }
	l.@lock()
	mut st := audit_binding_state()
	if st.bound && st.emitted && (st.handle != id || st.stream != stream) {
		l.unlock()
		return audit_err(audit_err_sink_invalid, 'E_AUDIT_SINK_INVALID: the sink is already bound and a record has been emitted — a record split across two sinks is a record with two orders, and two orders over one estate is no order (audit.md §1.2 invariant 2)')
	}
	if !st.bound || st.handle != id {
		st.emitted = false
	}
	st.bound = true
	st.handle = id
	st.tenant = tenant
	st.stream = stream
	st.url = jrn_store_url(j.store_id)
	st.released_handle = 0
	st.released_elem = cx.mk_null()
	l.unlock()
	return audit_binding_value()
}

// audit_binding_value answers the installed binding, or the ABSENCE channel
// when there is none (§1.2 invariant 7 — never null). The `[journal]` handle
// rides as a child so every read verb in `stdlib/audit.cx` reaches the
// journal through its own public primitives.
// audit_unbound_answer is the one `[]` an unbound `$audit-binding` answers: a
// read allocates nothing (https://github.com/cx-home/cx-core-code/issues/451)
const audit_unbound_answer = jrn_empty()

fn audit_binding_value() cx.Node {
	mut l := unsafe { g_audit_binding_lock }
	l.@lock()
	st := audit_binding_state()
	bound := st.bound
	handle := st.handle
	tenant := st.tenant
	stream := st.stream
	url := st.url
	released := st.released_handle == handle
	released_head := st.released_head
	released_elem := st.released_elem
	l.unlock()
	if !bound {
		return audit_unbound_answer
	}
	mut head := 0
	mut jel := cx.mk_null()
	if held := journal_lookup(handle) {
		mut j := held
		head = audit_head_of(mut j, stream)
		jel = jrn_handle_element(handle, j)
	} else {
		if !released {
			return jrn_empty()
		}
		// a close released the bound handle: the binding stands, and its
		// [journal] child answers CXER4612 to every verb that reaches it
		head = released_head
		jel = released_elem
	}
	return cx.mk_element(cx.Element{
		name:  'audit-binding'
		attrs: [
			audit_attr('tenant', tenant),
			audit_attr('stream', stream),
			audit_attr('journal', url),
			audit_attr_int('head-seq', i64(head)),
		]
		items: [jel]
	})
}

// audit_head_of — the bound stream's head on an open (or still-held) handle
fn audit_head_of(mut j Journal, stream string) int {
	if stream == '' || jrn_is_default(stream) {
		return j.head_seq
	}
	jrn_refresh_head(mut j, stream)
	if sst := jrn_named_get(j, stream) {
		return sst.head_seq
	}
	return 0
}

// audit_note_close is jrn_close's call (cx-platform-store#89), made before
// the close releases `id` from the journal registry: when `id` is the bound
// handle, the binding keeps the handle as the close leaves it — `head` read
// while the store was still open, `elem` the closed [journal] handle — so
// the binding answers what it answered before the registry let handles go.
fn audit_note_close(id int, head int, elem cx.Node) {
	mut l := unsafe { g_audit_binding_lock }
	l.@lock()
	mut st := audit_binding_state()
	if st.bound && st.handle == id {
		st.released_handle = id
		st.released_head = head
		st.released_elem = elem
	}
	l.unlock()
}

// audit_bound_stream — the bound stream when `id` is the bound handle
fn audit_bound_stream(id int) ?string {
	mut l := unsafe { g_audit_binding_lock }
	l.@lock()
	st := audit_binding_state()
	if st.bound && st.handle == id {
		s := st.stream
		l.unlock()
		return s
	}
	l.unlock()
	return none
}

// audit_bind_release drops the binding (§5.1 `unbind`) and does NOT close the
// journal — the handle is the caller's.
fn audit_bind_release() cx.Node {
	mut l := unsafe { g_audit_binding_lock }
	mut st := audit_binding_state()
	l.@lock()
	st.bound = false
	st.handle = 0
	st.tenant = ''
	st.stream = ''
	st.url = ''
	st.emitted = false
	st.released_handle = 0
	st.released_head = 0
	st.released_elem = cx.mk_null()
	l.unlock()
	// DESIGN-161 S1: the window's kept records go with the binding
	audit_keep_drop_all()
	return cx.mk_null()
}

// audit_mark_emitted records that the sink has carried a record, which is
// what arms the §1.2 invariant-2 re-bind refusal.
fn audit_mark_emitted() cx.Node {
	mut l := unsafe { g_audit_binding_lock }
	mut st := audit_binding_state()
	l.@lock()
	st.emitted = true
	l.unlock()
	return cx.mk_null()
}

// ── the privileged append ─────────────────────────────────────────────────

// audit_privileged_append is `emit`'s append (§2.5, RULED: 1422-b). It is the
// ONLY path onto a reserved audit stream: a direct `[$journal:append]` there
// refuses `CXER4623` (journal.md §2.11), the same posture `cx:erasure` has
// carried since stream 20, and for the same reason — a hand-authored row on
// the sink would forge the evidence basis permanently, because entries are
// immutable.
//
// The record's own validation is NOT here: `stdlib/audit.cx` has already
// refused a malformed core, an unknown decision, an unregistered module, a
// smuggled erasure declaration and every §7 bound BEFORE this is reached, so
// a refused record costs one refusal and the chain head does not move (§2.3).
fn audit_privileged_append(args []cx.Node) cx.Node {
	return audit_privileged_append_x(args, false)
}

// audit_privileged_append_x — `bare`: the answer's attributes are all the caller reads
fn audit_privileged_append_x(args []cx.Node, bare bool) cx.Node {
	if args.len < 3 {
		return audit_err(audit_err_unbound, 'E_AUDIT_UNBOUND: emit expects (journal, record, attribution)')
	}
	_, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	// A 4th argument is journal's own ts opts (`opts.now`, audit.md §5.2 — the
	// TRANSACTION clock a deterministic fixture pins; the record's own `at` is
	// never synthesized here, §6.1).
	// The list is handed on as it stands, less the 5th: a copy of it cost an emit two
	// allocations (cx-platform-store#213).
	res := jrn_append_privileged_x(if args.len > 4 { args[..4] } else { args }, bare) or {
		return audit_err(audit_err_unbound, 'E_AUDIT_UNBOUND: the audit append did not answer')
	}
	// a 5th argument `true` is emit's: the record passed a--refuse a moment
	// before, so its seq is a record to every read this process makes (#161)
	if args.len > 4 && args[4].is_bool() && args[4].bool_value() {
		if id := jrn_handle_of(args[0]) {
			audit_mark_appended(id, res)
		}
	}
	return res
}

// ── the unbound fallback channel ──────────────────────────────────────────

// audit_trace writes ONE line to the effects-trace witness channel under the
// `audit:` prefix (§2.7, RULED: 1085-c). The prefix is deliberately not a
// capability name, so a fallback line can never be read as a charge against
// the capability mirror `check-effect-alignment` folds over.
//
// This is the same call `smtp`'s and `imap`'s three shipped opt-out sites
// make, which is what keeps their lines byte-identical when they become
// `audit:emit` calls (§11, graded by `audit-105 … 108`).
fn audit_trace(args []cx.Node) cx.Node {
	if args.len < 1 {
		return cx.mk_null()
	}
	line := jrn_arg_str(args[0]) or { '' }
	if line != '' {
		effects_trace_note('audit', line)
	}
	return cx.mk_null()
}

// ── the verdict memo and the native window (cx-platform-store#161) ────────
//
// A query used to validate every stored record again on every read
// (`a--project` ran the full `a--check` on each entry) and to fold, order and
// window the records in the script. Design store#161 §5: one fold, in two
// forms that must agree. `fold-records` in stdlib/audit.cx stays the pure
// core and the oracle; the BOUND query runs the same fold here, over entries
// whose verdict the process already knows, and only the window crosses into
// the script.
//
// A verdict is process state, never part of the entry, the frame or the lane:
// for each journal handle and stream, the seq up to which every entry has a
// verdict, and the entries at or below it that are not records. `emit`
// marks its own seq a record (it ran `a--refuse` a moment before the append);
// an entry this process did not write comes back from `audit-unchecked` and
// the script validates it exactly as before (`a--check`), once, through
// `audit-verdict`. The foreign rule of §2.5 does not change.

// verdict kinds, the three outcomes of `a--project`
const audit_v_record = u8(1) // an [audit] payload that passes a--check
const audit_v_foreign = u8(2) // a payload that is not a record: a [foreign] row on the sink
const audit_v_none = u8(3) // no payload (or no entry at the seq): no row

@[heap]
struct AuditStreamVerdicts {
mut:
	upto  int        // every seq at or below has a verdict
	above map[int]u8 // verdicts above upto, waiting for the gap below them
	not   map[int]u8 // seqs at or below upto that are not records
}

@[heap]
struct AuditVerdicts {
mut:
	streams map[string]&AuditStreamVerdicts // key: '<handle>\n<stream>'
}

__global (
	g_audit_verdicts voidptr
)

const g_audit_verdicts_lock = &sync.Mutex(sync.new_mutex())

// audit_verdicts_state — call under g_audit_verdicts_lock
fn audit_verdicts_state() &AuditVerdicts {
	if g_audit_verdicts == unsafe { nil } {
		v := &AuditVerdicts{}
		g_audit_verdicts = voidptr(v)
	}
	return unsafe { &AuditVerdicts(g_audit_verdicts) }
}

fn audit_vkey(id int, stream string) string {
	return '${id}\n${stream}'
}

// audit_vstream — the stream's verdicts, made on first use; call under the lock.
// A handle the registry let go (journal ids are never reused) drops its rows
// the next time a new key is made, so the memo never outgrows the open handles.
fn audit_vstream(id int, stream string) &AuditStreamVerdicts {
	mut st := audit_verdicts_state()
	k := audit_vkey(id, stream)
	if v := st.streams[k] {
		return v
	}
	if st.streams.len >= 16 {
		mut gone := []string{}
		for key, _ in st.streams {
			hid := key.all_before('\n').int()
			if _ := journal_lookup(hid) {
				continue
			}
			gone << key
		}
		for key in gone {
			st.streams.delete(key)
		}
	}
	v := &AuditStreamVerdicts{}
	st.streams[k] = v
	return v
}

// audit_vset records one verdict; call under the lock
fn audit_vset(mut v AuditStreamVerdicts, seq int, kind u8) {
	if seq <= v.upto {
		return
	}
	v.above[seq] = kind
	for {
		k := v.above[v.upto + 1] or { break }
		v.above.delete(v.upto + 1)
		v.upto++
		if k != audit_v_record {
			v.not[v.upto] = k
		}
	}
}

// audit_vget — 0 when the process has no verdict for seq; call under the lock
fn audit_vget(v &AuditStreamVerdicts, seq int) u8 {
	if seq <= v.upto {
		return v.not[seq] or { audit_v_record }
	}
	return v.above[seq] or { u8(0) }
}

// audit_mark_appended — `emit`'s own append is a record: it passed a--refuse
// before the append was made, and the entry holds exactly that payload
fn audit_mark_appended(id int, res cx.Node) {
	if !res.is_element() || res.element().name == 'err' {
		return
	}
	stream := audit_bound_stream(id) or { return }
	mut seq := 0
	for a in res.element().attrs {
		if a.name == 'seq' {
			seq = cx.scalar_value_str_public(a.value).int()
		}
	}
	if seq < 1 {
		return
	}
	mut l := unsafe { g_audit_verdicts_lock }
	l.@lock()
	mut v := audit_vstream(id, stream)
	audit_vset(mut v, seq, audit_v_record)
	l.unlock()
}

// audit_read_stream — one stream's entries through journal's OWN read, the
// call a--entries-of makes: `since 1`, or `slice 1 at-seq` for a pinned read.
// Every refusal (closed, gapless floor, group / remote) is journal's, verbatim.
fn audit_read_stream(jn cx.Node, stream string, atseq int) cx.Node {
	r := if atseq > 0 {
		journal_stdlib_builtin('journal-slice', [jn, cx.mk_int(1),
			cx.mk_int(atseq), cx.mk_string(stream)]) or { jrn_empty() }
	} else {
		journal_stdlib_builtin('journal-since', [jn, cx.mk_int(1),
			cx.mk_string(stream)]) or { jrn_empty() }
	}
	return r
}

fn audit_is_err(n cx.Node) bool {
	return n.is_element() && n.element().name == 'err'
}

fn audit_entries(r cx.Node) []cx.Node {
	if r.is_element() && r.element().name == code.seq_marker_name {
		return r.element().items
	}
	if r.is_element() && r.element().name == 'entry' {
		return [r]
	}
	return []cx.Node{}
}

fn audit_entry_seq(e cx.Node) int {
	if !e.is_element() {
		return 0
	}
	for a in e.element().attrs {
		if a.name == 'seq' {
			return cx.scalar_value_str_public(a.value).int()
		}
	}
	return 0
}

// audit_strings — a sequence of stream names (an argument), as strings
fn audit_strings(n cx.Node) []string {
	mut out := []string{}
	if n.is_element() && n.element().name == code.seq_marker_name {
		for it in n.element().items {
			if it.is_scalar_node() {
				out << cx.scalar_value_str_public(it.scalar_value())
			}
		}
	} else if n.is_array_node() {
		for it in n.array_items() {
			if it.is_scalar_node() {
				out << cx.scalar_value_str_public(it.scalar_value())
			}
		}
	} else if n.is_scalar_node() {
		out << cx.scalar_value_str_public(n.scalar_value())
	}
	return out
}

fn audit_int_arg(n cx.Node) int {
	if n.is_int() {
		return int(n.int_value())
	}
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_value()).int()
	}
	return 0
}

// audit_unchecked — `[$audit-unchecked $j $streams $at-seq]`: the entries of
// the selected streams this process has no verdict for, each as
// [audit-unchecked stream= seq= <entry>], for the script to validate once.
// A stream whose every seq up to its head has a verdict is not read at all
// (the warm query). A seq inside the range that the read did not answer
// (below a pruned floor) has no row in any read, and is recorded as such.
fn audit_unchecked(args []cx.Node) cx.Node {
	if args.len < 2 {
		return audit_err(audit_err_unbound,
			'E_AUDIT_UNBOUND: audit-unchecked expects (journal, streams, at-seq)')
	}
	id := jrn_handle_of(args[0]) or { return jrn_empty() }
	mut jj, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	atseq := if args.len > 2 { audit_int_arg(args[2]) } else { 0 }
	mut out := []cx.Node{}
	for s in audit_strings(args[1]) {
		mut head := audit_head_of(mut jj, s)
		if atseq > 0 && atseq < head {
			head = atseq
		}
		mut l := unsafe { g_audit_verdicts_lock }
		l.@lock()
		upto := audit_vstream(id, s).upto
		l.unlock()
		if upto >= head {
			continue
		}
		r := audit_read_stream(args[0], s, atseq)
		if audit_is_err(r) {
			return r
		}
		mut seen := map[int]bool{}
		mut fresh := []cx.Node{}
		l.@lock()
		mut v := audit_vstream(id, s)
		for e in audit_entries(r) {
			seq := audit_entry_seq(e)
			seen[seq] = true
			if audit_vget(v, seq) == 0 {
				fresh << cx.mk_element(cx.Element{
					name:  'audit-unchecked'
					attrs: [audit_attr('stream', s), audit_attr_int('seq', i64(seq))]
					items: [e]
				})
			}
		}
		for q := v.upto + 1; q <= head; q++ {
			if q !in seen && audit_vget(v, q) == 0 {
				audit_vset(mut v, q, audit_v_none)
			}
		}
		l.unlock()
		out << fresh
	}
	return jrn_seq(out)
}

// audit_verdict — `[$audit-verdict $j $rows]`, rows of [v stream= seq= k=]
// (k: 1 a record, 2 not a record, 3 no payload) — the script's a--check
// verdicts on what audit-unchecked answered
fn audit_verdict(args []cx.Node) cx.Node {
	if args.len < 2 {
		return cx.mk_null()
	}
	id := jrn_handle_of(args[0]) or { return cx.mk_null() }
	mut l := unsafe { g_audit_verdicts_lock }
	l.@lock()
	for row in audit_entries_any(args[1]) {
		if !row.is_element() {
			continue
		}
		mut s := ''
		mut seq := 0
		mut k := 0
		for a in row.element().attrs {
			match a.name {
				'stream' { s = cx.scalar_value_str_public(a.value) }
				'seq' { seq = cx.scalar_value_str_public(a.value).int() }
				'k' { k = cx.scalar_value_str_public(a.value).int() }
				else {}
			}
		}
		if seq < 1 || k < 1 || k > 3 {
			continue
		}
		mut v := audit_vstream(id, s)
		audit_vset(mut v, seq, u8(k))
	}
	l.unlock()
	return cx.mk_null()
}

fn audit_entries_any(n cx.Node) []cx.Node {
	if n.is_element() && n.element().name == code.seq_marker_name {
		return n.element().items
	}
	if n.is_array_node() {
		return n.array_items()
	}
	if n.is_element() {
		return [n]
	}
	return []cx.Node{}
}

// ── the filter, as a--matches reads it ──

// AuditFilterKey — one filter key's values as `a--in-filter-set` /
// `a--in-filter-syms` read them: `many` is a sequence of more than one value
// (any one matches); otherwise `one` is the value's string image
struct AuditFilterKey {
	present bool
	many    bool
	vals    []string
	one     string
}

// audit_scalar_img — `[$string v]` of a scalar: the value's image (an atom's
// name without its colon, as $string answers it)
fn audit_scalar_img(n cx.Node) ?string {
	if n.is_scalar_node() {
		return cx.scalar_value_str_public(n.scalar_value())
	}
	return none
}

// audit_filter_key — none when the value is a form the native fold does not
// read exactly (then the query takes the script's fold)
fn audit_filter_key(filter cx.Node, key string) ?AuditFilterKey {
	v := filter.map_get(key) or { return AuditFilterKey{} }
	mut items := []cx.Node{}
	if v.is_element() && v.element().name == code.seq_marker_name {
		items = v.element().items.clone()
	} else if v.is_array_node() {
		items = v.array_items().clone()
	} else {
		img := audit_scalar_img(v)?
		return AuditFilterKey{
			present: true
			one:     img
		}
	}
	mut imgs := []string{}
	for it in items {
		imgs << audit_scalar_img(it)?
	}
	if imgs.len == 0 {
		return none
	}
	if imgs.len == 1 {
		return AuditFilterKey{
			present: true
			one:     imgs[0]
		}
	}
	return AuditFilterKey{
		present: true
		many:    true
		vals:    imgs
	}
}

fn audit_sym(s string) string {
	return if s.starts_with(':') { s } else { ':' + s }
}

fn (k AuditFilterKey) has(actual string) bool {
	if !k.present {
		return true
	}
	if k.many {
		return actual in k.vals
	}
	return k.one == actual
}

fn (k AuditFilterKey) has_sym(actual string) bool {
	if !k.present {
		return true
	}
	if k.many {
		for x in k.vals {
			if audit_sym(x) == actual {
				return true
			}
		}
		return false
	}
	return audit_sym(k.one) == actual
}

struct AuditFilter {
	mods      AuditFilterKey
	action    AuditFilterKey
	actor     AuditFilterKey
	authority AuditFilterKey
	subject   AuditFilterKey
	decision  AuditFilterKey
	prefix    AuditFilterKey
	has_from  bool
	from_ms   i64
	has_to    bool
	to_ms     i64
}

// audit_at_ms — a--at-ms over a record's `at`, which a--check has parsed as
// RFC 3339 with an offset: the instant in ms, truncated toward zero as
// `time:to-unix-ms` truncates; 0 when it will not parse (as a--at-ms)
fn audit_at_ms(at string) i64 {
	dt := decode_datetime(time_datetime_node(at)) or { return 0 }
	secs := dt.instant_s()
	ms := secs * 1000 + dt.nanos / 1_000_000
	return if secs < 0 && dt.nanos % 1_000_000 != 0 { ms + 1 } else { ms }
}

// AuditRow — one kept record: its payload and its order key
struct AuditRow {
	key     string
	payload cx.Node
}

fn audit_pad(s string, n int) string {
	if s.len >= n {
		return s
	}
	return '0'.repeat(n - s.len) + s
}

const audit_core = ['module', 'action', 'actor', 'authority', 'subject', 'decision', 'at']

// audit_window — `[$audit-window $j $sink $streams $filter $offset $limit
// $head-set $tenant $at-seq $from-ms $to-ms $include-foreign]`: a--query-fold
// over entries whose verdicts the process holds — read each selected stream
// through journal's own read, keep the records the filter matches, order them
// by (at as an instant, stream, seq) exactly as a--order's key does, and
// answer the [audit-result] with the window's records (a--strip's shape) and
// the [foreign] rows. Two answers are not results: [audit-window-unknown] (an
// entry has no verdict yet: settle and ask again) and [audit-window-declined]
// (a value the native fold does not read exactly: the script's fold answers).
fn audit_window(args []cx.Node) cx.Node {
	if args.len < 12 {
		return audit_err(audit_err_unbound, 'E_AUDIT_UNBOUND: audit-window expects 12 arguments')
	}
	id := jrn_handle_of(args[0]) or { return audit_declined('handle') }
	_, errn, ok := jrn_get_open(args[0])
	if !ok {
		return errn
	}
	sink := jrn_arg_str(args[1]) or { return audit_declined('sink') }
	streams := audit_strings(args[2])
	fl := args[3]
	if !fl.is_map_node() {
		return audit_declined('filter')
	}
	f := AuditFilter{
		mods:      audit_filter_key(fl, 'module') or { return audit_declined('module') }
		action:    audit_filter_key(fl, 'action') or { return audit_declined('action') }
		actor:     audit_filter_key(fl, 'actor') or { return audit_declined('actor') }
		authority: audit_filter_key(fl, 'authority') or { return audit_declined('authority') }
		subject:   audit_filter_key(fl, 'subject') or { return audit_declined('subject') }
		decision:  audit_filter_key(fl, 'decision') or { return audit_declined('decision') }
		prefix:    audit_filter_key(fl, 'subject-prefix') or {
			return audit_declined('subject-prefix')
		}
		has_from:  audit_has_key(fl, 'from')
		from_ms:   i64(if args[9].is_int() { args[9].int_value() } else { 0 })
		has_to:    audit_has_key(fl, 'to')
		to_ms:     i64(if args[10].is_int() { args[10].int_value() } else { 0 })
	}
	if f.prefix.many {
		return audit_declined('subject-prefix')
	}
	offset := audit_int_arg(args[4])
	limit := audit_int_arg(args[5])
	headset := jrn_arg_str(args[6]) or { '' }
	tenant := jrn_arg_str(args[7]) or { '' }
	atseq := audit_int_arg(args[8])
	keepf := !(args[11].is_bool() && !args[11].bool_value())
	// read every selected stream first, then scan them under the kept
	// records' lock with the verdicts' (DESIGN-161 S1: a laned stream's
	// records are the handle's kept ones, built once a process; any other read
	// builds them for this query only)
	mut srcs := []AuditSrc{cap: streams.len}
	mut kl := unsafe { g_audit_keep_lock }
	t0 := if g_audit_keep_trace { gc_thread_allocated() } else { u64(0) }
	for s in streams {
		if plan := audit_lane_plan(args[0], s, atseq) {
			kl.@lock()
			ok_fill := audit_keep_fill(id, s, plan)
			kl.unlock()
			if ok_fill {
				srcs << AuditSrc{
					stream: s
					lane:   true
					plan:   plan
				}
				continue
			}
		}
		r := audit_read_stream(args[0], s, atseq)
		if audit_is_err(r) {
			return r
		}
		ents := audit_entries(r)
		mut recs := []AuditKept{cap: ents.len}
		mut memo := AuditAtMemo{}
		for e in ents {
			recs << audit_kept_of(audit_entry_seq(e), audit_payload(e), mut memo)
		}
		srcs << AuditSrc{
			stream: s
			recs:   recs
		}
	}
	kl.@lock()
	if g_audit_keep_trace {
		g_audit_keep_read = gc_thread_allocated() - t0
	}
	res := audit_window_scan(id, sink, srcs, &f, offset, limit, headset, tenant, keepf)
	audit_keep_cap(id)
	if g_audit_keep_trace {
		audit_keep_trace(id)
	}
	kl.unlock()
	return res
}

// audit_window_scan — the window over the read streams: keep the records the
// filter matches, order them by (at as an instant, stream, seq) exactly as
// a--order's key does, answer the window's kept answer nodes and the
// [foreign] rows. Call under g_audit_keep_lock (it reads the kept records and
// reuses the window's scratch).
fn audit_window_scan(id int, sink string, srcs []AuditSrc, f &AuditFilter, offset int, limit int, headset string, tenant string, keepf bool) cx.Node {
	mut hits := audit_keep_hits()
	unsafe {
		hits.len = 0
	}
	// records a cap let go (below a kept stream's floor) are built for this
	// query only; each block stays put while the hits point into it
	mut trans := [][]AuditKept{}
	mut foreign := []cx.Node{}
	mut l := unsafe { g_audit_verdicts_lock }
	l.@lock()
	for src in srcs {
		s := src.stream
		v := audit_vstream(id, s)
		mut blocks := 0
		if src.lane {
			if !audit_keep_fill(id, s, src.plan) {
				l.unlock()
				audit_keep_hits_clear(mut hits)
				return audit_declined('keep')
			}
			k := audit_keep_stream(id, s) or {
				l.unlock()
				audit_keep_hits_clear(mut hits)
				return audit_declined('keep')
			}
			floor := if k.segs.len > 0 { k.segs[0].first } else { k.next }
			if floor > src.plan.lo {
				tr := audit_keep_build(src.plan, s, src.plan.lo, floor - 1) or {
					l.unlock()
					audit_keep_hits_clear(mut hits)
					return audit_declined('keep')
				}
				trans << tr
				blocks = 1
			}
			for bi in 0 .. blocks + k.segs.len {
				recs := if bi < blocks { trans[trans.len - 1] } else { k.segs[bi - blocks].recs }
				for ri in 0 .. recs.len {
					r := unsafe { &recs[ri] }
					w := audit_window_take(v, r, s, sink, f, mut foreign, mut hits)
					if w != 0 {
						l.unlock()
						audit_keep_hits_clear(mut hits)
						return if w == 1 {
							cx.mk_element(cx.Element{
								name: 'audit-window-unknown'
							})
						} else {
							audit_declined('payload')
						}
					}
				}
			}
			continue
		}
		for ri in 0 .. src.recs.len {
			r := unsafe { &src.recs[ri] }
			w := audit_window_take(v, r, s, sink, f, mut foreign, mut hits)
			if w != 0 {
				l.unlock()
				audit_keep_hits_clear(mut hits)
				return if w == 1 {
					cx.mk_element(cx.Element{
						name: 'audit-window-unknown'
					})
				} else {
					audit_declined('payload')
				}
			}
		}
	}
	l.unlock()
	if g_audit_keep_trace {
		g_audit_keep_scan = gc_thread_allocated()
	}
	total := hits.len
	hits.sort_with_compare(audit_hit_cmp)
	start := if offset < 1 { 0 } else { offset }
	mut n := 0
	if limit > 0 && start < total {
		n = if start + limit < total { limit } else { total - start }
	}
	mut items := []cx.Node{cap: n + if keepf { foreign.len } else { 0 }}
	for i in start .. start + n {
		items << audit_kept_strip(id, hits[i])
	}
	audit_keep_hits_clear(mut hits)
	mut attrs := [audit_attr_int('total', i64(total)), audit_attr_int('offset', i64(offset)),
		audit_attr_int('limit', i64(limit))]
	if tenant != '' {
		attrs << audit_attr('tenant', tenant)
	}
	if headset != '' {
		attrs << audit_attr('at-head-set', headset)
	}
	if keepf {
		items << foreign
	} else {
		attrs << audit_attr_int('foreign-omitted', i64(foreign.len))
	}
	return cx.mk_element(cx.Element{
		name:  'audit-result'
		attrs: attrs
		items: items
	})
}

// audit_window_take — one record of a stream against its verdict and the
// filter: 0 = read on (kept as a hit, a [foreign] row or passed over), 1 = no
// verdict yet (the window answers [audit-window-unknown]), 2 = a record whose
// payload is not an [audit] element (declined). Call under the verdicts' lock.
@[inline]
fn audit_window_take(v &AuditStreamVerdicts, r &AuditKept, s string, sink string, f &AuditFilter, mut foreign []cx.Node, mut hits []AuditHit) int {
	k := audit_vget(v, r.seq)
	if k == 0 {
		return 1
	}
	if k == audit_v_none {
		return 0
	}
	if k == audit_v_foreign {
		if s == sink {
			foreign << audit_foreign_row(s, r.seq)
		}
		return 0
	}
	if !r.ok {
		return 2
	}
	if !f.keeps(r) {
		return 0
	}
	// the order the scan met them: a hit's number is its place in the scratch
	hits << AuditHit{
		r:      unsafe { r }
		stream: s
		idx:    hits.len + 1
	}
	return 0
}

// AuditFilter.keeps — a--matches over a kept record's images
fn (f &AuditFilter) keeps(r &AuditKept) bool {
	return f.mods.has(r.module) && f.action.has_sym(r.act) && f.actor.has(r.actor)
		&& f.authority.has(r.authority) && f.subject.has(r.subject)
		&& (!f.prefix.present || r.subject.starts_with(f.prefix.one))
		&& f.decision.has_sym(r.dec) && (!f.has_from || r.ms >= f.from_ms)
		&& (!f.has_to || r.ms < f.to_ms)
}

// ── DESIGN-161 S1: kept records (cx-platform-store#161) ────────────────────
//
// A warm `$audit:query` over 500 laned records allocated 526 KB: each record's
// payload decoded again, its seven field images, its order key and its
// stripped answer node rebuilt — garbage the collector's headroom kept as
// resident pages (row 3's RSS above Python's). Journal entries are append
// only, so a record decoded once in a process never goes stale: each one is
// kept beside its run for the journal handle (AuditKeepSeg: a run's records,
// dropped whole), and a later query, with any filter, scans the kept images
// and answers a new sequence over the kept answer nodes. A returned node
// cannot be changed by its caller (a value is immutable to the program:
// cx-core-data map_grow.v; the laned read already hands out the kept mem://
// event itself, journal_run_read.v jrun_payload_node_raw).
//
// The kept bytes are metered (gc_thread_allocated over a run's build: an upper
// bound, the decode's garbage counted with what stays) and capped a handle
// (CX_AUDIT_KEEP_CAP bytes, default 4 MiB; the oldest run is dropped whole,
// and a record below a stream's kept floor is built for its query only). A
// handle's records go at its close (jrn_close) and all of them at unbind.
// CX_AUDIT_KEEP_TRACE=1 writes one stderr line a window: the handle's kept
// bytes and records.

// AuditKept — one record as the window reads it: its seq, whether its payload
// is an [audit] element, the images the filter reads (the last value of a
// repeated name, as the scan read them; the action and decision as symbols),
// `at` as an instant, and the a--strip answer node
struct AuditKept {
	seq       int
	ok        bool
	module    string
	actor     string
	authority string
	subject   string
	act       string
	dec       string
	ms        i64
	// a record scanned from a node-less frame's text (audit_kept_scan) holds that text and
	// builds its strip on the first window that answers it (audit_kept_strip)
	text string
mut:
	strip cx.Node
	lazy  bool
}

// AuditAtMemo — the instant of the last `at` a build parsed (records written
// together share one: the old scan's per-query memo)
struct AuditAtMemo {
mut:
	at  string
	ms  i64
	has bool
}

fn (mut m AuditAtMemo) ms_of(at string) i64 {
	if m.has && m.at == at {
		return m.ms
	}
	m.at = at
	m.ms = audit_at_ms(at)
	m.has = true
	return m.ms
}

fn audit_kept_of(seq int, payload ?cx.Node, mut memo AuditAtMemo) AuditKept {
	p := payload or { return AuditKept{
		seq: seq
	} }
	if !p.is_element() || p.element().name != 'audit' {
		return AuditKept{
			seq: seq
		}
	}
	pe := p.element()
	mut vals := [7]string{}
	for a in pe.attrs {
		i := audit_core.index(a.name)
		if i >= 0 {
			vals[i] = cx.scalar_value_str_public(a.value)
		}
	}
	return AuditKept{
		seq:       seq
		ok:        true
		module:    vals[0]
		actor:     vals[2]
		authority: vals[3]
		subject:   vals[4]
		act:       audit_sym(vals[1])
		dec:       audit_sym(vals[5])
		ms:        memo.ms_of(vals[6])
		strip:     audit_strip(p)
	}
}

// AuditHit — a kept record the filter matched (the window's scratch)
struct AuditHit {
	r      &AuditKept = unsafe { nil }
	stream string
	idx    int
}

// audit_hit_cmp — a--order's key: (at as an instant, stream, seq), then the
// order the scan met them. The instant compares as the key's 20-digit padded
// image did: numerically when neither is negative, else by that image (an
// `at` before 1970, the only case that allocates)
fn audit_hit_cmp(a &AuditHit, b &AuditHit) int {
	if a.r.ms != b.r.ms {
		if a.r.ms >= 0 && b.r.ms >= 0 {
			return if a.r.ms < b.r.ms { -1 } else { 1 }
		}
		ka := audit_pad(a.r.ms.str(), 20)
		kb := audit_pad(b.r.ms.str(), 20)
		if ka != kb {
			return if ka < kb { -1 } else { 1 }
		}
	}
	if a.stream != b.stream {
		return if a.stream < b.stream { -1 } else { 1 }
	}
	if a.r.seq != b.r.seq {
		return if a.r.seq < b.r.seq { -1 } else { 1 }
	}
	return if a.idx < b.idx {
		-1
	} else if a.idx > b.idx {
		1
	} else {
		0
	}
}

// AuditKeepSeg — one run's kept records, from seq `first`
struct AuditKeepSeg {
	first int
	recs  []AuditKept
mut:
	bytes u64
}

// AuditKeepStream — a stream's kept runs (ascending, consecutive, ending at
// next - 1); records from the stream's first seq to segs[0].first - 1 were
// let go by the cap
@[heap]
struct AuditKeepStream {
mut:
	segs  []AuditKeepSeg
	next  int
	bytes u64
}

@[heap]
struct AuditKeepHandle {
mut:
	streams map[string]&AuditKeepStream
	bytes   u64
}

struct AuditKeep {
mut:
	handles map[int]&AuditKeepHandle
	hits    []AuditHit
	cap     u64
}

__global (
	g_audit_keep       voidptr
	g_audit_keep_trace bool
	// the trace's split of a window's allocation: the reads (lane plans,
	// fills, journal reads) and the answer (sort on, the result built)
	g_audit_keep_read  u64
	g_audit_keep_scan  u64
)

const g_audit_keep_lock = &sync.Mutex(sync.new_mutex())

const audit_keep_cap_default = u64(4 * 1024 * 1024)

// audit_keep_state — call under g_audit_keep_lock
fn audit_keep_state() &AuditKeep {
	if g_audit_keep == unsafe { nil } {
		mut cap := audit_keep_cap_default
		e := os.getenv('CX_AUDIT_KEEP_CAP')
		if e != '' {
			cap = e.u64()
		}
		g_audit_keep_trace = os.getenv('CX_AUDIT_KEEP_TRACE') == '1'
		k := &AuditKeep{
			cap:  cap
			hits: []AuditHit{cap: 256}
		}
		g_audit_keep = voidptr(k)
	}
	return unsafe { &AuditKeep(g_audit_keep) }
}

fn audit_keep_hits() []AuditHit {
	mut k := audit_keep_state()
	return k.hits
}

// audit_keep_hits_clear — the scratch keeps its block for the next window and
// no pointer into a record (a let-go record is not held by it)
fn audit_keep_hits_clear(mut hits []AuditHit) {
	mut k := audit_keep_state()
	if hits.len > 0 {
		unsafe {
			vmemset(hits.data, 0, hits.len * int(sizeof(AuditHit)))
			hits.len = 0
		}
	}
	k.hits = hits
}

fn audit_keep_stream(id int, stream string) ?&AuditKeepStream {
	k := audit_keep_state()
	h := k.handles[id] or { return none }
	return h.streams[stream] or { return none }
}

// AuditLanePlan — a laned stream's whole span, read from its run frames
struct AuditLanePlan {
	store_id int
	tenant   string
	lo       int
	hi       int
}

// AuditSrc — one selected stream: laned (its records are kept: plan) or read
// through the journal (recs, built for this query)
struct AuditSrc {
	stream string
	lane   bool
	plan   AuditLanePlan
	recs   []AuditKept
}

// audit_lane_plan — the span `journal-since 1` over a laned named stream
// answers, when its run frames hold it: none when the read is not this shape
// (a pinned at-seq, a group handle, a retained floor, an entry in the entry
// window, a refused head read) and the journal's own read answers it
// (cx-platform-store#161, pstore161-d)
fn audit_lane_plan(jn cx.Node, stream string, atseq int) ?AuditLanePlan {
	if atseq > 0 || stream == '' || stream.starts_with(':') || jrn_is_default(stream) {
		return none
	}
	mut j, _, ok := jrn_get_open(jn)
	if !ok || j.group != '' {
		return none
	}
	if _ := jrn_refresh_head_err(mut j, stream) {
		return none
	}
	if jrn_stream_base(j, stream) > 0 {
		return none
	}
	st := jrn_named_get(j, stream) or { return none }
	lo := st.base_seq + 1
	hi := st.head_seq
	if hi < lo {
		return none
	}
	for seq in lo .. hi + 1 {
		if jrn_ecache_has(st.ecache, seq) {
			return none
		}
	}
	return AuditLanePlan{
		store_id: j.store_id
		tenant:   j.tenant
		lo:       lo
		hi:       hi
	}
}

// audit_keep_build — the records of seqs lo..hi read from their run frames,
// one block a run (none: the runs do not hold the span)
fn audit_keep_build_runs(plan AuditLanePlan, stream string, lo int, hi int) ?[][]AuditKept {
	mut cuts := []int{}
	frames := jrn_run_frames_from(plan.store_id, plan.tenant, stream, lo, hi, mut cuts)
	if frames.len != hi - lo + 1 {
		return none
	}
	mut out := [][]AuditKept{cap: cuts.len}
	mut memo := AuditAtMemo{}
	for ci, c in cuts {
		end := if ci + 1 < cuts.len { cuts[ci + 1] } else { frames.len }
		mut recs := []AuditKept{cap: end - c}
		for i in c .. end {
			fr := frames[i]
			r, _ := audit_kept_of_frame(plan, stream, lo + i, &fr, mut memo)
			recs << r
		}
		out << recs
	}
	return out
}

// audit_keep_build — seqs lo..hi as one block, for one query
fn audit_keep_build(plan AuditLanePlan, stream string, lo int, hi int) ?[]AuditKept {
	runs := audit_keep_build_runs(plan, stream, lo, hi)?
	mut out := []AuditKept{cap: hi - lo + 1}
	for r in runs {
		out << r
	}
	return out
}

// audit_keep_fill — the handle's kept records of `stream` reach plan.hi: the
// runs past what is kept are read and kept, one segment a run, then the cap
// drops the oldest runs whole. false: the run frames do not hold the span.
// Call under g_audit_keep_lock.
fn audit_keep_fill(id int, stream string, plan AuditLanePlan) bool {
	mut k := audit_keep_state()
	mut h := k.handles[id] or {
		nh := &AuditKeepHandle{}
		k.handles[id] = nh
		nh
	}
	mut ks := h.streams[stream] or {
		ns := &AuditKeepStream{}
		h.streams[stream] = ns
		ns
	}
	if ks.next > 0 && (plan.hi < ks.next - 1 || plan.lo > ks.next) {
		// not the span these records were kept from: keep none of them
		h.bytes -= ks.bytes
		ks.segs = []AuditKeepSeg{}
		ks.bytes = 0
		ks.next = 0
	}
	if ks.next == 0 {
		ks.next = plan.lo
	}
	if plan.hi < ks.next {
		return true
	}
	from := ks.next
	mut cuts := []int{}
	frames := jrn_run_frames_from(plan.store_id, plan.tenant, stream, from, plan.hi, mut
		cuts)
	if frames.len != plan.hi - from + 1 {
		return false
	}
	mut memo := AuditAtMemo{}
	for ci, c in cuts {
		end := if ci + 1 < cuts.len { cuts[ci + 1] } else { frames.len }
		// the bytes kept: the records themselves, not a node-less frame's payload parse
		// (a privileged mem:// append keeps no node, DESIGN-55 P2): that parse is garbage
		// once the record is read, and counting it filled the cap at ~1,000 records
		mut b := u64(0)
		mut a0 := gc_thread_allocated()
		mut recs := []AuditKept{cap: end - c}
		b += gc_thread_allocated() - a0
		for i in c .. end {
			fr := frames[i]
			a0 = gc_thread_allocated()
			r, g := audit_kept_of_frame(plan, stream, from + i, &fr, mut memo)
			recs << r
			b += gc_thread_allocated() - a0 - g
		}
		ks.segs << AuditKeepSeg{
			first: from + c
			recs:  recs
			bytes: b
		}
		ks.bytes += b
		h.bytes += b
	}
	ks.next = plan.hi + 1
	audit_keep_trim(mut h, mut ks, k.cap)
	return true
}

// audit_keep_trim — while the handle keeps more than the cap, drop the oldest
// run of the stream just filled, then of its other streams
fn audit_keep_trim(mut h AuditKeepHandle, mut ks AuditKeepStream, cap u64) {
	for h.bytes > cap && ks.segs.len > 0 {
		b := ks.segs[0].bytes
		ks.segs.delete(0)
		ks.bytes -= b
		h.bytes -= b
	}
	for _, mut o in h.streams {
		for h.bytes > cap && o.segs.len > 0 {
			b := o.segs[0].bytes
			o.segs.delete(0)
			o.bytes -= b
			h.bytes -= b
		}
	}
}

// audit_keep_drop — a closed handle's kept records go (jrn_close)
fn audit_keep_drop(id int) {
	mut kl := unsafe { g_audit_keep_lock }
	kl.@lock()
	if g_audit_keep != unsafe { nil } {
		mut k := audit_keep_state()
		k.handles.delete(id)
	}
	kl.unlock()
}

// audit_keep_drop_all — unbind lets every kept record go
fn audit_keep_drop_all() {
	mut kl := unsafe { g_audit_keep_lock }
	kl.@lock()
	if g_audit_keep != unsafe { nil } {
		mut k := audit_keep_state()
		k.handles = map[int]&AuditKeepHandle{}
	}
	kl.unlock()
}

// audit_keep_trace — CX_AUDIT_KEEP_TRACE=1: the handle's kept bytes, records
// and runs after a window (call under g_audit_keep_lock)
fn audit_keep_trace(id int) {
	k := audit_keep_state()
	mut bytes := u64(0)
	mut kept := 0
	mut segs := 0
	if h := k.handles[id] {
		bytes = h.bytes
		for _, s in h.streams {
			segs += s.segs.len
			for g in s.segs {
				kept += g.recs.len
			}
		}
	}
	answer := gc_thread_allocated() - g_audit_keep_scan
	eprintln('audit-keep handle=${id} bytes=${bytes} kept=${kept} segs=${segs} cap=${k.cap} read=${g_audit_keep_read} answer=${answer}')
}

fn audit_declined(why string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'audit-window-declined'
		attrs: [audit_attr('at', why)]
	})
}

// audit_payload — `[$first $e/event/*]` of an entry whose verdict is a record:
// the [audit] element its [event] carries
fn audit_payload(e cx.Node) ?cx.Node {
	if !e.is_element() {
		return none
	}
	for ev in e.element().items {
		if ev.is_element() && ev.element().name == 'event' {
			for p in ev.element().items {
				if p.is_element() {
					if p.element().name == 'audit' {
						return p
					}
					return none
				}
			}
		}
	}
	return none
}

// audit_strip — a--strip(a--tag(p)): the seven core attributes in their
// order, then the record's element children
fn audit_strip(p cx.Node) cx.Node {
	pe := p.element()
	mut attrs := []cx.Attribute{cap: 7}
	for name in audit_core {
		for a in pe.attrs {
			if a.name == name {
				attrs << a
				break
			}
		}
	}
	mut kids := []cx.Node{cap: pe.items.len}
	for c in pe.items {
		if c.is_element() {
			kids << c
		}
	}
	return cx.mk_element(cx.Element{
		name:  'audit'
		attrs: attrs
		items: kids
	})
}

// audit_foreign_row — a--foreign-row: [foreign stream= seq= reason=:not-a-record]
fn audit_foreign_row(s string, seq int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'foreign'
		attrs: [audit_attr('stream', s), audit_attr_int('seq', i64(seq)),
			cx.Attribute{
				name:      'reason'
				value:     cx.sv_string('not-a-record')
				has_dtype: true
				dtype:     .atom_type
			}]
	})
}

fn audit_has_key(m cx.Node, key string) bool {
	if _ := m.map_get(key) {
		return true
	}
	return false
}

// ── dispatch ──────────────────────────────────────────────────────────────

fn audit_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'audit-bind-install' {
			return audit_bind_install(args)
		}
		'audit-binding' {
			return audit_binding_value()
		}
		'audit-bind-release' {
			return audit_bind_release()
		}
		'audit-mark-emitted' {
			return audit_mark_emitted()
		}
		'audit-append' {
			return audit_privileged_append(args)
		}
		'audit-trace' {
			return audit_trace(args)
		}
		'audit-window' {
			return audit_window(args)
		}
		'audit-unchecked' {
			return audit_unchecked(args)
		}
		'audit-verdict' {
			return audit_verdict(args)
		}
		'audit-fast-shape' {
			return audit_fast_shape(args)
		}
		'audit-emit-bound' {
			return audit_emit_bound_fast(args)
		}
		else {
			return none
		}
	}
	return none
}
