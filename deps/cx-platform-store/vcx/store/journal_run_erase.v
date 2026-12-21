@[has_globals]
module store

// journal_run_erase.v — cx-platform-store#176 S3 (RULING DECIDE-1 01:47 ET 12-10 (2)):
// deleting a payload by its address erases it whether it is stored as a document or in a
// run. A laned payload is a run frame's bytes, not a document, so `store:delete-doc` of its
// address found no document and answered `deleted false` (journal-116 / -121 / -132 red with
// the lane on). Now a miss in the document store asks the store's run directory for a frame
// whose payload has that address (a scan, on the miss path only; no index on the append).
// A hit marks the address erased:
//   - in memory: the run directory's `erased` set; every laned payload reader asks it
//     (jrun_entry_node, jrun_hydrate_payload, jrun_doc_text, jrun_payload_text_of, the audit
//     lane's kept records) and answers no payload, as a classic reader does for a deleted
//     payload document — verify's payload axis then counts it erased;
//   - on disk: one list document `[jrn-erased [p a=<addr>] …]` held by the store alias
//     `cx-journal/erased` (the alias plane survives a fold; a document's tombstone does not),
//     read back by jrun_dir_load when a file:// store's directory is rebuilt.
// The entry and the chain are unchanged: the entry's hash covers the payload's address, not
// its bytes. A process with no erasure pays one global load a payload read (g_jrun_erased_n).
import cx
import sync.stdatomic
import code { render_canonical }

const jrun_erased_alias = 'cx-journal/erased'

__global g_jrun_erased_n = u64(0)

// jrun_erased — `addr` was erased by delete-doc in this store (some frames with it: a
// reader of one frame asks jrun_erased_frame, cx-platform-store#181)
fn jrun_erased(store_id int, addr string) bool {
	if g_jrun_erased_n == 0 {
		return false
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return false
	}
	dir.mu.rlock()
	yes := addr in dir.erased || dir.erase_err != ''
	dir.mu.runlock()
	return yes
}

// erased_put — `addr` erased in the directory, its filter key counted (cx-platform-store#180)
fn (mut d JrnRunDir) erased_put(addr string) {
	if addr in d.erased {
		return
	}
	d.erased[addr] = true
	d.f1_let_go()
	if k := jrun_miss_key(addr) {
		d.erased_keys[k]++
		d.erased_kn++
	}
}

// erased_drop — `addr` no longer erased in the directory, its filter key uncounted
fn (mut d JrnRunDir) erased_drop(addr string) {
	if addr !in d.erased {
		return
	}
	d.erased.delete(addr)
	if k := jrun_miss_key(addr) {
		c := (d.erased_keys[k] or { 0 }) - 1
		if c > 0 {
			d.erased_keys[k] = c
		} else {
			d.erased_keys.delete(k)
		}
		d.erased_kn--
	}
}

// jrun_erase_key — the erased_at key of address `addr` in stream key `skey` (jrn_run_key)
fn jrun_erase_key(addr string, skey string) string {
	return '${addr}\x01${skey}'
}

// jrun_cover — the frame (stream key `skey`, `seq`) whose payload has address `addr` is at
// or before the erasure of that address (cx-platform-store#181: an erasure covers the frames
// written before the delete; a later append of the same payload lives)
fn jrun_cover(at map[string]int, addr string, skey string, seq int) bool {
	q := at[jrun_erase_key(addr, skey)] or { return false }
	return seq <= q
}

// jrun_erased_frame — the laned frame (tenant, stream, seq) whose payload has address `addr`
// reads erased: an unreadable erased list erases every frame (fail closed)
fn jrun_erased_frame(store_id int, addr string, tenant string, stream string, seq int) bool {
	if g_jrun_erased_n == 0 {
		return false
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return false
	}
	dir.mu.rlock()
	yes := dir.erase_err != ''
		|| (addr in dir.erased && jrun_cover(dir.erased_at, addr, jrn_run_key(tenant, stream), seq))
	dir.mu.runlock()
	return yes
}

// jrun_erase_floor — per stream key, the newest seq the erasure of `addr` covers (empty: none)
fn jrun_erase_floor(store_id int, addr string) map[string]int {
	mut out := map[string]int{}
	if g_jrun_erased_n == 0 {
		return out
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return out
	}
	pre := jrun_erase_key(addr, '')
	dir.mu.rlock()
	if addr in dir.erased {
		for k, q in dir.erased_at {
			if k.starts_with(pre) {
				out[k[pre.len..]] = q
			}
		}
	}
	dir.mu.runlock()
	return out
}

// jrun_erase_err — why the store's erased list could not be read ('' when it was, or the
// store has none)
fn jrun_erase_err(store_id int) string {
	if g_jrun_erased_n == 0 {
		return ''
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return ''
	}
	dir.mu.rlock()
	e := dir.erase_err
	dir.mu.runlock()
	return e
}

// READ only in the product: a test sets it to make the erased list's write fail
__global g_jrun_erase_write_fail = false

// READ only in the product (cx-platform-store#186's ordering seam): a test sets it to 1 so an
// erase, its address in the set and the directory's lock let go, lets a held background seal
// run (g_jrun_bg_hold) and waits for its end before it writes the erased list
__global g_jrun_erase_mid = u64(0)

