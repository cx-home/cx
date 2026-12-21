module cxstore

import os

// held_write_iov — held_write_parts as gathered writes
// (https://github.com/cx-home/cx-platform-store/issues/174): the buffer's spans
// and the cut bodies go out through writev, up to held_iov_max of them a call,
// so a flush may cut every body it holds (not only the 32 KiB ones) without a
// write call per body. The bytes and their order are held_write_parts' own.

#include <sys/uio.h>

struct C.iovec {
mut:
	iov_base voidptr
	iov_len  usize
}

fn C.writev(fd int, iov &C.iovec, n int) isize

// held_iov_cut_min — the least body a flush past its kept buffer writes in place
// (a cut costs its AppendCut and a span; a body this short is cheaper copied)
const held_iov_cut_min = 64

// held_iov_max — the spans a writev call takes (IOV_MAX is 1024 on macOS and Linux)
const held_iov_max = 512

fn held_write_iov(fd int, buf []u8, cuts []AppendCut) ! {
	mut iov := [held_iov_max]C.iovec{}
	mut n := 0
	mut at := 0
	for i := 0; i <= cuts.len; i++ {
		end := if i < cuts.len { cuts[i].at } else { buf.len }
		if end > at {
			iov[n] = C.iovec{
				iov_base: unsafe { &buf[at] }
				iov_len:  usize(end - at)
			}
			n++
		}
		at = end
		if i < cuts.len && cuts[i].body.len > 0 {
			iov[n] = C.iovec{
				iov_base: cuts[i].body.data
				iov_len:  usize(cuts[i].body.len)
			}
			n++
		}
		if n >= held_iov_max - 1 || (i == cuts.len && n > 0) {
			held_writev_all(fd, mut iov, n)!
			n = 0
		}
	}
}

// held_writev_all writes the first `n` spans of `iov` whole, a short write's
// rest written again (the spans past what was written, the cut one moved on)
fn held_writev_all(fd int, mut iov [held_iov_max]C.iovec, n int) ! {
	mut first := 0
	for first < n {
		w := unsafe { C.writev(fd, &iov[first], n - first) }
		if w < 0 {
			if C.errno == C.EINTR {
				continue
			}
			return error(os.posix_get_error_msg(C.errno))
		}
		mut left := usize(w)
		for first < n && left >= iov[first].iov_len {
			left -= iov[first].iov_len
			first++
		}
		if first < n && left > 0 {
			iov[first].iov_base = unsafe { voidptr(&u8(iov[first].iov_base) + left) }
			iov[first].iov_len -= left
		}
	}
}

fn C.pwritev(fd int, iov &C.iovec, n int, off i64) isize

// held_write_iov_at is held_write_iov at the file offset `off`, whatever the file's length
fn held_write_iov_at(fd int, off i64, buf []u8, cuts []AppendCut) ! {
	mut iov := [held_iov_max]C.iovec{}
	mut n := 0
	mut at := 0
	mut to := off
	for i := 0; i <= cuts.len; i++ {
		end := if i < cuts.len { cuts[i].at } else { buf.len }
		if end > at {
			iov[n] = C.iovec{
				iov_base: unsafe { &buf[at] }
				iov_len:  usize(end - at)
			}
			n++
		}
		at = end
		if i < cuts.len && cuts[i].body.len > 0 {
			iov[n] = C.iovec{
				iov_base: cuts[i].body.data
				iov_len:  usize(cuts[i].body.len)
			}
			n++
		}
		if n >= held_iov_max - 1 || (i == cuts.len && n > 0) {
			mut first := 0
			for first < n {
				w := unsafe { C.pwritev(fd, &iov[first], n - first, to) }
				if w < 0 {
					if C.errno == C.EINTR {
						continue
					}
					return error(os.posix_get_error_msg(C.errno))
				}
				to += i64(w)
				mut left := usize(w)
				for first < n && left >= iov[first].iov_len {
					left -= iov[first].iov_len
					first++
				}
				if first < n && left > 0 {
					iov[first].iov_base = unsafe { voidptr(&u8(iov[first].iov_base) + left) }
					iov[first].iov_len -= left
				}
			}
			n = 0
		}
	}
}
