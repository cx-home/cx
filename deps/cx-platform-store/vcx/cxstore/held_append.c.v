module cxstore

import os
import sync.stdatomic

// held_append.c.v — an append-only file held open across appends
// (cx-platform-store#17).
//
// Before it, every durable append in the write path — the pack's active log,
// the cxpack manifest, the lineage sidecar — opened its file with
// os.open_append, wrote, and closed it: three fopen/fclose pairs plus the
// existence checks around them per put-doc, ~65 % of a single writer's main
// thread in a `sample` (open, close and access dominated; fsync was ~0.5 %).
//
// fsync was ~0.5 % because it never synced the file. V's os.open_append fills
// only File.cfile and leaves File.fd at its zero value, so `C.fsync(f.fd)`
// after it synced descriptor 0 (stdin) — the active log's and the manifest's
// #624 "power-loss durable" receipts were page-cache receipts. A HeldAppend
// owns a real descriptor (open(2) O_APPEND), writes with write(2), and a
// failed fsync is an error the caller raises, never a silent success.
//
// Replacement safety: the files are rewritten by temp + rename (the active
// log's reset, the manifest's compaction/checkpoint, the lineage compaction).
// Every append fstats the HELD descriptor and reopens when its inode has no
// link left (st_nlink == 0: the path was renamed over or unlinked), so an
// append never lands in an unlinked file. A path that no longer exists
// answers false: the caller takes its own create path (header/magic,
// directory). The check used to stat the PATH — a full path walk per append,
// ~8 % of a single writer's main thread (store#17's profile); fstat on the
// descriptor answers the same question without resolving the path. A file
// replaced by another process is the same case (its old inode loses its last
// link), though the root lock already keeps a second writer process out.
//
// Not synchronized: the owner (a pack backend or a MemStore) serializes its
// appends under the store's op-lock, as it did the open/close pairs.

fn C.fstat(fd int, buf &C.stat) int

// THE REPLACEMENT GENERATION (cx-platform-store#17). The fstat above cost a
// system call per append — ~23 % of a single writer's put-doc in a `sample`,
// more than its fsync. The only way a held file stops being the path's is a
// rename over it or an unlink, and in a store those are this process's own
// steps (the root lock keeps every other writer out): the active log's reset,
// the manifest's checkpoint, the lineage's compaction and seal, a rekey. Each
// of those calls held_replaced() after it, which moves this counter; a held
// descriptor fstats again only when the counter moved since it last looked,
// and otherwise knows the file's size from its own appends (O_APPEND, one
// writer under the owner's op-lock).
struct HeldGen {
mut:
	n u64
}

const held_gen = &HeldGen{}

// held_replaced — a file a HeldAppend may hold was renamed over or removed:
// every held descriptor checks its inode again before its next append.
pub fn held_replaced() {
	stdatomic.add_u64(unsafe { &u64(&held_gen.n) }, 1)
}

fn held_gen_now() u64 {
	return stdatomic.load_u64(unsafe { &u64(&held_gen.n) })
}

