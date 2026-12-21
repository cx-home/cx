@[has_globals]
module store

// cx-platform-store#151 (design-store151a, change 2 — the run lane, piece P3):
// an append on the lane is ONE FRAME in its commit's `J` record, not a payload
// document + an entry document + an entry alias. This file is the frame codec:
// a run of one stream (its header, then a frame a record) to bytes and back,
// and the entry each frame stands for, rebuilt by jrn_build_entry from the same
// nine values the classic append builds it from — so an entry's text and its
// chain hash are byte-equal to the classic form's (journal_run_codec_151_test.v,
// golden vectors). jrn_chain_hash is not touched: a frame stores the hash, the
// reader recomputes it only where it verifies.
//
// THE BYTES (version 1). `uv` is an unsigned LEB128 varint, `zz` a zig-zag one,
// `str` is `uv length` + the UTF-8 bytes.
//
//   run    := version:u8(=1) tenant:str stream:str algo:str first_seq:uv
//             prev:hash_or_str frame*            — frames to the record's end
//   frame  := actor:name authority:name ts payload_len:uv payload digest
//   name   := uv(i)  — i < n: the run's i-th name so far; i == n: a new
//             name, `str` follows, and it becomes the n-th
//   ts     := 0x00 zz(seconds)            — `YYYY-MM-DDTHH:MM:SSZ`, as jrn_ts_for writes it
//           | 0x01 zz(milliseconds)       — `YYYY-MM-DDTHH:MM:SS.mmmZ`
//           | 0x02 str                    — any other spelling, kept as written
//   hash_or_str := 0x00                   — the genesis sentinel `genesis:`
//           | 0x01 digest                 — `<algo>:<lowercase hex>` of the run's algo
//           | 0x02 str                    — any other prev-hash (a snapshot anchor …)
//   digest := the chain hash's raw bytes, the algo's digest length (32 for
//             sha2-256 and blake3, 48 sha2-384, 64 sha2-512)
//
// VERSION 2 (https://github.com/cx-home/cx-platform-store/issues/176, the erased bytes
// leave disk): a run that holds a frame whose payload was erased (delete-doc of its address)
// takes version byte 2; everything else is version 1's, byte for byte. In a version-2 run a
// frame's `payload` is either version 1's `str`, or the ERASED FORM:
//   payload := uv(65537) form:u8(=1) addr  — 65537 is one past the lane's payload bound, a
//              length no version-1 frame holds; form 1: `addr` is the payload address's
//              32 raw sha2-256 bytes (jrn_run_payload_addr's digest)
// The entry needs the payload's address only (its hash covers the address), so the frame
// still stands for the very same entry; it holds no payload. A reader that knows version 1
// only refuses a version-2 run by its version byte, as any unknown version (and a version-1
// frame carrying the erased form is refused by the bound): never a misread. A run with no
// erased frame is written as version 1, so the runs written before stay byte-equal; a
// version-2 run with no erased frame is refused.
//
// The record has no count and no table up front, so a commit's run GROWS by
// appending frames to its bytes (JrnRunEnc), never re-encoding the ones before.
// `payload` is the payload document's strict-canonical text — the bytes its
// address is the sha2-256 of (jrn_run_payload_addr), as a put of it keeps them.
// A frame costs the payload plus at most 48 B for a 32-byte digest (two name
// indexes, ts, a length, the digest), and a name's bytes the first time a run
// uses it.
//
// A number ts is taken only when it renders back to the very same string, and a
// digest only when it renders back to the same tagged address; anything else is
// kept as its string, so a decoded run answers every value byte-equal to what was
// encoded. The decoder refuses any record it cannot read whole (a short field, a
// name index past the run's names): a run is all or nothing.
import code { cap_thread_id, mk_err, render_canonical }
import cx
import cxstore
import crypto.sha256
import encoding.hex
import os
import sync
import sync.stdatomic
import time

const jrn_run_version = u8(1)
// https://github.com/cx-home/cx-platform-store/issues/176: a run holding a frame in the
// erased form (THE BYTES, version 2)
const jrn_run_version_erased = u8(2)
// the lane's bound on a payload's canonical bytes (ADDENDUM 1: larger payloads
// keep the classic form)
const jrn_run_payload_max = 64 * 1024
// the erased form's payload length (version 2): one past the bound, then the form byte
const jrn_run_payload_erased = jrn_run_payload_max + 1
const jrn_run_erased_sha256 = u8(1)

const jrn_run_ts_secs = u8(0)
const jrn_run_ts_ms = u8(1)
const jrn_run_ts_str = u8(2)
const jrn_run_prev_genesis = u8(0)
const jrn_run_prev_digest = u8(1)
const jrn_run_prev_str = u8(2)

// JrnRunFrame — one record of a run: the values an entry is built from that are
// not the run's own (tenant, stream, algo) or derived (seq, prev-hash, payload
// address).
pub struct JrnRunFrame {
pub:
	actor     string
	authority string
	ts        string
	payload   string // the payload's strict-canonical text ('' when erased)
	hash      string // the entry's tagged chain hash
	// cx-platform-store#176: the payload's address when the frame holds the erased form
	// (no payload text); '' otherwise
	erased string
	// mem:// only: the appended event itself (P4's hydrate reads it, no parse of
	// `payload`); never encoded, nil on a decoded frame. A pointer: an option of a Node
	// is twice a pointer's size in every frame, and most frames keep none
	// (jrn_run_kept_node, https://github.com/cx-home/cx-platform-connector/issues/55 P2)
	node &cx.Node = unsafe { nil }
	// mem:// only: a privileged frame that keeps no node: the text its event is read from — its
	// rendering when the strict-canonical payload reads back otherwise (an instant string whose
	// fraction ends in zero: the canonical text trims it, jrn_run_dt_moves), else `payload`
	// itself (the same bytes); parsed on the first read and kept in a bounded table
	// (jrn_run_lazy_node). '' for every other frame
	text string
	// https://github.com/cx-home/cx-platform-fabric/issues/33 slice B1: the payload's raw
	// sha2-256 when an append made the frame (it had the address in hand; payload_addr
	// renders it with no hash); all zero on a decoded frame. Never encoded.
	digest [32]u8
}

// kept — the frame's kept event (none: read it from its bytes)
fn (f &JrnRunFrame) kept() ?cx.Node {
	if isnil(f.node) {
		if f.text != '' {
			return jrn_run_lazy_node(f.text)
		}
		return none
	}
	return *f.node
}

// read_node — the event a laned read answers for this frame: a node-less privileged frame's
// parsed text as it is (the classic read's parse), else jrun_payload_node_raw
fn (f &JrnRunFrame) read_node() ?cx.Node {
	if isnil(f.node) && f.text != '' {
		return jrn_run_lazy_node(f.text)
	}
	return jrun_payload_node_raw(f.kept(), f.payload)
}

// JrnLazyCache — the events of node-less privileged mem:// frames, parsed on their first read
// (https://github.com/cx-home/cx-platform-connector/issues/55 P2, ruled design-connector88h 07:22:
// parse lazily on the first read, a bounded cache, never at append): a warm $audit:query reads
// them with no parse (box-p budget, green7: audit query 4.76 MB against its row's 3.22 MB). Keyed
// by the text's bytes; an entry holds its text, so the bytes are not reused while it is kept.
// Full at jrn_lazy_cache_max events: emptied.
struct JrnLazyNode {
	text string
	node &cx.Node = unsafe { nil }
}

struct JrnLazyCache {
mut:
	mu &sync.Mutex = sync.new_mutex()
	m  map[u64]JrnLazyNode
}

const jrn_lazy_cache = &JrnLazyCache{}

const jrn_lazy_cache_max = 4096

fn jrn_run_lazy_node(text string) ?cx.Node {
	k := u64(voidptr(text.str))
	mut lc := unsafe { jrn_lazy_cache }
	lc.mu.@lock()
	if e := lc.m[k] {
		if e.text.len == text.len && e.text.str == text.str {
			lc.mu.unlock()
			return *e.node
		}
	}
	lc.mu.unlock()
	n := jrn_run_parse_text(text)?
	b := jrn_run_node_box(n)
	lc.mu.@lock()
	if lc.m.len >= jrn_lazy_cache_max {
		lc.m = map[u64]JrnLazyNode{}
	}
	lc.m[k] = JrnLazyNode{
		text: text
		node: b
	}
	lc.mu.unlock()
	return n
}

// jrn_run_parse_text — a node-less frame's event parsed from its text (one node, no document
// around it when it reads as one)
fn jrn_run_parse_text(text string) ?cx.Node {
	if pn := cx.parse_data_node(text) {
		return pn
	}
	d := cx.parse(text) or { return none }
	if d.elements.len == 0 {
		return none
	}
	return d.elements[0]
}

// jrn_run_node_box — a frame's own copy of the event node, on the heap
fn jrn_run_node_box(n cx.Node) &cx.Node {
	mut b := []cx.Node{len: 1, init: n}
	return unsafe { &b[0] }
}

// JrnRun — a run of one stream: `frames.len` consecutive entries from
// `first_seq`, the first one chained on `prev_hash`.
pub struct JrnRun {
pub mut:
	tenant    string
	stream    string
	algo      string
	first_seq int
	prev_hash string
	frames    []JrnRunFrame
}

// jrn_run_digest_len — the raw digest length of a journal hash algo (0: not one
// the frame form stores raw).
fn jrn_run_digest_len(algo string) int {
	return match algo {
		'sha2-256', 'blake3' { 32 }
		'sha2-384' { 48 }
		'sha2-512' { 64 }
		else { 0 }
	}
}

// jrn_run_payload_addr — the payload document's address from its
// strict-canonical bytes: what cx_text_hash answers for them (the canonical
// text of a canonical text is itself), with no canonical pass.
pub fn jrn_run_payload_addr(payload string) string {
	g_jrn_run_addr_hash_n++
	return cx.cx_tag_address(cx.cx_default_hash_algo, sha256.sum256(payload.bytes()).hex())
}

// g_jrn_run_addr_hash_n — the payload addresses jrn_run_payload_addr hashed from a payload's
// text (https://github.com/cx-home/cx-platform-fabric/issues/33 slice B1: the served pump
// asked for one a spliced row, ~0.35 us a 1 KB row). A plain increment, diagnostic only.
__global g_jrn_run_addr_hash_n = u64(0)

// payload_addr — the frame's payload address: the erased form's, the one its append
// kept (no hash), or its text's
pub fn (f &JrnRunFrame) payload_addr() string {
	if f.erased != '' {
		return f.erased
	}
	if jrn_run_digest_held(f.digest) {
		return jrn_run_tag32(cx.cx_default_hash_algo, f.digest)
	}
	return jrn_run_payload_addr(f.payload)
}

// jrn_run_tag32 — jrn_run_tag of a kept 32-byte digest
fn jrn_run_tag32(algo string, d [32]u8) string {
	n := algo.len + 65
	unsafe {
		mut p := &u8(malloc_noscan(isize(n + 1)))
		vmemcpy(p, algo.str, algo.len)
		p[algo.len] = `:`
		mut k := algo.len + 1
		for x in d {
			p[k] = jrun_hexd[x >> 4]
			p[k + 1] = jrun_hexd[x & 15]
			k += 2
		}
		p[n] = 0
		return tos(p, n)
	}
}

// jrn_run_digest_held — a frame's kept digest is set (all zero: none kept)
@[inline]
fn jrn_run_digest_held(d [32]u8) bool {
	for x in d {
		if x != 0 {
			return true
		}
	}
	return false
}

// jrn_run_digest_of — the raw digest of a payload address `<default algo>:<64 lowercase hex>`
// (all zero for any other form: the frame then hashes its text when asked)
@[direct_array_access]
fn jrn_run_digest_of(addr string) [32]u8 {
	mut d := [32]u8{}
	tag := cx.cx_default_hash_algo
	if addr.len != tag.len + 65 || addr[tag.len] != `:` || !addr.starts_with(tag) {
		return d
	}
	for i in 0 .. 32 {
		hi := jrn_run_hexv(addr[tag.len + 1 + 2 * i])
		lo := jrn_run_hexv(addr[tag.len + 2 + 2 * i])
		if hi < 0 || lo < 0 {
			return [32]u8{}
		}
		d[i] = u8(hi << 4 | lo)
	}
	return d
}

@[inline]
fn jrn_run_hexv(c u8) int {
	return if c >= `0` && c <= `9` {
		int(c - `0`)
	} else if c >= `a` && c <= `f` {
		int(c - `a`) + 10
	} else {
		-1
	}
}

// seq_at — the absolute seq of frame `i`.
pub fn (r &JrnRun) seq_at(i int) int {
	return r.first_seq + i
}

// prev_at — the prev-hash of frame `i`: the run's for the first, the frame
// before's hash otherwise.
pub fn (r &JrnRun) prev_at(i int) string {
	if i == 0 {
		return r.prev_hash
	}
	return r.frames[i - 1].hash
}

// jrn_run_entry — frame `i` as the persisted [entry] the classic append writes
// (jrn_build_entry over the same nine values: byte-equal text, same hash).
pub fn jrn_run_entry(r &JrnRun, i int) cx.Node {
	f := r.frames[i]
	return jrn_build_entry(r.first_seq + i, r.tenant, r.stream, f.actor, f.authority, f.ts,
		r.prev_at(i), f.hash, f.payload_addr())
}

// jrn_run_head_hash — the chain hash after the run (its last frame's), or the
// run's prev-hash when it holds no frame.
pub fn (r &JrnRun) head_hash() string {
	if r.frames.len == 0 {
		return r.prev_hash
	}
	return r.frames[r.frames.len - 1].hash
}

// ── encoding ───────────────────────────────────────────────────────────────

@[inline]
fn jrn_run_put_uv(mut b []u8, v u64) {
	mut x := v
	for x >= 0x80 {
		b << u8(x & 0x7f) | 0x80
		x >>= 7
	}
	b << u8(x)
}

@[inline]
fn jrn_run_put_zz(mut b []u8, v i64) {
	jrn_run_put_uv(mut b, u64((v << 1) ^ (v >> 63)))
}

@[inline]
fn jrn_run_put_str(mut b []u8, s string) {
	jrn_run_put_uv(mut b, u64(s.len))
	unsafe { b.push_many(s.str, s.len) }
}

// jrn_run_digest_raw — the raw digest of `h` when it is `<algo>:<lowercase
// hex>` of the algo's length and renders back as itself; none otherwise.
fn jrn_run_digest_raw(h string, algo string, dlen int) ?[]u8 {
	if dlen == 0 || h.len != algo.len + 1 + 2 * dlen || !h.starts_with(algo)
		|| h[algo.len] != `:` {
		return none
	}
	hx := h[algo.len + 1..]
	for c in hx {
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return none
		}
	}
	raw := hex.decode(hx) or { return none }
	if raw.len != dlen {
		return none
	}
	return raw
}

// jrn_run_digest_ok — `h` is `<algo>:<lowercase hex>` of the algo's length
// (jrn_run_digest_raw's test, with no decode)
fn jrn_run_digest_ok(h string, algo string, dlen int) bool {
	if dlen == 0 || dlen > 64 || h.len != algo.len + 1 + 2 * dlen || !h.starts_with(algo)
		|| h[algo.len] != `:` {
		return false
	}
	for k in algo.len + 1 .. h.len {
		c := h[k]
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return false
		}
	}
	return true
}

// jrn_run_put_digest — the raw digest of `h` (from byte `from`, `dlen` bytes;
// jrn_run_digest_ok held) onto `b`
fn jrn_run_put_digest(mut b []u8, h string, from int, dlen int) {
	mut raw := [64]u8{}
	mut i := from
	for k in 0 .. dlen {
		hi := h[i]
		lo := h[i + 1]
		raw[k] = ((if hi <= `9` { hi - `0` } else { hi - `a` + 10 }) << 4) | (if lo <= `9` {
			lo - `0`
		} else {
			lo - `a` + 10
		})
		i += 2
	}
	unsafe { b.push_many(&raw[0], dlen) }
}

// jrn_run_days_in_month — the days of month `m` of year `y` (Gregorian)
fn jrn_run_days_in_month(y int, m int) int {
	return match m {
		2 {
			if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 { 29 } else { 28 }
		}
		4, 6, 9, 11 {
			30
		}
		else {
			31
		}
	}
}

// jrn_run_civil_days — days from 1970-01-01 to y-m-d (proleptic Gregorian).
fn jrn_run_civil_days(y0 int, m int, d int) i64 {
	y := i64(if m <= 2 { y0 - 1 } else { y0 })
	era := (if y >= 0 { y } else { y - 399 }) / 400
	yoe := y - era * 400
	mp := i64(if m > 2 { m - 3 } else { m + 9 })
	doy := (153 * mp + 2) / 5 + i64(d) - 1
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
	return era * 146097 + doe - 719468
}

fn jrn_run_digits(s string, from int, n int) ?int {
	mut v := 0
	for k in from .. from + n {
		c := s[k]
		if c < `0` || c > `9` {
			return none
		}
		v = v * 10 + int(c - `0`)
	}
	return v
}

// jrn_run_ts_render — the spelling a number ts stands for: jrn_ts_for's form
// for seconds, the same with `.mmm` for milliseconds.
fn jrn_run_ts_render(kind u8, v i64) string {
	if kind == jrn_run_ts_secs {
		t := time.unix(v)
		return jrn_run_ts_write(t, -1)
	}
	mut secs := v / 1000
	mut ms := v % 1000
	if ms < 0 {
		ms += 1000
		secs -= 1
	}
	t := time.unix(secs)
	return jrn_run_ts_write(t, int(ms))
}

// jrn_run_ts_write — `YYYY-MM-DDTHH:MM:SS[.mmm]Z` of `t` (ms < 0: no fraction), the
// bytes the formatted interpolation wrote, in one allocation (cx-platform-store#189: the
// interpolation's builder and its parts were several, a decoded frame). A year outside
// 0..9999 takes the interpolation, as before.
fn jrn_run_ts_write(t time.Time, ms int) string {
	if t.year < 0 || t.year > 9999 {
		if ms < 0 {
			return '${t.year:04}-${t.month:02}-${t.day:02}T${t.hour:02}:${t.minute:02}:${t.second:02}Z'
		}
		return '${t.year:04}-${t.month:02}-${t.day:02}T${t.hour:02}:${t.minute:02}:${t.second:02}.${ms:03}Z'
	}
	n := if ms < 0 { 20 } else { 24 }
	unsafe {
		mut p := &u8(malloc_noscan(isize(n + 1)))
		jrn_run_ts_digits(p, 0, t.year, 4)
		p[4] = `-`
		jrn_run_ts_digits(p, 5, t.month, 2)
		p[7] = `-`
		jrn_run_ts_digits(p, 8, t.day, 2)
		p[10] = `T`
		jrn_run_ts_digits(p, 11, t.hour, 2)
		p[13] = `:`
		jrn_run_ts_digits(p, 14, t.minute, 2)
		p[16] = `:`
		jrn_run_ts_digits(p, 17, t.second, 2)
		if ms >= 0 {
			p[19] = `.`
			jrn_run_ts_digits(p, 20, ms, 3)
		}
		p[n - 1] = `Z`
		p[n] = 0
		return tos(p, n)
	}
}

// jrn_run_ts_digits — `v` as `w` zero-padded decimal digits at p[at..]
@[inline]
fn jrn_run_ts_digits(p &u8, at int, v int, w int) {
	mut x := v
	for k := w - 1; k >= 0; k-- {
		unsafe {
			p[at + k] = u8(`0` + x % 10)
		}
		x /= 10
	}
}

