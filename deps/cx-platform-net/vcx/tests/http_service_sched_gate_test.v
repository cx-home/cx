module main

import os
import testenv
import time

// cx-core-code#98 (sched.md §2.6): a sched timer's callback fires on the
// serving fiber, so a request handler never runs BESIDE it. Before the serve
// gate, the park of `[?http-service … [block true]]` applied the callback while
// the executors kept serving: a handler that arrived meanwhile ran under the
// callback's `[effects [clock]]` admission and was refused the read the
// process holds (CXER0271), with no worker and no `[par]` in the program.
//
// The program arms two callbacks, each declaring `[effects [clock]]`:
//   spin — computes for a while and never blocks: a request that arrives
//          while it runs waits until it returns, then reads under the
//          process's grant;
//   wait — blocks in a `?receive … deadline=` (a safepoint): a request that
//          arrives during the wait is served then, under the process's
//          grant, not the callback's narrowing.

fn gate_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 27300 + int(salt)
}

fn gate_program(port int, self_path string) string {
	return "[?lib 'cx-stdlib/sched' as=sched]
[?lib 'cx-stdlib/time' as=time]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?def spin impure [effects [clock]] ()
  [?let [= \$w0 [\$env:write-line \"spin: start\"]]
        [= \$n [?reduce [?for [in \$i [\$range 0 3000000]] [yield \$i]] [using [?fn (\$a \$x) [+ \$a \$x]]] [init 0]]]
        [= \$w1 [\$env:write-line \"spin: end\"]]
    \$n]]
[?def wait impure [effects [clock]] ()
  [?let [= \$ch [?channel name=\"never\" buffer=1]]
        [= \$w0 [\$env:write-line \"wait: start\"]]
        [= \$r [?receive from=\$ch max=1 deadline=2000]]
        [= \$w1 [\$env:write-line \"wait: end\"]]
    [wait-done]]]
[?def probe impure ()
  [?match [\$io:read-file \"${self_path}\"]
    [case [err @code=\$c] [denied code=\$c]] [else [read]]]]
[?let [= \$t1 [\$sched:after [\$time:duration-ms 300] [?fn () [\$spin]]]]
      [= \$t2 [\$sched:after [\$time:duration-ms 4000] [?fn () [\$wait]]]]
  [?http-service on=http port=${port} name=gate
    [bind-host '127.0.0.1'] [block true]
    [resource [get '/probe'] [?let [= \$w [\$env:write-line \"handler: /probe\"]] [response status=200 [body [\$cx:canonical [\$probe]]]]]]]]
"
}

fn gate_wait_line(out_path string, line string, max_ms int) bool {
	for _ in 0 .. max_ms / 20 {
		txt := os.read_file(out_path) or { '' }
		if txt.contains(line) {
			return true
		}
		time.sleep(20 * time.millisecond)
	}
	return false
}

// gate_diag names what the program was doing when an expected line never came
// (the loop's 4f5d644ab tick: no "spin: start" and an EMPTY output after the
// whole budget — no error, no crash report — not reproduced in 216 runs at load
// 88-400 on fork 1ed331fe14, which fixed the darwin Semaphore.timed_wait spin
// that holds its mutex, cx-home/v#33). A recurrence prints whether the process
// is alive, its state and CPU, and on macOS its stacks, instead of nothing.
fn gate_diag(pid string, out_path string) string {
	ps := os.execute('ps -o pid=,stat=,%cpu=,etime= -p ${pid}')
	mut d := 'output: ${os.read_file(out_path) or { '' }}\nprocess ${pid}: '
	if ps.exit_code != 0 || ps.output.trim_space() == '' {
		return d + 'gone (exited or killed before printing)'
	}
	d += ps.output.trim_space()
	if os.execute('command -v sample').exit_code == 0 {
		st := os.join_path(os.temp_dir(), 'cx-sched-gate-${pid}.sample')
		os.execute('sample ${pid} 1 -file ${st} >/dev/null 2>&1')
		lines := (os.read_file(st) or { '' }).split_into_lines()
		d += '\n' + lines#[..120].join('\n')
	}
	return d
}

fn test_a_handler_never_runs_beside_a_sched_callback() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-sched-gate-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	port := gate_pick_port()
	prog := os.join_path(dir, 'gate.cx')
	os.write_file(prog, gate_program(port, prog)) or { panic(err) }
	out := os.join_path(dir, 'gate.out')
	res := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-env --allow-read ${prog} > ${out} 2>&1 & echo $!')
	assert res.exit_code == 0
	pid := res.output.trim_space()
	defer {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
	budget := int(testenv.readiness_budget_ms()) + 10000

	assert gate_wait_line(out, 'spin: start', budget), gate_diag(pid, out)
	during_spin := os.execute('curl -s --max-time 30 http://127.0.0.1:${port}/probe')
	assert during_spin.output.trim_space() == '[read]', 'a request during a computing callback: ${during_spin.output}'

	assert gate_wait_line(out, 'wait: start', budget), gate_diag(pid, out)
	during_wait := os.execute('curl -s --max-time 30 http://127.0.0.1:${port}/probe')
	assert during_wait.output.trim_space() == '[read]', 'a request during a blocked callback: ${during_wait.output}'
	assert gate_wait_line(out, 'wait: end', budget), gate_diag(pid, out)

	lines := (os.read_file(out) or { '' }).split_into_lines().filter(it.trim_space() != '')
	// the request that arrived during spin ran after it returned; one ran inside
	// wait. (On a slow build wait is already due when spin returns and fires in
	// the same turn, so the first request may run inside wait too — still never
	// beside spin.)
	handlers := lines.filter(it == 'handler: /probe')
	assert handlers.len == 2, lines.str()
	first_handler := lines.index('handler: /probe')
	assert lines.index('spin: end') >= 0 && lines.index('spin: end') < first_handler, lines.str()
	ws := lines.index('wait: start')
	we := lines.index('wait: end')
	assert ws >= 0 && we > ws, lines.str()
	assert lines[ws..we].contains('handler: /probe'), lines.str()
}
