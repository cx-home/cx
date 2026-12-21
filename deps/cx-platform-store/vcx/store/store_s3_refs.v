module store

import cxstore
import strings

// store_s3_refs.v — the s3 refs manifest as a BASE + PARTS (cx-platform-store
// #110 slice S2). One commit PUTs the objects it adds, then ONE part holding
// its refs delta; nothing a commit writes depends on how many entries the
// store holds. The layout follows the lineage family (store_s3_lineage.v,
// RULED FL-2): per-key PUTs under monotonic names, a single writer per bucket
// root, no read-modify-write.
//
//   .cxstore-manifest                     the BASE: a full snapshot. Its first
//       line is `CXS3REFS2<TAB><generation>` — two fields, which the loader
//       before this change refuses as a malformed line, so an older binary
//       never opens a newer store on a stale base. Alias records carry their
//       names inline (N / Y), so neither a commit nor an open touches an
//       alias-name object — on a plaintext store. An ENCRYPTED store keeps
//       A / X records (the name's hash) and its name objects (AEAD envelopes
//       through the wrapper): a name never sits in a refs key at rest.
//   .cxstore-refs/<gen>/p-<seq>           one PART per commit: that commit's
//       GraphDelta lines. The part PUT is the commit point (objects first).
//   .cxstore-refs/<gen>/s-<first>-<last>  every 256th commit PUTs a SEGMENT,
//       the concatenation of parts first..last (last = k·256), in place of
//       its part. A commit never DELETEs: the parts a segment covers stay
//       until the fold purges the generation, so every commit sends the same
//       requests and only the 256th carries the one bounded segment PUT.
//
// Numbers are 12 decimal digits. Segment keys are fixed by their position
// (s-<k·256+1>-<(k+1)·256>), so an open needs no LIST: GET the base, GET
// segments in order until the first 404, then GET parts past the last
// segment until the first 404 — one loader, no LIST. Only a
// genuine 404 ends a probe: any other status, or a transport failure, fails
// the open with the s3 fail error (#213: a denied read is never absence),
// never a shorter log. The parts inside a segment's range are never read.
//
// FOLD: only at an open-for-write, never inside a commit. When the base has
// no header (a store written before this change), or its generation holds
// more than 64 segments, the open PUTs a new base under generation + 1 (that
// one PUT is the switch: the probe reads only the base's generation, so a
// crash before the purge reopens on the new base alone) and then deletes the
// old generation's keys by their names — every segment and every part up to
// its last seq, stragglers included — best effort. A fresh store PUTs its
// first (headered) base at its first flush.

const s3_refs_header = 'CXS3REFS2'
const s3_refs_prefix = '.cxstore-refs/'
const s3_refs_span = 256 // parts per segment
const s3_refs_fold_segs = 64 // segments a generation holds before an open folds it

// S3RefsState — the refs position of an s3 store (MemStore.s3_refs).
struct S3RefsState {
mut:
	headed  bool // the base on the bucket carries the CXS3REFS2 header
	gen     i64
	seq     i64      // the last part (or segment end) written in `gen`
	tail    []string // the parts past the last segment, in seq order
	fold_at int      // segments before an open folds (0 = s3_refs_fold_segs; tests lower it)
	// cx-platform-store#115 S2: the lineage generation the base on the bucket
	// names (0 = none), and a generation the base named before a compaction
	// moved the lineage on: its keys go once a base names the new one.
	lin_gen      i64
	lin_old_gen  i64
	lin_old_last i64 // the last act seq written in lin_old_gen
}

fn s3_refs_num(n i64) string {
	s := n.str()
	if s.len >= 12 {
		return s
	}
	return '0'.repeat(12 - s.len) + s
}

fn s3_refs_gen_prefix(gen i64) string {
	return '${s3_refs_prefix}${s3_refs_num(gen)}/'
}

fn s3_refs_part_key(gen i64, seq i64) string {
	return '${s3_refs_gen_prefix(gen)}p-${s3_refs_num(seq)}'
}

fn s3_refs_seg_key(gen i64, first i64, last i64) string {
	return '${s3_refs_gen_prefix(gen)}s-${s3_refs_num(first)}-${s3_refs_num(last)}'
}

// S3RefsReader — a GET by key on the medium holding the refs keys.
interface S3RefsReader {
	refs_get(key string) (int, []u8, bool) // (status, body, transport-ok)
}

fn (b &S3ObjectBackend) refs_get(key string) (int, []u8, bool) {
	return b.transport.fetch('GET', key)
}

