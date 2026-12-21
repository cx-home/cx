// http_inline_handoff_test.v — cx-platform-net#29 (lever 9) with #275's
// isolation: requests run on the reactor that read them (no hop to a dispatch
// executor), and a handler that blocks does not stall its reactor's other
// connections — the dispatch sentinel (2 ms tick) sees the reactor inside one
// handler past a tick and hands the reactor's loop to a spare thread; the
// stuck thread joins the spares when its handler returns.
//
// One reactor (CX_HTTP_N=1), plain HTTP. Each round: connection A asks /slow,
// whose handler blocks 50 ms on an upstream that never answers (the #275
// wedge shape: [$http-client:get] with a 50 ms timeout against a black hole);
// 5 ms later connection B asks /fast. B is answered within a few ticks, long
// before A's 50 ms; no request woke a parked dispatch executor (the pool is
// not on the path), and the reactor was handed off. With the request run on
// the reactor and no handoff, B waited behind A (~40 ms on box-2 with
// CX_HTTP_INLINE=1, net 2060f29); with the pool (net 2060f29's default), every
// request woke an executor.
module main

import net
import os
import testenv
import time

const ih_rounds = 6

const ih_fast_budget_ms = 30 // the slow handler blocks 50 ms; B starts 5 ms after A

fn ih_blackhole(mut l net.TcpListener) {
	for {
		mut c := l.accept() or { return }
		spawn fn (mut c net.TcpConn) {
			mut buf := []u8{len: 4096}
			c.read(mut buf) or {}
			time.sleep(5 * time.second)
			c.close() or {}
		}(mut c)
	}
}

fn ih_get(port int, path string, read_ms i64) string {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { return '' }
	defer {
		c.close() or {}
	}
	c.write_string('GET ${path} HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n') or { return '' }
	c.set_read_timeout(read_ms * time.millisecond)
	mut buf := []u8{len: 8192}
	n := c.read(mut buf) or { return '' }
	if n <= 0 {
		return ''
	}
	return buf[..n].bytestr()
}

// ih_stats — the last 'cx http: dispatch jobs J executor-wakes W handoffs H' line
fn ih_stats(log string) (i64, i64, i64) {
	mut jobs := i64(-1)
	mut wakes := i64(-1)
	mut hand := i64(-1)
	for line in log.split_into_lines() {
		if !line.starts_with('cx http: dispatch jobs ') {
			continue
		}
		f := line.fields()
		if f.len >= 7 {
			jobs = f[4].i64()
			wakes = f[6].i64()
			// a server from before the handoff counts none
			hand = if f.len >= 9 { f[8].i64() } else { 0 }
		}
	}
	return jobs, wakes, hand
}

// ih_wait_jobs waits (up to 5 s: the sentinel prints every ~100 ms, later on a
// loaded box) for a stats line counting at least `want` requests
fn ih_wait_jobs(log string, want i64) (i64, i64, i64) {
	mut j, mut w, mut h := ih_stats(os.read_file(log) or { '' })
	for _ in 0 .. 50 {
		if j >= want {
			break
		}
		time.sleep(100 * time.millisecond)
		j, w, h = ih_stats(os.read_file(log) or { '' })
	}
	return j, w, h
}

fn test_a_blocking_handler_does_not_stall_its_reactor() {
	mut bl := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	bh_port := (bl.addr() or { panic(err) }).port() or { panic(err) }
	spawn ih_blackhole(mut bl)
	mut sl := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (sl.addr() or { panic(err) }).port() or { panic(err) }
	sl.close() or {}
	dir := os.join_path(os.temp_dir(), 'cx_ih_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	src := os.join_path(dir, 'ih.cx')
	os.write_file(src, "[?lib 'cx-platform/http' as=http]\n" +
		"[?lib 'cx-stdlib/http-client' as=http-client]\n" +
		"[?lib 'cx-stdlib/strings' as=s]\n" + '[?def handler impure (\$req)\n' +
		'  [?if [\$s:starts-with [\$concat "" \$req/@path] "/slow"]\n' +
		'    [then [?let [= \$r [?else [\$http-client:get "http://127.0.0.1:${bh_port}/" {timeout: 50ms}] "timed-out"]]\n' +
		'           [response status=200 [headers] [body "slow-done"]]]]\n' +
		'    [else [response status=200 [headers] [body "fast"]]]]]\n' +
		'[\$http:serve "tcp://127.0.0.1:${port}" handler {block: true}]\n') or {
		panic(err)
	}
	log := src + '.log'
	mut p := os.new_process('/bin/sh')
	p.set_args(['-c', 'CX_HTTP_N=1 CX_HTTP_DISP_STATS=1 exec ${testenv.cx_bin()} --allow-net=127.0.0.1 ${os.quoted_path(src)} >${os.quoted_path(log)} 2>&1'])
	p.run()
	defer {
		p.signal_kill()
		p.close()
	}
	assert testenv.wait_ready(fn [port] () bool {
		return ih_get(port, '/fast', 1000).contains('fast')
	}), 'serve did not come up on :${port} (log ${log})'
	j0, w0, h0 := ih_wait_jobs(log, 1)
	mut worst := i64(0)
	mut lat := []i64{}
	for _ in 0 .. ih_rounds {
		slow := spawn ih_get(port, '/slow', 4000)
		time.sleep(5 * time.millisecond)
		t0 := time.ticks()
		r := ih_get(port, '/fast', 4000)
		dt := time.ticks() - t0
		assert r.contains('fast'), 'the fast request got no answer: ${r} (log ${log})'
		s := slow.wait()
		assert s.contains('slow-done'), 'the slow request got no answer: ${s} (log ${log})'
		lat << dt
		if dt > worst {
			worst = dt
		}
	}
	j1, w1, h1 := ih_wait_jobs(log, j0 + 2 * ih_rounds)
	jobs := j1 - j0
	wakes := w1 - w0
	hand := h1 - h0
	println('inline-handoff: ${ih_rounds} rounds of a 50 ms blocking handler + a fast request on the same reactor: fast latency ms ${lat} (worst ${worst}); ${jobs} requests admitted, ${wakes} parked executors woken, ${hand} reactor handoffs')
	assert j0 >= 0 && j1 >= 0, 'no dispatch stats line (CX_HTTP_DISP_STATS=1):\n${os.read_file(log) or { '' }}'
	assert worst < ih_fast_budget_ms, 'a fast request waited ${worst} ms behind a 50 ms blocking handler on its reactor (budget ${ih_fast_budget_ms} ms: the stuck reactor is handed off within a tick, #275)'
	assert jobs >= 2 * ih_rounds, 'only ${jobs} requests admitted for ${2 * ih_rounds}'
	assert wakes == 0, '${wakes} requests woke a parked dispatch executor (reactor-inline by default: the pool is not on the path)'
	assert hand >= 1, 'no reactor handoff counted while a handler blocked 50 ms'
	bl.close() or {}
	os.rmdir_all(dir) or {}
}
