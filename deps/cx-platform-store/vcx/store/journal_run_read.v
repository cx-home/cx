@[has_globals]
module store

// cx-platform-store#151 (design issuecomment-7517545585, change 2; piece P4):
// the READ side of the journal's run lane. A laned append stores no entry
// document, no payload document and no entry alias: its nine entry values and
// its payload's canonical bytes are one frame of a `J` record (journal_run.v,
// P3). The readers resolve an entry through four functions of
// stdlib_journal.v — jrn_store_entry_text_err, jrn_store_entry_node_local,
// jrn_hydrate_entry and jrn_store_get_doc_text_err — and each one asks this
// file first ("a reader looks in the run directory first, then at the entry
// alias"), so every verb that reads through them (read, slice, since, query,
// source, head, verify, verify-slice, fold, snapshot, temporal-slice, seq-at)
// is served with no change of its own.
//
// The entry is REBUILT from the frame by jrn_build_entry — the same nine
// values, so its canonical text and its chain hash are the classic ones; the
// payload is the frame's canonical bytes, whose hash is its address. Nothing
// here writes; a stream with no run pays one guard (jrun_stream_laned).
//
// A payload read by its ADDRESS alone (jrn_store_get_doc_text_err: verify's
// payload accounting, rotation's payload copy) has no coordinates; the
// readers read the entry first, so the last laned entries this process
// resolved are kept in a small bounded memo address -> (store, tenant,
// stream, seq), and a hit is checked against the frame's own address. The
// memo is bounded (jrun_memo_slots), never grows with the chain.
import cx
import code { render_canonical }
import sync

// JrunAt — where a laned payload's frame is
struct JrunAt {
	store_id int
	tenant   string
	stream   string
	seq      int
}

// JrunMemo — a ring of the newest laned payload addresses resolved
struct JrunMemo {
mut:
	keys []string
	at   map[string]JrunAt
	next int
}

const jrun_memo_slots = 1024

__global (
	g_jrun_memo voidptr
	// laned reads served (tests and meters read them)
	g_jrun_entry_reads   u64
	g_jrun_payload_reads u64
	g_jrun_addr_hits     u64
)

const g_jrun_memo_lock = &sync.Mutex(sync.new_mutex())

fn jrun_memo() &JrunMemo {
	if g_jrun_memo == unsafe { nil } {
		m := &JrunMemo{
			keys: []string{len: jrun_memo_slots}
			at:   map[string]JrunAt{}
		}
		g_jrun_memo = voidptr(m)
	}
	return unsafe { &JrunMemo(g_jrun_memo) }
}

fn jrun_memo_note(store_id int, f &JrunFrame) {
	if f.payload_addr == '' {
		return
	}
	k := f.payload_addr
	mut l := unsafe { g_jrun_memo_lock }
	l.@lock()
	mut m := jrun_memo()
	if k !in m.at {
		old := m.keys[m.next]
		if old != '' {
			m.at.delete(old)
		}
		m.keys[m.next] = k
		m.next = (m.next + 1) % jrun_memo_slots
	}
	m.at[k] = JrunAt{
		store_id: store_id
		tenant:   f.tenant
		stream:   f.stream
		seq:      f.seq
	}
	l.unlock()
}

fn jrun_memo_find(store_id int, addr string) ?JrunAt {
	mut l := unsafe { g_jrun_memo_lock }
	l.@lock()
	defer {
		l.unlock()
	}
	m := jrun_memo()
	if a := m.at[addr] {
		if a.store_id == store_id {
			return a
		}
	}
	return none
}

// ── pure: a frame -> the entry and the payload ─────────────────────────────

// jrun_entry_node_of — the persisted [entry] of a frame (no [event]: the read
// surface hydrates it, as for a classic entry)
fn jrun_entry_node_of(f &JrunFrame) cx.Node {
	return jrn_build_entry(f.seq, f.tenant, f.stream, f.actor, f.authority, f.ts, f.prev_hash,
		f.hash, f.payload_addr)
}

