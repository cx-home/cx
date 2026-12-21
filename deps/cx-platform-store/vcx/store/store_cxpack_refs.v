module store

import os
import cxstore

// store_cxpack_refs.v — the refs CHECKPOINT of a cxpack store (cx-private#1837,
// cx-platform-store#15).
//
// The refs layer (store key → document-root object, aliases, erased records)
// used to persist only as the text append-log `.cxpack-manifest`: every open
// replayed every line ever appended since the last compaction, resolving each
// alias NAME through the object layer (one pack read + hash verify per alias
// record), and the only rewrite was the full compaction — a reachability walk
// over the whole object graph. A journal's refs grow by two docs and an alias
// per entry and are never superseded, so neither the log's redundancy nor the
// segment tower ever triggered that rewrite: open replayed the journal's
// whole history, text line by text line.
//
// A checkpoint writes the live refs as ONE binary file — names inline, roots
// raw, a CRC-32 trailer (the pack format's own integrity check) — and rewrites the manifest as a two-line header
// naming it, after which flushes append text deltas exactly as before. Open
// reads the checkpoint in one pass and replays only the delta since it. The
// checkpoint is taken when the delta outgrows a quarter of the live refs
// (and a floor), so the bytes it writes stay linear in the store's life and
// the delta an open replays stays a fraction of the live state.
//
// The checkpoint is written as CXREFS03 (store_refs_cold.v: sorted
// indexes, read in place — cx-platform-store#15); a CXREFS02 image (below)
// written before that is still read, into the maps.
// Layout of a CXREFS02 `.cxpack-refs-<generation>`:
//   "CXREFS02"                                     magic
//   u32 ndocs   then per doc   u8 kind ('D' | 'B'), u16 klen, key, 32-byte root
//   u32 nalias  then per alias u32 nlen, name, u16 vlen, value
//   u32 nerased then per erased u16 hlen, hash, u32 tlen, tombstone text
//   u32 CRC-32 of every byte above
// Manifest header (a two-field first line refuses loudly in a binary that
// predates checkpoints — its replay calls a non-final malformed line
// corruption — instead of opening the store without its checkpointed refs):
//   CXREFS\tv2
//   S\t<CRC-32 of the checkpoint, hex>\t<checkpoint file name>
//   <delta records, as before>

// v3 (cx-platform-store#15): `S` names the base image and an `L` record per
// level above it, oldest first. A v2 manifest (one `S`, no levels) is still
// read; a binary that knows only v2 refuses a v3 header (its first line is a
// malformed two-field record there) rather than ignore the levels.
//   CXREFS\tv3
//   S\t<CRC-32 of the base image, hex>\t<file name>
//   L\t<CRC-32 of a level, hex>\t<file name>      (zero or more)
//   <delta records>
const cxpack_refs_header = 'CXREFS\tv3'
const cxpack_refs_header_v2 = 'CXREFS\tv2'
const cxpack_refs_magic = 'CXREFS02'
const cxpack_refs_prefix = '.cxpack-refs-'
// A checkpoint is taken once the manifest's delta records exceed the store's
// floor (store_refs_floor: this one, or more on a large store): the hot tier
// becomes a new level (store_refs_cold.v), so the delta an open replays stays
// below the floor whatever the store's age. The levels fold
// into a new base once they pass a quarter of the live refs (geometric: the
// bytes the base rewrites take stay linear in the store's final size).
const cxpack_checkpoint_floor = 4096

// cx-platform-store#60: on a store past cxpack_checkpoint_floor x
// cxpack_checkpoint_live_share live refs the floor is one part in that share
// of them (the delta an open replays stays under 1 % of the store's refs), and
// never over cxpack_checkpoint_floor_max: the checkpoint's freeze encodes the
// delta on the op-lock, so the delta is what every writer waits for. A
// checkpoint every 4,096 records was one every 2,048 puts whatever the store
// held, and each costs the writers its freeze, its job's file sync and its
// adoption (store_refs_floor_60_test.v).
const cxpack_checkpoint_live_share = 128
const cxpack_checkpoint_floor_max = 4 * cxpack_checkpoint_floor

// cxpack_floor_for — the checkpoint floor of a store with `live` refs
fn cxpack_floor_for(live int) int {
	share := live / cxpack_checkpoint_live_share
	if share <= cxpack_checkpoint_floor {
		return cxpack_checkpoint_floor
	}
	return if share > cxpack_checkpoint_floor_max { cxpack_checkpoint_floor_max } else { share }
}

