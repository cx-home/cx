@[has_globals]
module store

import os
import cxstore
import cx
import encoding.hex

// store_lineage.v — durable feed lineage across daemon restarts (#764,
// RULED: FL-1; xsp_store_profile.md §5.1/§5.2).
//
// The three data planes (docs / refs / aliases) get what the revocations
// plane already had: durable, monotonic, journal-backed positions that
// survive restart. Every local durable substrate keeps an append-ordered
// lineage SIDECAR log beside its state; each live act appends ONE record at
// write time through the same funnel that records the in-memory act
// (store_feed_append) — one log, two media. On boot the sidecar is replayed
// and VERIFIED before it is trusted (header + epoch intact, per-stream
// density above the retention floors, retained-acts fold agreeing with the
// loaded snapshot); a clean replay restores the persisted epoch token,
// floors, and positions — a prior-boot resume cursor RESUMES. Any mismatch
// (torn tail, a crash between the lineage append and the state append, a
// store mutated by a pre-lineage binary) discards the sidecar, mints a
// FRESH epoch, and reseeds from the snapshot — exactly the pre-FL-1
// behavior: the failure mode is the honest typed refusal + re-seed
// (CXER5020), never a gap served silently.
//
// Retention is explicit and bounded: when the sidecar accumulates
// redundancy (records > 2 × live entities + 64 — the file-index log's own
// compaction heuristic) it is rewritten as the state-compacted story (the
// latest act per live entity, erase evidence included — attribution
// survives compaction, the E-record precedent) at their ORIGINAL positions,
// and each stream's retention FLOOR rises to its highest compacted-away
// position. Invariant: above its floor every stream is dense (floor+1 …
// head, gap-free); at or below the floor only the sparse state story
// remains. A resume cursor below a floor (or above a head — a position this
// lineage never issued) refuses typed; everything else replays gapless.

const store_lineage_name = '.cxstore-lineage'
const store_lineage_header = 'CXLINEAGE\tv1'

// store_lineage_path_of resolves the sidecar path for a store's substrate.
// Directory-rooted substrates keep it under the root; file-rooted ones
// beside the file. '' = no local sidecar file (mem:// loses the store
// itself at exit and remote-proxy mounts keep no local lineage — both keep
// the seed-per-boot behavior, FL-1 §1; the bucket-mounted substrates keep
// their lineage as OBJECTS instead — s3 subtree, FL-2 #885, and a columnar
// store hosted as one s3 object, FL-3 #887 (root '' there, so the guard
// below already declines) — see store_s3_lineage.v. A columnar store over a
// LOCAL root takes the sidecar beside its Parquet/Arrow file.)
fn store_lineage_path_of(ms &MemStore) string {
	if ms.root == '' {
		return ''
	}
	match ms.backend {
		'file', 'cxpack', 'cxobj' {
			return os.join_path(ms.root, store_lineage_name)
		}
		'columnar' {
			return ms.root + store_lineage_name
		}
		else {
			return ''
		}
	}
}

// ── record shapes ────────────────────────────────────────────────────────
// W\t<log-gen-hex16>\t<n>                 — the first n lineage records of
//                                            the cxpack active log <gen> are
//                                            in this sidecar (cx-platform-
//                                            store#25; store.md §10.1 "The
//                                            active log carries the lineage
//                                            acts")
// E\t<epoch-token>\t0                      — the durable epoch (once, first)
// F\t<key-len>\t<floor>\t<head>\n<key>\n   — per-stream retention floor +
//                                            head (head carries dead streams
//                                            whose positions must stay
//                                            monotonic forever)
// V\t<plane>\t<kind>\t<pos>\t<root-hex>\t<name-len>\t<hash-len>\n<name><hash>\n
//                                          — one act (name/hash are length-
//                                            prefixed: names may hold any
//                                            bytes, the A-record precedent)

// store_lineage_wal_mark — the sidecar record saying it holds the first n
// lineage records of the active log with generation `gen` (cx-platform-store#25).
fn store_lineage_wal_mark(gen u64, n int) string {
	return 'W\t${gen:016x}\t${n}\n'
}

// store_lineage_rides_log — cx-platform-store#25 (store.md §10.1, "The active
// log carries the lineage acts"): on a cxpack store whose active log is a
// CXPKLOG4 log a commit's acts ride its one log append, and the sidecar takes
// them when the log seals. Any other store appends them to the sidecar.
fn store_lineage_rides_log(ms &MemStore) bool {
	return ms.backend == 'cxpack' && ms.lineage_active && ms.lineage_path != ''
		&& !ms.read_only && ms.obj_pack != unsafe { nil } && ms.obj_pack.active_on()
		&& ms.obj_pack.lin_ok() && !store_lineage_is_bucket(ms)
}

// store_lineage_log_mark — for a sidecar rewrite that holds every act so far:
// the `W` record covering the active log's lineage records, with the log's
// generation and count ('' when it holds none). No seal is in flight when a
// rewrite runs (store_lineage_compact waits for none; a checkpoint never
// starts beside one), so the active log is the only one.
fn store_lineage_log_mark(ms &MemStore) (string, u64, int) {
	if ms.backend != 'cxpack' || ms.obj_pack == unsafe { nil } || !ms.obj_pack.active_on() {
		return '', u64(0), 0
	}
	gen, n := store_active_lin_gen_n(ms)
	if n == 0 {
		return '', gen, 0
	}
	return store_lineage_wal_mark(gen, n), gen, n
}

// store_lineage_log_marked — a rewrite holding the active log's first n
// lineage records landed: the log's records up to n are the sidecar's.
fn store_lineage_log_marked(mut ms MemStore, gen u64, n int) {
	if n == 0 || ms.obj_pack == unsafe { nil } {
		return
	}
	g, _ := store_active_lin_gen_n(ms)
	if g == gen {
		ms.obj_pack.lin_persisted_upto(n)
	} else if ms.obj_pack.sealing_on() && ms.obj_pack.sealing_gen() == gen {
		// cx-private#2037 P28X: the log the mark names rotated beside the
		// checkpoint job (CX_2037_SEALNOW) and seals now
		ms.obj_pack.sealing_lin_persisted_upto(n)
	}
}