// jrn_run_ts_number — the number form of `ts`, when it renders back as the same
// string; none for any other spelling (kept as written).
fn jrn_run_ts_number(ts string) ?(u8, i64) {
	if ts.len != 20 && ts.len != 24 {
		return none
	}
	if ts[4] != `-` || ts[7] != `-` || ts[10] != `T` || ts[13] != `:` || ts[16] != `:`
		|| ts[ts.len - 1] != `Z` {
		return none
	}
	y := jrn_run_digits(ts, 0, 4)?
	mo := jrn_run_digits(ts, 5, 2)?
	d := jrn_run_digits(ts, 8, 2)?
	h := jrn_run_digits(ts, 11, 2)?
	mi := jrn_run_digits(ts, 14, 2)?
	s := jrn_run_digits(ts, 17, 2)?
	if mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || mi > 59 || s > 59 {
		return none
	}
	secs := jrn_run_civil_days(y, mo, d) * 86400 + i64(h) * 3600 + i64(mi) * 60 + i64(s)
	mut kind := jrn_run_ts_secs
	mut v := secs
	if ts.len == 24 {
		if ts[19] != `.` {
			return none
		}
		ms := jrn_run_digits(ts, 20, 3)?
		kind = jrn_run_ts_ms
		v = secs * 1000 + i64(ms)
	}
	// a real calendar date from 1970 renders back as itself by construction
	// (the digits and ranges are checked above): the render is the check only
	// for the rest (store#151: the file:// lane's encode)
	if y >= 1970 && d <= jrn_run_days_in_month(y, mo) {
		return kind, v
	}
	if jrn_run_ts_render(kind, v) != ts {
		return none
	}
	return kind, v
}

// jrn_run_ts_real — jrn_run_ts_number's answer for a real calendar instant from
// 1970 in jrn_ts_for's form (or with `.mmm`): its number, with no render; none
// for any other ts (P4: such a ts auto-types as every other one does — the
// reader's date-time)
fn jrn_run_ts_real(ts string) ?(u8, i64) {
	if ts.len != 20 && ts.len != 24 {
		return none
	}
	if ts[4] != `-` || ts[7] != `-` || ts[10] != `T` || ts[13] != `:` || ts[16] != `:`
		|| ts[ts.len - 1] != `Z` || (ts.len == 24 && ts[19] != `.`) {
		return none
	}
	// the digits, each checked once ('0'..'9')
	mut dg := [24]int{}
	for i in 0 .. ts.len - 1 {
		if i == 4 || i == 7 || i == 10 || i == 13 || i == 16 || i == 19 {
			continue
		}
		x := int(ts[i]) - 48
		if x < 0 || x > 9 {
			return none
		}
		dg[i] = x
	}
	y := dg[0] * 1000 + dg[1] * 100 + dg[2] * 10 + dg[3]
	mo := dg[5] * 10 + dg[6]
	d := dg[8] * 10 + dg[9]
	h := dg[11] * 10 + dg[12]
	mi := dg[14] * 10 + dg[15]
	sc := dg[17] * 10 + dg[18]
	if y < 1970 || mo < 1 || mo > 12 || d < 1 || d > jrn_run_days_in_month(y, mo) || h > 23
		|| mi > 59 || sc > 59 {
		return none
	}
	secs := jrn_run_civil_days(y, mo, d) * 86400 + i64(h) * 3600 + i64(mi) * 60 + i64(sc)
	if ts.len == 24 {
		return jrn_run_ts_ms, secs * 1000 + i64(dg[20] * 100 + dg[21] * 10 + dg[22])
	}
	return jrn_run_ts_secs, secs
}

// JrnRunEnc — a run's bytes as they grow: the header at start, then one frame
// a call to add. A frame is refused (and the bytes left as they were) when it
// would not read back byte-equal: a chain hash that is not the run's algo's
// tagged digest, a payload over the lane's bound.
pub struct JrnRunEnc {
pub mut:
	buf   []u8
	count int
mut:
	algo  string
	dlen  int
	// the names written so far, by index: the first two in place (a single append's actor and
	// authority: no map an append, cx-platform-store#213), the rest in `names`
	n0    string
	n1    string
	nn    int
	names map[string]int
}

// jrn_run_enc_start — a run's header. Refuses an algo with no raw digest form
// and a seq below 1.
pub fn jrn_run_enc_start(tenant string, stream string, algo string, first_seq int, prev_hash string, cap int) !JrnRunEnc {
	return jrn_run_enc_start_in(unsafe { nil }, tenant, stream, algo, first_seq, prev_hash,
		cap)
}

// jrn_run_enc_start_len — the bytes jrn_run_enc_start sizes a run's buffer at
@[inline]
fn jrn_run_enc_start_len(tenant string, stream string, algo string, prev_hash string, cap int) int {
	return 32 + tenant.len + stream.len + algo.len + prev_hash.len + cap
}

// jrn_run_enc_start_in — jrn_run_enc_start, its buffer the backend's (run_body: a body the log
// has written, kept; https://github.com/cx-home/cx-platform-store/issues/213 C2) when `be` is
// given, else a new one. The store's lock is held when `be` is given.
fn jrn_run_enc_start_in(be &cxstore.PackObjectBackend, tenant string, stream string, algo string, first_seq int, prev_hash string, cap int) !JrnRunEnc {
	dlen := jrn_run_digest_len(algo)
	if dlen == 0 {
		return error('journal run: hash algo `${algo}` has no frame form')
	}
	if first_seq < 1 {
		return error('journal run: first seq ${first_seq} is below 1')
	}
	need := jrn_run_enc_start_len(tenant, stream, algo, prev_hash, cap)
	mut b := if be != unsafe { nil } {
		mut bm := unsafe { be }
		bm.run_body(need)
	} else {
		[]u8{cap: need}
	}
	b << jrn_run_version
	jrn_run_put_str(mut b, tenant)
	jrn_run_put_str(mut b, stream)
	jrn_run_put_str(mut b, algo)
	jrn_run_put_uv(mut b, u64(first_seq))
	if prev_hash == jrn_genesis_prev {
		b << jrn_run_prev_genesis
	} else if jrn_run_digest_ok(prev_hash, algo, dlen) {
		b << jrn_run_prev_digest
		jrn_run_put_digest(mut b, prev_hash, algo.len + 1, dlen)
	} else {
		b << jrn_run_prev_str
		jrn_run_put_str(mut b, prev_hash)
	}
	return JrnRunEnc{
		buf:  b
		algo: algo
		dlen: dlen
	}
}

@[inline]
fn (mut e JrnRunEnc) put_name(s string) {
	if i := e.name_at(s) {
		jrn_run_put_uv(mut e.buf, u64(i))
		return
	}
	n := e.nn
	jrn_run_put_uv(mut e.buf, u64(n))
	jrn_run_put_str(mut e.buf, s)
	match n {
		0 { e.n0 = s }
		1 { e.n1 = s }
		else { e.names[s] = n }
	}
	e.nn++
}

// name_at — the index `s` was written at in this run; none: not written yet
@[inline]
fn (e &JrnRunEnc) name_at(s string) ?int {
	if e.nn > 0 && e.n0 == s {
		return 0
	}
	if e.nn > 1 && e.n1 == s {
		return 1
	}
	if e.nn > 2 {
		return e.names[s] or { return none }
	}
	return none
}

// add — one frame onto the run.
pub fn (mut e JrnRunEnc) add(actor string, authority string, ts string, payload string, hash string) ! {
	if payload.len > jrn_run_payload_max {
		return error('journal run: a payload of ${payload.len} bytes is over the lane bound ${jrn_run_payload_max}')
	}
	// the digest is checked before any byte or name is written (a refused frame
	// leaves the encoder as it was) and decoded straight onto the frame's end,
	// with no allocation a frame (store#151: the file:// lane's encode)
	if !jrn_run_digest_ok(hash, e.algo, e.dlen) {
		return error('journal run: chain hash `${hash}` is not a ${e.algo} digest')
	}
	e.put_name(actor)
	e.put_name(authority)
	if kind, v := jrn_run_ts_number(ts) {
		e.buf << kind
		jrn_run_put_zz(mut e.buf, v)
	} else {
		e.buf << jrn_run_ts_str
		jrn_run_put_str(mut e.buf, ts)
	}
	jrn_run_put_str(mut e.buf, payload)
	jrn_run_put_digest(mut e.buf, hash, e.algo.len + 1, e.dlen)
	e.count++
}

// add_erased — one frame in the erased form (cx-platform-store#176): `addr` its payload's
// address in place of the payload; the run becomes version 2
pub fn (mut e JrnRunEnc) add_erased(actor string, authority string, ts string, addr string, hash string) ! {
	if !jrn_run_digest_ok(hash, e.algo, e.dlen) {
		return error('journal run: chain hash `${hash}` is not a ${e.algo} digest')
	}
	raw := jrn_run_digest_raw(addr, 'sha2-256', 32) or {
		return error('journal run: payload address `${addr}` has no erased form')
	}
	e.buf[0] = jrn_run_version_erased
	e.put_name(actor)
	e.put_name(authority)
	if kind, v := jrn_run_ts_number(ts) {
		e.buf << kind
		jrn_run_put_zz(mut e.buf, v)
	} else {
		e.buf << jrn_run_ts_str
		jrn_run_put_str(mut e.buf, ts)
	}
	jrn_run_put_uv(mut e.buf, u64(jrn_run_payload_erased))
	e.buf << jrn_run_erased_sha256
	e.buf << raw
	jrn_run_put_digest(mut e.buf, hash, e.algo.len + 1, e.dlen)
	e.count++
}

// jrn_run_encode — a whole run's bytes (JrnRunEnc over its frames); refuses
// what jrn_run_enc_start or add refuses.
pub fn jrn_run_encode(r &JrnRun) ![]u8 {
	mut size := 0
	for f in r.frames {
		size += f.payload.len + 48 + 32
	}
	mut e := jrn_run_enc_start(r.tenant, r.stream, r.algo, r.first_seq, r.prev_hash,
		size)!
	for f in r.frames {
		if f.erased != '' {
			e.add_erased(f.actor, f.authority, f.ts, f.erased, f.hash)!
			continue
		}
		e.add(f.actor, f.authority, f.ts, f.payload, f.hash)!
	}
	return e.buf
}

// ── decoding ───────────────────────────────────────────────────────────────

struct JrnRunReader {
	b []u8
mut:
	at int
}

fn (mut rd JrnRunReader) u8_() !u8 {
	if rd.at >= rd.b.len {
		return error('journal run: short record at byte ${rd.at}')
	}
	v := rd.b[rd.at]
	rd.at++
	return v
}

fn (mut rd JrnRunReader) uv() !u64 {
	mut v := u64(0)
	mut shift := u32(0)
	for {
		if rd.at >= rd.b.len {
			return error('journal run: short varint at byte ${rd.at}')
		}
		c := rd.b[rd.at]
		rd.at++
		if shift == 63 && c > 1 {
			return error('journal run: varint overflow at byte ${rd.at}')
		}
		v |= u64(c & 0x7f) << shift
		if c < 0x80 {
			return v
		}
		shift += 7
		if shift > 63 {
			return error('journal run: varint overflow at byte ${rd.at}')
		}
	}
	return v
}

fn (mut rd JrnRunReader) int_(what string) !int {
	v := rd.uv()!
	if v > u64(max_i32) {
		return error('journal run: ${what} ${v} out of range')
	}
	return int(v)
}

fn (mut rd JrnRunReader) bytes(n int) ![]u8 {
	if n < 0 || n > rd.b.len - rd.at {
		return error('journal run: short field of ${n} bytes at byte ${rd.at}')
	}
	s := rd.b[rd.at..rd.at + n]
	rd.at += n
	return s
}

fn (mut rd JrnRunReader) text() !string {
	n := rd.int_('string length')!
	return rd.bytes(n)!.bytestr()
}

// jrn_run_tag — `<algo>:<hex of raw>` (cx.cx_tag_address's form), written in one
// allocation (cx-platform-store#189: the hex and then the tag were two, a frame)
fn jrn_run_tag(algo string, raw []u8) string {
	n := algo.len + 1 + 2 * raw.len
	unsafe {
		mut p := &u8(malloc_noscan(isize(n + 1)))
		vmemcpy(p, algo.str, algo.len)
		p[algo.len] = `:`
		mut k := algo.len + 1
		for x in raw {
			p[k] = jrun_hexd[x >> 4]
			p[k + 1] = jrun_hexd[x & 15]
			k += 2
		}
		p[n] = 0
		return tos(p, n)
	}
}

// jrn_run_decode — the run `b` holds; an error for any record not read whole.
pub fn jrn_run_decode(b []u8) !JrnRun {
	return jrn_run_decode_n(b, 0)
}

// jrn_run_decode_n — jrn_run_decode with the frame count the caller knows (its
// run ref's count; 0: unknown): the frames are sized to it, not to the most a
// record of this length could hold (a frame is its digest plus five bytes at
// least, so that bound sized a typical run's frames about four times over —
// cx-platform-store#189)
pub fn jrn_run_decode_n(b []u8, count int) !JrnRun {
	return jrn_run_decode_in(b, count, false)
}

// jrn_run_decode_owned — jrn_run_decode_n of a body the run may keep: each frame's payload
// is read where it lies in `b`, not copied (cx-platform-store#189: a sealed run's read, whose
// body jrun_blob_decode made for it alone). `b` must never be written afterwards.
fn jrn_run_decode_owned(b []u8, count int) !JrnRun {
	return jrn_run_decode_in(b, count, true)
}

fn jrn_run_decode_in(b []u8, count int, owned bool) !JrnRun {
	mut rd := JrnRunReader{
		b: b
	}
	ver := rd.u8_()!
	if ver != jrn_run_version && ver != jrn_run_version_erased {
		return error('journal run: version ${ver} is not ${jrn_run_version}')
	}
	tenant := rd.text()!
	stream := rd.text()!
	algo := rd.text()!
	dlen := jrn_run_digest_len(algo)
	if dlen == 0 {
		return error('journal run: hash algo `${algo}` has no frame form')
	}
	first_seq := rd.int_('first seq')!
	if first_seq < 1 {
		return error('journal run: first seq ${first_seq} is below 1')
	}
	pk := rd.u8_()!
	prev := match pk {
		jrn_run_prev_genesis { jrn_genesis_prev }
		jrn_run_prev_digest { jrn_run_tag(algo, rd.bytes(dlen)!) }
		jrn_run_prev_str { rd.text()! }
		else { return error('journal run: prev-hash kind ${pk}') }
	}
	mut names := []string{}
	mut nerased := 0
	// every frame takes at least its digest plus five bytes
	mut fcap := (b.len - rd.at) / (dlen + 5)
	if count > 0 && count < fcap {
		fcap = count
	}
	mut frames := []JrnRunFrame{cap: fcap}
	for rd.at < b.len {
		if first_seq + frames.len == max_i32 {
			return error('journal run: seq past ${max_i32}')
		}
		actor := rd.name(mut names)!
		authority := rd.name(mut names)!
		tk := rd.u8_()!
		ts := match tk {
			jrn_run_ts_secs, jrn_run_ts_ms {
				u := rd.uv()!
				jrn_run_ts_render(tk, i64(u >> 1) ^ -i64(u & 1))
			}
			jrn_run_ts_str {
				rd.text()!
			}
			else {
				return error('journal run: ts kind ${tk}')
			}
		}
		plen := rd.int_('string length')!
		mut payload := ''
		mut erased := ''
		if plen == jrn_run_payload_erased && ver == jrn_run_version_erased {
			// cx-platform-store#176: the erased form
			form := rd.u8_()!
			if form != jrn_run_erased_sha256 {
				return error('journal run: erased payload form ${form}')
			}
			erased = jrn_run_tag('sha2-256', rd.bytes(32)!)
			nerased++
		} else {
			if plen > jrn_run_payload_max {
				return error('journal run: a payload of ${plen} bytes is over the lane bound')
			}
			pb := rd.bytes(plen)!
			payload = if owned && plen > 0 { unsafe { tos(pb.data, plen) } } else { pb.bytestr() }
		}
		frames << JrnRunFrame{
			actor:     actor
			authority: authority
			ts:        ts
			payload:   payload
			hash:      jrn_run_tag(algo, rd.bytes(dlen)!)
			erased:    erased
		}
	}
	if ver == jrn_run_version_erased && nerased == 0 {
		// the encoder writes version 2 only for a run holding an erased frame
		return error('journal run: version ${ver} with no erased frame')
	}
	return JrnRun{
		tenant:    tenant
		stream:    stream
		algo:      algo
		first_seq: first_seq
		prev_hash: prev
		frames:    frames
	}
}

// JrnRunHead — a run record's outline: what the run directory keeps of it
// (https://github.com/cx-home/v/issues/125 V11: the directory's load decoded every frame of
// every log record for these fields, about 7 bytes a byte of the log).
struct JrnRunHead {
mut:
	tenant    string
	stream    string
	algo      string
	first_seq int
	count     int // its frames
	prev_hash string
	dlen      int // a frame digest's bytes
	head_at   int // where the last frame's digest lies in the body (count > 0)
	// https://github.com/cx-home/v/issues/125 S2: the seq whose frame digest the walk notes
	// (`want_at`: where it lies, -1: the run holds no frame of that seq)
	want_seq int
	want_at  int
}

// head_hash — the chain hash after the run (JrnRun.head_hash)
fn (h &JrnRunHead) head_hash(b []u8) string {
	return if h.count == 0 { h.prev_hash } else { jrn_run_tag(h.algo, b[h.head_at..h.head_at + h.dlen]) }
}

// jrn_run_tag_is — whether `tag` is jrn_run_tag(algo, raw), with no string made
fn jrn_run_tag_is(tag string, algo string, raw []u8) bool {
	if tag.len != algo.len + 1 + 2 * raw.len || !tag.starts_with(algo) || tag[algo.len] != `:` {
		return false
	}
	mut k := algo.len + 1
	for x in raw {
		if tag[k] != jrun_hexd[x >> 4] || tag[k + 1] != jrun_hexd[x & 15] {
			return false
		}
		k += 2
	}
	return true
}

// same_text — the record's next text, `was` itself when it is the same bytes
fn (mut rd JrnRunReader) same_text(was string) !string {
	n := rd.int_('string length')!
	s := rd.bytes(n)!
	if n == was.len && unsafe { vmemcmp(s.data, was.str, n) } == 0 {
		return was
	}
	return s.bytestr()
}

// skip_name — name(), its text not kept: `have` names before, the count after it
fn (mut rd JrnRunReader) skip_name(have int) !int {
	i := rd.int_('name index')!
	if i < have {
		return have
	}
	if i > have {
		return error('journal run: name index ${i} past the run names (${have})')
	}
	n := rd.int_('string length')!
	rd.bytes(n)!
	return have + 1
}

// jrn_run_outline — the outline of the run `b` holds, its frames walked where they lie: it
// refuses exactly what jrn_run_decode refuses (journal_run_outline_125_test). `h` is the
// outline of the record before, whose tenant, stream and algo strings serve this one's when
// they are equal. With `digs` not nil every frame's digest is added to it, in order.
fn jrn_run_outline(b []u8, mut h JrnRunHead, digs &[]u8) ! {
	mut rd := JrnRunReader{
		b: b
	}
	ver := rd.u8_()!
	if ver != jrn_run_version && ver != jrn_run_version_erased {
		return error('journal run: version ${ver} is not ${jrn_run_version}')
	}
	h.tenant = rd.same_text(h.tenant)!
	h.stream = rd.same_text(h.stream)!
	h.algo = rd.same_text(h.algo)!
	dlen := jrn_run_digest_len(h.algo)
	if dlen == 0 {
		return error('journal run: hash algo `${h.algo}` has no frame form')
	}
	h.dlen = dlen
	h.first_seq = rd.int_('first seq')!
	if h.first_seq < 1 {
		return error('journal run: first seq ${h.first_seq} is below 1')
	}
	pk := rd.u8_()!
	h.prev_hash = match pk {
		jrn_run_prev_genesis { jrn_genesis_prev }
		jrn_run_prev_digest { jrn_run_tag(h.algo, rd.bytes(dlen)!) }
		jrn_run_prev_str { rd.text()! }
		else { return error('journal run: prev-hash kind ${pk}') }
	}
	h.count = 0
	h.head_at = 0
	h.want_at = -1
	mut nnames := 0
	mut nerased := 0
	for rd.at < b.len {
		if h.first_seq + h.count == max_i32 {
			return error('journal run: seq past ${max_i32}')
		}
		nnames = rd.skip_name(nnames)!
		nnames = rd.skip_name(nnames)!
		tk := rd.u8_()!
		match tk {
			jrn_run_ts_secs, jrn_run_ts_ms {
				rd.uv()!
			}
			jrn_run_ts_str {
				n := rd.int_('string length')!
				rd.bytes(n)!
			}
			else {
				return error('journal run: ts kind ${tk}')
			}
		}
		plen := rd.int_('string length')!
		if plen == jrn_run_payload_erased && ver == jrn_run_version_erased {
			form := rd.u8_()!
			if form != jrn_run_erased_sha256 {
				return error('journal run: erased payload form ${form}')
			}
			rd.bytes(32)!
			nerased++
		} else {
			if plen > jrn_run_payload_max {
				return error('journal run: a payload of ${plen} bytes is over the lane bound')
			}
			rd.bytes(plen)!
		}
		h.head_at = rd.at
		if h.first_seq + h.count == h.want_seq {
			h.want_at = rd.at
		}
		dg := rd.bytes(dlen)!
		if digs != unsafe { nil } {
			unsafe {
				mut o := digs
				o.push_many(dg.data, dlen)
			}
		}
		h.count++
	}
	if ver == jrn_run_version_erased && nerased == 0 {
		return error('journal run: version ${ver} with no erased frame')
	}
}