// store_refs_floor — this store's checkpoint floor: the one it sets (tests
// lower it), else the rule for the refs it holds (documents and aliases)
fn store_refs_floor(ms &MemStore) int {
	if ms.refs_floor > 0 {
		return ms.refs_floor
	}
	// cx-private#2037 P13X (CX_2037_W1LEAN): a small store's floor is a quarter
	if w1lean_on() {
		return cxpack_floor_for_lean(store_root_count(ms) + store_alias_count(ms))
	}
	return cxpack_floor_for(store_root_count(ms) + store_alias_count(ms))
}

// refs_put_u16 / refs_put_u32 append a little-endian field, its bytes written
// through the buffer, not pushed one by one (cxstore.bytes_put_le,
// cx-platform-store#26)
fn refs_put_u16(mut b []u8, v int) {
	cxstore.bytes_put_le(mut b, u64(u32(v)), 2)
}

fn refs_put_u32(mut b []u8, v int) {
	cxstore.bytes_put_le(mut b, u64(u32(v)), 4)
}

// store_cxpack_refs_encode serializes the live refs (docs and aliases in
// order, erased in erased_order) as one CXREFS03 image (store_refs_cold.v):
// read in place by the next open, never loaded.
fn store_cxpack_refs_encode(ms &MemStore) []u8 {
	docs, als, erased := store_cxpack_refs_live(ms)
	return cold_refs_encode(docs, als, erased)
}

// store_cxpack_refs_live — the live refs (docs, aliases, erased) in
// insertion order, from the hot tier over the cold stack
fn store_cxpack_refs_live(ms &MemStore) ([]ColdDoc, []ColdAlias, [][]string) {
	keys := store_root_keys(ms)
	mut docs := []ColdDoc{cap: keys.len}
	for h in keys {
		if r := ms.obj_roots[h] {
			docs << ColdDoc{
				key:  h
				root: r
				blob: h in ms.blob_kind
			}
			continue
		}
		if ms.cold == unsafe { nil } || h in ms.cold_dead {
			continue
		}
		root, blob := ms.cold.doc_root_blob(h) or { continue }
		docs << ColdDoc{
			key:  h
			root: root
			blob: blob
		}
	}
	names := store_alias_names(ms)
	mut als := []ColdAlias{cap: names.len}
	for a in names {
		v := store_alias(ms, a) or { continue }
		als << ColdAlias{
			name:  a
			value: v
		}
	}
	mut erased := [][]string{cap: ms.erased_order.len}
	for h in ms.erased_order {
		t := ms.erased[h] or { continue }
		erased << [h, t]
	}
	return docs, als, erased
}

// store_cxpack_refs_encode_chunks — store_cxpack_refs_encode's live refs as
// a base of at most `cap` records an image (cold_refs_encode_chunks)
fn store_cxpack_refs_encode_chunks(ms &MemStore, cap int) [][]u8 {
	docs, als, erased := store_cxpack_refs_live(ms)
	return cold_refs_encode_chunks(docs, als, erased, cap)
}

// store_refs_rebase_due — the next checkpoint folds the whole stack and the
// hot tier into a new base: a store's first; under the cold cap, once the
// levels pass a quarter of the live refs; and past the cap (cx-private#2036),
// once the stack holds more than twice the live refs and a cap besides —
// records shadowed by the levels above them, which no merge past the cap
// clears. A voter that catches up from images rewrites its request-id window
// at every install (grp_image_now_record), so past the cap its stack grew by
// a window an install for its whole life (kind5: 495 levels, 23 GB). The
// rebase reads every live ref once for at least the live refs' worth of
// records written since the last one.
fn store_refs_rebase_due(ms &MemStore, live int, hot int, cap int) bool {
	if ms.cold == unsafe { nil } {
		return true
	}
	upper := ms.cold.levels_size()
	if live <= cap {
		return upper + hot > live / 4
	}
	return ms.cold.levels[0].size() + upper + hot > 2 * live + cap
}

