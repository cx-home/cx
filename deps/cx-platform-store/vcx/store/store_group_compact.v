module store

import cx
import os
import encoding.hex
import code { is_err_value, mk_err, render_canonical }

// store_group_compact.v — distributed_store.md §5.2 Compaction and "An image
// plus the log after it" (cx-private#784, decision 179 (a)): a daemon's
// journal group compacts its log from images, keeping a bounded tail; a
// backup on a compacted group starts with an image segment.
//
// The image of a journal group at index i is the head of every stream once
// the voter has applied i: the journal is its own history, content
// addressed, so the image names heads and carries no entry. A voter behind
// the log's first entry installs it by taking each stream's entries up to
// the image's head from the leaseholder's journal, byte-identical.

// the tail a compacted log keeps: the resident log's entries (§5.2)
const grp_compact_tail = u64(4096)
// an image segment's piece: at most this many bytes of entry text
const grp_pitr_image_piece = 4 * 1024 * 1024

// log_first — the oldest entry `group`'s log still holds (0 for no group)
pub fn (mut h GroupHost) log_first(group string) u64 {
	h.mu.@lock()
	defer {
		h.mu.unlock()
	}
	n := h.groups[group] or { return 0 }
	return n.first_index()
}

// image — the state machine's image of `group` (GroupSnapFn): its applied
// index and `[group-image group= tenant= index= version= [head stream= seq=
// hash=]…]`. version= is the group's recorded version: a voter that starts
// from this image applied no [group-version] entry, and it takes the image
// the way that version does (grp_image_takes_now; cx-private#2036).
fn (mut gs GroupServe) image(group string) GrpSnapshot {
	applied, heads := gs.pitr_cut(group) or { return GrpSnapshot{} }
	cfg := gs.group_cfg(group) or { XspGroup{} }
	mut host := gs.host
	version := if isnil(host) { u32(0) } else { host.group_version(group) }
	mut el := cx.Element{
		name:  'group-image'
		attrs: [cx.Attribute{
			name:  'group'
			value: cx.sv_of(group)
		}, cx.Attribute{
			name:  'tenant'
			value: cx.sv_of(cfg.tenant)
		}, cx.Attribute{
			name:  'index'
			value: cx.sv_of('${applied}')
		}]
	}
	if version > 0 {
		el.attrs << cx.Attribute{
			name:  'version'
			value: cx.sv_of('${version}')
		}
	}
	el.items << heads
	// cx-platform-store#179: the group's deletes, for a voter behind the cut
	dl := gs.deleted_list(group)
	if dl != '' {
		el.items << grp_deleted_el(dl)
		gsid := gs.group_store_id(group)
		if e := grp_erasures_el(gsid, dl) {
			el.items << e
		}
		if e := jrun_erased_subset_el(gsid, grp_deleted_addrs(dl)) {
			el.items << e
		}
	}
	return GrpSnapshot{
		index: applied
		data:  render_canonical(cx.mk_element(el)).bytes()
	}
}

// take_image — the prefetch of an install (GroupHost.set_prefetch,
// cx-private#2073): each stream taken, off the voter's drainer, before the
// node steps the image; the install that follows finds them there. Idempotent.
// Answers the index through which the store holds every entry (the image's,
// or the leaseholder's applied index when the voter took its state as it
// stood with its request-id window), 0 when the image cannot be taken.
fn (mut gs GroupServe) take_image(group string, s GrpSnapshot) u64 {
	mut gj := gs.journals[group] or { return 0 }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	_, through := gs.take_image_locked(group, s, mut gj) or { return 0 }
	return through
}

