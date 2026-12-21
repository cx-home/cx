module code

import os

// https://github.com/cx-home/cx-private/issues/2052 (reverse-complement's streaming port, RULING 2052-PORT):
// `read-bytes` past the end of what a handle holds answers the empty bytes — the end of a stream is
// a read of nothing (POSIX read answers 0), not a failure. Before: V's File.read answers its Eof
// error there, and read-bytes classified it as `CXER3414 E_IO_OS ... (errno 0)`, so a program that
// reads stdin a chunk at a time had no end to stop at but a caught err — and the native tier
// refuses a catching form beside an effect call (cx-private#2047), so the chunk loop never ran
// native. io.md §1: streaming operations (`open` + `read-bytes`) handle inputs of any size.

const rbe_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/bytes' as=bytes]\n"

fn testsuite_begin() {
	caps_set_all()
}

fn rbe_path(name string, content string) string {
	dir := os.join_path(os.temp_dir(), 'cx-io-read-bytes-end-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, name)
	os.write_file(path, content) or { panic(err) }
	return path
}

fn rbe_eval(prog string) string {
	return (eval_code('', rbe_libs + prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

// the bar: the read after the last byte answers zero bytes, not an err
fn test_read_bytes_past_the_end_answers_the_empty_bytes() {
	path := rbe_path('five.txt', 'ACGT\n')
	got := rbe_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [= \$a [\$io:read-bytes \$h 64]] [= \$b [\$io:read-bytes \$h 64]] [\$concat [\$bytes:length \$a] '/' [\$bytes:length \$b]]]")
	assert !got.contains('CXER3414'), 'read-bytes at the end answered an err: ${got}'
	assert got == "'5/0'", 'want 5 bytes then 0, got: ${got}'
}

// an empty file is at its end at once
fn test_read_bytes_of_an_empty_file_answers_the_empty_bytes() {
	path := rbe_path('empty.txt', '')
	got := rbe_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [\$bytes:length [\$io:read-bytes \$h 64]]]")
	assert got == '0', 'want 0, got: ${got}'
}

// a chunk loop stops at the end and reads every byte once: 10,000 bytes in chunks of 4,096
fn test_a_chunk_loop_reads_every_byte_and_stops_at_the_end() {
	path := rbe_path('ten-k.txt', 'ACGTACGTAC'.repeat(1000))
	got := rbe_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [?loop [= \$n 0] [= \$k 0] [?let [= \$b [\$io:read-bytes \$h 4096]] [?if [= [\$bytes:length \$b] 0] [then [break [\$concat \$n '/' \$k]]] [else [continue [+ \$n [\$bytes:length \$b]] [+ \$k 1]]]]]]]")
	assert got == "'10000/3'", 'want 10000 bytes in 3 reads, got: ${got}'
}
