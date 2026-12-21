// http_tls_dispatch_wakes_test.v — cx-platform-net#29 (lever 9): a TLS request
// answered by the default listener does not cost a parked dispatch executor's
// wake-up.
//
// Counted on box-2 (16-reactor handshake wave, the server's libSystem calls
// split by function with an interposer, box-2-n29prof12 on net main 2060f29):
// every call per handshake at parity with Python's asyncio server except one
// semaphore post to a parked executor and its wait — cond_signal 1.00 and
// cond_wait 0.75 per handshake, ~2.3 context switches; herd sys 92.6 us per
// handshake against Python's 54.9, and 59.5 with CX_HTTP_INLINE=1 (the same
// requests run on their reactor). Requests of a wave arrive 100-300 us apart
// and an executor spins a few us before it parks, so each one wakes a sleeper.
//
// Here forty clients, one after another, each handshake (full, TLS 1.3), ask
// one POST with Connection: close and read the echo; the server runs at its
// defaults with CX_HTTP_DISP_STATS=1 (the dispatch sentinel prints the
// requests it admitted and the executor wake-ups posted for them). Every
// client gets its answer, and at most a quarter of the requests woke an
// executor.
module main

import os
import testenv
import time

const tdw_clients = 40

fn tdw_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 25600 + int(salt)
}

// tdw_stats — the last 'cx http: dispatch jobs J executor-wakes W' line
fn tdw_stats(log string) (i64, i64) {
	mut jobs := i64(-1)
	mut wakes := i64(-1)
	for line in log.split_into_lines() {
		if !line.starts_with('cx http: dispatch jobs ') {
			continue
		}
		f := line.fields()
		if f.len >= 7 {
			jobs = f[4].i64()
			wakes = f[6].i64()
		}
	}
	return jobs, wakes
}

// tdw_wait_jobs waits (up to 5 s) for a stats line counting at least `want`
// requests: the sentinel prints every ~100 ms, later on a loaded box (box-2 at
// load1 26 read the same count before and after the forty clients with a fixed
// 300 ms settle)
fn tdw_wait_jobs(log string, want i64) (i64, i64) {
	mut j, mut w := tdw_stats(os.read_file(log) or { '' })
	for _ in 0 .. 50 {
		if j >= want {
			break
		}
		time.sleep(100 * time.millisecond)
		j, w = tdw_stats(os.read_file(log) or { '' })
	}
	return j, w
}

fn test_a_tls_request_does_not_wake_a_parked_executor() {
	os.find_abs_path_of_executable('curl') or {
		panic('http_tls_dispatch_wakes_test: `curl` not found on PATH')
	}
	pair := gen_tls_loopback_pair()
	dir := os.dir(pair.cert_path)
	prog := os.join_path(dir, 'tdw_echo.cx')
	os.write_file(prog, "[?lib 'cx-platform/http' as=http]
[?lib 'cx-stdlib/http-client' as=msg]
[?lib 'cx-stdlib/env' as=env]
[?def echo impure (\$request)
  [response status=200
    [headers [header name='Content-Type' value='application/json']]
    [body [\$msg:body-text \$request]]]]
[\$http:serve [?str \"tls://127.0.0.1:{[\$nth [\$env:argv] 2]}\"] \$echo
             {block: true, tls: {cert: [\$nth [\$env:argv] 3], key: [\$nth [\$env:argv] 4]}}]
") or {
		panic('write ${prog}: ${err}')
	}
	port := tdw_port()
	log := os.join_path(dir, 'tdw-server.log')
	res := os.execute('env CX_HTTP_DISP_STATS=1 ${testenv.cx_bin()} --allow-net --allow-read --allow-env ${prog} ${port} ${pair.cert_path} ${pair.key_path} > ${log} 2>&1 & echo $!')
	assert res.exit_code == 0, 'spawn: ${res.output}'
	pid := res.output.trim_space().int()
	defer {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
	url := 'https://127.0.0.1:${port}/echo'
	curl := "curl -sk --http1.1 --max-time 5 -H 'Connection: close' -H 'Content-Type: application/json' -d '{\"n\":1}'"
	mut up := false
	for _ in 0 .. 100 {
		if os.execute('${curl} ${url}').output == '{"n":1}' {
			up = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert up, 'the TLS listener never answered on ${port}:\n${os.read_file(log) or { '' }}'
	// the priming request is counted: wait for its stats line, then read the base
	j0, w0 := tdw_wait_jobs(log, 1)
	mut answered := 0
	for _ in 0 .. tdw_clients {
		if os.execute('${curl} ${url}').output == '{"n":1}' {
			answered++
		}
	}
	j1, w1 := tdw_wait_jobs(log, j0 + i64(tdw_clients))
	jobs := j1 - j0
	wakes := w1 - w0
	println('tls-dispatch-wakes: ${tdw_clients} TLS clients one after another (full handshake, one POST, Connection: close): ${answered} answered, ${jobs} requests admitted, ${wakes} parked executors woken')
	assert j0 >= 0 && j1 >= 0, 'no dispatch stats line (CX_HTTP_DISP_STATS=1):\n${os.read_file(log) or { '' }}'
	assert answered == tdw_clients, '${tdw_clients - answered} of ${tdw_clients} clients got no answer'
	assert jobs >= i64(tdw_clients), 'only ${jobs} requests admitted for ${tdw_clients} clients'
	assert wakes * 4 <= jobs, '${wakes} of ${jobs} requests woke a parked dispatch executor (at most a quarter: a TLS request runs where it was read)'
}
