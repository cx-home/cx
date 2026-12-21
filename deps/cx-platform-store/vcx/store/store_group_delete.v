module store

import code { is_err_value, mk_err, render_canonical }
import cx

// store_group_delete.v — https://github.com/cx-home/cx-platform-store/issues/179: delete-doc
// on a store a replication group serves erases on every voter, not on the serving node alone.
//
// A group's voters each apply the group's journal appends to their own store
// (GroupServe.apply_one), so each voter's store holds every payload. A `[delete hash=]` on a
// mount that a data group of this daemon serves is therefore not run on this node's store:
// it is proposed as one `[payload-delete hash=]` entry into the log of every data group the
// mount serves (the placement group holds no payload), at that group's leaseholder. Every
// voter applies the entry in log order the way the serving node did before — store-delete-doc
// on its own store: a document's tombstone, or a laned payload's erasure
// (journal_run_erase.v) — so a voter that was down applies it when it catches up from the
// log, and a voter that becomes the serving node answers the payload erased. The bytes then
// leave each voter's disk as they leave the serving node's (#176: at the compaction that
// drops them). The answer is the serving node's own apply: `deleted=true` when its store
// held the payload in any of the groups.
//
// A payload the serving node's store does not hold (never appended, or deleted before) is held
// by no voter — each applies the same log — so its delete answers `deleted=false` and
// proposes nothing: a retried delete does not grow the log. The answer `deleted=true` comes
// from the serving node's apply, which follows the entry's commit (the group's quorum).
//
// When a voter applies the entry it cuts its own group log up to it and rewrites the log
// file at once (cut_for_delete): the log entry that appended the event carries its bytes,
// and a quiet group would otherwise keep them for good. The serving node answers once its
// own rewrite is on media. A backup taken before the delete still holds the payload until it
// is expired (the PITR copy is out of this issue).
//
// A voter behind a cut (this one, or the 4,096-entry compaction) catches up from an image,
// which names heads only: each voter keeps the group's deleted addresses
// (cx-group/deleted/<group>), the image and the group-image-now answer carry them, and the
// install deletes each one it has not recorded (apply_deleted).
//
// A daemon that is not the leaseholder of every such group refuses with the leaseholder's
// url (E_XSP_STORE_NOT_LEASEHOLDER), proposing nothing; the client deletes there. An append
// pays nothing for this: the apply compares one more entry name.

const grp_payload_delete = 'payload-delete'
// cx-platform-store#182: the wire's `[erase hash=]` (§7b.1, the document-level lawful shred) on
// a mount a data group serves travels the group log the same way, as one
// `[payload-erase hash= tombstone=]` entry carrying the tombstone the leaseholder built (the
// address's root, at, the session principal as actor, authority, request): every voter records
// the same [erased …] tombstone with the same T + E records, and erases a laned payload as
// delete-doc does. The other removals that would act on this node's store alone — SQL DELETE
// and UPDATE (pgwire and the store-sql builtin), the profile / gRPC delete — are refused on
// such a store with an error that names delete-doc (grp_removal_refusal), before anything is
// written.
const grp_payload_erase = 'payload-erase'
// every address the group deleted with the group index of its newest delete, space-separated
// `<address>@<index>`, once per address: one alias per group on each voter (group bookkeeping,
// like the applied index); grows with deleted addresses, never with appends
const grp_deleted_alias = 'cx-group/deleted/'

// ── the deleted set: a map in memory, append-only chunks on disk (cx-platform-store#185) ──
//
// A group's deleted set is a map on the voter's store (MemStore.grp_del: address -> its newest
// delete's group index), loaded once in a process at the first add or lookup. On disk it is
// append-only chunks of at most 128 entries, cx-group/deletedc/<group>/<k> (k from 0), each the
// list's `<address>@<index>` text: an add rewrites the last chunk only (at most ~10 KB put,
// whatever came before) and starts a new one when it is full; an address deleted again is
// appended again and the load keeps the larger index. The one list alias an older build wrote
// (cx-group/deleted/<group>) is read at the load beside the chunks and never rewritten. A lookup
// is a map read; the image's [deleted] text is written from the map, by index and then address
// (the list's order: a repeated delete moved its address to the end). Every grp_del_* call runs
// under the store's op lock: the apply paths (apply_payload_delete, apply_payload_erase,
// apply_deleted) inside their flush hold, which holds the lock to its release; deleted_list and
// the image builder in store_group_compact.v under store_lock_enter. A path that replaces a live
// store's aliases wholesale drops the maps (store_cxpack_replay, store_cxpack_refs_install,
// store_swap_read_view); the cold tier's adoption moves aliases without changing a value and
// keeps them. An older build opening a store this build wrote reads only its old list alias.