// store_lineage_persist_log appends the active log's lineage records the
// sidecar lacks, then the `W` record for them, synced (plain fsync), before
// the log seals on the commit path (store_cxpack_persist_log_refs) or a close
// writes acts past them (cx-platform-store#25). Best-effort like every sidecar
// append: a failure leaves the gap the next boot's density check catches.
fn store_lineage_persist_log(mut ms MemStore) {
	// cx-private#2037 P24X: a leader's log append written after its lock is published first
	store_leadio_settle(mut ms)
	if ms.obj_pack == unsafe { nil } || !ms.obj_pack.active_on() || ms.read_only {
		return
	}
	lin, gen, n := ms.obj_pack.active_lin_state()
	if lin == '' {
		return
	}
	path := if ms.lineage_path != '' {
		ms.lineage_path
	} else if ms.feed_boot == '' {
		store_lineage_path_of(ms) // a seal before the lineage opened
	} else {
		''
	}
	if path == '' || !os.exists(path) {
		return
	}
	appended := ms.lineage_log.append_string(path, lin + store_lineage_wal_mark(gen, n), false) or {
		false
	}
	if !appended {
		return
	}
	cxstore.image_sync(ms.lineage_log.fd_now())
	ms.obj_pack.lin_persisted_upto(n)
}

// store_lineage_log_tail — the lineage records the logs hold past the `W`
// record naming each (`marks`: generation hex → count), the sealing log's
// first, as one byte stream that continues the sidecar's (cx-platform-store#25).
fn store_lineage_log_tail(ms &MemStore, marks map[string]int) []u8 {
	if ms.backend != 'cxpack' || ms.obj_pack == unsafe { nil } || store_lineage_is_bucket(ms) {
		return []u8{}
	}
	mut out := []u8{}
	for ll in ms.obj_pack.logs_lin_replayed() {
		skip := marks['${ll.gen:016x}'] or { 0 }
		for i, r in ll.lin {
			if ll.base + i >= skip {
				out << r.bytes()
			}
		}
	}
	return out
}

// store_lineage_log_marks_apply — after a trusted load: each log's records up
// to its `W` record are the sidecar's.
fn store_lineage_log_marks_apply(mut ms MemStore, marks map[string]int) {
	if ms.backend != 'cxpack' || ms.obj_pack == unsafe { nil } || store_lineage_is_bucket(ms) {
		return
	}
	for li, ll in ms.obj_pack.logs_lin_replayed() {
		skip := marks['${ll.gen:016x}'] or { continue }
		if li == 0 && ms.obj_pack.sealing_on() {
			ms.obj_pack.sealing_lin_persisted_upto(skip)
		} else {
			ms.obj_pack.lin_persisted_upto(skip)
		}
	}
}

fn store_lineage_epoch_record(token string) string {
	return 'E\t${token}\t0\n'
}

fn store_lineage_floor_record(key string, floor i64, head i64) string {
	return 'F\t${key.len}\t${floor}\t${head}\n${key}\n'
}

// store_lineage_floor_record_into writes store_lineage_floor_record's text at
// the end of `b` (the s3 full object's one buffer, cx-platform-store#168)
fn store_lineage_floor_record_into(mut b []u8, key string, floor i64, head i64) {
	b << `F`
	b << `\t`
	lin_put_i64(mut b, key.len)
	b << `\t`
	lin_put_i64(mut b, floor)
	b << `\t`
	lin_put_i64(mut b, head)
	b << `\n`
	lin_put_str(mut b, key)
	b << `\n`
}

// An aliases-plane act's position field is `<pos>:<plane pos>` (its alias's
// stream, then the plane's one stream — cx-platform-store#27); a record
// written before carries `<pos>` alone, and the load numbers the plane.
//
// cx-platform-store#26: written into one buffer — the interpolation built the
// position, the root's hex and both lengths as strings first (145 of a
// 1,000,000-row put-docs run's samples, one act per document and per alias).
// store_lineage_act_record_text is the record as the interpolation writes it.
fn store_lineage_act_record(a StoreAdvance) string {
	mut b := []u8{cap: 64 + a.plane.len + a.kind.len + 2 * a.root.len + a.name.len + a.hash.len}
	store_lineage_act_record_into(mut b, a)
	b << 0
	return unsafe { tos(b.data, b.len - 1) }
}

// store_lineage_act_record_into writes the act's record at the end of `b`
// (a batch's records in one buffer, store_lineage_drain_on)
fn store_lineage_act_record_into(mut b []u8, a StoreAdvance) {
	b << `V`
	b << `\t`
	lin_put_str(mut b, a.plane)
	b << `\t`
	lin_put_str(mut b, a.kind)
	b << `\t`
	lin_put_i64(mut b, a.pos)
	if a.ppos > 0 {
		b << `:`
		lin_put_i64(mut b, a.ppos)
	}
	b << `\t`
	for x in a.root {
		b << lin_hex_digits[x >> 4]
		b << lin_hex_digits[x & 15]
	}
	b << `\t`
	lin_put_i64(mut b, a.name.len)
	b << `\t`
	lin_put_i64(mut b, a.hash.len)
	b << `\n`
	lin_put_str(mut b, a.name)
	lin_put_str(mut b, a.hash)
	b << `\n`
}

fn store_lineage_act_record_text(a StoreAdvance) string {
	pos := if a.ppos > 0 { '${a.pos}:${a.ppos}' } else { '${a.pos}' }
	return 'V\t${a.plane}\t${a.kind}\t${pos}\t${a.root.hex()}\t${a.name.len}\t${a.hash.len}\n${a.name}${a.hash}\n'
}

const lin_hex_digits = '0123456789abcdef'

fn lin_put_str(mut b []u8, s string) {
	if s.len > 0 {
		unsafe { b.push_many(s.str, s.len) }
	}
}

// lin_put_i64 writes `v` in decimal, as `${v}` does
fn lin_put_i64(mut b []u8, v i64) {
	if v == 0 {
		b << `0`
		return
	}
	mut u := if v < 0 { u64(-(v + 1)) + 1 } else { u64(v) }
	if v < 0 {
		b << `-`
	}
	mut d := [20]u8{}
	mut n := 0
	for u > 0 {
		d[n] = u8(`0` + u % 10)
		u /= 10
		n++
	}
	for n > 0 {
		n--
		b << d[n]
	}
}