pub struct HeldAppend {
mut:
	path string
	fd   int = -1
	dev  u64
	ino  u64
	// at — the file's size when the last append began: where its bytes
	// landed (O_APPEND, one writer under the owner's op-lock). The fstat the
	// liveness check already makes reads it, so it costs no system call.
	at i64
	// size — the file's size after the last append or fstat; gen — the
	// replacement generation it was read under (held_replaced)
	size i64
	gen  u64
	// began — the offset the last append's write began at; -1 when the last
	// append wrote nothing (cx-platform-store#31: a caller that cuts a torn
	// record back reads it with torn_from)
	began i64 = -1
pub mut:
	// opens — how many times a descriptor was opened (a writer that holds its
	// file opens it once); syncs — fsyncs that succeeded on that descriptor.
	opens u64
	syncs u64
	// writes — the appends whose bytes this descriptor's owner wrote (append;
	// cx-private#2037 P24X: a deferred append's bytes, written by
	// held_write_all after the op-lock is let go, are not counted)
	writes u64
	// level — the durability an append with sync makes (W1-DUR: full, the
	// default; the owner sets barrier / none for a commit that named it)
	level Durability
	// reserve — the bytes of blocks kept owned past the file's end
	// (cx-platform-store#17; 0 = none); reserves counts the reservations made
	reserve  i64
	reserves u64
	// owned — the bytes the file's blocks held at the last look (st_blocks)
	owned i64
	// owed — a reservation an append whose place was taken with `owe` left for
	// the writer of its bytes (cx-private#2037 P22X, CX_2037_RESOFF; 0 = none)
	owed i64
	// peak — the largest size a file this owner held reached (a log after a
	// seal reserves for it at once; cx-platform-store#151 ADDENDUM 6 F3)
	peak i64
	// ahead — the most bytes of zeros the owner's flusher keeps written past the
	// file's end (https://github.com/cx-home/cx-platform-store/issues/213; 0: none).
	// With it the file is written by place (`pos`: no O_APPEND), its length is no
	// longer its end — `size` is — and `zeroed` is how far the zeros reach.
	ahead  i64
	pos    bool
	zeroed i64
	za     &ZeroAhead = unsafe { nil } // the zeroing under way, or done and not yet read
	// map_on, map, synced (#213 piece A; held_map.v): background appends go through a shared map
	// of the zeroed space; the mapped bytes before `synced` were handed to the file system
	map_on bool
	map    &HeldMap = unsafe { nil }
	synced i64
	// kend, kdev, kino — where the records of a file written by place ended when it was
	// last closed here, and which file: a reopen goes on there, not at the length
	kend i64 = -1
	kdev u64
	kino u64
}

// take_owed — the reservation owed by the last append_place, taken (0 = none)
pub fn (mut h HeldAppend) take_owed() i64 {
	o := h.owed
	h.owed = 0
	return o
}

// held_reserve_min — a reservation's least size (the first of a fresh file)
const held_reserve_min = i64(64 * 1024)

// C.fstore_t — fcntl(F_PREALLOCATE)'s request (macOS <fcntl.h>)
@[typedef]
struct C.fstore_t {
mut:
	fst_flags      u32
	fst_posmode    int
	fst_offset     i64
	fst_length     i64
	fst_bytesalloc i64
}

// held_reserve makes the file own `n` more bytes of blocks past the ones it
// owns, its size unchanged (F_PREALLOCATE from the physical end; contiguous
// when the volume can, else anywhere); false where there is no such call or
// it fails — the append goes on as before, its blocks allocated as it writes.
fn held_reserve(fd int, n i64) bool {
	$if macos {
		mut fs := C.fstore_t{
			fst_flags:   u32(C.F_ALLOCATECONTIG | C.F_ALLOCATEALL)
			fst_posmode: C.F_PEOFPOSMODE
			fst_offset:  0
			fst_length:  n
		}
		if C.fcntl(fd, C.F_PREALLOCATE, &fs) != -1 {
			return true
		}
		fs.fst_flags = u32(C.F_ALLOCATEALL)
		return C.fcntl(fd, C.F_PREALLOCATE, &fs) != -1
	} $else {
		return false
	}
}

// held_owned — the bytes `fd`'s blocks hold (-1 when fstat fails)
fn held_owned(fd int) i64 {
	mut st := C.stat{}
	if unsafe { C.fstat(fd, &st) } != 0 {
		return -1
	}
	return i64(st.st_blocks) * 512
}

// is_open_on — the held descriptor is open on `path` (no system call).
pub fn (h &HeldAppend) is_open_on(path string) bool {
	return h.fd >= 0 && h.path == path
}

// fd_now — the held descriptor (-1 when none); tests read it.
pub fn (h &HeldAppend) fd_now() int {
	return h.fd
}