// jrun_entry_text_of — the entry's canonical text, byte for byte the text a
// classic entry document answers
fn jrun_entry_text_of(f &JrunFrame) string {
	return render_canonical(jrun_entry_node_of(f))
}

// jrun_payload_node_of — the payload as the node a classic hydrate attaches
// under [event] (the parse of its canonical bytes)
fn jrun_payload_node_of(f &JrunFrame) ?cx.Node {
	if f.lazy {
		return f.node
	}
	return jrun_payload_node_raw(f.node, f.payload)
}

// jrun_payload_node_raw — jrun_payload_node_of over a frame's kept event and
// canonical bytes (a run's JrnRunFrame read in place: cx-platform-store#161)
fn jrun_payload_node_raw(node ?cx.Node, payload string) ?cx.Node {
	if n := node {
		if !jrn_run_has_string_item(n) {
			return n
		}
		// cx-platform-store#151 flow-044: the classic store answers a string
		// scalar among an element's items as text, so the kept event is read
		// back through its canonical render, as the classic read reads it
		// (map order as appended; the strict-canonical payload's parse sorts
		// a map's keys: flow-090)
		if d := cx.parse(render_canonical(n)) {
			if d.elements.len > 0 {
				return d.elements[0]
			}
		}
	}
	// one node, no document around it (a quarter less allocation than parse)
	if n := cx.parse_data_node(payload) {
		return n
	}
	doc := cx.parse(payload) or { return none }
	if doc.elements.len == 0 {
		return none
	}
	return doc.elements[0]
}

// ── resolvers (each called first by its stdlib_journal.v twin) ─────────────

// JrunFrame — one laned entry, as a reader needs it: the nine entry values and
// the payload's canonical bytes (P3's JrnRun frame `i`, flattened)
struct JrunFrame {
	seq          int
	tenant       string
	stream       string
	actor        string
	authority    string
	ts           string
	prev_hash    string
	hash         string
	payload_addr string
	payload      string
	// cx-platform-store#176: the run holds the frame in the erased form (no payload)
	gone bool
	// the payload as a node when the run holds it (a mem:// frame keeps the
	// appended event — asked of P3b); none: the reader parses `payload`
	node ?cx.Node
	// `node` is a node-less privileged frame's event parsed from its text (JrnRunFrame.kept):
	// already the classic read's answer, read as it is (no render and parse again a read)
	lazy bool
}

const jrun_hexd = '0123456789abcdef'

// jrun_payload_addr — jrn_run_payload_addr (P3) in one allocation of the
// answer: the digest of the payload's bytes read in place (no copy of them)
// and the tagged hex written straight into the string's buffer — a laned read
// computes it once an entry
fn jrun_payload_addr(payload string) string {
	// cx-platform-store#189: the state with no allocation (jrun_sha256_state), then the
	// tagged hex in one — sha256.sum256's digest and state were heap a read
	return jrn_run_tag_of(jrun_sha256_state(payload.str, payload.len), unsafe { nil })
}

// jrun_frame_from_run — frame `i` of run `r` as a JrunFrame
fn jrun_frame_from_run(r &JrnRun, i int) JrunFrame {
	f := r.frames[i]
	return JrunFrame{
		seq:          r.seq_at(i)
		tenant:       r.tenant
		stream:       r.stream
		actor:        f.actor
		authority:    f.authority
		ts:           f.ts
		prev_hash:    r.prev_at(i)
		hash:         f.hash
		payload_addr: if f.erased != '' { f.erased } else { jrun_payload_addr(f.payload) }
		payload:      f.payload
		gone:         f.erased != ''
		node:         f.kept()
		lazy:         isnil(f.node) && f.text != ''
	}
}