// store_lineage_pos_field parses an act's position field: `<pos>` or, on
// the aliases plane, `<pos>:<plane pos>` (ppos 0 = not recorded).
fn store_lineage_pos_field(d []u8, a int, b int, plane string) ?(i64, i64) {
	mut colon := -1
	for i in a .. b {
		if d[i] == `:` {
			colon = i
			break
		}
	}
	if colon < 0 {
		return store_lineage_digits(d, a, b)?, i64(0)
	}
	if plane != 'aliases' {
		return none
	}
	ppos := store_lineage_digits(d, colon + 1, b)?
	if ppos < 1 {
		return none
	}
	return store_lineage_digits(d, a, colon)?, ppos
}

// ── boot: load-else-seed ─────────────────────────────────────────────────

// store_feed_open establishes the store's lineage at registration: reload
// the persisted lineage when it verifies (positions survive the restart),
// else seed from the snapshot exactly as before FL-1 (first boot / upgraded
// store / discarded sidecar) and write the initial sidecar. Runs ONCE per
// MemStore (store_register), before any live mutation can interleave.
// store_s3_feed_open runs a writable s3 store's lineage open BEFORE the
// registry (cx-platform-store#119): a failed lineage LIST / GET fails the open
// with nothing written. On success the lineage is established (feed_boot
// set), so store_register's store_feed_open is a no-op.
fn store_s3_feed_open(mut ms MemStore) ! {
	if ms.feed_boot != '' || !store_lineage_is_bucket(ms) {
		return
	}
	store_s3_lineage_open(mut ms)!
}

fn store_feed_open(mut ms MemStore) {
	if ms.feed_boot != '' {
		return
	}
	if store_lineage_is_bucket(ms) {
		// FL-2 (#885) / FL-3 (#887): the bucket-mounted substrates keep their
		// lineage as objects (per-segment appends under a generation guard) —
		// same load-else-seed contract, different medium (store_s3_lineage.v).
		// A failed lineage read here (an open that cannot fail at this point:
		// the columnar mount) keeps the volatile story and writes nothing; the
		// writable s3 open runs store_s3_feed_open first and fails instead
		// (cx-platform-store#119).
		store_s3_lineage_open(mut ms) or { store_feed_seed(mut ms) }
		return
	}
	ms.lineage_path = store_lineage_path_of(ms)
	if store_lineage_load(mut ms) {
		ms.lineage_active = !ms.read_only
		return
	}
	store_feed_seed(mut ms)
	if ms.lineage_path != '' && !ms.read_only {
		if store_lineage_write_full(mut ms) {
			ms.lineage_active = true
		} else {
			// durable lineage unavailable this boot (disk fault): keep the
			// process-lifetime story — the volatile epoch already refuses
			// prior cursors honestly. Never leave a torn sidecar behind.
			os.rm(ms.lineage_path) or {}
			cxstore.held_replaced()
			ms.lineage_path = ''
		}
	}
}

// store_lineage_load replays + verifies the sidecar file. true = the lineage
// is trusted and installed (epoch, floors, heads, retained acts); false = the
// caller reseeds fresh (the sidecar, if any, is rewritten by the seed path).
fn store_lineage_load(mut ms MemStore) bool {
	p := ms.lineage_path
	if p == '' || !os.exists(p) {
		return false
	}
	data := os.read_bytes(p) or { return false }
	return store_lineage_install(mut ms, data)
}

// LineageCursor — a byte cursor with the sidecar's read discipline (lines +
// length-prefixed raw payloads), so ONE parser serves both lineage media:
// the local sidecar file (FL-1) and the concatenated s3 bucket objects
// (FL-2, store_s3_lineage.v).
struct LineageCursor {
	data []u8
mut:
	pos int
}

// line returns the next line without its trailing newline; a final
// unterminated line returns its partial content (the torn-tail shape the
// record validation below then refuses). none = end of data.
fn (mut c LineageCursor) line() ?string {
	if c.pos >= c.data.len {
		return none
	}
	mut i := c.pos
	for i < c.data.len && c.data[i] != `\n` {
		i++
	}
	s := c.data[c.pos..i].bytestr()
	c.pos = if i < c.data.len { i + 1 } else { i }
	return s
}

// exact returns the next n raw bytes (names/hashes may hold any bytes,
// newlines included — the length prefix is the only authority).
fn (mut c LineageCursor) exact(n int) ?string {
	if n < 0 || c.pos + n > c.data.len {
		return none
	}
	s := c.data[c.pos..c.pos + n].bytestr()
	c.pos += n
	return s
}

// store_lineage_field reads one tab- (or, last, newline-) terminated field
// of an act record in place: its [start, end) and the cursor past the
// terminator. none = the record ends early (a torn or malformed line).
fn store_lineage_field(mut c LineageCursor, last bool) ?(int, int) {
	start := c.pos
	term := if last { u8(`\n`) } else { u8(`\t`) }
	mut i := start
	for i < c.data.len && c.data[i] != term {
		if c.data[i] == `\n` || (last && c.data[i] == `\t`) {
			return none // wrong field count
		}
		i++
	}
	if i >= c.data.len {
		return none
	}
	c.pos = i + 1
	return start, i
}

fn store_lineage_digits(d []u8, a int, b int) ?i64 {
	if a >= b || b - a > 18 {
		return none
	}
	mut v := i64(0)
	for i in a .. b {
		if d[i] < `0` || d[i] > `9` {
			return none
		}
		v = v * 10 + i64(d[i] - `0`)
	}
	return v
}

fn store_lineage_nibble(b u8) ?u8 {
	if b >= `0` && b <= `9` {
		return b - u8(`0`)
	}
	if b >= `a` && b <= `f` {
		return b - u8(`a`) + 10
	}
	if b >= `A` && b <= `F` {
		return b - u8(`A`) + 10
	}
	return none
}

