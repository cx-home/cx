@[has_globals]
module code

import cx
import os
import time as vtime

// stdlib_io.v — native primitives backing the `cx-stdlib/io` module
// (spec/03-approved/stdlib/io.md). File and stream I/O — whole-file reads/writes,
// streaming handles, line iteration, filesystem queries, directory
// operations, globbing, tempfiles, locking.
//
// ── CAPABILITY ENFORCEMENT (the core of this module, §7) ────────────
//   io is a Tier-B, necessarily-impure module: every public function is
//   `:impure` and every effect point is capability-gated (security.md §2,
//   deny-by-default). The FIRST thing every effectful primitive does is
//   `cap_guard(<cap>, resource)` — BEFORE any os.* touch or domain
//   validation (fail-closed, §4). Under the runner's empty capability set
//   the guard returns the CXER0271 err VALUE and the function short-
//   circuits, so the deterministic conformance suite (all deny cases)
//   sees CXER0271. `close` requires NO capability (§7) — it only releases
//   an already-granted handle.
//
//   §7 capability table:
//     read  → read-file / read-file-bytes / read-file-lines / read-all /
//             read-all-bytes / read-bytes / read-line / line-iter / stat /
//             exists / is-file / is-directory / is-symlink / is-eof /
//             list-dir / glob / glob-iter / walk / readlink / size /
//             created-time / modified-time / tell / seek / system-temp-dir /
//             open (read mode)
//     write → open (write/append mode) / open-with-opts / write-bytes /
//             write-file / write-file-bytes / write-file-lines /
//             write-line / write-string / append-file / append-file-bytes /
//             make-dir / make-dirs / remove / remove-dir / remove-tree /
//             rename / copy / copy-tree / symlink / lock / unlock / flush /
//             temp-file / temp-dir (each judges the path it creates, TMPW-1)
//     (none)→ close
//
// ── CX value model ──────────────────────────────────────────────────
//   int/string/bool/bytes/null scalars; sequence = Element{'__cx_seq__'};
//   a file handle is an opaque `[file handle=N path=… mode=…]` element
//   carrying an integer registry id (the proven store/random handle form).
//
// Behind the guard the operations are REAL (V's `os`), not stubs; OS-level
// failures map to the §5 codes as err VALUES via mk_err.

// ── open-file handle registry (§2.1) ────────────────────────────────
//
// Process-global registry behind a nil-default voidptr (the proven
// store/random pattern; `@[has_globals]` enables module state without the
// -enable-globals flag). Each open handle holds its os.File plus mode and
// buffered-read cursor state for read-line / seek / tell.

@[heap]
struct IoHandle {
mut:
	path     string
	mode     string
	file     os.File
	is_open  bool
	readable bool
	writable bool
	// is_std marks a handle that wraps a standard stream (stdin/stdout/
	// stderr from cx-stdlib/env). Such handles are flushed after every
	// write so output appears promptly, matching CLI expectations.
	is_std bool
	// peeked holds bytes read AHEAD of the caller — `is-eof` on a stream has
	// no other way to answer (#1535). A stream has no size and no position, so
	// "are we at the end" can only be learned by trying to read; the byte that
	// answers it is put back here and `io_h_read` serves it before touching the
	// fd, so the peek is invisible to every reader.
	peeked []u8
	// peek_pos is how much of `peeked` has been served: the unread bytes are
	// peeked[peek_pos..]. read-line on a read-only FILE handle reads ahead a
	// whole chunk into `peeked` (cx-core-code#94) and serves lines out of it,
	// so serving moves a cursor rather than cloning the rest of the chunk.
	peek_pos int
	// ra_chunk is the read-ahead chunk a read-only FILE handle refills `peeked`
	// from (cx-core-code#242): one buffer for the handle's life, not a fresh
	// 64 KiB a chunk. A refill happens only once every byte of the last one
	// was served, and every reader copies or consumes a line before its next
	// read (io_read_line), so nothing reads the bytes a refill writes over.
	ra_chunk []u8
	// rd_spare is the block of rd_spare_n octets a short read-bytes on a stream left unused
	// (io_read_image): the next read-bytes of that size reads into it, so a stream that
	// answers 64 KiB a read of 1 MiB makes one block of 1 MiB, not one a read
	// (cx-home/cx-core-code#268).
	rd_spare   &u8 = unsafe { nil }
	rd_spare_n int
	// child_fd >= 0 marks a handle backed by a RAW pipe fd (a spawned
	// child's stdin/stdout/stderr, process.md §2.4) rather than an os.File.
	// read/write/close route through POSIX read(2)/write(2)/close(2) on this
	// fd; -1 (the default) means the os.File `file` field backs the handle.
	child_fd int = -1
	// child_wfd >= 0 is where a write goes when it is not child_fd: a pty
	// master handle reads the pump's pipe (child_fd, the child's output
	// drained as it is written, #1125) and writes the master itself (the
	// child's input). The master belongs to the proc handle, which closes it.
	child_wfd int = -1
	// delete_on_close marks a temp-file handle (io.md §3.8: "auto-deleted on
	// close"): closing it removes the file. The authority is the handle's —
	// temp-file charged the write grant and judged the path when it created
	// it, as an open handle's later reads and writes ride the open
	// (cx-core-code#48).
	delete_on_close bool
	// csv_rows — csv:rows' per-walk cache on the handle it reads (cx-private#1869):
	// the dialect resolved and the header read ONCE per walk, not per row (both
	// were ~10 % of a 2M-row streaming aggregate). nil until a walk pulls.
	csv_rows &CsvRowsCache = unsafe { nil }
	// csv_schema — csv:rows-with-schema's per-walk state on the handle it reads (csv.md §3.1):
	// the header's shape and the declared columns' forms, read once per walk. nil until a walk
	// pulls.
	csv_schema &CsvSchemaWalk = unsafe { nil }
	// xlsx_rows — xlsx:rows' per-walk state on the handle it reads (xlsx.md
	// §3.3, cx-core-code#157): the shared strings, the cell formats, the
	// worksheet part's inflater and window. nil until a walk pulls, and again
	// once it ends.
	xlsx_rows &XlsxRowsCache = unsafe { nil }
	// owner — the top-level evaluation whose thread opened the handle (eval_owner.v,
	// cx-core-code#303): that evaluation closes it as it answers, if the program did not.
	// 0 for a handle opened off any evaluation.
	owner u64
}

__global (
	// cx-core-code#138: the open handles, a locked table (handle_registry.v) allocated in code's
	// init() before any thread exists. It was a bare map + `next_id++`: `[par k]` workers that
	// each open their own file drew the same id and closed each other's handle (SIGSEGV in feof,
	// CXER3409, wrong answers).
	g_io_reg &HandleRegistry
	// g_io_std holds the ONE handle per standard fd (0/1/2), keyed by the fd. A std handle
	// carries process state — the read position of the stream, and since #1535 the one-byte
	// pushback `is-eof` leaves behind — so it cannot be rebuilt per call from the
	// `[std-stream …]` element: two `[$env:stdin]` reads in one program are the same stream and
	// must be the same handle. Before #1535, `io_std_handle` constructed a fresh one every time,
	// which is why a peek could never be put back and why the byte it consumed was simply lost.
	g_io_std &HandleRegistry
)

// io_reg_init allocates this file's two registries; called once from code's init().
fn io_reg_init() {
	g_io_reg = new_handle_registry()
	g_io_std = new_handle_registry()
}

fn io_register(h &IoHandle) int {
	mut hm := unsafe { h }
	hm.owner = eval_owner_cur()
	return g_io_reg.add(voidptr(h))
}

// io_close_owned closes and drops every io handle evaluation `owner` still holds
// (cx-core-code#303): called by the entry that drew the owner as the evaluation answers. Nothing
// can reach such a handle any more — the answer is rendered — so it ends as the CLI's process
// would end it: a write handle flushes, a temp-file handle takes its file with it (io_close_id).
// Another evaluation's handles, and handles opened off any evaluation, are left alone.
fn io_close_owned(owner u64) {
	if g_io_reg.len() == 0 {
		return
	}
	for id, p in g_io_reg.entries() {
		h := unsafe { &IoHandle(p) }
		if h.owner == owner {
			io_close_id(id)
			g_io_reg.remove(id)
		}
	}
}

fn io_lookup(id int) ?&IoHandle {
	p := g_io_reg.get(id)
	if p == unsafe { nil } {
		return none
	}
	return unsafe { &IoHandle(p) }
}

// ── value builders ──────────────────────────────────────────────────

fn io_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn io_int(i i64) cx.Node {
	return cx.mk_int(i)
}

fn io_bool(b bool) cx.Node {
	return cx.mk_bool(b)
}

// io_bytes wraps octets a read answered as a bytes value — from the read
// buffer itself (cx-core-code#140: the `.bytestr()` + `.bytes()` pair that
// used to sit between a read and bytes_node copied every file twice for
// nothing; bytes_image now reads the buffer straight into the image).
fn io_bytes(b []u8) cx.Node {
	return bytes_node(b)
}

// io_read_image is read-bytes of at most N octets, answered as the bytes value it is: the
// octets are read into a block of their own and the value holds them (bytes_node_of_octets) —
// no digit of the `0x…` image is written at the read; a reader of the string gets the image
// rendered then, to-string-utf8 and the other readers of octets take the octets
// (https://github.com/cx-home/cx-private/issues/2052: reverse-complement reads 127 MB a 1 MiB
// chunk at a time; each chunk's 2 MiB image was written here and decoded again at
// to-string-utf8). A read under half of its block (a pipe answers 64 KB a read; the end)
// answers a block of its own size instead, so a short read never holds an N-sized block.
//
// The block is sized by what the read can answer (io_read_room), not by N alone
// (cx-home/cx-core-code#268): reverse-complement over a 100-line file asked for 1 MiB three
// times — the 6 KB of the file, then the end twice — and each read made a 1 MiB block to
// answer it (3.2 MB allocated, a collection started; idle RSS 4,848 KB against 4,688 KB with
// a 16 KiB request, box-2 arm64). A stream's size is not known: the N-sized block a short read
// there leaves unused stays with the handle (rd_spare) and the next read of that size reads
// into it.
fn io_read_image(mut h IoHandle, n int) !cx.Node {
	unsafe {
		m := io_read_room(h, n)
		// the octets' block comes unfilled: the read writes it, and the value holds it
		mut p := &u8(nil)
		if h.rd_spare != nil && h.rd_spare_n == m {
			p = h.rd_spare
			h.rd_spare = nil
		} else {
			p = str_buf_unfilled(m + 1)
		}
		mut buf := p.vbytes(m)
		nread := io_h_read(mut h, mut buf)!
		if nread < m / 2 {
			mut q := str_buf_unfilled(nread + 1)
			vmemcpy(q, p, nread)
			q[nread] = 0
			if m >= io_rd_spare_min && !io_read_room_off {
				h.rd_spare = p
				h.rd_spare_n = m
			}
			return bytes_node_of_octets(tos(q, nread))
		}
		p[nread] = 0
		return bytes_node_of_octets(tos(p, nread))
	}
}

// a block under this many octets is not kept for the next read (rd_spare)
const io_rd_spare_min = 65536

// CX_IO_READ_ROOM=0: every read-bytes makes a block of its request, none is kept (the A/B arm)
const io_read_room_off = os.getenv('CX_IO_READ_ROOM') == '0'

// io_read_room answers the size of the block a read-bytes of at most N octets needs on H: what
// the read can answer now when that is known — the octets its read-ahead holds (io_h_read
// serves those alone), or, on a regular file, the octets between its position and its end and
// one more (a file that grew since the size was read is not taken for ended: the read itself answers the end) — and N when
// it is not: a pipe, a terminal, a child's stream, a handle that also writes.
fn io_read_room(h &IoHandle, n int) int {
	if io_read_room_off {
		return n
	}
	avail := io_peek_avail(h)
	if avail > 0 {
		return if avail < n { avail } else { n }
	}
	// a handle that also writes may hold octets its file's size does not count yet
	if h.child_fd >= 0 || h.writable {
		return n
	}
	st := C.stat{}
	if C.fstat(h.file.fd, &st) != 0 || (u32(st.st_mode) & u32(C.S_IFMT)) != u32(C.S_IFREG) {
		return n
	}
	pos := h.file.tell() or { return n }
	left := i64(st.st_size) - pos
	if left < 0 {
		return 1
	}
	return if left + 1 < i64(n) { int(left + 1) } else { n }
}