// jrun_unerase — a failed list write takes the address out of the set again: the erasure
// did not happen, and delete-doc raises
fn jrun_unerase(store_id int, addr string, was bool, before map[string]int) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return
	}
	pre := jrun_erase_key(addr, '')
	dir.mu.lock()
	for k in dir.erased_at.keys() {
		if k.starts_with(pre) {
			dir.erased_at.delete(k)
		}
	}
	for sk, q in before {
		dir.erased_at[jrun_erase_key(addr, sk)] = q
	}
	if !was {
		dir.erased_drop(addr)
	}
	dir.erased_undo++
	dir.mu.unlock()
}

// jrun_erased_bytes — jrun_erased_frame for a frame read in place (its canonical bytes):
// the address is computed only when the store holds an erasure
fn jrun_erased_bytes(store_id int, payload string, tenant string, stream string, seq int) bool {
	if g_jrun_erased_n == 0 {
		return false
	}
	return jrun_erased_frame(store_id, jrun_payload_addr(payload), tenant, stream, seq)
}

// jrun_payload_node_kept — jrun_payload_node_raw unless the payload of the frame (tenant,
// stream, seq) was erased (a frame in the erased form has no payload text and no node)
fn jrun_payload_node_kept(store_id int, node ?cx.Node, payload string, tenant string, stream string, seq int) ?cx.Node {
	if payload == '' {
		if _ := node {
		} else {
			return none
		}
	}
	if jrun_erased_bytes(store_id, payload, tenant, stream, seq) {
		return none
	}
	return jrun_payload_node_raw(node, payload)
}

// jrun_find_payload — a laned frame of this store whose payload has address `addr`: any
// run a reader is served, in the run directory or a list alias (the delete-doc miss path)
fn jrun_find_payload(store_id int, addr string) bool {
	return jrun_holds_unerased(store_id, addr, map[string]int{})
}

// jrun_holds_unerased — a laned frame of this store whose payload has address `addr` and
// that lies past `floor` (per stream key, the newest seq an erasure of `addr` covers: a
// frame at or before it is erased already). cx-platform-store#181: a delete answers true
// when it has such a frame to erase — the payload appended again after a delete.
fn jrun_holds_unerased(store_id int, addr string, floor map[string]int) bool {
	// a payload whose entry a reader resolved lately is found by the address memo, no scan
	// (the scan stays for the rest: ERASE-MISS-176, 12,000 laned records, 22 ms mem:// and
	// 70 ms file:// a miss)
	if a := jrun_memo_find(store_id, addr) {
		if f := jrun_frame_at(store_id, a.tenant, a.stream, a.seq) {
			if f.payload_addr == addr && !f.gone
				&& f.seq > (floor[jrn_run_key(f.tenant, f.stream)] or { 0 }) {
				return true
			}
		}
	}
	// the rest: every run's payload address filter, frames read only where one answers
	// "maybe" (journal_run_miss.v; ERASE-MISS-176 before it: 22 ms mem:// and 70 ms file://
	// a miss at 12,000 laned records, a scan of every frame)
	// a run that cannot be read: the payload may be there (the caller proposes or reads on,
	// and the erase that follows raises)
	hits := jrun_payload_spans(store_id, addr, floor, false) or { return true }
	return hits.len > 0
}

// jrun_erase_payload — delete-doc of `addr` when the store holds no document there:
// true when a laned payload had that address past its last erasure and is now erased
// (false: none had it, or every frame with it was erased before — a second delete with no
// append between answers false, as for a document). cx-platform-store#181 (RULING
// design-store151p 14:37 ET 12-10): the erasure covers the frames written before the
// delete — per stream, the newest seq of a run that carried the payload — and a later
// append of the same payload lives; a delete after it covers that one too.
fn jrun_erase_payload(store_id int, addr string) !bool {
	if jrun_erase_err(store_id) != '' {
		return false
	}
	// the scan and the record under the store's op lock (a batch stages its frames under
	// it). JUDGED design-store151p 15:55 (2): a batch's group-commit flush lets the lock go
	// before it is durable, so a delete can see frames a failed flush then takes back — the
	// record names each frame's own seq (jrun_payload_spans), and the back-out takes any
	// position past what it keeps back to its end (jrun_erase_back_to_locked)
	mut ms := store_lookup(store_id) or { return false }
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	floor := jrun_erase_floor(store_id, addr)
	spans := jrun_payload_spans(store_id, addr, floor, true)!
	if spans.len == 0 {
		return false
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return false
	}
	dir.mu.lock()
	was := addr in dir.erased
	dir.erased_put(addr)
	for sp in spans {
		k := jrun_erase_key(addr, jrn_run_key(sp.tenant, sp.stream))
		if sp.hi > (dir.erased_at[k] or { 0 }) {
			dir.erased_at[k] = sp.hi
		}
	}
	dir.mu.unlock()
	g_jrun_erased_n++
	if stdatomic.load_u64(&g_jrun_erase_mid) != 0 {
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		jrun_seal_bg_wait(ms)
	}
	jrun_erased_write(store_id) or {
		jrun_unerase(store_id, addr, was, floor)
		return err
	}
	return true
}

