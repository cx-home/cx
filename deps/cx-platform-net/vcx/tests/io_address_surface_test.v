module main

import os
import cxnet
import testenv
import xap as _

// io_address_surface_test.v — DESIGN-2125 piece P2 read THROUGH io's own calls
// (https://github.com/cx-home/cx-private/issues/2125#issuecomment-7447330629
// §3.4 / §3.5 / §4 row P2): the 42 cells of io_carriers_hermetic_test.v, each
// a cx program run by the cx this tree builds, whose call text is the same in
// every column — only the root it is handed differs: a local directory, then
// sftp://, ftp:// and ftps:// on the in-binary test servers booted HERE.
//
//   Grid S — read, write, update, append, stat, exists, remove, rename,
//            list-dir, make-dir: each remote column answers what the local
//            column answers for the same program (30 cells);
//   Grid E — missing file, no permission, read-only source, refused: each
//            remote column answers the ONE io code of §3.5 (12 cells).
//
// The net line adds the http, https and s3 columns (in-binary http file
// server, in-memory S3 double): read / write / update of Grid S (http
// 6 cells, s3 3) and the four Grid E situations (http 8, s3 4).
//
// The binding is said once per root with io:bind (§3.3) and the calls do not
// change. Numbers land in IO_ADDRESS_GRID_OUT (a passing V test prints
// nothing). Loopback only: --allow-net=127.0.0.1, and read / write for the
// local column's directory.

const payload_text = 'id,qty\n1,2\n'
const payload_bytes = [u8(0), 1, 2, 0xff, 0xfe, `\r`, `\n`, 0x80, `x`]

struct Root {
	name string
	root string // the address (or local path) the programs are handed
	bind string // the io:bind form for it, '' for the local column
mut:
	file_fn fn (string) ?[]u8 = unsafe { nil }
}

struct Cell {
	grid string
	form string
	call string
	ok   bool
	got  string
}