fn io_datetime(s string) cx.Node {
	return cx.mk_scalar(.datetime_type, cx.sv_string(s))
}

pub fn io_null() cx.Node {
	return cx.mk_null()
}

fn io_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: items
	})
}

// ── argument readers ────────────────────────────────────────────────

pub fn io_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_text(n, v)
		}
	}
	note_operand_fault('io', 'io-', 'string', n)
	return none
}

pub fn io_arg_int(n cx.Node) ?i64 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		match v.kind() {
			.int_kind { return v.int_value() }
			.float_kind { return i64(v.float_value()) }
			else {}
		}
	}
	note_operand_fault('io', 'io-', 'int', n)
	return none
}

// io_arg_bytes accepts both bytes-typed and string-typed scalar payloads
// (both carry their octets in a V string).
fn io_arg_bytes(n cx.Node) ?[]u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return scalar_octets(n, v)
		}
	}
	note_operand_fault('io', 'io-', 'bytes', n)
	return none
}

// bytes_write_image writes the octets of IMG (a bytes_value_image) to F, 64 KB
// at a time decoded from the image in turn — the octets are never whole in
// memory (cx-examples#249: mandelbrot's block, 2 MB of octets decoded whole
// from its 4 MB image before the write).
fn bytes_write_image(mut f os.File, img string) ! {
	mut buf := []u8{len: 65536}
	mut k := 0
	mut i := 2
	for i < img.len {
		buf[k] = (bytes_hex_nibble(img[i]) << 4) | bytes_hex_nibble(img[i + 1])
		k++
		i += 2
		if k == buf.len {
			f.write(buf)!
			k = 0
		}
	}
	if k > 0 {
		f.write(buf[..k])!
	}
}

// io_arg_atom reads an atom scalar's name (e.g. :start / :exclusive).
// io_arg_bool_def reads a bool option, `def` when it is null or not a bool.
fn io_arg_bool_def(n cx.Node, def bool) bool {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return def
}

fn io_arg_atom(n cx.Node) ?string {
	if n.is_scalar_node() {
		if n.scalar_kind() == cx.ScalarType.atom_type {
			v := n.scalar_value()
			if v.is_string() {
				return v.string_value()
			}
		}
	}
	note_operand_fault('io', 'io-', 'atom', n)
	return none
}

// io_seq_strings collects a sequence element into a []string.
fn io_seq_strings(n cx.Node) ?[]string {
	if n.is_array_node() {
		return io_seq_strings(arr_marker_view(n)) // cx-examples#249: the compact array value
	}
	if n.is_element() {
		n_el := n.element()
		if n_el.name in ['__cx_seq__', '__cx_arr__', ''] {
			mut out := []string{cap: n_el.items.len}
			for it in n_el.items {
				out << io_arg_str(it) or { return none }
			}
			return out
		}
	}
	return none
}

// io_opts collects an opts map value into a key→node map.
fn io_opts(n cx.Node) map[string]cx.Node {
	mut m := map[string]cx.Node{}
	for e in n.map_entries() {
		if !e.is_decl() {
			m[e.key_str()] = e.value
		}
	}
	return m
}

fn io_opt_str(m map[string]cx.Node, key string, def string) string {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return def
}

fn io_opt_bool(m map[string]cx.Node, key string, def bool) bool {
	// read in place: a missed read built an error value (cx-core-code#225)
	np := unsafe { &cx.Node(m.value_ptr(key)) }
	if isnil(np) {
		return def
	}
	n := *np
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_bool() {
			return v.bool_value()
		}
	}
	return def
}

__global (
	// g_ioh_probe: count the handle ids io_handle_of reads through their text
	// form (g_ioh_text_reads) — the witness of io_handle_lookup_test.v
	// (cx-private#1923)
	g_ioh_probe      bool
	g_ioh_text_reads u64
)

// io_handle_of reads the integer handle id off a `[file handle=N …]` element.
// An int id inside the int range is read as the int (every handle verb and
// csv:rows' pull look a handle up per call: no text form, no parse); any other
// value is read through its text as before, so every element answers the id it
// answered (cx-private#1923).
fn io_handle_of(n cx.Node) ?int {
	if n.is_element() {
		n_el := n.element()
		for a in n_el.attrs {
			if a.name == 'handle' {
				if a.value.kind() == .int_kind {
					iv := a.value.int_value()
					if iv >= i64(min_i32) && iv <= i64(max_i32) {
						return int(iv)
					}
				}
				if g_ioh_probe {
					g_ioh_text_reads++
				}
				return int(cx.scalar_value_str_public(a.value).int())
			}
		}
	}
	return none
}

// io_read_whole is PATH's whole content (§1: a whole-file read materializes
// the entire content). A file is read by its size; a stream (file_is_stream:
// a pipe, FIFO or socket — /dev/stdin under `producer | cx …`) has content
// and no size, and the size probe's fseek fails on it, so it is read to its
// end (cx-core-code#241: read-file of a piped stdin raised CXER3401
// E_IO_NOT_FOUND).
fn io_read_whole(path string) !string {
	if file_is_stream(path) {
		return read_stream_to_end(path)!.bytestr()
	}
	return os.read_file(path)
}

// ── error mapping (§5) ──────────────────────────────────────────────
//
// Maps a V os error message to the closest §5 io error code. Best-effort
// classification on the message text since V's os does not expose errno
// uniformly across platforms.

// io_os_err classifies an io failure known only by its message (no errno): the text names the code,
// and a message no code names answers the catch-all E_IO_OS — never E_IO_NOT_FOUND by default
// (cx-core-code#302).
fn io_os_err(op string, path string, msg string) cx.Node {
	return io_os_classify(op, path, msg, 0)
}

// io_os_err_e classifies an io failure by its errno (V's os errors carry it as err.code()), then by
// its text. cx-core-code#302: V's open message ("failed to open file") names no cause, so at the
// open-file limit (EMFILE) the text match alone answered E_IO_NOT_FOUND on a file that exists.
fn io_os_err_e(op string, path string, e IError) cx.Node {
	return io_os_classify(op, path, e.msg(), e.code())
}

// io_os_classify: the text first (a message that names its cause keeps its code), then the errno
// (io.md §5: EMFILE / ENFILE answer CXER3413 E_IO_TOO_MANY_OPEN), and every errno no code names —
// or none at all — answers the catch-all CXER3414 E_IO_OS, which carries the errno.
fn io_os_classify(op string, path string, msg string, errno int) cx.Node {
	low := msg.to_lower()
	if low.contains('no such file') || low.contains('not found')
		|| low.contains('cannot find') || errno == C.ENOENT {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: ${op} ${path}: ${msg}')
	}
	if low.contains('read-only file system') || errno == C.EROFS {
		// a read-only source (io.md "Addresses"; cx-private#2125)
		return mk_err('cx-err:CXER3415', 'E_IO_READ_ONLY: ${op} ${path}: ${msg}')
	}
	if low.contains('permission denied') || low.contains('access is denied') || errno == C.EACCES
		|| errno == C.EPERM {
		return mk_err('cx-err:CXER3402', 'E_IO_PERMISSION_DENIED: ${op} ${path}: ${msg}')
	}
	if low.contains('exists') || errno == C.EEXIST {
		return mk_err('cx-err:CXER3403', 'E_IO_ALREADY_EXISTS: ${op} ${path}: ${msg}')
	}
	if low.contains('not a directory') || errno == C.ENOTDIR {
		return mk_err('cx-err:CXER3404', 'E_IO_NOT_A_DIRECTORY: ${op} ${path}: ${msg}')
	}
	if low.contains('is a directory') || errno == C.EISDIR {
		return mk_err('cx-err:CXER3405', 'E_IO_IS_A_DIRECTORY: ${op} ${path}: ${msg}')
	}
	if low.contains('broken pipe') || errno == C.EPIPE {
		return mk_err('cx-err:CXER3406', 'E_IO_BROKEN_PIPE: ${op} ${path}: ${msg}')
	}
	if low.contains('no space') || low.contains('disk full') || errno == C.ENOSPC
		|| errno == C.EDQUOT {
		return mk_err('cx-err:CXER3407', 'E_IO_DISK_FULL: ${op} ${path}: ${msg}')
	}
	if low.contains('too long') || errno == C.ENAMETOOLONG {
		return mk_err('cx-err:CXER3408', 'E_IO_NAME_TOO_LONG: ${op} ${path}: ${msg}')
	}
	if low.contains('too many open files') || errno == C.EMFILE || errno == C.ENFILE {
		return mk_err('cx-err:CXER3413', 'E_IO_TOO_MANY_OPEN: ${op} ${path}: ${msg} (errno ${errno})')
	}
	return mk_err('cx-err:CXER3414', 'E_IO_OS: ${op} ${path}: ${msg} (errno ${errno})')
}

const io_handle_closed = 'E_IO_HANDLE_CLOSED: operation on an already-closed handle'

// io_std_handle resolves a `[std-stream name=… fd=N]` element — the handle
// shape produced by cx-stdlib/env's stdin/stdout/stderr — to a live IoHandle
// over the matching C stdio stream, so the ordinary read/write surface
// (read-line, write-line, write-string, flush, …) works on the standard
// streams. Returns none for any other element shape.
fn io_std_handle(n cx.Node) ?&IoHandle {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if el.name != 'std-stream' {
		return none
	}
	mut fd := -1
	mut sname := ''
	for a in el.attrs {
		match a.name {
			'fd' { fd = int(cx.scalar_value_str_public(a.value).int()) }
			'name' { sname = cx.scalar_value_str_public(a.value) }
			else {}
		}
	}
	mut file := os.File{}
	mut readable := false
	mut writable := false
	match fd {
		0 {
			file = os.stdin()
			readable = true
		}
		1 {
			file = os.stdout()
			writable = true
		}
		2 {
			file = os.stderr()
			writable = true
		}
		else {
			return none
		}
	}
	if p := io_std_existing(fd) {
		return p
	}
	h := &IoHandle{
		path:     '<${sname}>'
		mode:     if readable { 'r' } else { 'w' }
		file:     file
		is_open:  true
		readable: readable
		writable: writable
		is_std:   true
	}
	// get_or_put: two workers asking for stdin at once both receive the one handle stored first.
	return unsafe { &IoHandle(g_io_std.get_or_put(fd, voidptr(h))) }
}

fn io_std_existing(fd int) ?&IoHandle {
	p := g_io_std.get(fd)
	if p == unsafe { nil } {
		return none
	}
	return unsafe { &IoHandle(p) }
}

// io_h_read reads up to buf.len bytes from a handle, routing to the raw child
// pipe fd (os.fd_read → read(2)) when child_fd >= 0, else the os.File. Returns
// bytes read (0 = EOF).
fn io_h_read(mut h IoHandle, mut buf []u8) !int {
	avail := io_peek_avail(h)
	if avail > 0 {
		n := if buf.len < avail { buf.len } else { avail }
		for i in 0 .. n {
			buf[i] = h.peeked[h.peek_pos + i]
		}
		io_peek_consume(mut h, n)
		return n
	}
	if h.child_fd >= 0 {
		s, nb := os.fd_read(h.child_fd, buf.len)
		if nb <= 0 {
			return 0
		}
		for i in 0 .. nb {
			buf[i] = s[i]
		}
		return nb
	}
	// the end of a file or stream is a read of nothing (POSIX read answers 0), as the child-fd
	// branch above answers it: V's File.read answers its Eof error there, which read-bytes
	// classified as CXER3414 E_IO_OS (errno 0) (https://github.com/cx-home/cx-private/issues/2052)
	return h.file.read(mut buf) or {
		if err is os.Eof {
			return 0
		}
		return err
	}
}

