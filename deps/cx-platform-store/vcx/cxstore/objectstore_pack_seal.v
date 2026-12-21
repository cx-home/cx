module cxstore

import os

// objectstore_pack_seal.v — the active log seals in the BACKGROUND
// (cx-private#784 lever (2); store.md §10.1, "The active log seals off the
// commit path").
//
// A full log (16,384 objects or 8 MiB) used to seal on the group-commit
// leader, under the op-lock: its refs appended to the manifest, its objects
// written as a segment pack, both flushed `full`, and the log reset — several
// MB through the device's cache on one writer's commit, a 30-80 ms stall every
// ~3,300 W=1 appends, with every other writer queued behind the lock.
//
// Now the seal is RocksDB's memtable switch:
//   1. seal_rotate (leader, lock held, no flush of the big data): the full log
//      is renamed to `.cxpack-sealing` and a fresh log takes the commits that
//      follow. Its objects stay readable from the renamed file (sealing_get)
//      and count as durable — they are, in it.
//   2. seal_write (a background worker, no lock, pure I/O): the sealing log's
//      objects are written as the reserved segment's temp file; the store
//      appends the log's refs records the manifest lacks,
//      and their `W <gen> <n>` line, to the manifest.
//   3. seal_adopt (lock held): the segment is renamed into place and joins
//      the held-open set, and the sealing log is deleted.
//
// Crash order: until the adoption deletes it the sealing log is on disk, and
// an open replays it before the active log (its refs past the manifest's `W`
// line for its generation, then the active log's past theirs) and finishes
// the seal there. A kill after the segment's rename and before the log's
// removal leaves its objects in both, which content addressing dedups. At
// most one seal is in flight: a log that fills again first waits for it.

const pack_sealing_name = '.cxpack-sealing'

// pack_spare_name — the next active log, made ready by a seal's worker: its
// header written and flushed `full` off the op-lock, so the rotation that
// takes it renames it into place and flushes nothing (cx-platform-store#60).
const pack_spare_name = '.cxpack-spare'

// SealingLog — the log a background seal is writing into a segment.
struct SealingLog {
mut:
	on  bool
	gen u64
	// its objects (cx-platform-store#17)
	idx       LogIndex
	refs      []string // refs records the manifest lacks
	refs_base int      // refs records before them the manifest holds
	text_refs bool
	lin       []string // lineage records the sidecar lacks (cx-platform-store#25)
	lin_base  int      // lineage records before them the sidecar holds
	lin_ok    bool     // a CXPKLOG4 / CXPKLOG5 log
	compact   bool     // a CXPKLOG5 log (compact `C` lineage records)
	seg       int      // the segment number reserved for it
	bgen      u64      // the backend generation at the rotation
	arena     RecArena // its kept records' memory with CX_2037_LEANAPP=1 (P22X step 3)
}

// SealSpec — what a background seal writes (immutable; no backend state).
pub struct SealSpec {
pub:
	path string // the sealing log
	tmp  string // the segment's temp file
	seg  string // the segment's final name
	// the sealing log's objects
	idx   LogIndex
	keyed bool
	refs  string // the refs records the manifest lacks, joined
	gen   u64    // the sealing log's generation
	n     int    // refs records the sealing log holds in all
	lin   string // the lineage records the sidecar lacks, joined (cx-platform-store#25)
	lin_n int    // lineage records the sealing log holds in all
pub mut:
	// cx-platform-store#60: at `background` the rotation leaves the closed
	// log's device flush to the seal job (seal_log_flush, its first step), so
	// the writer that rotates makes none under the op-lock
	flush_log bool
	// the spare log the job creates for the next rotation, its header flushed
	// `full` off the lock (seal_spare_create; '' none), and its generation
	spare     string
	spare_gen u64
	// cx-platform-store#151 P5: the spare is a v6 log (the backend's runs are on)
	spare_v6 bool
	// spare_reserve — the most the spare reserves past the sealing log's size
	// (cx-platform-store#17; 0 none): the next log owns its blocks from its
	// first append
	spare_reserve i64
}

// sealing_on — a seal is in flight (or an open found one to finish).
pub fn (b &PackObjectBackend) sealing_on() bool {
	return b.sealing.on
}

// sealing_gen — the sealing log's generation (0: no seal in flight).
pub fn (b &PackObjectBackend) sealing_gen() u64 {
	return if b.sealing.on { b.sealing.gen } else { u64(0) }
}

// seal_spec_requeued — cx-private#2037 P28X (CX_2037_SEALNOW): a seal that
// rotated beside a checkpoint job in flight appends its refs and lineage
// records only after the job's adoption, which may have marked a prefix of
// them persisted (sealing_refs_persisted_upto / sealing_lin_persisted_upto):
// `spec` with the records the manifest and the sidecar still lack.
pub fn (b &PackObjectBackend) seal_spec_requeued(spec SealSpec) SealSpec {
	now := b.seal_spec()
	return SealSpec{
		...spec
		refs:  now.refs
		n:     now.n
		lin:   now.lin
		lin_n: now.lin_n
	}
}

