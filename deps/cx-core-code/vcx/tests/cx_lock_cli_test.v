module main

import os
import testenv
import cx
import crypto.sha512
import encoding.base64
import net.mbedtls
import sync.stdatomic
import time

// Phase 2.18 — `cx lock` CLI subcommand tests.
//
// Drives the compiled `cx` binary as a subprocess to assert:
//
//   - `cx lock FILE.cx` writes a syntactically-valid cx.lock that
//     parses back through vcx/cx/lockfile_reader.v.
//   - The emitted lockfile carries one `[module]` entry per
//     distinct [?lib] resolver in the input.
//   - Bundled cx-stdlib imports resolve to :resolved "bundled:0.8.0".
//   - File-path imports resolve to :resolved equal to the resolver.
//   - HTTPS imports preserve :sri + :version from any prior lockfile.
//   - `cx lock --check` exits 0 when the lockfile is in sync.
//   - `cx lock --check` exits 1 when it has drifted.
//   - `cx lock --update NAME` refreshes only the named module.
//
// Cross-references:
// (lockfile + CLI).
//   - spec/03-approved/core/lockfile.md §3 + §4 (format + module entries).

fn cx_bin() string {
	return testenv.cx_bin()
}

fn tmp_project_dir(label string) string {
	d := os.join_path(os.temp_dir(), 'cx_lock_${label}_${os.getpid()}')
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn write_program(dir string, name string, content string) string {
	path := os.join_path(dir, name)
	os.write_file(path, content) or { panic(err) }
	return path
}

fn run_cx_lock(args []string) os.Result {
	cmd := '${cx_bin()} lock ${args.join(' ')}'
	return os.execute(cmd)
}

// ── 1. `cx lock FILE.cx` generates a cx.lock with bundled entry ──────────────

fn test_cx_lock_generates_bundled_stdlib_entry() {
	dir := tmp_project_dir('bundled')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx', '[?lib "cx-stdlib/strings"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	assert os.exists(lock_path), 'cx.lock not written'

	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.schema_version == '1'
	assert lf.modules.len == 1
	assert lf.modules[0].name == 'cx-stdlib/strings'
	assert lf.modules[0].resolved == 'bundled:0.8.0',
		'expected bundled:0.8.0, got ${lf.modules[0].resolved}'
}

// ── 2. File-path resolver lands in :resolved verbatim ────────────────────────

fn test_cx_lock_file_path_resolver_round_trip() {
	dir := tmp_project_dir('filepath')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx', '[?lib "./helpers.cx"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'

	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.modules.len == 1
	assert lf.modules[0].name == './helpers.cx'
	assert lf.modules[0].resolved == './helpers.cx'
}

// ── 3. Multiple [?lib]s in one source produce multiple entries ───────────────

fn test_cx_lock_multiple_libs() {
	dir := tmp_project_dir('multi')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx',
		'[?lib "cx-stdlib/strings"]\n[?lib "cx-stdlib/json"]\n[?lib "./local.cx"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'

	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.modules.len == 3, 'expected 3 modules, got ${lf.modules.len}'
}

// ── 4. Duplicate resolvers are de-duplicated ─────────────────────────────────

fn test_cx_lock_dedupes_repeated_libs() {
	dir := tmp_project_dir('dedupe')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx',
		'[?lib "cx-stdlib/strings"]\n[?lib "cx-stdlib/strings"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0
	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.modules.len == 1, 'expected dedup, got ${lf.modules.len}'
}

// ── 5. --check exits 0 when in sync ──────────────────────────────────────────

fn test_cx_lock_check_in_sync() {
	dir := tmp_project_dir('check-sync')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx', '[?lib "cx-stdlib/strings"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	// Generate first.
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0
	// Then --check.
	r2 := run_cx_lock(['--check', '--output', lock_path, src])
	assert r2.exit_code == 0, '--check expected 0 in sync, got ${r2.exit_code}: ${r2.output}'
}

// ── 6. --check exits 1 when drift detected ───────────────────────────────────

fn test_cx_lock_check_drift() {
	dir := tmp_project_dir('check-drift')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx', '[?lib "cx-stdlib/strings"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0
	// Add a second lib without re-running cx lock — cx.lock now drifts.
	os.write_file(src, '[?lib "cx-stdlib/strings"]\n[?lib "cx-stdlib/json"]\n') or {
		panic(err)
	}
	r2 := run_cx_lock(['--check', '--output', lock_path, src])
	assert r2.exit_code == 1, '--check expected 1 on drift, got ${r2.exit_code}'
}

// ── 7. SRI shape preserved across re-lock for HTTPS entries ──────────────────

fn test_cx_lock_preserves_https_sri_across_rerun() {
	dir := tmp_project_dir('https-sri')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx', '[?lib "https://example.com/lib.zip"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	// Hand-seed cx.lock with a fake SRI: a row that already carries its sri
	// is kept and NOT fetched again (preserve-not-clobber; example.com is
	// never contacted — cx-core-code#348 fetches only unpinned rows).
	seed := '[cx.lock version="1"
  [modules
    [module name="https://example.com/lib.zip"
      resolved="https://example.com/lib.zip"
      version="1.2.3"
      sri="sha384-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]]]
'
	os.write_file(lock_path, seed) or { panic(err) }
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.modules.len == 1
	if sri := lf.modules[0].integrity {
		assert sri.starts_with('sha384-'), 'sri preserved: ${sri}'
	} else {
		assert false, 'sri not preserved'
	}
	if v := lf.modules[0].version {
		assert v == '1.2.3'
	} else {
		assert false, 'version not preserved'
	}
}

// ── 8. --update NAME refreshes the named module only ────────────────────────

fn test_cx_lock_update_named_only() {
	dir := tmp_project_dir('update')
	defer { os.rmdir_all(dir) or {} }
	src := write_program(dir, 'app.cx',
		'[?lib "cx-stdlib/strings"]\n[?lib "./local.cx"]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	// Initial lock.
	r := run_cx_lock(['--output', lock_path, src])
	assert r.exit_code == 0
	// Reset cx.lock to a stale shape — pretend strings was at an older
	// bundled version — then run --update on the local resolver. The
	// stdlib entry should be left as-is.
	stale := '[cx.lock version="1"
  [modules
    [module name="cx-stdlib/strings" resolved="bundled:0.7.9"]
    [module name="./local.cx" resolved="./local.cx"]]]
'
	os.write_file(lock_path, stale) or { panic(err) }
	r2 := run_cx_lock(['--update', './local.cx', '--output', lock_path, src])
	assert r2.exit_code == 0, 'update failed: ${r2.output}'
	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	// Stale strings entry preserved (per --update contract).
	mut found_strings := false
	mut found_local := false
	for ml in lf.modules {
		if ml.name == 'cx-stdlib/strings' {
			assert ml.resolved == 'bundled:0.7.9',
				'--update should not touch strings; got resolved=${ml.resolved}'
			found_strings = true
		}
		if ml.name == './local.cx' {
			found_local = true
		}
	}
	assert found_strings && found_local
}

// ── 9. https://github.com/cx-home/cx-core-code/issues/348 — cx lock fetches ──
//
// A loopback TLS server (the http_tls_client_cert_test.v fixture certificate:
// issued to localhost, self-signed, trusted here through SSL_CERT_FILE) serves
// one library file, read from disk on every GET so a test can change the
// "remote" file. cx lock fetches each https row with no sri and writes the
// sha384 sri of the bytes; a second run changes nothing (and fetches nothing);
// a remote file that changed after the lock is refused at load with CXER0209.

const lk_cert = '-----BEGIN CERTIFICATE-----
MIIDzjCCAragAwIBAgIURITvxrUu/bAvvq7QGmqJfD4cs7UwDQYJKoZIhvcNAQEL
BQAwTzELMAkGA1UEBhMCVVMxEzARBgNVBAgMCkNhbGlmb3JuaWExFzAVBgNVBAoM
DmN4IGNvbmZvcm1hbmNlMRIwEAYDVQQDDAlsb2NhbGhvc3QwIBcNMjYwOTExMDcy
ODI4WhgPMjA3NjA4MjkwNzI4MjhaME8xCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApD
YWxpZm9ybmlhMRcwFQYDVQQKDA5jeCBjb25mb3JtYW5jZTESMBAGA1UEAwwJbG9j
YWxob3N0MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEArrj6xT6QL6/y
0OABBrXO9iiOehaileFksnuMm3x4f3uqOQAG+3zb4cmoLAP40So8dp6+9nm4SaF4
RybSShe89QSoa2H26zj3PmrgrO8g9V69FCmhltvzZzFHiOFDLa59jqlkfiCPdzNW
zJxPEPOQ4XnQ1GvpaZOXyS09GDkVSo5vRZblkaXLuOde27WBvexw7uH/6kaXgn4P
lKT+YOtPCGqXv665UZTVveJ7b14PzWbULXGzRkJ+BCQahrNIXmu4nObiyJj5Aa1G
ZVFuuApbSty/2U223gs3CVEB89lCGTI19CdbXM2cmysze8wG6aOR2J5AJCMuYNKL
rD6QgAprewIDAQABo4GfMIGcMB0GA1UdDgQWBBRlv40cMq/INMF0hN3ACTnht0U2
XTAfBgNVHSMEGDAWgBRlv40cMq/INMF0hN3ACTnht0U2XTAPBgNVHRMBAf8EBTAD
AQH/MA4GA1UdDwEB/wQEAwICpDAdBgNVHSUEFjAUBggrBgEFBQcDAQYIKwYBBQUH
AwIwGgYDVR0RBBMwEYIJbG9jYWxob3N0hwR/AAABMA0GCSqGSIb3DQEBCwUAA4IB
AQAe7isFtrqfKJsKkrNM/xjPibViM/QhuOSi4nphSQ6R4xNBbXKiEKyIeqJBpdxf
J/V5TyCRHuJta9byKYlARoVigMCWgZHpZlvJMP/2GnU2asFKK3obYwcRDdAECmqC
QWqufVEm0F0Fm5pRir6h9gMfdc/Rr2cRgFAUB3GycfaP223Nbjh/wV/bXObkatx1
wBJHVM6cvuqqQoX8Qiax5L92Wln7k9vWQaTUqOSGemA0GRHcVM6ZbIHzjpS7fhV4
Q0alPB8cfUHCvffdcdTe/dTY93CFjYsSnSigrBFccawRUtBzVvNXpCVI0enlN3mv
g0Nh55w51p5ImOb51Bpm85dd
-----END CERTIFICATE-----
'
const lk_key = '-----BEGIN PRIVATE KEY-----
MIIEvwIBADANBgkqhkiG9w0BAQEFAASCBKkwggSlAgEAAoIBAQCuuPrFPpAvr/LQ
4AEGtc72KI56FqKV4WSye4ybfHh/e6o5AAb7fNvhyagsA/jRKjx2nr72ebhJoXhH
JtJKF7z1BKhrYfbrOPc+auCs7yD1Xr0UKaGW2/NnMUeI4UMtrn2OqWR+II93M1bM
nE8Q85DhedDUa+lpk5fJLT0YORVKjm9FluWRpcu4517btYG97HDu4f/qRpeCfg+U
pP5g608Iape/rrlRlNW94ntvXg/NZtQtcbNGQn4EJBqGs0hea7ic5uLImPkBrUZl
UW64CltK3L/ZTbbeCzcJUQHz2UIZMjX0J1tczZybKzN7zAbpo5HYnkAkIy5g0ous
PpCACmt7AgMBAAECggEAGr7WJDtfdu1IDhE8Fvrdo3Cx3p54ZNkLwQaIj4SOLXWQ
qQkICJckUXu88n/pJpuAhefm83POcfb1om6e4higJCGCZm2ojnk536QcoFw6f1Tx
PJTi12Tz7Wftu1ZAIk4DikMDzwrM60JAlzGWKNIf62PqQ5oBMNgW9ASoxXx3deH2
oRihkQ7HdB72y2cFmQlXELEncgcPdScXi86gXpuWfs5gM6bTUlSCLf8X/8IZtrdU
Mdlt2/hy6Vy9szb15n2sHUEyiFe97pAnup6K/Nr7fZWQLCkRgQ+U/2Pu3zk8GaSR
OMZFWgG3FsRTCzPFLkOeittujg0jIW+C4AoGPQTKAQKBgQDsQOm+ZyLKi8OPidDq
iESX25o34d28WM+A3YcVDNt7R8wjHU0lh8vHPdKmfFqsEO9F/bxsP6hVIC+HvXui
csOEiXDe8VSq0KMnUaNfmrj3Lb1784UYqEpGDUpOyQZpAdgvJpzVmlIp3IxcCcHN
5kehvgymbfkxHZqavMjfECg8sQKBgQC9U37yqEHeZbqZkaR2i2ykjsiYLmtEmWMb
gKgDHxY6yRGeowS3fAKCzMncU+3qqAaWhrw50paDfEH4Cz3yvqdSAsog/pvtrGSa
G0cGqGTGs8FqO7KhN8R2HUdBLD/7UH7nbqA1uiLSEZ7/4Ov/zNTfz5i1pE8dJVh+
n+vwIm9F6wKBgQCF6hWUU6mo3agwCJJfHnajDVtRKboiNMUJ6ofTKsKOEphnnwhH
qb2cZjKtI/fRaJf4OGdBhKPJ/MB0VLdr0Vl6Gt3bwTeYy0Jv2xqb6nvFwCuTwulC
nMHdC1N/bPsxMlZ0A5MKkLrZ96Wn1fAA4fLgf3V0MQn7CSjFZRUHO4VTQQKBgQCO
FzY1pDYbVbogO4B1P9q//jFqlZwIFh6dq4dtIE2svO8uYibOFpJD3LK7W3o6HPUk
z+ZAd15jPES+hqFtp80n7dQJw0z/qdyvFD3QL13DC3Hj6v37pUEbbInnzfAPC7DS
vOIcsKAljPgKDqLQjshNWR7BZJnDxB2QmzGWPiHJFQKBgQC0piJBueIrCI1fS/2n
x394zQmxSlSALSmG3RBwB+oGPIPVWAu6aPeCSeY7ePNQoJCmroQA9TAeWbdhByzu
DBYznmeB4vdM3iX6O9mZtszilnnHd6upre+aK4s32k3U+IhJkIszZNNEkPJrKKgS
zdGKXN+sDlSQdAKOCjtgnUWPyA==
-----END PRIVATE KEY-----
'

struct LkSrv {
mut:
	sl      &mbedtls.SSLListener = unsafe { nil }
	port    int
	body    string // path of the served file
	gets    u64
	stopped bool
}

fn lk_srv_start(body_path string) &LkSrv {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   lk_cert
		cert_key:               lk_key
		in_memory_verification: true
	}) or { panic('listen tls: ${err}') }
	mut s := &LkSrv{
		sl:   l
		body: body_path
	}
	s.port = int((l.addr() or { panic('addr: ${err}') }).port() or { panic('port') })
	spawn lk_srv_loop(mut s)
	return s
}

fn lk_srv_loop(mut s LkSrv) {
	for {
		mut c := s.sl.accept() or {
			if s.stopped {
				return
			}
			time.sleep(5 * time.millisecond)
			continue
		}
		if s.stopped {
			c.shutdown() or {}
			return
		}
		lk_srv_conn(mut s, mut c)
	}
}

fn lk_srv_conn(mut s LkSrv, mut c mbedtls.SSLConn) {
	mut req := []u8{}
	for !req.bytestr().contains('\r\n\r\n') {
		mut tmp := []u8{len: 4096}
		n := c.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
		req << tmp[..n]
	}
	if req.bytestr().starts_with('GET ') {
		stdatomic.add_u64(&s.gets, 1)
	}
	// a directory body serves the file the request path names under it (the
	// two-deep library tests, https://github.com/cx-home/cx-core-code/issues/357)
	mut file := s.body
	if os.is_dir(s.body) {
		path := req.bytestr().all_after('GET ').all_before(' ').all_before('?')
		file = os.join_path(s.body, path.trim_left('/'))
	}
	body := os.read_file(file) or { '' }
	c.write_string('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}') or {}
	c.close_notify()
	c.shutdown() or {}
}

fn (mut s LkSrv) stop() {
	if s.stopped {
		return
	}
	s.stopped = true
	s.sl.shutdown() or {}
}

fn lk_sri(content string) string {
	return 'sha384-${base64.encode(sha512.sum384(content.bytes())[..])}'
}

// lk_env answers the env prefix every child runs under: the fixture CA as the
// trust store and a private module cache.
fn lk_env(dir string, cache string) string {
	return 'SSL_CERT_FILE=${os.quoted_path(os.join_path(dir, 'ca.pem'))} CX_MODULE_CACHE=${os.quoted_path(cache)}'
}

fn lk_project(label string) (string, string, string) {
	dir := tmp_project_dir(label)
	os.write_file(os.join_path(dir, 'ca.pem'), lk_cert) or { panic(err) }
	lib := os.join_path(dir, 'remote-greet.cx')
	os.write_file(lib, '[?def greet scope=public () "lock-ok-348"]\n') or { panic(err) }
	cache := os.join_path(dir, 'cache')
	return dir, lib, cache
}

fn test_cx_lock_fetches_https_library_and_writes_its_sri() {
	dir, lib, cache := lk_project('fetch')
	defer { os.rmdir_all(dir) or {} }
	mut srv := lk_srv_start(lib)
	defer { srv.stop() }
	url := 'https://localhost:${srv.port}/greet.cx'
	src := write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n[\$g:greet]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	assert !r.output.contains('warning'), 'no placeholder warning once the row is fetched: ${r.output}'
	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.modules.len == 1
	assert lf.modules[0].name == url
	assert lf.modules[0].resolved == url
	want := lk_sri(os.read_file(lib) or { panic(err) })
	if sri := lf.modules[0].integrity {
		assert sri == want, 'sri ${sri} != sha384 of the served bytes ${want}'
	} else {
		assert false, 'cx lock wrote no sri for an https library'
	}
	assert stdatomic.load_u64(&srv.gets) == 1, 'one GET for one row'
	// The fetched bytes are cached under (url, sri): the run that follows the
	// lock needs no network grant and no server.
	srv.stop()
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} app.cx')
	assert run.exit_code == 0, 'run after lock failed: ${run.output}'
	assert run.output.contains('lock-ok-348'), 'run output: ${run.output}'
}

fn test_cx_lock_second_run_changes_nothing() {
	dir, lib, cache := lk_project('idem')
	defer { os.rmdir_all(dir) or {} }
	mut srv := lk_srv_start(lib)
	defer { srv.stop() }
	url := 'https://localhost:${srv.port}/greet.cx'
	src := write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n[?lib "cx-stdlib/strings"]\n[\$g:greet]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	cmd := '${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}'
	r1 := os.execute(cmd)
	assert r1.exit_code == 0, 'first cx lock failed: ${r1.output}'
	first := os.read_file(lock_path) or { panic(err) }
	assert first.contains('sri="sha384-'), 'first run wrote the sri: ${first}'
	gets := stdatomic.load_u64(&srv.gets)
	r2 := os.execute(cmd)
	assert r2.exit_code == 0, 'second cx lock failed: ${r2.output}'
	second := os.read_file(lock_path) or { panic(err) }
	assert second == first, 'second run changed cx.lock:\n${first}\n---\n${second}'
	assert stdatomic.load_u64(&srv.gets) == gets, 'a pinned row is not fetched again'
	// --check agrees, and never fetches.
	r3 := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --check --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r3.exit_code == 0, 'cx lock --check after lock: ${r3.output}'
	assert stdatomic.load_u64(&srv.gets) == gets
}

fn test_cx_lock_changed_remote_file_refused_at_load_cxer0209() {
	dir, lib, cache := lk_project('changed')
	defer { os.rmdir_all(dir) or {} }
	mut srv := lk_srv_start(lib)
	defer { srv.stop() }
	url := 'https://localhost:${srv.port}/greet.cx'
	src := write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n[\$g:greet]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	locked := os.read_file(lock_path) or { panic(err) }
	// Control: with an empty cache the unchanged file is fetched live at load,
	// verifies against the sri cx lock wrote, and runs.
	live := os.join_path(dir, 'cache-live')
	ok := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, live)} ${cx_bin()} --allow-net=localhost:${srv.port} --allow-env app.cx')
	assert ok.exit_code == 0, 'the unchanged remote file must load live: ${ok.output}'
	assert ok.output.contains('lock-ok-348'), 'live run output: ${ok.output}'
	// The remote file changes after the lock.
	os.write_file(lib, '[?def greet scope=public () "changed-upstream"]\n') or { panic(err) }
	// cx lock does not follow it: the lock is the source of truth.
	r2 := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r2.exit_code == 0, 'second cx lock failed: ${r2.output}'
	assert (os.read_file(lock_path) or { panic(err) }) == locked, 'cx lock re-pinned a changed remote file'
	// A load with an empty cache fetches the changed bytes and refuses them.
	fresh := os.join_path(dir, 'cache-fresh')
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, fresh)} ${cx_bin()} --allow-net=localhost:${srv.port} --allow-env app.cx')
	assert run.exit_code != 0, 'a changed remote file must not load: ${run.output}'
	assert run.output.contains('CXER0209'), 'expected CXER0209, got: ${run.output}'
	assert !run.output.contains('changed-upstream')
	if os.exists(fresh) {
		assert (os.ls(fresh) or { []string{} }).len == 0, 'mismatched bytes are never cached'
	}
	// --update NAME re-pins it on purpose.
	r3 := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --update ${url} --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r3.exit_code == 0, 'cx lock --update failed: ${r3.output}'
	repinned := os.read_file(lock_path) or { panic(err) }
	assert repinned.contains(lk_sri(os.read_file(lib) or { panic(err) })), 'update wrote the new sri: ${repinned}'
}

fn test_cx_lock_unreachable_https_library_writes_nothing() {
	dir, _, cache := lk_project('unreach')
	defer { os.rmdir_all(dir) or {} }
	// A port nothing listens on (bind, read the port, close).
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   lk_cert
		cert_key:               lk_key
		in_memory_verification: true
	}) or { panic('listen tls: ${err}') }
	port := int((l.addr() or { panic('addr: ${err}') }).port() or { panic('port') })
	l.shutdown() or {}
	url := 'https://localhost:${port}/greet.cx'
	src := write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r.exit_code == 2, 'a failed fetch exits 2: ${r.exit_code} ${r.output}'
	assert r.output.contains('cannot fetch'), r.output
	assert !os.exists(lock_path), 'no lockfile written when a fetch fails'
}