// name — a frame's actor / authority: an index into the run's names so far, or
// the next index and a new name.
fn (mut rd JrnRunReader) name(mut names []string) !string {
	i := rd.int_('name index')!
	if i < names.len {
		return names[i]
	}
	if i > names.len {
		return error('journal run: name index ${i} past the run names (${names.len})')
	}
	s := rd.text()!
	names << s
	return s
}

// ── the run directory and the lane's append (P3) ───────────────────────────
//
// A store's laned streams: each a list of runs in seq order (O(runs), not
// O(entries)). On mem:// a run holds its frames (the store's memory is the
// store); on file:// a run names its record — staged for the store's next flush
// (the backend's run_flushes still at `gen`) or in the active log (`log`) — and
// its frames are decoded when read. Every change is made under the store's
// op-lock (the append's hold); readers take the directory's own lock.

// JrnRunRef — one run of a stream.
@[heap]
pub struct JrnRunRef {
pub mut:
	first_seq int
	count     int
	head      string // the chain hash after the run
	run       &JrnRun = unsafe { nil } // its frames (mem://; file:// once decoded)
	staged    int     = -1             // file://: its index among the staged runs while gen holds
	gen       u64
	log       int = -1 // file://: its index among the log's run records
	sealed    string // file://: its run object's address (P5, journal_run_seal.v)
	// cx-platform-store#176: its payload address filter while it is this run (journal_run_miss.v)
	miss &JrunMissF = unsafe { nil }
}

@[heap]
pub struct JrnRunStream {
pub mut:
	runs []&JrnRunRef
	// file://: the open staged run's encoder: its names and count. Its bytes are the staged
	// record's alone (jrn_run_staged_by): a buffer here outlived the flush, one page's whole
	// record a stream (cx-platform-store#212)
	enc JrnRunEnc
	// file:// (P6): `runs` begins with ALL the stream's sealed runs (its list,
	// loaded at open); false: they begin after its list's (the stream came
	// back into the directory with an append)
	listed bool
	// (P6) the stream's head alias target when an append brought it into the
	// directory (`alias_known`): a seal that finds the alias still there
	// knows the head it names is before the stream's runs, and moves it
	// without reading its document
	alias_at    string
	alias_known bool
}

@[heap]
pub struct JrnRunDir {
pub mut:
	mu      sync.RwMutex
	streams map[string]&JrnRunStream
	// file://: the runs decoded for a read, newest last, at most
	// jrn_run_lru_max; an older one lets its frames go (decoded again on need)
	lru []&JrnRunRef
	// file://: the frame jrn_run_frame1 read last, and the one-frame record it read it from
	// (its ref, log index): an entry's hydrate reads the same frame again
	f1_ref &JrnRunRef = unsafe { nil }
	f1_log int       = -1
	f1     JrunFrame
	// file:// (P6): the run list a read of a stream the directory does not
	// hold last decoded (by its blob address: a list blob never changes)
	lkey  string
	lrows []JrunSealed
	// cx-platform-store#224 S1: the cached list's spine (empty: a list in the catalog's
	// form, whose rows are all in `lrows`)
	lspine []JrunSpineRow
	lchunk string // the chunk `lrows` holds ('' none, or the catalog's form)
	// whose list it is: a read inside its rows takes them with no alias
	// lookup (a list's rows never change: a newer list only adds rows after
	// them, and a read past them looks the alias up again)
	ltenant string
	lstream string
	// cx-platform-store#176: the payload addresses delete-doc erased (journal_run_erase.v)
	erased map[string]bool
	// cx-platform-store#180: their filter keys (journal_run_miss.v jrun_miss_key), a count a
	// key, and how many addresses they count — kept with `erased` by erased_put / erased_drop;
	// the seal screens a frame by its key while erased_kn == erased.len (else it checks the
	// address of every frame, as before)
	erased_keys map[u32]int
	erased_kn   int
	// cx-platform-store#181: where each erasure stands — key jrun_erase_key(addr, stream key),
	// the newest seq of that stream the delete covers; a frame at or before it reads erased,
	// a later append of the same payload lives
	erased_at map[string]int
	// cx-platform-store#186: raised by every step that takes an address out of `erased` or
	// lowers a position in `erased_at` (jrun_unerase, jrun_erase_back_to_locked), under the
	// lock: a background seal reads the live set off the op lock, so one that ran while a
	// take-back was pending is dropped at its stage (it reads this at its begin)
	erased_undo u64
	// an erased list an earlier build wrote (addresses only): settled at the load's end as
	// every frame present then (jrun_erased_settle_old)
	erased_old []string
	// cx-platform-store#181 step 2: the documents mode's erasure count of each address
	// (jrun_docs_erase_begin; an entry appended while it is erased carries it)
	erased_docs map[string]int
	// the store holds a journal (jrun_store_holds_journal): known, and the answer
	jrn_known bool
	jrn_has   bool
	// the erased list named by its alias could not be read: the load fails (journal-open
	// refuses the store) and every laned payload reads erased, never back (fail closed)
	erase_err string
}

const jrn_run_lru_max = 4

// a mem:// run's frames at most: the next frame starts a new run, so a run's
// frame array stays a small object to the collector (128 x ~120 B; a large
// one's every doubling forced a collection — prof2 35 % of a laned
// append-all). The seal's run objects (<= 4,096 frames, P5) are file://'s.
const jrn_run_frames_max = 128

fn jrn_run_frames_cap(n int) int {
	return if n < 1 { 1 } else if n > jrn_run_frames_max { jrn_run_frames_max } else { n }
}

// the stores' run directories, by store id
@[heap]
struct JrnRunReg {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	dirs map[int]&JrnRunDir
}

const jrn_run_reg = &JrnRunReg{}

fn jrn_run_reg_get() &JrnRunReg {
	return unsafe { jrn_run_reg }
}

// the lane is the product default (store#151 P10, RULED: JRNRUN-1);
// CX_JRN_RUN=0 switches it off for one release (any other value, or none, keeps
// it on); a test sets g_jrn_run_lane by hand for a classic arm
__global (
	g_jrn_run_lane = bool(os.getenv('CX_JRN_RUN') != '0')
	// READ only (pjrn-p3, never set in the product): 1 skips the head document;
	// 2 takes the unpooled hashes (no scratch, no lean entry) for an A/B
	g_jrn_run_exp int
)

fn jrn_run_key(tenant string, stream string) string {
	c1_join()
	return '${tenant}\x00${stream}'
}

// jrn_run_dir — the store's run directory; nil when it has none and `make` is false
pub fn jrn_run_dir(store_id int, make bool) &JrnRunDir {
	mut r := jrn_run_reg_get()
	r.mu.lock()
	defer {
		r.mu.unlock()
	}
	if d := r.dirs[store_id] {
		return d
	}
	// P10: a second writable open of a root is a second id over the SAME live
	// store (#628 same-root sharing): it shares the directory an id over that
	// store already holds — a directory of its own would miss the other
	// handle's laned appends, and its next append would fork the chain
	mut others := []int{cap: r.dirs.len}
	for id, _ in r.dirs {
		others << id
	}
	r.mu.unlock()
	if others.len > 0 {
		if me := store_lookup(store_id) {
			for id in others {
				o := store_lookup(id) or { continue }
				if voidptr(o) == voidptr(me) {
					r.mu.lock()
					if d := r.dirs[store_id] {
						return d
					}
					if d := r.dirs[id] {
						r.dirs[store_id] = d
						return d
					}
					r.mu.unlock()
				}
			}
		}
	}
	// P6: a closed store's directory goes when another store's is first made
	// (store-close does not reach the lane; a closed id no longer resolves) —
	// looked up with the registry's lock let go, as the sharing check above
	jrn_run_reg_prune(others, store_id)
	// P5: a store's directory is rebuilt from its run catalog and its log at the
	// first touch — loaded with the registry's lock let go (the load takes the
	// store's lock, which an appender holding it may want this one under)
	// (#198: looked up with the registry's lock let go, as every lookup here)
	mut me := unsafe { &MemStore(nil) }
	if m := store_lookup(store_id) {
		me = m
	}
	loaded := jrun_dir_load(store_id)
	r.mu.lock()
	// cx-platform-store#198: a sibling id over the same store may have installed
	// its directory while the lock was let go (two first touches that both looked
	// above before either installed): the ids the lock has not been checked for
	// are looked up, the lock let go again, until none is new — the install
	// below runs with the lock held and every id it holds checked
	mut seen := others.clone()
	for me != unsafe { nil } {
		if d := r.dirs[store_id] {
			return d
		}
		mut fresh := []int{}
		for id, _ in r.dirs {
			if id !in seen {
				fresh << id
			}
		}
		if fresh.len == 0 {
			break
		}
		r.mu.unlock()
		mut hit := -1
		for id in fresh {
			seen << id
			if hit < 0 {
				o := store_lookup(id) or { continue }
				if voidptr(o) == voidptr(me) {
					hit = id
				}
			}
		}
		r.mu.lock()
		if hit >= 0 {
			if d := r.dirs[hit] {
				if d2 := r.dirs[store_id] {
					return d2
				}
				r.dirs[store_id] = d
				return d
			}
		}
	}
	if d := r.dirs[store_id] {
		return d
	}
	if ld := loaded {
		r.dirs[store_id] = ld
		return ld
	}
	if !make {
		return unsafe { nil }
	}
	d := jrn_run_dir_new()
	r.dirs[store_id] = d
	return d
}

// jrn_run_dir_new — an empty directory with its lock made before any thread
// takes it (cx-platform-store#198: the V RwMutex's lazy first-lock init marks
// the lock made before pthread_rwlock_init runs, so a second thread's first
// take in that window met an unmade lock: 'pthread_rwlock_wrlock failed with
// EINVAL', one run in 160 of the shared-root program on box-2)
fn jrn_run_dir_new() &JrnRunDir {
	mut d := &JrnRunDir{}
	d.mu.init()
	return d
}

// jrn_run_dir_drop — the store closed: its directory goes with it
pub fn jrn_run_dir_drop(store_id int) {
	mut r := jrn_run_reg_get()
	r.mu.lock()
	if store_id in r.dirs {
		r.dirs.delete(store_id)
		jrn_run_reg_compact(mut r)
	}
	r.mu.unlock()
}

// jrn_run_reg_prune — the directories of `ids` whose stores are closed leave
// the registry (called with r.mu let go)
fn jrn_run_reg_prune(ids []int, keep int) {
	mut closed := []int{}
	for id in ids {
		if id != keep && store_lookup(id) == none {
			closed << id
		}
	}
	if closed.len == 0 {
		return
	}
	mut r := jrn_run_reg_get()
	r.mu.lock()
	for id in closed {
		r.dirs.delete(id)
	}
	jrn_run_reg_compact(mut r)
	r.mu.unlock()
}

// jrn_run_reg_compact — the registry's map rebuilt from the directories it
// still holds: V's map delete leaves the value in the map's arrays (a map of
// 32 or fewer never compacts) and the collector scans them whole, so a dropped
// directory with every stream it held stayed reachable
// (https://github.com/cx-home/cx-platform-store/issues/151 P6 gate 6). Under r.mu.
fn jrn_run_reg_compact(mut r JrnRunReg) {
	mut fresh := map[int]&JrnRunDir{}
	for id, d in r.dirs {
		fresh[id] = d
	}
	r.dirs = fresh.move()
}

// jrn_run_lane_takes — the append takes the run lane (ADDENDUM 1's first scope):
// the lane is on; not a group journal, not a handle the XSP daemon serves a page on
// (cx-platform-store#175), not a remote mount, not a keep-newest
// stream, not the hold or erasure stream; an algo with a frame form; an
// unencrypted store whose backend keeps runs (mem://, or a pack backend whose
// seal keeps them); a payload naming no data subject.
pub fn jrn_run_lane_takes(j &Journal, msh &MemStore, stream string, kept bool, event cx.Node) bool {
	return jrn_run_lane_open(j, msh, stream, kept) && jrn_run_lane_event(event)
}

// jrn_run_lane_open — the lane's tests of the journal, the store and the stream (the same for
// every event of a batch: jrn_run_all_payloads asks them once a page)
fn jrn_run_lane_open(j &Journal, msh &MemStore, stream string, kept bool) bool {
	if !g_jrn_run_lane || kept || j.group != '' || j.served || store_remote_active(msh) {
		return false
	}
	if stream == jrn_hold_stream || stream == jrn_erase_stream || msh.enc_key_id != '' {
		return false
	}
	if jrn_run_digest_len(j.hash_algo) == 0 {
		return false
	}
	if msh.backend != 'mem' && (msh.obj_pack == unsafe { nil } || !msh.obj_pack.runs_ok()) {
		return false
	}
	return true
}

// jrn_run_lane_event — the lane's test of the event itself: its payload names no data subject
// (store_subject_attr(event) is none: the element read once, its attributes in place)
fn jrn_run_lane_event(event cx.Node) bool {
	if !event.is_element() {
		return true
	}
	e := event.element()
	if e.name == store_audit_record_root {
		return true
	}
	for i in 0 .. e.attrs.len {
		a := unsafe { &e.attrs[i] }
		if a.name == 'subject' && cx.scalar_value_str_public(a.value) != '' {
			return false
		}
	}
	// cx-platform-connector#55 F1: an event whose strings alone pass the lane bound is
	// refused here, before any site writes it — its canonical text is never shorter than
	// its strings, so the lane could not take it; the funnel, jrn_run_spec and
	// jrn_run_append each rendered a 4 MB event (render, parse, render) to refuse it, and
	// the refused spec dropped the payload's prep (journal_run_oversize_55_test.v)
	return jrn_run_strings_within(e, jrn_run_payload_max) >= 0
}

// jrn_run_strings_within — `room` less the bytes of the element's string attribute values and
// text / string items, its children's included; negative once they pass `room` (the walk stops
// there)
fn jrn_run_strings_within(e &cx.Element, room int) int {
	mut left := room
	for i in 0 .. e.attrs.len {
		a := unsafe { &e.attrs[i] }
		if a.value.is_string() {
			left -= a.value.string_value().len
			if left < 0 {
				return left
			}
		}
	}
	for it in e.items {
		match it.kind() {
			.text_node {
				left -= it.text_node().value.len
			}
			.scalar_node {
				if it.scalar_kind() == .string_type {
					left -= it.string_value().len
				}
			}
			.element {
				left = jrn_run_strings_within(it.element(), left)
			}
			else {}
		}
		if left < 0 {
			return left
		}
	}
	return left
}

// jrn_run_hash_ok — `h` has the frame form of a chain hash under `algo`
// (`<algo>:` and the digest's lowercase hex): its shape, with no decode (the
// file:// encoder decodes it, and refuses a stray digit there)
fn jrn_run_hash_ok(h string, algo string) bool {
	dlen := jrn_run_digest_len(algo)
	if dlen == 0 || h.len != algo.len + 1 + 2 * dlen || h[algo.len] != `:`
		|| !h.starts_with(algo) {
		return false
	}
	for i in algo.len + 1 .. h.len {
		c := h[i]
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return false
		}
	}
	return true
}

// jrn_run_exact — the node lane's class for a laned payload: store_render_exact_in(n,
// true) (a tree whose rendering reads back as itself, so its node-lane address is
// the address a classic put of its rendering takes), and also an element's integer
// and bool scalar items (`[n 1]`, a sync record's fields): the reader types them
// back as the same scalars and cx_node_hash_doc writes them unchanged (it refuses
// any spelling its passes would write). journal_run_lane_151_test.v reads the
// laned payload address equal to the classic one over such records.
fn jrn_run_exact(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	if !store_plain_name(e.name) || !store_meta_plain(e) {
		return false
	}
	for a in e.attrs {
		if !store_plain_name(a.name) || a.is_ref {
			return false
		}
		if a.value.is_string() {
			if a.has_dtype && (a.dtype == .decimal_type || a.dtype == .atom_type) {
				continue
			}
			if a.has_dtype || a.data_type() != none {
				return false
			}
		} else if a.value.is_float() && a.has_dtype && a.dtype == .float_type {
			f := a.value.float_value()
			if f != f || f - f != 0.0 {
				return false
			}
		} else if !(a.value.is_int() && a.has_dtype && a.dtype == .int_type) {
			return false
		}
	}
	for it in e.items {
		match it.kind() {
			.text_node {
				if !store_text_exact(it.text_node().value, e.items.len) {
					return false
				}
			}
			.scalar_node {
				k := it.scalar_kind()
				if k == .string_type {
					if !store_text_exact(it.string_value(), e.items.len) {
						return false
					}
				} else if k != .int_type && k != .bool_type {
					return false
				}
			}
			else {
				if !jrn_run_exact(it) {
					return false
				}
			}
		}
	}
	return true
}

// jrn_run_has_string_item — a node the classic store reads back as other kinds,
// at any depth: a string scalar among an element's items (its canonical text
// reads back as a text node: cx-platform-flow flow-044), or an attribute whose
// non-string value carries no declared type (`[tag n=7]` built with an untyped
// int reads back typed, int_type: cx-platform-store#173). Such an event, kept
// on a mem:// frame, is answered by a laned read through its canonical render
// (journal_run_read.v), as the classic read answers it
fn jrn_run_has_string_item(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	for a in e.attrs {
		if !a.has_dtype && !a.value.is_string() {
			return true
		}
	}
	for it in e.items {
		if it.kind() == .scalar_node && it.scalar_kind() == .string_type {
			return true
		}
		if it.is_element() && jrn_run_has_string_item(it) {
			return true
		}
	}
	return false
}

// g_jrn_run_hashdoc_n — the laned payload's node-lane doc hashes (cx.NodeHashScratch.hash_doc
// below), counted for store#151 P16's gate: the direct writer (journal_run_pay.v) hashes an
// append's canonical bytes once, so on Row A's laned append-all this is at most the batch's one
// first-answer check (journal_run_hashdoc_151_test.v)
__global g_jrn_run_hashdoc_n = u64(0)

// jrn_run_payload_node — the payload's strict-canonical text and its address (the
// node lane's when it answers, else the text lane's); none over the lane bound.
// jrn_run_payload (journal_run_pay.v, P11) writes it directly where it can and
// takes this path for the rest
fn jrn_run_payload_node(event cx.Node) ?(string, string) {
	if g_jrn_run_exp & 2 == 0 && jrn_run_exact(event) {
		// store#151 gate 2(d): the node lane over a pooled scratch
		// (cx.NodeHashScratch, store_node_lane's answers byte for byte): the
		// text and the address are carved out of the scratch's shared block,
		// which a frame then holds (never written again once carved)
		mut nh := lap_nh_take()
		if !isnil(nh) {
			g_jrn_run_hashdoc_n++
			sh, st := nh.sc.hash_doc(event) or { '', '' }
			lap_nh_give(mut nh)
			if sh != '' {
				if st.len > jrn_run_payload_max {
					return none
				}
				return st, sh
			}
		}
	}
	_, h, lane_text := store_node_lane(event)
	if h != '' {
		if lane_text.len > jrn_run_payload_max {
			return none
		}
		return lane_text, h
	}
	canon := cx.cx_text_canonical(render_canonical(event)) or { return none }
	if canon.len > jrn_run_payload_max {
		return none
	}
	return canon, jrn_run_payload_addr(canon)
}

