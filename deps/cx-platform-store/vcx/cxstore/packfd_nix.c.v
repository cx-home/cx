module cxstore

import os
import sync
import sync.stdatomic

// cx-private#2037 LEVERS P10X (S-D + M-E): what a held pack costs the process
// besides its bytes on disk — the open() calls the off-lock warm read makes
// (one per first touch while it opens the pack itself) and the bytes of pack
// mappings live now (their touched pages are file pages of the resident set).
// Counted for the tests and the read; this module is built without globals.
@[heap]
struct PackFdCounts {
mut:
	opens  u64 // open() calls warm_pack_object made
	mapped i64 // bytes of pack mappings live now
	maps   u64 // pack mappings made (open_pack_mapped), ever
}

const pack_fd_counts_ = unsafe { &PackFdCounts(counter_struct_noscan(sizeof(PackFdCounts))) }

// pack_fd_counts — (open() calls the warm read made, bytes of pack mappings
// live now)
pub fn pack_fd_counts() (u64, i64) {
	unsafe {
		return stdatomic.load_u64(&pack_fd_counts_.opens), stdatomic.load_i64(&pack_fd_counts_.mapped)
	}
}

// pack_fd_counts_reset zeroes the open() count (tests); the mapped bytes are
// a level, not a count, and stay
pub fn pack_fd_counts_reset() {
	unsafe { stdatomic.store_u64(&pack_fd_counts_.opens, 0) }
}

@[inline]
fn pack_fd_note_open() {
	unsafe { stdatomic.add_u64(&pack_fd_counts_.opens, 1) }
}

// pack_fd_maps — pack mappings made so far (a fold's transient sources too)
pub fn pack_fd_maps() u64 {
	unsafe {
		return stdatomic.load_u64(&pack_fd_counts_.maps)
	}
}

@[inline]
fn pack_fd_note_mapped(n i64) {
	if n > 0 {
		unsafe { stdatomic.add_u64(&pack_fd_counts_.maps, 1) }
	}
	unsafe { stdatomic.add_i64(&pack_fd_counts_.mapped, int(n)) }
}

// ── the held packs' descriptors (CX_2037_PACKFD) ───────────────────────────
//
// A held pack opened with the switch on keeps its file descriptor in this
// table for as long as the backend holds it — one descriptor a pack, at most
// pack_fd_cap — and every read of it is a pread through that descriptor: its
// filter is read once at the open, its footer blocks and entries when a
// lookup needs them; nothing of the pack is mapped. The warm read
// (warm_pack_object), which runs with no store lock and no reader, finds the
// held pack's descriptor here by the file's identity (device, inode) and
// takes a reference for the read, so a first touch makes no open(). A pack
// the backend lets go (a seal's reopen, a fold, a release) drops its own
// reference and the descriptor is closed when the last read using it ends —
// a warm read never reads a descriptor number that was closed and reused.

pub const pack_fd_cap = 64

struct PackFdEnt {
mut:
	dev  u64
	ino  u64
	fd   int
	refs int // the held reader's own (1 until it lets go) + warm reads in flight
	held bool
}

@[heap]
struct PackFdTable {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	ents []PackFdEnt
}

const pack_fd_table = &PackFdTable{}

// pack_fd_switch — CX_2037_PACKFD: on unless set to 0 (read by each backend open)
pub fn pack_fd_switch() bool {
	return os.getenv('CX_2037_PACKFD') != '0'
}

// pack_fd_live — descriptors the table holds now (held packs + reads in flight)
pub fn pack_fd_live() int {
	mut t := unsafe { pack_fd_table }
	t.mu.@lock()
	n := t.ents.len
	t.mu.unlock()
	return n
}

