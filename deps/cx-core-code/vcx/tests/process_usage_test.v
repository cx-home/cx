module main

import os
import testenv

// process_usage_test.v — cx-private#1949: a cx program that runs a child reads
// what the child cost — user and system CPU time, peak resident set, wall time —
// from the reap itself (process.md §2.3 `$usage=true`, §3.2 `usage`), and a
// running child's resident size (`rss`), so a measuring harness needs no
// `/usr/bin/time -l`, `pgrep` or `ps`. Before the fix: no attribute, no callable
// process:usage / process:rss.

const burn_awk = 'BEGIN { s = sprintf("%52428800s", ""); for (i = 0; i < 12000000; i++) t += i; print length(s) }'
const hold_awk = 'BEGIN { s = sprintf("%52428800s", ""); system("sleep 2"); print length(s) }'
const mb50 = i64(50) * 1024 * 1024

fn awk_file(name string, src string) string {
	p := os.join_path(os.temp_dir(), 'cx_usage_1949_${os.getpid()}_${name}.awk')
	os.write_file(p, src) or { panic(err) }
	return p
}

fn run_cx(prog string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${os.quoted_path(cx)} --allow-subprocess -e ${os.quoted_path(prog)}')
}

// the integers of a printed tuple / map, in order
fn ints_of(s string) []i64 {
	mut out := []i64{}
	mut cur := ''
	for c in s {
		if c >= `0` && c <= `9` {
			cur += c.ascii_str()
		} else if cur != '' {
			out << cur.i64()
			cur = ''
		}
	}
	if cur != '' {
		out << cur.i64()
	}
	return out
}

fn test_run_usage_true_carries_the_childs_cost() {
	b := awk_file('burn', burn_awk)
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$r [\$process:run ('awk', '-f', '${b}') usage=true]] (\$r@user-ns, \$r@sys-ns, \$r@peak-rss, \$r@wall-ns)]")
	assert r.exit_code == 0, r.output
	v := ints_of(r.output)
	assert v.len == 4, r.output
	assert v[0] >= 150_000_000, 'user-ns: ${r.output}'
	assert v[2] >= mb50, 'peak-rss: ${r.output}'
	assert v[3] >= v[0], 'wall-ns below a single-thread child\'s user time: ${r.output}'
}

fn test_run_without_usage_reads_as_before() {
	r := run_cx("[?lib 'cx-stdlib/process'] [\$process:run ('true')]")
	assert r.exit_code == 0, r.output
	assert r.output.trim_space() == "[proc-result exit-code=0 signaled=false signal=null timed-out=false stdout='' stderr='']", r.output
}

fn test_spawn_usage_after_wait_and_after_close_absence_while_running() {
	b := awk_file('burn2', burn_awk)
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$h [\$process:spawn ('awk', '-f', '${b}') stdin=:discard stdout=:discard stderr=:discard]] [= \$u0 [\$process:usage \$h]] [= \$w [\$process:wait \$h]] [= \$u [\$process:usage \$h]] [= \$c [\$process:close \$h]] [= \$u2 [\$process:usage \$h]] ([\$count \$u0], \$u.user-ns, \$u.peak-rss, \$u2.user-ns)]")
	assert r.exit_code == 0, r.output
	v := ints_of(r.output)
	assert v.len == 4, r.output
	assert v[0] == 0, 'usage of a running child is absence: ${r.output}'
	assert v[1] >= 150_000_000, 'user-ns: ${r.output}'
	assert v[2] >= mb50, 'peak-rss: ${r.output}'
	assert v[3] == v[1], 'a closed handle answers the same usage: ${r.output}'
}

fn test_rss_of_a_running_child_and_absence_after_exit() {
	h := awk_file('hold', hold_awk)
	// wait-timeout 1000 lets the child build its 50 MB string before the read
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$h [\$process:spawn ('awk', '-f', '${h}') stdin=:discard stdout=:discard stderr=:discard]] [= \$s [\$process:wait-timeout \$h 1000]] [= \$r [\$process:rss \$h]] [= \$w [\$process:wait \$h]] [= \$r2 [\$process:rss \$h]] (\$r, [\$count \$r2])]")
	assert r.exit_code == 0, r.output
	v := ints_of(r.output)
	assert v.len == 2, r.output
	assert v[0] >= mb50, 'rss while holding 50 MB: ${r.output}'
	assert v[1] == 0, 'rss of an exited child is absence: ${r.output}'
}

fn test_pipeline_usage_true_stage_rows() {
	b := awk_file('burn3', burn_awk)
	r := run_cx("[?lib 'cx-stdlib/process'] [?let [= \$p [\$process:pipeline ([stage [argv 'awk' '-f' '${b}']], [stage [argv 'cat']]) usage=true]] \$p]")
	assert r.exit_code == 0, r.output
	assert r.output.count('user-ns=') == 2, r.output
	assert r.output.count('peak-rss=') == 2, r.output
	q := run_cx("[?lib 'cx-stdlib/process'] [\$process:pipeline ([stage [argv 'true']])]")
	assert !q.output.contains('user-ns'), q.output
}

fn test_usage_and_rss_are_gated_and_refuse_a_non_handle() {
	cx := testenv.cx_bin()
	d := os.execute('${os.quoted_path(cx)} -e ${os.quoted_path("[?lib 'cx-stdlib/process'] [\$process:usage [\$process:spawn ('true')]]")}')
	assert d.output.contains('CXER0271'), d.output
	n := run_cx("[?lib 'cx-stdlib/process'] [\$process:usage 7]")
	assert n.output.contains('CXER0100'), n.output
	m := run_cx("[?lib 'cx-stdlib/process'] [\$process:rss 7]")
	assert m.output.contains('CXER0100'), m.output
}