// io_peek_avail answers how many read-ahead bytes the handle holds unread.
@[inline]
fn io_peek_avail(h &IoHandle) int {
	return h.peeked.len - h.peek_pos
}

// io_peek_consume marks n read-ahead bytes served, dropping the buffer once
// it is spent.
@[inline]
fn io_peek_consume(mut h IoHandle, n int) {
	h.peek_pos += n
	if h.peek_pos >= h.peeked.len {
		h.peeked = []u8{}
		h.peek_pos = 0
	}
}

// io_read_ahead_ok answers whether read-line may read a handle ahead in chunks
// (cx-core-code#94): a read-only FILE handle. A stream (stdin, a child's pipe)
// keeps its byte-at-a-time read — another reader of the same fd must not lose
// what a chunk took — and a handle that also writes keeps its file offset
// where the caller's reads left it.
@[inline]
fn io_read_ahead_ok(h &IoHandle) bool {
	return h.child_fd < 0 && !h.is_std && h.readable && !h.writable
}

// io_ra_chunk is the handle's read-ahead chunk to refill `peeked` from
// (IoHandle.ra_chunk), made on the first refill; .nofree, as every copy of it
// is a view of the one buffer the handle keeps.
fn io_ra_chunk(mut h IoHandle) []u8 {
	if h.ra_chunk.len != io_read_ahead_chunk {
		h.ra_chunk = []u8{len: io_read_ahead_chunk}
		unsafe {
			h.ra_chunk.flags.set(.nofree)
		}
	}
	return h.ra_chunk
}

// io_read_line reads one line off the handle, without its LF (or CRLF), and
// answers whether anything was read at all (false at EOF). On a read-ahead
// handle it scans a 64 KiB chunk for the newline — one read(2) per chunk, not
// one per byte (cx-core-code#94: a 900k-line loop paid ~40 read calls a line);
// elsewhere it reads byte by byte as before.
fn io_read_line(mut h IoHandle) ([]u8, bool) {
	if io_read_ahead_ok(h) {
		// cx-core-code#242: a line whole inside the chunk in hand (every line but
		// about one per 64 KiB) is answered as a view of it before anything is
		// allocated — the line buffer below cost an allocation on every call
		avail := io_peek_avail(h)
		if avail > 0 {
			start := h.peek_pos
			nl := unsafe { C.memchr(&h.peeked[start], `\n`, usize(avail)) }
			if nl != unsafe { nil } {
				i := start + int(u64(nl) - u64(&h.peeked[start]))
				seg := h.peeked[start..i]
				io_peek_consume(mut h, i - start + 1)
				return seg, true
			}
		}
	}
	mut line := []u8{}
	mut got := false
	if io_read_ahead_ok(h) {
		for {
			avail := io_peek_avail(h)
			if avail > 0 {
				got = true
				start := h.peek_pos
				// cx-private#1935: the newline is found by memchr, not a bounds-checked
				// byte loop (csv:rows reads every byte of its file through here)
				nl := unsafe { C.memchr(&h.peeked[start], `\n`, usize(avail)) }
				if nl != unsafe { nil } {
					i := start + int(u64(nl) - u64(&h.peeked[start]))
					if line.len == 0 {
						// the line sits whole inside the chunk (every line but one
						// per 64 KiB): answer a view of the chunk, not a copy
						// (cx-private#1925: csv:rows paid one fresh array per record
						// here; the chunk stays alive while a view of it does, and
						// every caller copies or consumes the line before its next read)
						seg := h.peeked[start..i]
						io_peek_consume(mut h, i - start + 1)
						return seg, true
					}
					line << h.peeked[start..i]
					io_peek_consume(mut h, i - start + 1)
					return line, true
				}
				line << h.peeked[start..]
				io_peek_consume(mut h, avail)
			}
			mut chunk := io_ra_chunk(mut h)
			n := h.file.read(mut chunk) or { 0 }
			if n <= 0 {
				return line, got
			}
			h.peeked = chunk[..n]
			h.peek_pos = 0
		}
	}
	mut one := []u8{len: 1}
	for {
		nread := io_h_read(mut h, mut one) or { break }
		if nread == 0 {
			break
		}
		got = true
		if one[0] == `\n` {
			break
		}
		line << one[0]
	}
	return line, got
}

// io_line_pull is io:line-iter's pull hook (cx-core-code#102): the next line
// off the handle where it stands — its newline (and a CR before it) dropped —
// or none at EOF, where a file handle closes (io.md §3.4: "closes its backing
// handle on exhaustion"; idempotent, as io-close). A handle closed under the
// walk answers its CXER3409 err as the last item. `idn` is the handle id read
// once at construction (-1 for a std stream), so a pull is one map lookup; a
// line wholly inside the read-ahead chunk is one memchr and one string.
fn io_line_pull(handle cx.Node, idn cx.Node) ?cx.Node {
	id := int(scalar_int(idn) or { -1 })
	mut h := unsafe { &IoHandle(nil) }
	if id >= 0 {
		hh := io_lookup(id) or { return mk_err('cx-err:CXER3409', io_handle_closed) }
		if !hh.is_open {
			return mk_err('cx-err:CXER3409', io_handle_closed)
		}
		h = hh
	} else {
		hh, errn, ok := io_get_open(handle)
		if !ok {
			return errn
		}
		h = hh
	}
	if io_read_ahead_ok(h) {
		avail := io_peek_avail(h)
		if avail > 0 {
			start := h.peek_pos
			nl := unsafe { C.memchr(&h.peeked[start], `\n`, usize(avail)) }
			if nl != unsafe { nil } {
				i := start + int(u64(nl) - u64(&h.peeked[start]))
				mut end := i
				if end > start && h.peeked[end - 1] == `\r` {
					end--
				}
				s := h.peeked[start..end].bytestr()
				io_peek_consume(mut h, i - start + 1)
				return io_str(s)
			}
		}
	}
	line, got := io_read_line(mut h)
	if !got {
		if id >= 0 {
			io_close_id(id)
		}
		return none
	}
	mut ls := line.bytestr()
	if ls.ends_with('\r') {
		ls = ls[..ls.len - 1]
	}
	return io_str(ls)
}

// io_write_string is the io-write-string arm past its gate: the string's bytes
// written to the open handle, a std stream flushed.
fn io_write_string(args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	s := io_arg_str(args[1]) or { return none }
	// the string's own bytes, not a copy (s.bytes() allocated every write;
	// https://github.com/cx-home/cx-private/issues/2052): s is alive through the write
	io_h_write(mut h, unsafe { s.str.vbytes(s.len) }) or {
		return io_os_err_e('write-string', h.path, err)
	}
	if h.is_std && h.child_fd < 0 {
		h.file.flush()
	}
	return io_null()
}

// io_h_write writes all of data, routing to the raw child pipe fd (os.fd_write
// → blocks until fully written) when child_fd >= 0, else the os.File.
fn io_h_write(mut h IoHandle, data []u8) ! {
	if h.child_fd >= 0 {
		os.fd_write(if h.child_wfd >= 0 { h.child_wfd } else { h.child_fd }, data.bytestr())
		return
	}
	h.file.write(data)!
}

// io_stream_has_more answers whether one more byte can be read, WITHOUT
// consuming it: the byte is pushed back on the handle (#1535). Used by `is-eof`
// for a handle that has no position — a std stream or a child's pipe.
fn io_stream_has_more(mut h IoHandle) bool {
	if io_peek_avail(h) > 0 {
		return true
	}
	mut one := []u8{len: 1}
	n := io_h_read(mut h, mut one) or { return false }
	if n <= 0 {
		return false
	}
	h.peeked = [one[0]]
	h.peek_pos = 0
	return true
}

// io_drain_stream reads a handle that has no path to EOF — a raw child fd, or a
// std stream from cx-stdlib/env (#1535). `read-all` / `read-all-bytes` are
// path-based for FILE handles and must stream-drain everything else; opening
// `h.path` for a stream is what produced `failed to open file "<stdin>"`.
fn io_drain_stream(mut h IoHandle) []u8 {
	mut out := []u8{}
	for {
		mut tmp := []u8{len: 8192}
		n := io_h_read(mut h, mut tmp) or { break }
		if n <= 0 {
			break
		}
		out << tmp[..n]
	}
	return out
}

// io_register_child_fd registers a raw child-stdio fd as an io handle and
// returns its `[file handle=N role=…]` element (process.md §2.4). Called by
// cx-stdlib/process's stdin/stdout/stderr/pty accessors.
pub fn io_register_child_fd(fd int, role string, readable bool, writable bool) cx.Node {
	h := &IoHandle{
		path:     '<${role}>'
		mode:     if readable { 'r' } else { 'w' }
		is_open:  true
		readable: readable
		writable: writable
		child_fd: fd
	}
	id := io_register(h)
	return cx.mk_element(cx.Element{
		name:  'file'
		attrs: [
			cx.Attribute{ name: 'handle', value: cx.sv_of(i64(id)) },
			cx.Attribute{ name: 'role', value: cx.sv_of(role) },
		]
	})
}

// io_register_pty_master registers a spawn-pty master (process.md §3.6) as one
// bidirectional io handle: reads come from `rfd`, the pump's pipe that drains
// the master as the child writes (#1125), writes go to `wfd`, the master.
pub fn io_register_pty_master(rfd int, wfd int) cx.Node {
	h := &IoHandle{
		path:      '<child-pty-master>'
		mode:      'r'
		is_open:   true
		readable:  true
		writable:  true
		child_fd:  rfd
		child_wfd: wfd
	}
	id := io_register(h)
	return cx.mk_element(cx.Element{
		name:  'file'
		attrs: [
			cx.Attribute{ name: 'handle', value: cx.sv_of(i64(id)) },
			cx.Attribute{ name: 'role', value: cx.sv_of('child-pty-master') },
		]
	})
}

// io_close_pty_master closes a pty master handle when its process is closed
// (process.md §3.2 close): the pump's read end is closed and the handle is
// marked closed, so a later read or write answers the closed-handle refusal.
// The master itself belongs to the proc handle, which closes it.
pub fn io_close_pty_master(id int) {
	mut h := io_lookup(id) or { return }
	if h.is_open {
		if h.child_fd >= 0 {
			os.fd_close(h.child_fd)
			h.child_fd = -1
		}
		h.child_wfd = -1
		h.is_open = false
	}
}

// io_handle_raw_fd resolves a `[file handle=N …]` element to the raw OS fd it
// wraps, when it wraps one (a child_fd-backed handle: a spawned child's
// stdin/stdout/stderr, or a pty master). Returns none for os.File-backed
// handles — a buffered file is not a selectable source. This is DP4 (h)'s
// V-side resolver: it lets `term:select` treat a process-stream handle as an
// fd-bearing source without the process pack growing a second handle shape.
pub fn io_handle_raw_fd(n cx.Node) ?int {
	if n.is_element() && n.element_head().name == 'file' {
		n_el := n.element()
		for a in n_el.attrs {
			if a.name == 'handle' {
				id := int(cx.scalar_value_str_public(a.value).int())
				h := io_lookup(id) or { return none }
				if h.is_open && h.child_fd >= 0 {
					return h.child_fd
				}
				return none
			}
		}
	}
	return none
}

// io_get_open resolves a handle argument to its live IoHandle. On failure
// returns (_, err_node, false) with CXER3409 (closed/unknown handle).
fn io_get_open(arg cx.Node) (&IoHandle, cx.Node, bool) {
	if sh := io_std_handle(arg) {
		return sh, io_null(), true
	}
	id := io_handle_of(arg) or {
		return unsafe { nil }, mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: expected a file handle element'), false
	}
	h := io_lookup(id) or {
		return unsafe { nil }, mk_err('cx-err:CXER3409', io_handle_closed), false
	}
	if !h.is_open {
		return unsafe { nil }, mk_err('cx-err:CXER3409', io_handle_closed), false
	}
	return h, io_null(), true
}

// ── handle element (§2.1) ───────────────────────────────────────────