// take_image_locked takes the image's streams (caller holds gj.mu): the
// journal and the index through which the store now holds every entry, or
// none when the image cannot be taken (logged).
//
// From the group version grp_image_rids_version on, the voter does not take
// the image's heads but the leaseholder's state as it stands
// (`group-image-now`: its applied index L >= the image's, the heads at L and
// the request-id window at L, read in one apply-free moment), takes each
// stream to those heads, and records the window and L as applied in one store
// batch: a voter that catches up from an image then holds the request ids a
// voter that applied every entry through L holds, and answers a retry the
// same way (distributed_store.md §Writing; cx-private#2073: without the ids
// the voter appended a retry the leaseholder answered from its first receipt,
// and its journal forked). A window read past the image cannot be the
// window at the image's index (the leaseholder has dropped the oldest ids
// since), so the voter takes the state at L, not at the image.
fn (mut gs GroupServe) take_image_locked(group string, s GrpSnapshot, mut gj GroupJournal) ?(cx.Node, u64) {
	doc := cx.parse(s.data.bytestr()) or { return none }
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return none
	}
	img := doc.elements[0].element()
	if img.name != 'group-image' {
		return none
	}
	mut host := gs.host
	st := host.status(group) or { return none }
	cfg := gs.group_cfg(group) or { return none }
	src_url, src_voter := gs.leaseholder_source(group, st.leader)
	h := gj.attach() or { return none }
	mut src := cx.mk_empty_map()
	mut have_src := false
	now_mode := grp_image_takes_now(host.group_version(group), img)
	mut heads := img.items.filter(it.is_element() && it.element().name == 'head')
	mut through := s.index
	mut window := ''
	mut now_el := cx.Element{}
	if now_mode {
		if src_url == '' {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: no leaseholder url to take its state from')
			return none
		}
		src = gs.image_source(group, cfg, src_url, src_voter) or { return none }
		have_src = true
		now := grp_image_now_read(src, src_voter, group, cfg.tenant) or {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: ${err.msg()}')
			return none
		}
		l := now.attr('index').u64()
		if l < s.index {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: the leaseholder has applied ${l} only (CXER5061)')
			return none
		}
		if now.attr('w').u64() != gs.rid_w() {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: the leaseholder\'s request-id window is ${now.attr('w')} slots, this voter\'s ${gs.rid_w()} (CXER5061)')
			return none
		}
		heads = now.items.filter(it.is_element() && it.element().name == 'head')
		window = grp_image_now_window(now)
		now_el = now
		through = l
	}
	// cx-platform-store#179: the deletes a cut dropped from the log reach this voter here,
	// before the streams (a payload appended again after its delete comes back with them)
	gs.apply_deleted(group, h, if now_mode { grp_image_deleted(now_el) } else { grp_image_deleted(*img) },
		if now_mode { grp_image_erasures(now_el) } else { grp_image_erasures(*img) },
		if now_mode { grp_image_erased_at(now_el) } else { grp_image_erased_at(*img) }) or {
		// cx-platform-store#181 PRE-READ 3 (S2-5): the install fails; the next one applies
		// the deletes again (none was recorded)
		eprintln('cx store-serve[group]: group ${group} image ${s.index}: ${err.msg()}')
		return none
	}
	for it in heads {
		he := it.element()
		stream := he.attr('stream')
		want := he.attr('seq').i64()
		got := grp_pitr_seq(h, stream)
		if got == want {
			e := jrn_head([h, store_str(stream)]) or { continue }
			if e.is_element() && jrn_entry_attr(e.element(), 'hash') != he.attr('hash') {
				eprintln('cx store-serve[group]: group ${group} image ${s.index}: stream `${stream}` at seq ${got} has another hash than the image (CXER5061)')
				return none
			}
			continue
		}
		if got > want {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: stream `${stream}` is at seq ${got}, past the image\'s ${want} (CXER5061)')
			return none
		}
		if src_url == '' {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: no leaseholder url to take stream `${stream}` from')
			return none
		}
		if !have_src {
			have_src = true
			src = gs.image_source(group, cfg, src_url, src_voter) or { return none }
		}
		grp_take_stream(h, src, stream, got, want, he.attr('hash')) or {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: stream `${stream}`: ${err.msg()} (CXER5061)')
			return none
		}
		if grp_pitr_seq(h, stream) < want {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: stream `${stream}` reached seq ${grp_pitr_seq(h, stream)} of ${want}')
			return none
		}
	}
	if now_mode {
		grp_image_now_record(h, group, gs.rid_w(), through, now_el) or {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: ${err.msg()}')
			return none
		}
		if !host.quiet {
			eprintln('cx store-serve[group]: group ${group} image ${s.index}: took the leaseholder\'s state at ${through} with ${window.count(';')} request ids and ${grp_image_now_text(now_el, 'hlc-window').count(';')} stamped slots')
		}
	} else if !host.quiet {
		eprintln('cx store-serve[group]: group ${group} image ${s.index}: took the image\'s heads (group version ${host.group_version(group)})')
	}
	return h, through
}

// leaseholder_source — the journal url of `group`'s mount at voter `leader`
// and that voter's url, the source an image is taken from ('' and '' when
// this daemon knows no url for it).
//
// A node id is one daemon across the node's groups (fill_voters). A joiner
// pod's config names its seed and itself; it learns every other voter's url
// from the placement group's [voters] entries (learn), into that group's
// config. A compacted group's image names its voters by id alone, so the
// group's own config may know no url for its leaseholder: the url another
// group of this daemon knows for that node is taken into this group's
// config (cx-private#2036: a joiner refused every image of g for ~31 minutes,
// until its seed led). The message link to that daemon is per node id and
// was opened when the other group learned it.
fn (mut gs GroupServe) leaseholder_source(group string, leader u32) (string, string) {
	if leader == 0 {
		return '', ''
	}
	gs.cmu.@lock()
	defer {
		gs.cmu.unlock()
	}
	cfg := gs.cfgs[group] or { return '', '' }
	for v in cfg.voters {
		if v.id == leader && v.url != '' {
			return grp_image_source_url(v.url, cfg.mount), v.url
		}
	}
	for name, g in gs.cfgs {
		if name == group {
			continue
		}
		for v in g.voters {
			if v.id != leader || v.url == '' {
				continue
			}
			nv := grp_voter_copy(v, false)
			mut voters := cfg.voters.clone()
			voters << nv
			gs.cfgs[group] = XspGroup{
				...cfg
				voters: voters
			}
			return grp_image_source_url(nv.url, cfg.mount), nv.url
		}
	}
	return '', ''
}

// grp_image_takes_now — an install of image `img` takes the leaseholder's
// state as it stands with its request-id window (`group-image-now`), not
// the image's heads alone: from the group version grp_image_rids_version on.
// The version is the newer of the one this voter recorded and the one the
// image names (a joiner that starts from an image recorded none, and reads
// 4; an image of an earlier build names none).
fn grp_image_takes_now(version u32, img &cx.Element) bool {
	iv := img.attr('version').u32()
	v := if iv > version { iv } else { version }
	return v >= grp_image_rids_version
}

// image_source opens the leaseholder's journal as this daemon (its own voter
// identity, the seed by an env name, never a literal). Opened with group=, a
// window of a stream is one read at the leaseholder's daemon (journal-slice,
// cx-private#2073), not a round trip an entry through its store.
fn (mut gs GroupServe) image_source(group string, cfg XspGroup, src_url string, src_voter string) ?cx.Node {
	senv := 'CX_GRP_NODE_SEED_${gs.node}'
	os.setenv(senv, gs.seed.hex(), true)
	src := jrn_open([store_str(src_url), store_str(cfg.tenant), cx.mk_map([
		cx.mk_entry('create', cx.mk_string('false')),
		cx.mk_entry('xsp-did', cx.mk_string(gs.did)),
		cx.mk_entry('xsp-seed-env', cx.mk_string(senv)),
		cx.mk_entry('group', cx.mk_string(group)),
		cx.mk_entry('group-voters', cx.mk_string(src_voter)),
	])]) or {
		eprintln('cx store-serve[group]: group ${group} image: cannot open ${src_url}')
		return none
	}
	if is_err_value(src) {
		eprintln('cx store-serve[group]: group ${group} image: ${render_canonical(src)}')
		return none
	}
	return src
}