// pack_fd_hold opens `path` for a held reader and enters its descriptor:
// (fd, dev, ino, size), or none when the table is full or the open fails (the
// caller maps the pack, as the base does).
fn pack_fd_hold(path string) ?(int, u64, u64, i64) {
	mut t := unsafe { pack_fd_table }
	t.mu.@lock()
	full := t.ents.len >= pack_fd_cap
	t.mu.unlock()
	if full {
		return none
	}
	fd := C.open(&char(path.str), C.O_RDONLY | C.O_CLOEXEC)
	if fd < 0 {
		return none
	}
	mut st := C.stat{}
	if C.fstat(fd, &st) != 0 {
		C.close(fd)
		return none
	}
	t.mu.@lock()
	if t.ents.len >= pack_fd_cap {
		t.mu.unlock()
		C.close(fd)
		return none
	}
	t.ents << PackFdEnt{
		dev:  u64(st.st_dev)
		ino:  u64(st.st_ino)
		fd:   fd
		refs: 1
		held: true
	}
	t.mu.unlock()
	return fd, u64(st.st_dev), u64(st.st_ino), i64(st.st_size)
}

// pack_fd_let_go — the held reader of `fd` lets its pack go: its reference
// is dropped and the descriptor closed once no warm read uses it
fn pack_fd_let_go(fd int) {
	mut t := unsafe { pack_fd_table }
	t.mu.@lock()
	for i, e in t.ents {
		if e.fd == fd && e.held {
			t.ents[i].held = false
			t.ents[i].refs--
			if t.ents[i].refs <= 0 {
				t.ents.delete(i)
				C.close(fd)
			}
			break
		}
	}
	t.mu.unlock()
}

// pack_fd_take — the descriptor of the held pack that is the file (dev, ino),
// referenced for one read (pack_fd_give back), or -1 when no held pack is
fn pack_fd_take(dev u64, ino u64) int {
	if ino == 0 {
		return -1
	}
	mut t := unsafe { pack_fd_table }
	t.mu.@lock()
	for i, e in t.ents {
		if e.held && e.ino == ino && e.dev == dev {
			t.ents[i].refs++
			t.mu.unlock()
			return e.fd
		}
	}
	t.mu.unlock()
	return -1
}

// pack_fd_give — a read taken with pack_fd_take ends
fn pack_fd_give(fd int) {
	mut t := unsafe { pack_fd_table }
	t.mu.@lock()
	for i, e in t.ents {
		if e.fd == fd && e.refs > 0 {
			t.ents[i].refs--
			if t.ents[i].refs <= 0 && !t.ents[i].held {
				t.ents.delete(i)
				C.close(fd)
			}
			break
		}
	}
	t.mu.unlock()
}

// pack_pread_full reads buf.len bytes at `off` through `fd`; false when the
// file does not hold them
fn pack_pread_full(fd int, mut buf []u8, off i64) bool {
	mut have := 0
	for have < buf.len {
		n := int(C.pread(fd, voidptr(unsafe { &buf[have] }), usize(buf.len - have), off + i64(have)))
		if n <= 0 {
			return false
		}
		have += n
	}
	return true
}

// open_pack_fd opens a held pack read by pread (CX_2037_PACKFD): its header
// and footer block table are checked here as parse_pack checks them, its
// membership filter is read once into memory (checked whole), and its index
// blocks and entries are read when a lookup needs them. A pack this way does
// not suit — not footer-blocked and stamped (an older pack whose open walks
// its whole footer), or the table is full — is mapped as before.
pub fn open_pack_fd(path string) !PackReader {
	fd, dev, ino, size := pack_fd_hold(path) or { return open_pack_mapped(path) }
	r := pack_fd_parse(fd, dev, ino, size) or {
		pack_fd_let_go(fd)
		if err.msg() == 'cxstore: packfd: map' {
			return open_pack_mapped(path)
		}
		return err
	}
	return r
}