// s3_refs_header reads a base's header line: (generation, lineage
// generation, true), or (0, 0, false) for a headerless base. The lineage
// generation (cx-platform-store#115 S2) is the optional third field: 0 = the
// base names none (a base written before it, or a store whose lineage has
// no generation yet). A malformed field answers generation -1.
//
// An older binary reads `CXS3REFS2<TAB>g<TAB>l` as a generation field that
// is not all digits and refuses the base ('malformed refs base header'):
// it never opens a newer store on the old reading.
fn s3_refs_header(content string) (i64, i64, bool) {
	if !content.starts_with(s3_refs_header + '\t') {
		return 0, 0, false
	}
	line := content.all_before('\n')
	fields := line[s3_refs_header.len + 1..].trim_space().split('\t')
	if fields.len > 2 {
		return -1, 0, true
	}
	for f in fields {
		if f == '' || !f.bytes().all(it >= `0` && it <= `9`) {
			return -1, 0, true
		}
	}
	lin := if fields.len == 2 { fields[1].i64() } else { i64(0) }
	return fields[0].i64(), lin, true
}

// s3_refs_get GETs one refs key for the probe: (body, true) on 200, (_, false)
// on 404, an error on anything else (an auth / transport failure is never
// the end of the generation).
fn s3_refs_get(rd S3RefsReader, key string, where string) !([]u8, bool) {
	st, body, ok := rd.refs_get(key)
	if ok && st == 200 {
		return body, true
	}
	if ok && st == 404 {
		return []u8{}, false
	}
	if ok && (st == 401 || st == 403) {
		return error('${where}: s3 auth rejected (status ${st}) on get refs ${key}')
	}
	return error('${where}: s3 transport failure (status ${if ok { st } else { -1 }}) on get refs ${key}')
}

// store_s3_refs_replay replays a base and, past a header, its generation's
// segments and parts into ms, and returns the refs position it read.
// SHARED by the s3 load and the remote subtree reader.
fn store_s3_refs_replay(mut ms MemStore, rd S3RefsReader, content string, where string) !S3RefsState {
	getter := store_graph_getter(ms)
	// cx-platform-store#115: the replay fetches no object (a read fetches
	// and verifies its own). S3: an encrypted store's A / X records are kept
	// by the name's hash and E records by their tombstone object
	// (store_s3_lazy_names.v); a wrong KEK fails the open by the check
	// value beside the marker (store_s3_load), not by a doc.
	lazy := true
	gen, lin, headed := s3_refs_header(content)
	if !headed {
		store_graph_replay_opt(mut ms, getter, content, where, lazy)!
		return S3RefsState{}
	}
	if gen < 0 {
		return error('${where}: malformed refs base header: ${content.all_before('\n')}')
	}
	body := if i := content.index('\n') { content[i + 1..] } else { '' }
	store_graph_replay_opt(mut ms, getter, body, where, lazy)!
	mut v := &S3RefsReplayVisit{
		ms:     unsafe { &ms }
		getter: getter
		where:  where
		lazy:   lazy
	}
	last := s3_probe_read(rd, S3RefsLayout{ gen: gen }, mut v, where)!
	return S3RefsState{
		headed:  true
		gen:     gen
		seq:     last
		tail:    v.tail
		lin_gen: lin
	}
}

// ── the one probe reader (cx-platform-store#110 / #114 / #115) ────────────

// S3ProbeLayout names a probed family's keys: a SEGMENT covers the seqs
// first..last (last = k·s3_refs_span) and a PART holds one seq. The refs log
// (parts + segments) and the s3 lineage (acts + rollups) are two layouts of
// the one reader below.
//
// refill: on a 404 segment, read that range's parts and, when the range is
// complete, go on to the next segment (the lineage: a lost rollup costs its
// range's GETs once, never the rest of the generation's). false = the refs
// log: a 404 segment is the end of the segments.
interface S3ProbeLayout {
	seg_key(first i64, last i64) string
	part_key(seq i64) string
	refill() bool
}

// S3ProbeVisit receives what the probe read, in order: every segment body,
// then every part past the last segment with its seq. A struct with methods,
// not a closure (#1381: closures trap under wasm32).
interface S3ProbeVisit {
mut:
	visit_seg(body []u8) !
	visit_part(seq i64, body []u8) !
}

