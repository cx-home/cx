module store

import code { caps_set_all, is_err_value, render_canonical }
import net
import net.http
import os
import testenv
import time

// store_serve_strict_report_test.v — cx-platform-store#113: CX_STRICT_FALLBACK=1 on a
// running store-serve reports a fall-back and answers the statement.
//
// The flag is a batch flag: a comprehension no kernel takes refuses with one stderr line and
// exit 3 (core fused_strict.v). Inside a server that exit ended every session, and with
// --exit-on-stdin-eof the fflush(NULL) before it waited on stdin's lock, which the tether's
// read holds, so the session never answered (the issue: psql waited 242 s). store-serve sets
// the core's g_fused_strict_report at start (design-storedbv-j's S1,
// cx-platform-store#113 issuecomment-7369420338): the check writes its line and returns, and
// the walker answers.
//
// The DONE WHEN as written: a store-serve started with CX_STRICT_FALLBACK=1 and a pipe on
// stdin (--exit-on-stdin-eof) gets one statement that falls back, answers it in the
// statement's normal time, and the `cx: fell back:` line is on the server's stderr before the
// answer returns; a second statement on the same server answers too.
//
// The statement's normal time (design-store113b's S1b, cx-platform-store#113): the test runs
// two servers one after the other on the same store, the flag unset and then set. On each, one
// warm count(*), then the fall-back statement 5 times; the bar is on the medians:
// on <= 3 x off + 100 ms. The unset server writes no `cx: fell back:` line.

const sst_rows = 200

// the statement that falls back: an OR filter over a shaped record list — no kernel takes it
// (core 7280d94c6, x86-64 and arm64: `cx: fell back: [?for generator filter] yield=sequence
// rows=200 (no kernel took it)`; a text key ORDER BY … LIMIT is the top-N kernel's since
// fff4c246d)
const sst_fallback = "SELECT id, name FROM customers WHERE id = 3 OR name = 'n5'"

struct SstResult {
mut:
	rows  [][]string
	error string
	ms    i64
}

fn sst_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	a := l.addr() or { panic('addr') }
	port := a.port() or { panic('port') }
	l.close() or {}
	return int(port)
}

fn sst_be32(n int) []u8 {
	return [u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
}

fn sst_read_exact(mut c net.TcpConn, n int) ![]u8 {
	mut out := []u8{}
	for out.len < n {
		mut buf := []u8{len: n - out.len}
		k := c.read(mut buf)!
		if k <= 0 {
			return error('eof')
		}
		out << buf[..k]
	}
	return out
}

fn sst_msg(mut c net.TcpConn) !(u8, []u8) {
	h := sst_read_exact(mut c, 5)!
	n := int(u32(h[1]) << 24 | u32(h[2]) << 16 | u32(h[3]) << 8 | u32(h[4])) - 4
	return h[0], sst_read_exact(mut c, n)!
}

fn sst_field(b []u8, f u8) string {
	mut i := 0
	for i < b.len && b[i] != 0 {
		t := b[i]
		mut j := i + 1
		for j < b.len && b[j] != 0 {
			j++
		}
		if t == f {
			return b[i + 1..j].bytestr()
		}
		i = j + 1
	}
	return ''
}

// sst_connect: startup + cleartext password; a server that does not answer in 10 s is an error
fn sst_connect(pgport int) !&net.TcpConn {
	mut c := net.dial_tcp('127.0.0.1:${pgport}')!
	c.set_read_timeout(10 * time.second)
	mut body := sst_be32(196608)
	for kv in [['user', 'alice'], ['database', 'main']] {
		body << kv[0].bytes()
		body << 0
		body << kv[1].bytes()
		body << 0
	}
	body << 0
	mut start := sst_be32(body.len + 4)
	start << body
	c.write(start)!
	t, b := sst_msg(mut c)!
	if t != `R` || b[3] != 3 {
		return error('want a cleartext password request, got ${rune(t)} ${b}')
	}
	mut pm := [u8(`p`)]
	pm << sst_be32('s3cret'.len + 5)
	pm << 's3cret'.bytes()
	pm << 0
	c.write(pm)!
	for {
		t2, b2 := sst_msg(mut c)!
		if t2 == `E` {
			return error(sst_field(b2, `M`))
		}
		if t2 == `Z` {
			return c
		}
	}
	return c
}

// sst_query sends Q as a simple query and reads to ReadyForQuery; a read that waits past the
// conn's 10 s timeout, or a closed connection, is the error field
fn sst_query(mut c net.TcpConn, q string) SstResult {
	t0 := time.sys_mono_now()
	mut r := SstResult{}
	mut m := [u8(`Q`)]
	m << sst_be32(q.len + 5)
	m << q.bytes()
	m << 0
	c.write(m) or {
		r.error = 'write: ${err}'
		return r
	}
	for {
		t, b := sst_msg(mut c) or {
			r.error = 'no answer: ${err}'
			break
		}
		match t {
			`D` {
				n := int(b[0]) << 8 | int(b[1])
				mut i := 2
				mut row := []string{}
				for _ in 0 .. n {
					l := int(u32(b[i]) << 24 | u32(b[i + 1]) << 16 | u32(b[i + 2]) << 8 | u32(b[i + 3]))
					i += 4
					if l == -1 {
						row << '\x00NULL'
						continue
					}
					row << b[i..i + l].bytestr()
					i += l
				}
				r.rows << row
			}
			`E` {
				r.error = sst_field(b, `M`)
			}
			`Z` {
				break
			}
			else {}
		}
	}
	r.ms = i64(time.sys_mono_now() - t0) / 1_000_000
	return r
}

// sst_serve starts one store-serve on the store at tmp/store, the flag set or unset, with
// --exit-on-stdin-eof and this process's pipe on its stdin (set_redirect_stdio): the tether's
// read is parked on it for the server's life, as under the harness that found the hang.
// It returns the process, its pgwire port and the path of its stdout+stderr log.
fn sst_serve(tmp string, tag string, strict bool) (&os.Process, int, string) {
	port := sst_free_port()
	pgport := sst_free_port()
	cfg_path := os.join_path(tmp, 'svc-${tag}.cx')
	os.write_file(cfg_path, '[cxstore-service
  [bind addr="127.0.0.1:${port}"]
  [stores [store name="main" url="file://${tmp}/store" col-cache=400000000]]
  [pgwire enabled=true addr="127.0.0.1:${pgport}" auth=password [user name=alice password-env=CX_SST_PW]]]') or {
		panic('cfg')
	}
	log := os.join_path(tmp, 'daemon-${tag}.log')
	flag := if strict { 'CX_STRICT_FALLBACK=1 ' } else { '' }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'unset CX_STRICT_FALLBACK; ${flag}CX_SST_PW=s3cret exec "${testenv.cx_bin()}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-eval --allow-net=127.0.0.1 --allow-env >"${log}" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		r0 := http.fetch(http.FetchConfig{
			url: 'http://127.0.0.1:${port}/cx-store/v1/ready'
		}) or { continue }
		if r0.status_code == 200 && r0.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	assert up, 'daemon (${tag}) never came up: ${os.read_file(log) or { '' }}'
	return proc, pgport, log
}