fn store_lineage_same(d []u8, a int, b int, lit string) bool {
	if b - a != lit.len {
		return false
	}
	for i in 0 .. lit.len {
		if d[a + i] != lit[i] {
			return false
		}
	}
	return true
}

// store_lineage_read_act parses one `V` act record at the cursor:
// V\t<plane>\t<kind>\t<pos>\t<root-hex>\t<name-len>\t<hash-len>\n<name><hash>\n
// none = not a well-formed act (the caller distrusts the sidecar).
fn store_lineage_read_act(mut c LineageCursor) ?StoreAdvance {
	c.pos += 2
	d := c.data
	pa, pb := store_lineage_field(mut c, false)?
	plane := if store_lineage_same(d, pa, pb, 'docs') {
		'docs'
	} else if store_lineage_same(d, pa, pb, 'refs') {
		'refs'
	} else if store_lineage_same(d, pa, pb, 'aliases') {
		'aliases'
	} else {
		return none
	}
	ka, kb := store_lineage_field(mut c, false)?
	kind := if store_lineage_same(d, ka, kb, 'insert') {
		'insert'
	} else if store_lineage_same(d, ka, kb, 'retract') {
		'retract'
	} else if store_lineage_same(d, ka, kb, 'advance') {
		'advance'
	} else if store_lineage_same(d, ka, kb, 'erase') {
		'erase'
	} else {
		return none
	}
	sa, sb := store_lineage_field(mut c, false)?
	pos, ppos := store_lineage_pos_field(d, sa, sb, plane)?
	ra, rb := store_lineage_field(mut c, false)?
	if (rb - ra) % 2 != 0 {
		return none
	}
	mut root := []u8{len: (rb - ra) / 2}
	for i in 0 .. root.len {
		hi := store_lineage_nibble(d[ra + 2 * i])?
		lo := store_lineage_nibble(d[ra + 2 * i + 1])?
		root[i] = (hi << 4) | lo
	}
	na, nb := store_lineage_field(mut c, false)?
	nlen := int(store_lineage_digits(d, na, nb)?)
	ha, hb := store_lineage_field(mut c, true)?
	hlen := int(store_lineage_digits(d, ha, hb)?)
	if c.pos + nlen + hlen + 1 > d.len {
		return none
	}
	name := d[c.pos..c.pos + nlen].bytestr()
	hash := d[c.pos + nlen..c.pos + nlen + hlen].bytestr()
	c.pos += nlen + hlen + 1
	if pos < 1 {
		return none
	}
	return StoreAdvance{
		plane: plane
		kind:  kind
		name:  name
		hash:  hash
		root:  root
		pos:   pos
		ppos:  ppos
	}
}