// jrun_erased_write — the directory's erased list made durable: the list document, then
// the alias over it, the old list document deleted (mem:// keeps it in memory). A failed
// write raises: the erasure is not durable, and delete-doc says so.
fn jrun_erased_write(store_id int) ! {
	ms := store_lookup(store_id) or { return }
	if ms.backend == 'mem' {
		return
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return
	}
	dir.mu.rlock()
	mut all := dir.erased.keys()
	at := dir.erased_at.clone()
	dir.mu.runlock()
	all.sort()
	doc := jrun_erased_list_doc(all, at)
	old := jrn_store_get_alias(store_id, jrun_erased_alias) or { '' }
	if g_jrun_erase_write_fail {
		return error('journal erase: the erased list could not be written (test)')
	}
	h, perr := jrn_store_put_doc_err(store_id, doc)
	if h == '' {
		if e := perr {
			return error('journal erase: ${render_canonical(e)}')
		}
		return error('journal erase: the erased list could not be written')
	}
	if aerr := jrn_store_set_alias(store_id, jrun_erased_alias, h) {
		return error('journal erase: ${render_canonical(aerr)}')
	}
	if old != '' && old != h {
		store_stdlib_builtin_inner('store-delete-doc', [jrn_store_handle(store_id),
			jrn_str(old)]) or { cx.mk_null() }
	}
}

// jrun_erase_back_to_locked — a back-out kept stream `skey` up to seq `end`: a position an
// erasure recorded past it named a frame taken back (a delete that ran while the failed
// flush had the lock let go, JUDGED design-store151p 15:55 (2)) — it comes back to `end`,
// so a later frame at a reused seq is not erased by it. true when one moved (the
// directory's lock is held by the caller).
fn jrun_erase_back_to_locked(mut dir JrnRunDir, skey string, end int) bool {
	if dir.erased_at.len == 0 {
		return false
	}
	suffix := '\x01${skey}'
	mut moved := false
	for k in dir.erased_at.keys() {
		if k.ends_with(suffix) && (dir.erased_at[k] or { 0 }) > end {
			if end > 0 {
				dir.erased_at[k] = end
			} else {
				dir.erased_at.delete(k)
			}
			moved = true
		}
	}
	if moved {
		dir.erased_undo++ // cx-platform-store#186: a position lowered (JrnRunDir.erased_undo)
	}
	return moved
}

// ── the documents mode (cx-platform-store#181 step 2, RULING 2 design-store151p 15:07) ──
//
// A payload stored as a document is shared by address: a later append of the same payload
// puts the document back, and every entry naming the address would read it again — the
// deleted sequence with it. The documents mode keeps ONE number per address (PRE-READ
// design-store151q (S2-2): no row per stream): how many times delete-doc erased it
// (JrnRunDir.erased_docs, durable as one alias an address holding it: jrun_docs_count_write).
// An entry appended while its payload's address is erased carries that count
// (`erasure-gen`, set at the append only then: nothing on an append when the store holds
// no erasure); an entry reads erased when its count is below the address's — so the
// entries written before a delete read erased, those after it live, and a second delete
// erases those too.

const jrun_docs_count_alias = 'cx-journal/erasure/'

// jrun_docs_payload — the document `addr` may be a journal payload: not a journal's own
// document (an entry, the erased list) — checked by its root before a delete
fn jrun_docs_payload(store_id int, addr string) bool {
	if n := jrn_store_doc_node_local(store_id, addr) {
		if n.is_element() {
			nm := n.element().name
			return nm != 'entry' && nm != 'jrn-erased'
		}
		return true
	}
	t := jrn_store_get_doc_text(store_id, addr) or { return true }
	return !t.starts_with('[entry') && !t.starts_with('[jrn-erased')
}

// jrun_docs_gen — the erasure count of `addr` in the documents mode (0: never erased)
fn jrun_docs_gen(store_id int, addr string) int {
	if g_jrun_erased_n == 0 {
		return 0
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return 0
	}
	dir.mu.rlock()
	n := dir.erased_docs[addr] or { 0 }
	dir.mu.runlock()
	return n
}

// jrun_docs_gen_some — jrun_docs_gen when the address is erased (none: an ordinary append)
fn jrun_docs_gen_some(store_id int, addr string) ?int {
	n := jrun_docs_gen(store_id, addr)
	if n < 1 {
		return none
	}
	return n
}

// jrun_mark_journal — a journal opened on the store: its payload documents' deletes keep an
// erasure count (jrun_store_holds_journal)
fn jrun_mark_journal(store_id int) {
	mut dir := jrn_run_dir(store_id, true)
	dir.mu.lock()
	dir.jrn_known = true
	dir.jrn_has = true
	dir.mu.unlock()
}

// jrun_store_holds_journal — the store holds a journal: one opened here, or (asked once a
// process) any journal alias it keeps. A store with none pays nothing at a delete.
fn jrun_store_holds_journal(store_id int) bool {
	mut dir := jrn_run_dir(store_id, true)
	dir.mu.rlock()
	known, has := dir.jrn_known, dir.jrn_has
	dir.mu.runlock()
	if known {
		return has
	}
	mut ms := store_lookup(store_id) or { return false }
	store_lock_enter(mut ms)
	yes := store_alias_prefixed(ms, 'cx-journal/').len > 0
	store_lock_exit(mut ms)
	dir.mu.lock()
	if !dir.jrn_known {
		dir.jrn_known = true
		dir.jrn_has = yes
	}
	has2 := dir.jrn_has
	dir.mu.unlock()
	return has2
}