// has_sealing_log — does the store's directory hold a sealing log (a seal a
// kill cut short)? Its objects and refs are the store's as much as the active
// log's are: an open that finds no pack, a header-only active log and a
// recordless manifest beside it is not a fresh root (cx-platform-store#33).
pub fn (b &PackObjectBackend) has_sealing_log() bool {
	p := b.sealing_path()
	return os.exists(p) && os.file_size(p) > u64(pack_active_hdr2)
}

fn (b &PackObjectBackend) sealing_path() string {
	return os.join_path(b.dir, pack_sealing_name)
}

// sealing_get answers an object the sealing log holds, or none.
fn (b &PackObjectBackend) sealing_get(key []u8) ?[]u8 {
	if !b.sealing.on {
		return none
	}
	if i := b.sealing.idx.find_in(key, b.sealing_src()) {
		l := b.sealing.idx.loc(i)
		return active_log_pread(b.sealing_path(), l.off, l.len)
	}
	return none
}

// sealing_src — where the sealing log's index reads its keys (cx-platform-store#212 P2)
@[inline]
fn (b &PackObjectBackend) sealing_src() LiSrc {
	return LiSrc{
		dir:  b.dir
		name: pack_sealing_name
	}
}

// sealing_has — the object is durable in the sealing log.
@[inline]
fn (b &PackObjectBackend) sealing_has(key []u8) bool {
	return b.sealing.on && b.sealing.idx.has_in(key, b.sealing_src())
}

// seal_spec answers what finishing the in-flight seal writes.
pub fn (b &PackObjectBackend) seal_spec() SealSpec {
	seg := os.join_path(b.dir, b.seg_name(b.sealing.seg))
	return SealSpec{
		path:  b.sealing_path()
		tmp:   seg + '.tmp'
		seg:   seg
		idx:   b.sealing.idx
		keyed: b.keyed
		refs:  b.sealing.refs.join('')
		gen:   b.sealing.gen
		n:     b.sealing.refs_base + b.sealing.refs.len
		lin:   b.sealing.lin.join('')
		lin_n: b.sealing.lin_base + b.sealing.lin.len
	}
}