fn run_cx(name string, prog string, grant string) string {
	p := os.join_path(os.temp_dir(), 'cx_ioaddr_${os.getpid()}_${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	r := os.execute('${testenv.cx_bin()} ${grant} ${p}')
	return r.output.trim_space()
}

// the cells: one program body each, `R` the root. The same text runs in
// every column.
const s_cells = [
	['read',
		"[probe [t [\$io:read-file 'R/in/orders-1.csv']] [b [\$io:read-file-bytes 'R/in/blob.bin']]]"],
	['write',
		"[?let [= \$w [\$io:write-file-bytes 'R/out/new.bin' [\$io:read-file-bytes 'R/in/blob.bin']]] [= \$w2 [\$io:write-file 'R/out/new.bin' 'second']] [probe [w \$w] [w2 \$w2] [after [\$io:read-file 'R/out/new.bin']]]]"],
	['update',
		"[?let [= \$st [\$io:stat 'R/in/orders-2.csv']] [= \$u [\$io:update-file 'R/in/orders-2.csv' 'id,qty\n3,5\n' {if-version: \$st@version}]] [probe [u \$u] [after [\$io:read-file 'R/in/orders-2.csv']]]]"],
	['append',
		"[?let [= \$a [\$io:append-file 'R/log/a.log' 'two\n']] [= \$n [\$io:append-file 'R/log/new.log' 'first\n']] [probe [a \$a] [n \$n] [after [\$io:read-file 'R/log/a.log']] [new [\$io:read-file 'R/log/new.log']]]]"],
	['stat',
		"[?let [= \$s [\$io:stat 'R/in/orders-1.csv']] [probe [size \$s@size] [file \$s@is-file] [dir [\$io:is-directory 'R/in']]]]"],
	['exists', "[probe [y [\$io:exists 'R/in/orders-1.csv']] [n [\$io:exists 'R/in/none.csv']]]"],
	['remove',
		"[?let [= \$r [\$io:remove 'R/tmp/gone.txt']] [probe [r \$r] [after [\$io:exists 'R/tmp/gone.txt']]]]"],
	['rename',
		"[?let [= \$a [\$io:rename 'R/tmp/from.txt' 'R/archive/to.txt']] [= \$b [\$io:rename 'R/tmp/over.txt' 'R/archive/to.txt']] [probe [a \$a] [b \$b] [after [\$io:read-file 'R/archive/to.txt']] [from [\$io:exists 'R/tmp/from.txt']]]]"],
	['list-dir', "[probe [names [?splice [\$sort [\$io:list-dir 'R/archive']]]]]"],
	['make-dir',
		"[?let [= \$m [\$io:make-dir 'R/made']] [probe [m \$m] [dir [\$io:is-directory 'R/made']]]]"],
]

// the error cells: program, and the io code every remote column answers
const e_cells = [
	['missing', "[\$io:read-file 'R/in/none.csv']", 'CXER3401'],
	['no-permission', "[\$io:read-file 'R/secret/keys.txt']", 'CXER3402'],
	['read-only', "[\$io:write-file 'RO/ro/x.csv' 'x']", 'CXER3415'],
	['refused', "[\$io:read-file 'DEAD/in/orders-1.csv']", 'CXER3416'],
]

// answer — the cell's own answer: each io:bind form prints its null first
fn answer(r Root, out string) string {
	mut lines := out.split_into_lines()
	mut binds := r.bind.count('[\$io:bind ')
	for binds > 0 && lines.len > 0 && lines[0].trim_space() == 'null' {
		lines.delete(0)
		binds--
	}
	return lines.join('\n')
}

fn program(r Root, body string, ro string, dead string) string {
	b := body.replace('RO/', ro + '/').replace('DEAD/', dead + '/').replace('R/', r.root + '/')
	return "[?lib 'cx-stdlib/io']\n" + r.bind + b + '\n'
}

fn seed_local(dir string) {
	for p, d in {
		'in/orders-1.csv': payload_text.bytes()
		'in/orders-2.csv': 'id,qty\n3,4\n'.bytes()
		'in/blob.bin':     payload_bytes.clone()
		'log/a.log':       'one\n'.bytes()
		'tmp/gone.txt':    'bye\n'.bytes()
		'tmp/from.txt':    'from\n'.bytes()
		'tmp/over.txt':    'over\n'.bytes()
		'archive/old.csv': 'old\n'.bytes()
		'secret/keys.txt': 'k\n'.bytes()
	} {
		f := os.join_path(dir, p)
		os.mkdir_all(os.dir(f)) or { panic(err) }
		os.write_file_array(f, d) or { panic(err) }
	}
	os.mkdir_all(os.join_path(dir, 'archive', 'sub')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'out')) or { panic(err) }
}

fn sftp_root(dead_port int) (Root, Root, Root, int) {
	mut n := map[string]cxnet.SftpTestNodeSpec{}
	for p, d in {
		'in/orders-1.csv': payload_text.bytes()
		'in/orders-2.csv': 'id,qty\n3,4\n'.bytes()
		'in/blob.bin':     payload_bytes.clone()
		'log/a.log':       'one\n'.bytes()
		'tmp/gone.txt':    'bye\n'.bytes()
		'tmp/from.txt':    'from\n'.bytes()
		'tmp/over.txt':    'over\n'.bytes()
		'archive/old.csv': 'old\n'.bytes()
	} {
		n['/srv/drop/' + p] = cxnet.SftpTestNodeSpec{
			kind:  'file'
			data:  d
			mtime: 1789376400
		}
	}
	n['/srv/drop/archive/sub'] = cxnet.SftpTestNodeSpec{
		kind: 'dir'
	}
	n['/srv/drop/out'] = cxnet.SftpTestNodeSpec{
		kind: 'dir'
	}
	n['/srv/drop/secret/keys.txt'] = cxnet.SftpTestNodeSpec{
		kind:   'file'
		data:   'k\n'.bytes()
		status: 3
	}
	n['/srv/drop/ro'] = cxnet.SftpTestNodeSpec{
		kind:      'dir'
		read_only: true
	}
	srv, _ := cxnet.sftp_test_server_start([
		cxnet.SftpTestUserSpec{
			name:     'drop'
			password: 'pw'
		},
	], n) or { panic(err) }
	id := srv.id
	pre := 'sftp://127.0.0.1:${srv.port}/srv/drop'
	dead := 'sftp://127.0.0.1:${dead_port}/srv/drop'
	// the bare spelling of the credential: io:bind reads a bare word under
	// [?secret] as its text (core grant-first 6c7493432); ftp / ftps / s3 bind the quoted
	// spelling, so both are read
	rows := "user: 'drop', auth: [?secret pw]"
	bind :=
		"[\$io:bind '${pre}/' {${rows}, known-hosts: '127.0.0.1 ${srv.port} ${srv.algorithm} ${srv.fingerprint}'}]\n" +
		"[\$io:bind '${dead}/' {${rows}, known-hosts: '127.0.0.1 ${dead_port} ${srv.algorithm} ${srv.fingerprint}'}]\n"
	r := Root{
		name:    'sftp'
		root:    pre
		bind:    bind
		file_fn: fn [id] (p string) ?[]u8 {
			return cxnet.sftp_test_server_file(id, p)
		}
	}
	return r, Root{
		...r
		root: pre
	}, Root{
		...r
		root: dead
	}, id
}