// jrn_run_hash_entry — the chain hash and the [entry] the classic append makes:
// with the lean switch on (store_leanapp_2037.v, as the classic speculation),
// from one attribute list over a pooled hash scratch; else jrn_chain_hash and
// jrn_build_entry
fn jrn_run_hash_entry(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, addr string) ?(string, cx.Node) {
	if g_jrn_run_exp & 2 == 0 && leanapp_on() {
		if lh, le := jrn_run_lean_hash_entry(algo, seq, tenant, stream, actor, authority,
			ts, prev_hash, addr)
		{
			return lh, le
		}
	}
	h := jrn_chain_hash(algo, seq, tenant, stream, actor, authority, ts, prev_hash, addr)?
	return h, jrn_build_entry(seq, tenant, stream, actor, authority, ts, prev_hash, h, addr)
}

// ── a single append's entry writer (https://github.com/cx-home/cx-platform-connector/issues/55 P2)
// A mem:// append (the fabric daemon's publish, audit:emit's record) hashed its entry over a node
// built for it (jrn_run_lean_hash_entry: the attribute list, the canonical emit, a pooled scratch's
// hash), ~0.3 M instructions an append in a plain build. The page writer (JrnRunCanon) writes the
// same text into one buffer and hashes it with the ARMv8 step; it is checked against the node lane
// on its first entry (jrn_run_canon_start) and then trusted for every entry of the same tenant,
// stream, actor and authority whose ts has its first ts's shape — a page's argument, carried across
// single appends: one writer per (tenant, stream, actor, authority), started and checked once, kept
// in a small table (a failed start is kept too, so its key takes the node lane without asking
// again). A hash writes in the kept writer's buffer, under the table's lock.

struct JrnCanonSlot {
	tenant    string
	stream    string
	actor     string
	authority string
mut:
	c JrnRunCanon
}

struct JrnCanonCache {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	slots []JrnCanonSlot
	last  int
}

const jrn_canon_cache = &JrnCanonCache{}

const jrn_canon_cache_max = 64

// jrn_run_cached_hash — the entry's chain hash by its key's kept writer; none: not this lane's
// (another algo, a genesis prev-hash, a ts of another shape, a writer that failed its check).
// The writer hashes in its own buffer under the table's lock: no buffer and no key are made a
// hash (box-p budget, green7: a buffer and a key an append read +888 B an audit emit, OVER)
fn jrn_run_cached_hash(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, addr string) ?string {
	if algo != cx.cx_default_hash_algo || g_jrn_run_exp & 4 != 0
		|| !jrn_run_hash_ok(prev_hash, algo) || jrn_run_ts_trims(ts) {
		return none
	}
	mut cc := unsafe { jrn_canon_cache }
	cc.mu.@lock()
	mut at := -1
	if cc.last < cc.slots.len && jrn_canon_slot_is(cc.slots[cc.last], tenant, stream, actor,
		authority)
	{
		at = cc.last
	} else {
		for i in 0 .. cc.slots.len {
			if jrn_canon_slot_is(cc.slots[i], tenant, stream, actor, authority) {
				at = i
				break
			}
		}
	}
	if at >= 0 {
		cc.last = at
		if !cc.slots[at].c.ok {
			cc.mu.unlock()
			return none
		}
		h := cc.slots[at].c.hash(seq, ts, prev_hash, addr, algo) or {
			cc.mu.unlock()
			return none
		}
		cc.mu.unlock()
		return h
	}
	cc.mu.unlock()
	// started (and checked against the node lane) on this entry: its hash is this entry's
	mut c := jrn_run_canon_start(algo, seq, tenant, stream, actor, authority, ts, prev_hash,
		addr)
	h := if c.ok { c.hash(seq, ts, prev_hash, addr, algo) or { '' } } else { '' }
	cc.mu.@lock()
	if cc.slots.len >= jrn_canon_cache_max {
		cc.slots.clear()
	}
	cc.slots << JrnCanonSlot{
		tenant:    tenant
		stream:    stream
		actor:     actor
		authority: authority
		c:         c
	}
	cc.last = cc.slots.len - 1
	cc.mu.unlock()
	if h == '' {
		return none
	}
	return h
}

fn jrn_canon_slot_is(sl &JrnCanonSlot, tenant string, stream string, actor string, authority string) bool {
	return sl.actor == actor && sl.authority == authority && sl.stream == stream
		&& sl.tenant == tenant
}

// jrn_run_ts_trims — a ts whose fraction ends in a zero digit: the entry's canonical emit writes
// an auto-typed instant's fraction without its trailing zeros (`…:20.020Z` hashed as `…:20.02Z`:
// journal_run_lane_151's receipts at append 20, journal_run_default_151's read at seq 11), so its
// bytes are not the ts's own and the writer does not take it (the lean node lane does). The
// journal's own ts (epoch plus seq seconds) has no fraction.
fn jrn_run_ts_trims(ts string) bool {
	dot := ts.index_u8(`.`)
	if dot < 0 {
		return false
	}
	mut last := u8(0)
	for i := dot + 1; i < ts.len && ts[i] >= `0` && ts[i] <= `9`; i++ {
		last = ts[i]
	}
	return last == `0` || last == 0
}

// jrn_run_hash_entry_at — jrn_run_hash_entry, by the kept writer (the entry the classic
// append builds, jrn_build_entry, around its hash); a file:// append's too, since
// https://github.com/cx-home/cx-platform-store/issues/213: it hashed over a node built for it
// with a scalar SHA-256
fn jrn_run_hash_entry_at(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, addr string) ?(string, cx.Node) {
	if g_jrn_run_exp & 2 == 0 && leanapp_on() {
		if h := jrn_run_cached_hash(algo, seq, tenant, stream, actor, authority, ts, prev_hash,
			addr)
		{
			return h, jrn_run_entry_of(seq, tenant, stream, actor, authority, ts, prev_hash, h,
				addr)
		}
	}
	return jrn_run_hash_entry(algo, seq, tenant, stream, actor, authority, ts, prev_hash, addr)
}

// jrn_run_entry_of — jrn_build_entry's [entry] (the same attributes in the same order) in one
// list of its final size, as jrn_run_lean_hash_entry builds it: jrn_build_entry's two-item
// literal, its six-item literal and the grown copy were ~440 B more a laned append
// (connector#55 P2, pc55-p2b x86 probe: 3,817 B a privileged append with the cached hash,
// 3,380 B without it; perf/budget.cxd audit.cx:emit 21,050,391 B against the row's 20,740,110)
fn jrn_run_entry_of(seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, hash string, payload_addr string) cx.Node {
	mut attrs := []cx.Attribute{cap: 9}
	attrs << jrn_seq_attr(seq)
	attrs << cx.Attribute{
		name:  'tenant'
		value: cx.sv_of(tenant)
	}
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'authority'
		value: cx.sv_of(authority)
	}
	attrs << cx.Attribute{
		name:  'ts'
		value: cx.sv_of(ts)
	}
	attrs << cx.Attribute{
		name:  'prev-hash'
		value: cx.sv_of(prev_hash)
	}
	attrs << cx.Attribute{
		name:  'payload'
		value: cx.sv_of(payload_addr)
	}
	attrs << cx.Attribute{
		name:  'hash'
		value: cx.sv_of(hash)
	}
	return cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
	})
}

// jrn_run_lean_hash_entry — jrn_lean_hash_entry_t's hash and entry (the same
// attribute list, hashed as [entry-canonical] over a pooled scratch, the entry
// that list plus the hash) without the entry's text: no entry document is put on
// the lane, so its text is never read
fn jrn_run_lean_hash_entry(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) ?(string, cx.Node) {
	if algo != cx.cx_default_hash_algo {
		return none
	}
	mut attrs := []cx.Attribute{cap: 9}
	attrs << jrn_seq_attr(seq)
	attrs << cx.Attribute{
		name:  'tenant'
		value: cx.sv_of(tenant)
	}
	if !jrn_is_default(stream) {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'authority'
		value: cx.sv_of(authority)
	}
	attrs << cx.Attribute{
		name:  'ts'
		value: cx.sv_of(ts)
	}
	attrs << cx.Attribute{
		name:  'prev-hash'
		value: cx.sv_of(prev_hash)
	}
	attrs << cx.Attribute{
		name:  'payload'
		value: cx.sv_of(payload_addr)
	}
	h, _ := lap_node_hash_text(cx.mk_element(cx.Element{
		name:  'entry-canonical'
		attrs: attrs
	})) or { return none }
	attrs << cx.Attribute{
		name:  'hash'
		value: cx.sv_of(h)
	}
	return h, cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
	})
}

// ── the page's entry-canonical writer (store#151 gate 2(d)) ─────────────────
// ADDENDUM 3's lever when the node lane's hash misses the bar: "hash the
// strict-canonical bytes once, no node build". A page of append-all writes each
// entry's [entry-canonical …] text into one reused buffer and hashes it with the
// ARMv8 SHA-256 step (crypto.sha256's own block, v_sha256_block_arm64) — no
// canonical node, no emitter pass, no carved text. The text is the emitter's,
// byte for byte, by construction checked on every page: the page's first entry
// is ALSO hashed by the node lane (jrn_canonical_node, lap_node_hash_text) and
// the page writes only when both the text and the hash are equal. Each value is
// written as the emitter writes it (cx.cx_attr_scalar), the per-entry values
// (seq, ts, prev-hash, payload) by a shape that keeps the emitter's decision:
// an integer's digits; an address of the algo's frame form (bare, as the
// page's payload address was); a ts of the page's first ts's shape (the same
// bytes except digits, from a safe set) and auto-typing as it did, quoted as it
// was. Any other value answers none: that entry takes the node lane (a genesis
// prev-hash, a ts of another shape).

const jrn_run_canon_open = '[entry-canonical seq='

struct JrnRunCanon {
mut:
	ok      bool
	fixed   string // ' tenant=… [stream=…] actor=… authority=…'
	ts_t    string // the page's first ts
	ts_f    string // its ' ts=…'
	ts_auto bool
	ts_q    u8 = 1 // 0 bare, else its quote byte; 1: no shape path
	ts_dt   bool // P4: the first ts is a real instant (jrn_run_ts_real) that auto-types
	buf     []u8
	tl      int // the last text's length in buf (the padding after it)
}

fn jrn_run_frag(name string, v string) string {
	return ' ' + cx.cx_attr_scalar(cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	})
}

fn jrn_run_ts_safe(c u8) bool {
	return (c >= `0` && c <= `9`) || (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`)
		|| c == `:` || c == `.` || c == `+` || c == `-`
}

// jrn_run_canon_start — the page's writer, or ok false (the page hashes each
// entry by the node lane): the default algo only; the first entry's text and
// hash checked against the node lane's
fn jrn_run_canon_start(algo string, seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, payload_addr string) JrnRunCanon {
	mut c := JrnRunCanon{}
	if algo != cx.cx_default_hash_algo || g_jrn_run_exp & 4 != 0 {
		return c
	}
	mut fx := jrn_run_frag('tenant', tenant)
	if !jrn_is_default(stream) {
		fx += jrn_run_frag('stream', stream)
	}
	fx += jrn_run_frag('actor', actor)
	fx += jrn_run_frag('authority', authority)
	c.fixed = fx
	c.ts_t = ts
	c.ts_f = jrn_run_frag('ts', ts)
	c.ts_auto = cx.cx_would_autotype(ts)
	mut safe := ts.len > 0
	for b in ts {
		if !jrn_run_ts_safe(b) {
			safe = false
			break
		}
	}
	if safe {
		if c.ts_f == ' ts=' + ts {
			c.ts_q = 0
		} else if c.ts_f.len == ts.len + 6 && c.ts_f[4] == c.ts_f[c.ts_f.len - 1]
			&& (c.ts_f[4] == `'` || c.ts_f[4] == `"`) && c.ts_f[5..c.ts_f.len - 1] == ts {
			c.ts_q = c.ts_f[4]
		}
	}
	c.buf = []u8{cap: 512}
	c.ok = true
	// the check entry: the page's first, its prev-hash an address of the algo's
	// form (a genesis page checks with its payload address in that place)
	ph := if jrn_run_hash_ok(prev_hash, algo) { prev_hash } else { payload_addr }
	h := c.hash(seq, ts, ph, payload_addr, algo) or { '' }
	nh, nt := lap_node_hash_text(jrn_canonical_node(seq, tenant, stream, actor, authority,
		ts, ph, payload_addr)) or { '', '' }
	if h == '' || h != nh || nt.len != c.tl {
		c.ok = false
		return c
	}
	unsafe {
		if C.memcmp(nt.str, &c.buf[0], nt.len) != 0 {
			c.ok = false
		}
	}
	return c
}

fn (mut c JrnRunCanon) put(s string) {
	unsafe { c.buf.push_many(s.str, s.len) }
}

fn (mut c JrnRunCanon) put_addr(name string, v string, algo string) bool {
	if !jrn_run_hash_ok(v, algo) {
		return false
	}
	c.buf << u8(` `)
	c.put(name)
	c.buf << u8(`=`)
	c.put(v)
	return true
}

// hash — the entry's chain hash, its canonical text written into buf (then
// padded as SHA-256 pads); none: the step is not this machine's (the caller
// takes the node lane)
// text — the entry's canonical text into buf, padded as SHA-256 pads (c.tl its length): buf
// sized once for the longest text these values can make, then written in place with no
// push a byte (https://github.com/cx-home/cx-platform-store/issues/213 C2: array_push was 2.9 %
// of the row, most of it the padding's byte pushes). false: the values are not of this
// writer's shapes (the caller takes the node lane).
fn (mut c JrnRunCanon) text(seq int, ts string, prev_hash string, payload_addr string, algo string) bool {
	need := 160 + c.fixed.len + c.ts_f.len + ts.len + prev_hash.len + payload_addr.len
	if c.buf.cap < need {
		c.buf = []u8{cap: need + need / 2}
	}
	unsafe {
		p := &u8(c.buf.data)
		mut w := 0
		vmemcpy(p, jrn_run_canon_open.str, jrn_run_canon_open.len)
		w += jrn_run_canon_open.len
		mut dg := [20]u8{}
		mut k := 20
		mut v := u64(if seq < 0 { -i64(seq) } else { i64(seq) })
		for {
			k--
			dg[k] = u8(`0` + v % 10)
			v /= 10
			if v == 0 {
				break
			}
		}
		if seq < 0 {
			k--
			dg[k] = `-`
		}
		vmemcpy(p + w, &dg[k], 20 - k)
		w += 20 - k
		vmemcpy(p + w, c.fixed.str, c.fixed.len)
		w += c.fixed.len
		if ts == c.ts_t {
			vmemcpy(p + w, c.ts_f.str, c.ts_f.len)
			w += c.ts_f.len
		} else if c.ts_q != 1 && ts.len == c.ts_t.len && jrn_run_ts_like(ts, c.ts_t)
			&& jrn_run_ts_auto_as(ts, &c) {
			vmemcpy(p + w, c' ts=', 4)
			w += 4
			if c.ts_q != 0 {
				p[w] = c.ts_q
				w++
			}
			vmemcpy(p + w, ts.str, ts.len)
			w += ts.len
			if c.ts_q != 0 {
				p[w] = c.ts_q
				w++
			}
		} else {
			return false
		}
		if !jrn_run_hash_ok(prev_hash, algo) || !jrn_run_hash_ok(payload_addr, algo) {
			return false
		}
		vmemcpy(p + w, c' prev-hash=', 11)
		w += 11
		vmemcpy(p + w, prev_hash.str, prev_hash.len)
		w += prev_hash.len
		vmemcpy(p + w, c' payload=', 9)
		w += 9
		vmemcpy(p + w, payload_addr.str, payload_addr.len)
		w += payload_addr.len
		p[w] = `]`
		p[w + 1] = `\n`
		w += 2
		tl := w
		c.tl = tl
		// the padding: 0x80, zeros to 56 mod 64, the bit length big-endian
		p[w] = 0x80
		w++
		z := (56 - w % 64 + 64) % 64
		vmemset(p + w, 0, z)
		w += z
		bits := u64(tl) << 3
		for sh := 56; sh >= 0; sh -= 8 {
			p[w] = u8(bits >> u64(sh))
			w++
		}
		c.buf.len = w
	}
	return true
}

fn (mut c JrnRunCanon) text_pushed(seq int, ts string, prev_hash string, payload_addr string, algo string) bool {
	c.buf.clear()
	c.put('[entry-canonical seq=')
	mut dg := [20]u8{}
	mut k := 20
	mut v := u64(if seq < 0 { -i64(seq) } else { i64(seq) })
	for {
		k--
		dg[k] = u8(`0` + v % 10)
		v /= 10
		if v == 0 {
			break
		}
	}
	if seq < 0 {
		k--
		dg[k] = `-`
	}
	unsafe { c.buf.push_many(&dg[k], 20 - k) }
	c.put(c.fixed)
	if ts == c.ts_t {
		c.put(c.ts_f)
	} else if c.ts_q != 1 && ts.len == c.ts_t.len && jrn_run_ts_like(ts, c.ts_t)
		&& jrn_run_ts_auto_as(ts, &c) {
		c.put(' ts=')
		if c.ts_q != 0 {
			c.buf << c.ts_q
		}
		c.put(ts)
		if c.ts_q != 0 {
			c.buf << c.ts_q
		}
	} else {
		return false
	}
	if !c.put_addr('prev-hash', prev_hash, algo) || !c.put_addr('payload', payload_addr, algo) {
		return false
	}
	c.put(']\n')
	tl := c.buf.len
	c.tl = tl
	c.buf << u8(0x80)
	for c.buf.len % 64 != 56 {
		c.buf << u8(0)
	}
	bits := u64(tl) << 3
	for sh := 56; sh >= 0; sh -= 8 {
		c.buf << u8(bits >> u64(sh))
	}
	return true
}

fn (mut c JrnRunCanon) hash(seq int, ts string, prev_hash string, payload_addr string, algo string) ?string {
	if !c.ok {
		return none
	}
	if !(if g_jrn_run_exp & 32 == 0 {
		c.text(seq, ts, prev_hash, payload_addr, algo)
	} else {
		c.text_pushed(seq, ts, prev_hash, payload_addr, algo)
	}) {
		return none
	}
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	if !jrn_sha256_blocks(&st[0], &c.buf[0], usize(c.buf.len / 64)) {
		c.ok = false
		return none
	}
	tag := cx.cx_default_hash_algo
	al := tag.len + 1 + 64
	unsafe {
		p := &u8(malloc_noscan(isize(al + 1)))
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		mut j := tag.len + 1
		for w in 0 .. 8 {
			x := st[w]
			for sh := 28; sh >= 0; sh -= 4 {
				p[j] = '0123456789abcdef'[(x >> u32(sh)) & 15]
				j++
			}
		}
		p[al] = 0
		return p.vstring_with_len(al)
	}
}

// jrn_run_ts_auto_as — cx_would_autotype(ts) == c.ts_auto for a ts of the writer's first ts's
// shape: two real calendar instants (jrn_run_ts_real) auto-type alike — the page writer's rule
// (c.ts_dt) — so a real instant after a real first one that auto-typed asks the core nothing (its
// datetime check allocates: ~0.3 KB an audit emit on x86 once the entry writer hashes there,
// https://github.com/cx-home/cx-platform-connector/issues/55 P2 step 3)
fn jrn_run_ts_auto_as(ts string, c &JrnRunCanon) bool {
	if c.ts_auto {
		if _, _ := jrn_run_ts_real(ts) {
			if _, _ := jrn_run_ts_real(c.ts_t) {
				return true
			}
		}
	}
	return cx.cx_would_autotype(ts) == c.ts_auto
}

// jrn_run_ts_like — `ts` has `t`'s shape: the same bytes but digits, each from
// the safe set
fn jrn_run_ts_like(ts string, t string) bool {
	for i in 0 .. ts.len {
		a := ts[i]
		b := t[i]
		if a == b {
			if !jrn_run_ts_safe(a) {
				return false
			}
			continue
		}
		if !(a >= `0` && a <= `9` && b >= `0` && b <= `9`) {
			return false
		}
	}
	return true
}

