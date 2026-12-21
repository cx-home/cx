@[has_globals]
module code

import cx
import os

#include <sys/uio.h>

// bytes_parts.v — https://github.com/cx-home/cx-private/issues/2119 M1 'no second image'.
// A concat over values held as their octets wrote every part into one block of its own while
// the parts were still held: a [par] map's 32 MB of rows and their 32 MB image at once
// (mandelbrot 16,000: 83 MB vs the Go twin's 37.7), though the write after it was the image's
// only reader. At or above CX_BYTES_PARTS_MIN octets (1 MiB) the concat now answers the parts
// themselves (cx-core-data's BytesParts: not copied; a concat of a part list is a longer one),
// and a write takes them where they lie, a writev of up to IOV_MAX parts a call. Any other
// reader asks for the octets and gets them joined once. CX_BYTES_PARTS=0: the arm before
// (every concat one block).

struct C.iovec {
mut:
	iov_base voidptr
	iov_len  usize
}

fn C.writev(fd int, iov &C.iovec, n int) isize

// g_bytes_parts_mode: -1 unread, 0 off (CX_BYTES_PARTS=0), 1 on; g_bytes_parts_min: the
// octets a concat answers as parts from.
__global g_bytes_parts_mode = int(-1)
__global g_bytes_parts_min = i64(1048576)

// g_bytes_concat_parts / g_bytes_parts_writes count the concats answered as a part list and
// the writes that wrote one where its parts lie (a test's).
__global g_bytes_concat_parts = u64(0)
__global g_bytes_parts_writes = u64(0)

fn bytes_parts_on() bool {
	if g_bytes_parts_mode < 0 {
		m := os.getenv('CX_BYTES_PARTS_MIN')
		if m != '' && m.i64() > 0 {
			g_bytes_parts_min = m.i64()
		}
		g_bytes_parts_mode = if os.getenv('CX_BYTES_PARTS') == '0' { 0 } else { 1 }
	}
	return g_bytes_parts_mode == 1
}

// bytes_concat_parts answers the concat of `items` (each held as its octets or as parts, `total`
// octets in all, `nparts` parts) as one part list — the parts, not their copy.
fn bytes_concat_parts(items []cx.Node, total i64, nparts int) ?cx.Node {
	// filled by index, never `parts << o`: V's push clones a string, and a part list built so
	// held every item twice — its block and the clone (mandelbrot 16,000: 32 MB of rows, the
	// concat's heap 35 -> 64 MB; box-1 box-1-p5c3 09:58 ET 12-05). An index store keeps the block.
	mut parts := []string{len: nparts}
	mut k := 0
	for it in items {
		if p := it.bytes_parts() {
			for s in p.parts {
				parts[k] = s
				k++
			}
			continue
		}
		o := it.bytes_octets() or { return none }
		if o.len > 0 {
			parts[k] = o
			k++
		}
	}
	g_bytes_concat_parts++
	return cx.mk_bytes_parts(cx.new_bytes_parts(parts[..k], int(total)))
}

// bytes_fd_write_parts writes `parts` in order on `fd`: a writev of up to 1,024 parts a call,
// a short write resumed where it stopped.
fn bytes_fd_write_parts(fd int, parts []string) ! {
	$if windows {
		for s in parts {
			mut off := 0
			for off < s.len {
				n := C.write(fd, unsafe { s.str + off }, s.len - off)
				if n <= 0 {
					return error('write failed')
				}
				off += int(n)
			}
		}
		return
	} $else {
		mut iov := []C.iovec{len: 1024}
		mut i := 0
		mut skip := 0 // octets of parts[i] already written
		for i < parts.len {
			mut k := 0
			for j := i; j < parts.len && k < 1024; j++ {
				s := parts[j]
				off := if j == i { skip } else { 0 }
				if s.len - off == 0 {
					continue
				}
				iov[k] = C.iovec{
					iov_base: unsafe { voidptr(s.str + off) }
					iov_len:  usize(s.len - off)
				}
				k++
			}
			if k == 0 {
				return
			}
			n := C.writev(fd, unsafe { &iov[0] }, k)
			if n < 0 {
				if C.errno == C.EINTR {
					continue
				}
				return error('writev: ${os.posix_get_error_msg(C.errno)}')
			}
			// advance past what was written
			mut left := i64(n)
			for i < parts.len {
				rest := i64(parts[i].len - skip)
				if left >= rest {
					left -= rest
					i++
					skip = 0
				} else {
					skip += int(left)
					break
				}
			}
		}
	}
}

// bytes_file_write_parts writes `parts` on an open file: its buffered octets first, then the
// parts on its descriptor. A file that names no descriptor of its own (fd 0: os.open_append
// sets none) gets the parts through its buffer, one write a part — never a write on stdin.
fn bytes_file_write_parts(mut f os.File, parts []string) ! {
	if f.fd <= 0 {
		for s in parts {
			f.write(unsafe { s.str.vbytes(s.len) })!
		}
		g_bytes_parts_writes++
		return
	}
	f.flush()
	bytes_fd_write_parts(f.fd, parts)!
	g_bytes_parts_writes++
}