fn ftp_root(name string, tls bool, mlst bool, cert string, key string, dead_port int) (Root, Root, Root, int) {
	mut n := map[string]cxnet.FtpTestNode{}
	for p, d in {
		'in/orders-1.csv': payload_text.bytes()
		'in/orders-2.csv': 'id,qty\n3,4\n'.bytes()
		'in/blob.bin':     payload_bytes.clone()
		'log/a.log':       'one\n'.bytes()
		'tmp/gone.txt':    'bye\n'.bytes()
		'tmp/from.txt':    'from\n'.bytes()
		'tmp/over.txt':    'over\n'.bytes()
		'archive/old.csv': 'old\n'.bytes()
		'secret/keys.txt': 'k\n'.bytes()
	} {
		n['/srv/drop/' + p] = cxnet.FtpTestNode{
			data:  d
			mtime: 1789376400
		}
	}
	for d in ['archive/sub', 'out', 'ro'] {
		n['/srv/drop/' + d] = cxnet.FtpTestNode{
			kind: 'dir'
		}
	}
	mut cfg := cxnet.FtpTestConfig{
		cert_pem:        cert
		key_pem:         key
		mlsd:            mlst
		unreadable:      ['/srv/drop/secret/keys.txt']
		read_only_users: ['viewer']
	}
	cfg.users['drop'] = 'pw'
	cfg.users['viewer'] = 'pw'
	srv := cxnet.ftp_test_server_start(cfg, n) or { panic(err) }
	id := srv.id
	scheme := if tls { 'ftps' } else { 'ftp' }
	pre := '${scheme}://127.0.0.1:${srv.port}/srv/drop'
	// the read-only account is a second binding of the same server: the
	// prefix names it by its own root, so the call text stays the same
	ro := '${scheme}://127.0.0.1:${srv.port}/srv/drop/ro'
	dead := '${scheme}://127.0.0.1:${dead_port}/srv/drop'
	tlsrows := if tls { ", ca: '${cert}', server-name: 'localhost'" } else { '' }
	bind := "[\$io:bind '${pre}/' {user: 'drop', auth: [?secret 'pw']${tlsrows}}]\n" +
		"[\$io:bind '${ro}/' {user: 'viewer', auth: [?secret 'pw']${tlsrows}}]\n" +
		"[\$io:bind '${dead}/' {user: 'drop', auth: [?secret 'pw']${tlsrows}}]\n"
	r := Root{
		name:    name
		root:    pre
		bind:    bind
		file_fn: fn [id] (p string) ?[]u8 {
			return cxnet.ftp_test_server_file_of(id, p)
		}
	}
	return r, Root{
		...r
		root: pre
	}, Root{
		...r
		root: dead
	}, id
}

// the columns that carry only read / write / update of Grid S (http has no
// rename, list-dir, make-dir; s3 keeps the three object calls of §4 row P5)
const rwu_cells = ['read', 'write', 'update']