// store_cxpack_refs_encode_level serializes the hot tier as a level over the
// cold stack: the docs and aliases new since the last checkpoint (in order),
// the overrides of cold ones, and the cold ones removed since.
fn store_cxpack_refs_encode_level(ms &MemStore) []u8 {
	mut docs := []ColdDoc{cap: ms.obj_roots.len}
	mut in_order := map[string]bool{}
	for k in ms.doc_order {
		in_order[k] = true
		root := ms.obj_roots[k] or { continue }
		docs << ColdDoc{
			key:  k
			root: root
			blob: k in ms.blob_kind
		}
	}
	for k, root in ms.obj_roots {
		if k !in in_order {
			docs << ColdDoc{
				key:  k
				root: root
				blob: k in ms.blob_kind
				over: true
			}
		}
	}
	mut als := []ColdAlias{cap: ms.aliases.len}
	mut a_order := map[string]bool{}
	for a in ms.alias_order {
		a_order[a] = true
		v := ms.aliases[a] or { continue }
		als << ColdAlias{
			name:  a
			value: v
		}
	}
	for a, v in ms.aliases {
		if a !in a_order {
			als << ColdAlias{
				name:  a
				value: v
				over:  true
			}
		}
	}
	mut erased := [][]string{cap: ms.erased_order.len}
	for h in ms.erased_order {
		t := ms.erased[h] or { continue }
		erased << [h, t]
	}
	return cold_refs_encode_level(docs, als, erased, ms.cold_dead.keys(), ms.cold_alias_dead.keys(),
		store_root_count(ms), store_alias_count(ms))
}

struct RefsReader {
	data []u8
mut:
	pos int
	bad bool
}

fn (mut r RefsReader) u16() int {
	if r.pos + 2 > r.data.len {
		r.bad = true
		return 0
	}
	v := int(r.data[r.pos]) | (int(r.data[r.pos + 1]) << 8)
	r.pos += 2
	return v
}

fn (mut r RefsReader) u32() int {
	if r.pos + 4 > r.data.len {
		r.bad = true
		return 0
	}
	v := int(u32(r.data[r.pos]) | (u32(r.data[r.pos + 1]) << 8) | (u32(r.data[r.pos + 2]) << 16) | (u32(r.data[r.pos +
		3]) << 24))
	r.pos += 4
	return v
}

fn (mut r RefsReader) text(n int) string {
	if n < 0 || r.pos + n > r.data.len {
		r.bad = true
		return ''
	}
	s := r.data[r.pos..r.pos + n].bytestr()
	r.pos += n
	return s
}

fn (mut r RefsReader) raw(n int) []u8 {
	if n < 0 || r.pos + n > r.data.len {
		r.bad = true
		return []u8{}
	}
	s := r.data[r.pos..r.pos + n].clone()
	r.pos += n
	return s
}

// store_cxpack_refs_install reads the checkpoint at `path`, verifies its
// trailer against the manifest's recorded `want` hash, and installs it as the
// refs state the delta then replays over. Any mismatch is a hard error: the
// manifest names this exact image, so a missing, torn or altered checkpoint
// is corruption (#129-C), never an empty store.
// store_cxpack_refs_install_stack installs the images the manifest header
// names — `sums[i]`/`names[i]`, the base first — as the cold tier.
fn store_cxpack_refs_install_stack(mut ms MemStore, sums []string, names []string) ! {
	if names.len == 1 {
		store_cxpack_refs_install(mut ms, os.join_path(ms.root, names[0]), sums[0])!
		return
	}
	mut levels := []&ColdRefs{}
	for i, n in names {
		c := cold_refs_open(os.join_path(ms.root, n), sums[i]) or {
			for mut l in levels {
				l.close()
			}
			return error('cxpack ${ms.root}: ${err.msg()}')
		}
		levels << c
	}
	st := cold_stack_of(levels, names, sums)
	store_refs_adopt_cold(mut ms, st)
	for e in st.erased() or { return error('cxpack ${ms.root}: ${err.msg()}') } {
		store_replay_apply_erased(mut ms, e[0], e[1])
	}
}