// store_lineage_install parses + verifies one complete lineage byte stream
// (header, epoch, floors, acts) and installs it on a clean replay. false =
// the bytes are not trusted; the caller reseeds fresh.
fn store_lineage_install(mut ms MemStore, data []u8) bool {
	mut cur := LineageCursor{
		data: data
	}
	hd := cur.line() or { return false }
	if hd != store_lineage_header {
		return false
	}
	mut token := ''
	mut floors := map[string]i64{}
	mut heads := map[string]i64{}
	mut last := map[string]i64{}
	mut acts := []StoreAdvance{}
	// cx-platform-store#15: a sealed sidecar's `C` record names the cold
	// image holding every act before it (store_lineage_cold.v).
	mut lc := &LinStack(unsafe { nil })
	mut g_segs := []&LinCold{}
	mut g_names := []string{}
	mut g_sums := []string{}
	mut installed := false
	defer {
		if !installed {
			for mut sg in g_segs {
				sg.close()
			}
		}
	}
	// cx-platform-store#25: `W` records name how many of a cxpack log's
	// lineage records the sidecar holds; the rest follow the sidecar's own
	mut marks := map[string]int{}
	mut in_log := false
	for {
		// cx-platform-store#15: an act record — nearly every line of a
		// sidecar — is read in place (no line copy, no split, interned
		// plane/kind, the root decoded straight from the bytes); the other
		// records keep the general path.
		if cur.pos + 1 < cur.data.len && cur.data[cur.pos] == `V` && cur.data[cur.pos + 1] == `\t` {
			mut a := store_lineage_read_act(mut cur) or { return false }
			if !store_lineage_plane_pos(mut a, floors, mut last, lc) {
				return false
			}
			key := store_feed_stream_key(a.plane, a.name)
			fl := floors[key] or { i64(0) }
			prev := last[key] or {
				if lc != unsafe { nil } { lc.head(key) } else { i64(0) }
			}
			if a.pos <= prev {
				return false // positions strictly increase within a stream
			}
			if a.pos > fl {
				base := if prev > fl { prev } else { fl }
				if a.pos != base + 1 {
					return false
				}
			}
			last[key] = a.pos
			acts << a
			continue
		}
		line := cur.line() or {
			if in_log {
				break
			}
			in_log = true
			tail := store_lineage_log_tail(ms, marks)
			if tail.len == 0 {
				break
			}
			cur = LineageCursor{
				data: tail
			}
			continue
		}
		if in_log {
			return false // a log's lineage records are acts only
		}
		parts := line.split('\t')
		if parts.len < 3 {
			return false
		}
		if parts[0] == 'W' {
			// the first n lineage records of the log <gen> are in the sidecar
			if parts.len != 3 || token == '' || parts[1].len != 16 {
				return false
			}
			n := store_lineage_digits(parts[2].bytes(), 0, parts[2].len) or { return false }
			marks[parts[1]] = int(n)
			continue
		}
		if parts[0] == 'E' {
			if token != '' || acts.len > 0 {
				return false // exactly one epoch record, before any act
			}
			token = parts[1]
			if token == '' {
				return false
			}
		} else if parts[0] == 'F' {
			if parts.len != 4 {
				return false
			}
			key := cur.exact(parts[1].int()) or { return false }
			cur.exact(1) or { return false }
			floor := parts[2].i64()
			head := parts[3].i64()
			if key == '' || floor < 0 || head < floor {
				return false
			}
			floors[key] = floor
			heads[key] = head
		} else if parts[0] == 'V' {
			if parts.len != 7 {
				return false
			}
			nlen := parts[5].int()
			hlen := parts[6].int()
			payload := cur.exact(nlen + hlen) or { return false }
			cur.exact(1) or { return false }
			pd := parts[3].bytes()
			pos, ppos := store_lineage_pos_field(pd, 0, pd.len, parts[1]) or { return false }
			mut a := StoreAdvance{
				plane: parts[1]
				kind:  parts[2]
				name:  payload[..nlen]
				hash:  payload[nlen..]
				root:  hex.decode(parts[4]) or { return false }
				pos:   pos
				ppos:  ppos
			}
			if a.plane !in sx_feed_planes || a.pos < 1 {
				return false
			}
			if !store_lineage_plane_pos(mut a, floors, mut last, lc) {
				return false
			}
			if a.kind !in ['insert', 'retract', 'advance', 'erase'] {
				return false
			}
			key := store_feed_stream_key(a.plane, a.name)
			fl := floors[key] or { i64(0) }
			prev := last[key] or { i64(0) }
			if a.pos <= prev {
				return false // positions strictly increase within a stream
			}
			if a.pos > fl {
				// dense above the floor: a gap here means an act was written
				// and lost (a failed append / torn tail) — never trusted.
				base := if prev > fl { prev } else { fl }
				if a.pos != base + 1 {
					return false
				}
			}
			last[key] = a.pos
			acts << a
		} else if parts[0] == 'G' {
			// an earlier sealed segment (cx-platform-store#15): after the
			// epoch, before the seal and any act, in order.
			if parts.len != 3 || token == '' || acts.len > 0 || lc != unsafe { nil }
				|| !parts[1].starts_with(store_lin_prefix(ms)) || parts[1].contains('/') {
				return false
			}
			g := lin_cold_open(os.join_path(os.dir(ms.lineage_path), parts[1]), parts[2]) or {
				return false
			}
			g_segs << g
			g_names << parts[1]
			g_sums << parts[2]
		} else if parts[0] == 'C' {
			// the seal: exactly one, after the epoch, before any act, and
			// only for the refs checkpoint this store opened from — any
			// other is a lineage the state cannot vouch for (reseed).
			if parts.len != 4 || token == '' || acts.len > 0 || lc != unsafe { nil }
				|| ms.refs_crc == '' || parts[3] != ms.refs_crc
				|| !parts[1].starts_with(store_lin_prefix(ms)) || parts[1].contains('/') {
				return false
			}
			top := lin_cold_open(os.join_path(os.dir(ms.lineage_path), parts[1]), parts[2]) or {
				return false
			}
			g_segs << top
			g_names << parts[1]
			g_sums << parts[2]
			lc = lin_stack_of(g_segs, g_names, g_sums)
		} else {
			return false
		}
	}
	if token == '' {
		return false
	}
	for key, pos in last {
		fh := heads[key] or { i64(0) }
		if pos > fh {
			heads[key] = pos
		}
	}
	for key, fl in floors {
		mut hd2 := heads[key] or { i64(0) }
		if lc != unsafe { nil } && lc.head(key) > hd2 {
			hd2 = lc.head(key)
		}
		if hd2 < fl {
			return false
		}
	}
	if lc != unsafe { nil } {
		// sealed: the image folded to the checkpoint when both were written;
		// the acts since must account for exactly the refs changed since.
		if !store_lineage_delta_matches(ms, acts) {
			return false
		}
	} else if !store_lineage_fold_matches(ms, acts) {
		return false
	}
	mut refs := map[string]bool{}
	for k, _ in heads {
		if k.starts_with('refs/') {
			refs[k['refs/'.len..]] = true
		}
	}
	if lc != unsafe { nil } {
		// cx-private#2033: the refs/ heads alone, by binary search — the
		// sealed heads hold one per alias, a journal entry each
		for k in lc.head_keys_prefixed('refs/') {
			refs[k['refs/'.len..]] = true
		}
	}
	store_lineage_log_marks_apply(mut ms, marks)
	ms.adv_refs = refs.move()
	ms.feed_boot = token
	ms.adv_floor = floors.move()
	ms.adv_pos = heads.move()
	ms.advances = acts
	ms.lineage_records = acts.len
	if lc != unsafe { nil } {
		store_sfilt_adopt_lin(mut ms, lc)
		ms.lin_cold = lc
		installed = true
		for nm in lc.names {
			g := nm[store_lin_prefix(ms).len..].int()
			if g > ms.lin_gen {
				ms.lin_gen = g
			}
		}
		ms.lineage_records += lc.nacts
	} else if g_segs.len > 0 {
		return false // segments without the seal naming them
	}
	return true
}

// store_lineage_plane_pos checks (or, for a record written before
// cx-platform-store#27, assigns) an aliases-plane act's position on the
// plane's one stream: strictly increasing, and dense above the plane's
// floor, as every stream's. A record that carries none takes the next
// position — the same number at every load of the same sidecar, and the
// sidecar's next rewrite records it.
fn store_lineage_plane_pos(mut a StoreAdvance, floors map[string]i64, mut last map[string]i64, lc &LinStack) bool {
	if a.plane != 'aliases' {
		return a.ppos == 0
	}
	k := store_alias_plane_key
	fl := floors[k] or { i64(0) }
	prev := last[k] or {
		if lc != unsafe { nil } { lc.head(k) } else { i64(0) }
	}
	base := if prev > fl { prev } else { fl }
	if a.ppos == 0 {
		a.ppos = base + 1
	} else if a.ppos <= prev || (a.ppos > fl && a.ppos != base + 1) {
		return false
	}
	last[k] = a.ppos
	return true
}