fn http_root(tls bool, cert string, key string, dead_port int) (Root, Root, Root) {
	mut n := map[string]cxnet.HttpTestNode{}
	for p, d in {
		'in/orders-1.csv': payload_text.bytes()
		'in/orders-2.csv': 'id,qty\n3,4\n'.bytes()
		'in/blob.bin':     payload_bytes.clone()
		'secret/keys.txt': 'k\n'.bytes()
		'ro/kept.csv':     'kept\n'.bytes()
	} {
		n['/srv/drop/' + p] = cxnet.HttpTestNode{
			data:  d
			mtime: 1789376400
		}
	}
	srv := cxnet.http_test_server_start(cxnet.HttpTestConfig{
		tls:       tls
		cert_pem:  cert
		key_pem:   key
		read_only: ['/srv/drop/ro']
		forbidden: ['/srv/drop/secret/keys.txt']
	}, n) or { panic(err) }
	scheme := if tls { 'https' } else { 'http' }
	pre := '${scheme}://127.0.0.1:${srv.port}/srv/drop'
	dead := '${scheme}://127.0.0.1:${dead_port}/srv/drop'
	// plain http needs no binding (§3.3); https trusts the test's own CA
	bind := if tls {
		"[\$io:bind '${pre}/' {ca: '${cert}', server-name: 'localhost'}]\n" +
			"[\$io:bind '${dead}/' {ca: '${cert}', server-name: 'localhost'}]\n"
	} else {
		''
	}
	r := Root{
		name: scheme
		root: pre
		bind: bind
	}
	return r, r, Root{
		...r
		root: dead
	}
}

fn s3_root(dead_port int) (Root, Root, Root) {
	mut o := map[string]cxnet.S3TestObject{}
	for k, v in {
		'in/orders-1.csv': payload_text.bytes()
		'in/orders-2.csv': 'id,qty\n3,4\n'.bytes()
		'in/blob.bin':     payload_bytes.clone()
		'secret/keys.txt': 'k\n'.bytes()
		'ro/held.csv':     'held\n'.bytes()
	} {
		o['drop/${k}'] = cxnet.S3TestObject{
			data:     v
			modified: 1789376400
		}
	}
	srv := cxnet.s3_test_server_start(cxnet.S3TestConfig{
		users:   [
			cxnet.S3TestUser{
				access: 'AKIARW'
				secret: 'rw-secret/key+1'
			},
			cxnet.S3TestUser{
				access:    'AKIARO'
				secret:    'ro-secret'
				read_only: true
			},
		]
		buckets: ['drop']
		denied:  ['drop/secret/keys.txt']
	}, o) or { panic(err) }
	ep := 'http://127.0.0.1:${srv.port}'
	// the read-only account binds the ro/ prefix of the same bucket; the
	// refused root is a bucket bound to an endpoint nothing listens on
	bind :=
		"[\$io:bind 's3://drop/' {user: 'AKIARW', auth: [?secret 'rw-secret/key+1'], region: 'us-east-1', endpoint: '${ep}'}]\n" +
		"[\$io:bind 's3://drop/ro/' {user: 'AKIARO', auth: [?secret 'ro-secret'], region: 'us-east-1', endpoint: '${ep}'}]\n" +
		"[\$io:bind 's3://dead/' {user: 'AKIARW', auth: [?secret 'rw-secret/key+1'], region: 'us-east-1', endpoint: 'http://127.0.0.1:${dead_port}'}]\n"
	r := Root{
		name: 's3'
		root: 's3://drop'
		bind: bind
	}
	return r, r, Root{
		...r
		root: 's3://dead'
	}
}