// ── a page's entries in one pass (store#151 P4 jrn-entry-one-pass, ADDENDUM 6 F4) ──
// The page writer above hashes each entry's canonical text, then makes the
// chain hash a tagged hex string; the run's encoder then checks that string
// again, decodes its hex back to the raw digest, looks the actor and the
// authority up in its name table and parses the ts back to its number — a
// second encode of values the writer had in hand. jrn_run_page writes each
// entry ONCE: its canonical text into the writer's buffer (padded there and
// hashed in place, no copy), and its frame straight into the page's run record
// — the names a page shares and the ts bytes a page repeats written once, the
// raw digest taken from the hash state. The writer's own output is not checked
// again (the record's chain hash is its own SHA-256; the prev-hash after the
// page's first entry is the hash it just wrote); the page's first entry is
// still checked against the node lane (jrn_run_canon_start), and the decoder and
// the reader keep every check they make. The record's bytes are jrn_run_encode's
// and the hashes jrn_chain_hash's (journal_run_entry_151_test.v).

// JrnRunPage — a page's chain hashes and (file://) its frames as a NEW run
// record: header, then a frame an entry (JrnRunEnc's bytes)
struct JrnRunPage {
mut:
	hashes []string
	enc    JrnRunEnc
	frames bool // enc holds the page's record
}

// jrn_run_addr_ok — jrn_run_hash_ok's test, a word at a time
@[direct_array_access; inline]
fn jrn_run_addr_ok(h string, algo string) bool {
	if h.len != algo.len + 65 || h[algo.len] != `:` {
		return false
	}
	unsafe {
		if C.memcmp(h.str, algo.str, algo.len) != 0 {
			return false
		}
		mut p := h.str + algo.len + 1
		for _ in 0 .. 8 {
			mut w := u64(0)
			vmemcpy(&w, p, 8)
			// ASCII only, then each byte in '0'..'9' or 'a'..'f' (no carry
			// crosses a byte: every byte is < 0x80 and each sum < 0x100)
			if w & 0x8080808080808080 != 0 {
				return false
			}
			dig := (w + 0x5050505050505050) & ~(w + 0x4646464646464646)
			lat := (w + 0x1f1f1f1f1f1f1f1f) & ~(w + 0x1919191919191919)
			if (dig | lat) & 0x8080808080808080 != 0x8080808080808080 {
				return false
			}
			p += 8
		}
	}
	return true
}

// step — the entry's canonical text into buf (as hash writes it), padded and
// hashed in place: the state in st. `prev_mine`: prev_hash is the hash this
// writer made for the entry before (its form is known). false: the entry is
// not of the page's shape, or the step is not this machine's.
@[direct_array_access]
fn (mut c JrnRunCanon) step(seq int, ts string, ts_real bool, prev_hash string, prev_mine bool, payload_addr string, algo string, mut st [8]u32) bool {
	if !c.ok {
		return false
	}
	mut tsq := u8(2) // 2: the page's ts fragment
	if ts.len != c.ts_t.len {
		return false
	}
	if ts != c.ts_t {
		if c.ts_q == 1 {
			return false
		}
		// two real calendar instants of one length have one shape (the same
		// bytes but digits: jrn_run_ts_real reads the separators) and auto-type
		// alike (the reader's date-time: c.ts_dt); any other ts asks
		// jrn_run_ts_like and the emitter's rule
		if !(ts_real && c.ts_dt) && (!jrn_run_ts_like(ts, c.ts_t)
			|| cx.cx_would_autotype(ts) != c.ts_auto) {
			return false
		}
		tsq = c.ts_q
	}
	if (!prev_mine && !jrn_run_addr_ok(prev_hash, algo)) || !jrn_run_addr_ok(payload_addr, algo) {
		return false
	}
	need := 64 + c.fixed.len + ts.len + 8 + prev_hash.len + payload_addr.len + 128
	if c.buf.cap < need {
		c.buf = []u8{cap: need * 2}
	}
	unsafe {
		b := &u8(c.buf.data)
		mut n := 0
		pre := '[entry-canonical seq='
		vmemcpy(b, pre.str, pre.len)
		n = pre.len
		mut dg := [20]u8{}
		mut k := 20
		mut v := u64(if seq < 0 { -i64(seq) } else { i64(seq) })
		for {
			k--
			dg[k] = u8(`0` + v % 10)
			v /= 10
			if v == 0 {
				break
			}
		}
		if seq < 0 {
			k--
			dg[k] = `-`
		}
		vmemcpy(b + n, &dg[k], 20 - k)
		n += 20 - k
		vmemcpy(b + n, c.fixed.str, c.fixed.len)
		n += c.fixed.len
		if tsq == 2 {
			vmemcpy(b + n, c.ts_f.str, c.ts_f.len)
			n += c.ts_f.len
		} else {
			vmemcpy(b + n, c' ts=', 4)
			n += 4
			if tsq != 0 {
				b[n] = tsq
				n++
			}
			vmemcpy(b + n, ts.str, ts.len)
			n += ts.len
			if tsq != 0 {
				b[n] = tsq
				n++
			}
		}
		vmemcpy(b + n, c' prev-hash=', 11)
		n += 11
		vmemcpy(b + n, prev_hash.str, prev_hash.len)
		n += prev_hash.len
		vmemcpy(b + n, c' payload=', 9)
		n += 9
		vmemcpy(b + n, payload_addr.str, payload_addr.len)
		n += payload_addr.len
		b[n] = `]`
		b[n + 1] = `\n`
		n += 2
		tl := n
		c.tl = tl
		// SHA-256's padding, in place
		b[n] = 0x80
		n++
		z := (56 - n % 64 + 64) % 64
		vmemset(b + n, 0, z)
		n += z
		bits := u64(tl) << 3
		for sh := 56; sh >= 0; sh -= 8 {
			b[n] = u8(bits >> u64(sh))
			n++
		}
		c.buf.len = n
		st[0] = 0x6A09E667
		st[1] = 0xBB67AE85
		st[2] = 0x3C6EF372
		st[3] = 0xA54FF53A
		st[4] = 0x510E527F
		st[5] = 0x9B05688C
		st[6] = 0x1F83D9AB
		st[7] = 0x5BE0CD19
		if !jrn_sha256_blocks(&st[0], b, usize(n / 64)) {
			c.ok = false
			return false
		}
	}
	return true
}

// jrn_run_tag_of — the tagged hex address of a SHA-256 state (cx's default
// algo), written at `at` (al + 1 bytes; nil: a block of its own — each hash its
// own, so a kept entry keeps no other's)
@[direct_array_access; inline]
fn jrn_run_tag_of(st [8]u32, at &u8) string {
	tag := cx.cx_default_hash_algo
	al := tag.len + 1 + 64
	unsafe {
		p := if isnil(at) { &u8(malloc_noscan(isize(al + 1))) } else { at }
		vmemcpy(p, tag.str, tag.len)
		p[tag.len] = `:`
		mut j := tag.len + 1
		// a word's 8 digits by SWAR, no table: a table read after each byte
		// written to `p` (which may alias it) ran the 64 reads one after
		// another (https://github.com/cx-home/cx-platform-store/issues/197)
		for w in 0 .. 8 {
			v := jrn_run_hex8(st[w])
			p[j] = u8(v >> 56)
			p[j + 1] = u8(v >> 48)
			p[j + 2] = u8(v >> 40)
			p[j + 3] = u8(v >> 32)
			p[j + 4] = u8(v >> 24)
			p[j + 5] = u8(v >> 16)
			p[j + 6] = u8(v >> 8)
			p[j + 7] = u8(v)
			j += 8
		}
		p[al] = 0
		return p.vstring_with_len(al)
	}
}

// jrn_run_hex8 — the 8 lowercase hex digits of `x`, its most significant
// first in the answer's most significant byte: the nibbles spread one a byte,
// then '0' + n, and 'a' - '0' - 10 more where n > 9
@[inline]
fn jrn_run_hex8(x u32) u64 {
	mut v := u64(x)
	v = ((v & 0xffff0000) << 16) | (v & 0xffff)
	v = ((v & 0x0000ff000000ff00) << 8) | (v & 0x000000ff000000ff)
	v = ((v & 0x00f000f000f000f0) << 4) | (v & 0x000f000f000f000f)
	m := ((v + 0x0606060606060606) >> 4) & 0x0101010101010101
	return v + 0x3030303030303030 + m * 0x27
}

// jrn_run_state_of — the state words of a tagged SHA-256 address (its raw
// digest, big-endian words); false: not 64 hex digits
@[direct_array_access]
fn jrn_run_state_of(h string, algo string, mut st [8]u32) bool {
	if h.len != algo.len + 65 {
		return false
	}
	mut i := algo.len + 1
	for w in 0 .. 8 {
		mut x := u32(0)
		for _ in 0 .. 8 {
			c := h[i]
			d := if c >= `0` && c <= `9` {
				u32(c - `0`)
			} else if c >= `a` && c <= `f` {
				u32(c - `a` + 10)
			} else {
				return false
			}
			x = (x << 4) | d
			i++
		}
		st[w] = x
	}
	return true
}

// jrn_run_page — the page's chain hashes, each entry written once (above), and
// with `frames` its run record as a new run of the stream from items[0].seq on
// cur_hash. none: the page is not the writer's (not the default algo, an
// entry of another shape, a payload over the lane's bound, no ARMv8 step) —
// the caller takes the entry-by-entry path, which answers the same bytes.
@[direct_array_access]
fn jrn_run_page(algo string, tenant string, stream string, actor string, authority string, cur_hash string, items []JrnAllItem, pays []JrnRunPay, frames bool) ?JrnRunPage {
	if items.len == 0 || pays.len != items.len || g_jrn_run_exp & 16 != 0 {
		return none
	}
	mut cn := jrn_run_canon_start(algo, items[0].seq, tenant, stream, actor, authority,
		items[0].ts, cur_hash, pays[0].addr)
	if !cn.ok {
		return none
	}
	mut pg := JrnRunPage{
		hashes: []string{cap: items.len}
		frames: frames
	}
	mut size := 0
	if frames {
		for p in pays {
			if p.canon.len > jrn_run_payload_max {
				return none
			}
			size += p.canon.len + 48
		}
		pg.enc = jrn_run_enc_start(tenant, stream, algo, items[0].seq, cur_hash, size) or {
			return none
		}
		if pg.enc.dlen != 32 {
			return none
		}
	}
	// the names after the page's first frame: their indexes, one byte each
	mut nm := [2]u8{}
	// the ts bytes of the frame before, kept while the ts repeats
	mut tsb := [16]u8{}
	mut tsn := 0
	mut ts_prev := ''
	mut st := [8]u32{}
	mut prev := cur_hash
	if _, _ := jrn_run_ts_real(items[0].ts) {
		cn.ts_dt = cn.ts_auto
	}
	mut real := false
	for i, it in items {
		// the ts's number (the frame's bytes; kept while the ts repeats)
		if i == 0 || it.ts != ts_prev {
			tsn = 0
			real = false
			mut kind := u8(0)
			mut v := i64(0)
			if k, x := jrn_run_ts_real(it.ts) {
				kind, v, real, tsn = k, x, true, 1
			} else if k, x := jrn_run_ts_number(it.ts) {
				kind, v, tsn = k, x, 1
			}
			if tsn > 0 {
				// jrn_run_put_zz's bytes, on the stack
				tsb[0] = kind
				mut x := u64((v << 1) ^ (v >> 63))
				mut q := 1
				for x >= 0x80 {
					tsb[q] = u8(x & 0x7f) | 0x80
					x >>= 7
					q++
				}
				tsb[q] = u8(x)
				tsn = q + 1
			}
			ts_prev = it.ts
		}
		mut h := ''
		if cn.step(it.seq, it.ts, real, prev, i > 0, pays[i].addr, algo, mut st) {
			h = jrn_run_tag_of(st, unsafe { nil })
		} else {
			// an entry not of the page's shape (a genesis prev-hash, a ts of
			// another shape): the node lane's hash, as entry by entry
			h, _ = jrn_run_hash_entry(algo, it.seq, tenant, stream, actor, authority, it.ts,
				prev, pays[i].addr) or { return none }
			if !jrn_run_hash_ok(h, algo) || !jrn_run_state_of(h, algo, mut st) {
				return none
			}
		}
		pg.hashes << h
		prev = h
		if !frames {
			continue
		}
		pl := pays[i].canon
		mut e := &pg.enc
		if i == 0 {
			e.put_name(actor)
			e.put_name(authority)
			ai := e.name_at(actor) or { return none }
			ui := e.name_at(authority) or { return none }
			if ai > 127 || ui > 127 {
				return none
			}
			nm[0] = u8(ai)
			nm[1] = u8(ui)
		} else {
			e.buf << nm[0]
			e.buf << nm[1]
		}
		if tsn > 0 {
			unsafe { e.buf.push_many(&tsb[0], tsn) }
		} else {
			e.buf << jrn_run_ts_str
			jrn_run_put_str(mut e.buf, it.ts)
		}
		jrn_run_put_str(mut e.buf, pl)
		// the raw digest, from the state (big-endian words)
		mut raw := [32]u8{}
		for w in 0 .. 8 {
			x := st[w]
			raw[4 * w] = u8(x >> 24)
			raw[4 * w + 1] = u8(x >> 16)
			raw[4 * w + 2] = u8(x >> 8)
			raw[4 * w + 3] = u8(x)
		}
		unsafe { e.buf.push_many(&raw[0], 32) }
		e.count++
	}
	return pg
}

// jrn_run_staged_by — the encoder of a record just staged, its buffer let go: the staged
// record owns those bytes until the flush writes them (cx-platform-store#212)
fn jrn_run_staged_by(e JrnRunEnc) JrnRunEnc {
	return JrnRunEnc{
		...e
		buf: []u8{}
	}
}

// jrn_run_put_page_locked — the page's record as the stream's NEW staged run
// (what jrn_run_put_frame_locked's frames make when the first starts a run),
// the directory's lock held. 1: staged; 0: not taken (the stream's open run
// of this commit continues — the frames go on it one by one); -1: the stage
// refused.
fn jrn_run_put_page_locked(mut st JrnRunStream, mut msh MemStore, seq int, prev_hash string, mut pg JrnRunPage) int {
	if !pg.frames || msh.backend == 'mem' {
		return 0
	}
	mut last := if st.runs.len > 0 { st.runs.last() } else { unsafe { &JrnRunRef(nil) } }
	follows := last != unsafe { nil } && last.first_seq + last.count == seq && last.head == prev_hash
	mut be := msh.obj_pack
	if follows && last.staged >= 0 && last.gen == be.run_flushes() {
		return 0
	}
	log0 := be.run_log_base()
	idx := be.run_stage(pg.enc.buf) or { return -1 }
	msh.flush_dirty = true
	if st.runs.len == 0 && seq > 1 {
		be.run_mark_sealed() // what came before is sealed (cx-platform-store#212 P1)
	}
	st.enc = jrn_run_staged_by(pg.enc)
	st.runs << &JrnRunRef{
		first_seq: seq
		count:     pg.hashes.len
		head:      pg.hashes.last()
		staged:    idx
		gen:       be.run_flushes()
		log:       log0 + idx
	}
	return 1
}

// jrn_run_page_entries — the page's answered [entry] values, each
// jrn_run_entry_with's (byte-equal; journal_run_entry_151_test.v): the
// attributes a page shares built once and copied, the entry and its [event]
// wrapper laid out in ONE block of their own (cx.mk_element_packed_at)
fn jrn_run_page_entries(tenant string, stream string, actor string, authority string, cur_hash string, items []JrnAllItem, hashes []string, pays []JrnRunPay, events []cx.Node) []cx.Node {
	tpl := jrn_run_entry_with(1, tenant, stream, actor, authority, '', '', '', '', cx.mk_null()).element().attrs.clone()
	// tpl: seq, tenant, [stream], actor, authority, ts, prev-hash, payload, hash
	k := tpl.len - 4
	mut out := []cx.Node{cap: items.len}
	mut one := []cx.Node{len: 1}
	no_attrs := []cx.Attribute{}
	// an entry, its [event] and its attribute list laid out together (https://github.com/
	// cx-home/cx-platform-store/issues/197 S2), several entries carved from one block of at
	// most 8 KB: one allocation for ~10 entries, and a caller that keeps one answered entry
	// keeps at most its block
	eb := cx.element_packed_bytes(1)
	asz := tpl.len * int(sizeof(cx.Attribute))
	per := 2 * eb + ((asz + 7) & ~7)
	per_blk := if per >= 8192 { 1 } else { 8192 / per }
	mut blk := unsafe { &u8(nil) }
	mut off := 0
	mut left := 0
	mut prev := cur_hash
	for i, it in items {
		if left == 0 {
			c := if items.len - i < per_blk { items.len - i } else { per_blk }
			blk = unsafe { &u8(vcalloc(c * per)) }
			off = 0
			left = c
		}
		ap := unsafe { blk + off + 2 * eb }
		unsafe { vmemcpy(ap, tpl.data, asz) }
		mut a := unsafe { tpl }
		mut h := unsafe { &array(&a) }
		h.data = ap
		h.offset = 0
		h.len = tpl.len
		h.cap = tpl.len
		h.flags.clear(.managed)
		h.flags.clear(.noslices)
		h.flags.clear(.noscan_data)
		h.flags.clear(.nogrow)
		h.flags.clear(.is_slice)
		h.flags.set(.nofree)
		a[0] = jrn_seq_attr(it.seq)
		a[k].value = cx.sv_of(it.ts)
		a[k + 1].value = cx.sv_of(prev)
		a[k + 2].value = cx.sv_of(pays[i].addr)
		a[k + 3].value = cx.sv_of(hashes[i])
		one[0] = events[i]
		one[0] = cx.mk_element_packed_at(blk, off + eb, 'event', no_attrs, one)
		out << cx.mk_element_packed_at(blk, off, 'entry', a, one)
		prev = hashes[i]
		off += per
		left--
	}
	return out
}

// jrn_run_entry_with — the [entry] the classic append answers (jrn_build_entry's
// attributes, in its order) with its [event] item, one attribute list and one
// element
fn jrn_run_entry_with(seq int, tenant string, stream string, actor string, authority string, ts string, prev_hash string, hash string, payload_addr string, event cx.Node) cx.Node {
	def := jrn_is_default(stream)
	mut attrs := []cx.Attribute{cap: if def { 8 } else { 9 }}
	attrs << jrn_seq_attr(seq)
	attrs << cx.Attribute{
		name:  'tenant'
		value: cx.sv_of(tenant)
	}
	if !def {
		attrs << cx.Attribute{
			name:  'stream'
			value: cx.sv_of(stream)
		}
	}
	attrs << cx.Attribute{
		name:  'actor'
		value: cx.sv_of(actor)
	}
	attrs << cx.Attribute{
		name:  'authority'
		value: cx.sv_of(authority)
	}
	attrs << cx.Attribute{
		name:  'ts'
		value: cx.sv_of(ts)
	}
	attrs << cx.Attribute{
		name:  'prev-hash'
		value: cx.sv_of(prev_hash)
	}
	attrs << cx.Attribute{
		name:  'payload'
		value: cx.sv_of(payload_addr)
	}
	attrs << cx.Attribute{
		name:  'hash'
		value: cx.sv_of(hash)
	}
	return cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
		items: [cx.mk_element(cx.Element{
			name:  'event'
			items: [event]
		})]
	})
}

// JrnRunAns — the lane's append: the payload address, chain hash and entry the
// classic append would have built, and the head alias's target as it stands
pub struct JrnRunAns {
pub:
	payload_addr string
	hash         string
	entry        cx.Node
	dhash        string
	err          ?cx.Node // the frame was staged and the head document failed
}