fn io_handle_element(id int, h &IoHandle) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'file'
		attrs: [
			cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(id))
			},
			cx.Attribute{
				name:  'path'
				value: cx.sv_of(h.path)
			},
			cx.Attribute{
				name:  'mode'
				value: cx.sv_of(h.mode)
			},
		]
	})
}

// ── stat element (§3.5) ─────────────────────────────────────────────

fn io_stat_element(path string) cx.Node {
	is_dir := os.is_dir(path)
	is_link := os.is_link(path)
	mut sz := i64(0)
	if !is_dir {
		sz = i64(os.file_size(path))
	}
	mtime := os.file_last_mod_unix(path)
	// io.md §3.5: `permissions` in the permission-bit spelling (`rw-r--r--`),
	// the owner, group and world triplets of the mode. cx-platform/secrets reads
	// it to refuse a master-key file whose mode is not 0600 (RULED: SEC-1).
	perms := io_stat_permissions(path)
	// io.md §3.5: `owner` and `group` name the uid and gid of what the path
	// resolves to (a symlink's target), as `ls -l`'s columns do; the number as
	// text when the user or group database has no entry (cx-home/cx-core-code#150).
	owner, group := io_stat_owner_group(path)
	return cx.mk_element(cx.Element{
		name:  'stat'
		attrs: [
			cx.Attribute{
				name:  'path'
				value: cx.sv_of(path)
			},
			cx.Attribute{
				name:  'size'
				value: cx.sv_of(sz)
			},
			cx.Attribute{
				name:  'is-file'
				value: cx.sv_of(os.is_file(path))
			},
			cx.Attribute{
				name:  'is-directory'
				value: cx.sv_of(is_dir)
			},
			cx.Attribute{
				name:  'is-symlink'
				value: cx.sv_of(is_link)
			},
			cx.Attribute{
				name:  'modified'
				value: cx.sv_of(i64(mtime))
			},
			cx.Attribute{
				name:  'permissions'
				value: cx.sv_of(perms)
			},
			cx.Attribute{
				name:  'owner'
				value: cx.sv_of(owner)
			},
			cx.Attribute{
				name:  'group'
				value: cx.sv_of(group)
			},
			// the version token update-file's if-version takes (io.md
			// "Addresses"; cx-private#2125): mtime-ns and size
			cx.Attribute{
				name:  'version'
				value: cx.sv_of(io_local_version(path))
			},
		]
	})
}

// io_stat_owner_group answers the owner and group names of `path`'s target;
// empty strings when stat cannot read it.
fn io_stat_owner_group(path string) (string, string) {
	st := os.stat(path) or { return '', '' }
	owner := os_user_name(int(st.uid)) or { st.uid.str() }
	group := os_group_name(int(st.gid)) or { st.gid.str() }
	return owner, group
}

// io_stat_permissions renders the nine permission bits of `path`'s mode as
// io.md §3.5 spells them (`rwxr-x---`); a path stat cannot read answers the
// empty string, which no mode renders.
fn io_stat_permissions(path string) string {
	st := os.stat(path) or { return '' }
	bits := st.mode & 0o777
	marks := 'rwxrwxrwx'
	mut out := []u8{len: 9, init: `-`}
	for i in 0 .. 9 {
		if bits & (u32(1) << u32(8 - i)) != 0 {
			out[i] = marks[i]
		}
	}
	return out.bytestr()
}

// ── mode → open flags + capability ──────────────────────────────────

// io_mode_cap returns the capability ('read'/'write') required for an open
// in the given mode (§7). Read mode → read; write/append → write.
fn io_mode_cap(mode string) string {
	return match mode {
		'r' { 'read' }
		else { 'write' }
	}
}

fn io_mode_readable(mode string) bool {
	return mode in ['r', 'r+', 'w+', 'a+']
}

fn io_mode_writable(mode string) bool {
	return mode != 'r'
}

// io_open_impl performs the real os open (behind the cap_guard) and
// registers the handle. Returns the handle element or an err value.
fn io_open_impl(path string, mode string) cx.Node {
	mut f := os.File{}
	match mode {
		'r' {
			f = os.open(path) or { return io_os_err_e('open', path, err) }
		}
		'w', 'w+' {
			f = os.create(path) or { return io_os_err_e('open', path, err) }
		}
		'a', 'a+' {
			// open_file, not open_append: open_append keeps only the C FILE and
			// leaves the descriptor 0, so §3.9's flock on an append handle locked
			// fd 0 (#1711). open_file opens O_APPEND|O_CREAT and keeps both.
			f = os.open_file(path, mode) or { return io_os_err_e('open', path, err) }
		}
		'r+' {
			f = os.open_file(path, 'r+') or { return io_os_err_e('open', path, err) }
		}
		'x' {
			if os.exists(path) {
				return mk_err('cx-err:CXER3403', 'E_IO_ALREADY_EXISTS: open ${path}')
			}
			f = os.create(path) or { return io_os_err_e('open', path, err) }
		}
		else {
			// io.md §2.2 is a closed table. An unknown mode (`:append`, `"q"`) used
			// to open READ-ONLY in silence, so a program asking to append got a
			// handle that refused every write, or none at all for a new file
			// (found by #1711's reproduction; RULED: FIX-1, CXF-8).
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: open mode must be one of "r" "r+" "w" "w+" "a" "a+" "x", got `${mode}` (io.md §2.2)')
		}
	}
	h := &IoHandle{
		path:     path
		mode:     mode
		file:     f
		is_open:  true
		readable: io_mode_readable(mode)
		writable: io_mode_writable(mode)
	}
	id := io_register(h)
	return io_handle_element(id, h)
}

// io_close_id closes the handle `id` (io.md §3.2 close; §7: no capability).
// Idempotent: a closed or unknown handle is left alone, never CXER3409. A
// temp-file handle takes its file with it (io.md §3.8, cx-core-code#48).
// Shared by `io-close` and the `[?with-open]` close of an io handle
// (io_close_by_handle, cx-core-code#62).
fn io_close_id(id int) {
	mut h := io_lookup(id) or { return }
	if h.is_open {
		if h.child_fd >= 0 {
			// closing a child's stdin signals EOF (process.md §2.4).
			os.fd_close(h.child_fd)
			h.child_fd = -1
		} else {
			h.file.close()
		}
		h.is_open = false
		h.rd_spare = unsafe { nil }
		// a file already gone is not an error
		if h.delete_on_close {
			os.rm(h.path) or {}
		}
	}
}

// io_close_by_handle is the `io/close` close kind (close_by_kind, eval.v):
// the close [?with-open] fires for an io handle (cx-core-code#62). The
// `-d cx_no_pack_io` build carries a no-op twin (io_close_d_cx_no_pack_io.v).
fn io_close_by_handle(hid int) ! {
	io_close_id(hid)
}

// io_stdlib_builtin_env answers the handle-producing io verbs with the handle
// stamped closeable (code.md §8.10.7: io handles are [?with-open]'s canonical
// consumers; cx-core-code#62) — the close is io/close, idempotent like
// io-close. Every other io verb runs env-free in the chain.
fn io_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if name == 'io-update-file' && args.len >= 2 && io_arg_str(args[1]) == none
		&& io_arg_bytes(args[1]) == none {
		// update-file's fn form: read -> fn -> conditional write (io.md
		// "Addresses"; https://github.com/cx-home/cx-private/issues/2125)
		return io_update_fn(args, mut env)
	}
	if name !in ['io-open', 'io-open-with-opts', 'io-temp-file'] {
		return none
	}
	r := io_stdlib_builtin(name, args) or { return none }
	if !r.is_element() || r.element_head().name != 'file' {
		return r
	}
	hid := io_handle_of(r) or { return r }
	return closeable_stamp_kind(r, 'io/close', '', hid, mut env)
}

// io_is_fs_root reports whether the resolved path is a filesystem root or
// drive/volume root (§4.6 remove-tree root guard).
fn io_is_fs_root(resolved string) bool {
	if resolved == '/' || resolved == '' {
		return true
	}
	// Windows drive root: "C:\" / "C:/" or bare "C:".
	if resolved.len <= 3 && resolved.len >= 2 && resolved[1] == `:` {
		return true
	}
	return false
}

// ── primitive dispatch ──────────────────────────────────────────────

// io_read_caps / io_write_caps (the §7 read-path / write-path cap lists the
// dispatch below fences on) live in effect_alignment.v — I4: profile-invariant
// purity data, outside this `-d cx_no_pack_io`-gated file.

// the three answers of io_path_arg_indexes, shared: its callers only read them
// (cx-private#2052: a fresh array for every io call was an allocation a line
// of fasta's 4.17 million writes)
const io_path_args_first = [0]
const io_path_args_both = [0, 1]
const io_path_args_none = []int{}

// io_path_arg_indexes returns the positional arguments of `name` that name a
// FILESYSTEM PATH — the candidates the granted read / write roots judge
// (RULED: 1061-a). An empty result means the primitive names no path: it
// either takes an open HANDLE (admitted when the handle was opened — the
// open charged the path) or produces a path of the engine's own choosing
// (`io-system-temp-dir`, and `io-temp-dir` / `io-temp-file`, whose arms judge
// the path they create against the write roots themselves — TMPW-1).
//
// `io-rename` / `io-copy` / `io-copy-tree` / `io-symlink` are the two-path
// shapes of 1061-a (4): EVERY argument must be admitted under the roots of
// the capability the primitive charges, so a rename with one endpoint outside
// every write root refuses naming that endpoint.
fn io_path_arg_indexes(name string) []int {
	return match name {
		'io-read-file', 'io-read-file-bytes', 'io-read-file-lines', 'io-stat', 'io-exists',
		'io-is-file', 'io-is-directory', 'io-is-symlink', 'io-list-dir', 'io-glob',
		'io-glob-iter', 'io-walk', 'io-readlink', 'io-size', 'io-created-time',
		'io-modified-time', 'io-open', 'io-open-with-opts', 'io-write-file',
		'io-write-file-bytes', 'io-write-file-lines', 'io-append-file',
		'io-append-file-bytes', 'io-make-dir', 'io-make-dirs', 'io-remove',
		'io-remove-dir', 'io-remove-tree' {
			io_path_args_first
		}
		'io-rename', 'io-copy', 'io-copy-tree', 'io-symlink' {
			io_path_args_both
		}
		else {
			io_path_args_none
		}
	}
}

// io_guard_paths charges the granted path roots for every path argument of
// `name`. The boolean capability gate is charged by the caller first.
fn io_guard_paths(capability string, name string, args []cx.Node) ?cx.Node {
	for idx in io_path_arg_indexes(name) {
		if idx >= args.len {
			continue
		}
		mut p := io_arg_str(args[idx]) or { continue }
		// the SOURCE of a copy is read, so it is judged under the read roots (the
		// side that argument charges, security.md §2; cx-core-code#55)
		arg_cap := if (name == 'io-copy' || name == 'io-copy-tree') && idx == 0 {
			'read'
		} else {
			capability
		}
		// io-symlink's TARGET: the operating system resolves a relative
		// target against the LINK's directory, never the working directory,
		// so that is where it is judged (REFUTE-1 on CORE3, cx-core-code#49's
		// class).
		if name == 'io-symlink' && idx == 0 && !os.is_abs_path(p) && args.len > 1 {
			link := io_arg_str(args[1]) or { '' }
			p = os.join_path(os.dir(link), p)
		}
		// a verb that acts on a symlink AS a link (unlink, rename, lstat,
		// readlink, the new link's own name) lands on the link itself, not
		// on what it points at: judge the link's directory and its name
		// (cx-core-code#55, the rule of CORE3: a path is judged where the
		// operating system lands)
		if io_acts_on_link(name, idx) {
			if d := caps_path_guard_nofollow(arg_cap, p) {
				return d
			}
			continue
		}
		if d := caps_path_guard(arg_cap, p) {
			return d
		}
	}
	return none
}

// io_acts_on_link reports whether argument `idx` of `name` is acted on as a
// link (lstat / unlink / rename / readlink / the name a symlink creates),
// never followed through its final component.
fn io_acts_on_link(name string, idx int) bool {
	return match name {
		'io-remove', 'io-is-symlink', 'io-readlink' { idx == 0 }
		'io-rename' { true }
		'io-symlink' { idx == 1 }
		else { false }
	}
}

