@[has_globals]
module arrow

import dl
import os
import sync

// arrow_files_lazy_d_cx_arrow_lazy.v — cx-private#2022: the Arrow file module's C++ shim loaded on
// its first file operation. Under `-d cx_arrow_lazy` nothing of Arrow links into the binary
// (arrow_files_d_cx_arrow_files.v): the shim is a shared library, libcx_arrow_shim, linked to
// libarrow and libparquet, and its four entry points are found here once, under every thread, the
// first time a Parquet or Arrow IPC file is read or written. A binary whose program never touches
// such a file never loads Arrow — in cx-columnar, about 5 MB of a hello world's peak RSS.
//
// The shim is found at $CX_ARROW_SHIM, else beside the executable (an install), else in its
// target/ (a dev build), else ../lib, else by the loader's own search — the order `cx table`
// finds libcx_arrow in (cmd/table_arrow.v). A shim that does not load, or lacks an entry point,
// answers the reason as each file operation's error.

type ShimWriteFn = fn (voidptr, &char, &&char) int

type ShimReadFn = fn (&char, voidptr, &&char) int

type ShimCountFn = fn () i64

struct ArrowShim {
	pq_write  ShimWriteFn = unsafe { nil }
	pq_read   ShimReadFn  = unsafe { nil }
	ipc_write ShimWriteFn = unsafe { nil }
	ipc_read  ShimReadFn  = unsafe { nil }
	// cx-platform-store#26: the file writers' write count and buffer size; nil in a shim built
	// before them (it still loads: the four entry points above are the ones a file needs)
	file_writes       ShimCountFn = unsafe { nil }
	file_buffer_bytes ShimCountFn = unsafe { nil }
}

__global arrow_shim_once = sync.new_once()
__global arrow_shim_lib = &ArrowShim(unsafe { nil })
__global arrow_shim_error = ''

fn arrow_shim_path() string {
	name := 'libcx_arrow_shim' + dl.dl_ext
	if p := os.getenv_opt('CX_ARROW_SHIM') {
		return p
	}
	exe_dir := os.dir(os.executable())
	for cand in [os.join_path(exe_dir, name), os.join_path(exe_dir, 'target', name),
		os.join_path(exe_dir, '..', 'lib', name)] {
		if os.exists(cand) {
			return cand
		}
	}
	return name
}

fn arrow_shim_load() {
	path := arrow_shim_path()
	h := dl.open_opt(path, dl.rtld_now) or {
		arrow_shim_error = 'cannot load the Arrow file shim ${path} (set CX_ARROW_SHIM, or build libcx_arrow_shim beside cx): ${err}'
		return
	}
	mut syms := []voidptr{}
	for name in ['cx_pq_write_stream', 'cx_pq_read_stream', 'cx_ipc_write_stream',
		'cx_ipc_read_stream'] {
		s := dl.sym_opt(h, name) or {
			arrow_shim_error = 'the Arrow file shim ${path} has no ${name}: ${err}'
			return
		}
		syms << s
	}
	fw := dl.sym_opt(h, 'cx_arrow_file_writes') or { unsafe { nil } }
	fb := dl.sym_opt(h, 'cx_arrow_file_buffer_bytes') or { unsafe { nil } }
	arrow_shim_lib = &ArrowShim{
		pq_write:          unsafe { ShimWriteFn(syms[0]) }
		pq_read:           unsafe { ShimReadFn(syms[1]) }
		ipc_write:         unsafe { ShimWriteFn(syms[2]) }
		ipc_read:          unsafe { ShimReadFn(syms[3]) }
		file_writes:       unsafe { ShimCountFn(fw) }
		file_buffer_bytes: unsafe { ShimCountFn(fb) }
	}
}

// arrow_shim_count answers the loaded shim's file write count (or, `size`, its file buffer's
// bytes); -1 before the shim is loaded — it never loads it — or from a shim without the count.
fn arrow_shim_count(size bool) i64 {
	if isnil(arrow_shim_lib) {
		return -1
	}
	f := if size { arrow_shim_lib.file_buffer_bytes } else { arrow_shim_lib.file_writes }
	if isnil(f) {
		return -1
	}
	return f()
}

// arrow_shim answers the shim, loading it on the first call, or why it cannot be loaded.
fn arrow_shim() !&ArrowShim {
	arrow_shim_once.do(arrow_shim_load)
	if isnil(arrow_shim_lib) {
		return error(arrow_shim_error)
	}
	return arrow_shim_lib
}

// arrow_shim_loaded answers whether the shim has been loaded (a test reads it).
pub fn arrow_shim_loaded() bool {
	return !isnil(arrow_shim_lib)
}