// jrun_frame_at — the frame of (tenant, stream, seq) in the store's run
// directory (P3's jrn_run_find)
fn jrun_frame_at(store_id int, tenant string, stream string, seq int) ?JrunFrame {
	// a one-frame log record: its frame alone (cx-platform-store#189)
	if f := jrn_run_frame1(store_id, tenant, stream, seq) {
		return f
	}
	r, i := jrn_run_find(store_id, tenant, stream, seq) or { return none }
	if i < 0 || i >= r.frames.len {
		return none
	}
	return jrun_frame_from_run(r, i)
}

// jrun_frame_of — the frame of (tenant, stream, seq), or none when no run
// covers it (the caller reads the entry alias, as before)
fn jrun_frame_of(store_id int, tenant string, stream string, seq int) ?JrunFrame {
	st := if jrn_is_default(stream) { '' } else { stream }
	return jrun_frame_at(store_id, tenant, st, seq)
}

// jrun_entry_text — jrn_store_entry_text_err's run lookup: (text, found)
fn jrun_entry_text(store_id int, tenant string, stream string, seq int) (string, bool) {
	f := jrun_frame_of(store_id, tenant, stream, seq) or { return '', false }
	g_jrun_entry_reads++
	jrun_memo_note(store_id, &f)
	return jrun_entry_text_of(&f), true
}

// jrun_entry_node — jrn_store_entry_node_local's run lookup. Every caller
// hydrates the node it gets (jrn_hydrate_entry), so the entry is answered with
// its [event] already attached from the same frame: one lookup, not two (the
// hydrate returns an entry that carries its event as it is)
fn jrun_entry_node(store_id int, tenant string, stream string, seq int) ?cx.Node {
	f := jrun_frame_of(store_id, tenant, stream, seq) or { return none }
	g_jrun_entry_reads++
	n := jrun_entry_node_of(&f)
	if f.gone || jrun_erased_frame(store_id, f.payload_addr, f.tenant, f.stream, f.seq) {
		return n
	}
	pn := jrun_payload_node_of(&f) or { return n }
	// the entry was built here a moment ago and nothing else holds it: its
	// [event] goes on in place (no copy of the element)
	mut e := unsafe { n.element() }
	e.items = [cx.mk_element(cx.Element{
		name:  'event'
		items: [pn]
	})]
	g_jrun_payload_reads++
	return n
}

// jrun_hydrate_payload_st — jrn_hydrate_entry's run lookup: the payload node of a
// laned entry, by the entry's own coordinates; none unless the frame there
// carries exactly this address (a classic entry, or another chain's); and whether the entry's laned frame
// carries this address erased: that entry reads erased, never a document of the same
// address a later append put (cx-platform-store#181: the erasure covers that frame; a group
// voter's install writes the stream it takes as documents)
fn jrun_hydrate_payload_st(store_id int, ne &cx.Element, addr string) (?cx.Node, bool) {
	seq := jrn_entry_attr(ne, 'seq').int()
	if seq < 1 {
		return none, false
	}
	f := jrun_frame_of(store_id, jrn_entry_attr(ne, 'tenant'), jrn_entry_attr(ne, 'stream'),
		seq) or { return none, false }
	if f.payload_addr != addr {
		return none, false
	}
	if f.gone || jrun_erased_frame(store_id, addr, f.tenant, f.stream, f.seq) {
		return none, true
	}
	g_jrun_payload_reads++
	return jrun_payload_node_of(&f), false
}