fn test_io_address_surface_grids() {
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	// a port nothing listens on
	dead_port := 1
	local_dir := os.join_path(os.temp_dir(), 'cx_ioaddr_local_${os.getpid()}')
	os.mkdir_all(local_dir) or { panic(err) }
	seed_local(local_dir)
	local := Root{
		name: 'local'
		root: local_dir
	}
	s_root, s_ro, s_dead, _ := sftp_root(dead_port)
	f_root, f_ro, f_dead, _ := ftp_root('ftp', false, false, cert, key, dead_port)
	t_root, t_ro, t_dead, _ := ftp_root('ftps', true, true, cert, key, dead_port)
	h_root, _, h_dead := http_root(false, cert, key, dead_port)
	hs_root, _, hs_dead := http_root(true, cert, key, dead_port)
	o_root, _, o_dead := s3_root(dead_port)
	grant := '--allow-net=127.0.0.1 --allow-read=${local_dir} --allow-write=${local_dir}'
	mut cells := []Cell{}
	// Grid S: the local column first; each remote column must answer it
	mut want := map[string]string{}
	for c in s_cells {
		want[c[0]] = run_cx('local-${c[0]}', program(local, c[1], local.root, local.root), grant)
	}
	for r in [s_root, f_root, t_root] {
		for c in s_cells {
			got := answer(r, run_cx('${r.name}-${c[0]}', program(r, c[1], r.root, r.root), grant))
			ok := got == want[c[0]] && !got.contains('cx-err:')
			cells << Cell{'S', r.name, c[0], ok, 'got ${got} | local ${want[c[0]]}'}
		}
	}
	for r in [h_root, hs_root, o_root] {
		for c in s_cells {
			if c[0] !in rwu_cells {
				continue
			}
			got := answer(r, run_cx('${r.name}-${c[0]}', program(r, c[1], r.root, r.root), grant))
			ok := got == want[c[0]] && !got.contains('cx-err:')
			cells << Cell{'S', r.name, c[0], ok, 'got ${got} | local ${want[c[0]]}'}
		}
	}
	// Grid E: one code per situation on every remote column
	ro_of := {
		'sftp':  s_ro.root
		'ftp':   f_ro.root.all_before_last('/ro')
		'ftps':  t_ro.root.all_before_last('/ro')
		'http':  h_root.root
		'https': hs_root.root
		's3':    o_root.root
	}
	dead_of := {
		'sftp':  s_dead.root
		'ftp':   f_dead.root
		'ftps':  t_dead.root
		'http':  h_dead.root
		'https': hs_dead.root
		's3':    o_dead.root
	}
	for r in [s_root, f_root, t_root, h_root, hs_root, o_root] {
		for c in e_cells {
			got := run_cx('${r.name}-${c[0]}', program(r, c[1], ro_of[r.name], dead_of[r.name]),
				grant)
			cells << Cell{'E', r.name, c[0], got.contains(c[2]), got}
		}
	}
	three := ['sftp', 'ftp', 'ftps']
	webs := ['http', 'https']
	s_ok := cells.filter(it.grid == 'S' && it.ok && it.form in three).len
	e_ok := cells.filter(it.grid == 'E' && it.ok && it.form in three).len
	hs_ok := cells.filter(it.grid == 'S' && it.ok && it.form in webs).len
	he_ok := cells.filter(it.grid == 'E' && it.ok && it.form in webs).len
	os_ok := cells.filter(it.grid == 'S' && it.ok && it.form == 's3').len
	oe_ok := cells.filter(it.grid == 'E' && it.ok && it.form == 's3').len
	mut lines := []string{}
	lines << 'GRID S ${s_ok} of ${cells.filter(it.grid == 'S' && it.form in three).len} through io (bar 30 of 30)'
	lines << 'GRID E ${e_ok} of ${cells.filter(it.grid == 'E' && it.form in three).len} through io (bar 12 of 12)'
	lines << 'GRID S http+https ${hs_ok} of ${cells.filter(it.grid == 'S' && it.form in webs).len} through io (bar 6 of 6)'
	lines << 'GRID E http+https ${he_ok} of ${cells.filter(it.grid == 'E' && it.form in webs).len} through io (bar 8 of 8)'
	lines << 'GRID S s3 ${os_ok} of ${cells.filter(it.grid == 'S' && it.form == 's3').len} through io (bar 3 of 3)'
	lines << 'GRID E s3 ${oe_ok} of ${cells.filter(it.grid == 'E' && it.form == 's3').len} through io (bar 4 of 4)'
	for c in cells {
		lines << '${c.grid} ${c.form:-5} ${c.call:-14} ${if c.ok { 'ok  ' } else { 'FAIL' }} ${c.got}'
	}
	out := os.getenv_opt('IO_ADDRESS_GRID_OUT') or {
		os.join_path(os.temp_dir(), 'io_address_grid.txt')
	}
	os.write_file(out, lines.join('\n') + '\n') or {}
	assert s_ok == 30, lines.join('\n')
	assert e_ok == 12, lines.join('\n')
	assert hs_ok == 6, lines.join('\n')
	assert he_ok == 8, lines.join('\n')
	assert os_ok == 3, lines.join('\n')
	assert oe_ok == 4, lines.join('\n')
}

