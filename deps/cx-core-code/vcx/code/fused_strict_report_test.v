module code

import os

// fused_strict_report_test.v — https://github.com/cx-home/cx-platform-store/issues/113 (C1
// strict-report): CX_STRICT_FALLBACK=1 inside a server. fused_strict_check's batch meaning —
// fflush(NULL), one line, exit(3) — hangs a store-serve whose stdin tether thread holds stdin's
// lock (fflush(NULL) waits in flockfile until the drain), and would end every session with the
// process if it did not. With g_fused_strict_report set (store-serve sets it at start) the check
// writes the same one line and returns: the walker answers and the process lives. Unset, nothing
// changes: the line and exit status 3 (the check-no-fallback step's meaning).
//
// CX_STRICT_FALLBACK is read once at start-up (a const), so the test runs itself again with it
// set, one child an arm: CX_SR_ARM=report sets the global, CX_SR_ARM=exit leaves it unset.

const sr_rows = 300

fn sr_csv() string {
	dir := os.join_path(os.temp_dir(), 'cx-strict-report-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	mut b := []string{cap: sr_rows + 1}
	b << 'k,v,s'
	for i in 1 .. sr_rows + 1 {
		b << 'g${i % 5},${i},abc ${if i % 3 == 0 { 'special' } else { 'plain' }} x ${i}'
	}
	p := os.join_path(dir, 't.csv')
	os.write_file(p, b.join('\n') + '\n') or { panic(err) }
	return p
}

// a text [where] over a shaped record list of sr_rows rows: no kernel reads a contains, so the
// walker runs it (strict_fallback_test.v's q13 shape)
fn sr_prog(csv string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$rows [\$csv:rows [\$io:open '${csv}' \"r\"]]]\n      [= \$d [?to-array [?for [in \$r \$rows] [yield \$r]]]]\n  [\$count [?for [in \$r \$d] [where [\$str:contains \$r.s \"special\"]] [yield \$r.k]]]]"
}

fn sr_child(arm string) os.Result {
	return os.execute('env CX_NATIVE=0 CX_STRICT_FALLBACK=1 CX_SR_ARM=${arm} ${os.quoted_path(os.executable())} 2>&1')
}

fn test_strict_report_answers_and_lives_unset_exits_3() {
	arm := os.getenv('CX_SR_ARM')
	if arm == '' {
		rep := sr_child('report')
		assert rep.exit_code == 0, 'report arm: the walker answers and the process lives: rc ${rep.exit_code}\n${rep.output}'
		assert rep.output.contains('cx: fell back: [?for generator filter]'), 'report arm writes the line: ${rep.output}'
		assert rep.output.contains('rows=${sr_rows}'), 'report arm names the rows: ${rep.output}'
		assert rep.output.contains('(CX_STRICT_FALLBACK)'), rep.output
		assert rep.output.contains('SR-ANSWER ${sr_rows / 3}'), 'report arm returns the walker\'s answer: ${rep.output}'
		assert rep.output.contains('SR-ALIVE'), 'report arm: a second statement runs in the same process: ${rep.output}'
		ex := sr_child('exit')
		assert ex.exit_code == 3, 'unset: exit 3 as today: rc ${ex.exit_code}\n${ex.output}'
		assert ex.output.contains('cx: fell back: [?for generator filter]'), 'unset writes the line: ${ex.output}'
		assert !ex.output.contains('SR-ANSWER'), 'unset refuses before answering: ${ex.output}'
		return
	}
	csv := sr_csv()
	defer {
		os.rmdir_all(os.dir(csv)) or {}
	}
	g_fused_strict_report = arm == 'report'
	defer {
		g_fused_strict_report = false
	}
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', sr_prog(csv), 'cx') or { 'ERR ${err.msg()}' }
	println('SR-ANSWER ${got.trim_space()}')
	again := eval_code('', sr_prog(csv), 'cx') or { 'ERR ${err.msg()}' }
	assert again.trim_space() == got.trim_space(), 'the second statement answers the same: ${again}'
	println('SR-ALIVE')
}