fn store_cxpack_refs_install(mut ms MemStore, path string, want string) ! {
	mut magic := []u8{len: 8}
	if mut mf := os.open(path) {
		mf.read(mut magic) or {}
		mf.close()
	}
	if magic.bytestr() in [cold_refs_magic, cold_refs_magic4, cold_refs_magic5, cold_refs_magic6] {
		// cx-platform-store#15: a CXREFS03/04/05 image is the COLD tier —
		// mapped, read in place; the maps start empty and hold only the delta.
		c := cold_refs_open(path, want) or { return error('cxpack ${ms.root}: ${err.msg()}') }
		st := cold_stack_of([c], [os.base(path)], [want])
		store_refs_adopt_cold(mut ms, st)
		for e in st.erased() or { return error('cxpack ${ms.root}: ${err.msg()}') } {
			store_replay_apply_erased(mut ms, e[0], e[1])
		}
		return
	}
	data := os.read_bytes(path) or {
		return error('cxpack ${ms.root}: refs checkpoint ${os.base(path)} unreadable: ${err.msg()}')
	}
	if data.len < cxpack_refs_magic.len + 12 + 4 {
		return error('cxpack ${ms.root}: refs checkpoint ${os.base(path)} is truncated (${data.len} bytes)')
	}
	body := data[..data.len - 4]
	mut tr := RefsReader{
		data: data
		pos:  data.len - 4
	}
	trailer := u32(tr.u32())
	got := cxstore.crc32_ieee(body)
	if got != trailer || '${got:08x}' != want {
		return error('cxpack ${ms.root}: refs checkpoint ${os.base(path)} does not match the manifest (crc ${got:08x}, trailer ${trailer:08x}, manifest names ${want})')
	}
	if body[..cxpack_refs_magic.len].bytestr() != cxpack_refs_magic {
		return error('cxpack ${ms.root}: refs checkpoint ${os.base(path)} has a bad magic')
	}
	mut r := RefsReader{
		data: body
		pos:  cxpack_refs_magic.len
	}
	nd := r.u32()
	mut roots := map[string][]u8{}
	mut order := []string{cap: nd}
	mut blobs := map[string]bool{}
	for _ in 0 .. nd {
		if r.pos >= body.len {
			r.bad = true
			break
		}
		kind := body[r.pos]
		r.pos++
		key := r.text(r.u16())
		root := r.raw(32)
		if r.bad || (kind != `D` && kind != `B`) {
			r.bad = true
			break
		}
		if key !in roots {
			order << key
		}
		roots[key] = root
		if kind == `B` {
			blobs[key] = true
		}
	}
	na := if r.bad { 0 } else { r.u32() }
	mut aliases := map[string]string{}
	mut aorder := []string{cap: na}
	for _ in 0 .. na {
		name := r.text(r.u32())
		val := r.text(r.u16())
		if r.bad {
			break
		}
		if name !in aliases {
			aorder << name
		}
		aliases[name] = val
	}
	ne := if r.bad { 0 } else { r.u32() }
	mut erased := [][]string{}
	for _ in 0 .. ne {
		h := r.text(r.u16())
		t := r.text(r.u32())
		if r.bad {
			break
		}
		erased << [h, t]
	}
	if r.bad || r.pos != body.len {
		return error('cxpack ${ms.root}: refs checkpoint ${os.base(path)} is malformed at byte ${r.pos}')
	}
	ms.obj_roots = roots.move()
	ms.doc_order = order
	store_order_moved(mut ms)
	ms.blob_kind = blobs.move()
	ms.aliases = aliases.move()
	ms.grp_del = map[string]&GrpDelSet{} // cx-platform-store#185: the deleted sets are read again
	ms.alias_order = aorder
	for e in erased {
		store_replay_apply_erased(mut ms, e[0], e[1])
	}
}

// store_cxpack_checkpoint writes the live refs as a new BASE image (a
// compaction; the first checkpoint) and rewrites the manifest as the header
// naming it.
fn store_cxpack_checkpoint(mut ms MemStore) ! {
	store_ckpt_join(mut ms) // #784 S2b
	store_cxpack_checkpoint_mode(mut ms, true)!
}