const grp_del_chunk_max = 128

@[heap]
struct GrpDelSet {
mut:
	at     map[string]u64
	nchunk int      // chunks on disk: c0 .. c<nchunk - 1>
	last   []string // the last chunk's entries
	dirty  bool     // the last chunk has entries not written yet (an install)
}

// the chunks' own prefix: a chunk's name is never an old list alias (cx-group/deleted/<name>),
// whatever '/' a group's name holds; and k is the name's last segment, digits only, so two
// groups' chunks never share a name
const grp_deleted_chunk_alias = grp_local_alias_prefix + 'deletedc/'

// grp_del_chunk_key — the alias of chunk `k` of `group`'s deleted set
fn grp_del_chunk_key(group string, k int) string {
	return grp_deleted_chunk_alias + group + '/${k}'
}

fn grp_del_take(mut s GrpDelSet, text string) []string {
	mut its := []string{}
	for it in text.split(' ') {
		if it == '' {
			continue
		}
		a, i := grp_deleted_split(it)
		if i >= (s.at[a] or { 0 }) {
			s.at[a] = i
		}
		its << it
	}
	return its
}

// grp_del_load — `group`'s deleted set on store `ms`, read once in a process: the old list
// alias, then chunks c0, c1, … up to the first one missing
fn grp_del_load(mut ms MemStore, group string) &GrpDelSet {
	if s := ms.grp_del[group] {
		return s
	}
	mut s := &GrpDelSet{}
	if old := store_alias(ms, grp_deleted_alias + group) {
		grp_del_take(mut s, old)
	}
	for {
		t := store_alias(ms, grp_del_chunk_key(group, s.nchunk)) or { break }
		s.last = grp_del_take(mut s, t)
		s.nchunk++
	}
	ms.grp_del[group] = s
	return s
}

// grp_del_at — the index of `addr`'s newest delete in `group` (0: none): a map read
fn grp_del_at(mut ms MemStore, group string, addr string) u64 {
	s := grp_del_load(mut ms, group)
	return s.at[addr] or { 0 }
}

// grp_del_put — `addr` deleted in `group` at `index` (its newest delete); an index not past
// the recorded one changes nothing. With `write` the last chunk is put now (a delete); without,
// at grp_del_flush (an install). A chunk that fills is put as it fills. The caller holds a
// flush hold.
fn grp_del_put(mut ms MemStore, group string, addr string, index u64, write bool) {
	mut s := grp_del_load(mut ms, group)
	if old := s.at[addr] {
		if old >= index {
			return
		}
	}
	s.at[addr] = index
	if s.nchunk == 0 || s.last.len >= grp_del_chunk_max {
		s.nchunk++
		s.last = []string{cap: grp_del_chunk_max}
	}
	s.last << '${addr}@${index}'
	if write || s.last.len >= grp_del_chunk_max {
		store_alias_set_local(mut ms, grp_del_chunk_key(group, s.nchunk - 1), s.last.join(' '))
		s.dirty = false
	} else {
		s.dirty = true
	}
}

// grp_del_flush — the last chunk an install added to, put once
fn grp_del_flush(mut ms MemStore, group string) {
	mut s := grp_del_load(mut ms, group)
	if s.dirty && s.nchunk > 0 {
		store_alias_set_local(mut ms, grp_del_chunk_key(group, s.nchunk - 1), s.last.join(' '))
		s.dirty = false
	}
}

struct GrpDelEnt {
	addr string
	at   u64
}