// io_tree_denial walks the tree under `top` the way walk, glob's `**` and
// copy-tree reach it — every entry, through any link the OS would follow —
// and answers the first entry the `capability` roots refuse, so an entry the
// caller did not spell is judged by the one admission function as the
// spelled argument was (REFUTE-1 on CORE3: a planted link out of the root
// was followed). A link is judged before it is descended into. With no roots
// in force the grant is unscoped and nothing is walked.
fn io_tree_denial(capability string, top string) ?string {
	if caps_path_roots(capability).len == 0 {
		return none
	}
	mut stack := [top]
	// A link back to an ancestor inside the root is a cycle; each resolved
	// directory is listed once.
	mut seen := map[string]bool{}
	for stack.len > 0 {
		dir := stack.pop()
		if !caps_path_allowed(capability, dir) {
			return dir
		}
		if !os.is_dir(dir) {
			continue
		}
		res := caps_path_os(dir)
		if res in seen {
			continue
		}
		seen[res] = true
		entries := os.ls(dir) or { continue }
		for e in entries {
			stack << os.join_path(dir, e)
		}
	}
	return none
}

// io_copy_tree_denial judges every entry copy-tree would read under `from` and
// every entry it would write under `to` (the same relative path, plus `to`
// itself), so a destination entry that is a link out of the root refuses
// before anything is copied. Answers (capability, path) of the first refusal.
fn io_copy_tree_denial(from string, to string) ?(string, string) {
	// the entries copy-tree READS are judged under the read roots
	// (cx-core-code#55); the ones it writes under the write roots
	if bad := io_tree_denial('read', from) {
		return 'read', bad
	}
	if caps_path_roots('write').len == 0 {
		return none
	}
	mut stack := ['']
	mut seen := map[string]bool{}
	for stack.len > 0 {
		rel := stack.pop()
		src := if rel == '' { from } else { os.join_path(from, rel) }
		dst := if rel == '' { to } else { os.join_path(to, rel) }
		if !caps_path_allowed('write', dst) {
			return 'write', dst
		}
		if !os.is_dir(src) {
			continue
		}
		res := caps_path_os(src)
		if res in seen {
			continue
		}
		seen[res] = true
		entries := os.ls(src) or { continue }
		for e in entries {
			stack << if rel == '' { e } else { os.join_path(rel, e) }
		}
	}
	return none
}

// io_open_opt_keys: io.md §3.2's open-with-opts table — a closed key set
// (README §4.1; cx-private#1812 gap-172, RULED: GAPS-1).
const io_open_opt_keys = ['mode', 'encoding', 'buffer-size', 'line-terminator', 'atomic']

fn io_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	// the per-record write verb first: its gate is the write grant alone (a
	// handle verb names no path: io_path_arg_indexes), and the name tests
	// below — the two capability lists, then the match's arms in order — cost
	// more than its write (https://github.com/cx-home/cx-private/issues/2052:
	// fasta 25M writes 4.17 million lines)
	if name == 'io-write-string' {
		if d := cap_guard('write', name) {
			return d
		}
		return io_write_string(args)
	}
	// an unknown open-with-opts key is a shape fault of the call, refused by
	// name BEFORE the capability gate and before any os touch — the same
	// answer granted or not.
	if name == 'io-open-with-opts' && args.len > 1 {
		if e := opts_refuse_unknown('[\$io:open-with-opts]', 'cx-err:CXER0100', args[1], io_open_opt_keys) {
			return e
		}
	}
	// ── addresses (io.md "Addresses"; cx-private#2125) ─────────────────
	// a call whose path argument is spelled as an address goes to its
	// carrier (file:// runs the local arm below with its path); a remote
	// address charges `net` for its host, never read / write
	if r := io_addr_route(name, args) {
		return r
	}
	// ── capability gate (§7), fail-closed BEFORE any effect ─────────────
	// `open` derives its capability from the requested mode; every other
	// effectful primitive maps statically. `close` (io-close) requires no
	// capability and is intentionally absent from both lists.
	//
	// The gate is charged WITH THE PATH the call names (RULED: 1061-a (5)):
	// the boolean grant first — an ungranted capability says so — and then the
	// path against the granted roots, through the one admission function. A
	// primitive taking a HANDLE rather than a path was admitted at its open
	// (io_path_arg_indexes returns none for it); a two-path primitive admits
	// only when EVERY argument is admitted (1061-a (4)).
	if name == 'io-open' {
		mode := if args.len > 1 { io_arg_str(args[1]) or { 'r' } } else { 'r' }
		cap := io_mode_cap(mode)
		if d := cap_guard(cap, 'open ${mode}') {
			return d
		}
		if d := io_guard_paths(cap, name, args) {
			return d
		}
	} else if name == 'io-temp-dir' || name == 'io-temp-file' {
		// TMPW-1 (cx-core-code#47): the two temp CREATORS charge the write
		// grant, and an ungranted write names the directory they would have
		// written under; each arm then judges the exact path it creates
		// against the granted write roots before creating it.
		if !cap_allowed('write') {
			return cap_deny('write', '${name} under ${io_temp_root()}')
		}
		if d := cap_guard('write', name) {
			return d
		}
	} else if name in io_read_caps {
		if d := cap_guard('read', name) {
			return d
		}
		if d := io_guard_paths('read', name, args) {
			return d
		}
	} else if name in io_write_caps {
		if d := cap_guard('write', name) {
			return d
		}
		// a copy READS its source: the read grant is charged too (cx-core-code#55)
		if name == 'io-copy' || name == 'io-copy-tree' {
			if d := cap_guard('read', name) {
				return d
			}
		}
		if d := io_guard_paths('write', name, args) {
			return d
		}
	}

	// ── §3.7 continuous filesystem watch (#128-B) ───────────────────────
	// The watch verbs live in stdlib_iowatch_dispatch_notd_cx_no_pack_io.v over
	// the engine in stdlib_iowatch.v (+ OS backends) — RING 1 again since RS-5
	// (#1591 item 7). They dispatch through the registry (ring1_register.v;
	// probed before this pack) and carry their read-path cap gate with
	// them (iowatch_stdlib_builtin); watch-close — like close — needs none.

	match name {
		// ── §3.1 whole-file convenience ─────────────────────────────
		'io-read-file' {
			return io_stdlib_builtin_arm_io_read_file(name, args)
		}
		'io-read-file-bytes' {
			return io_stdlib_builtin_arm_io_read_file_bytes(name, args)
		}
		'io-read-file-lines' {
			return io_stdlib_builtin_arm_io_read_file_lines(name, args)
		}
		'io-write-file' {
			return io_stdlib_builtin_arm_io_write_file(name, args)
		}
		'io-edit-file' {
			return io_stdlib_builtin_arm_io_edit_file(name, args)
		}
		'io-update-file' {
			return io_stdlib_builtin_arm_io_update_file(name, args)
		}
		'io-bind' {
			return io_bind_call(args)
		}
		'io-write-file-bytes' {
			return io_stdlib_builtin_arm_io_write_file_bytes(name, args)
		}
		'io-write-file-lines' {
			return io_stdlib_builtin_arm_io_write_file_lines(name, args)
		}
		'io-append-file' {
			return io_stdlib_builtin_arm_io_append_file(name, args)
		}
		'io-append-file-bytes' {
			return io_stdlib_builtin_arm_io_append_file_bytes(name, args)
		}

		// ── §3.2 streaming handles ──────────────────────────────────
		'io-open' {
			path := io_arg_str(args[0]) or { return none }
			mode := io_arg_str(args[1]) or { 'r' }
			return io_open_impl(path, mode)
		}
		'io-open-with-opts' {
			return io_stdlib_builtin_arm_io_open_with_opts(name, args)
		}
		'io-close' {
			return io_stdlib_builtin_arm_io_close(name, args)
		}

		// ── §3.3 stream operations ──────────────────────────────────
		'io-read-bytes' {
			return io_stdlib_builtin_arm_io_read_bytes(name, args)
		}
		'io-read-line' {
			return io_stdlib_builtin_arm_io_read_line(name, args)
		}
		'io-read-all' {
			return io_stdlib_builtin_arm_io_read_all(name, args)
		}
		'io-read-all-bytes' {
			return io_stdlib_builtin_arm_io_read_all_bytes(name, args)
		}
		'io-write-bytes' {
			return io_stdlib_builtin_arm_io_write_bytes(name, args)
		}
		'io-write-string' {
			return io_write_string(args)
		}
		'io-write-line' {
			return io_stdlib_builtin_arm_io_write_line(name, args)
		}
		'io-flush' {
			return io_stdlib_builtin_arm_io_flush(name, args)
		}
		'io-seek' {
			return io_stdlib_builtin_arm_io_seek(name, args)
		}
		'io-truncate' {
			return io_stdlib_builtin_arm_io_truncate(name, args)
		}
		'io-tell' {
			return io_stdlib_builtin_arm_io_tell(name, args)
		}
		'io-is-eof' {
			return io_stdlib_builtin_arm_io_is_eof(name, args)
		}

		// ── §3.4 lazy line iteration ────────────────────────────────
		'io-line-iter' {
			return io_stdlib_builtin_arm_io_line_iter(name, args)
		}

		// ── §3.5 filesystem queries ─────────────────────────────────
		'io-exists' {
			path := io_arg_str(args[0]) or { return none }
			return io_bool(os.exists(path))
		}
		'io-is-file' {
			path := io_arg_str(args[0]) or { return none }
			return io_bool(os.is_file(path))
		}
		'io-is-directory' {
			path := io_arg_str(args[0]) or { return none }
			return io_bool(os.is_dir(path))
		}
		'io-is-symlink' {
			path := io_arg_str(args[0]) or { return none }
			return io_bool(os.is_link(path))
		}
		'io-stat' {
			return io_stdlib_builtin_arm_io_stat(name, args)
		}
		'io-size' {
			return io_stdlib_builtin_arm_io_size(name, args)
		}
		'io-modified-time' {
			return io_stdlib_builtin_arm_io_modified_time(name, args)
		}
		'io-created-time' {
			return io_stdlib_builtin_arm_io_created_time(name, args)
		}

		// ── §3.6 directory operations ───────────────────────────────
		'io-list-dir' {
			return io_stdlib_builtin_arm_io_list_dir(name, args)
		}
		'io-make-dir' {
			path := io_arg_str(args[0]) or { return none }
			os.mkdir(path) or { return io_os_err_e('make-dir', path, err) }
			return io_null()
		}
		'io-make-dirs' {
			path := io_arg_str(args[0]) or { return none }
			os.mkdir_all(path) or { return io_os_err_e('make-dirs', path, err) }
			return io_null()
		}
		'io-remove' {
			path := io_arg_str(args[0]) or { return none }
			os.rm(path) or { return io_os_err_e('remove', path, err) }
			return io_null()
		}
		'io-remove-dir' {
			path := io_arg_str(args[0]) or { return none }
			os.rmdir(path) or { return io_os_err_e('remove-dir', path, err) }
			return io_null()
		}
		'io-remove-tree' {
			return io_stdlib_builtin_arm_io_remove_tree(name, args)
		}
		'io-rename' {
			return io_stdlib_builtin_arm_io_rename(name, args)
		}
		'io-copy' {
			return io_stdlib_builtin_arm_io_copy(name, args)
		}
		'io-copy-tree' {
			return io_stdlib_builtin_arm_io_copy_tree(name, args)
		}
		'io-symlink' {
			return io_stdlib_builtin_arm_io_symlink(name, args)
		}
		'io-readlink' {
			path := io_arg_str(args[0]) or { return none }
			real := os.real_path(path)
			return io_str(real)
		}

		// ── §3.7 globbing ───────────────────────────────────────────
		'io-glob' {
			return io_stdlib_builtin_arm_io_glob(name, args)
		}
		'io-glob-iter' {
			return io_stdlib_builtin_arm_io_glob_iter(name, args)
		}
		'io-walk' {
			return io_stdlib_builtin_arm_io_walk(name, args)
		}

		// ── §3.8 tempfile ───────────────────────────────────────────
		'io-temp-file' {
			return io_stdlib_builtin_arm_io_temp_file(name, args)
		}
		'io-temp-dir' {
			return io_stdlib_builtin_arm_io_temp_dir(name, args)
		}
		'io-system-temp-dir' {
			return io_str(io_temp_root())
		}

		// ── §3.9 file locking ───────────────────────────────────────
		'io-lock' {
			return io_stdlib_builtin_arm_io_lock(name, args)
		}
		'io-unlock' {
			return io_stdlib_builtin_arm_io_unlock(name, args)
		}
		else {
			return none
		}
	}
}

