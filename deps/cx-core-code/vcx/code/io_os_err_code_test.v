module code

import os

// cx-core-code#302: an io failure is classified by its errno, never defaulted to E_IO_NOT_FOUND.
// Found under cx-core-code#301: at box-p's soft open-file limit (256), `[$io:open path "r"]` on a file
// that exists answered `CXER3401 E_IO_NOT_FOUND` — the cause was EMFILE (errno 24), and V's open
// message ("failed to open file") names no cause, so io_os_err's text match fell through to its
// NOT_FOUND default. The operator's ruling (BAR-302 (a), 11-22): EMFILE / ENFILE answer the new
// `CXER3413 E_IO_TOO_MANY_OPEN`; any other errno no code names answers the catch-all
// `CXER3414 E_IO_OS`, which carries the errno (io.md §5).

const ioe_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/process' as=process]\n"

fn testsuite_begin() {
	caps_set_all()
}

fn ioe_dir() string {
	dir := os.join_path(os.temp_dir(), 'cx-io-os-err-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn ioe_eval(prog string) string {
	return (eval_code('', ioe_libs + prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

// the bar: an io:open under a lowered soft limit (process set-limit :nofile) on an existing file
fn test_an_open_at_the_open_file_limit_answers_too_many_open_not_not_found() {
	path := os.join_path(ioe_dir(), 'there.csv')
	os.write_file(path, 'id\n1\n') or { panic(err) }
	mut rl := C.rlimit{}
	assert C.getrlimit(int(C.RLIMIT_NOFILE), &rl) == 0
	saved := rl.rlim_cur
	// the program lowers its own soft limit, then holds open handles until one open fails: the
	// walker holds that err as the [?for]'s item, and the answer is the last item
	prog := "[?let [= \$lim [\$process:set-limit :nofile 64]] [= \$hs [?for [in \$i [\$range 1 200]] [yield [\$io:open '${path}' \"r\"]]]] [\$last \$hs]]"
	got := ioe_eval(prog)
	rl.rlim_cur = saved
	assert C.setrlimit(int(C.RLIMIT_NOFILE), &rl) == 0
	assert !got.contains('CXER3401'), 'an existing file at the open-file limit answered NOT_FOUND: ${got}'
	assert got.contains('cx-err:CXER3413') && got.contains('E_IO_TOO_MANY_OPEN'), 'want CXER3413 E_IO_TOO_MANY_OPEN, got: ${got}'
}

// an errno no code names (ELOOP: a symlink that points at itself) answers the catch-all with its errno
fn test_an_errno_no_code_names_answers_the_os_catch_all_with_its_errno() {
	link := os.join_path(ioe_dir(), 'loop')
	os.rm(link) or {}
	os.symlink(link, link) or { panic(err) }
	got := ioe_eval("[\$io:open '${link}' \"r\"]")
	assert !got.contains('CXER3401'), 'ELOOP answered NOT_FOUND: ${got}'
	assert got.contains('cx-err:CXER3414') && got.contains('E_IO_OS'), 'want CXER3414 E_IO_OS, got: ${got}'
	assert got.contains('errno ${C.ELOOP}'), 'the catch-all carries the errno (${C.ELOOP}): ${got}'
}

// the named codes still answer as before: a missing file is NOT_FOUND, by its errno
fn test_a_missing_file_still_answers_not_found() {
	got := ioe_eval("[\$io:open '${os.join_path(ioe_dir(), 'absent.csv')}' \"r\"]")
	assert got.contains('cx-err:CXER3401') && got.contains('E_IO_NOT_FOUND'), 'want CXER3401, got: ${got}'
}
