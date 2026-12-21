module main

import os
import testenv

// io_read_stream_test.v — cx-home/cx-core-code#241: the whole-file reads
// (spec/03-approved/stdlib/io.md §1: read-file, read-file-bytes and
// read-file-lines materialize the entire content) read a path that is a
// stream — /dev/stdin under `producer | cx …`, a pipe with content and no
// size — to its end. Before the fix read-file and read-file-lines failed on
// the size probe (fseek to the end of a pipe) with CXER3401 E_IO_NOT_FOUND, the
// code io.md §5 keeps for a path that does not exist (that code still answers
// one), and read-file-bytes took the pipe's st_size — the bytes buffered in it,
// at most 64 KB — for the file's size and silently answered the first 65,536.

// a payload well over a pipe's 64 KB buffer and the readers' 64 KB chunk, its last
// line unterminated ($nth is 1-based: the last line is [$nth $ls [$count $ls]])
const stream_lines = 30000

fn stream_payload() string {
	path := os.join_path(os.temp_dir(), 'cx_read_stream241_${os.getpid()}.txt')
	mut sb := []string{cap: stream_lines}
	for i in 0 .. stream_lines {
		sb << 'line ${i} of the stream'
	}
	os.write_file(path, sb.join('\n')) or { panic(err) }
	return path
}

// run_piped runs PROG with PAYLOAD piped (cat | cx), never redirected: a
// redirect makes /dev/stdin the file itself, which always had a size.
fn run_piped(payload string, prog string) os.Result {
	return os.execute('cat ${os.quoted_path(payload)} | ${os.quoted_path(testenv.cx_bin())} --allow-read -e ${os.quoted_path(prog)}')
}

fn test_read_file_reads_a_piped_stdin_to_its_end() {
	payload := stream_payload()
	defer { os.rm(payload) or {} }
	want := os.read_file(payload) or { panic(err) }
	r := run_piped(payload, "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/strings' as=str] [\$str:length-bytes [\$io:read-file \"/dev/stdin\"]]")
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == '${want.len}', 'read-file of a piped stdin: ${r.output}'
}

fn test_read_file_bytes_reads_a_piped_stdin_to_its_end() {
	payload := stream_payload()
	defer { os.rm(payload) or {} }
	want := os.file_size(payload)
	r := run_piped(payload, "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/bytes' as=bytes] [\$bytes:length [\$io:read-file-bytes \"/dev/stdin\"]]")
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == '${want}', 'read-file-bytes of a piped stdin: ${r.output}'
}

fn test_read_file_lines_reads_a_piped_stdin_to_its_end() {
	payload := stream_payload()
	defer { os.rm(payload) or {} }
	r := run_piped(payload, "[?lib 'cx-stdlib/io' as=io] [?let [= \$ls [\$io:read-file-lines \"/dev/stdin\"]] [[\$count \$ls], [\$nth \$ls [\$count \$ls]]]]")
	assert r.exit_code == 0, r.output
	out := r.output.trim_space()
	assert out.contains('${stream_lines}'), 'read-file-lines of a piped stdin: ${out}'
	assert out.contains('line ${stream_lines - 1} of the stream'), 'the last line: ${out}'
}

fn test_read_file_of_a_missing_path_still_raises_not_found() {
	missing := os.join_path(os.temp_dir(), 'cx_read_stream241_absent_${os.getpid()}')
	r := os.execute('${os.quoted_path(testenv.cx_bin())} --allow-read -e ${os.quoted_path("[?lib 'cx-stdlib/io' as=io] [\$io:read-file \"" + missing + "\"]")}')
	assert r.output.contains('CXER3401'), r.output
}
