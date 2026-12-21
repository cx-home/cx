module cxstore

import os
import sync.stdatomic

// log_index_hash_212.v — https://github.com/cx-home/cx-platform-store/issues/212 P2 (switch
// CX_STORE_212_P2, on unless =0): the active log's index keeps no key bytes. An object's entry
// holds its key's 64-bit hash, its key's length and its payload's place (17 bytes, the table
// beside them); the key itself is the
// one in the log record (a record is [u32 key-len][u32 blob-len][key][blob][crc], so the key's
// bytes end where the payload begins). The index of a sync run's 12,500 small objects held
// their 34-byte keys in 64 KiB chunks, 512 of its 1,166 KB (DESIGN-212).
//
// The rules (DESIGN-212, "Rules for P2"):
//   1. a lookup never answers "held" on the hash alone: a hash and length match is confirmed
//      against the key in the record (a LiSrc: the log's descriptor, its path, or its bytes);
//   2. the table grows from the stored hashes, with no key read;
//   3. the seal and every other reader of the keys read them from the records (li_keys);
//      the log's bytes and the sealed pack's bytes are unchanged;
//   5. a put that finds its object already there reads one key from the log (two only on a
//      64-bit hash collision of the same length).
// An index chooses its form at its first add (the switch then), and keeps it.

struct LiHashG {
mut:
	on     u64 // 0 unread, 1 off (keys kept), 2 on (hashes)
	force  u64 // tests: every key hashes to this when nonzero (rule 4's forced collision)
	reads  u64 // keys read from a log to confirm a hash (tests read it)
	unread u64 // lookups whose candidate key could not be read (answered held, never a second entry)
	fail   u64 // tests: every key read fails when nonzero
}

const li_hash_g = unsafe { &LiHashG(counter_struct_noscan(sizeof(LiHashG))) }

const li_mode_keys = u8(1)
const li_mode_hash = u8(2)

// li_hash_on — the switch: the index keeps hashes, not keys
pub fn li_hash_on() bool {
	mut st := unsafe { stdatomic.load_u64(&li_hash_g.on) }
	if st == 0 {
		st = if os.getenv('CX_STORE_212_P2') != '0' { u64(2) } else { u64(1) }
		unsafe { stdatomic.store_u64(&li_hash_g.on, st) }
	}
	return st == 2
}

// li_hash_set — tests: the switch on (1) or off (-1) for the indexes made from now on (0 =
// read the env again)
pub fn li_hash_set(on int) {
	v := if on > 0 {
		u64(2)
	} else if on == 0 {
		u64(0)
	} else {
		u64(1)
	}
	unsafe { stdatomic.store_u64(&li_hash_g.on, v) }
}

// li_hash_force_set — tests: every key's hash is `h` (0: the real hash again)
pub fn li_hash_force_set(h u64) {
	unsafe { stdatomic.store_u64(&li_hash_g.force, h) }
}

// li_fail_reads_set — tests: every key read of a hash-mode index fails (true) or reads (false)
pub fn li_fail_reads_set(on bool) {
	unsafe { stdatomic.store_u64(&li_hash_g.fail, if on { u64(1) } else { u64(0) }) }
}

@[inline]
fn li_fail_reads() bool {
	return unsafe { stdatomic.load_u64(&li_hash_g.fail) } != 0
}

// li_key_unread — lookups that met a candidate whose key could not be read
pub fn li_key_unread() u64 {
	return unsafe { stdatomic.load_u64(&li_hash_g.unread) }
}

// li_key_reads — keys read from a log to confirm a hash since the process began
pub fn li_key_reads() u64 {
	return unsafe { stdatomic.load_u64(&li_hash_g.reads) }
}

// li_key_hash — the hash a hash-mode index keeps: the table's hash, or the forced one
@[inline]
fn li_key_hash(k []u8) u64 {
	f := unsafe { stdatomic.load_u64(&li_hash_g.force) }
	if f != 0 {
		return f
	}
	return log_index_hash(k)
}