// grp_image_now_read asks the leaseholder behind journal `src` for its state
// as it stands: [group-image group= tenant= index= w= [head …]… [rid-window …]]
fn grp_image_now_read(src cx.Node, voter string, group string, tenant string) !cx.Element {
	j, _, ok := jrn_get_open(src)
	if !ok {
		return error('the leaseholder\'s journal is closed')
	}
	ms := store_lookup(j.store_id) or { return error('the leaseholder\'s store is gone') }
	r := grp_send_lease(ms, [voter], 'group-image-now', '[group-image-now group="${group}" tenant="${tenant}"]')
	if is_err_value(r) || !r.is_element() {
		return error('the leaseholder\'s state refused: ${render_canonical(r)}')
	}
	if r.element().name == 'group-image' {
		return *r.element()
	}
	if r.element().name != 'group-image-paged' {
		return error('the leaseholder\'s state refused: ${render_canonical(r)}')
	}
	// an answer past grp_image_now_page comes in parts (group-image-part), each
	// a piece of its canonical text in hex, all cut from the one text the
	// leaseholder rendered at L
	token := r.element().attr('token')
	parts := r.element().attr('parts').int()
	size := r.element().attr('size').int()
	mut text := []u8{cap: size}
	for i in 0 .. parts {
		p := grp_send_lease(ms, [voter], 'group-image-part', '[group-image-part group="${group}" tenant="${tenant}" token="${token}" part="${i}"]')
		if is_err_value(p) || !p.is_element() || p.element().name != 'group-image-part'
			|| p.element().attr('part').int() != i {
			return error('the leaseholder\'s state, part ${i} of ${parts}, refused: ${render_canonical(p)}')
		}
		piece := hex.decode(grp_image_now_text(*p.element(), 'piece')) or {
			return error('the leaseholder\'s state, part ${i} of ${parts}: not hex')
		}
		text << piece
	}
	if text.len != size {
		return error('the leaseholder\'s state came to ${text.len} bytes of ${size}')
	}
	d := cx.parse(text.bytestr()) or { return error('the leaseholder\'s state does not parse') }
	if d.elements.len == 0 || !d.elements[0].is_element() || d.elements[0].element().name != 'group-image' {
		return error('the leaseholder\'s state is not a group image')
	}
	return *d.elements[0].element()
}

// grp_image_now_record records, in one store batch, the leaseholder's state
// an image-now answer `now` carries in place of the voter's own: the
// request-id window (records `<slot> <id> <seq>[ <stream hex>]`, each ended
// by `;`, grp_rid_window_text), the timestamp index (grp_hlc_index_text) and
// `through` as the applied index
fn grp_image_now_record(h cx.Node, group string, w u64, through u64, now cx.Element) ! {
	j, _, ok := jrn_get_open(h)
	if !ok {
		return error('journal closed')
	}
	mut ms := store_lookup(j.store_id) or { return error('store gone') }
	store_flush_hold(mut ms)
	grp_rid_window_set(mut ms, group, w, grp_image_now_window(now))
	grp_hlc_index_set(mut ms, group, w, grp_image_now_text(now, 'hlc-window'), grp_image_now_text(now,
		'hlc-newest'), now.attr('hlc-dropped'))
	store_alias_set_local(mut ms, grp_applied_alias + group, '${through}')
	ms.flush_dirty = true
	store_note_commit_level(mut ms, .full)
	store_flush_release(mut ms) or { return error('store flush failed: ${err.msg()}') }
}

// grp_rid_window_text — group `group`'s request-id window on this store, one
// record an id, each ended by `;` (a newline does not survive the wire's string): `<slot> <id> <seq>[ <stream hex>]` (its slot, the id, and the
// receipt it answers: grp_rid_alias's value). At most `w` slots' ids.
fn grp_rid_window_text(ms &MemStore, group string, w u64) string {
	mut lines := []string{}
	for s in u64(0) .. w {
		ids := store_alias(ms, '${grp_rid_slot_alias}${group}/${s}') or { continue }
		for id in ids.fields() {
			v := store_alias(ms, '${grp_rid_alias}${group}/${id}') or { continue }
			lines << '${s} ${id} ${v}'
		}
	}
	return if lines.len == 0 { '' } else { lines.join(';') + ';' }
}

// grp_alias_put_changed sets alias `name` to `value` unless it holds that
// value already (hot or cold): a set of an unchanged value is a refs record
// all the same — past a checkpoint a removal and a set — so an image install
// that set every alias of its window again carried the whole window in one
// commit (cx-private#2036 kind5e: ~74 MB an install, the voter's OOM).
fn grp_alias_put_changed(mut ms MemStore, name string, value string) {
	if cur := store_alias(ms, name) {
		if cur == value {
			return
		}
	}
	store_alias_set_local(mut ms, name, value)
}

// grp_rid_window_set replaces group `group`'s request-id window on this store
// with `text` (grp_rid_window_text's records). Runs inside a store batch. It
// removes only the ids and slots the new window lacks and sets only the
// values that differ, so an install's commit is the change, not the window.
fn grp_rid_window_set(mut ms MemStore, group string, w u64, text string) {
	mut want := map[string]string{}
	mut slots := map[u64][]string{}
	for line in text.split(';') {
		f := line.split(' ')
		if f.len < 3 || f[1] == '' {
			continue
		}
		s := f[0].u64()
		mut ids := slots[s] or { []string{} }
		ids << f[1]
		slots[s] = ids
		want['${grp_rid_alias}${group}/${f[1]}'] = f[2..].join(' ')
	}
	mut want_slot := map[string]string{}
	for s, ids in slots {
		want_slot['${grp_rid_slot_alias}${group}/${s}'] = ids.join(' ')
	}
	for s in u64(0) .. w {
		skey := '${grp_rid_slot_alias}${group}/${s}'
		if old := store_alias(ms, skey) {
			for o in old.fields() {
				k := '${grp_rid_alias}${group}/${o}'
				if k !in want {
					store_alias_delete_local(mut ms, k)
				}
			}
			if skey !in want_slot {
				store_alias_delete_local(mut ms, skey)
			}
		}
	}
	for k, v in want {
		grp_alias_put_changed(mut ms, k, v)
	}
	for k, v in want_slot {
		grp_alias_put_changed(mut ms, k, v)
	}
}