// jrun_doc_text — jrn_store_get_doc_text_err's run lookup: a laned payload's
// canonical text by its address, when a reader resolved its entry lately
fn jrun_doc_text(store_id int, hash string) ?string {
	// a process that never read a laned entry pays one load here, no lock
	if g_jrun_entry_reads == 0 {
		return none
	}
	// cx-platform-store#184 bar 3: an address an erasure covered and appended again since —
	// the memo may name no frame of it (a reopen) or the erased one: its live frame is found
	// by the span scan (an address no erasure covered pays nothing more)
	a := jrun_memo_find(store_id, hash) or {
		lf := jrun_live_frame(store_id, hash) or { return none }
		return jrun_frame_doc_text(lf)
	}
	mut f := jrun_frame_at(store_id, a.tenant, a.stream, a.seq) or { return none }
	if f.payload_addr != hash {
		return none
	}
	if f.gone || jrun_erased_frame(store_id, hash, f.tenant, f.stream, f.seq) {
		// cx-platform-store#181: the memo's frame is erased, but the payload appended again
		// after the delete lives — a frame past the erasure answers (found, it is the memo's
		// now); none: the address reads erased
		hits := jrun_payload_spans(store_id, hash, jrun_erase_floor(store_id, hash), false) or {
			return none
		}
		if hits.len == 0 {
			return none
		}
		// the hit's own frame (its newest seq carrying the address) when the memo still names
		// the erased one (cx-platform-store#184 bar 3)
		if lf := jrun_live_frame(store_id, hash) {
			f = lf
		} else {
			b := jrun_memo_find(store_id, hash) or { return none }
			f = jrun_frame_at(store_id, b.tenant, b.stream, b.seq) or { return none }
			if f.payload_addr != hash || f.gone
				|| jrun_erased_frame(store_id, hash, f.tenant, f.stream, f.seq) {
				return none
			}
		}
	}
	return jrun_frame_doc_text(f)
}

// jrun_live_frame — a frame carrying payload address `addr` past every erasure of it, when
// an erasure covered the address (none: no erasure did, or no such frame)
fn jrun_live_frame(store_id int, addr string) ?JrunFrame {
	if g_jrun_erased_n == 0 {
		return none
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return none
	}
	dir.mu.rlock()
	covered := addr in dir.erased
	dir.mu.runlock()
	if !covered {
		return none
	}
	hits := jrun_payload_spans(store_id, addr, jrun_erase_floor(store_id, addr), true) or {
		return none
	}
	for sp in hits {
		if g := jrun_frame_at(store_id, sp.tenant, sp.stream, sp.hi) {
			if g.payload_addr == addr && !g.gone
				&& !jrun_erased_frame(store_id, addr, g.tenant, g.stream, g.seq) {
				return g
			}
		}
	}
	return none
}

// jrun_frame_doc_text — a laned payload's text as its address reads it
fn jrun_frame_doc_text(f JrunFrame) string {
	g_jrun_addr_hits++
	// the classic store-get-doc-text form: the frame holds the payload's CX
	// canonical text (children on their own lines, a trailing newline: its
	// address is over it); the store answers a document's text as its one-line
	// canonical render (the graph's reconstruction) — so a laned payload read
	// by its address answers what its classic twin's store does
	if doc := cx.parse(f.payload) {
		if doc.elements.len == 1 {
			return render_canonical(doc.elements[0])
		}
	}
	if f.payload.ends_with('\n') {
		return f.payload[..f.payload.len - 1]
	}
	return f.payload
}

// jrun_payload_text_of — a payload's canonical text for a reader that holds
// its entry (verify's payload accounting, rotation's payload copy): the
// entry's coordinates find a laned frame whatever the memo holds; a classic
// payload is read by its address as before
fn jrun_payload_text_of(store_id int, e &cx.Element, addr string) ?string {
	seq := jrn_entry_attr(e, 'seq').int()
	if seq >= 1 {
		if f := jrun_frame_of(store_id, jrn_entry_attr(e, 'tenant'), jrn_entry_attr(e, 'stream'),
			seq)
		{
			if f.payload_addr == addr {
				if f.gone || jrun_erased_frame(store_id, addr, f.tenant, f.stream, f.seq) {
					return none
				}
				g_jrun_payload_reads++
				return f.payload
			}
		}
	}
	// cx-platform-store#181 step 2: a documents-mode entry at or before an erasure of its
	// payload does not read the document a later append put back
	if jrun_erased_entry(store_id, e, addr) {
		return none
	}
	return jrn_store_get_doc_text(store_id, addr)
}

