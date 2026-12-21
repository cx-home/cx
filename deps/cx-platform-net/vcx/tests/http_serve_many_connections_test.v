module main

import net
import os
import testenv
import time

// cx-private#1880: `$http:serve` answers every connection it accepts. picoev's
// fd table was 1024 slots, and an accepted socket whose fd was 1024 or above
// was closed unanswered — a server held about a thousand concurrent
// connections whatever max-connections or RLIMIT_NOFILE said (the cx-examples
// http-json-echo workload at 10,000 connections dropped 18x as many as
// gunicorn). The test holds 1,500 connections open at once, then sends one
// request on each: every one is answered 200.

const many_conns = 1500

// many_pick_port asks the OS for a port that is free now (a listener on port
// 0, closed at once): an ephemeral port is outside every suite's fixed band.
// The old pick, 27500 + pid/clock salt % 100, overlapped cx-platform-xap's and
// cx-platform-store's bands, and when the loop ran the socket suites four at a
// time the server lost the bind to a neighbour ("socket error: 48; binding to
// 127.0.0.1:27524 failed", the 3c3e872f9 tick's test-net-real red). The port
// can still be taken between the close and the server's bind, so the test
// restarts the server on a fresh port when it lost the bind.
fn many_pick_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or {
		return 27500 + int(u64(time.now().unix_nano()) % 100)
	}
	defer {
		l.close() or {}
	}
	a := l.addr() or { return 27500 + int(u64(time.now().unix_nano()) % 100) }
	return int(a.port() or { 0 })
}

// many_lost_bind: the server process `pid` has exited and its log says the bind
// failed — another process holds the port.
fn many_lost_bind(pid string, out string) bool {
	if os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0 {
		return false
	}
	log := os.read_file(out) or { '' }
	return log.contains('binding to') || log.contains('socket error: 48')
		|| log.contains('socket error: 98')
}

fn many_program(port int) string {
	return "[?lib 'cx-platform/http' as=http]
[?def answer ($request) [response status=200 [body 'ok']]]
[\$http:serve 'tcp://127.0.0.1:${port}' \$answer {block: true, max-connections: 20000}]
"
}

fn C.recv(int, voidptr, usize, int) isize

fn C.send(int, voidptr, usize, int) isize

// many_recv_starts_with polls the non-blocking socket `fd` for its first bytes
// and reports whether they begin with `prefix` before `timeout` lapses.
fn many_recv_starts_with(fd int, prefix string, timeout time.Duration) bool {
	mut buf := []u8{len: 512}
	deadline := time.now().add(timeout)
	for time.now() < deadline {
		n := C.recv(fd, buf.data, usize(buf.len), 0)
		if n > 0 {
			return buf[..int(n)].bytestr().starts_with(prefix)
		}
		if n == 0 {
			return false // closed unanswered
		}
		time.sleep(5 * time.millisecond)
	}
	return false
}

// many_listener_is: the listener on `port` is `pid`'s, read back from the OS
// (lsof, else ss — the #1806 test's shape). The loop runs the socket suites
// side by side and their port bands overlap; this test's probe once adopted a
// neighbour's listener and dialled its 1,500 connections into it: "1421 of
// 1500 unanswered, even the first five", our server's log empty
// (cx-platform-net#19). With neither tool on the box the dial decides.
fn many_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

// many_nofile is the soft RLIMIT_NOFILE this test process runs under (a large
// number for 'unlimited'), or -1 when the shell cannot say.
fn many_nofile() int {
	lim := os.execute('sh -c "ulimit -S -n"')
	nofile := lim.output.trim_space()
	if lim.exit_code != 0 {
		return -1
	}
	return if nofile == 'unlimited' { max_int } else { nofile.int() }
}

// many_serve starts the many-connections server under the soft open-file limit
// `server_nofile` (0: the test's own), holds `n` connections open at once, then
// sends one request on each and waits up to `wait` for each answer. It stops
// counting at `give_up` unanswered connections (0: never), so a red run ends in
// seconds rather than `n` timeouts. Returns the answered count, the first
// unanswered indexes and the server's log.
fn many_serve(tag string, server_nofile int, n int, wait time.Duration, give_up int) (int, []int, string) {
	dir := os.join_path(os.temp_dir(), 'cx-many-conns-${tag}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'many.cx')
	out := os.join_path(dir, 'many.out')
	budget := int(testenv.readiness_budget_ms()) + 10000
	mut port := 0
	mut pid := ''
	mut up := false
	mut lost := []int{}
	for _ in 0 .. 5 {
		port = many_pick_port()
		os.write_file(prog, many_program(port)) or { panic(err) }
		// `exec` keeps the pid: the server is the process `pid` names
		launch := if server_nofile > 0 {
			"sh -c 'ulimit -S -n ${server_nofile} && exec ${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog}'"
		} else {
			'${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog}'
		}
		res := os.execute('${launch} > ${out} 2>&1 & echo $!')
		assert res.exit_code == 0
		pid = res.output.trim_space()
		for _ in 0 .. budget / 50 {
			if many_lost_bind(pid, out) {
				break
			}
			mut c := net.dial_tcp('127.0.0.1:${port}') or {
				time.sleep(50 * time.millisecond)
				continue
			}
			c.close() or {}
			if !many_listener_is(pid, port) {
				// a neighbour answers on this port: ours is still starting,
				// or lost the bind — never dial the test's connections into
				// someone else's server (cx-platform-net#19)
				time.sleep(50 * time.millisecond)
				continue
			}
			up = true
			break
		}
		if up || !many_lost_bind(pid, out) {
			break
		}
		lost << port
	}
	defer {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
	assert up, 'the server did not come up (ports lost to a neighbour: ${lost}): ${os.read_file(out) or {
		''
	}}'

	mut conns := []&net.TcpConn{}
	mut unanswered := []int{}
	for i in 0 .. n {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			// a server out of descriptors leaves the listen queue full: the
			// dial times out
			unanswered << i
			if give_up > 0 && unanswered.len >= give_up {
				break
			}
			continue
		}
		conns << c
	}
	// every connection is accepted and held before any request is sent
	time.sleep(500 * time.millisecond)
	req := 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'
	mut answered := 0
	for i, mut c in conns {
		if give_up > 0 && unanswered.len >= give_up {
			break
		}
		// Raw send/recv on the socket: V's net read waits in select(2), which
		// cannot watch an fd at or above FD_SETSIZE (1024) — the client side of
		// this test holds such fds too.
		fd := c.sock.handle
		if C.send(fd, req.str, req.len, 0) != req.len {
			unanswered << i
			continue
		}
		if many_recv_starts_with(fd, 'HTTP/1.1 200', wait) {
			answered++
		} else {
			unanswered << i
		}
	}
	for mut c in conns {
		c.close() or {}
	}
	return answered, unanswered, os.read_file(out) or { '' }
}