// grp_hlc_index_text — group `group`'s timestamp index on this store
// (distributed_store.md §5.3), as two texts: the window's slots, one record
// a slot that names stamped appends, `<slot> <name>@<stamp>[ <name>@<stamp>…]`
// (name `<stream hex>/<seq>`), and each stream's newest stamp, one record a
// stream, `<stream hex> <stamp>`; each record ended by `;`. At most `w` slots.
fn grp_hlc_index_text(ms &MemStore, group string, w u64) (string, string) {
	mut slots := []string{}
	for s in u64(0) .. w {
		names := store_alias(ms, '${grp_hlc_slot_alias}${group}/${s}') or { continue }
		mut rec := []string{}
		for n in names.fields() {
			st := store_alias(ms, '${grp_hlcs_alias}${group}/${n}') or { continue }
			rec << '${n}@${st}'
		}
		if rec.len > 0 {
			slots << '${s} ${rec.join(' ')}'
		}
	}
	pre := '${grp_hlc_alias}${group}/'
	mut newest := []string{}
	for p in store_alias_prefixed(ms, pre) {
		newest << '${p[0][pre.len..]} ${p[1]}'
	}
	return if slots.len == 0 { '' } else { slots.join(';') + ';' }, if newest.len == 0 {
		''
	} else {
		newest.join(';') + ';'
	}
}

// grp_hlc_index_set replaces group `group`'s timestamp index on this store
// with grp_hlc_index_text's two texts and the highest stamp the index dropped
// (`dropped`, '' for none). Runs inside a store batch. Like
// grp_rid_window_set it removes only what the new index lacks and sets only
// the values that differ.
fn grp_hlc_index_set(mut ms MemStore, group string, w u64, slots string, newest string, dropped string) {
	mut want := map[string]string{} // order kept: a later stamp of a name wins, as before
	mut want_order := []string{}
	mut want_slot := map[string]string{}
	mut slot_order := []string{}
	for rec in slots.split(';') {
		f := rec.fields()
		if f.len < 2 {
			continue
		}
		mut names := []string{}
		for a in f[1..] {
			n := a.all_before('@')
			st := a.all_after('@')
			if n == '' || st == '' || n == a {
				continue
			}
			k := '${grp_hlcs_alias}${group}/${n}'
			if k !in want {
				want_order << k
			}
			want[k] = st
			names << n
		}
		if names.len > 0 {
			k := '${grp_hlc_slot_alias}${group}/${f[0]}'
			if k !in want_slot {
				slot_order << k
			}
			want_slot[k] = names.join(' ')
		}
	}
	// a stream's hex is empty for the journal's default stream: the record
	// then starts with its space
	pre := '${grp_hlc_alias}${group}/'
	mut want_newest := map[string]string{}
	mut newest_order := []string{}
	for rec in newest.split(';') {
		if !rec.contains(' ') {
			continue
		}
		st := rec.all_after(' ')
		if st != '' {
			k := pre + rec.all_before(' ')
			if k !in want_newest {
				newest_order << k
			}
			want_newest[k] = st
		}
	}
	for s in u64(0) .. w {
		skey := '${grp_hlc_slot_alias}${group}/${s}'
		if old := store_alias(ms, skey) {
			for o in old.fields() {
				k := '${grp_hlcs_alias}${group}/${o}'
				if k !in want {
					store_alias_delete_local(mut ms, k)
				}
			}
			if skey !in want_slot {
				store_alias_delete_local(mut ms, skey)
			}
		}
	}
	for p in store_alias_prefixed(ms, pre) {
		if p[0] !in want_newest {
			store_alias_delete_local(mut ms, p[0])
		}
	}
	for k in want_order {
		grp_alias_put_changed(mut ms, k, want[k])
	}
	for k in slot_order {
		grp_alias_put_changed(mut ms, k, want_slot[k])
	}
	for k in newest_order {
		grp_alias_put_changed(mut ms, k, want_newest[k])
	}
	if dropped != '' {
		grp_alias_put_changed(mut ms, grp_hlc_dropped_alias + group, dropped)
	} else {
		store_alias_delete_local(mut ms, grp_hlc_dropped_alias + group)
	}
}