// flush_sig — what a background flush has to cover (DUR-1): the open file
// and its written length; '' when no descriptor is held.
pub fn (h &HeldAppend) flush_sig() string {
	if h.fd < 0 {
		return ''
	}
	return '${h.dev}:${h.ino}:${h.size}'
}

// dup_now — a duplicate of the held descriptor for a flush off the owner's
// lock (active_log_fsync closes it); -1 when none is held.
pub fn (h &HeldAppend) dup_now() int {
	if h.fd < 0 {
		return -1
	}
	return active_log_dup(h.fd)
}

// close releases the held descriptor (idempotent).
pub fn (mut h HeldAppend) close() {
	h.zero_settle(true)
	h.map_settle() or { eprintln(err.msg()) }
	h.map_drop()
	if h.pos && h.fd >= 0 {
		h.kend = h.size
		h.kdev = h.dev
		h.kino = h.ino
	}
	h.pos = false
	h.zeroed = 0
	if h.fd >= 0 {
		C.close(h.fd)
	}
	h.fd = -1
	h.path = ''
	h.dev = 0
	h.ino = 0
	h.size = 0
	h.gen = 0
	h.owned = 0
}

// live_on — the held descriptor is open on `path` and its inode is still
// linked (one fstat, no path walk); records the file's size in `at`.
fn (mut h HeldAppend) live_on(path string) bool {
	if h.fd < 0 || h.path != path {
		return false
	}
	g := held_gen_now()
	if g == h.gen {
		h.at = h.size
		return true
	}
	mut st := C.stat{}
	if unsafe { C.fstat(h.fd, &st) } != 0 {
		return false
	}
	// a file written by place may be longer than its records (zeros ahead)
	h.at = if h.pos { h.size } else { i64(st.st_size) }
	h.size = h.at
	h.gen = g
	h.owned = i64(st.st_blocks) * 512
	return st.st_nlink > 0
}

// read_fd_on — the held descriptor, for a positioned read of `path`, when it
// is open on `path` and no held file was replaced since it was last checked
// (no system call); none otherwise (the caller opens the path).
pub fn (h &HeldAppend) read_fd_on(path string) ?int {
	if h.fd >= 0 && h.path == path && held_gen_now() == h.gen {
		return h.fd
	}
	return none
}

// read_fd_in is read_fd_on for the file `name` in `dir`, matched against the held path with no
// joined path built (a read of an object out of the active log was an os.join_path each,
// cx-platform-store#174); a held path spelled another way answers none, and the caller joins
// and asks read_fd_on as before.
pub fn (h &HeldAppend) read_fd_in(dir string, name string) ?int {
	if h.fd < 0 || held_gen_now() != h.gen {
		return none
	}
	p := h.path
	if p.len == dir.len + 1 + name.len && p[dir.len] == `/` && p.starts_with(dir)
		&& p.ends_with(name) {
		return h.fd
	}
	return none
}

// appended_at — the file offset at which the last successful append's
// first byte landed.
pub fn (h &HeldAppend) appended_at() i64 {
	return h.at
}