// LiSrc — where a hash-mode index reads its keys: the log's bytes (`mem`, `mlen`: a replay's
// or a seal's view), else an open descriptor on it (`fd`), else its path (`path`, or `dir` /
// `name`, joined on the stack). A key-mode index never reads one. No array field: a struct
// literal holding one allocates (9 B a durable check, read on box-1 12-17), and a key read
// allocates nothing (pack_put_object_alloc_60).
struct LiSrc {
	mem  &u8 = unsafe { nil }
	mlen int
	fd   int = -1
	path string
	dir  string
	name string
}

// li_src_mem — a source over the log's bytes `d` (valid while `d` is)
@[inline]
fn li_src_mem(d []u8, path string) LiSrc {
	return LiSrc{
		mem:  d.data
		mlen: d.len
		path: path
	}
}

fn (s &LiSrc) file() string {
	if s.path != '' {
		return s.path
	}
	if s.dir != '' {
		return os.join_path(s.dir, s.name)
	}
	return ''
}

// read_raw — `n` bytes at `off` of the log into `p`
fn (s &LiSrc) read_raw(off i64, p &u8, n int) bool {
	if off < 0 || li_fail_reads() {
		return false
	}
	if s.mlen > 0 {
		if off + i64(n) > i64(s.mlen) {
			return false
		}
		unsafe { vmemcpy(p, s.mem + int(off), n) }
		return true
	}
	if s.fd >= 0 && active_log_pread_raw(s.fd, p, n, off) {
		return true
	}
	own := if s.path != '' {
		active_log_open_ro(s.path)
	} else if s.dir != '' {
		active_log_open_ro_in(s.dir, s.name)
	} else {
		-1
	}
	if own >= 0 {
		ok := active_log_pread_raw(own, p, n, off)
		active_log_close(own)
		if ok {
			return true
		}
	}
	// no descriptor here (Windows): the path read
	f := s.file()
	if f == '' {
		return false
	}
	d := active_log_pread(f, off, n) or { return false }
	unsafe { vmemcpy(p, d.data, n) }
	return true
}

// li_same / li_other / li_unread — what one read of a candidate's key answers
const li_same = 1
const li_other = 0
const li_unread = -1

// key_cmp — the record's key at `off` against `key` (one read): li_same, li_other, or
// li_unread when it cannot be read
fn (s &LiSrc) key_cmp(off i64, key []u8) int {
	unsafe { stdatomic.add_u64(&li_hash_g.reads, 1) }
	if s.mlen > 0 && !li_fail_reads() {
		if off < 0 || off + i64(key.len) > i64(s.mlen) {
			return li_unread
		}
		return if unsafe { vmemcmp(s.mem + int(off), key.data, isize(key.len)) } == 0 {
			li_same
		} else {
			li_other
		}
	}
	if key.len <= 64 {
		mut st := [64]u8{}
		if !s.read_raw(off, &st[0], key.len) {
			return li_unread
		}
		return if unsafe { vmemcmp(&st[0], key.data, isize(key.len)) } == 0 {
			li_same
		} else {
			li_other
		}
	}
	mut b := []u8{len: key.len}
	if !s.read_raw(off, b.data, key.len) {
		return li_unread
	}
	return if b == key { li_same } else { li_other }
}

// A payload's place in one word: its offset (below 1 TiB) and its length (below 16 MiB - 1);
// any other place is li_wide_mark, and the place is in `wide`, in entry order
const li_wide_off = i64(1) << 40
const li_wide_len = 0xffffff
const li_wide_mark = u64(0xffffffffffffffff)

struct LiWide {
	i   int
	off i64
	len int
}

// li_loc — entry i's payload place (hash mode)
@[direct_array_access]
fn (x &LogIndex) li_loc(i int) ActiveLoc {
	p := x.pchunks[i / li_echunk][i % li_echunk]
	if p != li_wide_mark {
		return ActiveLoc{
			off: i64(p >> 24)
			len: int(p & 0xffffff)
		}
	}
	mut lo := 0
	mut hi := x.wide.len
	for lo < hi {
		m := (lo + hi) / 2
		if x.wide[m].i < i {
			lo = m + 1
		} else {
			hi = m
		}
	}
	return ActiveLoc{
		off: x.wide[lo].off
		len: x.wide[lo].len
	}
}