// grp_del_list — `group`'s deleted set as the list's text (an image's [deleted]), from the map
fn grp_del_list(mut ms MemStore, group string) string {
	s := grp_del_load(mut ms, group)
	if s.at.len == 0 {
		return ''
	}
	mut ents := []GrpDelEnt{cap: s.at.len}
	mut n := 0
	for a, i in s.at {
		ents << GrpDelEnt{a, i}
		n += a.len + 22
	}
	ents.sort_with_compare(fn (x &GrpDelEnt, y &GrpDelEnt) int {
		if x.at != y.at {
			return if x.at < y.at { -1 } else { 1 }
		}
		return if x.addr < y.addr {
			-1
		} else if x.addr > y.addr {
			1
		} else {
			0
		}
	})
	mut sb := []u8{cap: n}
	for i, e in ents {
		if i > 0 {
			sb << ` `
		}
		unsafe { sb.push_many(e.addr.str, e.addr.len) }
		sb << `@`
		d := e.at.str()
		unsafe { sb.push_many(d.str, d.len) }
	}
	return sb.bytestr()
}

// grp_deleted_split — one `<address>@<index>` of a deleted list (index 0: no index given)
fn grp_deleted_split(it string) (string, u64) {
	cut := it.last_index('@') or { return it, u64(0) }
	return it[..cut], it[cut + 1..].u64()
}

// grp_deleted_at — the index `list` records for `hash` (0: not recorded, or with no index)
fn grp_deleted_at(list string, hash string) u64 {
	for it in list.split(' ') {
		a, i := grp_deleted_split(it)
		if a == hash {
			return i
		}
	}
	return 0
}

// grp_deleted_el — an image's [deleted "<addresses>"]
fn grp_deleted_el(list string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'deleted'
		items: [cx.mk_string(list)]
	})
}

// grp_erasures_el — an image's [erasures "<address>=<count> …"]: the documents-mode
// erasure counts of the deleted list's addresses (cx-platform-store#181 (S2-3))
fn grp_erasures_el(store_id int, list string) ?cx.Node {
	t := jrun_docs_counts_text(store_id, grp_deleted_addrs(list))
	if t == '' {
		return none
	}
	return cx.mk_element(cx.Element{
		name:  'erasures'
		items: [cx.mk_string(t)]
	})
}

// grp_image_erased_at — the [jrn-erased] positions an image or a group-image-now answer carries
fn grp_image_erased_at(img cx.Element) ?cx.Element {
	for it in img.items {
		if it.is_element() && it.element().name == 'jrn-erased' {
			return *it.element()
		}
	}
	return none
}

// grp_deleted_addrs — the addresses of a deleted list
fn grp_deleted_addrs(list string) []string {
	mut addrs := []string{}
	for it in list.split(' ') {
		if it != '' {
			a, _ := grp_deleted_split(it)
			addrs << a
		}
	}
	return addrs
}

// grp_image_erasures — the erasure counts an image or a group-image-now answer carries
fn grp_image_erasures(img cx.Element) string {
	return grp_image_now_text(img, 'erasures').trim_space()
}

// grp_image_deleted — the deleted list an image or a group-image-now answer carries ('' for
// none, or an image of an earlier build)
fn grp_image_deleted(img cx.Element) string {
	return grp_image_now_text(img, 'deleted').trim_space()
}

// deleted_list — the group's deleted list on this voter
fn (mut gs GroupServe) deleted_list(group string) string {
	mut gj := gs.journals[group] or { return '' }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return '' }
	j, _, ok := jrn_get_open(h)
	if !ok {
		return ''
	}
	mut ms := store_lookup(j.store_id) or { return '' }
	store_lock_enter(mut ms)
	defer {
		store_lock_exit(mut ms)
	}
	return grp_del_list(mut ms, group)
}

// group_store_id — the store id of the group's journal on this voter (-1: none)
fn (mut gs GroupServe) group_store_id(group string) int {
	mut gj := gs.journals[group] or { return -1 }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach() or { return -1 }
	j, _, ok := jrn_get_open(h)
	if !ok {
		return -1
	}
	return j.store_id
}