fn test_a_serve_answers_more_connections_than_1024() {
	nofile := many_nofile()
	if nofile < 2 * many_conns + 256 {
		testenv.skip_lane('RLIMIT_NOFILE ${nofile} is below the ${2 * many_conns + 256} the test holds')
		return
	}
	answered, unanswered, log := many_serve('a', 0, many_conns, 10 * time.second, 0)
	assert answered == many_conns, '${unanswered.len} of ${many_conns} held connections unanswered (first: ${unanswered#[..5]}); server log: ${log}'
}

// cx-private#1869 (http.md §3.5, Open-file limit): max-connections, not the
// soft open-file limit the server was started under, bounds what it holds. The
// cx-examples http-json-echo workload ran its server under a soft limit of
// 2,560 (the measurement runner's) and at 10,000 connections dropped ~17x as
// many as gunicorn's one worker per core: every accept past the limit failed
// with EMFILE. Here the server starts under a soft limit of 256 and holds 384
// connections, each answered 200.
const low_nofile = 256
const low_conns = 384

fn test_b_serve_holds_more_connections_than_its_starting_soft_limit() {
	nofile := many_nofile()
	if nofile < low_conns + 256 {
		testenv.skip_lane('RLIMIT_NOFILE ${nofile} is below the ${low_conns + 256} the test holds')
		return
	}
	answered, unanswered, log := many_serve('b', low_nofile, low_conns, 3 * time.second, 16)
	assert answered == low_conns, '${unanswered.len} of ${low_conns} held connections unanswered under a starting soft limit of ${low_nofile} (first: ${unanswered#[..5]}); server log: ${log}'
}

// The mechanism, read back: after serve binds, the process's soft limit is the
// reactors' capacity (65,536) or the hard limit, whichever is lower (macOS:
// also kern.maxfilesperproc) — a child the program starts inherits it and
// prints it. The hard limit is not raised.
fn test_c_serve_raises_the_soft_open_file_limit_not_the_hard() {
	hard_r := os.execute('sh -c "ulimit -H -n"')
	hard := hard_r.output.trim_space()
	if hard_r.exit_code != 0 {
		testenv.skip_lane('the shell cannot read the hard RLIMIT_NOFILE')
		return
	}
	hard_n := if hard == 'unlimited' { max_int } else { hard.int() }
	mut want := 65536
	if hard_n < want {
		want = hard_n
	}
	$if macos {
		per := os.execute('sysctl -n kern.maxfilesperproc').output.trim_space().int()
		if per > 0 && per < want {
			want = per
		}
	}
	if want <= low_nofile {
		testenv.skip_lane('the hard RLIMIT_NOFILE ${hard} leaves nothing to raise')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nofile-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'nofile.cx')
	port := many_pick_port()
	os.write_file(prog, "[?lib 'cx-platform/http' as=http]
[?lib 'cx-stdlib/process' as=process]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?def answer (\$request) [response status=200 [body 'ok']]]
[?let [= \$srv [\$http:serve 'tcp://127.0.0.1:${port}' \$answer {max-connections: 20000}]]
      [= \$soft [\$process:run ('sh', '-c', 'ulimit -S -n')]]
      [= \$hard [\$process:run ('sh', '-c', 'ulimit -H -n')]]
  [\$env:write-line [?str \"nofile={[\$str:trim \$soft@stdout]}/{[\$str:trim \$hard@stdout]}\"]]]
") or {
		panic(err)
	}
	res :=
		os.execute("sh -c 'ulimit -S -n ${low_nofile} && exec ${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-subprocess ${prog}' 2>&1")
	assert res.output.contains('nofile=${want}/${hard}'), 'started under a soft limit of ${low_nofile} (hard ${hard}): want the soft limit ${want} after serve binds and the hard limit unchanged; the program printed: ${res.output}'
}