// jrun_docs_erase_begin — delete-doc of the payload document `addr` is about to remove it:
// its erasure count goes up and is durable BEFORE the document goes (PRE-READ (S2-1): a
// failure between the two leaves the position recorded, never the document gone with no
// record). The count it had is returned for jrun_docs_erase_undo.
fn jrun_docs_erase_begin(store_id int, addr string) !int {
	mut dir := jrn_run_dir(store_id, true)
	dir.mu.lock()
	before := dir.erased_docs[addr] or { 0 }
	dir.erased_docs[addr] = before + 1
	dir.mu.unlock()
	g_jrun_erased_n++
	jrun_docs_count_write(store_id, addr, before + 1) or {
		jrun_docs_erase_set(store_id, addr, before)
		return err
	}
	return before
}

// jrun_docs_erase_undo — the delete did not happen: the count back as it was, and written
fn jrun_docs_erase_undo(store_id int, addr string, before int) {
	jrun_docs_erase_set(store_id, addr, before)
	jrun_docs_count_write(store_id, addr, before) or {}
}

// jrun_docs_erase_doc — the wire's erase of `addr` (and a group voter's apply of it) is about
// to remove the payload document: in the documents mode its erasure count goes up and is
// durable first, as delete-doc's (jrun_docs_erase_begin). cx-platform-store#184 bar 3: without
// it an append of the same content after the erase put the document back and the entries
// written before the erase read it again. Answers the store id to undo on (-1: no count is
// kept here — no store id, no document, no journal, or a journal's own document) and the
// count it had. The caller holds the store's op lock.
fn jrun_docs_erase_doc(ms &MemStore, store_id int, addr string) !(int, int) {
	if store_id < 0 || !store_doc_present(ms, addr) || !jrun_store_holds_journal(store_id)
		|| !jrun_docs_payload(store_id, addr) {
		return -1, 0
	}
	before := jrun_docs_erase_begin(store_id, addr)!
	return store_id, before
}

// jrun_docs_erase_raise — a voter installing an image (apply_deleted): the address's count
// raised to the serving node's (PRE-READ 2 design-store151q (S2-3): a voter whose own delete
// did not find the document, or found it once for several deletes, counts as its peers do)
fn jrun_docs_erase_raise(store_id int, addr string, n int) ! {
	if n < 1 {
		return
	}
	mut dir := jrn_run_dir(store_id, true)
	dir.mu.lock()
	before := dir.erased_docs[addr] or { 0 }
	if n > before {
		dir.erased_docs[addr] = n
	}
	dir.mu.unlock()
	if n <= before {
		return
	}
	g_jrun_erased_n++
	jrun_docs_count_write(store_id, addr, n) or {
		jrun_docs_erase_set(store_id, addr, before)
		return err
	}
}

// jrun_docs_counts_text — the image's `<address>=<count>` list for the addresses of a
// group's deleted list ('' when none has a count)
fn jrun_docs_counts_text(store_id int, addrs []string) string {
	mut out := []string{}
	for a in addrs {
		n := jrun_docs_gen(store_id, a)
		if n > 0 {
			out << '${a}=${n}'
		}
	}
	return out.join(' ')
}

// jrun_erased_subset_el — the run-store positions of `addrs` as a [jrn-erased] list (none
// when no address of them is erased in the run store): a group image carries it so a voter
// installing it — whose own delete found no frame — erases the frames it then takes as the
// serving node does (cx-platform-store#181 PRE-READ 2 (S2-3), the run store on)
fn jrun_erased_subset_el(store_id int, addrs []string) ?cx.Node {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return none
	}
	mut w := map[string]bool{}
	for a in addrs {
		w[a] = true
	}
	dir.mu.rlock()
	mut sub := []string{}
	for a, _ in dir.erased {
		if a in w {
			sub << a
		}
	}
	mut at := map[string]int{}
	for k, q in dir.erased_at {
		cut := k.index_u8(1)
		if cut > 0 && k[..cut] in w {
			at[k] = q
		}
	}
	dir.mu.runlock()
	if sub.len == 0 {
		return none
	}
	sub.sort()
	return jrun_erased_list_doc(sub, at)
}

// jrun_erased_merge — an installing voter takes the image's run-store positions: each
// address erased, each position raised to the image's, the list written (before the
// streams are taken)
fn jrun_erased_merge(store_id int, el cx.Element) ! {
	mut dir := jrn_run_dir(store_id, true)
	mut changed := false
	dir.mu.lock()
	for it in el.items {
		if !it.is_element() || it.element().name != 'p' {
			continue
		}
		pe := it.element()
		addr := pe.attr('a')
		if addr == '' {
			continue
		}
		mut placed := false
		for c in pe.items {
			if !c.is_element() || c.element().name != 'at' {
				continue
			}
			ce := c.element()
			q := ce.attr('q').int()
			if q < 1 {
				continue
			}
			k := jrun_erase_key(addr, jrn_run_key(ce.attr('t'), ce.attr('s')))
			if q > (dir.erased_at[k] or { 0 }) {
				dir.erased_at[k] = q
				changed = true
			}
			placed = true
		}
		if placed && addr !in dir.erased {
			dir.erased_put(addr)
			changed = true
		}
	}
	dir.mu.unlock()
	if !changed {
		return
	}
	g_jrun_erased_n++
	jrun_erased_write(store_id)!
}