// LiLong — a key of 255 bytes or more: its entry and its length (the length byte says 255)
struct LiLong {
	i int
	n int
}

// li_klen — entry i's key length (hash mode)
@[direct_array_access]
fn (x &LogIndex) li_klen(i int) int {
	n := int(x.klens[i / li_echunk][i % li_echunk])
	if n < 255 {
		return n
	}
	// the long keys are in entry order
	mut lo := 0
	mut hi := x.klong.len
	for lo < hi {
		m := (lo + hi) / 2
		if x.klong[m].i < i {
			lo = m + 1
		} else {
			hi = m
		}
	}
	return x.klong[lo].n
}

@[inline]
fn (x &LogIndex) li_hash(i int) u64 {
	return x.hchunks[i / li_echunk][i % li_echunk]
}

// li_cand — the next entry from slot `s` on whose hash and key length match (none at an empty
// slot); `s` is left past it. No key is read.
// LiProbe — a probe's place in the table
struct LiProbe {
mut:
	s u64
}

fn (x &LogIndex) li_cand(h u64, klen int, mut p LiProbe) ?int {
	mask := u64(x.slots.len - 1)
	for {
		v := x.slots[int(p.s)]
		if v == 0 {
			return none
		}
		p.s = (p.s + 1) & mask
		i := int(v) - 1
		if x.li_hash(i) == h && x.li_klen(i) == klen {
			return i
		}
	}
	return none
}

// look_in — the object under `key`: (its index, li_same); (-1, li_other) when no entry holds
// it; (-1, li_unread) when an entry of its hash and length could not be read and no other
// holds it. A hash-mode index confirms a match against the key in the record `src` reads
// (rule 1); a candidate whose key cannot be read is not taken for another key (no second
// entry is made under it, a put does not stage it again) and is never read as the object.
fn (x &LogIndex) look_in(key []u8, src LiSrc) (int, int) {
	if x.mode != li_mode_hash {
		if i := x.find(key) {
			return i, li_same
		}
		return -1, li_other
	}
	if x.slots.len == 0 || key.len == 0 {
		return -1, li_other
	}
	h := li_key_hash(key)
	mut s := LiProbe{
		s: h & u64(x.slots.len - 1)
	}
	mut unread := false
	for {
		if i := x.li_cand(h, key.len, mut s) {
			c := src.key_cmp(x.loc(i).off - i64(key.len), key)
			if c == li_same {
				return i, li_same
			}
			if c == li_unread {
				unread = true
			}
		} else {
			break
		}
	}
	if unread {
		unsafe { stdatomic.add_u64(&li_hash_g.unread, 1) }
		return -1, li_unread
	}
	return -1, li_other
}

// find_in — the index of the object under `key` (read and confirmed), or none
fn (x &LogIndex) find_in(key []u8, src LiSrc) ?int {
	i, c := x.look_in(key, src)
	if c == li_same {
		return i
	}
	return none
}

// has_in — the index holds an object under `key`, or one of its hash and length whose key
// cannot be read (look_in)
@[inline]
fn (x &LogIndex) has_in(key []u8, src LiSrc) bool {
	_, c := x.look_in(key, src)
	return c != li_other
}