// io-read-file: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_file(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if !os.exists(path) {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: read-file ${path}')
	}
	content := io_read_whole(path) or { return io_os_err_e('read-file', path, err) }
	// the string's own bytes, not a clone of the file (cx-core-code#139:
	// `content.bytes()` copied every file read once more, +3.9 MB RSS per
	// 1 MB read; a view costs nothing)
	if !utf8_validate(unsafe { content.str.vbytes(content.len) }) {
		return mk_err('cx-err:CXER3400', 'E_IO_ENCODING_INVALID: read-file ${path}: invalid UTF-8')
	}
	return io_str(content)
}

// io-read-file-bytes: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_file_bytes(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	// cx-core-code#140: the octets go from the file into their image
	// chunk by chunk — the image plus one 64 KB chunk is the whole peak.
	img := bytes_image_of_file(path) or {
		return io_os_err_e('read-file-bytes', path, err)
	}
	return bytes_node_of_image(img)
}

// io-read-file-lines: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_file_lines(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	content := io_read_whole(path) or {
		return io_os_err_e('read-file-lines', path, err)
	}
	lines := content.split_into_lines()
	mut out := []cx.Node{cap: lines.len}
	for l in lines {
		out << io_str(l)
	}
	return io_seq(out)
}

// io-write-file: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_write_file(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	content := io_arg_str(args[1]) or { return none }
	os.write_file(path, content) or { return io_os_err_e('write-file', path, err) }
	return io_null()
}

// io-edit-file: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_edit_file(name string, args []cx.Node) ?cx.Node {
	// Surgical file edit (#93): read → replace-exactly → write. `from`
	// MUST occur exactly once (else CXER2903, no write) — the in-CX
	// equivalent of the harness Edit tool, so you don't drop to sed/awk.
	// Needs BOTH read and write caps (gated here, not via the static
	// lists, since it is the one primitive spanning both).
	if d := cap_guard('read', 'edit-file') {
		return d
	}
	if d := cap_guard('write', 'edit-file') {
		return d
	}
	path := io_arg_str(args[0]) or { return none }
	// It charges BOTH capabilities, so its one path is judged against
	// BOTH root sets (RULED: 1061-a (4)) — a file inside the read
	// roots but outside the write roots cannot be edited in place.
	if d := caps_path_guard('read', path) {
		return d
	}
	if d := caps_path_guard('write', path) {
		return d
	}
	from := io_arg_str(args[1]) or { return none }
	to := io_arg_str(args[2]) or { return none }
	if !os.exists(path) {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: edit-file ${path}')
	}
	content := os.read_file(path) or { return io_os_err_e('edit-file', path, err) }
	if !utf8_validate(unsafe { content.str.vbytes(content.len) }) { // cx-core-code#139: no clone
		return mk_err('cx-err:CXER3400', 'E_IO_ENCODING_INVALID: edit-file ${path}: invalid UTF-8')
	}
	if from == '' {
		return mk_err('cx-err:CXER2903', 'E_STRINGS_REPLACE_NOT_UNIQUE: edit-file requires a non-empty "from"')
	}
	cnt := rune_find_all(content, from).len
	if cnt != 1 {
		return mk_err('cx-err:CXER2903', 'E_STRINGS_REPLACE_NOT_UNIQUE: edit-file "from" must occur exactly once in ${path}, found ${cnt}')
	}
	edited := str_replace_n(content, from, to, 1)
	os.write_file(path, edited) or { return io_os_err_e('edit-file', path, err) }
	return io_null()
}

// io-update-file (content form, local path): replace a file that EXISTS, with
// if-version only while it is still at that version (io.md "Addresses";
// cx-private#2125). Charges read AND write and judges its one path under
// BOTH root sets, as edit-file does.
@[noinline]
fn io_stdlib_builtin_arm_io_update_file(name string, args []cx.Node) ?cx.Node {
	if d := cap_guard('read', 'update-file') {
		return d
	}
	if d := cap_guard('write', 'update-file') {
		return d
	}
	path := io_arg_str(args[0]) or { return none }
	if d := caps_path_guard('read', path) {
		return d
	}
	if d := caps_path_guard('write', path) {
		return d
	}
	return io_update_local(path, args)
}

// io-write-file-bytes: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_write_file_bytes(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if p := args[1].bytes_parts() {
		// a value held as its parts is written where they lie
		// (https://github.com/cx-home/cx-private/issues/2119 M1)
		mut f := os.create(path) or { return io_os_err_e('write-file-bytes', path, err) }
		bytes_file_write_parts(mut f, p.parts) or {
			f.close()
			return io_os_err_e('write-file-bytes', path, err)
		}
		f.close()
		return io_null()
	}
	if o := args[1].bytes_octets() {
		// a value held as its octets is written where they are
		mut f := os.create(path) or { return io_os_err_e('write-file-bytes', path, err) }
		f.write(unsafe { o.str.vbytes(o.len) }) or {
			f.close()
			return io_os_err_e('write-file-bytes', path, err)
		}
		f.close()
		return io_null()
	}
	if img := bytes_value_image(args[1]) {
		// a bytes value written from its image a chunk at a time
		// (bytes_write_image, cx-examples#249)
		mut f := os.create(path) or { return io_os_err_e('write-file-bytes', path, err) }
		bytes_write_image(mut f, img) or {
			f.close()
			return io_os_err_e('write-file-bytes', path, err)
		}
		f.close()
		return io_null()
	}
	b := io_arg_bytes(args[1]) or { return none }
	mut f := os.create(path) or { return io_os_err_e('write-file-bytes', path, err) }
	f.write(b) or {
		f.close()
		return io_os_err_e('write-file-bytes', path, err)
	}
	f.close()
	return io_null()
}

// io-write-file-lines: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_write_file_lines(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	lines := io_seq_strings(args[1]) or { return none }
	os.write_file(path, lines.join('\n')) or {
		return io_os_err_e('write-file-lines', path, err)
	}
	return io_null()
}

// io-append-file: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_append_file(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	content := io_arg_str(args[1]) or { return none }
	mut f := os.open_append(path) or { return io_os_err_e('append-file', path, err) }
	f.write_string(content) or {
		f.close()
		return io_os_err_e('append-file', path, err)
	}
	f.close()
	return io_null()
}

// io-append-file-bytes: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_append_file_bytes(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if p := args[1].bytes_parts() {
		// a value held as its parts is written where they lie
		// (https://github.com/cx-home/cx-private/issues/2119 M1); open_file, not open_append:
		// the parts go out on the file's descriptor, which open_append leaves unset
		mut f := os.open_file(path, 'a') or {
			return io_os_err_e('append-file-bytes', path, err)
		}
		bytes_file_write_parts(mut f, p.parts) or {
			f.close()
			return io_os_err_e('append-file-bytes', path, err)
		}
		f.close()
		return io_null()
	}
	if o := args[1].bytes_octets() {
		// a value held as its octets is written where they are
		mut f := os.open_append(path) or {
			return io_os_err_e('append-file-bytes', path, err)
		}
		f.write(unsafe { o.str.vbytes(o.len) }) or {
			f.close()
			return io_os_err_e('append-file-bytes', path, err)
		}
		f.close()
		return io_null()
	}
	if img := bytes_value_image(args[1]) {
		// a bytes value written from its image a chunk at a time
		// (bytes_write_image, cx-examples#249)
		mut f := os.open_append(path) or {
			return io_os_err_e('append-file-bytes', path, err)
		}
		bytes_write_image(mut f, img) or {
			f.close()
			return io_os_err_e('append-file-bytes', path, err)
		}
		f.close()
		return io_null()
	}
	b := io_arg_bytes(args[1]) or { return none }
	mut f := os.open_append(path) or {
		return io_os_err_e('append-file-bytes', path, err)
	}
	f.write(b) or {
		f.close()
		return io_os_err_e('append-file-bytes', path, err)
	}
	f.close()
	return io_null()
}

// io-open-with-opts: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_open_with_opts(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	opts := io_opts(args[1])
	mode := io_opt_str(opts, 'mode', 'r')
	want_atomic := io_opt_bool(opts, 'atomic', false)
	if want_atomic {
		// §4.2 / §3.2: with atomic=true, raise CXER3410 when the
		// platform/filesystem cannot guarantee an atomic replace.
		// best-effort policy keeps atomic=false silent.
		return mk_err('cx-err:CXER3410', 'E_IO_ATOMIC_UNSUPPORTED: atomic open ${path}')
	}
	return io_open_impl(path, mode)
}

// io-close: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_close(name string, args []cx.Node) ?cx.Node {
	// §7: no capability. Idempotent — double close is well-defined
	// and never raises CXER3409.
	id := io_handle_of(args[0]) or { return io_null() }
	io_close_id(id)
	return io_null()
}

// io-read-bytes: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_bytes(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	n := io_arg_int(args[1]) or { return none }
	if n > 0 && n < i64(max_int / 2 - 2) {
		return io_read_image(mut h, int(n)) or { io_os_err_e('read-bytes', h.path, err) }
	}
	mut buf := []u8{len: int(n)}
	nread := io_h_read(mut h, mut buf) or {
		return io_os_err_e('read-bytes', h.path, err)
	}
	return io_bytes(buf[..nread])
}

// io-read-line: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_line(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	line, _ := io_read_line(mut h)
	mut s := line.bytestr()
	if s.ends_with('\r') {
		s = s[..s.len - 1]
	}
	return io_str(s)
}

// io-read-all: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_all(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	if h.child_fd >= 0 || h.is_std {
		return io_str(io_drain_stream(mut h).bytestr())
	}
	content := os.read_file(h.path) or { return io_os_err_e('read-all', h.path, err) }
	return io_str(content)
}

// io-read-all-bytes: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_read_all_bytes(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	if h.child_fd >= 0 || h.is_std {
		return io_bytes(io_drain_stream(mut h))
	}
	b := os.read_bytes(h.path) or { return io_os_err_e('read-all-bytes', h.path, err) }
	return io_bytes(b)
}

// io-write-bytes: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_write_bytes(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	if p := args[1].bytes_parts() {
		// a value held as its parts is written where they lie
		// (https://github.com/cx-home/cx-private/issues/2119 M1)
		if h.child_fd >= 0 {
			bytes_fd_write_parts(if h.child_wfd >= 0 { h.child_wfd } else { h.child_fd },
				p.parts) or { return io_os_err_e('write-bytes', h.path, err) }
			g_bytes_parts_writes++
		} else {
			bytes_file_write_parts(mut h.file, p.parts) or {
				return io_os_err_e('write-bytes', h.path, err)
			}
		}
	} else if o := args[1].bytes_octets() {
		// a value held as its octets is written where they are
		io_h_write(mut h, unsafe { o.str.vbytes(o.len) }) or {
			return io_os_err_e('write-bytes', h.path, err)
		}
	} else {
		b := io_arg_bytes(args[1]) or { return none }
		io_h_write(mut h, b) or { return io_os_err_e('write-bytes', h.path, err) }
	}
	if h.is_std && h.child_fd < 0 {
		h.file.flush()
	}
	return io_null()
}

// io-write-line: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_write_line(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	s := io_arg_str(args[1]) or { return none }
	line := s + '\n'
	io_h_write(mut h, unsafe { line.str.vbytes(line.len) }) or {
		return io_os_err_e('write-line', h.path, err)
	}
	if h.is_std && h.child_fd < 0 {
		h.file.flush()
	}
	return io_null()
}