// jrn_run_append — the append's frame, under the append's hold: the payload's
// canonical bytes and the chain hash are a frame of the stream's run (no
// payload document, no entry document, no entry alias), the head alias names a
// [journal-head seq hash] document. `spec` is the append's speculation
// (jrn_run_spec), used when it read the same head and ts. none: the lane does
// not take this append (the caller takes the classic form; nothing was staged).
fn jrn_run_append(j &Journal, mut msh MemStore, stream string, seq int, actor string, authority string, ts string, prev_hash string, event cx.Node, spec JrnSpec, privileged bool) ?JrnRunAns {
	hit := spec.run && spec.seq == seq && spec.prev_hash == prev_hash && spec.ts == ts
	mut canon := spec.run_canon
	mut addr := spec.payload_addr
	mut hash := spec.hash
	mut entry := spec.entry
	if !hit {
		canon, addr = jrn_run_payload(event)?
		hash, entry = jrn_run_hash_entry_at(j.hash_algo, seq, j.tenant,
			stream, actor, authority,
			ts, prev_hash, addr)?
	}
	if !jrn_run_hash_ok(hash, j.hash_algo) {
		return none
	}
	kn := jrn_run_kept_node(msh, event, privileged)
	frame := JrnRunFrame{
		actor:     actor
		authority: authority
		ts:        ts
		payload:   canon
		hash:      hash
		node:      kn
		digest:    jrn_run_digest_of(addr)
		text:      if isnil(kn) && privileged && msh.backend == 'mem' {
			if jrn_run_dt_moves(event) { render_canonical(event) } else { canon }
		} else {
			''
		}
	}
	mut dir := jrn_run_dir(j.store_id, true)
	dir.mu.lock()
	mut st := jrn_run_stream_locked(mut dir, msh, j.tenant, stream)
	if !jrn_run_put_frame_locked(mut st, j, mut msh, stream, seq, prev_hash, frame, 1) {
		dir.mu.unlock()
		return none
	}
	dir.mu.unlock()
	// a laned commit writes no head document, head alias or lineage act
	// (design-store151b 10:13: the stream's head is its run directory's; the
	// seal writes one a run, P5): `dhash` is the head alias's target as it
	// stands, the key the handle's seen cache keeps (jrn_refresh_head_in reads
	// no document while the alias does not move)
	return JrnRunAns{
		payload_addr: addr
		hash:         hash
		entry:        entry
		dhash:        jrn_run_alias_now(msh, j.tenant, stream)
	}
}

// jrn_run_kept_node — the event a mem:// frame keeps beside its canonical bytes, which the
// laned read answers from with no parse (jrun_payload_node_raw). A privileged append's
// (audit:emit's record, the erase command's) keeps it only when its rendering does not read
// back as itself (outside jrn_run_exact's class): an exact record is read from its bytes as
// file:// reads it (parse_data_node of the payload, the classic answer), and audit's reads
// keep what they materialize in their own capped cache (audit_kept_of). Every other append
// keeps its node: the laned mem:// read stays the parse-free one (journal_run_read_151's
// resolve gate: a parse there allocated 5,453 B an entry against 1,874)
// (https://github.com/cx-home/cx-platform-connector/issues/55 P2: the connector's kept audit
// row held ~2.45 KB live a record on mem://, most of it this node).
fn jrn_run_kept_node(msh &MemStore, event cx.Node, privileged bool) &cx.Node {
	if msh.backend != 'mem' || (privileged && jrn_run_exact(event)) {
		return &cx.Node(unsafe { nil })
	}
	return jrn_run_node_box(event)
}

// jrn_run_dt_moves — an event with a string the strict-canonical text writes otherwise than its
// rendering: an instant or time string (it auto-types) whose fraction ends in zero, or any other
// shape of one than `YYYY-MM-DD`, `HH:MM:SS[.f]` and `YYYY-MM-DDTHH:MM:SS[.f]Z` (an offset is
// moved to Z). The payload of such a privileged event (audit:emit's `at='….120Z'`) does not read
// back as the classic read answers it, so its frame keeps the rendering (journal_append_cost_55's
// bytes test, auditp: `at='…:00.000Z'` read back as `at='…:00Z'`).
fn jrn_run_dt_moves(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	for a in e.attrs {
		if a.value.is_string() && !a.has_dtype && jrn_run_str_moves(cx.scalar_value_str_public(a.value)) {
			return true
		}
	}
	for it in e.items {
		match it.kind() {
			.text_node {
				if jrn_run_str_moves(it.text_node().value) {
					return true
				}
			}
			.scalar_node {
				if it.scalar_kind() == .string_type && jrn_run_str_moves(it.string_value()) {
					return true
				}
			}
			else {
				if jrn_run_dt_moves(it) {
					return true
				}
			}
		}
	}
	return false
}

fn jrn_run_str_moves(s string) bool {
	if s.len < 8 {
		return false
	}
	date := s.len >= 10 && s[4] == `-` && s[7] == `-`
	tm := s[2] == `:` && s[5] == `:`
	if !date && !tm {
		return false
	}
	if !cx.cx_would_autotype(s) {
		return false
	}
	if (date && s.len == 10) || (tm && s.len == 8) {
		return false
	}
	if date && !(s.len >= 20 && s[10] == `T` && s[s.len - 1] == `Z`) {
		return true
	}
	fs := if date { 19 } else { 8 }
	fe := if date { s.len - 1 } else { s.len }
	if fe == fs {
		return false
	}
	if s[fs] != `.` || fe - fs < 2 {
		return true
	}
	for i in fs + 1 .. fe {
		if s[i] < `0` || s[i] > `9` {
			return true
		}
	}
	return s[fe - 1] == `0`
}

// jrn_run_seen_put — the handle's seen cache after a laned commit: only under a head alias that
// is there (jrn_refresh_head_in asks the cache for no other, and a stream that has only laned
// commits has none: its put was two strings an append, cx-platform-store#213)
fn jrn_run_seen_put(mut j Journal, stream string, dhash string, hash string) {
	if dhash != '' {
		if c1_on() {
			// cx-platform-store#213 C1: the pair kept on the stream, no string joined
			jrn_keys_seen_set(mut j, stream, dhash, hash)
			return
		}
		c1_join()
		jrn_seen_put(mut j, jrn_head_alias_s(j.tenant, stream), dhash + '|' + hash)
	}
}

// jrn_run_alias_now — the stream's head alias target as it stands ('' none): a
// laned commit leaves it where it was
fn jrn_run_alias_now(msh &MemStore, tenant string, stream string) string {
	// (the name in a buffer of this frame: an append asks it, cx-platform-store#213)
	mut ab := [224]u8{}
	return store_alias(msh, jrn_head_alias_in(mut ab, tenant, stream)) or { '' }
}

// jrn_run_stream_locked — the stream's entry in the store's directory (made
// at its first frame); the directory's lock is held
fn jrn_run_stream_locked(mut dir JrnRunDir, msh &MemStore, tenant string, stream string) &JrnRunStream {
	// cx-platform-store#213 C1: the lookup's key in a buffer of this frame (a frame of every
	// laned append asks it); the map's own key is joined only for the stream's first frame
	mut kb := [192]u8{}
	look := if c1_on() { jrn_run_key_in(mut kb, tenant, stream) } else { jrn_run_key(tenant, stream) }
	if s := dir.streams[look] {
		return s
	}
	s := &JrnRunStream{
		alias_at:    jrn_run_alias_now(msh, tenant, stream)
		alias_known: true
	}
	dir.streams[jrn_run_key(tenant, stream)] = s
	return s
}

// jrn_run_put_frame_locked — one frame (entry `seq`, chained on `prev_hash`)
// into the stream's runs, the directory's lock held: on mem:// onto the end of
// the run it continues, else a new run; on file:// onto the commit's open staged
// run record (run_extend), else a new staged record (run_stage). false: nothing
// was staged (an encode or a stage refused).
fn jrn_run_put_frame_locked(mut st JrnRunStream, j &Journal, mut msh MemStore, stream string, seq int, prev_hash string, frame JrnRunFrame, want int) bool {
	mut last := if st.runs.len > 0 { st.runs.last() } else { unsafe { &JrnRunRef(nil) } }
	follows := last != unsafe { nil } && last.first_seq + last.count == seq && last.head == prev_hash
	if msh.backend == 'mem' {
		if follows && last.run != unsafe { nil } && last.count < jrn_run_frames_max {
			// one run a contiguous span: the frames go on its end (a batch's
			// `want` frames sized once, not by doublings)
			if want > 1 && last.run.frames.len == last.run.frames.cap {
				mut nf := []JrnRunFrame{cap: jrn_run_frames_cap(last.run.frames.len + want)}
				nf << last.run.frames
				unsafe {
					last.run.frames = nf
				}
			}
			// connector#55 P2: a frame whose actor or authority is its run's last frame's
			// shares that string (a stream's appends repeat them; each was a copy a frame)
			mut fk := frame
			if last.run.frames.len > 0 {
				pf := last.run.frames.last()
				if pf.actor == fk.actor {
					fk = JrnRunFrame{
						...fk
						actor: pf.actor
					}
				}
				if pf.authority == fk.authority {
					fk = JrnRunFrame{
						...fk
						authority: pf.authority
					}
				}
			}
			unsafe { last.run.frames << fk }
			last.count++
			last.head = frame.hash
		} else {
			mut fr := []JrnRunFrame{cap: jrn_run_frames_cap(want)}
			fr << frame
			st.runs << &JrnRunRef{
				first_seq: seq
				count:     1
				head:      frame.hash
				run:       &JrnRun{
					tenant:    j.tenant
					stream:    stream
					algo:      j.hash_algo
					first_seq: seq
					prev_hash: prev_hash
					frames:    fr
				}
			}
		}
		return true
	}
	mut be := msh.obj_pack
	gen := be.run_flushes()
	if follows && last.staged >= 0 && last.gen == gen {
		// the commit's open run: the frame's bytes go on its record — the encoder takes
		// the record's body, adds to it and hands it back (run_put: no copy), sized once
		// for the batch's frames still to come
		st.enc.buf = be.run_staged(last.staged)
		defer {
			st.enc.buf = []u8{}
		}
		need := want * (frame.payload.len + 96)
		if want > 1 && st.enc.buf.cap - st.enc.buf.len < need {
			unsafe { st.enc.buf.grow_cap(need) }
		}
		st.enc.add(frame.actor, frame.authority, frame.ts, frame.payload, frame.hash) or {
			return false
		}
		be.run_put(last.staged, st.enc.buf)
		last.count++
		last.head = frame.hash
		last.run = unsafe { nil }
		// the staged record is the laned commit's write: the commit flushes it
		msh.flush_dirty = true
		return true
	}
	// the record's encoder, sized once for the batch's `want` frames; its
	// buffer is the staged body (run_stage / run_put share it, no copy)
	// (its buffer a body the log has written, kept by the backend: cx-platform-store#213 C2;
	// g_jrn_run_exp bit 32: a new one, as before)
	kb := if g_jrn_run_exp & 32 == 0 { be } else { unsafe { &cxstore.PackObjectBackend(nil) } }
	mut enc := jrn_run_enc_start_in(kb, j.tenant, stream, j.hash_algo, seq, prev_hash,
		want * (frame.payload.len + 96)) or { return false }
	enc.add(frame.actor, frame.authority, frame.ts, frame.payload, frame.hash) or { return false }
	// the run's log index: run_stage answers its place among the staged runs,
	// which follow the log's published ones (run_count also counts a deferred
	// append's runs, which are staged)
	log0 := be.run_log_base()
	idx := be.run_stage(enc.buf) or { return false }
	// a laned commit writes no document (no head doc, entry doc or alias:
	// design-store151b 10:13), so its staged run record is its only write — it
	// must mark the store dirty, or store_flush_release skips the commit's
	// flush and the record waits in run_pending (the close drops it)
	msh.flush_dirty = true
	if st.runs.len == 0 && seq > 1 {
		be.run_mark_sealed() // what came before is sealed (cx-platform-store#212 P1)
	}
	st.enc = jrn_run_staged_by(enc)
	st.runs << &JrnRunRef{
		first_seq: seq
		count:     1
		head:      frame.hash
		staged:    idx
		gen:       be.run_flushes()
		log:       log0 + idx
	}
	return true
}

// jrn_run_spec — the lane's speculation, off the op-lock (from jrn_spec_rest,
// whose lineage reads `base` carries): the payload's canonical bytes and
// address, the chain hash, the entry and the head document's prep. A payload
// the lane cannot hold answers `base` (no speculation: the locked path computes)
fn jrn_run_spec(j &Journal, mut ms MemStore, seq int, prev_hash string, stream string, event cx.Node, actor string, authority string, opts cx.Node, rp JrnRunPre, base JrnSpec) JrnSpec {
	// connector#55 P2: the funnel's payload when it made one (the same pure function of the
	// same event), else made here
	canon, addr := if rp.ok { rp.canon, rp.addr } else { jrn_run_payload(event) or {
			return base
		} }
	ts := jrn_ts_for(opts, seq)
	hash, entry := jrn_run_hash_entry_at(j.hash_algo, seq, j.tenant,
		stream, actor, authority,
		ts, prev_hash, addr) or { return base }
	return JrnSpec{
		...base
		run:          true
		seq:          seq
		prev_hash:    prev_hash
		ts:           ts
		payload_addr: addr
		hash:         hash
		run_canon:    canon
		entry:        entry
	}
}

// ── lookups (the readers' resolvers, P4, read through these) ───────────────

// JrnRunNeed — what a read under the directory's lock alone could not do: `store`, it has to
// read an object, which takes the store's lock first (cx-platform-store#210)
struct JrnRunNeed {
mut:
	store bool
}

// jrn_run_store_held — this thread holds the store's lock, or the store has none
@[inline]
fn jrn_run_store_held(msh &MemStore) bool {
	return msh.op_lock == unsafe { nil }
		|| (msh.lock_owner == cap_thread_id() && msh.lock_depth > 0)
}

// jrn_run_ref_frames — a run's frames (file://: decoded from its record, staged
// or logged, and kept)
//
// LOCK ORDER (cx-platform-store#210): the store's lock, then the directory's — an appender
// holds the store's when it takes the directory's. A sealed run's object is read under the
// store's lock, so a caller that holds the directory's alone is answered none with `need` set:
// it lets the directory's lock go, takes both in order and asks again.
fn jrn_run_ref_frames(mut dir JrnRunDir, msh &MemStore, mut r JrnRunRef, mut need JrnRunNeed) ?&JrnRun {
	if r.run != unsafe { nil } {
		return r.run
	}
	if msh.obj_pack == unsafe { nil } {
		return none
	}
	if r.sealed != '' {
		if !jrn_run_store_held(msh) {
			need.store = true
			return none
		}
		// (P6: a sealed run's frames are held as a log record's are — at
		// most jrn_run_lru_max of them, read again on need)
		run := jrun_sealed_read_n(msh, r.sealed, r.count) or { return none }
		// cx-platform-store#176 S1: a run object that is not the run its row names (another
		// first seq, another frame count) is not read — the frames are absent, as a missing
		// entry's are (verify: seq-gap), never indexed past their end
		if run.first_seq != r.first_seq || run.frames.len != r.count {
			return none
		}
		r.run = &run
	} else {
		be := msh.obj_pack
		body := if r.staged >= 0 && r.gen == be.run_flushes() {
			be.run_staged(r.staged).clone()
		} else {
			be.run_blob(r.log) or { return none }
		}
		// the body is a fresh read (a clone of the staged record, or the log's pread): the
		// run's frames keep their payloads in it (cx-platform-store#189)
		run := jrn_run_decode_owned(body, r.count) or { return none }
		r.run = &run
	}
	// the decoded runs a read holds: at most jrn_run_lru_max, the oldest let go
	for dir.lru.len >= jrn_run_lru_max {
		mut old := dir.lru[0]
		dir.lru.delete(0)
		// (a file:// ref's frames are its record's or its run object's:
		// never the only copy)
		old.run = unsafe { nil }
	}
	dir.lru << r
	return r.run
}

// jrn_run_frame1 — entry `seq` when the directory holds it as a one-frame log record not
// decoded for a read: its frame read from the record alone (cx-platform-store#189, DESIGN
// design-store151v 08:57). A journal of 1,200 appends is 1,200 such records, and a whole run
// decode a read — a JrnRun, its frames array and names, the run cache — was 960 B an entry.
// none for any other case: the caller reads through jrn_run_find.
fn jrn_run_frame1(store_id int, tenant string, stream string, seq int) ?JrunFrame {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return none
	}
	msh := store_lookup(store_id) or { return none }
	if msh.backend == 'mem' || msh.obj_pack == unsafe { nil } {
		return none
	}
	be := msh.obj_pack
	mut kb := [192]u8{}
	key := jrn_run_key_in(mut kb, tenant, stream)
	dir.mu.lock()
	defer {
		dir.mu.unlock()
	}
	st := dir.streams[key] or { return none }
	r := jrn_run_at(st.runs, seq) or { return none }
	// a staged record can still take frames, and a decoded run is read as it is
	if r.count != 1 || r.first_seq != seq || r.sealed != '' || r.log < 0
		|| r.run != unsafe { nil } || (r.staged >= 0 && r.gen == be.run_flushes()) {
		return none
	}
	if dir.f1_ref == r && dir.f1_log == r.log {
		return dir.f1
	}
	body := be.run_blob(r.log) or { return none }
	f := jrn_run_frame1_decode(body, tenant, stream) or { return none }
	if f.seq != seq {
		return none
	}
	// (a frame whose payload is erased is not kept: the directory holds no erased payload)
	if f.payload_addr !in dir.erased {
		dir.f1_ref = r
		dir.f1_log = r.log
		dir.f1 = f
	}
	return f
}

// f1_let_go — the frame jrn_run_frame1 read last is let go, where the decoded runs are (an
// erase, a seal taking the log's records)
fn (mut dir JrnRunDir) f1_let_go() {
	dir.f1_ref = unsafe { nil }
	dir.f1_log = -1
	dir.f1 = JrunFrame{}
}

// jrn_run_frame1_decode — the frame of a one-frame run record `b`, read as jrn_run_decode_in
// reads it, with no JrnRun, frames array or names: the record's tenant and stream are checked
// against the caller's and its algo is the constant it names; the payload is read where it
// lies in `b`, a fresh read the frame may keep (as jrn_run_decode_owned's). An error for a
// record of more than one frame, or of another stream.
fn jrn_run_frame1_decode(b []u8, tenant string, stream string) !JrunFrame {
	mut rd := JrnRunReader{
		b: b
	}
	ver := rd.u8_()!
	if ver != jrn_run_version && ver != jrn_run_version_erased {
		return error('journal run: version ${ver} is not ${jrn_run_version}')
	}
	if !rd.text_is(tenant)! || !rd.text_is(stream)! {
		return error('journal run: a record of another stream')
	}
	algo := rd.algo()!
	dlen := jrn_run_digest_len(algo)
	if dlen == 0 {
		return error('journal run: hash algo `${algo}` has no frame form')
	}
	first_seq := rd.int_('first seq')!
	if first_seq < 1 {
		return error('journal run: first seq ${first_seq} is below 1')
	}
	pk := rd.u8_()!
	prev := match pk {
		jrn_run_prev_genesis { jrn_genesis_prev }
		jrn_run_prev_digest { jrn_run_tag(algo, rd.bytes(dlen)!) }
		jrn_run_prev_str { rd.text()! }
		else { return error('journal run: prev-hash kind ${pk}') }
	}
	if rd.int_('name index')! != 0 {
		return error('journal run: a first frame names no new actor')
	}
	actor := rd.text()!
	ai := rd.int_('name index')!
	authority := match ai {
		0 { actor }
		1 { rd.text()! }
		else { return error('journal run: name index ${ai} past the run names') }
	}
	tk := rd.u8_()!
	ts := match tk {
		jrn_run_ts_secs, jrn_run_ts_ms {
			u := rd.uv()!
			jrn_run_ts_render(tk, i64(u >> 1) ^ -i64(u & 1))
		}
		jrn_run_ts_str {
			rd.text()!
		}
		else {
			return error('journal run: ts kind ${tk}')
		}
	}
	plen := rd.int_('string length')!
	mut payload := ''
	mut erased := ''
	if plen == jrn_run_payload_erased && ver == jrn_run_version_erased {
		form := rd.u8_()!
		if form != jrn_run_erased_sha256 {
			return error('journal run: erased payload form ${form}')
		}
		erased = jrn_run_tag('sha2-256', rd.bytes(32)!)
	} else {
		if plen > jrn_run_payload_max {
			return error('journal run: a payload of ${plen} bytes is over the lane bound')
		}
		pb := rd.bytes(plen)!
		payload = if plen > 0 { unsafe { tos(pb.data, plen) } } else { '' }
	}
	hash := jrn_run_tag(algo, rd.bytes(dlen)!)
	if rd.at != b.len {
		return error('journal run: a record of more than one frame')
	}
	if ver == jrn_run_version_erased && erased == '' {
		return error('journal run: version ${ver} with no erased frame')
	}
	return JrunFrame{
		seq:          first_seq
		tenant:       tenant
		stream:       stream
		actor:        actor
		authority:    authority
		ts:           ts
		prev_hash:    prev
		hash:         hash
		payload_addr: if erased != '' { erased } else { jrun_payload_addr(payload) }
		payload:      payload
		gone:         erased != ''
	}
}