// image_now — the state machine of `group` as it stands, for a voter that
// catches up from an image (`group-image-now`, cx-private#2073): its applied
// index, the head of every stream, the request-id window and the timestamp
// index (§5.3: the same slots' stamps, each stream's newest, the highest
// dropped), read under the journal's lock (no apply runs between them):
// [group-image group= tenant= index= w= hlc-dropped= [head stream= seq= hash=]…
//   [rid-window "<records>"] [hlc-window "<records>"] [hlc-newest "<records>"]]
// An answer past grp_image_now_page is sent in parts (grp_image_now_reply).
fn (mut gs GroupServe) image_now(group string) !cx.Element {
	mut gj := gs.journals[group] or { return error('no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h := gj.attach()!
	j, _, ok := jrn_get_open(h)
	if !ok {
		return error('group ${group}: journal closed')
	}
	mut ms := store_lookup(j.store_id) or { return error('group ${group}: store gone') }
	cfg := gs.group_cfg(group) or { XspGroup{} }
	w := gs.rid_w()
	store_lock_enter(mut ms)
	applied := (store_alias(ms, grp_applied_alias + group) or { '0' }).u64()
	window := grp_rid_window_text(ms, group, w)
	hslots, hnewest := grp_hlc_index_text(ms, group, w)
	hdropped := store_alias(ms, grp_hlc_dropped_alias + group) or { '' }
	deleted := grp_del_list(mut ms, group)
	store_lock_exit(mut ms)
	heads := grp_pitr_heads(h)
	mut el := cx.Element{
		name:  'group-image'
		attrs: [cx.Attribute{
			name:  'group'
			value: cx.sv_of(group)
		}, cx.Attribute{
			name:  'tenant'
			value: cx.sv_of(cfg.tenant)
		}, cx.Attribute{
			name:  'index'
			value: cx.sv_of('${applied}')
		}, cx.Attribute{
			name:  'w'
			value: cx.sv_of('${w}')
		}, cx.Attribute{
			name:  'hlc-dropped'
			value: cx.sv_of(hdropped)
		}]
	}
	el.items << heads
	el.items << cx.mk_element(cx.Element{
		name:  'rid-window'
		items: [cx.mk_string(window)]
	})
	el.items << cx.mk_element(cx.Element{
		name:  'hlc-window'
		items: [cx.mk_string(hslots)]
	})
	el.items << cx.mk_element(cx.Element{
		name:  'hlc-newest'
		items: [cx.mk_string(hnewest)]
	})
	if deleted != '' {
		el.items << grp_deleted_el(deleted)
		if e := grp_erasures_el(j.store_id, deleted) {
			el.items << e
		}
		if e := jrun_erased_subset_el(j.store_id, grp_deleted_addrs(deleted)) {
			el.items << e
		}
	}
	return el
}

// rid_w — the request-id window's slots (cx-platform-store#28)
fn (gs &GroupServe) rid_w() u64 {
	return u64(if gs.rid_window > 0 { gs.rid_window } else { grp_rid_window_default })
}

// sx_group_image_now_locked serves `[group-image-now group= tenant=]` (class
// admin) at the group's leaseholder: GroupServe.image_now
fn sx_group_image_now_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'))
		return
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return
	}
	// read off the server's lock: the window is up to `w` ids, and the read
	// holds the journal's lock (no apply runs) while it lasts
	conn_id := c.id
	spawn grp_image_now_reply(mut srv, mut gs, group, conn_id, stream)
}

fn grp_image_now_reply(mut srv StoreXspServer, mut gs GroupServe, group string, conn_id int, stream i64) {
	el := gs.image_now(group) or {
		srv.mu.lock()
		sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: ${err.msg()}'))
		srv.mu.unlock()
		return
	}
	text := render_canonical(cx.mk_element(el))
	if text.len <= grp_image_now_page {
		srv.mu.lock()
		sx_reply_locked(mut srv, conn_id, stream, text)
		srv.mu.unlock()
		return
	}
	// past one page: kept for its parts, the group's previous answer dropped
	parts := (text.len + grp_image_now_page - 1) / grp_image_now_page
	gs.imu.@lock()
	gs.page_seq++
	token := '${gs.node}-${gs.page_seq}'
	gs.pages[group] = GrpImagePages{
		token: token
		text:  text
		left:  parts
	}
	gs.imu.unlock()
	srv.mu.lock()
	sx_reply_locked(mut srv, conn_id, stream, '[group-image-paged group="${group}" token="${token}" parts="${parts}" size="${text.len}"]')
	srv.mu.unlock()
}

// the most bytes of canonical text one image-now answer carries in a frame
// (16 MiB, xcl_max_frame): a larger one comes in parts of this size, each
// sent in hex (twice its size), so a window of request ids and the
// timestamp index of up to `w` slots each never outgrow a frame
const grp_image_now_page = 4 * 1024 * 1024

// GrpImagePages — an image-now answer kept for its parts: the text rendered
// once at L, and how many parts no voter has asked for yet (the text is
// dropped once every part was sent, or the next answer replaces it)
struct GrpImagePages {
	token string
	text  string
mut:
	left int
}

// sx_group_image_part_locked serves `[group-image-part group= tenant= token=
// part=]` (class admin): part `part` of the image-now answer `token`, as
// `[group-image-part group= part= [piece "<hex>"]]`
fn sx_group_image_part_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) {
	mut gs := srv.groups
	group := req.attr('group')
	if gs == unsafe { nil } {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: this daemon holds no replication group'))
		return
	}
	part := req.attr('part').int()
	gs.imu.@lock()
	mut pg := gs.pages[group] or { GrpImagePages{} }
	if pg.token == '' || pg.token != req.attr('token') || part < 0
		|| part * grp_image_now_page >= pg.text.len {
		gs.imu.unlock()
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: no image-now answer `${req.attr('token')}` part ${part} here (a later answer replaced it)'))
		return
	}
	lo := part * grp_image_now_page
	hi := if lo + grp_image_now_page < pg.text.len { lo + grp_image_now_page } else { pg.text.len }
	piece := pg.text[lo..hi].bytes().hex()
	pg.left--
	if pg.left <= 0 {
		gs.pages.delete(group)
	} else {
		gs.pages[group] = pg
	}
	gs.imu.unlock()
	sx_reply_locked(mut srv, c.id, stream, '[group-image-part group="${group}" part="${part}" [piece "${piece}"]]')
}

// install_image — install a leaseholder's image (GroupInstallFn): the image
// is taken (take_image_locked: its streams from the leaseholder's journal
// over the store wire, journal §3.3, byte-identical, hash-checked), then the
// index is recorded as applied. A store that already holds it (its prefetch
// took it, and recorded an index at or past it) answers true at once. A
// stream held past the image's head, or with another hash at a seq it
// covers, is refused loudly (the voter stays where it was and the
// leaseholder retries the image). Answers whether the store holds the image.
fn (mut gs GroupServe) install_image(group string, s GrpSnapshot) bool {
	mut gj := gs.journals[group] or { return false }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	h0 := gj.attach() or { return false }
	j0, _, ok0 := jrn_get_open(h0)
	if !ok0 {
		return false
	}
	if (jrn_store_get_alias(j0.store_id, grp_applied_alias + group) or { '0' }).u64() >= s.index {
		if !gs.host.quiet {
			eprintln('cx store-serve[group]: group ${group} installed the image at ${s.index}')
		}
		return true
	}
	h, through := gs.take_image_locked(group, s, mut gj) or { return false }
	j, _, ok := jrn_get_open(h)
	if !ok {
		return false
	}
	mut ms := store_lookup(j.store_id) or { return false }
	store_flush_hold(mut ms)
	if through <= s.index {
		store_alias_set_local(mut ms, grp_applied_alias + group, '${s.index}')
	}
	ms.flush_dirty = true
	store_note_commit_level(mut ms, .full)
	store_flush_release(mut ms) or {
		eprintln('cx store-serve[group]: group ${group} image ${s.index}: store flush failed: ${err.msg()}')
		return false
	}
	if !gs.host.quiet {
		eprintln('cx store-serve[group]: group ${group} installed the image at ${s.index}')
	}
	return true
}