// add_in is add for an index whose keys `src` reads (a hash-mode index confirms there that
// the key is not held already)
fn (mut x LogIndex) add_in(key []u8, loc ActiveLoc, src LiSrc) bool {
	if x.mode == 0 {
		x.mode = if li_hash_on() { li_mode_hash } else { li_mode_keys }
	}
	if x.mode != li_mode_hash {
		return x.add(key, loc)
	}
	if key.len == 0 || x.has_in(key, src) {
		return false
	}
	if 2 * (x.n + 1) > x.slots.len {
		x.grow()
	}
	if x.n % li_echunk == 0 {
		x.hchunks << []u64{cap: li_echunk}
		x.pchunks << []u64{cap: li_echunk}
		x.klens << []u8{cap: li_echunk}
	}
	c := x.hchunks.len - 1
	h := li_key_hash(key)
	x.hchunks[c] << h
	if loc.off >= 0 && loc.off < li_wide_off && loc.len >= 0 && loc.len < li_wide_len {
		x.pchunks[c] << (u64(loc.off) << 24 | u64(loc.len))
	} else {
		x.pchunks[c] << li_wide_mark
		x.wide << LiWide{
			i:   x.n
			off: loc.off
			len: loc.len
		}
	}
	if key.len < 255 {
		x.klens[c] << u8(key.len)
	} else {
		x.klens[c] << u8(255)
		x.klong << LiLong{
			i: x.n
			n: key.len
		}
	}
	x.n++
	x.li_slot(x.n - 1, h)
	return true
}

fn (mut x LogIndex) li_slot(i int, h u64) {
	mask := u64(x.slots.len - 1)
	mut s := h & mask
	for x.slots[int(s)] != 0 {
		s = (s + 1) & mask
	}
	x.slots[int(s)] = u32(i + 1)
}

// li_keys — every key of the index, in entry order (rule 3: a hash-mode index's from the
// records `src` reads, through one window, into one buffer; a key-mode index's are views of
// its chunks)
fn (x &LogIndex) li_keys(src LiSrc) ![][]u8 {
	n := x.n
	mut keys := [][]u8{cap: n}
	if n == 0 {
		return keys
	}
	if x.mode == li_mode_hash && li_fail_reads() {
		return error('cxstore: active log keys unreadable (test switch)')
	}
	if x.mode != li_mode_hash {
		for i in 0 .. n {
			keys << x.key(i)
		}
		return keys
	}
	if src.mlen > 0 && !li_fail_reads() {
		mem := unsafe { src.mem.vbytes(src.mlen) }
		for i in 0 .. n {
			kl := x.li_klen(i)
			off := x.loc(i).off - i64(kl)
			if off < 0 || off + i64(kl) > i64(src.mlen) {
				return error('cxstore: active log is shorter than its keys (offset ${off})')
			}
			keys << mem[int(off)..int(off) + kl]
		}
		return keys
	}
	mut total := 0
	for i in 0 .. n {
		total += x.li_klen(i)
	}
	mut all := []u8{len: total}
	// a window of the log: the keys sit in log order, each just before its payload
	mut win := []u8{len: if total < li_key_window { total } else { li_key_window }}
	defer {
		unsafe { win.free() }
	}
	mut ws := i64(-1)
	mut wn := 0
	mut own := -1
	mut fd := src.fd
	if fd < 0 {
		p := src.file()
		if p != '' {
			own = active_log_open_ro(p)
			fd = own
		}
	}
	defer {
		if own >= 0 {
			active_log_close(own)
		}
	}
	mut at := 0
	for i in 0 .. n {
		kl := x.li_klen(i)
		off := x.loc(i).off - i64(kl)
		if off < 0 {
			return error('cxstore: active log is shorter than its keys (offset ${off})')
		}
		if kl > win.len || fd < 0 {
			if !src.read_raw(off, unsafe { &all[at] }, kl) {
				return error('cxstore: active log is shorter than its keys (offset ${off})')
			}
		} else {
			if ws < 0 || off < ws || off + i64(kl) > ws + i64(wn) {
				got := active_log_pread_into(fd, mut win, win.len, off)
				if got < kl {
					return error('cxstore: active log is shorter than its keys (offset ${off})')
				}
				ws = off
				wn = got
			}
			unsafe { vmemcpy(&all[at], &win[int(off - ws)], kl) }
		}
		keys << all[at..at + kl]
		at += kl
	}
	return keys
}

// li_key_window — the window li_keys reads a log through
const li_key_window = 64 * 1024