// s3_probe_read reads a family with no LIST: segments in order until the
// first 404, then parts past the last segment until the first 404, and
// returns the last seq read (0 = none). With lay.refill() a 404 segment
// whose parts are all there is read part by part and the segments go on. The single place #114's rule lives:
// only an ANSWERED 404 ends a probe; a 401 / 403, any other status and a
// transport failure are errors (s3_refs_get), never a shorter family. What
// the error means is the caller's.
fn s3_probe_read(rd S3RefsReader, lay S3ProbeLayout, mut v S3ProbeVisit, where string) !i64 {
	mut next := i64(1)
	for {
		seg, found := s3_refs_get(rd, lay.seg_key(next, next + s3_refs_span - 1), where)!
		if found {
			v.visit_seg(seg)!
			next += s3_refs_span
			continue
		}
		if !lay.refill() {
			break
		}
		end := next + s3_refs_span
		for next < end {
			part, pfound := s3_refs_get(rd, lay.part_key(next), where)!
			if !pfound {
				return next - 1
			}
			v.visit_part(next, part)!
			next++
		}
	}
	for {
		part, found := s3_refs_get(rd, lay.part_key(next), where)!
		if !found {
			break
		}
		v.visit_part(next, part)!
		next++
	}
	return next - 1
}

// the refs log's layout: generation gen's segments and parts
struct S3RefsLayout {
	gen i64
}

fn (l S3RefsLayout) refill() bool {
	return false
}

fn (l S3RefsLayout) seg_key(first i64, last i64) string {
	return s3_refs_seg_key(l.gen, first, last)
}

fn (l S3RefsLayout) part_key(seq i64) string {
	return s3_refs_part_key(l.gen, seq)
}

// the refs replay's visit: replay each body into ms; keep the parts' text
// (the tail the next segment PUT concatenates)
@[heap]
struct S3RefsReplayVisit {
mut:
	ms     &MemStore
	getter cxstore.Getter
	where  string
	lazy   bool
	tail   []string
}

fn (mut v S3RefsReplayVisit) visit_seg(body []u8) ! {
	store_graph_replay_opt(mut v.ms, v.getter, body.bytestr(), v.where, v.lazy)!
}

fn (mut v S3RefsReplayVisit) visit_part(seq i64, body []u8) ! {
	text := body.bytestr()
	store_graph_replay_opt(mut v.ms, v.getter, text, v.where, v.lazy)!
	v.tail << text
}

// store_s3_refs_snapshot is the base body: a full snapshot of the live refs
// (store_graph_snapshot_lines) with the alias records' names inline — on a
// plaintext store. An encrypted store's base keeps A records (the name's
// object_name hash; its name object went through the wrapper when the alias
// was set), so no name is ever bytes in a refs key (store_inline_names).
//
// cx-platform-store#168: the builder is sized from the refs it will hold and
// its bytes are the body (no string copy, no .bytes() copy): every large
// buffer a fold allocates past the free spans forces a full collection of a
// heap that grows with the store, so each doubling and copy cost a mark.
fn store_s3_refs_snapshot(ms &MemStore, gen i64) []u8 {
	inline := ms.enc_key_id == ''
	keys := store_root_keys(ms)
	mut need := 4096
	for h in keys {
		need += h.len + 4 + 2 * 32 // `D\t<h>\t<root hex>\n`, a 32-byte root
	}
	for a in ms.alias_order {
		need += 2 * a.len + 96
	}
	need += (ms.names_lazy_order.len + ms.erased_order.len) * 192
	mut sb := strings.new_builder(need)
	mut hx := [128]u8{}
	lin := store_s3_refs_lin_gen(ms)
	if lin > 0 {
		sb.write_string('${s3_refs_header}\t${gen}\t${lin}\n')
	} else {
		sb.write_string('${s3_refs_header}\t${gen}\n')
	}
	for h in keys {
		root := store_root(ms, h) or { continue }
		// written in place: the interpolation built the root's hex and the
		// line as two strings a ref (cx-platform-store#168: the base a fold
		// writes after 10,000 commits holds 10,000 of them)
		sb.write_u8(if store_root_is_blob(ms, h) { `B` } else { `D` })
		sb.write_u8(`\t`)
		sb.write_string(h)
		sb.write_u8(`\t`)
		if root.len <= 64 {
			for i, x in root {
				hx[2 * i] = lin_hex_digits[x >> 4]
				hx[2 * i + 1] = lin_hex_digits[x & 15]
			}
			unsafe { sb.write_ptr(&hx[0], 2 * root.len) }
		} else {
			sb.write_string(root.hex())
		}
		sb.write_u8(`\n`)
	}
	if !inline {
		// an encrypted store's aliases the open left pending: by hash
		// (one claimed by name since carries its current value, or is gone)
		for hh in ms.names_lazy_order {
			mut dh := ms.names_lazy[hh]
			if name := ms.names_lazy_known[hh] {
				dh = ms.aliases[name] or { continue }
			}
			sb.write_string('A\t${hh}\t${dh}\n')
		}
	}
	// the rest in order; an s3 store has no cold tier, so its hot order is
	// the whole of it past the pending names (no listing read here)
	hot := if ms.cold == unsafe { nil } { ms.alias_order } else { store_alias_names(ms) }
	for a in hot {
		dh := store_alias(ms, a) or { continue }
		if inline {
			sb.write_string('N\t${a.bytes().hex()}\t${dh}\n')
		} else {
			sb.write_string('A\t${cxstore.object_name(a.bytes()).hex()}\t${dh}\n')
		}
	}
	for h in ms.erased_order {
		ok := store_erased_obj_hex(ms, h) or { continue }
		sb.write_string('E\t${h}\t${ok}\n')
	}
	return unsafe { sb.reuse_as_plain_u8_array() }
}