// store_lineage_fold_matches verifies the retained acts' fold against the
// snapshot the state load just produced: live docs (with roots), wire refs
// (with roots), alias targets, and the erased set must all agree — in both
// directions. A store a pre-lineage binary mutated, or a crash between the
// lineage append and the state append, lands here and is honestly reseeded.
fn store_lineage_fold_matches(ms &MemStore, acts []StoreAdvance) bool {
	mut doc_kind := map[string]string{}
	mut doc_root := map[string][]u8{}
	mut ref_root := map[string][]u8{}
	mut alias_val := map[string]string{}
	for a in acts {
		match a.plane {
			'docs' {
				doc_kind[a.hash] = a.kind
				doc_root[a.hash] = a.root
			}
			'refs' {
				ref_root[a.name] = a.root
			}
			'aliases' {
				if a.kind == 'retract' {
					alias_val.delete(a.name)
				} else {
					alias_val[a.name] = a.hash
				}
			}
			else {
				return false
			}
		}
	}
	mut live_docs := 0
	mut live_refs := 0
	no_root := []u8{}
	for key in store_root_keys(ms) {
		root := store_root(ms, key) or { no_root }
		mut tagged := true
		cx.cx_parse_tagged_address(key) or { tagged = false }
		if tagged {
			k := doc_kind[key] or { return false }
			if k != 'insert' {
				return false
			}
			dr := doc_root[key] or { return false }
			if dr != root {
				return false
			}
			live_docs++
		} else {
			rr := ref_root[key] or { return false }
			if rr != root {
				return false
			}
			live_refs++
		}
	}
	mut fold_live := 0
	mut fold_erased := 0
	for _, k in doc_kind {
		if k == 'insert' {
			fold_live++
		} else if k == 'erase' {
			fold_erased++
		}
	}
	if fold_live != live_docs || ref_root.len != live_refs {
		return false
	}
	if fold_erased != ms.erased.len {
		return false
	}
	for h, _ in ms.erased {
		if (doc_kind[h] or { '' }) != 'erase' {
			return false
		}
	}
	// cx-private#2059: a replication group's own aliases (cx-group/) have no
	// act (store_feed_append), so the fold accounts for every other alias
	if ms.names_lazy_order.len > 0 {
		// cx-platform-store#115 S3: an encrypted s3 open left the names
		// unread — count them by the fold's own names (no listing)
		n := store_lazy_alias_count_outside(ms, alias_val, grp_local_alias_prefix) or { return false }
		if alias_val.len != n {
			return false
		}
	} else if alias_val.len != store_alias_count(ms) - store_alias_prefixed(ms, grp_local_alias_prefix).len {
		return false
	}
	for name, target in alias_val {
		if (store_alias(ms, name) or { return false }) != target {
			return false
		}
	}
	return true
}

// ── write paths ──────────────────────────────────────────────────────────

// store_lineage_write_full streams the whole current lineage (epoch, floors,
// every retained act) to a temp sidecar and installs it atomically. Used by
// the first seed and by compaction. false = nothing installed.
fn store_lineage_write_full(mut ms MemStore) bool {
	// cx-private#2037 P24X: a leader's log append written after its lock is published first
	store_leadio_settle(mut ms)
	if ms.lineage_path == '' || ms.read_only {
		return false
	}
	tmp := ms.lineage_path + '.tmp.${os.getpid()}'
	mut f := os.create(tmp) or { return false }
	mut ok := true
	f.write_string('${store_lineage_header}\n') or { ok = false }
	if ok {
		f.write_string(store_lineage_epoch_record(ms.feed_boot)) or { ok = false }
	}
	if ok {
		mut fkeys := ms.adv_floor.keys()
		fkeys.sort()
		for k in fkeys {
			fl := ms.adv_floor[k] or { continue }
			hd := store_adv_head(ms, k)
			f.write_string(store_lineage_floor_record(k, fl, hd)) or {
				ok = false
				break
			}
		}
	}
	if ok && ms.lin_cold != unsafe { nil } {
		// cx-private#2033: a sealed lineage's compaction keeps the seal —
		// the segments as store_lineage_seal named them, then the tail
		f.write_string(store_lineage_seal_records(ms)) or { ok = false }
	}
	if ok {
		for a in ms.advances { // (compaction swaps in its retained list; the seed's list is whole)
			f.write_string(store_lineage_act_record(a)) or {
				ok = false
				break
			}
		}
	}
	// cx-platform-store#25: these acts include every one the active log holds
	mark, mgen, mn := store_lineage_log_mark(ms)
	if ok && mark != '' {
		f.write_string(mark) or { ok = false }
	}
	f.close()
	if !ok {
		os.rm(tmp) or {}
		return false
	}
	os.mv(tmp, ms.lineage_path) or {
		os.rm(tmp) or {}
		return false
	}
	cxstore.held_replaced()
	ms.lineage_records = ms.advances.len
	ms.lineage_pend = [] // every staged act is in the rewritten sidecar
	ms.lin_defer_from = -1
	store_lineage_log_marked(mut ms, mgen, mn)
	return true
}

// store_lineage_drain writes the acts staged inside group-commit scopes
// (#784 S2a) with ONE sidecar append, in staging order. Called by every flush
// that closes a scope (the group-commit leader, store_flush_release, an empty
// release) and before any direct append and the close. Best-effort like every
// sidecar append: a failure leaves a position gap the next boot's density
// check catches. Caller holds the op lock.
fn store_lineage_drain(mut ms MemStore) {
	// cx-platform-store#99: inside a put-docs call, the lineage's bytes
	lph := store_put_alloc_to(mut ms, put_alloc_lineage)
	defer {
		store_put_alloc_back(mut ms, lph)
	}
	store_lineage_defer_flush(mut ms)
	if ms.lineage_pend.len == 0 {
		return
	}
	if store_lineage_rides_log(ms) {
		// cx-platform-store#25: the acts ride the next flush's log append,
		// which they make owed
		ms.flush_dirty = true
		return
	}
	recs := ms.lineage_pend.join('')
	ms.lineage_pend = []
	if ms.lineage_path == '' || !ms.lineage_active || ms.read_only {
		return
	}
	ms.lineage_log.append_string(ms.lineage_path, recs, false) or {}
}

// ── a put-docs batch's records, rendered and written off the caller ───────
// cx-platform-store#26. A put-docs batch on a local columnar table staged one
// record text per document and per alias on the caller's thread
// (store_lineage_append 170 of put-docs' 4,194 calling-thread samples, w26 2M
// on box-2, store 691c668) and its release joined and appended them before the
// commit began (store_lineage_drain 282). The acts themselves are in
// ms.advances, in order, so the batch stages nothing more (ms.lin_defer, set
// by put-docs for the batch; ms.lin_defer_from, its first act's index), and
// the release hands them to a worker that renders every record into one
// buffer and appends it while the commit writes its part and level. The
// commit waits for the append before it renames its manifest
// (store_lineage_drain_join), so the sidecar holds the batch's acts before
// the state they record is the store's, as before.