// seal_rotate starts a seal: the full log becomes the sealing log, and a
// fresh log takes the commits that follow. The caller (lock held) finishes it
// with seal_write and seal_adopt — in a worker, or at once.
pub fn (mut b PackObjectBackend) seal_rotate() !SealSpec {
	b.leadio_settle()!
	if b.sealing.on {
		return error('cxstore: a seal is already in flight')
	}
	// cx-platform-store#151 P5: the log's run records are the only home of
	// their frames until the store seals them into run objects
	// (store/journal_run_seal.v, before it lets the log rotate): a rotation
	// would take them into a sealing log, whose run records are not read
	if b.active_runs.len > 0 {
		return error('cxstore: the active log holds ${b.active_runs.len} run records the store has not sealed — the log does not rotate before their seal')
	}
	g_pack_active_rotations++
	path := b.active_path()
	// #784 W1: a batch appended under defer_sync, its fsync still owed by the
	// group-commit leader, is in the log being rotated out. Its bytes reach the
	// drive here (a plain fsync), and the fresh log's `full` flush drains the
	// drive's cache with them. Before, the leader found no log descriptor to
	// flush once the rotation had closed it, and acknowledged that batch with
	// its bytes still in the page cache until the seal job's own flush.
	owed := b.sync_owed
	// cx-platform-store#60: at `background` with no flush owed, the closed
	// log's flush is the seal job's first step (seal_log_flush), a `full` one,
	// off the op-lock: every writer queued behind a rotation waited out its
	// device flushes (~1 write in 1,000 at 2.5-5.4 ms on four writers)
	bg_off := !owed && b.active_log.level == .background && log_flush_off_lock()
	b.active_log.map_settle()!
	if owed {
		fd := b.active_log.fd_now()
		if fd >= 0 && !sync_plain(fd) {
			return error('cxstore: active log ${path}: its fsync before the rotation failed')
		}
	} else if b.active_log.level == .background && !bg_off {
		// DUR-1 (store.md §10.1): at `background` the log holds acknowledged
		// bytes the store's flusher has not covered yet, and once the log is
		// closed the flusher no longer holds it: they reach the device here,
		// as an owed batch's do, and the fresh log's `full` flush drains the
		// drive's cache with them
		fd := b.active_log.fd_now()
		if fd >= 0 && !sync_plain(fd) {
			return error('cxstore: active log ${path}: its fsync before the rotation failed')
		}
	}
	b.active_log.close()
	b.active_log.kend = -1
	// cx-platform-store#151 P5: the fresh log is v6 when the backend's runs are on
	v6 := b.runs_on
	os.mv(path, b.sealing_path()) or {
		return error('cxstore: active log ${path}: rotation failed: ${err.msg()}')
	}
	held_replaced()
	b.sealing = SealingLog{
		on:        true
		gen:       b.active_gen
		idx:       b.active
		refs:      b.active_refs
		refs_base: b.active_refs_base
		text_refs: b.active_text_refs
		lin:       b.active_lin
		lin_base:  b.active_lin_base
		lin_ok:    !b.active_lin_off
		seg:       b.next_seg
		bgen:      b.gen
		arena:     b.rec_arena // P22X step 3: the records go with their log
	}
	b.rec_arena = RecArena{}
	b.next_seg++
	// with no flush owed, the fresh log is the spare the last seal's job made
	// (its header already flushed `full`): renamed into place, no device flush
	// (any spare is forgotten here: this rotation's job writes the next one
	// at the same path)
	sg := b.spare_gen
	b.spare_gen = 0
	mut gen := u64(0)
	// (a spare not in the log form the backend writes is not taken)
	if !owed && sg != 0 && spare_form_is(b.spare_path(), v6) {
		mut took := true
		os.mv(b.spare_path(), path) or { took = false }
		if took {
			gen = sg
		}
	}
	if gen == 0 {
		gen = pack_active_new_gen()
		// the leader flushes the fresh log `full` off the op-lock (take_sync_fd):
		// that one device flush makes its header and the rotated batch durable
		// together, and the rotation holds the lock for no device flush
		defer_flush := owed && b.defer_sync
		pack_active_create_runs(path, gen, []u8{}, true, !defer_flush, 0, v6) or {
			return error('cxstore: active log ${path}: a fresh log after the rotation failed: ${err.msg()}')
		}
		if defer_flush {
			b.rot_fd = active_log_open_ro(path)
			if b.rot_fd < 0 {
				return error('cxstore: active log ${path}: the fresh log could not be opened for its flush')
			}
		} else if owed {
			// the header's `full` flush drained the rotated batch
			b.sync_owed = false
		}
	}
	b.active_gen = gen
	b.active = LogIndex{}
	b.active_bytes = 0
	b.runs_dead = 0
	b.runs_dead_at = []int{}
	b.active_refs = []string{}
	b.active_refs_base = 0
	b.active_text_refs = false
	b.active_lin = []string{}
	b.active_lin_base = 0
	b.active_lin_off = false // the fresh log is a v5 one
	b.lin_full = false
	b.seal_due = false
	b.log_v6 = v6
	mut spec := b.seal_spec()
	spec.flush_log = bg_off
	if log_flush_off_lock() {
		spec.spare = b.spare_path()
		spec.spare_gen = pack_active_new_gen()
		spec.spare_reserve = b.active_log.reserve
		spec.spare_v6 = b.runs_on
	}
	return spec
}

fn (b &PackObjectBackend) spare_path() string {
	return os.join_path(b.dir, pack_spare_name)
}

// spare_ready — a seal's worker made the spare log `spec` names (caller holds
// the op-lock: the next rotation takes it).
pub fn (mut b PackObjectBackend) spare_ready(spec SealSpec) {
	if spec.spare != '' && spec.spare == b.spare_path() {
		b.spare_gen = spec.spare_gen
	}
}

// spare_drop — the spare log is removed (a close): an open never reads it, a
// later seal's worker writes a fresh one.
pub fn (mut b PackObjectBackend) spare_drop() {
	if b.spare_gen != 0 {
		b.spare_gen = 0
		os.rm(b.spare_path()) or {}
	}
}

// seal_log_flush — the seal job's first step at `background`: the log the
// rotation closed, flushed `full` before its segment is written (the bytes
// the store acknowledged reach the device as the flusher would have made
// them, one flush; cx-platform-store#60). Pure I/O: no lock.
pub fn seal_log_flush(spec SealSpec) ! {
	if !spec.flush_log {
		return
	}
	fd := active_log_open_ro(spec.path)
	if fd < 0 {
		return error('cxstore: sealing log ${spec.path} could not be opened for its flush')
	}
	if !active_log_fsync(fd, .full) {
		return error('cxstore: sealing log ${spec.path}: its flush failed')
	}
}

// seal_spare_create — the seal job's last step: the spare log the next
// rotation takes, a fresh v4 header flushed `full` (pure I/O: no lock). The
// rotation renames it into place only once the adoption hands it over
// (spare_ready), so a spare an interrupted job left is never read.
pub fn seal_spare_create(spec SealSpec) ! {
	if spec.spare == '' {
		return
	}
	// cx-platform-store#17: the next log owns blocks for what this one held
	// and as much again (at most spare_reserve more), reserved here, off the
	// commit path, and made durable by the header's own `full` flush
	mut r := i64(0)
	if spec.spare_reserve > 0 {
		held := i64(os.file_size(spec.path))
		r = held + if held < spec.spare_reserve { held } else { spec.spare_reserve }
	}
	pack_active_create_runs(spec.spare, spec.spare_gen, []u8{}, true, true, r, spec.spare_v6)!
}

