module code

import os

// cx-core-code#303: an io handle a program opens and never closes ends with its evaluation, as the
// CLI's process ends it — a process that runs many evaluations (the C ABI, a flow host, a test
// process) does not hold one descriptor per evaluation for its whole life. Found under
// cx-core-code#301: fused_differential_test's ~250 evaluations of `[$csv:rows [$io:open … "r"]]`
// met EMFILE at box-p's soft limit of 256.
//
// The file runs under that limit (macOS's default soft :nofile), and every case runs more
// evaluations than it allows.
const eo_nofile = u64(256)
const eo_evals = 400

fn testsuite_begin() {
	mut rl := C.rlimit{}
	assert C.getrlimit(int(C.RLIMIT_NOFILE), &rl) == 0
	rl.rlim_cur = eo_nofile
	assert C.setrlimit(int(C.RLIMIT_NOFILE), &rl) == 0, 'the soft open-file limit did not take 256'
	caps_set_all()
}

fn eo_file(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-eval-owns-handles-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, name)
	os.write_file(path, 'id,v\n1,10\n2,20\n3,30\n') or { panic(err) }
	return path
}

const eo_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n"

// eo_run evaluates `prog` n times and answers the first answer that does not carry `want` or that
// differs from the first evaluation's, with its index; '' when every evaluation answered alike.
fn eo_run(prog string, want string, n int) string {
	mut first := ''
	for i in 0 .. n {
		out := (eval_code('', eo_libs + prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
		if i == 0 {
			first = out
		}
		if !out.contains(want) || out != first {
			return 'evaluation ${i}: ${out}'
		}
	}
	return ''
}

fn test_an_open_the_program_never_closes_ends_with_its_evaluation() {
	path := eo_file('open.csv')
	// the program opens the file, reads a line, and answers a string: nothing can reach the
	// handle once the evaluation answers
	prog := "[?let [= \$h [\$io:open '${path}' \"r\"]] [\$io:read-line \$h]]"
	bad := eo_run(prog, 'id,v', eo_evals)
	assert bad == '', '${eo_evals} evaluations under a soft limit of ${eo_nofile}: ${bad}'
}

fn test_a_csv_walk_that_ends_at_the_file_end_holds_no_descriptor_after_its_evaluation() {
	path := eo_file('walk.csv')
	// cx-core-code#301's shape: csv:rows' walk does not close its handle at the file's end
	prog := "[\$sum [?for [in \$r [\$csv:rows [\$io:open '${path}' \"r\"]]] [yield \$r.v]]]"
	bad := eo_run(prog, '60', eo_evals)
	assert bad == '', '${eo_evals} csv walks under a soft limit of ${eo_nofile}: ${bad}'
}

fn eo_worker(path string, ch chan string) {
	prog := "[?let [= \$h [\$io:open '${path}' \"r\"]] [\$io:read-line \$h]]"
	ch <- eo_run(prog, 'id,v', eo_evals / 2)
}

fn test_two_evaluations_running_at_once_each_end_their_own_handles() {
	a := eo_file('a.csv')
	b := eo_file('b.csv')
	ch := chan string{cap: 2}
	ta := spawn eo_worker(a, ch)
	tb := spawn eo_worker(b, ch)
	ta.wait()
	tb.wait()
	ra := <-ch
	rb := <-ch
	assert ra == '' && rb == '', '2 x ${eo_evals / 2} evaluations at once under ${eo_nofile}: [${ra}] [${rb}]'
}

fn eo_handle_id(out string) int {
	i := out.index('handle=') or { return -1 }
	return out[i + 'handle='.len..].all_before(' ').all_before(']').int()
}

fn eo_other(path string, ch chan string) {
	prog := "[?let [= \$h [\$io:open '${path}' \"r\"]] [\$io:read-line \$h]]"
	ch <- eo_run(prog, 'id,v', eo_evals / 2)
}

// The owner is the top-level evaluation: a nested entry keeps it (the handle stays open when the
// nested evaluation answers), another thread's evaluations ending meanwhile leave it alone, and it
// closes when its own evaluation ends.
fn test_a_handle_ends_with_its_own_top_level_evaluation_only() {
	path := eo_file('own.csv')
	other := eo_file('other.csv')
	o := eval_owner_begin()
	assert o != 0
	out := eval_code('', eo_libs + "[\$io:open '${path}' \"r\"]", 'cx') or { panic(err) }
	id := eo_handle_id(out)
	assert id > 0, out
	h1 := io_lookup(id) or { panic('no handle ${id}') }
	assert h1.is_open, 'the nested evaluation closed the outer evaluation\'s handle'
	assert h1.owner == o
	ch := chan string{cap: 1}
	t := spawn eo_other(other, ch)
	t.wait()
	r := <-ch
	assert r == '', r
	h2 := io_lookup(id) or { panic('another evaluation dropped handle ${id}') }
	assert h2.is_open, 'another thread\'s evaluations closed this evaluation\'s handle'
	eval_owner_end(o)
	assert eval_owner_cur() == 0
	if _ := io_lookup(id) {
		assert false, 'the handle outlived its evaluation'
	}
}