// store_cxpack_checkpoint_mode takes a refs checkpoint. Unless `full` (or
// there is no cold tier yet, or the levels have passed a quarter of the
// live refs — then the whole stack and the hot tier fold into a new base),
// the hot tier is written as a new LEVEL and the two top levels merge while
// the lower is no more than twice the upper. Crash order: every new image
// lands (fsynced, atomic rename) BEFORE the manifest that names it, so a
// kill between leaves the old manifest — whole, naming images still on
// disk — plus unreferenced images the next checkpoint removes. The caller
// has made every object the live refs reference durable (a flush or a
// compaction).
fn store_cxpack_checkpoint_mode(mut ms MemStore, full_wanted bool) ! {
	// cx-private#2037 P24X: a leader's log append written after its lock is published first
	store_leadio_settle(mut ms)
	store_seal_join(mut ms)! // #784 lever (2): no manifest rewrite beside a seal's append
	mut ck := ck_meter() // P23X census (store_cklean_2037.v)
	live := store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
	hot := ms.obj_roots.len + ms.aliases.len + ms.cold_dead.len + ms.cold_alias_dead.len
	// cx-platform-store#16: the quarter rule's rebase rewrites EVERY live ref
	// (the image and the record list in memory at once), so a long-lived
	// store paid O(its history) at every rebase. Past the cold cap the stack
	// stops rebasing: levels merge up to the cap and stay, and a checkpoint
	// costs O(cap) however long the store has lived.
	cap := store_cold_cap(ms)
	// #784 S2b: a level a failed background job left only in memory has no
	// file a header could name — the stack folds into a new base
	full := full_wanted || store_refs_rebase_due(ms, live, hot, cap)
		|| ms.cold.levels.any(it.raw != unsafe { nil } || it.im.mem)
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	if full {
		// past the cap the base is written in chunks of the cap (cx-private#2036)
		for img in store_cxpack_refs_encode_chunks(ms, cap) {
			name, sum := store_cxpack_refs_write(mut ms, img)!
			levels << cold_refs_open(os.join_path(ms.root, name), sum) or {
				return error('cxpack ${ms.root}: refs checkpoint reopen failed: ${err.msg()}')
			}
			names << name
			sums << sum
		}
	} else {
		levels = ms.cold.levels.clone()
		names = ms.cold.names.clone()
		sums = ms.cold.sums.clone()
		name, sum := store_cxpack_refs_write(mut ms, store_cxpack_refs_encode_level(ms))!
		levels << cold_refs_open(os.join_path(ms.root, name), sum) or {
			return error('cxpack ${ms.root}: refs level reopen failed: ${err.msg()}')
		}
		names << name
		sums << sum
		for levels.len >= 3 && levels[levels.len - 2].size() <= 2 * levels[levels.len - 1].size()
			&& levels[levels.len - 2].size() + levels[levels.len - 1].size() <= cap {
			img := cold_merge_top(cold_stack_of(levels, names, sums)) or {
				return error('cxpack ${ms.root}: refs level merge failed: ${err.msg()}')
			}
			mname, msum := store_cxpack_refs_write(mut ms, img)!
			merged := cold_refs_open(os.join_path(ms.root, mname), msum) or {
				return error('cxpack ${ms.root}: refs level reopen failed: ${err.msg()}')
			}
			// the merged pair stays mapped by the current stack until the
			// adopt below; a level written by this checkpoint is ours to close
			mut upper := levels[levels.len - 1]
			if !cold_holds(ms.cold.levels, upper) {
				upper.close()
			}
			mut lower := levels[levels.len - 2]
			if !cold_holds(ms.cold.levels, lower) {
				lower.close()
			}
			levels = levels[..levels.len - 2].clone()
			names = names[..names.len - 2].clone()
			sums = sums[..sums.len - 2].clone()
			levels << merged
			names << mname
			sums << msum
		}
	}
	mut hdr := '${cxpack_refs_header}\nS\t${sums[0]}\t${names[0]}\n'
	for i in 1 .. names.len {
		hdr += 'L\t${sums[i]}\t${names[i]}\n'
	}
	// cx-platform-store#17: this image holds every refs record the active log
	// carries, so the manifest says so (W line) and a reopen applies only the
	// ones appended after it.
	wgen, wn := store_active_refs_gen_n(ms)
	if ms.obj_pack.active_on() && wn > 0 {
		hdr += cxpack_wal_mark(wgen, wn)
	}
	mp := os.join_path(ms.root, cxpack_manifest)
	mtmp := mp + '.tmp.${os.getpid()}'
	store_write_file_sync(mtmp, hdr) or {
		return error('cxpack ${ms.root}: manifest header write failed: ${err.msg()}')
	}
	os.mv(mtmp, mp) or {
		os.rm(mtmp) or {}
		return error('cxpack ${ms.root}: manifest header rename failed: ${err.msg()}')
	}
	cxstore.held_replaced()
	ms.cold_unheaded = false
	if ms.obj_pack.active_on() && wn > 0 {
		ms.obj_pack.refs_persisted_upto(wn)
	}
	store_cxpack_refs_sweep(ms.root, names)
	ms.refs_delta = 0
	// cx-platform-store#15: the images just named ARE the refs now — the
	// stack is the cold tier and the maps let go (the erased records stay:
	// they are few and in memory either way). Every record in it is
	// durable, so the flush watermarks restart from an empty hot tier.
	st := cold_stack_of(levels, names, sums)
	// the stack holds the store's documents in their order: what a visit kept stands
	// (cx-platform-store#109 slice K)
	stand := store_col_stand_hold(mut ms)
	store_refs_adopt_cold(mut ms, st)
	store_col_stand_restamp(mut ms, stand)
	store_graph_seed_watermarks(mut ms)
	ms.refs_crc = st.top_sum()
	// the lineage seals at the same point (store_lineage_cold.v)
	store_lineage_seal(mut ms, ms.refs_crc, true)
	ck.to(ck_sync)
	store_ck_done(&ck, full, true)
}