// log_flush_off_lock — the platform can flush a log through a descriptor of
// its own (not on Windows: active_log_open_ro answers none there).
fn log_flush_off_lock() bool {
	$if windows {
		return false
	} $else {
		return true
	}
}

// seal_window — the most of the sealing log seal_write holds at once
// (cx-platform-store#194): the log was mapped whole, up to 8 MB file-backed,
// and its resident pages set the maxrss peak of a long `full` run.
const seal_window = 256 * 1024

// SealLogWindow — the sealing log read through one held buffer: an object
// inside the window is a view of it; past it the window is read again from the
// object's offset (an object larger than the window is read whole into a
// buffer of its own, once).
struct SealLogWindow {
	fd   int
	path string
	idx  LogIndex
	size i64
mut:
	buf   []u8
	start i64
	n     int
	big   []u8
}

fn (mut w SealLogWindow) blob(i int) ![]u8 {
	l := w.idx.loc(i)
	if l.off < 0 || l.off + i64(l.len) > w.size {
		return error('cxstore: sealing log ${w.path} is shorter than its objects (offset ${l.off})')
	}
	if l.off >= w.start && l.off + i64(l.len) <= w.start + i64(w.n) {
		at := int(l.off - w.start)
		return w.buf[at..at + l.len]
	}
	if l.len > w.buf.len {
		w.big = []u8{len: l.len}
		if active_log_pread_into(w.fd, mut w.big, l.len, l.off) != l.len {
			return error('cxstore: sealing log ${w.path} is shorter than its objects (offset ${l.off})')
		}
		return w.big
	}
	want := if w.size - l.off < i64(w.buf.len) { int(w.size - l.off) } else { w.buf.len }
	got := active_log_pread_into(w.fd, mut w.buf, want, l.off)
	if got < l.len {
		return error('cxstore: sealing log ${w.path} is shorter than its objects (offset ${l.off})')
	}
	w.start = l.off
	w.n = got
	return w.buf[0..l.len]
}

// seal_write writes the sealing log's objects as the segment's temp file
// (pure I/O: no lock, no backend state — a worker runs it). It reads the log
// in windows of seal_window bytes (cx-platform-store#194); where the platform
// gives no descriptor (Windows) it reads the log whole.
pub fn seal_write(spec SealSpec) ! {
	n := spec.idx.len()
	if n == 0 {
		return
	}
	fd := active_log_open_ro(spec.path)
	if fd >= 0 {
		defer {
			active_log_close(fd)
		}
		keys := spec.idx.li_keys(LiSrc{ fd: fd, path: spec.path })!
		mut w := SealLogWindow{
			fd:   fd
			path: spec.path
			idx:  spec.idx
			size: i64(os.file_size(spec.path))
			buf:  []u8{len: seal_window}
		}
		_ := write_pack_entries_src(spec.tmp, keys, mut w, false, pack_filter_kind_xor,
			spec.keyed, true)!
		return
	}
	data, ptr, mlen := active_log_map(spec.path)!
	defer {
		active_log_unmap(ptr, mlen)
	}
	keys := spec.idx.li_keys(li_src_mem(data, spec.path))!
	mut blobs := [][]u8{cap: n}
	for i in 0 .. n {
		l := spec.idx.loc(i)
		if l.off < 0 || l.off + i64(l.len) > i64(data.len) {
			return error('cxstore: sealing log ${spec.path} is shorter than its objects (offset ${l.off})')
		}
		blobs << data[int(l.off)..int(l.off) + l.len]
	}
	_ := write_pack_entries(spec.tmp, keys, blobs, false, pack_filter_kind_xor, spec.keyed,
		true)!
}

// seal_adopt installs the sealed segment and removes the sealing log (lock
// held). The refs records the log held are in the manifest by now (the
// store appended them, with their `W` line, before calling this).
pub fn (mut b PackObjectBackend) seal_adopt(spec SealSpec) ! {
	if !b.sealing.on {
		return
	}
	if b.sealing.bgen != b.gen {
		return error('cxstore: the segment set was replaced during a seal')
	}
	if spec.idx.len() > 0 {
		os.mv(spec.tmp, spec.seg) or {
			os.rm(spec.tmp) or {}
			return error('cxstore: sealed segment install failed: ${err.msg()}')
		}
		if r := pack_ref_open(spec.seg, b.packfd) {
			b.olp_hold()
			b.packs << r
			b.olp_unhold()
		} else {
			b.reopen_packs()
		}
		b.seg_ver++
		b.segs << SegInfo{
			idx:  b.sealing.seg
			size: spec.idx.len()
			ver:  b.seg_ver
		}
	}
	os.rm(spec.path) or {}
	held_replaced()
	mut sa := b.sealing.arena
	b.sealing = SealingLog{}
	sa.free_all() // P22X step 3: the sealing log's records are dropped with it
}