fn test_cx_lock_check_refuses_unpinned_https_row() {
	dir, _, _ := lk_project('check-unpinned')
	defer { os.rmdir_all(dir) or {} }
	url := 'https://localhost:1/greet.cx'
	src := write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	os.write_file(lock_path, '[cx.lock version="1"\n  [modules\n    [module name="${url}" resolved="${url}"]]]\n') or { panic(err) }
	r := run_cx_lock(['--check', '--output', lock_path, src])
	assert r.exit_code == 1, 'an https row with no sri is drift: ${r.output}'
	assert r.output.contains('has no sri'), r.output
}

fn test_cx_lock_fetches_a_registered_name_the_lock_maps_to_https() {
	dir, lib, cache := lk_project('registered')
	defer { os.rmdir_all(dir) or {} }
	mut srv := lk_srv_start(lib)
	defer { srv.stop() }
	url := 'https://localhost:${srv.port}/greet.cx'
	src := write_program(dir, 'app.cx', '[?lib "acme/greet" as=g]\n[\$g:greet]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	// The user maps the registered name to its https home; cx lock pins it.
	os.write_file(lock_path, '[cx.lock version="1"\n  [modules\n    [module name="acme/greet" resolved="${url}"]]]\n') or { panic(err) }
	r := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	assert lf.modules.len == 1
	assert lf.modules[0].name == 'acme/greet'
	assert lf.modules[0].resolved == url
	want := lk_sri(os.read_file(lib) or { panic(err) })
	if sri := lf.modules[0].integrity {
		assert sri == want
	} else {
		assert false, 'no sri for a registered name mapped to https'
	}
	srv.stop()
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} app.cx')
	assert run.exit_code == 0, 'run after lock failed: ${run.output}'
	assert run.output.contains('lock-ok-348'), 'run output: ${run.output}'
}