fn sst_median(xs []i64) i64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

const sst_runs = 5

fn test_strict_fallback_on_store_serve_reports_and_answers() {
	caps_set_all()
	tmp := os.join_path(os.temp_dir(), 'cx-sst-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	seed := store_open_impl('file://${tmp}/store', '', '', false, true, map[string]string{})
	assert !is_err_value(seed), 'open: ${render_canonical(seed)}'
	for i in 0 .. sst_rows {
		r := store_stdlib_builtin_inner('store-put-doc-text', [seed,
			store_str('[customers id=${i} name=n${i}]')]) or { panic('put') }
		assert !is_err_value(r), 'put: ${render_canonical(r)}'
	}
	store_stdlib_builtin_inner('store-close', [seed]) or { panic('close') }

	// the statement's normal time: the same statement on the same store, flag unset — one warm
	// count(*), then the fall-back statement sst_runs times; the median ms
	mut off_ms := []i64{}
	mut off_proc, off_port, off_log_path := sst_serve(tmp, 'off', false)
	mut oc := sst_connect(off_port) or { panic('connect (off): ${err}') }
	ow := sst_query(mut oc, 'SELECT count(*) AS n FROM customers')
	assert ow.error == '' && ow.rows == [['${sst_rows}']], 'warm statement (off): ${ow.rows} `${ow.error}`'
	for _ in 0 .. sst_runs {
		a := sst_query(mut oc, sst_fallback)
		assert a.error == '', 'the statement (off) did not answer (${a.ms} ms): ${a.error}'
		mut got := a.rows.map(it.join('|'))
		got.sort()
		assert got == ['3|n3', '5|n5'], 'the answer (off): ${a.rows}'
		off_ms << a.ms
	}
	oc.close() or {}
	off_log := os.read_file(off_log_path) or { '' }
	assert !off_log.contains('cx: fell back:'), 'the server with CX_STRICT_FALLBACK unset wrote a `cx: fell back:` line: ${off_log}'
	off_proc.signal_kill()
	off_proc.wait()

	// flag set: the same warm statement, then the fall-back statement sst_runs times
	mut proc, pgport, log := sst_serve(tmp, 'on', true)
	defer {
		proc.signal_kill()
	}
	mut c := sst_connect(pgport) or { panic('connect (on): ${err}') }
	w := sst_query(mut c, 'SELECT count(*) AS n FROM customers')
	assert w.error == '' && w.rows == [['${sst_rows}']], 'warm statement (on): ${w.rows} `${w.error}`'
	mut on_ms := []i64{}
	for k in 0 .. sst_runs {
		a := sst_query(mut c, sst_fallback)
		after := os.read_file(log) or { '' }
		println('strict-report (wire): `${sst_fallback}` answered in ${a.ms} ms (${a.rows.len} rows, error `${a.error}`); server alive ${proc.is_alive()}')
		assert a.error == '', 'the statement that falls back did not answer (${a.ms} ms): ${a.error}\n${after}'
		if k == 0 {
			// the line is on stderr when the FIRST answer returns
			assert after.contains('cx: fell back:'), 'no `cx: fell back:` line on the server stderr when the answer returned — the statement did not fall back on this kit, the test cannot tell (pick a statement no kernel takes): ${after}'
		}
		mut got := a.rows.map(it.join('|'))
		got.sort()
		assert got == ['3|n3', '5|n5'], 'the walker answer: ${a.rows}'
		assert proc.is_alive(), 'the server ended on a fall-back: ${after}'
		on_ms << a.ms
	}
	off_med := sst_median(off_ms)
	on_med := sst_median(on_ms)
	println('strict-report normal time: off ${off_med} ms, on ${on_med} ms (bar: on <= 3 x off + 100 ms)')
	assert on_med <= 3 * off_med + 100, 'the statement that falls back answered in ${on_med} ms median with the flag set, ${off_med} ms unset (bar: on <= 3 x off + 100 ms; off ${off_ms}, on ${on_ms})'
	// statement 2 on the same server and session
	b := sst_query(mut c, 'SELECT count(*) AS n FROM customers')
	assert b.error == '' && b.rows == [['${sst_rows}']], 'a second statement after the fall-back: ${b.rows} `${b.error}` (${b.ms} ms)'
	c.close() or {}
}