// LogRefs — one log's refs records as an open found them, with its
// generation: the store applies the ones past the manifest's `W` line for it.
pub struct LogRefs {
pub:
	refs []string
	gen  u64
}

// logs_refs_replayed — the sealing log's refs records (when an open found
// one), then the active log's.
pub fn (b &PackObjectBackend) logs_refs_replayed() []LogRefs {
	mut out := []LogRefs{}
	if b.sealing.on {
		out << LogRefs{
			refs: b.sealing.refs.clone()
			gen:  b.sealing.gen
		}
	}
	out << LogRefs{
		refs: b.active_refs.clone()
		gen:  b.active_gen
	}
	return out
}

// sealing_refs_persisted_upto — the manifest holds the first n refs records
// of the sealing log (the reopen found its `W` line).
// logs_lin_replayed — the lineage records each log holds that the sidecar
// lacks, with its generation and its count of lineage records in all: the
// sealing log's first (it is the older), then the active log's
// (cx-platform-store#25).
pub fn (b &PackObjectBackend) logs_lin_replayed() []LogLin {
	mut out := []LogLin{}
	if b.sealing.on {
		out << LogLin{
			lin:  b.sealing.lin.clone()
			base: b.sealing.lin_base
			gen:  b.sealing.gen
		}
	}
	out << LogLin{
		lin:  b.active_lin.clone()
		base: b.active_lin_base
		gen:  b.active_gen
	}
	return out
}

pub struct LogLin {
pub:
	lin  []string // the log's lineage records past `base`, in order
	base int      // lineage records before them the sidecar holds
	gen  u64
}

// sealing_lin_persisted_upto — the sidecar holds the first n lineage records
// of the sealing log.
pub fn (mut b PackObjectBackend) sealing_lin_persisted_upto(n int) {
	total := b.sealing.lin_base + b.sealing.lin.len
	k := if n > total { total } else { n }
	drop := k - b.sealing.lin_base
	if drop > 0 {
		b.sealing.lin = b.sealing.lin[drop..].clone()
		b.sealing.lin_base = k
	}
}

pub fn (mut b PackObjectBackend) sealing_refs_persisted_upto(n int) {
	total := b.sealing.refs_base + b.sealing.refs.len
	k := if n > total { total } else { n }
	drop := k - b.sealing.refs_base
	if drop > 0 {
		b.sealing.refs = b.sealing.refs[drop..].clone()
		b.sealing.refs_base = k
	}
}