// ── https://github.com/cx-home/cx-core-code/issues/357 — the lockfile leftovers ──

// lk_dead_port answers a port nothing listens on (bind, read the port, close).
fn lk_dead_port() int {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   lk_cert
		cert_key:               lk_key
		in_memory_verification: true
	}) or { panic('listen tls: ${err}') }
	port := int((l.addr() or { panic('addr: ${err}') }).port() or { panic('port') })
	l.shutdown() or {}
	return port
}

// (1) lockfile.md §2: the lockfile sits in the same directory as the
// program's top-level .cx file. A program run from another directory reads
// the cx.lock beside it — and not one in the working directory.
fn test_run_reads_cx_lock_beside_the_program_not_the_working_directory() {
	dir, lib, cache := lk_project('beside')
	defer { os.rmdir_all(dir) or {} }
	mut srv := lk_srv_start(lib)
	defer { srv.stop() }
	url := 'https://localhost:${srv.port}/greet.cx'
	f := os.join_path(dir, 'f')
	os.mkdir_all(f) or { panic(err) }
	src := write_program(f, 'app.cx', '[?lib "${url}" as=g]\n[\$g:greet]\n')
	lock_path := os.join_path(f, 'cx.lock')
	// `cx lock f/app.cx` from the parent writes the lockfile beside the
	// program, where the run reads it — not into the working directory.
	r := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} lock f/app.cx')
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	assert os.exists(lock_path), 'cx lock f/app.cx writes f/cx.lock'
	assert !os.exists(os.join_path(dir, 'cx.lock')), 'cx lock f/app.cx writes no ./cx.lock'
	srv.stop()
	// From the parent directory, by a relative path: the cached bytes load
	// through the pin beside the program, no net grant needed.
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} f/app.cx')
	assert run.exit_code == 0, 'a program run from another directory reads the cx.lock beside it: ${run.output}'
	assert run.output.contains('lock-ok-348'), 'run output: ${run.output}'
	// From an unrelated directory, by an absolute path.
	elsewhere := os.join_path(dir, 'elsewhere')
	os.mkdir_all(elsewhere) or { panic(err) }
	run2 := os.execute('cd ${os.quoted_path(elsewhere)} && ${lk_env(dir, cache)} ${cx_bin()} ${os.quoted_path(src)}')
	assert run2.exit_code == 0, 'absolute path from another directory: ${run2.output}'
	assert run2.output.contains('lock-ok-348'), 'run output: ${run2.output}'
	// The same cx.lock moved to the working directory is not the program's.
	os.mv(lock_path, os.join_path(dir, 'cx.lock')) or { panic(err) }
	run3 := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} f/app.cx')
	assert run3.exit_code != 0, 'a cx.lock in the working directory pins nothing for f/app.cx: ${run3.output}'
	assert run3.output.contains('CXER0211'), 'expected CXER0211 (no pin beside the program), got: ${run3.output}'
}