fn pack_fd_parse(fd int, dev u64, ino u64, size i64) !PackReader {
	// no cap on the size: every offset below is an i64 and every read a pread
	// (https://github.com/cx-home/cx-platform-store/issues/223: a pack past 2 GiB
	// was refused here and fell back to a map whose int length wrapped)
	if size < header_size + 8 {
		return error('cxstore: packfd: map')
	}
	mut head := []u8{len: header_size}
	if !pack_pread_full(fd, mut head, 0) {
		return error('cxstore: pack too small')
	}
	for i in 0 .. 8 {
		if head[i] != pack_magic[i] {
			return error('cxstore: bad magic')
		}
	}
	ver := read_u16(head, 8)
	if ver != pack_version && ver != pack_version_keyed && ver != pack_version_packed {
		return error('cxstore: unsupported version')
	}
	if crc32_ieee(head[..60]) != read_u32(head, 60) {
		return error('cxstore: header crc mismatch')
	}
	hflags := read_u16(head, 10)
	if hflags & pack_flag_footer_blocks == 0 || hflags & pack_flag_stamped == 0 {
		return error('cxstore: packfd: map')
	}
	mut tail := []u8{len: 16}
	if !pack_pread_full(fd, mut tail, size - 16) {
		return error('cxstore: pack too small')
	}
	flen := read_u64(tail, 8)
	if flen > u64(size) {
		return error('cxstore: bad footer length')
	}
	footer_start := size - 8 - i64(flen)
	if footer_start < header_size || footer_start > size - 8 {
		return error('cxstore: bad footer length')
	}
	// the footer (index + filter + block table) is read in int-sized pieces:
	// past max_int bytes (~48 M objects) it is refused, typed, never wrapped
	if flen > u64(max_int) {
		return error('cxstore: pack footer over 2 GiB (${flen} B)')
	}
	full_len := int(flen)
	if full_len < 12 {
		return error('cxstore: footer too small')
	}
	nb := int(read_u32(tail, 0))
	tab_rel := full_len - 8 - 4 * nb
	if nb < 1 || tab_rel < 4 || nb != (tab_rel + pack_footer_block - 1) / pack_footer_block {
		return error('cxstore: footer block table malformed')
	}
	// the block table, its count and the CRC over both
	mut tab := []u8{len: 4 * nb + 8}
	if !pack_pread_full(fd, mut tab, footer_start + tab_rel) {
		return error('cxstore: footer too small')
	}
	if crc32_ieee(tab[..4 * nb + 4]) != read_u32(tab, 4 * nb + 4) {
		return error('cxstore: footer crc mismatch')
	}
	r := PackReader{
		fd:        fd
		fdev:      dev
		fino:      ino
		fsize:     size
		ftabb:     unsafe { tab[..4 * nb] }
		fblocks:   true
		stamped:   true
		fbody:     footer_start
		fbody_len: tab_rel
		fok:       []u8{len: nb}
		keyed:     ver == pack_version_keyed
	}
	mut cnt := []u8{len: 4}
	if !r.fd_read(footer_start, mut cnt) {
		return error('cxstore: footer crc mismatch (block 0)')
	}
	count := read_u32(cnt, 0)
	if i64(4) + i64(count) * 44 > i64(tab_rel) {
		return error('cxstore: pack index count ${count} exceeds footer (corrupt/truncated pack)')
	}
	mut bloom := Bloom{}
	mut xor := XorFilter{}
	mut boff := 4 + int(count) * 44
	mut xor_at := i64(0)
	mut fl := []u8{len: 4}
	if boff + 4 <= tab_rel && r.fd_read(footer_start + boff, mut fl) {
		filt_len := int(read_u32(fl, 0))
		boff += 4
		mut kp := []u8{len: 9}
		if filt_len > 0 && boff + filt_len + 9 <= tab_rel
			&& r.fd_read(footer_start + boff + filt_len, mut kp) {
			// the filter is read once and checked whole: a probe then reads
			// memory, never the file (the base maps it and checks per probe)
			mut blob := []u8{len: filt_len}
			xor_at = footer_start + boff
			if !r.fd_read(xor_at, mut blob) {
				return error('cxstore: footer crc mismatch (filter)')
			}
			kind := read_u32(kp, 1)
			param := read_u32(kp, 5)
			if kind == pack_filter_kind_xor {
				xor = XorFilter{
					seed:         u64(param)
					block_len:    u32(blob.len) / 3
					fingerprints: blob
				}
			} else {
				bloom = Bloom{
					bits:   blob
					m_log2: param
					k:      kp[0]
				}
			}
		}
	}
	return PackReader{
		fd:        fd
		fdev:      dev
		fino:      ino
		fsize:     size
		ftabb:     r.ftabb
		fblocks:   true
		stamped:   true
		fbody:     footer_start
		fbody_len: tab_rel
		fok:       r.fok
		keyed:     ver == pack_version_keyed
		count:     count
		index_off: footer_start + 4
		bloom:     bloom
		xor:       xor
		xor_at:    xor_at
		// the whole fingerprint range was checked as it was read
		xck: if xor.fingerprints.len > 0 { [0, 1] } else { []int{} }
	}
}