// jrun_docs_count_write — the address's erasure count made durable: the alias
// `cx-journal/erasure/<addr>` holds the number itself (as cx-group/applied/<group> does), one
// alias record appended to the store's log before the delete's tombstone — one small write a
// delete, whatever the number of addresses already erased (PRE-READ 2 design-store151q
// (S2-4)), and a load that reads no document (PRE-READ 3 (S2-6)). mem:// keeps it in memory.
fn jrun_docs_count_write(store_id int, addr string, n int) ! {
	mut ms := store_lookup(store_id) or { return }
	if ms.backend == 'mem' {
		return
	}
	if g_jrun_erase_write_fail {
		return error('journal erase: the erasure count could not be written (test)')
	}
	key := jrun_docs_count_alias + addr
	old := store_alias(ms, key) or { '' }
	if n < 1 {
		// a delete taken back to no erasure: the alias goes (an alias tombstone record)
		if store_alias_delete_local(mut ms, key) {
			store_append(mut ms, store_alias_tombstone_record(key)) or {
				store_alias_set_local(mut ms, key, old)
				return error('journal erase: the erasure count could not be taken back: ${err.msg()}')
			}
		}
		return
	}
	store_alias_set_local(mut ms, key, n.str())
	store_append(mut ms, store_alias_record(key, n.str())) or {
		if old != '' {
			store_alias_set_local(mut ms, key, old)
		} else {
			store_alias_delete_local(mut ms, key)
		}
		return error('journal erase: the erasure count could not be written: ${err.msg()}')
	}
}

// jrun_docs_counts_load — the documents mode's counts, read when the run directory is
// rebuilt: every `cx-journal/erasure/<addr>` alias, its value the count (no document read).
// One that is not a count fails the load closed (a lost count would bring the deleted
// sequences back).
fn jrun_docs_counts_load(store_id int, mut d JrnRunDir) {
	mut ms := store_lookup(store_id) or { return }
	if ms.backend == 'mem' {
		return
	}
	store_lock_enter(mut ms)
	rows := store_alias_prefixed(ms, jrun_docs_count_alias)
	store_lock_exit(mut ms)
	for r in rows {
		if r.len < 2 {
			continue
		}
		addr := r[0][jrun_docs_count_alias.len..]
		n := r[1].int()
		if n < 1 || n.str() != r[1] {
			jrun_erased_broken(mut d, 'the erasure count of ${addr} reads `${r[1]}`')
			return
		}
		d.erased_docs[addr] = n
	}
	if d.erased_docs.len > 0 {
		g_jrun_erased_n++
	}
}

fn jrun_docs_erase_set(store_id int, addr string, n int) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return
	}
	dir.mu.lock()
	if n > 0 {
		dir.erased_docs[addr] = n
	} else {
		dir.erased_docs.delete(addr)
	}
	dir.mu.unlock()
}

// jrn_entry_with_gen — the entry with its payload address's erasure count at the append
fn jrn_entry_with_gen(entry cx.Node, gen int) cx.Node {
	if gen < 1 || !entry.is_element() {
		return entry
	}
	mut e := *entry.element()
	e.attrs = e.attrs.filter(it.name != 'erasure-gen')
	e.attrs << cx.Attribute{
		name:  'erasure-gen'
		value: cx.sv_of(gen.str())
	}
	return cx.mk_element(e)
}

// jrun_erased_entry — the entry `ne` (its tenant, stream and seq) names payload `addr` and
// reads erased: written before the address's latest documents-mode erasure (its
// erasure-gen below the count), or at or before a run-store erasure of it in its stream
fn jrun_erased_entry(store_id int, ne &cx.Element, addr string) bool {
	if g_jrun_erased_n == 0 {
		return false
	}
	n := jrun_docs_gen(store_id, addr)
	if n > 0 && jrn_entry_attr(ne, 'erasure-gen').int() < n {
		return true
	}
	seq := jrn_entry_attr(ne, 'seq').int()
	if seq < 1 {
		return false
	}
	st := jrn_entry_attr(ne, 'stream')
	return jrun_erased_frame(store_id, addr, jrn_entry_attr(ne, 'tenant'), if jrn_is_default(st) {
		''
	} else {
		st
	}, seq)
}

// jrun_erased_list_doc — the durable erased list: `[jrn-erased [p a=<addr> [at t=<tenant>
// s=<stream> q=<seq>] …] …]`, addresses sorted, each address's streams sorted (a [p] with
// no [at] is an earlier build's: every frame present at the load, jrun_erased_settle_old)
fn jrun_erased_list_doc(addrs []string, at map[string]int) cx.Node {
	mut per := map[string][]string{}
	for k, _ in at {
		cut := k.index_u8(1)
		if cut < 0 {
			continue
		}
		a := k[..cut]
		per[a] << k[cut + 1..]
	}
	mut items := []cx.Node{cap: addrs.len}
	for a in addrs {
		mut sks := per[a] or { []string{} }
		sks.sort()
		mut ats := []cx.Node{cap: sks.len}
		for sk in sks {
			t, st := jrun_miss_split(sk)
			ats << cx.mk_element(cx.Element{
				name:  'at'
				attrs: [cx.Attribute{
					name:  't'
					value: cx.sv_of(t)
				}, cx.Attribute{
					name:  's'
					value: cx.sv_of(st)
				}, cx.Attribute{
					name:  'q'
					value: cx.sv_of((at[jrun_erase_key(a, sk)] or { 0 }).str())
				}]
			})
		}
		items << cx.mk_element(cx.Element{
			name:  'p'
			attrs: [cx.Attribute{
				name:  'a'
				value: cx.sv_of(a)
			}]
			items: ats
		})
	}
	return cx.mk_element(cx.Element{
		name:  'jrn-erased'
		items: items
	})
}