// (2a) a pinned https library whose host is down, net granted: the load
// refuses with the fetch-failure code, not the import-cycle code.
fn test_library_fetch_that_fails_at_load_reads_cxer0219_not_cxer0210() {
	dir, _, _ := lk_project('fetchfail')
	defer { os.rmdir_all(dir) or {} }
	port := lk_dead_port()
	url := 'https://localhost:${port}/greet.cx'
	write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n[\$g:greet]\n')
	sri := lk_sri('[?def greet scope=public () "never-served"]\n')
	os.write_file(os.join_path(dir, 'cx.lock'), '[cx.lock version="1"\n  [modules\n    [module name="${url}" resolved="${url}"\n      sri="${sri}"]]]\n') or { panic(err) }
	empty := os.join_path(dir, 'cache-empty')
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, empty)} ${cx_bin()} --allow-net=localhost:${port} --allow-env app.cx')
	assert run.exit_code != 0, 'a fetch of a down host must refuse: ${run.output}'
	assert run.output.contains('CXER0219'), 'expected CXER0219 E_LIB_FETCH_FAILED, got: ${run.output}'
	assert !run.output.contains('CXER0210'), 'CXER0210 is the import-cycle code: ${run.output}'
	assert run.output.contains(url), 'the refusal names the address: ${run.output}'
}