// apply_deleted — a voter about to catch up from an image (take_image_locked, BEFORE the
// streams are taken; caller holds gj.mu): every address of the image's deleted list whose
// newest delete is past this voter's applied index, and that this voter has not recorded at
// that index or a later one, is deleted from its store and recorded with that index. A voter
// behind a cut never applies the [payload-delete] entries the cut dropped; it would
// otherwise keep a payload it took before the delete. Before the streams:
// a payload appended again after its delete is taken back with them, as its peers hold it
// (JUDGED design-store151p 13:59 ET 12-10, arms A and B).
fn (mut gs GroupServe) apply_deleted(group string, h cx.Node, list string, counts string, positions ?cx.Element) ! {
	if list == '' {
		return
	}
	j, _, ok := jrn_get_open(h)
	if !ok {
		return
	}
	mut ms := store_lookup(j.store_id) or { return }
	store_flush_hold(mut ms)
	applied := (store_alias(ms, grp_applied_alias + group) or { '0' }).u64()
	for it in list.split(' ') {
		if it == '' {
			continue
		}
		a, at := grp_deleted_split(it)
		if at <= applied && at != 0 {
			continue
		}
		// an install that stopped after this flush and after a stream chunk landed left the
		// applied index where it was: the address it recorded then is not deleted again — the
		// stream that carried a payload appended again is at its head and is not retaken
		// (JUDGED design-store151p 14:05 ET 12-10, arm C)
		if at != 0 && grp_del_at(mut ms, group, a) >= at {
			continue
		}
		// cx-platform-store#181 PRE-READ 3 (S2-5): a delete that failed (its erasure could
		// not be written) fails the install — the voter would read the sequence as P
		dr := store_stdlib_builtin_inner('store-delete-doc', [jrn_store_handle(j.store_id),
			store_str(a)]) or { cx.mk_null() }
		if is_err_value(dr) {
			store_flush_release(mut ms) or {}
			return error('group ${group}: the image\'s delete of ${a} failed: ${render_canonical(dr)}')
		}
		grp_del_put(mut ms, group, a, at, false)
	}
	// cx-platform-store#181 (S2-3): each address's documents-mode erasure count as the
	// serving node holds it — the entries the image carries were stamped with it
	for it in counts.split(' ') {
		cut := it.last_index('=') or { continue }
		jrun_docs_erase_raise(j.store_id, it[..cut], it[cut + 1..].int()) or {
			store_flush_release(mut ms) or {}
			return error('group ${group}: the image\'s erasure count of ${it[..cut]} was not written: ${err.msg()}')
		}
	}
	// and each address's run-store positions (the frames the streams bring are erased as
	// the serving node's are)
	if ae := positions {
		jrun_erased_merge(j.store_id, ae) or {
			store_flush_release(mut ms) or {}
			return error('group ${group}: the image\'s erased positions were not written: ${err.msg()}')
		}
	}
	grp_del_flush(mut ms, group)
	ms.flush_dirty = true
	store_note_commit_level(mut ms, .full)
	store_flush_release(mut ms) or {
		return error('group ${group}: the image\'s deletes did not flush: ${err.msg()}')
	}
}

// mount_data_groups — the data groups of this daemon whose store is mount `mount`, sorted
fn (mut gs GroupServe) mount_data_groups(mount string) []string {
	gs.cmu.@lock()
	mut out := []string{}
	for name, g in gs.cfgs {
		if g.mount == mount && name != grp_placement_group {
			out << name
		}
	}
	gs.cmu.unlock()
	out.sort()
	return out
}

// grp_delete_holds — the mount's store holds `hash` as a document, or as a laned payload not
// erased (the store's lock held by the caller)
fn grp_delete_holds(local cx.Node, guard &MemStore, hash string) bool {
	if guard != unsafe { nil } && store_doc_present(guard, hash) {
		return true
	}
	sid := store_handle_of(local) or { return false }
	return jrun_erase_err(sid) == '' && jrun_holds_unerased(sid, hash, jrun_erase_floor(sid, hash))
}

// sx_group_delete_locked serves `[delete hash=]` on a mount data groups serve (the mount's
// store lock held by the caller): refused off the leaseholder; false when the store holds
// no such payload; else the [payload-delete …] proposed into each group's log (off the server's and the store's locks),
// the answer once each applied here
fn sx_group_delete_locked(mut srv StoreXspServer, mut c SxConn, stream i64, hash string, groups []string, local cx.Node, guard &MemStore) {
	mut gs := srv.groups
	if sx_group_removal_refused_locked(mut srv, mut c, stream, groups) {
		return
	}
	// every voter applies the same log, so a payload this leaseholder's store does not hold
	// no voter holds: false, and the log does not grow
	if !grp_delete_holds(local, guard, hash) {
		sx_reply_locked(mut srv, c.id, stream, '[delete-result hash="${hash}" deleted=false]')
		return
	}
	data := render_canonical(cx.mk_element(cx.Element{
		name:  grp_payload_delete
		attrs: [cx.Attribute{
			name:  'hash'
			value: cx.sv_of(hash)
		}]
	})).bytes()
	conn_id := c.id
	spawn grp_delete_wait(mut srv, mut gs, groups, data, hash, conn_id, stream, false)
}