// jrun_erased_load — the erased list of a file:// store, read when its run directory is
// rebuilt (store builtins only: no run read, so no re-entry into the directory)
fn jrun_erased_load(store_id int, mut d JrnRunDir) {
	jrun_docs_counts_load(store_id, mut d)
	if d.erase_err != '' {
		return
	}
	h := store_stdlib_builtin_inner('store-get-alias', [jrn_store_handle(store_id),
		jrn_str(jrun_erased_alias)]) or { return }
	if !h.is_string() {
		return
	}
	// the alias is there: a list that cannot be read or parsed fails the load (an empty set
	// would bring every erased payload back)
	t := store_stdlib_builtin_inner('store-get-doc-text', [jrn_store_handle(store_id), h]) or {
		cx.mk_null()
	}
	if !t.is_string() {
		jrun_erased_broken(mut d, 'the list ${h.string_value()} cannot be read')
		return
	}
	doc := cx.parse(t.string_value()) or {
		jrun_erased_broken(mut d, 'the list ${h.string_value()} does not parse')
		return
	}
	if doc.elements.len != 1 || !doc.elements[0].is_element()
		|| doc.elements[0].element().name != 'jrn-erased' {
		jrun_erased_broken(mut d, 'the list ${h.string_value()} is not a [jrn-erased] list')
		return
	}
	for it in doc.elements[0].element().items {
		if !it.is_element() {
			continue
		}
		pe := it.element()
		mut addr := ''
		for a in pe.attrs {
			if a.name == 'a' {
				addr = cx.scalar_value_str_public(a.value)
			}
		}
		if addr == '' {
			continue
		}
		d.erased_put(addr)
		// cx-platform-store#181: where the erasure stands, per stream; none (an earlier
		// build's list) settles as every frame present at this load
		mut n := 0
		for c in pe.items {
			if !c.is_element() || c.element().name != 'at' {
				continue
			}
			ce := c.element()
			mut ten, mut st, mut q := '', '', ''
			for a in ce.attrs {
				match a.name {
					't' { ten = cx.scalar_value_str_public(a.value) }
					's' { st = cx.scalar_value_str_public(a.value) }
					'q' { q = cx.scalar_value_str_public(a.value) }
					else {}
				}
			}
			if q.int() < 1 {
				jrun_erased_broken(mut d, 'the list ${h.string_value()} has an [at] with no seq for ${addr}')
				return
			}
			d.erased_at[jrun_erase_key(addr, jrn_run_key(ten, st))] = q.int()
			n++
		}
		if n == 0 {
			d.erased_old << addr
		}
	}
	if d.erased.len > 0 {
		g_jrun_erased_n++
	}
}

fn jrun_erased_broken(mut d JrnRunDir, why string) {
	d.erase_err = 'the journal erased list (alias ${jrun_erased_alias}): ${why}'
	g_jrun_erased_n++
}

// jrun_entries_head — the newest seq of stream key `skey` (tenant, stream) as its head alias's
// [journal-head seq=] records it (0: none); a laned commit leaves that alias where it was, so
// it counts the entries held outside the run store only
fn jrun_entries_head(ms &MemStore, store_id int, skey string) int {
	cut := skey.index_u8(0)
	if cut < 0 {
		return 0
	}
	mut m := unsafe { ms }
	store_lock_enter(mut m)
	h := store_alias(ms, jrn_head_alias_s(skey[..cut], skey[cut + 1..])) or { '' }
	store_lock_exit(mut m)
	if h == '' {
		return 0
	}
	t := store_stdlib_builtin_inner('store-get-doc-text', [jrn_store_handle(store_id), jrn_str(h)]) or {
		return 0
	}
	if !t.is_string() {
		return 0
	}
	doc := cx.parse(t.string_value()) or { return 0 }
	if doc.elements.len != 1 || !doc.elements[0].is_element()
		|| doc.elements[0].element().name != 'journal-head' {
		return 0
	}
	return jrn_entry_attr(doc.elements[0].element(), 'seq').int()
}