fn cold_holds(levels []&ColdRefs, l &ColdRefs) bool {
	for x in levels {
		if voidptr(x) == voidptr(l) {
			return true
		}
	}
	return false
}

// store_cxpack_refs_write lands one image under a fresh generation (never
// over a name the manifest may still hold) and answers its name and CRC.
fn store_cxpack_refs_write(mut ms MemStore, img []u8) !(string, string) {
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	ms.refs_gen++
	name := cxpack_refs_prefix + '${ms.refs_gen:08}'
	path := os.join_path(ms.root, name)
	tmp := path + '.tmp.${os.getpid()}'
	store_write_bytes_sync(tmp, img) or {
		os.rm(tmp) or {}
		return error('cxpack ${ms.root}: refs checkpoint write failed: ${err.msg()}')
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return error('cxpack ${ms.root}: refs checkpoint rename failed: ${err.msg()}')
	}
	return name, sum
}

// store_refs_adopt_cold installs `st` as the cold tier: the hot maps and the
// tombstone sets restart empty (the stack holds every live ref). A level of
// the old stack the new one does not hold is unmapped.
fn store_refs_adopt_cold(mut ms MemStore, st &ColdStack) {
	// P7X-FIX: no free reader between the levels' close and the swap
	cold_retire_begin()
	if ms.cold != unsafe { nil } {
		for mut l in ms.cold.levels {
			if !cold_holds(st.levels, l) {
				sfilt_job_release(ms.cold.sfilt, voidptr(l))
				l.close()
			}
		}
	}
	store_sfilt_adopt(mut ms, st)
	ms.cold = st
	cold_retire_end()
	ms.obj_roots = map[string][]u8{}
	ms.doc_order = []
	store_order_moved(mut ms)
	ms.blob_kind = map[string]bool{}
	ms.aliases = map[string]string{}
	ms.alias_order = []
	ms.cold_dead = map[string]bool{}
	ms.cold_dead_dirty = []
	ms.cold_alias_dead = map[string]bool{}
	ms.cold_alias_dead_dirty = []
}

// store_cxpack_refs_sweep removes every checkpoint file but those in `keep`
// (the ones the manifest names) — superseded images and a crash's
// unreferenced ones.
fn store_cxpack_refs_sweep(root string, keep []string) {
	for e in os.ls(root) or { return } {
		if e.starts_with(cxpack_refs_prefix) && e !in keep && !e.starts_with(cxpack_sfilt_prefix) {
			os.rm(os.join_path(root, e)) or {}
		}
	}
}

// cold_merge_cap — the largest cold image a merge writes, in records
// (cx-platform-store#16). Every merge of the refs levels and of the lineage
// segments holds its inputs' records and the merged image in memory, so the
// cap bounds a checkpoint's and a seal's footprint; past it the images stay
// separate (a lookup reads one more level per cap of history).
const cold_merge_cap = 1 << 18

// store_cold_cap answers the merge cap this store's checkpoints respect.
fn store_cold_cap(ms &MemStore) int {
	return if ms.cold_cap > 0 { ms.cold_cap } else { cold_merge_cap }
}

// store_cxpack_refs_due answers whether the manifest's delta has outgrown the
// checkpoint threshold.
fn store_cxpack_refs_due(ms &MemStore) bool {
	return ms.refs_delta > store_refs_floor(ms)
}

fn store_write_bytes_sync(path string, content []u8) ! {
	mut f := os.create(path)!
	f.write(content) or {
		f.close()
		return err
	}
	f.flush()
	cxstore.durable_sync(f.fd, .full)
	f.close()
}

// store_write_bytes_image writes an image file a later manifest or sidecar
// names, synced plain (cxstore.image_sync) when `flush`: the naming file is
// flushed `full` after it, and on macOS that F_FULLFSYNC drains this file too
// (store.md §10.1, "One device flush per background job";
// cx-platform-store#32). A seal at durability `none` passes false: no device
// flush (cx-platform-store#47). A failed sync is an error.
fn store_write_bytes_image(path string, content []u8, flush bool) ! {
	mut f := os.create(path)!
	f.write(content) or {
		f.close()
		return err
	}
	f.flush()
	ok := !flush || cxstore.image_sync(f.fd)
	f.close()
	if !ok {
		return error('fsync failed')
	}
}