// store_lineage_bg_drains counts the drains that ran on a worker
__global (
	store_lineage_bg_drains u64
)

// store_lineage_defer_flush renders the acts a batch left staged in
// ms.advances into ms.lineage_pend, after the records already there (earlier
// acts: nothing joins lineage_pend while acts wait in ms.advances — every
// writer of it calls this first): a drain on the caller's thread reads
// lineage_pend as before.
fn store_lineage_defer_flush(mut ms MemStore) {
	if ms.lin_defer_from < 0 {
		return
	}
	from := ms.lin_defer_from
	ms.lin_defer_from = -1
	if from >= ms.advances.len {
		return
	}
	for a in ms.advances[from..] {
		ms.lineage_pend << store_lineage_act_record(a)
	}
}

// store_lineage_drain_spawn — store_lineage_drain for a put-docs batch's
// release on a local columnar table: the staged records and the batch's acts
// go to a worker (store_lineage_drain_on), which the commit joins before its
// manifest (store_lineage_drain_join). false when there is nothing for a
// worker: the caller drains as before.
fn store_lineage_drain_spawn(mut ms MemStore) bool {
	if ms.lin_defer_from < 0 || ms.lin_drain.len > 0 || store_lineage_rides_log(ms)
		|| ms.lineage_path == '' || !ms.lineage_active || ms.read_only
		|| ms.lin_defer_from >= ms.advances.len {
		return false
	}
	lph := store_put_alloc_to(mut ms, put_alloc_lineage)
	defer {
		store_put_alloc_back(mut ms, lph)
	}
	acts := ms.advances[ms.lin_defer_from..]
	ms.lin_defer_from = -1
	pend := ms.lineage_pend
	ms.lineage_pend = []
	store_lineage_bg_drains++
	ms.lin_drain << spawn store_lineage_drain_on_w(ms, pend, acts)
	return true
}

// store_lineage_drain_on writes `pend` and then the records of `acts` with
// one sidecar append. It reads nothing else of the store and writes only the
// sidecar's held descriptor, which the caller leaves alone until it joins.
fn store_lineage_drain_on(msp &MemStore, pend []string, acts []StoreAdvance) {
	mut ms := unsafe { msp }
	mut n := 0
	for r in pend {
		n += r.len
	}
	for a in acts {
		n += 64 + a.plane.len + a.kind.len + 2 * a.root.len + a.name.len + a.hash.len
	}
	if ms.bulk_gc_term != 0 {
		// cx-platform-store#99: a bulk session's drains fill one held list
		// (one drain runs at a time: store_lineage_drain_spawn)
		if ms.lin_drain_buf.cap < n {
			ms.lin_drain_buf = []u8{cap: n + n / 4}
		} else {
			ms.lin_drain_buf.clear()
		}
		store_lineage_drain_fill(mut ms.lin_drain_buf, pend, acts)
		ms.lineage_log.append(ms.lineage_path, ms.lin_drain_buf, false) or {}
		return
	}
	mut b := []u8{cap: n}
	store_lineage_drain_fill(mut b, pend, acts)
	ms.lineage_log.append(ms.lineage_path, b, false) or {}
}

// store_lineage_drain_fill renders `pend` and then the records of `acts` into b
fn store_lineage_drain_fill(mut b []u8, pend []string, acts []StoreAdvance) {
	for r in pend {
		lin_put_str(mut b, r)
	}
	for a in acts {
		store_lineage_act_record_into(mut b, a)
	}
}

// store_lineage_drain_join waits for a drain on a worker (none: nothing)
fn store_lineage_drain_join(mut ms MemStore) {
	if ms.lin_drain.len == 0 {
		return
	}
	lph := store_put_alloc_to(mut ms, put_alloc_lineage)
	ms.lin_drain[0].wait()
	ms.lin_drain.clear()
	store_put_alloc_back(mut ms, lph)
}

// store_lineage_close_drain — the close's drain: acts staged that no flush
// carried reach the sidecar, after the active log's lineage records the
// sidecar lacks (cx-platform-store#25), so the sidecar stays in act order.
fn store_lineage_close_drain(mut ms MemStore) {
	store_lineage_defer_flush(mut ms)
	if ms.lineage_pend.len > 0 && store_lineage_rides_log(ms) {
		store_lineage_persist_log(mut ms)
		recs := ms.lineage_pend.join('')
		ms.lineage_pend = []
		ms.lineage_log.append_string(ms.lineage_path, recs, false) or {}
		return
	}
	store_lineage_drain(mut ms)
}

// store_lineage_take_pend — the acts a cxpack flush's log append carries
// (cx-platform-store#25): every staged act, when they ride the log; '' else.
fn store_lineage_take_pend(mut ms MemStore) string {
	store_lineage_defer_flush(mut ms)
	if ms.lineage_pend.len == 0 || !store_lineage_rides_log(ms) {
		return ''
	}
	return ms.lineage_pend.join('')
}