// text_is — the next text field is `s` (read, not copied)
fn (mut rd JrnRunReader) text_is(s string) !bool {
	n := rd.int_('string length')!
	b := rd.bytes(n)!
	return n == s.len && (n == 0 || unsafe { vmemcmp(b.data, s.str, n) } == 0)
}

// algo — the next text field as a hash algo: the constant of a known one (no copy a read)
fn (mut rd JrnRunReader) algo() !string {
	n := rd.int_('string length')!
	b := rd.bytes(n)!
	for a in ['sha2-256', 'blake3', 'sha2-384', 'sha2-512'] {
		if n == a.len && unsafe { vmemcmp(b.data, a.str, n) } == 0 {
			return a
		}
	}
	return b.bytestr()
}

// jrn_run_find — entry `seq` of the stream as a one-frame run (its index, 0):
// from the directory's runs, else (P6) from the stream's run list — a sealed
// stream the directory does not hold, or a seq before the runs it holds
pub fn jrn_run_find(store_id int, tenant string, stream string, seq int) ?(&JrnRun, int) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return none
	}
	mut msh := store_lookup(store_id) or { return none }
	mut need := JrnRunNeed{}
	dir.mu.lock()
	if v, i := jrn_run_find_held(mut dir, mut msh, tenant, stream, seq, mut need) {
		dir.mu.unlock()
		return v, i
	}
	dir.mu.unlock()
	if !need.store {
		return none
	}
	// an object or the list alias is to be read: the store's lock, then the directory's
	// (cx-platform-store#210), and the read from its start — what the directory held may
	// have changed between
	store_lock_enter(mut msh)
	dir.mu.lock()
	defer {
		dir.mu.unlock()
		store_lock_exit(mut msh)
	}
	need.store = false
	return jrn_run_find_held(mut dir, mut msh, tenant, stream, seq, mut need)
}

// jrn_run_find_held — jrn_run_find under the directory's lock. none with `need.store` set: it
// has to read the store and this thread does not hold the store's lock
fn jrn_run_find_held(mut dir JrnRunDir, mut msh MemStore, tenant string, stream string, seq int, mut need JrnRunNeed) ?(&JrnRun, int) {
	mut kb := [192]u8{}
	skey := jrn_run_key_in(mut kb, tenant, stream)
	if st := dir.streams[skey] {
		if r := jrn_run_at(st.runs, seq) {
			mut rr := r
			return jrn_run_view(mut dir, msh, mut rr, seq, mut need)
		}
		if st.listed {
			return none
		}
	}
	if dir.lkey != '' && dir.ltenant == tenant && dir.lstream == stream {
		if !jrn_run_list_chunk(mut dir, msh, seq, mut need) {
			return none
		}
		if v, i := jrn_run_list_view(mut dir, msh, seq, mut need) {
			return v, i
		}
		if need.store {
			return none
		}
	}
	// (a store that keeps no runs has no lists: a classic read pays no list
	// alias lookup — leanapp 2037's alias read read 250 B with it, bar 160)
	if msh.backend == 'mem' || msh.obj_pack == unsafe { nil } || !msh.obj_pack.runs_ok() {
		return none
	}
	if !jrn_run_store_held(msh) {
		need.store = true
		return none
	}
	key := jrun_list_key(mut msh, tenant, stream)
	if key == '' {
		return none
	}
	if dir.lkey != key {
		// cx-platform-store#224 S1: the spine, then the one chunk that holds seq
		lst := jrun_list_open(msh, key) or { return none }
		dir.lkey = key
		dir.lchunk = ''
		dir.lspine = lst.spine
		dir.lrows = lst.flat
	}
	dir.ltenant = tenant
	dir.lstream = stream
	if !jrn_run_list_chunk(mut dir, msh, seq, mut need) {
		return none
	}
	return jrn_run_list_view(mut dir, msh, seq, mut need)
}

// jrn_run_list_chunk — the cached list's chunk that holds `seq` in `lrows` (a list with a
// spine; its lock held). false: it is to be read and this thread does not hold the store's
// lock (`need.store` set), or it cannot be read
fn jrn_run_list_chunk(mut dir JrnRunDir, msh &MemStore, seq int, mut need JrnRunNeed) bool {
	if dir.lspine.len == 0 {
		return true
	}
	at := jrun_spine_at(dir.lspine, seq)
	if at < 0 || dir.lspine[at].key == dir.lchunk {
		return true
	}
	if !jrn_run_store_held(msh) {
		need.store = true
		return false
	}
	dir.lrows = jrun_chunk_rows(msh, dir.lspine[at].key) or { return false }
	dir.lchunk = dir.lspine[at].key
	return true
}

// jrn_run_frames_from — the frames the store's run directory holds for seqs
// lo..hi of the stream, consecutive from lo (copies taken under the directory's
// lock, as jrn_run_view's); it stops at the first seq no held run covers, so a
// caller compares the answer's length with the span it asked for.
// cx-platform-store#161: a reader of the whole stream (the audit window) reads
// each run once, not one lookup, one view and one entry a seq. `cuts` receives
// the index in the answer where each run's frames begin (DESIGN-161 S1: the
// audit window keeps a run's decoded records together and drops them whole).
pub fn jrn_run_frames_from(store_id int, tenant string, stream string, lo int, hi int, mut cuts []int) []JrnRunFrame {
	if hi < lo || lo < 1 {
		return []JrnRunFrame{}
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return []JrnRunFrame{}
	}
	mut msh := store_lookup(store_id) or { return []JrnRunFrame{} }
	mut need := JrnRunNeed{}
	cuts0 := cuts.len
	dir.mu.lock()
	out := jrn_run_frames_held(mut dir, msh, tenant, stream, lo, hi, mut cuts, mut need)
	dir.mu.unlock()
	if !need.store {
		return out
	}
	// a run's object is to be read: the store's lock, then the directory's
	// (cx-platform-store#210), and the whole span again, so the answer is of one moment
	store_lock_enter(mut msh)
	dir.mu.lock()
	defer {
		dir.mu.unlock()
		store_lock_exit(mut msh)
	}
	need.store = false
	cuts.trim(cuts0)
	return jrn_run_frames_held(mut dir, msh, tenant, stream, lo, hi, mut cuts, mut need)
}

// jrn_run_frames_held — jrn_run_frames_from under the directory's lock. `need.store` set: a
// run of the span is read from its object and this thread does not hold the store's lock
fn jrn_run_frames_held(mut dir JrnRunDir, msh &MemStore, tenant string, stream string, lo int, hi int, mut cuts []int, mut need JrnRunNeed) []JrnRunFrame {
	st := dir.streams[jrn_run_key(tenant, stream)] or { return []JrnRunFrame{} }
	if !jrn_run_store_held(msh) {
		// asked before a frame is copied: the second pass copies them all
		for r in st.runs {
			if r.sealed != '' && r.run == unsafe { nil } && r.first_seq <= hi
				&& r.first_seq + r.count > lo {
				need.store = true
				return []JrnRunFrame{}
			}
		}
	}
	mut out := []JrnRunFrame{cap: hi - lo + 1}
	mut seq := lo
	for seq <= hi {
		r := jrn_run_at(st.runs, seq) or { break }
		mut rr := r
		run := jrn_run_ref_frames(mut dir, msh, mut rr, mut need) or { break }
		i0 := seq - rr.first_seq
		cuts << out.len
		mut i := i0
		for i < run.frames.len && i < rr.count && seq <= hi {
			out << run.frames[i]
			i++
			seq++
		}
		if i == i0 {
			cuts.delete_last()
			break
		}
	}
	return out
}

// jrn_run_list_view — entry `seq` from the directory's cached list (its
// lock held; none: the list does not hold it)
fn jrn_run_list_view(mut dir JrnRunDir, msh &MemStore, seq int, mut need JrnRunNeed) ?(&JrnRun, int) {
	mut lo := 0
	mut hi := dir.lrows.len
	for lo < hi {
		mid := (lo + hi) / 2
		if dir.lrows[mid].first_seq <= seq {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return none
	}
	c := dir.lrows[lo - 1]
	if seq >= c.first_seq + c.count {
		return none
	}
	// a ref of its own (the LRU holds it while its frames are decoded)
	for l in dir.lru {
		if l.sealed == c.key && l.run != unsafe { nil } {
			mut lr := l
			return jrn_run_view(mut dir, msh, mut lr, seq, mut need)
		}
	}
	mut r := &JrnRunRef{
		first_seq: c.first_seq
		count:     c.count
		head:      c.head
		sealed:    c.key
	}
	return jrn_run_view(mut dir, msh, mut r, seq, mut need)
}

// jrn_run_at — the run of `runs` (seq order) that holds `seq`
fn jrn_run_at(runs []&JrnRunRef, seq int) ?&JrnRunRef {
	// the last run whose first seq is <= seq
	mut lo := 0
	mut hi := runs.len
	for lo < hi {
		mid := (lo + hi) / 2
		if runs[mid].first_seq <= seq {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo == 0 {
		return none
	}
	r := runs[lo - 1]
	if seq >= r.first_seq + r.count {
		return none
	}
	return r
}

// jrn_run_view — entry `seq` of run `r` as a one-frame run, the directory's
// lock held: a copy, as an append may grow the run's frames (and move them)
// once the lock is let go
fn jrn_run_view(mut dir JrnRunDir, msh &MemStore, mut r JrnRunRef, seq int, mut need JrnRunNeed) ?(&JrnRun, int) {
	run := jrn_run_ref_frames(mut dir, msh, mut r, mut need)?
	i := seq - r.first_seq
	if i < 0 || i >= run.frames.len {
		return none
	}
	if msh.backend != 'mem' {
		// cx-platform-store#189: a file:// run decoded for a read is never changed after
		// (an append to its record drops it, and the next read decodes the record
		// again): the reader takes it as it is, frame `i` of it — no copy of the
		// frame a read
		return run, i
	}
	return &JrnRun{
		tenant:    run.tenant
		stream:    run.stream
		algo:      run.algo
		first_seq: seq
		prev_hash: run.prev_at(i)
		frames:    [run.frames[i]]
	}, 0
}

// jrn_run_entry_at — entry `seq` of a laned stream, as the classic form stores it
pub fn jrn_run_entry_at(store_id int, tenant string, stream string, seq int) ?cx.Node {
	run, i := jrn_run_find(store_id, tenant, stream, seq)?
	return jrn_run_entry(run, i)
}

// jrn_run_payload_at — the payload text of entry `seq` and its address
pub fn jrn_run_payload_at(store_id int, tenant string, stream string, seq int) ?(string, string) {
	run, i := jrn_run_find(store_id, tenant, stream, seq)?
	p := run.frames[i].payload
	return p, run.frames[i].payload_addr()
}

// jrn_run_span — the first and last seq the stream's runs hold (0, 0: none):
// the directory's runs and (P6) the stream's run list
pub fn jrn_run_span(store_id int, tenant string, stream string) (int, int) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return 0, 0
	}
	mut first := 0
	mut last := 0
	mut listed := false
	dir.mu.lock()
	if st := dir.streams[jrn_run_key(tenant, stream)] {
		listed = st.listed
		if st.runs.len > 0 {
			l := st.runs.last()
			first, last = st.runs[0].first_seq, l.first_seq + l.count - 1
		}
	}
	dir.mu.unlock()
	if listed {
		return first, last
	}
	mut msh := store_lookup(store_id) or { return first, last }
	if msh.backend == 'mem' || msh.obj_pack == unsafe { nil } || !msh.obj_pack.runs_ok() {
		return first, last
	}
	// (cx-platform-store#224 S1: from the list's spine, no chunk read)
	lst := jrun_list_open(msh, jrun_list_key(mut msh, tenant, stream)) or { return first, last }
	lf, le := lst.span()
	if lf == 0 {
		return first, last
	}
	if last == 0 {
		last = le
	}
	return lf, last
}

// jrn_run_dir_head — the last frame of `stream`'s newest run in the store's
// directory (seq, chain hash; 0 none), read only where runs can be: mem:// with
// the lane on, or a pack store with the lane on or its runs on (P5 keeps them
// on at open for a store holding runs, whatever the lane's switch)
fn jrn_run_dir_head(msh &MemStore, store_id int, tenant string, stream string) (int, string) {
	lane := g_jrn_run_lane
	if msh.backend == 'mem' {
		if !lane {
			return 0, ''
		}
	} else if !lane && (msh.obj_pack == unsafe { nil } || !msh.obj_pack.runs_ok()) {
		return 0, ''
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return 0, ''
	}
	mut kb := [192]u8{}
	key := jrn_run_key_in(mut kb, tenant, stream)
	dir.mu.lock()
	defer {
		dir.mu.unlock()
	}
	st := dir.streams[key] or { return 0, '' }
	if st.runs.len == 0 {
		return 0, ''
	}
	l := st.runs.last()
	return l.first_seq + l.count - 1, l.head
}

// jrn_run_key_in — jrn_run_key written into the caller's buffer, for a LOOKUP only (no
// allocation; https://github.com/cx-home/cx-platform-connector/issues/55 P2 step 2: an append
// reads its stream's run head twice, each through a fresh key string): a key too long for the
// buffer is jrn_run_key's own. Never store the answer (a map insert keeps the key's bytes).
@[inline]
fn jrn_run_key_in(mut kb [192]u8, tenant string, stream string) string {
	n := tenant.len + 1 + stream.len
	if n > kb.len {
		return jrn_run_key(tenant, stream)
	}
	unsafe {
		vmemcpy(&kb[0], tenant.str, tenant.len)
		kb[tenant.len] = 0
		vmemcpy(&kb[tenant.len + 1], stream.str, stream.len)
		return tos(&kb[0], n)
	}
}

// jrn_run_head_take — a laned stream's head is the last frame of its newest run
// (design-store151b 10:13: a laned commit moves no head alias; its J record is
// the durable truth, replayed at open), so a handle's cached head moves up to
// the directory's: a handle whose cache is behind (opened after the appends, or
// on a store reopened from its log) answers the head the last append made, not
// the one the last seal's head document names, and chains on from it
pub fn jrn_run_head_take(mut j Journal, msh &MemStore, stream string) {
	seq, hash := jrn_run_dir_head(msh, j.store_id, j.tenant, stream)
	if seq < 1 || hash == '' {
		return
	}
	cs, _ := jrn_cached_head(mut j, stream)
	if seq > cs {
		jrn_set_cached_head(mut j, stream, seq, hash)
	}
}

// jrn_run_named_take — a named stream's first load on a handle (from its head
// alias, jrn_load_named_pre_alias) takes the directory's head where it is
// ahead; a laned stream no seal has written a head alias for yet loads from
// the directory alone (a laned stream is never a keep-newest one)
fn jrn_run_named_take(mut j Journal, name string, st &StreamState, found bool) (&StreamState, bool) {
	msh := store_lookup(j.store_id) or { return st, found }
	seq, hash := jrn_run_dir_head(msh, j.store_id, j.tenant, name)
	if seq < 1 || hash == '' {
		return st, found
	}
	if found {
		if seq > st.head_seq {
			unsafe {
				mut m := &StreamState(st)
				m.head_seq = seq
				m.head_hash = hash
			}
		}
		return st, true
	}
	mut ns := &StreamState{
		head_seq:    seq
		head_hash:   hash
		base_seq:    0
		seam_anchor: jrn_genesis_prev
		ecache:      &JrnEntryCache{}
	}
	ns.kind_known = true
	ns.keep_newest = false
	jrn_named_put(mut j, name, ns)
	return ns, true
}

// jrn_run_replay — a file:// store's directory rebuilt from its log's run
// records at open (log order is seq order within a stream)
pub fn jrn_run_replay(store_id int, msh &MemStore) ! {
	if msh.obj_pack == unsafe { nil } {
		return
	}
	be := msh.obj_pack
	mut dir := jrn_run_dir(store_id, true)
	dir.mu.lock()
	defer {
		dir.mu.unlock()
	}
	dir.streams = map[string]&JrnRunStream{}
	for i in 0 .. be.run_count() {
		run := jrn_run_decode(be.run_blob(i)!)!
		if run.frames.len == 0 {
			continue
		}
		k := jrn_run_key(run.tenant, run.stream)
		mut st := dir.streams[k] or {
			s := &JrnRunStream{}
			dir.streams[k] = s
			s
		}
		// a crash between a commit's run record and its lineage record leaves
		// a run past the stream's head; the commit after it re-appends the
		// same seqs: the later run holds them (the earlier is cut short)
		for st.runs.len > 0 && st.runs.last().first_seq >= run.first_seq {
			st.runs.pop()
		}
		if st.runs.len > 0 {
			mut l := st.runs.last()
			if l.first_seq + l.count > run.first_seq {
				l.count = run.first_seq - l.first_seq
				l.head = run.prev_hash
				l.run = unsafe { nil }
			}
		}
		st.runs << &JrnRunRef{
			first_seq: run.first_seq
			count:     run.frames.len
			head:      run.head_hash()
			log:       i
		}
	}
}

// jrn_run_trim — the stream's runs cut at its head (the head alias's seq, read
// at open): frames past it are a commit whose lineage record a crash tore
pub fn jrn_run_trim(store_id int, tenant string, stream string, head_seq int) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return
	}
	dir.mu.lock()
	defer {
		dir.mu.unlock()
	}
	mut st := dir.streams[jrn_run_key(tenant, stream)] or { return }
	for st.runs.len > 0 && st.runs.last().first_seq > head_seq {
		st.runs.pop()
	}
	if st.runs.len > 0 {
		mut l := st.runs.last()
		if l.first_seq + l.count - 1 > head_seq {
			l.count = head_seq - l.first_seq + 1
			l.run = unsafe { nil }
			l.head = ''
		}
	}
}