// (2b) the same library with no net grant — and with a net grant scoped to
// another host — refuses with the capability code CXER0271, not CXER0210.
fn test_library_fetch_with_net_denied_reads_cxer0271_not_cxer0210() {
	dir, _, _ := lk_project('fetchdeny')
	defer { os.rmdir_all(dir) or {} }
	port := lk_dead_port()
	url := 'https://localhost:${port}/greet.cx'
	write_program(dir, 'app.cx', '[?lib "${url}" as=g]\n[\$g:greet]\n')
	sri := lk_sri('[?def greet scope=public () "never-served"]\n')
	os.write_file(os.join_path(dir, 'cx.lock'), '[cx.lock version="1"\n  [modules\n    [module name="${url}" resolved="${url}"\n      sri="${sri}"]]]\n') or { panic(err) }
	empty := os.join_path(dir, 'cache-empty')
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, empty)} ${cx_bin()} --allow-env app.cx')
	assert run.exit_code != 0, 'a fetch with no net grant must refuse: ${run.output}'
	assert run.output.contains('CXER0271'), 'expected CXER0271 (net denied), got: ${run.output}'
	assert !run.output.contains('CXER0210'), 'CXER0210 is the import-cycle code: ${run.output}'
	scoped := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, empty)} ${cx_bin()} --allow-net=example.invalid:443 --allow-env app.cx')
	assert scoped.exit_code != 0, 'a net grant for another host must refuse: ${scoped.output}'
	assert scoped.output.contains('CXER0271'), 'expected CXER0271 (host not granted), got: ${scoped.output}'
	assert !scoped.output.contains('CXER0210'), 'CXER0210 is the import-cycle code: ${scoped.output}'
}