// sealing_replay reads a sealing log an open found (a seal a kill cut short):
// its objects become the sealing set, its refs records the sealing refs, and
// the segment it was to become is reserved. Answers its objects for the
// eager load. Its records were whole when it was renamed; a damaged tail is
// read up to its last whole record, and the log is never rewritten here.
fn (mut b PackObjectBackend) sealing_replay() ![]KeyedPayload {
	mut sa := b.sealing.arena
	b.sealing = SealingLog{}
	sa.free_all()
	path := b.sealing_path()
	if !os.exists(path) {
		return []KeyedPayload{}
	}
	d := os.read_bytes(path) or {
		return error('cxstore: sealing log ${path} unreadable: ${err.msg()}')
	}
	mut s := SealingLog{
		on: true
	}
	mut at := 0
	mut v6 := false
	if d.len >= pack_active_hdr2 && d[..pack_active_magic6.len].bytestr() == pack_active_magic6 {
		// cx-platform-store#151 P5: a v6 log is a v5 one that may hold run records
		s.gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		s.lin_ok = true
		s.compact = true
		v6 = true
	} else if d.len >= pack_active_hdr2 && d[..pack_active_magic5.len].bytestr() == pack_active_magic5 {
		s.gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		s.lin_ok = true
		s.compact = true
	} else if d.len >= pack_active_hdr2 && d[..pack_active_magic4.len].bytestr() == pack_active_magic4 {
		s.gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		s.lin_ok = true
	} else if d.len >= pack_active_hdr2 && d[..pack_active_magic3.len].bytestr() == pack_active_magic3 {
		s.gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
	} else if d.len >= pack_active_hdr2 && d[..pack_active_magic2.len].bytestr() == pack_active_magic2 {
		s.gen = (u64(pack_active_get_u32(d, 8)) << 32) | u64(pack_active_get_u32(d, 12))
		at = pack_active_hdr2
		s.text_refs = true
	} else {
		return error('cxstore: sealing log ${path} has no ${pack_active_magic4} header — not a log this engine wrote')
	}
	mut out := []KeyedPayload{}
	for at + 8 <= d.len {
		klen := int(pack_active_get_u32(d, at))
		blen := int(pack_active_get_u32(d, at + 4))
		end := at + 8 + klen + blen
		if klen < 0 || blen < 0 || end + 4 > d.len {
			break
		}
		if crc32_ieee(d[at..end]) != pack_active_get_u32(d, end) {
			break
		}
		blob := d[at + 8 + klen..end]
		if klen == 0 {
			lines := if s.text_refs {
				blob.bytestr()
			} else {
				(digest_unpack(blob) or {
					return error('cxstore: sealing log ${path}: a refs record is malformed: ${err.msg()}')
				}).bytestr()
			}
			s.refs << if rec_arena_on() { s.arena.keep(lines) } else { lines }
			at = end + 4
			continue
		}
		if klen == 1 && s.lin_ok && (d[at + 8] == pack_active_lin_key
			|| (d[at + 8] == pack_active_compact_key && s.compact)) {
			refs, acts := if d[at + 8] == pack_active_compact_key {
				pack_active_compact_split(blob) or {
					return error('cxstore: sealing log ${path}: a compact lineage record is malformed: ${err.msg()}')
				}
			} else {
				pack_active_lin_split(blob) or {
					return error('cxstore: sealing log ${path}: a lineage record is malformed: ${err.msg()}')
				}
			}
			if refs != '' {
				s.refs << if rec_arena_on() { s.arena.keep(refs) } else { refs }
			}
			s.lin << if rec_arena_on() { s.arena.keep(acts) } else { acts }
			at = end + 4
			continue
		}
		if klen == 1 && v6 && d[at + 8] == pack_active_run_key {
			// a run record: the store sealed it into run objects before the
			// log rotated (seal_rotate refuses a log with unsealed ones), so the
			// sealing log's copy is not the store's to read
			at = end + 4
			continue
		}
		key := d[at + 8..at + 8 + klen].clone()
		at = end + 4
		if s.idx.has_in(key, li_src_mem(d, '')) {
			continue
		}
		if !b.keyed && compare_bytes(object_name(blob), key) != 0 {
			return error('cxstore: sealing log ${path} holds keyed (encrypted) records — reopen the store with its encrypt-key-id')
		}
		out << KeyedPayload{
			key:  key
			blob: blob.clone()
		}
		if b.packs_have(key) {
			continue // the segment was installed before a kill cut the removal
		}
		_ := s.idx.add_in(key, ActiveLoc{
			off: i64(at - 4 - blen)
			len: blen
		}, li_src_mem(d, ''))
	}
	s.seg = b.next_seg
	s.bgen = b.gen
	b.next_seg++
	b.sealing = s
	return out
}

// ── the journal's runs at the seal (cx-platform-store#151 P5) ──────────────

// run_log_bytes — the bytes of the run records the active log holds (the
// store seals them into run objects past a bound: store/journal_run_seal.v)
pub fn (b &PackObjectBackend) run_log_bytes() i64 {
	return b.run_bytes
}

// seen_sealed — a run record of this log, or of a log before it, has been sealed
// (cx-platform-store#212 P1); run_mark_sealed — the store knows of sealed runs the log does
// not show (a stream's list read at an open)
pub fn (b &PackObjectBackend) seen_sealed() bool {
	return b.runs_seen_sealed
}

pub fn (mut b PackObjectBackend) run_mark_sealed() {
	b.runs_seen_sealed = true
}

// run_prefix_of — how many of the log's first run records hold at least `bytes` bytes no run
// object holds yet (all of them when they hold less): what one background seal takes of a
// longer log (cx-platform-store#212 P1). Records already sealed (runs_dead_at) pass uncounted,
// so a prefix is never only those.
pub fn (b &PackObjectBackend) run_prefix_of(bytes i64) int {
	mut n := i64(0)
	for i, l in b.active_runs {
		if i in b.runs_dead_at {
			continue
		}
		n += l.len
		if n >= bytes {
			return i + 1
		}
	}
	return b.active_runs.len
}

// runs_sealed — the store sealed every run record the active log holds into
// run objects (a commit staged with them): a rotation or a reset no longer
// carries them, and the log's next run record is run 0 again. The records stay
// in the file until the log's seal removes it; an open replays them and the
// store skips the frames its run objects hold.
pub fn (mut b PackObjectBackend) runs_sealed() {
	for i, l in b.active_runs {
		if i in b.runs_dead_at {
			continue // counted when the open found it sealed (run_dead_mark)
		}
		b.active_bytes -= l.len
		b.runs_dead += l.len
	}
	b.runs_dead_at = []int{}
	if b.active_bytes < 0 {
		b.active_bytes = 0
	}
	b.active_runs = []ActiveLoc{}
	b.run_bytes = 0
	b.runs_seen_sealed = true
}