// ── the head (design-store151b, 10:13: a laned commit writes no head document
// and no head alias — the seal writes one a run — so a stream's runs are its
// head; source / head / head-fresh, a reopen and a named stream's first touch
// read the run directory first) ─────────────────────────────────────────────

// jrun_head — the newest entry the stream's runs hold (seq, chain hash; 0 and
// '' when it holds none): the last run's own head, no frame read
fn jrun_head(store_id int, tenant string, stream string) (int, string) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return 0, ''
	}
	key := jrn_run_key(tenant, if jrn_is_default(stream) { '' } else { stream })
	dir.mu.rlock()
	defer {
		dir.mu.runlock()
	}
	st := dir.streams[key] or { return 0, '' }
	if st.runs.len == 0 {
		return 0, ''
	}
	l := st.runs.last()
	if l.count < 1 || l.head == '' {
		return 0, ''
	}
	return l.first_seq + l.count - 1, l.head
}

// jrun_head_over — the stream's head: the head alias's (seq, hash), or its
// runs' when they hold a newer entry
fn jrun_head_over(store_id int, tenant string, stream string, seq int, hash string) (int, string) {
	rs, rh := jrun_head(store_id, tenant, stream)
	if rs > seq {
		return rs, rh
	}
	return seq, hash
}

// jrun_named_state — the state of a named stream whose head is its runs' (a
// laned stream: the lane takes no keep-newest stream, so its kind is plain)
fn jrun_named_state(mut j Journal, name string, seq int, hash string) &StreamState {
	mut st := &StreamState{
		head_seq:    seq
		head_hash:   hash
		base_seq:    0
		seam_anchor: jrn_genesis_prev
		ecache:      &JrnEntryCache{}
	}
	st.kind_known = true
	jrn_named_put(mut j, name, st)
	return st
}

// jrun_stream_names — the tenant's named streams that hold runs, sorted by
// name (a laned genesis writes no head alias, so the alias listing omits them)
fn jrun_stream_names(store_id int, tenant string) []string {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return []string{}
	}
	pre := jrn_run_key(tenant, '')
	mut names := []string{}
	dir.mu.rlock()
	for k, st in dir.streams {
		if k.len > pre.len && k.starts_with(pre) && st.runs.len > 0 {
			names << k[pre.len..]
		}
	}
	dir.mu.runlock()
	names.sort()
	return names
}

// jrun_names_merged — the stream listing: the old index's names (first-append
// order), then the head aliases' and the runs' names together in name order
fn jrun_names_merged(names []string, mut seen map[string]bool, alias_names []string, run_names []string) []string {
	mut out := names.clone()
	mut rest := []string{cap: alias_names.len + run_names.len}
	for nm in alias_names {
		if nm !in seen {
			rest << nm
			seen[nm] = true
		}
	}
	for nm in run_names {
		if nm !in seen {
			rest << nm
			seen[nm] = true
		}
	}
	rest.sort()
	out << rest
	return out
}

// jrun_refresh_head — the handle's cached head of `stream` raised to its runs'
// newest entry (a laned commit by another handle moves no head alias)
fn jrun_refresh_head(mut j Journal, stream string) {
	rs, rh := jrun_head(j.store_id, j.tenant, stream)
	if rs < 1 {
		return
	}
	cs, _ := jrn_cached_head(mut j, stream)
	if rs > cs {
		jrn_set_cached_head(mut j, stream, rs, rh)
	}
}

// jrn_payload_bytes — https://github.com/cx-home/cx-platform-fabric/issues/36 L1: the byte count
// of `$cx:serialize` of the payload at `addr`, kept by the append that wrote it; 0 when none was kept
pub fn jrn_payload_bytes(store_id int, addr string) i64 {
	if addr == '' {
		return 0
	}
	ms := store_lookup(store_id) or { return 0 }
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	n := if addr in ms.erased { i64(0) } else { ms.pay_bytes[addr] or { i64(0) } }
	store_lock_exit(mut m)
	return n
}