// fd_block_ok — footer block `b` ([lo, hi) of the file) passes its CRC: read
// whole through the descriptor on its first touch, as the base faults it in
fn (r &PackReader) fd_block_ok(b int, lo i64, hi i64) bool {
	olp_block_read()
	mut blk := []u8{len: int(hi - lo)} // one footer block: at most pack_footer_block
	if !pack_pread_full(r.fd, mut blk, lo) {
		return false
	}
	return crc32_ieee(blk) == read_u32(r.ftabb, 4 * b)
}

// fd_block_ok_held is fd_block_ok reading the block into a buffer the fold
// driver holds (cx-private#2037 P28X M5, CX_2037_FOLDLEAN)
fn (r &PackReader) fd_block_ok_held(b int, lo i64, hi i64, mut blk []u8) bool {
	olp_block_read()
	n := int(hi - lo) // one footer block: at most pack_footer_block
	if blk.len < n {
		blk = []u8{len: if n > pack_footer_block { n } else { pack_footer_block }}
	}
	mut w := unsafe { blk[..n] }
	if !pack_pread_full(r.fd, mut w, lo) {
		return false
	}
	return crc32_ieee(w) == read_u32(r.ftabb, 4 * b)
}

// fd_read reads buf.len bytes of the footer body at `off` (absolute) once
// their blocks have passed their CRCs
fn (r &PackReader) fd_read(off i64, mut buf []u8) bool {
	if !r.fchk(off, buf.len) {
		return false
	}
	return pack_pread_full(r.fd, mut buf, i64(off))
}

// fd_rec — the 44-byte footer-index record at `rec_off`, read through the
// descriptor; empty when its block fails its CRC
fn (r &PackReader) fd_rec(rec_off i64) []u8 {
	mut rec := []u8{len: 44}
	if !r.fd_read(rec_off, mut rec) {
		return []u8{}
	}
	return rec
}

// fd_entry — the entry at `off`, read through the descriptor (no size cap: a
// held pack answers any object it holds), as an image of its own
fn (r &PackReader) fd_entry(off i64) ?PackReader {
	if off < header_size || off + 44 > r.fbody {
		return none
	}
	entry := read_entry_fd_upto(r.fd, i64(off), i64(r.fbody - off))
	if entry.len < 44 {
		return none
	}
	return PackReader{
		data:    entry
		stamped: r.stamped
	}
}

// fd_entry_held is fd_entry reading the entry into `held` — a buffer the fold
// driver holds, reused for each entry (cx-private#2037 P28X M5,
// CX_2037_FOLDLEAN): the image is a view of it, valid until the next read
fn (r &PackReader) fd_entry_held(off i64, mut held []u8) ?PackReader {
	if off < header_size || off + 44 > r.fbody {
		return none
	}
	entry := read_entry_fd_held(r.fd, i64(off), i64(r.fbody - off), mut held)
	if entry.len < 44 {
		return none
	}
	return PackReader{
		data:    entry
		stamped: r.stamped
	}
}