// reopen_on opens `path` for append; false (nothing held) when it does not
// exist, an error for any other failure.
fn (mut h HeldAppend) reopen_on(path string) !bool {
	h.close()
	// read before the open: a replacement after it moves the counter past
	// this and the next append looks again
	gen0 := held_gen_now()
	// read-write: the active log's reads of not-yet-sealed objects pread on this
	// same descriptor (read_fd_on) instead of an open + close per read (#784 S0)
	pos := h.ahead > 0
	fd := C.open(&char(path.str), if pos { C.O_RDWR | C.O_CLOEXEC } else { C.O_RDWR | C.O_APPEND | C.O_CLOEXEC })
	if fd < 0 {
		if C.errno == C.ENOENT {
			return false
		}
		return error('cxstore: ${path}: open for append failed: ${os.posix_get_error_msg(C.errno)}')
	}
	mut st := C.stat{}
	if unsafe { C.fstat(fd, &st) } != 0 {
		C.close(fd)
		return error('cxstore: ${path}: fstat failed: ${os.posix_get_error_msg(C.errno)}')
	}
	h.fd = fd
	h.path = path
	h.dev = u64(st.st_dev)
	h.ino = u64(st.st_ino)
	h.at = i64(st.st_size)
	if h.kend >= 0 && h.kdev == h.dev && h.kino == h.ino && h.kend < h.at {
		// closed with zeros, or a failed append's bytes, past its records: they go
		if !held_cut(fd, h.kend) {
			msg := os.posix_get_error_msg(C.errno)
			h.close()
			return error('cxstore: ${path}: cutting it back to its records failed: ${msg}')
		}
		h.at = h.kend
	}
	h.kend = -1
	h.pos = pos
	h.size = h.at
	h.gen = gen0
	h.owned = i64(st.st_blocks) * 512
	h.opens++
	return true
}

// torn_from — where the last append's bytes began when it wrote any (a
// failed append may have left part of its record there); -1 when it wrote
// nothing.
pub fn (h &HeldAppend) torn_from() i64 {
	return h.began
}

// append writes `buf` at the end of `path` through the held descriptor, then
// (sync) fsyncs it. Answers false, writing nothing, when `path` does not
// exist. A short write, a write error or a failed fsync is an error.
pub fn (mut h HeldAppend) append(path string, buf []u8, sync bool) !bool {
	if !h.append_defer(path, buf.len)! {
		return false
	}
	h.writes++
	held_append_at(h.map_now(), h.fd, h.write_off(), buf, []) or {
		h.size = h.at
		h.close()
		return error('cxstore: ${path}: append failed: ${err.msg()}')
	}
	if sync && h.level != .nosync && h.level != .background {
		if !durable_sync(h.fd, h.level) {
			msg := os.posix_get_error_msg(C.errno)
			h.close()
			return error('cxstore: ${path}: fsync failed: ${msg}')
		}
		h.syncs++
	}
	return true
}

// AppendCut — a body written in its place inside an append (append_parts): it
// goes after the buffer's first `at` bytes, from where it lies, not copied in
pub struct AppendCut {
pub:
	at   int
	body []u8
}

// append_parts is append of `buf` with each cut's body written at its place in
// it (cuts in order of `at`): one append of buf.len + the bodies' bytes, its
// place taken once (appended_at is where its first byte lands), written in
// order. A flush's large object records are framed in the buffer and their
// bodies written from the pending objects, not copied into a buffer the size of
// the flush (https://github.com/cx-home/cx-platform-store/issues/197).
pub fn (mut h HeldAppend) append_parts(path string, buf []u8, cuts []AppendCut, sync bool) !bool {
	mut n := buf.len
	for c in cuts {
		n += c.body.len
	}
	if !h.append_defer(path, n)! {
		return false
	}
	h.writes++
	held_append_at(h.map_now(), h.fd, h.write_off(), buf, cuts) or {
		h.size = h.at
		h.close()
		return error('cxstore: ${path}: append failed: ${err.msg()}')
	}
	if sync && h.level != .nosync && h.level != .background {
		if !durable_sync(h.fd, h.level) {
			msg := os.posix_get_error_msg(C.errno)
			h.close()
			return error('cxstore: ${path}: fsync failed: ${msg}')
		}
		h.syncs++
	}
	return true
}

// held_write_parts — held_write_all of `buf` with each cut's body written at its
// place in it (append_parts; a deferred append's leader, LeadIo)
pub fn held_write_parts(fd int, buf []u8, cuts []AppendCut) ! {
	held_write_iov(fd, buf, cuts)!
}