// (3) lockfile.md §1: every transitive https module reachable from the
// program has a row. `cx lock` follows a fetched library's own [?lib] lines
// (and a local path-form library's), pins what they reach, and the program
// then loads two deep from the cache with no net grant.
fn test_cx_lock_pins_the_https_library_a_fetched_library_imports() {
	dir := tmp_project_dir('twodeep')
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'ca.pem'), lk_cert) or { panic(err) }
	www := os.join_path(dir, 'www')
	os.mkdir_all(www) or { panic(err) }
	cache := os.join_path(dir, 'cache')
	mut srv := lk_srv_start(www)
	defer { srv.stop() }
	url_a := 'https://localhost:${srv.port}/a.cx'
	url_b := 'https://localhost:${srv.port}/b.cx'
	os.write_file(os.join_path(www, 'b.cx'), '[?def word scope=public () "two-deep-357"]\n') or { panic(err) }
	os.write_file(os.join_path(www, 'a.cx'), '[?lib "${url_b}" as=b]\n[?def greet scope=public () [\$b:word]]\n') or { panic(err) }
	src := write_program(dir, 'app.cx', '[?lib "${url_a}" as=a]\n[\$a:greet]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	cmd := '${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}'
	r := os.execute(cmd)
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	lf := cx.read_lockfile(lock_path) or {
		assert false, 'parse failure: ${err}'
		return
	}
	mut rows := map[string]string{}
	for ml in lf.modules {
		rows[ml.name] = ml.integrity or { '' }
	}
	assert url_a in rows, 'row for the direct library: ${rows}'
	assert url_b in rows, 'row for the library the fetched library imports: ${rows}'
	assert rows[url_a] == lk_sri(os.read_file(os.join_path(www, 'a.cx')) or { panic(err) })
	assert rows[url_b] == lk_sri(os.read_file(os.join_path(www, 'b.cx')) or { panic(err) })
	// A second run changes nothing and fetches nothing; --check agrees.
	first := os.read_file(lock_path) or { panic(err) }
	gets := stdatomic.load_u64(&srv.gets)
	r2 := os.execute(cmd)
	assert r2.exit_code == 0, 'second cx lock failed: ${r2.output}'
	assert (os.read_file(lock_path) or { panic(err) }) == first, 'second run changed cx.lock'
	assert stdatomic.load_u64(&srv.gets) == gets, 'pinned rows are not fetched again'
	r3 := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --check --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r3.exit_code == 0, 'cx lock --check after lock: ${r3.output}'
	srv.stop()
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} app.cx')
	assert run.exit_code == 0, 'two-deep run after lock failed: ${run.output}'
	assert run.output.contains('two-deep-357'), 'run output: ${run.output}'
	// --check names the row a fetched library needs and the lockfile lacks.
	os.write_file(lock_path, '[cx.lock version="1"\n  [modules\n    [module name="${url_a}" resolved="${url_a}"\n      sri="${rows[url_a]}"]]]\n') or { panic(err) }
	r4 := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --check --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r4.exit_code == 1, 'a transitive https library with no row is drift: ${r4.output}'
}