// sx_group_removal_refused_locked — a removal on a group-served mount is refused (and answered)
// when this daemon does not hold every data group of the mount, or its clock is out of bounds
fn sx_group_removal_refused_locked(mut srv StoreXspServer, mut c SxConn, stream i64, groups []string) bool {
	mut gs := srv.groups
	for group in groups {
		g := gs.group_cfg(group) or { XspGroup{} }
		st := gs.host.status(group) or {
			sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
				'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
			return true
		}
		if r := grp_clock_refusal(mut gs, g) {
			sx_error_locked(mut srv, c.id, stream, r)
			return true
		}
		if !st.leaseholder {
			sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
			return true
		}
	}
	return false
}

// sx_group_erase_doc_locked serves `[erase hash=]` on a mount data groups serve (the mount's store
// lock held by the caller; cx-platform-store#182): refused off the leaseholder; an address this
// store already records erased answers `erased=false deduped=true` and proposes nothing; else
// one [payload-erase hash= tombstone=] proposed into each group's log, answered once each
// applied here
fn sx_group_erase_doc_locked(mut srv StoreXspServer, mut c SxConn, stream i64, hash string, tomb string, groups []string, local cx.Node, guard &MemStore) {
	mut gs := srv.groups
	if sx_group_removal_refused_locked(mut srv, mut c, stream, groups) {
		return
	}
	// cx-platform-store#184 bar 3: a payload appended again after the erase (a laned frame
	// past it) is no dedup — the erase goes to the group and erases it too
	if hash in guard.erased && !grp_delete_holds(local, guard, hash) {
		sx_reply_locked(mut srv, c.id, stream, '[erase-result hash="${hash}" erased=false deduped=true]')
		return
	}
	data := render_canonical(cx.mk_element(cx.Element{
		name:  grp_payload_erase
		attrs: [cx.Attribute{
			name:  'hash'
			value: cx.sv_of(hash)
		}, cx.Attribute{
			name:  'tombstone'
			value: cx.sv_of(tomb)
		}]
	})).bytes()
	conn_id := c.id
	spawn grp_delete_wait(mut srv, mut gs, groups, data, hash, conn_id, stream, true)
}

// grp_removal_refusal — the refusal of a removal that would act on this node's store alone,
// when a data group serves the store `local` (cx-platform-store#182); none otherwise. `what`
// names the removal (SQL DELETE, the profile delete, …)
fn grp_removal_refusal(local cx.Node, what string) ?cx.Node {
	ms := store_for_guard(local) or { return none }
	if ms.group_served == '' {
		return none
	}
	return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${what} on a store replication group `${ms.group_served}` serves would remove on this node only, and the group\'s other voters would keep the bytes — remove the document with delete-doc (the wire\'s [delete hash=]), which travels the group log to every voter')
}

// grp_delete_wait proposes the delete into each group's log in turn and answers
// [delete-result hash= deleted=] once every one applied on this node
fn grp_delete_wait(mut srv StoreXspServer, mut gs GroupServe, groups []string, data []u8, hash string, conn_id int, stream i64, erase bool) {
	mut deleted := false
	for group in groups {
		res := gs.host.propose_stamped(group, data, grp_append_timeout(), GrpHlc{}) or {
			msg := err.msg()
			srv.mu.lock()
			if msg.starts_with('not-leaseholder') {
				lead := msg.all_after('not-leaseholder ').u32()
				sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(gs.group_cfg(group) or {
					XspGroup{}
				}, lead))
			} else {
				sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group,
					'E_XSP_STORE_GROUP: ${msg}'))
			}
			srv.mu.unlock()
			return
		}
		doc := cx.parse(res) or { cx.Document{} }
		if doc.elements.len == 1 && is_err_value(doc.elements[0]) {
			srv.mu.lock()
			sx_error_locked(mut srv, conn_id, stream, doc.elements[0])
			srv.mu.unlock()
			return
		}
		if res == 'true' {
			deleted = true
		}
	}
	// the cut each apply made is on media before the answer: this node's group log no longer
	// holds the deleted event (cut_for_delete)
	mut host := gs.host
	if deleted && !host.erase_wait(grp_append_timeout()) {
		srv.mu.lock()
		sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: the delete of ${hash} applied, and this daemon\'s group log was not rewritten through it within ${grp_append_timeout()}'))
		srv.mu.unlock()
		return
	}
	srv.mu.lock()
	if erase {
		// the wire's erase answers in its own shape (§5.0): erased=true once the tombstone landed
		// here; an address this node recorded erased meanwhile is a dedup
		if deleted {
			sx_reply_locked(mut srv, conn_id, stream, '[erase-result hash="${hash}" erased=true]')
		} else {
			sx_reply_locked(mut srv, conn_id, stream, '[erase-result hash="${hash}" erased=false deduped=true]')
		}
	} else {
		sx_reply_locked(mut srv, conn_id, stream, '[delete-result hash="${hash}" deleted=${deleted}]')
	}
	srv.mu.unlock()
}

