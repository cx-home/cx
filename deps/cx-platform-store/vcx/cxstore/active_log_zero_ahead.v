module cxstore

import sync.stdatomic
import time

// active_log_zero_ahead.v — the active log's space written before its records
// (https://github.com/cx-home/cx-platform-store/issues/213).
//
// On macOS a write into file space never written before waits for an F_FULLFSYNC running
// beside it, reserved (F_PREALLOCATE) or not, and whether or not the file's length already
// covers it; a write into space written before does not (a 600 B write every 90 us beside a
// flush every 10 ms: 25.4 us against 1.4; box-p). So at `background` the store's flusher, which
// makes that flush, first writes zeros past the log's end, and the commits overwrite them.
//
// What a commit is stays as it was: one write, in the page cache before it is acknowledged,
// covered by the flusher's next `full` flush. What changes is that the file is longer than
// its records. The end is the writer's (HeldAppend.size); an open finds it as it always did,
// at the first record that fails its check, and zeros fail it. A writable open and a close
// cut them off.

// ZeroAhead — one zeroing: [from, to) of the log through a descriptor of its own. Until it
// has run, no append enters [from, to) (HeldAppend.zero_settle), so no zero lands on a record.
@[heap]
pub struct ZeroAhead {
pub:
	from i64
	to   i64
	map_from i64 = -1 // map [map_from, to) once it is written (-1: no map)
mut:
	map   &HeldMap = unsafe { nil }
	fd    int
	state u64 // 0 to run or running, 1 written, 2 failed
}

// zero_ahead_min — the least zeros a zeroing leaves past the log's end
const zero_ahead_min = i64(64 * 1024)

// zero_ahead_page — the bytes one write of zeros puts down, and what `to` is a multiple of
const zero_ahead_page = 16384

// run writes the zeros (off the op-lock); whoever took the zeroing runs it, once
pub fn (mut z ZeroAhead) run() {
	ok := held_zero_range(z.fd, z.from, z.to)
	if ok && z.map_from >= 0 {
		z.map = held_map(z.fd, z.map_from, z.to)
	}
	active_log_close(z.fd)
	stdatomic.store_u64(&z.state, if ok { u64(1) } else { u64(2) })
}

// zero_take — the zeroing the log is due, or nil: when less than half of what it keeps ahead
// is left — as much as the log holds, zero_ahead_min to `ahead` bytes. The owner's lock is held.
fn (mut h HeldAppend) zero_take() &ZeroAhead {
	if h.fd < 0 || !h.pos || h.ahead <= 0 {
		return unsafe { nil }
	}
	h.zero_settle(false)
	if h.za != unsafe { nil } {
		return unsafe { nil }
	}
	keep := if h.size < zero_ahead_min {
		zero_ahead_min
	} else if h.size > h.ahead {
		h.ahead
	} else {
		h.size
	}
	have := if h.zeroed > h.size { h.zeroed } else { h.size }
	if have - h.size >= keep / 2 {
		return unsafe { nil }
	}
	fd := active_log_dup(h.fd)
	if fd < 0 {
		return unsafe { nil }
	}
	h.za = &ZeroAhead{
		fd:   fd
		from: have
		to:   (h.size + keep + zero_ahead_page - 1) / zero_ahead_page * zero_ahead_page
		// from the first mapped byte not yet handed to the file system (the log's end before
		// the first map): the map it replaces is let go with nothing owed to it
		map_from: if !h.map_on {
			i64(-1)
		} else if h.map != unsafe { nil } {
			h.synced / zero_ahead_page * zero_ahead_page
		} else {
			h.size / zero_ahead_page * zero_ahead_page
		}
	}
	return h.za
}

// zero_settle reads a zeroing that has ended; `wait`: and waits for one that has not. A failed
// one (a full volume) leaves the log's appends to make their own space, as without it.
fn (mut h HeldAppend) zero_settle(wait bool) {
	if h.za == unsafe { nil } {
		return
	}
	for wait && stdatomic.load_u64(&h.za.state) == 0 {
		time.sleep(20 * time.microsecond)
	}
	s := stdatomic.load_u64(&h.za.state)
	if s == 0 {
		return
	}
	if s == 1 {
		h.zeroed = h.za.to
		if h.owned < h.zeroed {
			h.owned = h.zeroed // written blocks are owned ones
		}
		if h.za.map != unsafe { nil } {
			if h.map == unsafe { nil } {
				h.synced = h.za.map_from // the appends since the take were written by pwrite
			}
			h.map_drop()
			h.map = h.za.map
		}
	}
	h.za = unsafe { nil }
}

// zeros_off cuts the zeros past the log's records (a close); nothing on a log without them
fn (mut h HeldAppend) zeros_off() {
	if h.fd < 0 || !h.pos {
		return
	}
	h.zero_settle(true)
	h.map_settle() or { eprintln(err.msg()) }
	h.map_drop() // a map past the file's end faults
	if held_cut(h.fd, h.size) {
		h.zeroed = 0
	}
}

// write_off — where the last place taken begins, in a file written by place; -1: at its end
fn (h &HeldAppend) write_off() i64 {
	return if h.pos { h.at } else { i64(-1) }
}

fn held_write_parts_at(fd int, off i64, buf []u8, cuts []AppendCut) ! {
	if off >= 0 {
		held_write_iov_at(fd, off, buf, cuts)!
	} else if cuts.len == 0 {
		held_write_all(fd, buf)!
	} else {
		held_write_parts(fd, buf, cuts)!
	}
}

// set_zero_ahead — the most bytes of zeros the caller's flusher keeps ahead of the log
// (zero_ahead_take); 0: none, the log is appended to. macOS only: elsewhere a write beside a
// flush was not read to wait for it.
pub fn (mut b PackObjectBackend) set_zero_ahead(n i64) {
	$if macos {
		if (n > 0) == (b.active_log.ahead > 0) {
			b.active_log.ahead = n
			return
		}
		b.leadio_settle() or { return }
		b.active_log.zeros_off()
		b.active_log.close() // the next append opens it for its new way of writing
		b.sync_drop()
		b.active_log.ahead = n
	}
}

// zero_ahead_take — the zeroing the log is due, for the caller to run off the lock; nil: none
pub fn (mut b PackObjectBackend) zero_ahead_take() &ZeroAhead {
	if b.active_log.size <= pack_active_hdr2 {
		return unsafe { nil } // a log with no record yet
	}
	return b.active_log.zero_take()
}

// zero_ahead_pending — a zeroing taken and not yet written: an append into the log now waits for
// it (zero_settle), and whoever took it runs it only once it lets the owner's lock go
pub fn (b &PackObjectBackend) zero_ahead_pending() bool {
	za := b.active_log.za
	return za != unsafe { nil } && stdatomic.load_u64(&za.state) == 0
}

// log_end — where the active log's records end (tests: its length may be past it)
pub fn (b &PackObjectBackend) log_end() i64 {
	return b.active_log.size
}