// jrun_erased_settle_old — an erased list an earlier build wrote names addresses only: each
// covers every frame present at this load (cx-platform-store#181 RULING: nothing erased
// comes back at an upgrade) — per stream, its newest seq in the directory just rebuilt or
// in its list alias. The next delete writes the list with these positions.
fn jrun_erased_settle_old(mut ms MemStore, store_id int, mut d JrnRunDir) {
	if d.erased_old.len == 0 && d.erased_at.len == 0 {
		return
	}
	mut heads := map[string]int{}
	for k, st in d.streams {
		for r in st.runs {
			e := r.first_seq + r.count - 1
			if e > (heads[k] or { 0 }) {
				heads[k] = e
			}
		}
	}
	if ms.obj_pack != unsafe { nil } && ms.obj_pack.runs_ok() {
		store_lock_enter(mut ms)
		lists := store_alias_prefixed(ms, jrun_list_alias_pre)
		store_lock_exit(mut ms)
		for p in lists {
			if p.len < 2 {
				continue
			}
			// (cx-platform-store#224 S1: a list's end from its spine, no chunk read)
			lst := jrun_list_open(ms, p[1]) or {
				// (3): a list that cannot be read leaves the old addresses unplaced — fail
				// closed, as an unreadable erased list does
				jrun_erased_broken(mut d, 'the run list ${p[1]} could not be read to place an earlier build\'s erasures: ${err.msg()}')
				return
			}
			_, e := lst.span()
			if e > 0 {
				k := jrn_run_key(lst.tenant, lst.stream)
				if e > (heads[k] or { 0 }) {
					heads[k] = e
				}
			}
		}
	}
	mut changed := d.erased_old.len > 0
	for a in d.erased_old {
		for k, e in heads {
			if e > 0 {
				d.erased_at[jrun_erase_key(a, k)] = e
			}
		}
	}
	d.erased_old = []string{}
	// PRE-READ design-store151q (S1-4): a position past its stream's newest seq named a frame
	// a failed flush took back (the back-out's own rewrite did not happen: a crash, or a
	// failed write) — it comes back to that seq, dropped when the stream holds nothing, so
	// the append retried at that seq is not erased by it
	for k in d.erased_at.keys() {
		cut := k.index_u8(1)
		if cut < 0 {
			continue
		}
		q := d.erased_at[k] or { 0 }
		e := heads[k[cut + 1..]] or { 0 }
		// cx-platform-store#184 bar 3: a stream's entries held outside the run store (a voter
		// that installed an image took them as entries, with no run) are its head too — the
		// position of an erasure there names an entry it holds, not a frame taken back
		if q > e && q <= jrun_entries_head(ms, store_id, k[cut + 1..]) {
			continue
		}
		if q > e {
			if e > 0 {
				d.erased_at[k] = e
			} else {
				d.erased_at.delete(k)
			}
			changed = true
		}
	}
	if !changed {
		return
	}
	// JUDGED design-store151p 15:55 (1): the positions are written before the load answers
	// — kept in memory only, the next load (a reopen, or a reload in this process) would read
	// the old form again and settle it at the new heads, over the appends made since
	if ms.read_only || ms.backend == 'mem' {
		return
	}
	mut all := d.erased.keys()
	all.sort()
	h, perr := jrn_store_put_doc_err(store_id, jrun_erased_list_doc(all, d.erased_at))
	if h == '' {
		why := if e := perr { render_canonical(e) } else { 'the put answered no address' }
		jrun_erased_broken(mut d, 'the settled list could not be written: ${why}')
		return
	}
	old := jrn_store_get_alias(store_id, jrun_erased_alias) or { '' }
	if aerr := jrn_store_set_alias(store_id, jrun_erased_alias, h) {
		jrun_erased_broken(mut d, 'the settled list could not be named: ${render_canonical(aerr)}')
		return
	}
	if old != '' && old != h {
		// cx-platform-store#225 S1: through the funnel, as the put and the alias above: a first
		// jrn_run_dir touch from a read path holds no op-lock, and an unlocked delete on a file
		// store races the background fold worker's commit
		store_stdlib_builtin('store-delete-doc', [jrn_store_handle(store_id), jrn_str(old)]) or {
			cx.mk_null()
		}
	}
}

// ── the erased bytes leave disk (cx-platform-store#176 item 1) ────────────────
//
// The store compaction (store_cxpack_compact), the event that drops a deleted document's
// bytes from the packs, first re-seals every sealed run object that holds an erased
// payload's text: a new run object with those frames in the erased form (THE BYTES version
// 2, journal_run.v), its key in the stream's run list (and the P5 catalog), the old object
// and the old list deleted. The compaction then folds only what is live, so the old object
// is off disk when it returns. A seal writes a frame already erased in that form from the
// start (jrun_splice_record), and the active log's run record leaves disk at the rotation
// after the seal. The erased list stays the readers' authority.

// jrun_reseal_run — the run object `key` with every frame whose payload is in `erased`
// in the erased form: its new key, or `key` when none was
fn jrun_reseal_run(mut ms MemStore, key string, erased map[string]bool, at map[string]int) !string {
	run := jrun_sealed_read(ms, key)!
	mut hit := false
	mut frames := []JrnRunFrame{cap: run.frames.len}
	skey := jrn_run_key(run.tenant, run.stream)
	for i, f in run.frames {
		if f.erased == '' {
			addr := jrun_payload_addr(f.payload)
			// cx-platform-store#181: only a frame at or before its address's erasure
			if addr in erased && jrun_cover(at, addr, skey, run.first_seq + i) {
				frames << JrnRunFrame{
					actor:     f.actor
					authority: f.authority
					ts:        f.ts
					hash:      f.hash
					erased:    addr
				}
				hit = true
				continue
			}
		}
		frames << f
	}
	if !hit {
		return key
	}
	nr := JrnRun{
		tenant:    run.tenant
		stream:    run.stream
		algo:      run.algo
		first_seq: run.first_seq
		prev_hash: run.prev_hash
		frames:    frames
	}
	return store_put_blob_local(mut ms, jrun_blob_encode(jrn_run_encode(&nr)!))!
}

// the erased set probed against run filters at most this large (journal_run_miss.v)
const jrun_reseal_probe_max = 1024

// READ only in the product (a test's count): run objects the reseal did not read
__global g_jrun_reseal_skipped = u64(0)