// grp_is_payload_delete — a log entry's append is a [payload-delete …] (a prefix compare
// past the stamp: an append's apply pays nothing more)
fn grp_is_payload_delete(data []u8) bool {
	return grp_entry_is(data, '[payload-delete ')
}

// grp_is_payload_erase — a log entry's append is a [payload-erase …] (cx-platform-store#182)
fn grp_is_payload_erase(data []u8) bool {
	return grp_entry_is(data, '[payload-erase ')
}

// grp_entry_is — the entry's body (past its stamp line) starts with `want`
fn grp_entry_is(data []u8, want string) bool {
	mut at := 0
	if data.len > 0 && data[0] == `@` {
		for at < data.len && data[at] != `\n` {
			at++
		}
		at++
	}
	if data.len - at < want.len {
		return false
	}
	for i in 0 .. want.len {
		if data[at + i] != want[i] {
			return false
		}
	}
	return true
}

// cut_for_delete — after a voter applied the delete at `index` + 1: its store made durable
// (the group log is its write-ahead log), the group's log cut through `index` — every entry
// before the delete, the append that carried the event among them; the delete's own entry
// (the address alone) stays, so a voter that has every entry before it still reads it from
// the log — and the
// log file rewritten at once (GroupHost.erase_ask) — the appended event's bytes leave this
// voter's group log now, not at the 4,096-entry compaction (RULING design-store151o 10:14
// ET 12-10). A voter behind the cut catches up from the image, which names heads only.
fn (mut gs GroupServe) cut_for_delete(group string, index u64) {
	mut host := gs.host
	if host == unsafe { nil } {
		return
	}
	mut gj := gs.journals[group] or { return }
	gj.mu.@lock()
	h := gj.attach() or {
		gj.mu.unlock()
		return
	}
	j, _, ok := jrn_get_open(h)
	if !ok {
		gj.mu.unlock()
		return
	}
	mut ms := store_lookup(j.store_id) or {
		gj.mu.unlock()
		return
	}
	store_flush_hold(mut ms)
	ms.flush_dirty = true
	store_note_commit_level(mut ms, .full)
	store_flush_release(mut ms) or {
		gj.mu.unlock()
		if !host.quiet {
			eprintln('cx store-serve[group]: group ${group} delete at ${index}: store flush failed, the log is not cut: ${err.msg()}')
		}
		return
	}
	gj.mu.unlock()
	host.compact(group, index) or {
		if !host.quiet {
			eprintln('cx store-serve[group]: group ${group} delete at ${index}: cut: ${err.msg()}')
		}
	}
	host.erase_ask()
}

// apply_payload_delete — a voter applies [payload-delete hash=]: store-delete-doc on its own
// store, under the store's lock with the group's applied index (as an append applies); it
// answers the delete's own answer (true / false, or its error)
fn (mut gs GroupServe) apply_payload_delete(group string, e GrpEntry, req cx.Element, h cx.Node) string {
	j, _, ok := jrn_get_open(h)
	if !ok {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: journal closed'))
	}
	mut ms := store_lookup(j.store_id) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store gone'))
	}
	hash := req.attr('hash')
	store_flush_hold(mut ms)
	r := store_stdlib_builtin_inner('store-delete-doc', [jrn_store_handle(j.store_id),
		store_str(hash)]) or { mk_err(sx_err_group, 'group ${group}: delete-doc answered nothing') }
	// the group's deleted list: an image carries it to a voter behind a cut
	grp_del_put(mut ms, group, hash, e.index, true)
	gs.rid_slot(mut ms, group, e.index, '')
	gs.stamp_slot(mut ms, group, e.index, []string{}, GrpHlc{})
	store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
	ms.flush_dirty = true
	grp_apply_release(mut ms) or {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: store flush failed: ${err.msg()}'))
	}
	return render_canonical(r)
}