// io-flush: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_flush(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	h.file.flush()
	return io_null()
}

// io-seek: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_seek(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	offset := io_arg_int(args[1]) or { return none }
	whence := io_arg_atom(args[2]) or { 'start' }
	seek_from := match whence {
		'current' { os.SeekMode.current }
		'end' { os.SeekMode.end }
		else { os.SeekMode.start }
	}
	// a relative seek counts from where the CALLER is, which is behind
	// the file offset by the read-ahead it has not consumed (#94)
	rel := if seek_from == os.SeekMode.current { offset - i64(io_peek_avail(h)) } else { offset }
	h.peeked = []u8{}
	h.peek_pos = 0
	h.file.seek(rel, seek_from) or { return io_os_err_e('seek', h.path, err) }
	return io_null()
}

// io-truncate: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_truncate(name string, args []cx.Node) ?cx.Node {
	// cx-core-code#188: cut the file at the caller's position (tell),
	// keeping what precedes it — POSIX ftruncate on the handle's fd
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	if h.is_std || !h.writable {
		return mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: io:truncate needs a file handle opened for writing ("w", "a" or "r+"), got ${if h.is_std { 'a standard stream' } else { 'one opened "${h.mode}"' }}')
	}
	h.file.flush()
	fpos := h.file.tell() or { return io_os_err_e('truncate', h.path, err) }
	pos := i64(fpos) - i64(io_peek_avail(h))
	$if windows {
		return mk_err('cx-err:CXER0100', 'E_IO_UNSUPPORTED: io:truncate is not available on this platform yet')
	} $else {
		if C.ftruncate(i32(h.file.fd), u64(pos)) != 0 {
			return io_os_classify('truncate', h.path, os.posix_get_error_msg(C.errno), C.errno)
		}
	}
	return io_null()
}

// io-tell: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_tell(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	pos := h.file.tell() or { return io_os_err_e('tell', h.path, err) }
	return io_int(i64(pos) - i64(io_peek_avail(h)))
}

// io-is-eof: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_is_eof(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	// A STREAM has no size and no position (#1535): `tell` on stdin
	// refuses and `file_size('<stdin>')` names a file nobody opened.
	// The only way to know is to try to read, so read one byte and put
	// it back — `io_h_read` serves the pushback before the fd, so the
	// next reader sees the stream it would have seen.
	if h.child_fd >= 0 || h.is_std {
		return io_bool(!io_stream_has_more(mut h))
	}
	// A read-ahead handle answers from its own state (#94): unread
	// bytes in hand are not the end, and with none in hand one chunk
	// read says — a read(2) the next read-line would make anyway, where
	// the position-vs-size answer cost a stat(2) on every call.
	if io_read_ahead_ok(h) {
		if io_peek_avail(h) > 0 {
			return io_bool(false)
		}
		mut chunk := io_ra_chunk(mut h)
		n := h.file.read(mut chunk) or { 0 }
		if n <= 0 {
			return io_bool(true)
		}
		h.peeked = chunk[..n]
		h.peek_pos = 0
		return io_bool(false)
	}
	pos := h.file.tell() or { return io_os_err_e('is-eof', h.path, err) }
	sz := os.file_size(h.path)
	return io_bool(u64(pos) >= sz)
}

// io-line-iter: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_line_iter(name string, args []cx.Node) ?cx.Node {
	// cx-core-code#102 (io.md §3.4): a lazy iterator over the handle's
	// lines — an iter_host_pull source (cx-core-data#66) whose pull reads
	// ONE line off the handle where it stands (io_line_pull), so lines a
	// read-line already took are not read again, a file of any size walks
	// holding the line in hand ([?for] / [?reduce] / [$count] read it as
	// its single reader, trimming what they passed), and the handle closes
	// at EOF. Single-use: a second walk is CXER0105. It replaced an arm
	// that read the whole file again by its path into a sequence.
	_, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: .iter_host_pull
		source_args: [cx.mk_string(host_pull_io_line), args[0],
			cx.mk_int(i64(io_handle_of(args[0]) or { -1 }))]
		trim:        true
		single_use:  true
	})
}

// io-stat: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_stat(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if !os.exists(path) {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: stat ${path}')
	}
	return io_stat_element(path)
}

// io-size: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_size(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if !os.exists(path) {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: size ${path}')
	}
	return io_int(i64(os.file_size(path)))
}

// io-modified-time: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_modified_time(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if !os.exists(path) {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: modified-time ${path}')
	}
	mtime := os.file_last_mod_unix(path)
	return io_datetime(io_unix_to_iso(mtime))
}

// io-created-time: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_created_time(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if !os.exists(path) {
		return mk_err('cx-err:CXER3401', 'E_IO_NOT_FOUND: created-time ${path}')
	}
	// V's os exposes last-modified portably; creation time is not
	// portable, so we surface the modified time as the available
	// timestamp behind the guard.
	mtime := os.file_last_mod_unix(path)
	return io_datetime(io_unix_to_iso(mtime))
}

// io-list-dir: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_list_dir(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	if !os.is_dir(path) {
		return mk_err('cx-err:CXER3404', 'E_IO_NOT_A_DIRECTORY: list-dir ${path}')
	}
	entries := os.ls(path) or { return io_os_err_e('list-dir', path, err) }
	mut out := []cx.Node{cap: entries.len}
	for e in entries {
		out << io_str(e)
	}
	return io_seq(out)
}

// io-remove-tree: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_remove_tree(name string, args []cx.Node) ?cx.Node {
	path := io_arg_str(args[0]) or { return none }
	// §4.6 root guard — resolve, then refuse a filesystem/drive root
	// BEFORE deleting anything.
	resolved := os.real_path(path)
	if io_is_fs_root(resolved) || io_is_fs_root(path) {
		return mk_err('cx-err:CXER3411', 'E_IO_REFUSED_ROOT_DELETE: remove-tree ${path} resolved to ${resolved}')
	}
	os.rmdir_all(path) or { return io_os_err_e('remove-tree', path, err) }
	return io_null()
}

// io-rename: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_rename(name string, args []cx.Node) ?cx.Node {
	from := io_arg_str(args[0]) or { return none }
	to := io_arg_str(args[1]) or { return none }
	os.mv(from, to) or { return io_os_err_e('rename', from, err) }
	return io_null()
}

// io-copy: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_copy(name string, args []cx.Node) ?cx.Node {
	from := io_arg_str(args[0]) or { return none }
	to := io_arg_str(args[1]) or { return none }
	os.cp(from, to) or { return io_os_err_e('copy', from, err) }
	return io_null()
}

// io-copy-tree: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_copy_tree(name string, args []cx.Node) ?cx.Node {
	from := io_arg_str(args[0]) or { return none }
	to := io_arg_str(args[1]) or { return none }
	// every entry it reads and writes, not only the two spelled roots
	if cap, bad := io_copy_tree_denial(from, to) {
		return cap_path_deny(cap, bad)
	}
	os.cp_all(from, to, true) or { return io_os_err_e('copy-tree', from, err) }
	return io_null()
}

// io-symlink: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_symlink(name string, args []cx.Node) ?cx.Node {
	target := io_arg_str(args[0]) or { return none }
	link := io_arg_str(args[1]) or { return none }
	os.symlink(target, link) or { return io_os_err_e('symlink', link, err) }
	return io_null()
}

// io-glob: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_glob(name string, args []cx.Node) ?cx.Node {
	pattern := io_arg_str(args[0]) or { return none }
	matches := io_glob(pattern)
	mut out := []cx.Node{cap: matches.len}
	for m in matches {
		// each match is a path the caller did not spell: judged as
		// one (a planted link out expands to entries outside)
		if d := caps_path_guard('read', m) {
			return d
		}
		out << io_str(m)
	}
	return io_seq(out)
}

// io-glob-iter: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_glob_iter(name string, args []cx.Node) ?cx.Node {
	pattern := io_arg_str(args[0]) or { return none }
	matches := io_glob(pattern)
	mut out := []cx.Node{cap: matches.len}
	for m in matches {
		// each match is a path the caller did not spell: judged as
		// one (a planted link out expands to entries outside)
		if d := caps_path_guard('read', m) {
			return d
		}
		out << io_str(m)
	}
	return io_seq(out)
}

// io-walk: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_walk(name string, args []cx.Node) ?cx.Node {
	root := io_arg_str(args[0]) or { return none }
	// every entry the walk would yield or descend into, through any
	// link it follows, is judged before anything is yielded
	if bad := io_tree_denial('read', root) {
		return cap_path_deny('read', bad)
	}
	// cx-core-code#146: follow-links (default true) descends into a symlinked
	// directory; false yields the link and stops there, as `find` does. Either
	// way every directory is entered at most once per walk (the owner's ruling
	// (a), 2026-10-17): `seen` holds the (device, inode) of every directory the
	// walk has entered, the root counted, so a link cycle ends at the entry that
	// closes it, and a tree reached through two links is walked once, under
	// whichever path arrives first; the other link is yielded, not descended.
	follow := if args.len > 1 { io_arg_bool_def(args[1], true) } else { true }
	mut seen := map[string]bool{}
	if st := os.stat(root) {
		seen['${st.dev}:${st.inode}'] = true
	}
	mut out := []cx.Node{}
	io_walk_collect(root, 0, follow, mut seen, mut out)
	return io_seq(out)
}

// io-temp-file: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_temp_file(name string, args []cx.Node) ?cx.Node {
	prefix := io_arg_str(args[0]) or { return none }
	suffix := io_arg_str(args[1]) or { '' }
	dir := io_temp_root()
	path := os.join_path(dir, '${prefix}${io_temp_token()}${suffix}')
	// TMPW-1: the created path against the granted write roots.
	if d := caps_path_guard('write', path) {
		return d
	}
	res := io_open_impl(path, 'w+')
	if hid := io_handle_of(res) {
		if mut th := io_lookup(hid) {
			th.delete_on_close = true
		}
	}
	return res
}

// io-temp-dir: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_temp_dir(name string, args []cx.Node) ?cx.Node {
	prefix := io_arg_str(args[0]) or { return none }
	base := io_temp_root()
	// The contract is a FRESH, EMPTY directory every call. The token
	// alone is only process-unique: pids recycle and nothing cleans
	// the system temp dir, so a later generation could land on a
	// leftover directory and inherit its contents. mkdir (unlike
	// mkdir_all) fails when the name is taken, so retrying with a
	// fresh token is collision-proof by construction — no randomness
	// in the visible name shape needed.
	mut path := ''
	for _ in 0 .. io_temp_attempts {
		cand := os.join_path(base, '${prefix}${io_temp_token()}')
		// TMPW-1: the created path against the granted write roots.
		if d := caps_path_guard('write', cand) {
			return d
		}
		if os.exists(cand) {
			continue
		}
		os.mkdir(cand) or {
			if os.exists(cand) {
				// Lost to a leftover (or a concurrent creator):
				// the name is taken, so draw the next token.
				continue
			}
			return io_os_err_e('temp-dir', cand, err)
		}
		path = cand
		break
	}
	if path == '' {
		return io_os_classify('temp-dir', os.join_path(base, prefix),
			'no free name after ${io_temp_attempts} attempts', C.EEXIST)
	}
	return io_str(path)
}

// io-lock: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_lock(name string, args []cx.Node) ?cx.Node {
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	// §3.9: `:shared` (many readers) or `:exclusive` (one writer),
	// advisory on POSIX — flock(2) on the handle's descriptor, which
	// waits for a conflicting holder exactly as flock does (#1711: this
	// arm returned the handle and took no lock, so two processes both
	// "held" one exclusive lock). The kernel releases a dead holder's
	// lock with its descriptor.
	kind := (io_arg_str(args[1]) or { '' }).trim_left(':')
	op := match kind {
		'shared' { io_lock_sh }
		'exclusive' { io_lock_ex }
		else { -1 }
	}
	if op < 0 {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: lock expects :shared or :exclusive, got `${kind}` (io.md §3.9)')
	}
	if e := io_flock(h, op, 'lock') {
		return e
	}
	id := io_handle_of(args[0]) or { return errn }
	return io_handle_element(id, h)
}