// jrun_erase_reseal — the compaction's first step (caller holds the op-lock): every run
// object holding an erased payload's text re-sealed, its rows moved to the new object, the
// old object and the old lists deleted (so the compaction's fold leaves them out)
fn jrun_erase_reseal(mut ms MemStore) ! {
	if g_jrun_erased_n == 0 || ms.root == '' || ms.read_only || ms.obj_pack == unsafe { nil }
		|| !ms.obj_pack.runs_ok() {
		return
	}
	ids := jrun_store_ids(ms)
	if ids.len == 0 {
		return
	}
	mut dir := jrn_run_dir(ids[0], true)
	dir.mu.rlock()
	erased := dir.erased.clone()
	erased_at := dir.erased_at.clone()
	broken := dir.erase_err
	dir.mu.runlock()
	if erased.len == 0 || broken != '' {
		return
	}
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	// every list (and a P5 catalog): each row's object re-sealed once
	mut names := store_alias_names(ms).filter(it.starts_with(jrun_list_alias_pre))
	names.sort()
	if _ := store_alias(ms, jrun_catalog_alias) {
		names << jrun_catalog_alias
	}
	mut remap := map[string]string{}
	// cx-platform-store#180: a run object whose address filter answers "no" for every erased
	// address holds none of their frames (a filter holds a key for each frame, the erased form's
	// too): it is not read. Probed while the erased set is small beside a run (each probe
	// decodes one bucket); past that every run is read as before
	mut ekeys := []u32{}
	if erased.len <= jrun_reseal_probe_max {
		for a, _ in erased {
			ekeys << jrun_miss_key(a) or {
				ekeys.clear()
				break
			}
		}
	}
	mut mc := JrunMissCtx{}
	for nm in names {
		lkey := store_alias(ms, nm) or { continue }
		lst := jrun_list_open(ms, lkey)!
		if !lst.spined {
			// a list in the catalog's form (or the P5 catalog): written whole, as before
			out, changed := jrun_reseal_rows(mut ms, lst.flat, erased, erased_at, ekeys, mut
				remap, mut mc)!
			if !changed {
				continue
			}
			g_jrun_list_rows_put += u64(out.len)
			key := store_put_blob_local(mut ms, jrun_cat_encode(out))!
			store_alias_set_local(mut ms, nm, key)
			if key != lkey {
				store_delete_local(mut ms, lkey)
			}
			continue
		}
		// cx-platform-store#224 S1: each chunk read; the chunks a re-sealed run changes are
		// written again (and the spine), the others stand
		mut spine := []JrunSpineRow{cap: lst.spine.len}
		mut gone := []string{}
		mut any := false
		for c in lst.spine {
			rows := jrun_chunk_rows(ms, c.key)!
			out, changed := jrun_reseal_rows(mut ms, rows, erased, erased_at, ekeys, mut
				remap, mut mc)!
			if !changed {
				spine << c
				continue
			}
			any = true
			gone << c.key
			jrun_chunks_put(mut ms, out, mut spine)!
		}
		if !any {
			continue
		}
		jrun_list_commit(mut ms, nm, lkey, lst.tenant, lst.stream, spine, gone)!
	}
	if mc.wb.len > 0 {
		jrun_miss_side_put(mut ms, mc.wb) // the filters the probe built from run objects
	}
	mut moved := map[string]string{}
	for old, nk in remap {
		if nk != old {
			moved[old] = nk
			store_delete_local(mut ms, old)
		}
	}
	if moved.len == 0 {
		return
	}
	// the directory's refs name the new objects; the frames it holds decoded and its list
	// cache are let go (file://: read again on need)
	dir.mu.lock()
	for k in dir.streams.keys() {
		mut st := dir.streams[k] or { continue }
		for i in 0 .. st.runs.len {
			mut r := st.runs[i]
			if nk := moved[r.sealed] {
				r.sealed = nk
				r.run = unsafe { nil }
			}
		}
	}
	for i in 0 .. dir.lru.len {
		mut l := dir.lru[i]
		l.run = unsafe { nil }
	}
	dir.lru = []&JrnRunRef{}
	dir.f1_let_go()
	dir.lkey = ''
	dir.lrows = []JrunSealed{}
	dir.lspine = []JrunSpineRow{}
	dir.lchunk = ''
	dir.mu.unlock()
	for id in ids[1..] {
		jrn_run_dir_drop(id)
	}
	// cx-platform-store#180: the sidecars naming the old objects written without them (the
	// fold below then leaves their old sidecar blobs out too)
	jrun_miss_side_sweep(mut ms)
}

// jrun_reseal_rows — `rows` with each run that holds an erased payload re-sealed once
// (`remap`: a run already re-sealed by an earlier list's row); true when a row's run moved
fn jrun_reseal_rows(mut ms MemStore, rows []JrunSealed, erased map[string]bool, erased_at map[string]int, ekeys []u32, mut remap map[string]string, mut mc JrunMissCtx) !([]JrunSealed, bool) {
	mut out := []JrunSealed{cap: rows.len}
	mut changed := false
	for r in rows {
		mut nk := remap[r.key] or { '' }
		if nk == '' {
			mut skip := false
			if ekeys.len > 0 && r.count > 0 {
				if f := jrun_miss_sealed(ms, r.key, r.first_seq, r.first_seq + r.count - 1, mut
					mc)
				{
					skip = !ekeys.any(f.has(it))
				}
			}
			if skip {
				g_jrun_reseal_skipped++
				nk = r.key
			} else {
				nk = jrun_reseal_run(mut ms, r.key, erased, erased_at)!
			}
			remap[r.key] = nk
		}
		if nk != r.key {
			out << JrunSealed{
				...r
				key: nk
			}
			changed = true
		} else {
			out << r
		}
	}
	return out, changed
}