fn test_cx_lock_pins_the_https_library_a_local_library_imports() {
	dir := tmp_project_dir('localdeep')
	defer { os.rmdir_all(dir) or {} }
	os.write_file(os.join_path(dir, 'ca.pem'), lk_cert) or { panic(err) }
	www := os.join_path(dir, 'www')
	os.mkdir_all(www) or { panic(err) }
	cache := os.join_path(dir, 'cache')
	mut srv := lk_srv_start(www)
	defer { srv.stop() }
	url_b := 'https://localhost:${srv.port}/b.cx'
	os.write_file(os.join_path(www, 'b.cx'), '[?def word scope=public () "local-deep-357"]\n') or { panic(err) }
	sub := os.join_path(dir, 'lib')
	os.mkdir_all(sub) or { panic(err) }
	os.write_file(os.join_path(sub, 'helpers.cx'), '[?lib "${url_b}" as=b]\n[?def greet scope=public () [\$b:word]]\n') or { panic(err) }
	src := write_program(dir, 'app.cx', '[?lib "./lib/helpers.cx" as=h]\n[\$h:greet]\n')
	lock_path := os.join_path(dir, 'cx.lock')
	r := os.execute('${lk_env(dir, cache)} ${cx_bin()} lock --output ${os.quoted_path(lock_path)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, 'cx lock failed: ${r.output}'
	text := os.read_file(lock_path) or { panic(err) }
	assert text.contains('name="${url_b}"'), 'row for the https library a local library imports: ${text}'
	srv.stop()
	run := os.execute('cd ${os.quoted_path(dir)} && ${lk_env(dir, cache)} ${cx_bin()} --allow-read app.cx')
	assert run.exit_code == 0, 'run after lock failed: ${run.output}'
	assert run.output.contains('local-deep-357'), 'run output: ${run.output}'
}

// (4) lockfile.md §4.2 (DEFERRED, RULED: R5.16): a registered name whose row
// resolves to a file path is refused CXER0213 — the loader resolves a
// registered name through an https row or the bundled registry only.
fn test_registered_name_with_a_file_path_row_is_refused_cxer0213() {
	dir := tmp_project_dir('r516')
	defer { os.rmdir_all(dir) or {} }
	write_program(dir, 'x.cx', '[?def hello scope=public () "path-row-read"]\n')
	write_program(dir, 'app.cx', '[?lib "acme/x" as=x]\n[\$x:hello]\n')
	os.write_file(os.join_path(dir, 'cx.lock'), '[cx.lock version="1"\n  [modules\n    [module name="acme/x" resolved="./x.cx"]]]\n') or { panic(err) }
	run := os.execute('cd ${os.quoted_path(dir)} && ${cx_bin()} --allow-read app.cx')
	assert run.exit_code == 1, 'a registered name with a file-path row is refused: ${run.exit_code} ${run.output}'
	assert run.output.contains('CXER0213'), 'expected CXER0213, got: ${run.output}'
	assert !run.output.contains('path-row-read'), 'the file the row names is not read: ${run.output}'
}