// append_defer is append without its write (cx-private#2037 P24X): the
// descriptor is checked (reopened), the blocks reserved, and the `n` bytes'
// place taken — `appended_at` is where they go, `size` past them; the caller
// writes them with held_write_all on `fd_now` (one writer: every other append
// of the owner waits until they are written). Answers false, taking nothing,
// when `path` does not exist.
pub fn (mut h HeldAppend) append_defer(path string, n int) !bool {
	return h.append_place(path, n, false)
}

// append_place is append_defer; with `owe` (cx-private#2037 P22X, CX_2037_RESOFF)
// a reservation due is not made here, under the owner's op-lock, but left owed
// (take_owed) for the writer of the bytes to make before its write
// (held_reserve_owed), the blocks counted as owned meanwhile.
pub fn (mut h HeldAppend) append_place(path string, n int, owe bool) !bool {
	h.began = -1
	h.owed = 0
	if !h.live_on(path) {
		if !h.reopen_on(path)! {
			return false
		}
	}
	h.began = h.at
	if h.za != unsafe { nil } {
		h.zero_settle(h.at + i64(n) > h.za.from)
	}
	if h.map != unsafe { nil } && h.map_now() == unsafe { nil } {
		h.map_settle()! // a commit with a flush of its own: what it covers is handed over first
	}
	if h.reserve > 0 {
		// cx-platform-store#17: the append lands in blocks the file owns, so
		// its sync has no allocation to make durable. A reservation is made
		// when the append and half the least reservation (32 KiB) do not fit
		// in the blocks the file owns, and it DOUBLES what the file owns
		// (cx-platform-store#151 ADDENDUM 6 F3): 64 KiB the first, then as
		// much as the file owns, at least 8 appends of this one's size, at
		// most `reserve` a step; a fresh file that follows a larger one (the
		// active log after a seal) takes the size that one reached at once,
		// at most 3 x `reserve`. The 12k-entry journal row makes 5 (lane on)
		// and 6 (lane off) where a step sized by the file's length, and half
		// a step kept owned past its end, made 11 and 21 (box-p 12-08)
		have := if h.owned > h.at { h.owned } else { h.at }
		mut want := if have < held_reserve_min {
			held_reserve_min
		} else if have > h.reserve {
			h.reserve
		} else {
			have
		}
		several := if 8 * i64(n) > h.reserve { h.reserve } else { 8 * i64(n) }
		if several > want {
			want = several
		}
		if h.peak > have {
			follow := if h.peak > 3 * h.reserve { 3 * h.reserve } else { h.peak }
			if follow > want {
				want = follow
			}
		}
		due := h.at + i64(n) + held_reserve_min / 2 > h.owned
		if due && owe {
			// P22X RESOFF: owed to the bytes' writer, off the op-lock; the
			// blocks are counted as owned meanwhile (a reservation that then
			// fails is asked for again a reservation later, as below).
			// F_PEOFPOSMODE reserves from the blocks' end
			h.owed = want + i64(n)
			h.owned = have + i64(n) + want
		} else if due {
			res_count(0)
			if held_reserve(h.fd, want + i64(n)) {
				h.reserves++
			}
			h.owned = held_owned(h.fd)
			if h.owned < h.at + i64(n) {
				// the volume reserved nothing: ask again a reservation later
				h.owned = h.at + i64(n) + want
			}
		}
		if h.at + i64(n) > h.peak {
			h.peak = h.at + i64(n)
		}
	}
	h.size = h.at + i64(n)
	return true
}

// held_write_all writes all of `buf` to `fd` (an O_APPEND descriptor: at its
// end); a short write is retried, an error answered.
pub fn held_write_all(fd int, buf []u8) ! {
	mut off := 0
	for off < buf.len {
		n := unsafe { C.write(fd, &buf[off], usize(buf.len - off)) }
		if n < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return error(os.posix_get_error_msg(C.errno))
		}
		off += n
	}
}

// append_string — append for text records.
pub fn (mut h HeldAppend) append_string(path string, s string, sync bool) !bool {
	return h.append(path, s.bytes(), sync)
}