// store_s3_refs_put_base PUTs a new headered base under generation gen + 1
// holding the whole live refs, then deletes the generation it replaces by
// its keys' names: its segments and every part up to its last seq (the
// parts the segments cover included). Best effort: the probe never reads a
// generation the base does not name.
fn store_s3_refs_put_base(mut ms MemStore, mut be S3ObjectBackend) ! {
	ngen := ms.s3_refs.gen + 1
	be.put_manifest(store_s3_refs_snapshot(ms, ngen))!
	if ms.s3_refs.headed {
		og := ms.s3_refs.gen
		last := ms.s3_refs.seq
		for first := i64(1); first + s3_refs_span - 1 <= last; first += s3_refs_span {
			be.transport.remove(s3_refs_seg_key(og, first, first + s3_refs_span - 1))
		}
		for s := i64(1); s <= last; s++ {
			be.transport.remove(s3_refs_part_key(og, s))
		}
	}
	fold_at := ms.s3_refs.fold_at
	old_lin := ms.s3_refs.lin_old_gen
	old_last := ms.s3_refs.lin_old_last
	ms.s3_refs = S3RefsState{
		headed:  true
		gen:     ngen
		fold_at: fold_at
		lin_gen: store_s3_refs_lin_gen(ms)
	}
	// the base now names the lineage generation a compaction moved to: the
	// one it named before goes, by its keys' names (cx-platform-store#115)
	if old_lin > 0 && old_lin != ms.s3_refs.lin_gen {
		store_s3_lineage_purge_gen(be.transport, s3_lineage_prefix, old_lin, old_last)
	}
}

// store_s3_refs_lin_gen is the lineage generation a base written now names:
// the store's current one once its lineage is established, else the one the
// base on the bucket names (the open-time fold runs before the lineage open).
fn store_s3_refs_lin_gen(ms &MemStore) i64 {
	if ms.lineage_gen > 0 {
		return ms.lineage_gen
	}
	return ms.s3_refs.lin_gen
}

// store_s3_refs_put_part PUTs one commit's delta lines: a part, or on every
// 256th commit the segment of the last 256 parts in its place (the 255 parts
// it covers stay for the fold: no DELETE inside a commit). The PUT is the
// commit point.
fn store_s3_refs_put_part(mut ms MemStore, mut be S3ObjectBackend, lines []string) ! {
	seq := ms.s3_refs.seq + 1
	body := lines.join('\n') + '\n'
	gen := ms.s3_refs.gen
	if seq % s3_refs_span == 0 && ms.s3_refs.tail.len == s3_refs_span - 1 {
		first := seq - s3_refs_span + 1
		mut sb := strings.new_builder(body.len * s3_refs_span)
		for t in ms.s3_refs.tail {
			sb.write_string(t)
		}
		sb.write_string(body)
		seg := sb.str()
		st, ok := be.transport.store(s3_refs_seg_key(gen, first, seq), seg.bytes())
		if !ok || (st != 200 && st != 201) {
			return error('s3 manifest segment put failed: status ${st}')
		}
		ms.s3_refs.tail = []
	} else {
		st, ok := be.transport.store(s3_refs_part_key(gen, seq), body.bytes())
		if !ok || (st != 200 && st != 201) {
			return error('s3 manifest part put failed: status ${st}')
		}
		ms.s3_refs.tail << body
	}
	ms.s3_refs.seq = seq
}

// store_s3_refs_fold_due reports whether an open-for-write rewrites the base:
// a headerless base (upgraded once), or a generation past its segment bound.
fn store_s3_refs_fold_due(ms &MemStore) bool {
	if !ms.s3_refs.headed {
		return true
	}
	fold_at := if ms.s3_refs.fold_at > 0 { ms.s3_refs.fold_at } else { s3_refs_fold_segs }
	segs := (ms.s3_refs.seq - ms.s3_refs.tail.len) / s3_refs_span
	return segs > fold_at
}