// maybe_compact — once the log holds twice the tail past its first entry,
// sync the tenant store (its apply batches are durability none) and compact
// the log through the applied index less the tail. Runs on the drainer
// (apply), outside the host's lock.
fn (mut gs GroupServe) maybe_compact(group string, index u64) {
	if group == grp_placement_group || index < 2 * grp_compact_tail {
		return
	}
	mut host := gs.host
	if host == unsafe { nil } || host.snap_fn == unsafe { nil } {
		return
	}
	first := host.log_first(group)
	if first == 0 || index + 1 < first + 2 * grp_compact_tail {
		return
	}
	cut := host.compact_cut(group, index - grp_compact_tail)
	if cut + 1 < first + grp_compact_tail {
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
		return
	}
	gj.mu.unlock()
	host.compact(group, cut) or {
		if !host.quiet {
			eprintln('cx store-serve[group]: group ${group} compact: ${err.msg()}')
		}
		return
	}
	if !host.quiet {
		eprintln('cx store-serve[group]: group ${group} compacted its log through ${cut}')
	}
}

// ── the backup's image segment (§5.2 An image plus the log after it) ─────

fn grp_pitr_attr(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

// pitr_image appends the image segment: every entry of every stream of the
// group's journal through the heads at the applied index (and the payload
// docs they name), in pieces of at most 4 MiB, the last carrying the heads
fn (mut gs GroupServe) pitr_image(group string, mut p GrpPitr) ! {
	applied, heads := gs.pitr_cut(group)!
	cfg := gs.group_cfg(group) or { XspGroup{} }
	mut gj := gs.journals[group] or { return error('no group ${group}') }
	gj.mu.@lock()
	h := gj.attach() or {
		gj.mu.unlock()
		return err
	}
	gj.mu.unlock()
	j, _, ok := jrn_get_open(h)
	if !ok {
		return error('group ${group}: journal closed')
	}
	attribution := cx.mk_map([cx.mk_entry('actor', cx.mk_string('cx store-serve node ${gs.node}')),
		cx.mk_entry('authority', cx.mk_string('pitr')),
		cx.mk_entry('stream', cx.mk_string(group))])
	mut piece := 0
	mut cur := []cx.Node{}
	mut bytes := 0
	ship := fn [p, group, cfg, applied, attribution] (piece int, items []cx.Node, last bool) ! {
		mut el := cx.Element{
			name:  'pitr-image'
			attrs: [grp_pitr_attr('group', group), grp_pitr_attr('tenant', cfg.tenant),
				grp_pitr_attr('index', '${applied}'), grp_pitr_attr('piece', '${piece}'),
				grp_pitr_attr('last', if last { 'true' } else { 'false' })]
		}
		el.items << items
		r := jrn_append([p.h, cx.mk_element(el), attribution]) or {
			return error('image append to ${p.url} failed')
		}
		if is_err_value(r) {
			return error('image append to ${p.url}: ${render_canonical(r)}')
		}
	}
	for hd in heads {
		he := hd.element()
		stream := he.attr('stream')
		top := he.attr('seq').int()
		for q in 1 .. top + 1 {
			text := jrn_store_entry_text(j.store_id, j.tenant, stream, q) or {
				return error('group ${group}: stream `${stream}` has no entry at seq ${q}')
			}
			e := jrn_parse_entry(text) or {
				return error('group ${group}: stream `${stream}` seq ${q} unparsable')
			}
			paddr := jrn_entry_attr(e, 'payload')
			if paddr != '' {
				if ptext := jrn_store_get_doc_text(j.store_id, paddr) {
					cur << cx.mk_element(cx.Element{
						name:  'p'
						attrs: [grp_pitr_attr('t', ptext.bytes().hex())]
					})
					bytes += ptext.len
				}
			}
			cur << cx.mk_element(cx.Element{
				name:  'x'
				attrs: [grp_pitr_attr('s', stream), grp_pitr_attr('q', '${q}'),
					grp_pitr_attr('t', text.bytes().hex())]
			})
			bytes += text.len
			if bytes >= grp_pitr_image_piece {
				ship(piece, cur, false)!
				piece++
				cur = []cx.Node{}
				bytes = 0
			}
		}
	}
	cur << heads
	ship(piece, cur, true)!
	p.last = applied
}

// grp_pitr_image_of finds a [pitr-image] in a backup journal entry
fn grp_pitr_image_of(n cx.Node) ?cx.Element {
	if !n.is_element() {
		return none
	}
	e := n.element()
	if e.name == 'pitr-image' {
		return *e
	}
	for it in e.items {
		if found := grp_pitr_image_of(it) {
			return found
		}
	}
	return none
}

// grp_land_text (inside the caller's flush hold) lands one entry text at its stream's next seq in journal `h`
// as it is (journal §3.3: byte-identical); an entry already there with the
// same hash (an image a restarted copy wrote twice) lands nothing
fn grp_land_text(h cx.Node, stream string, q int, text string) ! {
	e := jrn_parse_entry(text) or { return error('stream `${stream}` seq ${q} unparsable') }
	grp_land_entry(h, stream, q, e)!
}

// grp_land_entry is grp_land_text with the entry already read
fn grp_land_entry(h cx.Node, stream string, q int, e cx.Element) ! {
	mut jd, _, ok := jrn_get_open(h)
	if !ok {
		return error('the destination journal is closed')
	}
	hash := jrn_entry_attr(e, 'hash')
	jrn_refresh_head(mut jd, stream)
	mut head := 0
	if jrn_is_default(stream) {
		head = jd.head_seq
	} else if st := jrn_named_get(jd, stream) {
		head = st.head_seq
	}
	if q <= head {
		if dt := jrn_ingest_dst_entry_text(jd, stream, q) {
			if de := jrn_parse_entry(dt) {
				if jrn_entry_attr(de, 'hash') == hash {
					return
				}
			}
		}
		return error('stream `${stream}` holds another entry at seq ${q}')
	}
	if q != head + 1 {
		return error('stream `${stream}` skips from seq ${head} to ${q}')
	}
	dhash := jrn_store_put_doc(jd.store_id, cx.mk_element(e)) or {
		return error('entry doc write failed at seq ${q}')
	}
	if _ := jrn_store_set_alias(jd.store_id, jrn_entry_alias_s(jd.tenant, stream, q), dhash) {
		return error('entry pointer write failed at seq ${q}')
	}
	if _ := jrn_set_meta_alias(jd.store_id, jrn_head_alias_s(jd.tenant, stream), jrn_head_doc(q,
		hash))
	{
		return error('head advance failed at seq ${q}')
	}
	if head == 0 && !jrn_is_default(stream) {
		if _ := jrn_index_stream(jd.store_id, jd.tenant, stream) {
			return error('stream index write failed')
		}
	}
	if jrn_is_default(stream) {
		jd.head_seq = q
		jd.head_hash = hash
	} else {
		mut st := jrn_named_state(mut jd, stream)
		st.head_seq = q
		st.head_hash = hash
	}
}

// grp_take_stream lands stream `stream` of journal `src` (the leaseholder's,
// over the store wire) from seq got+1 through want into journal `h`, entry
// by entry as the source holds it (journal §3.3), each entry's prev-hash the
// last one's, a 1,024-entry chunk at a time; the last entry's hash must be
// the image's. A chunk is one read of the source (a window, its entries
// hydrated with their payloads, cx-private#2073: one read an entry never
// finished an image at 10 M). A chunk's entries and the payloads `h` lacks are READ first,
// with no lock of `h`'s store held; only the chunk's local writes run under
// one flush hold (which takes the store's op-lock) — a read of the
// leaseholder is a wire round trip, and 1,024 of them under the op-lock kept
// every request to this daemon waiting (cx-private#2029: ~20 s on box-p)
fn grp_take_stream(h cx.Node, src cx.Node, stream string, got i64, want i64, want_hash string) ! {
	js, _, sok := jrn_get_open(src)
	if !sok {
		return error('the leaseholder\'s journal is closed')
	}
	jd, _, dok := jrn_get_open(h)
	if !dok {
		return error('the journal is closed')
	}
	mut prev := ''
	if got > 0 {
		e := jrn_head([h, store_str(stream)]) or { return error('no head at seq ${got}') }
		if e.is_element() {
			prev = jrn_entry_attr(e.element(), 'hash')
		}
	}
	mut ms := store_lookup(jd.store_id) or { return error('the store is gone') }
	mut q := got + 1
	for q <= want {
		top := if q + i64(grp_take_window) - 1 < want { q + i64(grp_take_window) - 1 } else { want }
		// the chunk's reads, outside the hold: one window of the source
		// (cx-private#2073), its entries hydrated with their payloads
		grp_take_count_read(ms)
		ents := grp_take_window_read(src, stream, q, top)!
		mut landing := []cx.Element{cap: ents.len}
		mut payloads := []cx.Node{}
		mut paddrs := []string{}
		// cx-platform-store#182: an address the leaseholder erased comes as its [erased …]
		// tombstone — recorded here as the erase records it, never landed as a document
		mut erasures := []string{}
		mut eaddrs := []string{}
		for k, he in ents {
			i := q + k
			if jrn_entry_attr(he, 'seq').i64() != i {
				return error('the leaseholder has no entry at seq ${i}')
			}
			if prev != '' && jrn_entry_attr(he, 'prev-hash') != prev {
				return error('seq ${i} does not follow seq ${i - 1} (prev-hash)')
			}
			e, carried := grp_take_unhydrate(he)
			paddr := jrn_entry_attr(e, 'payload')
			if paddr != '' && jrn_store_get_doc_text(jd.store_id, paddr) == none {
				if pd := carried {
					if grp_take_is_erased(pd) {
						erasures << render_canonical(pd)
						eaddrs << paddr
					} else {
						payloads << pd
						paddrs << paddr
					}
				} else {
					// not carried with the entry: read it on its own
					grp_take_count_read(ms)
					if ptext := jrn_store_get_doc_text(js.store_id, paddr) {
						pdoc := cx.parse(ptext) or { cx.Document{} }
						if pdoc.elements.len > 0 {
							if grp_take_is_erased(pdoc.elements[0]) {
								erasures << render_canonical(pdoc.elements[0])
								eaddrs << paddr
							} else {
								payloads << pdoc.elements[0]
								paddrs << paddr
							}
						}
					}
				}
			}
			landing << e
			prev = jrn_entry_attr(e, 'hash')
		}
		if i64(ents.len) != top - q + 1 {
			return error('the leaseholder has no entry at seq ${q + i64(ents.len)}')
		}
		// the chunk's local writes, under one flush hold
		store_flush_hold(mut ms)
		for k, pd in payloads {
			at := jrn_store_put_doc(jd.store_id, pd) or { '' }
			if at != paddrs[k] {
				store_flush_release(mut ms) or {}
				return error('the payload ${paddrs[k]} landed at ${if at == '' { 'no address' } else { at }}')
			}
		}
		for k, tomb in erasures {
			if store_erase_doc_local(mut ms, eaddrs[k], tomb) {
				store_append(mut ms, store_tombstone_record(eaddrs[k]) +
					store_erase_record(eaddrs[k], tomb)) or {
					store_flush_release(mut ms) or {}
					return error('the erasure of ${eaddrs[k]} did not persist: ${err.msg()}')
				}
			}
		}
		for k, e in landing {
			grp_land_entry(h, stream, int(q) + k, e) or {
				store_flush_release(mut ms) or {}
				return err
			}
		}
		store_flush_release(mut ms)!
		q = top + 1
	}
	if prev != want_hash {
		return error('seq ${want} has hash ${prev}; the image names ${want_hash}')
	}
}

// an image install reads the leaseholder's stream in windows of this many
// entries, one request each (cx-private#2073)
const grp_take_window = 1024

// grp_take_window_read — the source's entries `from`..`to` of `stream` in one
// read: a journal-slice, which a source opened with group= sends to its
// daemon as one streamed read (jrn_group_read); each entry hydrated with its
// payload (jrn_hydrate_entry)
fn grp_take_window_read(src cx.Node, stream string, from i64, to i64) ![]cx.Element {
	r := journal_stdlib_builtin_op('journal-slice', [src, cx.mk_int(from), cx.mk_int(to),
		store_str(stream)]) or { return error('cannot read seq ${from} to ${to}') }
	if is_err_value(r) {
		return error('cannot read seq ${from} to ${to}: ${render_canonical(r)}')
	}
	mut out := []cx.Element{}
	for it in grp_seq_items(r) {
		if it.is_element() && it.element().name == 'entry' {
			out << *it.element()
		}
	}
	return out
}

// grp_take_is_erased — a taken payload is an address's [erased hash= …] tombstone
// (cx-platform-store#182)
fn grp_take_is_erased(n cx.Node) bool {
	return n.is_element() && n.element().name == 'erased'
}

// grp_take_unhydrate — the entry as its journal holds it, and the payload a
// read hydrated it with: the [event] child's value, or the tombstone of an
// erased payload (jrn_hydrate_entry); none when it carried neither
fn grp_take_unhydrate(he cx.Element) (cx.Element, ?cx.Node) {
	if jrn_entry_attr(he, 'payload') == '' || he.items.len == 0 {
		return he, none
	}
	last := he.items.last()
	if !last.is_element() {
		return he, none
	}
	le := last.element()
	mut e := he
	e.items = he.items[..he.items.len - 1].clone()
	if le.name == 'event' && le.items.len == 1 {
		return e, le.items[0]
	}
	if le.name == 'erased' {
		return e, last
	}
	return he, none
}

// grp_take_count_read counts one read of the leaseholder's journal, and
// whether the destination's group-commit scope was held across it
fn grp_take_count_read(ms &MemStore) {
	g_grp_take_reads++
	if ms.flush_hold > 0 {
		g_grp_take_reads_held++
	}
}

// grp_restore_image lands an image piece in journal `h`: its payload docs,
// then each entry whose stream `want` does not stop below it (`under`: the
// head-set is met stream by stream inside the image)
fn grp_restore_image(h cx.Node, img cx.Element, want map[string]i64, under bool) !int {
	j, _, ok := jrn_get_open(h)
	if !ok {
		return error('the destination journal is closed')
	}
	// the piece lands under one flush hold (one durable flush a piece, as an
	// ingest lands its tail)
	mut ms := store_lookup(j.store_id) or { return error('the destination store is gone') }
	store_flush_hold(mut ms)
	n := grp_restore_image_items(h, j.store_id, img, want, under) or {
		store_flush_release(mut ms) or {}
		return err
	}
	store_flush_release(mut ms)!
	return n
}

fn grp_restore_image_items(h cx.Node, store_id int, img cx.Element, want map[string]i64, under bool) !int {
	mut n := 0
	for it in img.items {
		if !it.is_element() {
			continue
		}
		ie := it.element()
		match ie.name {
			'p' {
				t := hex.decode(ie.attr('t')) or { return error('a payload is not hex') }
				pdoc := cx.parse(t.bytestr()) or { continue }
				if pdoc.elements.len > 0 {
					jrn_store_put_doc(store_id, pdoc.elements[0]) or {
						return error('payload doc write failed')
					}
				}
			}
			'x' {
				stream := ie.attr('s')
				q := ie.attr('q').int()
				if under {
					if w := want[stream] {
						if i64(q) > w {
							continue
						}
					}
				}
				t := hex.decode(ie.attr('t')) or { return error('entry ${stream}/${q} is not hex') }
				grp_land_text(h, stream, q, t.bytestr())!
				n++
			}
			else {}
		}
	}
	return n
}

// grp_restore_image_heads — the image's recorded heads, by stream
fn grp_restore_image_heads(img cx.Element) map[string]cx.Element {
	mut out := map[string]cx.Element{}
	for it in img.items {
		if it.is_element() && it.element().name == 'head' {
			he := it.element()
			out[he.attr('stream')] = *he
		}
	}
	return out
}

fn grp_restore_err(msg string) cx.Node {
	return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group-restore: ${msg}')
}

// grp_image_source_url — the store URL of a voter's mount on its daemon
// (xsp://h:p -> cx-store+xsp://h:p/mount; xsps:// -> cx-store://, the TLS wire)
fn grp_image_source_url(voter_url string, mount string) string {
	base := voter_url.trim_right('/')
	if base.starts_with('xsps://') {
		return 'cx-store://${base.all_after('xsps://')}/${mount}'
	}
	return 'cx-store+xsp://${base.all_after('xsp://')}/${mount}'
}

// grp_image_now_window — the request-id window an image-now answer carries
// (its `rid-window` child's text: a quoted string reads back from the wire
// as a text node, a scalar when built in process)
fn grp_image_now_window(now cx.Element) string {
	return grp_image_now_text(now, 'rid-window')
}

// grp_image_now_text — the text of child `name` of an image-now answer (or
// part): a quoted string reads back from the wire as a text node, a scalar
// when built in process
fn grp_image_now_text(now cx.Element, name string) string {
	mut window := ''
	for it in now.items {
		if !it.is_element() || it.element().name != name {
			continue
		}
		for x in it.element().items {
			if x.is_text_node() {
				window += x.text_node().value
			} else if x.is_scalar_node() {
				window += x.string_value()
			}
		}
	}
	return window
}
