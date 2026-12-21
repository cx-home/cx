module code

import cx
import os

// https://github.com/cx-home/cx-private/issues/2052 (fasta and reverse-complement write their output
// a line or a chunk at a time): io:write-string hands the string's own bytes to the file. Before,
// it copied each string into a fresh byte array (s.bytes()) on every call — a write of N bytes
// allocated N bytes the collector then swept: 254 MB of garbage for fasta 25,000,000.

fn testsuite_begin() {
	caps_set_all()
}

fn iws_handle(name string) (cx.Node, string) {
	dir := os.join_path(os.temp_dir(), 'cx-io-write-string-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, name)
	h := io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string('w')]) or { panic('io-open answered nothing') }
	return h, path
}

// the bar: 32 writes of a 1 MiB string allocate far less than the 32 MiB they write, and run no collection
fn test_write_string_does_not_copy_the_string() {
	h, path := iws_handle('mib.txt')
	s := 'ACGT'.repeat(256 * 1024)
	arg := cx.mk_string(s)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. 32 {
		io_stdlib_builtin('io-write-string', [h, arg]) or { panic('io-write-string answered nothing') }
	}
	after := gc_heap_usage().bytes_since_gc
	io_stdlib_builtin('io-close', [h]) or {}
	assert os.file_size(path) == u64(32 * s.len), 'the file holds ${os.file_size(path)} bytes'
	// a copy a write is 32 MiB: enough to run collections, which reset bytes_since_gc
	assert gc_cycles() == c0, '32 writes of 1 MiB allocated enough to run ${gc_cycles() - c0} collection(s)'
	assert after - before < 1024 * 1024, '32 writes of 1 MiB allocated ${after - before} bytes'
}

// write-line writes the line and its newline, the same bytes as before
fn test_write_line_writes_the_line_and_a_newline() {
	h, path := iws_handle('lines.txt')
	io_stdlib_builtin('io-write-line', [h, cx.mk_string('>ONE')]) or { panic('io-write-line answered nothing') }
	io_stdlib_builtin('io-write-string', [h, cx.mk_string('ACGT\n')]) or { panic('io-write-string answered nothing') }
	io_stdlib_builtin('io-close', [h]) or {}
	assert os.read_file(path) or { '' } == '>ONE\nACGT\n'
}