// runs_dead_live — cx-platform-store#154 P19b: the bytes of sealed runs' records
// the active log file still holds (runs_dead), and what it holds live
// (active_bytes: its objects and unsealed runs). A background run seal (P12)
// installs its prefix while later appends keep the log holding, so up to the
// 8 MiB bound every sealed record is kept twice, raw here and in its run
// object; the store's last close seals the rest and rotates when the dead
// outweigh the live (store/stdlib_store.v).
pub fn (b &PackObjectBackend) runs_dead_live() (i64, i64) {
	return b.runs_dead, i64(b.active_bytes)
}

// run_live_bytes — cx-platform-store#154 P19c: the bytes of the log's run
// records no run object holds yet (what a seal of the log reads and splices)
pub fn (b &PackObjectBackend) run_live_bytes() i64 {
	mut n := i64(0)
	for i, l in b.active_runs {
		if i !in b.runs_dead_at {
			n += l.len
		}
	}
	return n
}

// run_dead_mark — cx-platform-store#154 P19c: the log's run record `i` is one
// the store's run objects already hold (an open's directory found it sealed,
// not yet rotated away: jrun_dir_load). Its bytes count as dead, so the
// store's last close seals the rest and rotates (runs_dead_live), as it does
// for the records a seal of this process installed. Marked once.
pub fn (mut b PackObjectBackend) run_dead_mark(i int) {
	if i < 0 || i >= b.active_runs.len || i in b.runs_dead_at {
		return
	}
	l := b.active_runs[i]
	b.runs_dead_at << i
	b.runs_seen_sealed = true
	b.runs_dead += l.len
	b.active_bytes -= l.len
	if b.active_bytes < 0 {
		b.active_bytes = 0
	}
}

// run_seal_due — mark the active log due to seal (the store sealed its runs:
// the rotation removes their records from disk)
pub fn (mut b PackObjectBackend) run_seal_due() {
	if b.active_refs.len > 0 || b.active_lin.len > 0 {
		b.seal_due = true
	}
}

// spare_form_is — the spare log at `path` is in the form a fresh log takes
// (v6 when `v6`): a spare made before the backend's runs were turned on is
// not taken
fn spare_form_is(path string, v6 bool) bool {
	m := active_log_pread(path, 0, 8) or { return false }
	return (m.bytestr() == pack_active_magic6) == v6
}

// run_pending_count — the runs staged for the next flush
pub fn (b &PackObjectBackend) run_pending_count() int {
	return b.run_pending.len
}

// RunRecords — the active log's run records read one at a time into ONE
// buffer (cx-platform-store#151 P9 jrn-seal-stream: the seal read each record
// with its own open + pread + close into a fresh array, 12,000 of them for
// 12,000 one-append commits). One descriptor for the reader's life.
pub struct RunRecords {
	be   &PackObjectBackend = unsafe { nil }
	path string
	// a detached reader (P12, run_records_detached): the locations it was
	// given, read with no backend (a background seal's worker)
	locs []ActiveLoc
	gen  u64
	// cx-platform-store#224 S2: a twin (RunRecords.twin) reads through another reader's
	// descriptor with its own window; its close leaves the descriptor to that reader
	twin bool
mut:
	fd   int = -1
	buf  []u8
	woff i64 // the log offset the buffer holds from
	wlen int // and the bytes it holds
}

// run_records — a reader of the active log's run records (close it)
pub fn (mut b PackObjectBackend) run_records() RunRecords {
	path := b.active_path()
	// the last reader's window (taken: two readers never share one; it holds no
	// byte of this log yet, wlen 0)
	win := unsafe { b.run_window }
	b.run_window = []u8{}
	return RunRecords{
		be:   b
		path: path
		fd:   active_log_open_ro(path)
		buf:  win
	}
}

// run_len — the bytes of the log's run record `i` (0: none)
pub fn (b &PackObjectBackend) run_len(i int) int {
	if i < 0 || i >= b.active_runs.len {
		return 0
	}
	return b.active_runs[i].len
}

// the log span a reader holds at a time
const run_records_window = 16 * 1024

