module code

import cx
import os

// io_read_room_test.v — cx-home/cx-core-code#268: read-bytes of at most N octets makes a block
// of what the read can answer, not of N. reverse-complement over a 100-line file asks for
// 1 MiB three times — the file's 6 KB, then the end twice — and each read made a 1 MiB block
// to answer it: 3.2 MB allocated and a collection started in a program that holds 6 KB
// (idle RSS 4,848 KB against 4,688 KB with a 16 KiB request, box-2 arm64).

fn rr_open(path string) cx.Node {
	caps_set_all()
	h := io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string('r')]) or {
		panic('io-open answered none')
	}
	assert !is_err_node(h), 'open ${path}: ${h}'
	return h
}

fn rr_read(h cx.Node, n int) string {
	b := io_stdlib_builtin('io-read-bytes', [h, cx.mk_int(n)]) or {
		panic('io-read-bytes answered none')
	}
	return b.bytes_octets() or { panic('read-bytes answers a bytes value held as its octets: ${b}') }
}

fn test_a_read_of_a_small_file_makes_no_block_of_the_request() {
	path := os.join_path(os.temp_dir(), 'cx-read-room-${os.getpid()}.txt')
	text := 'ACGT'.repeat(1500) + '\n'
	os.write_file(path, text) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	h := rr_open(path)
	a0 := gc_total_allocated()
	first := rr_read(h, 1048576)
	second := rr_read(h, 1048576)
	third := rr_read(h, 1048576)
	used := gc_total_allocated() - a0
	println('io_read_room: three reads of at most 1 MiB over a ${text.len}-octet file allocated ${used} bytes')
	assert first == text, 'the first read answers the file: ${first.len} octets'
	assert second.len == 0 && third.len == 0, 'the end answers nothing: ${second.len}, ${third.len}'
	assert used < 65536, 'three reads of at most 1 MiB over a ${text.len}-octet file allocated ${used} bytes — a 1 MiB block a read: the block is sized by what the file can still answer'
	io_stdlib_builtin('io-close', [h]) or { panic('close') }
}

fn test_reads_under_the_file_size_answer_the_file_in_order() {
	path := os.join_path(os.temp_dir(), 'cx-read-room-b-${os.getpid()}.txt')
	mut text := ''
	for i in 0 .. 2500 {
		text += '${i}:'
	}
	os.write_file(path, text) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	h := rr_open(path)
	mut got := ''
	mut reads := 0
	for {
		part := rr_read(h, 4096)
		if part.len == 0 {
			break
		}
		assert part.len <= 4096
		got += part
		reads++
	}
	assert got == text, 'the reads answer the file: ${got.len} of ${text.len} octets'
	assert reads == (text.len + 4095) / 4096, '${reads} reads of at most 4096 over ${text.len} octets: every read but the last is whole'
	assert rr_read(h, 4096).len == 0, 'the end answers nothing, again'
	io_stdlib_builtin('io-close', [h]) or { panic('close') }
}

fn test_a_stream_reuses_the_block_a_short_read_left() {
	// a stream's size is not known: a pipe that holds 3 KiB and is closed answers them to a
	// read of at most 1 MiB, then nothing — the second read takes the block the first left
	mut fds := [2]int{}
	assert C.pipe(&fds[0]) == 0
	h := rr_open('/dev/fd/${fds[0]}')
	chunk := 'x'.repeat(3072)
	assert C.write(fds[1], chunk.str, chunk.len) == chunk.len
	C.close(fds[1])
	a0 := gc_total_allocated()
	first := rr_read(h, 1048576)
	second := rr_read(h, 1048576)
	used := gc_total_allocated() - a0
	println('io_read_room: two reads of at most 1 MiB over a 3 KiB pipe allocated ${used} bytes')
	assert first == chunk && second.len == 0, '${first.len}, ${second.len}'
	assert used < 1048576 + 65536, 'two reads of at most 1 MiB over a pipe allocated ${used} bytes: the block the first left unused is the next read\'s'
	io_stdlib_builtin('io-close', [h]) or { panic('close') }
	C.close(fds[0])
}