// io-unlock: an arm of io_stdlib_builtin, out of its line (cx-core-code#268: a built program keeps only the arms it calls resident).
@[noinline]
fn io_stdlib_builtin_arm_io_unlock(name string, args []cx.Node) ?cx.Node {
	h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	if e := io_flock(h, io_lock_un, 'unlock') {
		return e
	}
	return io_null()
}

// io_glob answers §3.7's `glob` / `glob-iter`: the paths under the pattern's
// root (`/` for an absolute pattern, `.` otherwise) whose segments match it,
// sorted. The WALK is the one V's os.glob takes, kept step for step so every
// caller's shape stays put: the pattern is followed one `/`-segment at a
// time, a lone `*` segment short of the last descends into every
// subdirectory, `**` walks every file below the directory (and the segment
// after it matches their names), and a directory matched by the final
// segment answers with a trailing separator. The MATCH is path.md §3.6's
// single-segment matcher (`match_one_seg`: `*` zero or more characters
// within the segment, `?` exactly one, `[...]` a class), which io's `glob`
// uses (path.md §3.6: "`io/glob` … uses this primitive"). os.glob's own
// test split a segment at its first and last `*` and compared the two ends
// only, so two wildcards around a literal (`*registry*.v`) matched nothing,
// and `?` / `[...]` were literal text (#1655).
fn io_glob(pattern string) []string {
	sep := os.path_separator
	mut matches := []string{}
	steps := pattern.split(sep)
	cwd := if pattern.starts_with(sep) { sep } else { '.' }
	mut subdirs := [cwd]
	for i := 0; i < steps.len; i++ {
		step := steps[i]
		step2 := if i + 1 == steps.len { step } else { steps[i + 1] }
		if step == '' {
			continue
		}
		if os.is_dir('${cwd}${sep}${step}') {
			dd := if cwd == '/' {
				step
			} else if cwd == '.' || cwd == '' {
				step
			} else if step == '.' || step == '/' {
				cwd
			} else {
				'${cwd}/${step}'
			}
			if i + 1 != steps.len {
				if dd !in subdirs {
					subdirs << dd
				}
			}
		}
		mut subs := []string{}
		for sd in subdirs {
			d := if cwd == '/' {
				sd
			} else if cwd == '.' || cwd == '' {
				sd
			} else if sd == '.' || sd == '/' {
				cwd
			} else {
				'${cwd}/${sd}'
			}
			subs << io_glob_step(d.replace('//', '/'), step, step2, mut matches)
		}
		subdirs = subs.clone()
	}
	matches.sort()
	return matches
}

// io_glob_step matches one pattern segment against the entries of `dir`,
// appending the matched files (and, at the final segment, the matched
// directories with a trailing separator) to `matches`; it returns the
// matched directories for the next segment to descend into.
fn io_glob_step(dir string, pattern string, next_pattern string, mut matches []string) []string {
	sep := os.path_separator
	mut subdirs := []string{}
	if os.is_file(dir) {
		return subdirs
	}
	mut files := os.ls(dir) or { return subdirs }
	mut pat := pattern
	if pat == '*' && next_pattern != pattern && next_pattern != '' {
		for file in files {
			if os.is_dir('${dir}/${file}') {
				subdirs << '${dir}/${file}'
			}
		}
		return subdirs
	}
	if pat == '**' {
		files = os.walk_ext(dir, '')
		pat = next_pattern
	}
	for file in files {
		mut fpath := file
		f := if file.contains(sep) {
			pathwalk := file.split(sep)
			pathwalk[pathwalk.len - 1]
		} else {
			fpath = if dir == '.' { file } else { '${dir}/${file}' }
			file
		}
		if f in ['.', '..'] || f == '' {
			continue
		}
		if match_one_seg(pat, f) {
			if os.is_dir(fpath) {
				subdirs << fpath
				if next_pattern == pattern && next_pattern != '' {
					matches << '${fpath}${sep}'
				}
			} else {
				matches << fpath
			}
		}
	}
	return subdirs
}

// io_walk_collect recursively appends [dir-entry …] elements (§3.7).
fn io_walk_collect(dir string, depth int, follow bool, mut seen map[string]bool, mut out []cx.Node) {
	entries := os.ls(dir) or { return }
	for e in entries {
		full := os.join_path(dir, e)
		is_dir := os.is_dir(full)
		out << cx.mk_element(cx.Element{
			name:  'dir-entry'
			attrs: [
				cx.Attribute{
					name:  'path'
					value: cx.sv_of(full)
				},
				cx.Attribute{
					name:  'is-file'
					value: cx.sv_of(os.is_file(full))
				},
				cx.Attribute{
					name:  'is-directory'
					value: cx.sv_of(is_dir)
				},
				cx.Attribute{
					name:  'depth'
					value: cx.sv_of(i64(depth))
				},
			]
		})
		if is_dir {
			if !follow && os.is_link(full) {
				continue
			}
			st := os.stat(full) or { continue }
			key := '${st.dev}:${st.inode}'
			if key in seen {
				continue
			}
			seen[key] = true
			io_walk_collect(full, depth + 1, follow, mut seen, mut out)
		}
	}
}

// io_temp_token returns a process-unique suffix token for temp names,
// drawn from a monotonic counter. Uniqueness holds WITHIN a process only
// — pids recycle across generations, so callers that create a directory
// must retry on a taken name (see 'io-temp-dir'). 'io-temp-file' opens
// through os.create, which truncates, so a reused name never hands back
// a prior generation's contents.
__global g_io_temp_counter int

// io_temp_attempts bounds the fresh-name search so a pathological temp
// dir cannot spin forever; the counter advances every attempt, so the
// bound is only ever reached when the whole run of names is taken.
const io_temp_attempts = 128

fn io_temp_token() string {
	g_io_temp_counter++
	return '${os.getpid()}-${g_io_temp_counter}'
}

// io_temp_root is the directory the §3.8 temp surface works in (RULED: TMPD-1,
// #1649): `TMPDIR` when it is set and non-empty, used AS GIVEN — no realpath,
// no trailing-separator trim, a relative value stays relative to the cwd —
// else the OS temp path. The cx-side read comes first because V's
// os.temp_dir() answers `/tmp` on macOS whatever TMPDIR says, so a runner that
// isolates a step's scratch by TMPDIR could not contain a CX program.
fn io_temp_root() string {
	t := os.getenv('TMPDIR')
	if t != '' {
		return t
	}
	return os.temp_dir()
}

// io_unix_to_iso renders a Unix timestamp as an ISO-8601 UTC string for
// the datetime-typed return of modified-time / created-time (§3.5).
fn io_unix_to_iso(unix_secs i64) string {
	t := vtime.unix(unix_secs).as_utc()
	return '${t.year:04d}-${t.month:02d}-${t.day:02d}T${t.hour:02d}:${t.minute:02d}:${t.second:02d}Z'
}

// ── §3.9 advisory locking (#1711) ────────────────────────────────────

#include <sys/file.h>

fn C.flock(fd int, operation int) int

const io_lock_sh = 1 // LOCK_SH
const io_lock_ex = 2 // LOCK_EX
const io_lock_un = 8 // LOCK_UN

// io_flock takes, or releases, the advisory lock on the handle's descriptor
// (io.md §3.9: "Advisory on POSIX (`flock`)"). It waits for a conflicting
// holder, as flock(2) does without LOCK_NB, and retries an interrupted wait.
// Answers the refusal value, or none on success.
fn io_flock(h &IoHandle, op int, verb string) ?cx.Node {
	for {
		if C.flock(h.file.fd, op) == 0 {
			return none
		}
		if C.errno == C.EINTR {
			continue
		}
		return io_os_classify(verb, h.path, os.posix_get_error_msg(C.errno), C.errno)
	}
	return none
}

// io_line_block serves a fused line join's next block off handle HID
// (https://github.com/cx-home/cx-private/issues/2121, the native gen_ljoin):
// CONSUME bytes the join pulled are taken off the read-ahead first, then the
// read-ahead is topped up from the stream into BUF (the join's own block, grown
// for a line longer than it) until it holds at least WANT bytes or the stream's
// end. Answers the address of the unread bytes, how many of them are whole lines
// (every one of them at the end) and whether the stream ended. Every byte the
// join does not pull stays the handle's read-ahead (peeked), so a reader after
// the join reads where the walker's line pulls (io_line_pull) would have left
// the handle. Only a read-only file handle (io_read_ahead_ok) is served.
fn io_line_block(hid int, consume i64, want int, mut buf []u8, lazy bool) ?(voidptr, i64, bool) {
	mut h := io_lookup(hid) or { return none }
	if !h.is_open || !io_read_ahead_ok(h) {
		return none
	}
	if consume > 0 {
		if consume > i64(io_peek_avail(h)) {
			return none
		}
		io_peek_consume(mut h, int(consume))
	}
	if want <= 0 {
		return none
	}
	mut eof := false
	mut need := want
	for {
		avail := io_peek_avail(h)
		if eof {
			if avail == 0 {
				return unsafe { nil }, i64(0), true
			}
			return voidptr(unsafe { &h.peeked[h.peek_pos] }), i64(avail), true
		}
		if avail >= need {
			mut i := h.peeked.len - 1
			for i >= h.peek_pos && h.peeked[i] != `\n` {
				i--
			}
			if i >= h.peek_pos {
				return voidptr(unsafe { &h.peeked[h.peek_pos] }), i64(i + 1 - h.peek_pos), false
			}
			// one line longer than the block: read on until its newline
			need = avail + want
		}
		if buf.len < need + io_read_ahead_chunk {
			// LAZY (cx-private#2121 P4): uninitialized, as the join's first block
			mut nb := native_lblk_buf(need + io_read_ahead_chunk, lazy)
			if avail > 0 {
				unsafe { vmemcpy(&nb[0], &h.peeked[h.peek_pos], avail) }
			}
			unsafe {
				buf = nb
			}
		} else if avail > 0 {
			unsafe { vmemmove(&buf[0], &h.peeked[h.peek_pos], avail) }
		}
		mut fill := avail
		for fill < need {
			mut room := unsafe { buf[fill..] }
			n := h.file.read(mut room) or { 0 }
			if n <= 0 {
				eof = true
				break
			}
			fill += n
		}
		h.peeked = unsafe { buf[..fill] }
		h.peek_pos = 0
	}
	return none
}

// io_line_block_rem answers the bytes handle HID holds from where its reader
// stands to the end of its file — its read-ahead and the file past the stream's
// position — or -1 when that is not known (no regular file under it): a fused
// line join (gen_ljoin) sizes its answer by it
fn io_line_block_rem(hid int) i64 {
	h := io_lookup(hid) or { return -1 }
	if !h.is_open || !io_read_ahead_ok(h) {
		return -1
	}
	fs := i64(os.file_size(h.path))
	pos := h.file.tell() or { return -1 }
	r := fs - i64(pos) + i64(io_peek_avail(h))
	if fs <= 0 || r < i64(io_peek_avail(h)) {
		return -1
	}
	return r
}

// io_line_block_ok answers whether handle HID is one io_line_block serves:
// open, a read-only file handle (io_read_ahead_ok)
fn io_line_block_ok(hid int) bool {
	h := io_lookup(hid) or { return false }
	return h.is_open && io_read_ahead_ok(h)
}

// io_line_block_take takes the N bytes a fused line join pulled off handle
// HID's read-ahead (its last call: the loop stopped)
fn io_line_block_take(hid int, n i64) bool {
	mut h := io_lookup(hid) or { return false }
	if !h.is_open || n < 0 || n > i64(io_peek_avail(h)) {
		return false
	}
	if n > 0 {
		io_peek_consume(mut h, int(n))
	}
	return true
}

// io_line_block_end closes handle HID when the fused line join (gen_ljoin)
// read it to its end, as io_line_pull closes it at its end
fn io_line_block_end(hid int) {
	io_close_id(hid)
}