// read — the body of run record `i`, in the reader's buffer: valid until the
// next read. The buffer holds a window of the log (records lie in log order),
// so one pread serves every record inside it.
pub fn (mut r RunRecords) read(i int) ![]u8 {
	if i < 0 || i >= r.count() {
		return error('cxstore: no run record ${i}')
	}
	l := if r.be != unsafe { nil } { r.be.active_runs[i] } else { r.locs[i] }
	$if !windows {
		if r.fd >= 0 {
			if l.off >= r.woff && l.off + i64(l.len) <= r.woff + i64(r.wlen) {
				s := int(l.off - r.woff)
				return r.buf[s..s + l.len]
			}
			// the buffer: the window, or a record past it + 1/8 (a page of
			// frames is ~35 KB, and its neighbours a few bytes more or less)
			if r.buf.len < l.len {
				r.buf = []u8{len: if l.len > run_records_window { l.len + l.len / 8 } else { run_records_window }}
			}
			want := r.buf.len
			r.wlen = 0
			mut got := 0
			for got < want {
				n := unsafe { C.pread(r.fd, &r.buf[got], usize(want - got), l.off + i64(got)) }
				if n < 0 && C.errno == C.EINTR {
					continue
				}
				if n <= 0 {
					break // the log's end
				}
				got += int(n)
			}
			if got < l.len {
				return error('cxstore: active log: run record ${i} did not read')
			}
			r.woff = l.off
			r.wlen = got
			return r.buf[..l.len]
		}
	}
	return active_log_pread(r.path, l.off, l.len) or {
		return error('cxstore: active log: run record ${i} did not read')
	}
}

// run_records_detached — a reader of the log's first `n` run records that
// holds their locations itself and no backend (cx-platform-store#151 P12
// jrn-seal-background: a worker reads them with no lock while the store takes
// appends). Its descriptor is opened now, under the caller's op-lock: a
// rotation or a reset after it replaces the path, not the file it reads. The
// adoption holds the store to the same records (same_prefix).
pub fn (b &PackObjectBackend) run_records_detached(n int) RunRecords {
	path := b.active_path()
	k := if n < 0 { 0 } else if n > b.active_runs.len { b.active_runs.len } else { n }
	return RunRecords{
		path: path
		fd:   active_log_open_ro(path)
		locs: b.active_runs[..k].clone()
		gen:  b.active_gen
	}
}

// twin — a second reader of a detached reader's records (cx-platform-store#224 S2: a seal's
// pool thread reads the runs it splices): the same locations and descriptor (pread keeps no
// offset), its own window. Close it before the reader it twins.
pub fn (r &RunRecords) twin() RunRecords {
	return RunRecords{
		path: r.path
		locs: r.locs
		gen:  r.gen
		twin: true
		fd:   r.fd
	}
}

// read_len — the bytes of run record `i` the reader reads (0: none)
pub fn (r &RunRecords) read_len(i int) int {
	n := r.count()
	if i < 0 || i >= n {
		return 0
	}
	return if r.be != unsafe { nil } { r.be.active_runs[i].len } else { r.locs[i].len }
}

// count — the run records the reader reads
pub fn (r &RunRecords) count() int {
	return if r.be != unsafe { nil } { r.be.active_runs.len } else { r.locs.len }
}

// same_prefix — the backend's log is the one a detached reader was made on
// and its first run records are the reader's, where they were (P12: a
// background seal is adopted only then)
pub fn (r &RunRecords) same_prefix(b &PackObjectBackend) bool {
	if r.gen != b.active_gen || r.path != b.active_path() || b.active_runs.len < r.locs.len {
		return false
	}
	for i, l in r.locs {
		m := b.active_runs[i]
		if m.off != l.off || m.len != l.len {
			return false
		}
	}
	return true
}

// runs_sealed_prefix — the store sealed the log's first `n` run records into
// run objects (a background seal's adoption, P12): the backend forgets them,
// and the log's later run records are numbered from 0 again. As runs_sealed,
// their bytes stay in the file until the log's seal removes it.
pub fn (mut b PackObjectBackend) runs_sealed_prefix(n int) {
	if n >= b.active_runs.len {
		b.runs_sealed()
		return
	}
	if n <= 0 {
		return
	}
	for i, l in b.active_runs[..n] {
		b.run_bytes -= l.len
		if i in b.runs_dead_at {
			continue // counted when the open found it sealed (run_dead_mark)
		}
		b.active_bytes -= l.len
		b.runs_dead += l.len
	}
	if b.runs_dead_at.len > 0 {
		mut at := []int{}
		for i in b.runs_dead_at {
			if i >= n {
				at << i - n
			}
		}
		b.runs_dead_at = at
	}
	if b.active_bytes < 0 {
		b.active_bytes = 0
	}
	b.active_runs = b.active_runs[n..].clone()
	b.runs_seen_sealed = true
}

// close — let the reader's descriptor go
pub fn (mut r RunRecords) close() {
	if r.twin {
		r.fd = -1
		r.buf = []u8{}
		r.wlen = 0
		return
	}
	if r.fd >= 0 {
		C.close(r.fd)
		r.fd = -1
	}
	if r.be != unsafe { nil } && r.buf.len > 0 && r.buf.len <= pack_active_keep_flush {
		// the window goes back to the backend for the next reader (run_window)
		mut b := unsafe { r.be }
		b.run_window = r.buf
		r.buf = []u8{}
		r.wlen = 0
	}
}