// jrn_run_append_as — the rest of jrn_append_as for an append the lane takes
// (its ONE call site there, after the reserved-stream checks; the hold is
// held): the frame (jrn_run_append), the head alias moved to the head
// document, a named stream's genesis indexed, the release, the head advanced
// and the hydrated entry answered — as the classic tail does, with no entry
// document and no entry alias. none: the lane did not take it and nothing was
// staged (the caller goes on in the classic form).
fn jrn_run_append_as(mut j Journal, mut msh MemStore, mut hold JmuHold, stream string, seq int, actor string, authority string, ts string, prev_hash string, event cx.Node, commit_level ?cxstore.Durability, spec JrnSpec, privileged bool) ?cx.Node {
	// cx-platform-store#213 B (CX_COLD_STATS): the laned commit's steps, ns
	p2 := g_wl_stat
	mut t2 := if p2 { time.sys_mono_now() } else { u64(0) }
	t2s := t2
	ra := jrn_run_append(j, mut msh, stream, seq, actor, authority, ts, prev_hash, event,
		spec, privileged)?
	if p2 {
		t2 = p2b_add(0, t2)
		stdatomic.add_u64(&g_p2b_n, 1)
	}
	if e := ra.err {
		// the frame is staged: held, as after a failed commit (cx-platform-store#220)
		store_flush_release(mut msh) or {}
		return jrn_append_held_err(mut msh, seq, 'could not persist the head: ${jrn_err_text(e)}')
	}
	is_def := jrn_is_default(stream)
	mut held := hold.mu
	hash := ra.hash
	dhash := ra.dhash
	if !is_def && seq == 1 {
		if e := jrn_index_stream(j.store_id, j.tenant, stream) {
			store_flush_release(mut msh) or {}
			return jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: stream index write failed at seq ${seq}',
				e)
		}
	}
	if cl := commit_level {
		msh.next_level = cl
		msh.next_set = true
	}
	mut pend := &JrnPend(unsafe { nil })
	mut gate := hold.gate
	if held != unsafe { nil } {
		pend = &JrnPend{
			stream: stream
			is_def: is_def
			seq:    seq
			hash:   hash
			dhash:  dhash
		}
		hold.stripe.pend << pend
		jmu_hold_release(mut hold)
	}
	if p2 {
		t2 = p2b_add(1, t2)
	}
	// cx-platform-store#213 B: a `background` commit of this one record writes it and answers
	bg1 := store_bg1_commit(mut msh) or {
		if pend != unsafe { nil } {
			stdatomic.store_u64(&pend.state, 2)
		}
		return jrn_append_held_err(mut msh, seq, err.msg())
	}
	if bg1 {
		if p2 {
			stdatomic.add_u64(&g_p2b_b1, 1)
		}
	} else {
		store_flush_release_gc(mut msh) or {
			if pend != unsafe { nil } {
				stdatomic.store_u64(&pend.state, 2)
			}
			return jrn_append_held_err(mut msh, seq, err.msg())
		}
	}
	if p2 {
		t2 = p2b_add(2, t2)
		defer {
			p2b_tail(mut g_p2b_lat, &g_p2b_lat_max, p2b_add(3, t2) - t2s)
		}
	}
	if pend != unsafe { nil } {
		stdatomic.store_u64(&pend.state, 1)
		if gate.try_rlock() {
			if held.try_lock() {
				stdatomic.add_u64(&g_jrn_jmu_takes, 1)
				jrn_pend_sweep_list(mut j, mut hold.stripe.pend)
				held.unlock()
			}
			gate.runlock()
		}
	} else if is_def {
		if seq > j.head_seq {
			j.head_seq = seq
			j.head_hash = hash
			jrn_run_seen_put(mut j, stream, dhash, hash)
		}
	} else {
		mut st := jrn_named_state(mut j, stream)
		if seq > st.head_seq {
			st.head_seq = seq
			st.head_hash = hash
			jrn_run_seen_put(mut j, stream, dhash, hash)
		}
	}
	entry := ra.entry
	if entry.is_element() && !hold.bare {
		mut ret := *entry.element()
		ret.items << cx.mk_element(cx.Element{
			name:  'event'
			items: [event]
		})
		return cx.mk_element(ret)
	}
	return entry
}

// ── append-all (store#151 Row A: one append-all a page) ────────────────────

// JrnRunPay — an event's payload as the lane holds it: its strict-canonical
// bytes and their address
struct JrnRunPay {
mut:
	canon string // jrn_run_append_all lets it go once the page is committed
	addr  string
}

// jrn_run_all_payloads — before the store's hold: when the lane takes EVERY
// event of the batch (jrn_run_lane_takes: no data subject, the lane's scope),
// each event's payload bytes and address (jrn_run_payload, over the pooled
// scratch); empty when any one is out of the lane, and the batch stays classic
// whole
fn jrn_run_all_payloads(mut j Journal, msh &MemStore, stream string, events []cx.Node) []JrnRunPay {
	if events.len == 0 || !g_jrn_run_lane {
		return []JrnRunPay{}
	}
	kept := !jrn_is_default(stream) && jrn_keeps_newest(mut j, stream)
	// jrn_run_lane_takes for every event: the journal, store and stream tests once a page, the
	// event's own a record (https://github.com/cx-home/cx-platform-store/issues/197 S1)
	if !jrn_run_lane_open(j, msh, stream, kept) {
		return []JrnRunPay{}
	}
	mut pays := []JrnRunPay{cap: events.len}
	// the writer's buffer on this frame (a text over it moves to the heap); its answers are
	// carved from the batch's blocks
	mut sb := [1024]u8{}
	mut w := JrnPayW{
		p:        unsafe { &sb[0] }
		cap:      1024
		blk_size: jrn_pay_block
		more:     events.len
	}
	for ev in events {
		if !jrn_run_lane_event(ev) {
			return []JrnRunPay{}
		}
		canon, addr := jrn_run_payload_w(mut w, ev) or { return []JrnRunPay{} }
		pays << JrnRunPay{canon, addr}
	}
	return pays
}

// JrnRunMark — a stream's directory as it stood before a batch's frames: the
// batch is cut back to it on a refusal or a failed flush (mem://; on file://
// the staged run record goes with the failed commit, as put-docs' do)
struct JrnRunMark {
	runs   int
	count  int
	head   string
	frames int
}

fn jrn_run_mark_locked(st &JrnRunStream) JrnRunMark {
	if st.runs.len == 0 {
		return JrnRunMark{}
	}
	l := st.runs.last()
	return JrnRunMark{
		runs:   st.runs.len
		count:  l.count
		head:   l.head
		frames: if l.run != unsafe { nil } { l.run.frames.len } else { -1 }
	}
}

fn jrn_run_back_to(store_id int, tenant string, stream string, m JrnRunMark) {
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return
	}
	dir.mu.lock()
	mut st := dir.streams[jrn_run_key(tenant, stream)] or {
		dir.mu.unlock()
		return
	}
	for st.runs.len > m.runs {
		st.runs.pop()
	}
	if m.runs > 0 {
		mut l := st.runs.last()
		l.count = m.count
		l.head = m.head
		if l.run != unsafe { nil } && m.frames >= 0 && l.run.frames.len > m.frames {
			unsafe {
				l.run.frames = l.run.frames[..m.frames].clone()
			}
		}
	}
	// cx-platform-store#181 (JUDGED design-store151p 15:55 (2)): an erasure position past
	// what the back-out keeps comes back to its end, and the list is written again after
	// the directory's lock (best effort: the back-out is already a failure's path)
	end := if st.runs.len > 0 { st.runs.last().first_seq + st.runs.last().count - 1 } else { 0 }
	moved := jrun_erase_back_to_locked(mut dir, jrn_run_key(tenant, stream), end)
	dir.mu.unlock()
	if moved {
		jrun_erased_write(store_id) or {}
	}
}

// JrnRunStagedMark — file://: what a batch's frames do to the backend's staged runs, so a
// refused batch takes them back (https://github.com/cx-home/cx-platform-store/issues/221,
// journal.md 3.2: a failed flush of append-all "leaves none of it"). The frames either go on
// the stream's open staged record (`ext_len` its bytes before them) or make ONE new staged
// record; each is known by its body once the frames are in (`ext`, `drop`: an index moves when
// a deferred append's runs are published ahead of it). `enc` is the stream's encoder before
// them (its names a copy: the batch may add names the cut bytes held). The `a_` fields are the
// stream as the frames left it: a take-back that finds it moved (another handle's append chained
// on the batch while the op-lock was let go for the commit) takes nothing back.
struct JrnRunStagedMark {
mut:
	on       bool
	ext_i    int = -1
	ext_len  int
	ext      voidptr
	drop     voidptr
	enc      JrnRunEnc
	a_runs   int
	a_count  int
	a_head   string
	ext_now  int = -1
	drop_now int = -1
}

// jrn_run_staged_mark_locked — before a batch's frames, the directory's lock held
fn jrn_run_staged_mark_locked(st &JrnRunStream, msh &MemStore) JrnRunStagedMark {
	if msh.backend == 'mem' || msh.obj_pack == unsafe { nil } {
		return JrnRunStagedMark{}
	}
	be := msh.obj_pack
	mut m := JrnRunStagedMark{
		on:  true
		enc: JrnRunEnc{
			...st.enc
			names: st.enc.names.clone()
		}
	}
	if st.runs.len > 0 {
		l := st.runs.last()
		if l.staged >= 0 && l.gen == be.run_flushes() {
			m.ext_i = l.staged
			m.ext_len = be.run_staged(l.staged).len
		}
	}
	return m
}

// jrn_run_staged_after_locked — after the frames: the bodies they went on (the open record
// grown, or the new record they made)
fn jrn_run_staged_after_locked(st &JrnRunStream, msh &MemStore, m JrnRunMark, mut sm JrnRunStagedMark) {
	if !sm.on {
		return
	}
	be := msh.obj_pack
	gen := be.run_flushes()
	if st.runs.len > m.runs {
		r := st.runs[m.runs]
		if r.staged >= 0 && r.gen == gen {
			body := be.run_staged(r.staged)
			sm.drop = body.data
			sm.drop_now = body.len
		}
	}
	if sm.ext_i >= 0 && st.runs.len >= m.runs && m.runs > 0 {
		l := st.runs[m.runs - 1]
		if l.staged == sm.ext_i && l.gen == gen {
			body := be.run_staged(sm.ext_i)
			sm.ext = body.data
			sm.ext_now = body.len
		}
	}
	sm.a_runs = st.runs.len
	if st.runs.len > 0 {
		sm.a_count = st.runs.last().count
		sm.a_head = st.runs.last().head
	}
}

// jrn_run_stream_moved_locked — the stream is not as the batch's frames left it (another
// handle's append chained on it): the batch cannot be taken out alone
fn jrn_run_stream_moved_locked(dir &JrnRunDir, tenant string, stream string, sm JrnRunStagedMark) bool {
	st := dir.streams[jrn_run_key(tenant, stream)] or { return true }
	if st.runs.len != sm.a_runs {
		return true
	}
	if st.runs.len > 0 && (st.runs.last().count != sm.a_count || st.runs.last().head != sm.a_head) {
		return true
	}
	return false
}

// jrn_run_take_back — a refused batch out of the backend's staged runs AND the directory (the
// store's op-lock held: no flush between): the stream's encoder as it was, every stream's
// staged and log index past a dropped record one lower, then the directory's mark. false: the
// stream moved since the frames (another handle's entry chains on the batch), a record is not
// staged any more or not as the frames left it (a flush wrote it), or a deferred append holds
// it — nothing was taken back (the caller holds the batch whole: journal.md 3.2).
fn jrn_run_take_back(mut msh MemStore, store_id int, tenant string, stream string, m JrnRunMark, sm JrnRunStagedMark) bool {
	if !sm.on {
		jrn_run_back_to(store_id, tenant, stream, m)
		return true
	}
	mut dir := jrn_run_dir(store_id, false)
	if dir == unsafe { nil } {
		return false
	}
	mut be := msh.obj_pack
	dir.mu.lock()
	if jrn_run_stream_moved_locked(dir, tenant, stream, sm) {
		dir.mu.unlock()
		return false
	}
	dlog, did := be.run_take_back(sm.ext, sm.ext_len, sm.ext_now, sm.drop, sm.drop_now) or {
		dir.mu.unlock()
		return false
	}
	gen := be.run_flushes()
	if mut st := dir.streams[jrn_run_key(tenant, stream)] {
		st.enc = sm.enc
	}
	if dlog >= 0 {
		for _, s in dir.streams {
			for k in 0 .. s.runs.len {
				mut r := s.runs[k]
				if r.log > dlog {
					r.log--
				}
				if r.gen == gen && r.staged > did {
					r.staged--
				}
			}
		}
	}
	// a read may have decoded the batch's frames, or cached one of them
	dir.f1_ref = unsafe { nil }
	dir.f1_log = -1
	dir.mu.unlock()
	jrn_run_back_to(store_id, tenant, stream, m)
	dir.mu.lock()
	if mut st := dir.streams[jrn_run_key(tenant, stream)] {
		if st.runs.len > 0 {
			mut l := st.runs.last()
			l.run = unsafe { nil }
		}
	}
	dir.mu.unlock()
	return true
}

// jrn_run_append_all — the rest of jrn_append_all for a batch the lane takes
// whole (its ONE call site there, after every refusal a single append makes;
// the store's flush hold and the journal's jmu held): every event's chain hash
// and entry (the single append's lean form), ONE head document and ONE head
// alias for the page, a named stream's genesis indexed, the N frames into the
// stream's run, then ONE release at the attribution's durability. A store
// refusal or a failed flush puts the batch back (the head document and alias by
// put-docs' undo, the frames by the directory's mark) and answers the refusal.
// none: nothing was staged (the caller goes on in the classic form).
fn jrn_run_append_all(mut j Journal, mut msh MemStore, stream string, is_def bool, cur_seq int, cur_hash string, actor string, authority string, events []cx.Node, items []JrnAllItem, pays []JrnRunPay, commit_level ?cxstore.Durability, rid_key string, rid_val string, last_only bool) ?cx.Node {
	if pays.len != events.len || items.len != events.len || events.len == 0 {
		return none
	}
	// P4: the page's entries in one pass — the chain hashes and (file://) the
	// run record (jrn_run_page); none: entry by entry, as before
	mut pg := jrn_run_page(j.hash_algo, j.tenant, stream, actor, authority, cur_hash,
		items, pays, msh.backend != 'mem') or { JrnRunPage{} }
	mut hashes := unsafe { pg.hashes }
	mut prev := cur_hash
	if hashes.len == 0 {
		hashes = []string{cap: events.len}
		// the page's chain hashes off its canonical bytes (JrnRunCanon; the node
		// lane's where the page's writer does not hold)
		mut cn := jrn_run_canon_start(j.hash_algo, items[0].seq, j.tenant, stream, actor,
			authority, items[0].ts, prev, pays[0].addr)
		for i, it in items {
			mut h := cn.hash(it.seq, it.ts, prev, pays[i].addr, j.hash_algo) or { '' }
			if h == '' {
				h, _ = jrn_run_hash_entry(j.hash_algo, it.seq, j.tenant, stream, actor,
					authority, it.ts, prev, pays[i].addr) or { return none }
			}
			if !jrn_run_hash_ok(h, j.hash_algo) {
				return none
			}
			hashes << h
			prev = h
		}
	} else {
		prev = hashes.last()
	}
	last_seq := items.last().seq
	last_hash := prev
	outermost := msh.flush_hold == 1
	held0 := msh.held_recs.len
	dirty0 := msh.flush_dirty
	mut refusal := ?cx.Node(none)
	// no head document, head alias or lineage act (design-store151b 10:13;
	// jrn_run_append): the seen cache keeps the alias's target as it stands
	dhash := jrn_run_alias_now(msh, j.tenant, stream)
	if refusal == none && !is_def && cur_seq == 0 {
		// the stream's genesis: recorded in the persisted index, in this commit
		if e := jrn_index_stream(j.store_id, j.tenant, stream) {
			refusal = jrn_err_from_store(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: stream index write failed at seq ${last_seq}',
				e)
		}
	}
	// the frames, last: the directory's only fallible step is a file:// stage
	mut mark := JrnRunMark{}
	mut smark := JrnRunStagedMark{}
	if refusal == none {
		mut dir := jrn_run_dir(j.store_id, true)
		dir.mu.lock()
		mut st := jrn_run_stream_locked(mut dir, msh, j.tenant, stream)
		mark = jrn_run_mark_locked(st)
		smark = jrn_run_staged_mark_locked(st, msh)
		mut ph := cur_hash
		put := jrn_run_put_page_locked(mut st, mut msh, items[0].seq, cur_hash, mut pg)
		if put < 0 {
			refusal = mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the run did not stage at seq ${items[0].seq}')
		}
		for i, it in items {
			if put != 0 {
				break
			}
			if !jrn_run_put_frame_locked(mut st, j, mut msh, stream, it.seq, ph, JrnRunFrame{
				actor:     actor
				authority: authority
				ts:        it.ts
				payload:   pays[i].canon
				hash:      hashes[i]
				digest:    jrn_run_digest_of(pays[i].addr)
				node:      if msh.backend == 'mem' {
					jrn_run_node_box(events[i])
				} else {
					&cx.Node(unsafe { nil })
				}
			}, items.len - i)
			{
				refusal = mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: the run did not stage at seq ${it.seq}')
				break
			}
			ph = hashes[i]
		}
		jrn_run_staged_after_locked(st, msh, mark, mut smark)
		dir.mu.unlock()
		if refusal != none {
			// the op-lock is held from the mark to here (the store's hold), and this handle's jmu:
			// no flush ran and no other append touched the stream, so the take-back cannot answer
			// false — the batch's records are its own (a deferred append's runs were taken in an
			// older gen and are never extended; a new record is staged after them). The fallback
			// below is the old directory-only back-out, kept for a backend that refuses anyway.
			if !jrn_run_take_back(mut msh, j.store_id, j.tenant, stream, mark, smark) {
				jrn_run_back_to(j.store_id, j.tenant, stream, mark)
			}
		}
	}
	// cx-platform-store#175: a served page's request id, in this commit
	mut rid_undo := []StoreAliasUndo{}
	if refusal == none && rid_key != '' {
		rid_undo << jrn_rid_record(mut msh, rid_key, rid_val, items[0].seq, items.len, stream)
	}
	if r := refusal {
		if msh.held_recs.len > held0 {
			msh.held_recs = msh.held_recs[..held0].clone()
		}
		if outermost && !dirty0 && msh.held_recs.len == 0 {
			msh.flush_dirty = false
		}
		store_flush_release(mut msh) or {}
		jrn_refresh_head(mut j, stream)
		return r
	}
	if cl := commit_level {
		msh.next_level = cl
		msh.next_set = true
	}
	mut held_err := ?cx.Node(none)
	store_flush_release_gc(mut msh) or {
		// https://github.com/cx-home/cx-platform-store/issues/221: the batch is dropped for real —
		// its staged bytes too, under the op-lock (no flush writes them meanwhile); every other
		// staged write stays (a held single append's: cx-platform-store#220)
		jrn_take_back_seam_221()
		store_lock_enter(mut msh)
		taken := jrn_run_take_back(mut msh, j.store_id, j.tenant, stream, mark, smark)
		if taken && rid_undo.len > 0 {
			store_put_docs_undo(mut msh, []string{}, rid_undo)
		}
		store_lock_exit(mut msh)
		if taken {
			return mk_err(jrn_err_open_failed, 'E_JOURNAL_OPEN_FAILED: durable flush failed at seq ${items[0].seq}..${last_seq}: ${err.msg()}')
		}
		// not taken back (another handle's append chained on the batch, a flush wrote it, or
		// its bytes are a deferred append's): the batch stays whole in the open journal, its
		// head moves as on a commit, and the answer is a single append's held one
		// (cx-platform-store#220; journal.md 3.2)
		held_err = jrn_append_held_err(mut msh, items[0].seq, 'entries ${items[0].seq}..${last_seq}: ${err.msg()}')
	}
	// the in-process head, forward only (the jmu is held whole)
	if is_def {
		if last_seq > j.head_seq {
			j.head_seq = last_seq
			j.head_hash = last_hash
			jrn_run_seen_put(mut j, stream, dhash, last_hash)
		}
	} else {
		mut nst := jrn_named_state(mut j, stream)
		if last_seq > nst.head_seq {
			nst.head_seq = last_seq
			nst.head_hash = last_hash
			jrn_run_seen_put(mut j, stream, dhash, last_hash)
		}
	}
	if e := held_err {
		return e
	}
	// the commit is made and the answer holds addresses alone: the page's payload texts are let
	// go before its entries are built (https://github.com/cx-home/v/issues/125 V10)
	for i in 0 .. pays.len {
		unsafe {
			mut pay := &JrnRunPay(&pays[i])
			pay.canon = ''
		}
	}
	if last_only {
		// cx-platform-store#197 `answer: "last"`: the last entry alone (byte-equal to the last
		// of jrn_run_page_entries' answer, journal_append_all_answer_197_test.v)
		n := items.len - 1
		lprev := if n > 0 { hashes[n - 1] } else { cur_hash }
		return jrn_seq([
			jrn_run_entry_with(items[n].seq, j.tenant, stream, actor, authority, items[n].ts,
				lprev, hashes[n], pays[n].addr, events[n]),
		])
	}
	if g_jrn_run_exp & 16 == 0 {
		return jrn_seq(jrn_run_page_entries(j.tenant, stream, actor, authority, cur_hash,
			items, hashes, pays, events))
	}
	mut out := []cx.Node{cap: events.len}
	mut oprev := cur_hash
	for i, it in items {
		out << jrn_run_entry_with(it.seq, j.tenant, stream, actor, authority, it.ts, oprev,
			hashes[i], pays[i].addr, events[i])
		oprev = hashes[i]
	}
	return jrn_seq(out)
}