// apply_payload_erase — a voter applies [payload-erase hash= tombstone=] (cx-platform-store#182):
// a laned payload's frames erased first as delete-doc erases them (journal_run_erase.v; a
// failure there changes nothing, cx-platform-store#184), then the leaseholder's tombstone
// recorded on its own store as the wire's erase records it (store_erase_doc_local, then the
// T + E records in one append), and the address in the group's deleted list
// (an image carries it to a voter behind a cut), under the store's lock with the group's applied
// index; it answers true when the tombstone landed here, false when this store already recorded
// the address erased
fn (mut gs GroupServe) apply_payload_erase(group string, e GrpEntry, req cx.Element, h cx.Node) string {
	j, _, ok := jrn_get_open(h)
	if !ok {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: journal closed'))
	}
	mut ms := store_lookup(j.store_id) or {
		return render_canonical(mk_err(sx_err_group, 'group ${group}: store gone'))
	}
	hash := req.attr('hash')
	tomb := req.attr('tombstone')
	store_flush_hold(mut ms)
	// a laned payload is no document: its frames are erased as delete-doc erases them
	// (journal_run_erase.v); asked only when the run store holds it unerased, as the
	// leaseholder's delete asks (grp_delete_holds). FIRST, before the tombstone is recorded in
	// memory: a laned erase that fails leaves this store as it was, so the entry applied again
	// does the whole erase (cx-platform-store#184 — recorded first, the apply applied again
	// answered 'already erased' and the frames stayed readable)
	// (cx-platform-store#184 bar 3: asked when the address is recorded erased as well — a
	// payload appended again after the erase is a frame past it, and the erase covers it; a
	// re-apply of a done erase finds no frame past the erasure and asks nothing more)
	sid := j.store_id
	mut laned := false
	if jrun_erase_err(sid) == '' && jrun_holds_unerased(sid, hash, jrun_erase_floor(sid, hash)) {
		laned = jrun_erase_payload(sid, hash) or {
			grp_apply_release(mut ms) or {}
			return render_canonical(mk_err(sx_err_group,
				'group ${group}: the erase of ${hash}\'s laned payload failed: ${err.msg()}'))
		}
	}
	// the documents mode: the address's erasure count up and durable before the document goes,
	// as delete-doc's (cx-platform-store#184 bar 3); taken back when the erase does not land
	store_lock_enter(mut ms)
	jsid, jbefore := jrun_docs_erase_doc(ms, sid, hash) or {
		store_lock_exit(mut ms)
		grp_apply_release(mut ms) or {}
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: the erasure count of ${hash} was not written: ${err.msg()}'))
	}
	landed := store_erase_doc_local(mut ms, hash, tomb)
	if landed {
		store_append(mut ms, store_tombstone_record(hash) + store_erase_record(hash, tomb)) or {
			if jsid >= 0 {
				jrun_docs_erase_undo(jsid, hash, jbefore)
			}
			store_lock_exit(mut ms)
			grp_apply_release(mut ms) or {}
			return render_canonical(mk_err(sx_err_group,
				'group ${group}: the erase of ${hash} did not persist: ${err.msg()}'))
		}
	} else if jsid >= 0 {
		jrun_docs_erase_undo(jsid, hash, jbefore)
	}
	store_lock_exit(mut ms)
	grp_del_put(mut ms, group, hash, e.index, true)
	gs.rid_slot(mut ms, group, e.index, '')
	gs.stamp_slot(mut ms, group, e.index, []string{}, GrpHlc{})
	store_alias_set_local(mut ms, grp_applied_alias + group, '${e.index}')
	ms.flush_dirty = true
	grp_apply_release(mut ms) or {
		return render_canonical(mk_err(sx_err_group,
			'group ${group}: store flush failed: ${err.msg()}'))
	}
	return if landed || laned { 'true' } else { 'false' }
}