// ── ftps session reuse THROUGH io (https://github.com/cx-home/cx-platform-net/issues/30,
// DESIGN-30 S2) ──────────────────────────────────────────────────────────
// io's ftps carrier against the ftp test server under require-reuse=true
// (vsftpd's default require_ssl_reuse=YES): explicit AUTH TLS x {read,
// write, update, list}, 4 cells (cx-platform/ftp's 8, explicit and
// implicit, are ftp_real_socket_test.v's; io speaks implicit TLS on port 990
// only, which a test server cannot take — RULING design-net30a 23:17 ET
// 12-05: no implicit cells here). Each cell's program boots its server
// itself (ftp:test-server). The grid lands in FTPS_REUSE_GRID_OUT.

fn reuse_esc(s string) string {
	return s.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n')
}

const reuse_io_cells = [
	['read', "[probe [t [\$io:read-file [\$concat \$R '/in/orders-1.csv']]]]", '1,2'],
	['write',
		"[?let [= \$w [\$io:write-file [\$concat \$R '/out/new.csv'] 'a,b\\n1,2\\n']] [probe [w \$w] [after [\$io:read-file [\$concat \$R '/out/new.csv']]]]]",
		'a,b'],
	['update',
		"[?let [= \$st [\$io:stat [\$concat \$R '/in/orders-2.csv']]] [= \$u [\$io:update-file [\$concat \$R '/in/orders-2.csv'] 'id,qty\\n3,5\\n' {if-version: \$st@version}]] [probe [u \$u] [after [\$io:read-file [\$concat \$R '/in/orders-2.csv']]]]]",
		'3,5'],
	['list',
		"[probe [names [?splice [\$io:list-dir [\$concat \$R '/in']]]]]",
		'orders-2.csv'],
]

fn reuse_io_program(tls string, cert string, key string, body string) string {
	spec :=
		'[ftp-test-server tls=:${tls} cert="${reuse_esc(cert)}" key="${reuse_esc(key)}" require-reuse=true' +
		" [user name='drop' password='pw']" +
		" [file path='/srv/drop/in/orders-1.csv' data='id,qty\\n1,2\\n']" +
		" [file path='/srv/drop/in/orders-2.csv' data='id,qty\\n3,4\\n'] [dir path='/srv/drop/out']]"
	return "[?lib 'cx-platform/ftp']\n[?lib 'cx-stdlib/io']\n" +
		'[?let [= \$srv [\$ftp:test-server ${spec}]]\n' +
		"      [= \$R [\$concat 'ftps://127.0.0.1:' [\$concat [\$string \$srv@port] '/srv/drop']]]\n" +
		"      [= \$bound [\$io:bind [\$concat \$R '/'] {user: 'drop', auth: [?secret 'pw'], ca: \"${reuse_esc(cert)}\", server-name: 'localhost'}]]\n" +
		'  ${body}]\n'
}

fn test_ftps_session_reuse_through_io() {
	tp := gen_tls_loopback_pair()
	cert := os.read_file(tp.cert_path) or { panic(err) }
	key := os.read_file(tp.key_path) or { panic(err) }
	mut lines := []string{}
	mut ok_n := 0
	for tls in ['explicit'] {
		for c in reuse_io_cells {
			out := run_cx('reuse-io-${tls}-${c[0]}', reuse_io_program(tls, cert, key, c[1]),
				'--allow-net=127.0.0.1')
			ok := out.contains(c[2]) && !out.contains('cx-err:')
			if ok {
				ok_n++
			}
			lines << 'io ${tls:-8} ${c[0]:-6} ${if ok { 'ok  ' } else { 'FAIL' }} ${out.replace('\n', ' ')}'
		}
	}
	lines.insert(0, 'REUSE io ftps ${ok_n} of 4 against require-reuse=true (bar 4 of 4)')
	out := os.getenv_opt('FTPS_REUSE_GRID_OUT') or {
		os.join_path(os.temp_dir(), 'ftps_reuse_grid.txt')
	}
	os.write_file(out.replace('.txt', '-io.txt'), lines.join('\n') + '\n') or {}
	assert ok_n == 4, lines.join('\n')
}