// store_lineage_append persists one live act (called from store_feed_append
// under the op lock, BEFORE the state append lands — append-ordered). A
// failed append is tolerated in-process (the in-memory lineage keeps
// serving this boot); the resulting position gap in the sidecar is caught
// by the next boot's density check, which discards the sidecar and reseeds
// under a fresh epoch — degraded retention, never silent divergence.
fn store_lineage_append(mut ms MemStore, a StoreAdvance) {
	if !ms.lineage_active {
		return
	}
	if store_lineage_is_bucket(ms) {
		// FL-2 (#885) / FL-3 (#887): one small object per act, monotonic name
		// under this store's mount — S3 PUT is atomic per key, so there is no
		// torn-tail shape; a failed PUT leaves the same position gap the
		// density check catches.
		store_s3_lineage_append(mut ms, a)
	} else {
		if ms.lineage_path == '' {
			return
		}
		if store_lineage_rides_log(ms) {
			// cx-platform-store#25: the act rides the flush's log append, the
			// same write as the state it records (store_cxpack_flush)
			store_lineage_defer_flush(mut ms)
			ms.lineage_pend << store_lineage_act_record(a)
		} else if ms.lin_defer && ms.flush_hold > 0 && ms.advances.len > 0 {
			// cx-platform-store#26: a put-docs batch that commits as one part
			// and level stages its acts as they stand in ms.advances (this
			// one is its last entry); its drain renders their records into
			// one buffer on a worker (store_lineage_drain_spawn), or
			// store_lineage_defer_flush renders them where a drain on the
			// caller's thread comes first
			if ms.lin_defer_from < 0 {
				ms.lin_defer_from = ms.advances.len - 1
			}
		} else if ms.flush_hold > 0 && (ms.backend in ['cxpack', 'file'] || store_columnar_is_local(ms)) {
			// #784 S2a: inside a group-commit scope the act is staged; the
			// flush covering the scope writes every staged act in one append
			// (store_lineage_drain), still before the state append lands. A
			// sidecar append per act ran under the op-lock and stalled behind
			// the leader's device flush (~22 % of the serialized append at W=64).
			// cx-platform-store#26: the same for every backend whose flush holds
			// its state appends until the scope's release (the file backend's
			// and a local columnar table's held records) — a put-docs batch
			// wrote one sidecar append per document and per alias, a third of
			// a 10M-row load's time.
			store_lineage_defer_flush(mut ms)
			ms.lineage_pend << store_lineage_act_record(a)
		} else {
			store_lineage_drain(mut ms)
			// cx-platform-store#17: held open across acts (one open, not one per
			// act); a missing sidecar is the failed-append case it always was.
			appended := ms.lineage_log.append_string(ms.lineage_path, store_lineage_act_record(a),
				false) or { false }
			if !appended {
				return
			}
		}
		ms.lineage_records++
	}
	// Bounded retention (FL-1 §4): compact when the log accumulates
	// materially more records than live entities — the file-index log's own
	// redundancy heuristic. Insert-only workloads never fire it.
	live := store_root_count(ms) + store_alias_count(ms) + ms.erased_order.len
	if ms.lineage_records > 2 * live + 64 {
		store_lineage_compact(mut ms)
	}
}

// store_lineage_compact rewrites the sidecar as the state-compacted story —
// the latest act per live entity (erase evidence retained: attribution
// survives compaction) at their ORIGINAL positions — and raises each
// stream's retention floor to its highest compacted-away position. The
// in-memory act list is left whole for this boot (live feeds hold indexes
// into it); only the durable retention and the floors move. Caller holds
// the op lock.
fn store_lineage_compact(mut ms MemStore) {
	if ms.read_only {
		return
	}
	if ms.ckpt_job != unsafe { nil } {
		return // #784 S2b: the sidecar is the job's to replace; compact after
	}
	if ms.seal_job != unsafe { nil } {
		return // cx-platform-store#25: the seal appends the sealing log's acts
	}
	if !store_lineage_is_bucket(ms) && ms.lineage_path == '' {
		return
	}
	// cx-private#2033 (the ownership move's 10 M row): a sealed lineage
	// compacts its tail alone and stays sealed. Folding the sealed prefix
	// back in (store_adv_all) held every sealed act in memory and wrote them
	// all to a flat sidecar with no `G` / `C` record, so every later open of
	// the store installed one act per entity of the whole chain (a daemon's
	// read-back client at 18-20 GB, box-p-p2m2a). The segments stay as they
	// are (their redundancy is on disk, read lazily); the tail since the seal
	// keeps each entity's latest act, whatever its kind — the delta check at
	// the next open needs a retract for a cold doc or alias gone since.
	sealed := ms.lin_cold != unsafe { nil } && !store_lineage_is_bucket(ms)
	all := if sealed { ms.advances } else { store_adv_all(ms) } // cx-platform-store#15: the sealed prefix too
	mut keep_at := map[string]int{} // entity key → index of its latest act
	for i, a in all {
		match a.plane {
			'docs' {
				keep_at['d/${a.hash}'] = i
			}
			'refs' {
				keep_at['r/${a.name}'] = i
			}
			'aliases' {
				keep_at['a/${a.name}'] = i
			}
			else {}
		}
	}
	mut keep := map[int]bool{}
	for ent, i in keep_at {
		a := all[i]
		if sealed {
			keep[i] = true
		} else if ent.starts_with('d/') {
			// live insert and erase evidence survive; a retracted doc's
			// whole history compacts away (the floor covers it).
			if a.kind == 'insert' || a.kind == 'erase' {
				keep[i] = true
			}
		} else if ent.starts_with('r/') {
			if store_has_root(ms, a.name) {
				keep[i] = true
			}
		} else {
			if a.kind != 'retract' && store_has_alias(ms, a.name) {
				keep[i] = true
			}
		}
	}
	mut floors := ms.adv_floor.clone()
	mut retained := []StoreAdvance{cap: keep.len}
	for i, a in all {
		if i in keep {
			retained << a
		} else {
			key := store_feed_stream_key(a.plane, a.name)
			if a.pos > (floors[key] or { i64(0) }) {
				floors[key] = a.pos
			}
			if a.ppos > (floors[store_alias_plane_key] or { i64(0) }) {
				floors[store_alias_plane_key] = a.ppos
			}
		}
	}
	saved := ms.advances
	ms.advances = retained
	mut old_floors := ms.adv_floor.move()
	ms.adv_floor = floors.move()
	// FL-2 (#885) / FL-3 (#887): the compacted rewrite lands per medium — the
	// atomic temp+rename sidecar rewrite on a local root; a generation-guarded
	// full object (new gen written first, old gen purged best-effort after) on
	// a bucket mount.
	persisted := if store_lineage_is_bucket(ms) {
		store_s3_lineage_write_compacted(mut ms)
	} else {
		store_lineage_write_full(mut ms)
	}
	if !persisted {
		ms.adv_floor = old_floors.move()
	}
	// this boot keeps serving from the whole in-memory list either way
	ms.advances = saved
}
