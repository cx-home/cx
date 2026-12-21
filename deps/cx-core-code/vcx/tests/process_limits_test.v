module main

import os
import testenv

// process_limits_test.v — cx-home/cx-core-code#143 (cx-private#1948): a program
// reads its own resource limits and sets one, and a child spawned after
// inherits it — what `ulimit -n N` did for a zsh load harness (process.md §3.8).
// Before the fix: no callable process:limits / process:set-limit.

fn run_cx(prog string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${os.quoted_path(cx)} --allow-subprocess -e ${os.quoted_path(prog)}')
}

fn test_limits_reads_nofile_soft_and_hard() {
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$l [\$process:limits]] \$l.nofile.soft]")
	assert r.exit_code == 0, r.output
	assert r.output.trim_space().int() > 0, r.output
}

fn test_set_limit_lowers_nofile_and_a_child_inherits_it() {
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$s [\$process:set-limit :nofile 300]] [= \$c [\$process:run ('/bin/sh', '-c', 'ulimit -n')]] (\$s.soft, \$c@stdout)]")
	assert r.exit_code == 0, r.output
	assert r.output.contains('300'), r.output
	assert r.output.count('300') == 2, 'the child did not inherit the limit: ${r.output}'
}

fn test_set_limit_refuses_soft_above_hard_and_an_unknown_name() {
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$h [\$process:set-limit :nofile 200 200]] [\$process:set-limit :nofile 400]]")
	assert r.output.contains('CXER4010'), r.output
	assert r.output.contains(':nofile'), r.output
	u := run_cx("[?lib 'cx-stdlib/process'] [\$process:set-limit :files 10]")
	assert u.output.contains('CXER0100'), u.output
	assert u.output.contains(':files'), u.output
}

// The `$limits` option (process.md §3.8): one child's own limits, set in the child
// between fork and exec — this process's never move. Before the option: run, spawn
// and pipeline took no limits at all, so a harness had to raise its own and every
// later child inherited the raise.
fn test_run_limits_sets_the_childs_nofile_and_not_ours() {
	r := run_cx("[?lib 'cx-stdlib/process'] [?lib 'cx-stdlib/strings'] [?let [= \$before [\$process:limits]] [= \$c [\$process:run ('/bin/sh', '-c', 'ulimit -n') limits={nofile: 123}]] [= \$after [\$process:limits]] ([\$strings:trim \$c@stdout], \$before.nofile.soft, \$after.nofile.soft)]")
	assert r.exit_code == 0, r.output
	parts := r.output.trim_space().trim('()').split(',').map(it.trim_space().trim('"\''))
	assert parts.len == 3, r.output
	assert parts[0] == '123', 'the child did not get nofile=123: ${r.output}'
	assert parts[1] == parts[2], "this process's own nofile moved: ${r.output}"
	assert parts[1] != '123', r.output
}

fn test_run_limits_soft_and_hard_map() {
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$c [\$process:run ('/bin/sh', '-c', 'ulimit -Sn; ulimit -Hn') limits={nofile: {soft: 77, hard: 99}}]] \$c@stdout]")
	assert r.exit_code == 0, r.output
	assert r.output.contains('77'), r.output
	assert r.output.contains('99'), r.output
}

fn test_spawn_limits_sets_the_childs_nofile() {
	cx := testenv.cx_bin()
	prog := "[?lib 'cx-stdlib/process'] [?lib 'cx-stdlib/io'] [?let [= \$h [\$process:spawn ('/bin/sh', '-c', 'ulimit -n') limits={nofile: 111} stdin=:discard stderr=:discard]] [= \$o [\$io:read-all [\$process:stdout \$h]]] [= \$w [\$process:wait \$h]] [= \$c [\$process:close \$h]] \$o]"
	// read-all on the child's stdout handle is an io read: --allow-read too
	r := os.execute('${os.quoted_path(cx)} --allow-subprocess --allow-read -e ${os.quoted_path(prog)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('111'), r.output
}

fn test_pipeline_limits_every_stage_and_a_stage_override() {
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$r [\$process:pipeline ([stage [argv '/bin/sh' '-c' 'ulimit -n; cat']], [stage [argv '/bin/sh' '-c' 'cat; ulimit -n'] [opts [limits {nofile: 222}]]]) limits={nofile: 211}]] \$r@stdout]")
	assert r.exit_code == 0, r.output
	assert r.output.contains('211'), 'the first stage did not get the pipeline limit: ${r.output}'
	assert r.output.contains('222'), 'the second stage did not get its own limit: ${r.output}'
}

fn test_limits_refusals_leave_no_child() {
	// a soft value above its hard one: CXER4010, checked before the spawn (the
	// child would have created the marker file)
	marker := os.join_path(os.temp_dir(), 'cx_limits_143_${os.getpid()}')
	os.rm(marker) or {}
	r := run_cx("[?lib 'cx-stdlib/process'] [\$process:run ('/usr/bin/touch', '${marker}') limits={nofile: {soft: 300, hard: 200}}]")
	assert r.output.contains('CXER4010'), r.output
	assert r.output.contains('nofile'), r.output
	assert !os.exists(marker), 'a refused limit still started the child'
	// an unknown limit name, a malformed value: CXER0100
	u := run_cx("[?lib 'cx-stdlib/process'] [\$process:run ('/usr/bin/true') limits={files: 10}]")
	assert u.output.contains('CXER0100'), u.output
	assert u.output.contains('files'), u.output
	m := run_cx("[?lib 'cx-stdlib/process'] [\$process:spawn ('/usr/bin/true') limits={nofile: 'many'}]")
	assert m.output.contains('CXER0100'), m.output
	// the attribute form on a pipeline stage is refused by name
	a := run_cx("[?lib 'cx-stdlib/process'] [\$process:pipeline ([stage [argv '/usr/bin/true'] [opts limits=5]])]")
	assert a.output.contains('CXER0100'), a.output
	assert a.output.contains('[limits'), a.output
}
