module main

// data_address_test.v — a cx data file named by an address (DESIGN-2125 §3.7,
// piece P6; https://github.com/cx-home/cx-private/issues/2125).
//
// The inventory (K = 14, posted on the issue) — every entry point that reads a
// data DOCUMENT from a path: five core CLI entries (--data run, eval --data,
// the convert input, cx table, cx select), six data verbs (canonical, hash,
// eq, diff, validate's document, schema infer's samples) and three builtins
// (test:fixture-load, i18n:load-catalog, mime:load-mime-types).
//
// One cell = one entry point on one address form. It counts when the built cx
// answers exit 0 and the same stdout as the same entry on the plain local
// path. Two forms: file:// (core's own carrier, every build) and http:// to a
// server this test runs on 127.0.0.1 (the http carrier of cx-platform-net; a
// build without it reads 0 there and the column says so).
//
// GRID D lines go to stdout and, with DATA_ADDRESS_GRID_OUT, to that file.
import os
import net
import time
import testenv

const da_users = '[users [user name=Alice role=admin] [user name=Bob role=dev]]\n'
const da_users2 = '[users [user name=Alice role=admin] [user name=Carol role=dev]]\n'
const da_json = '{"order": {"id": 7, "qty": 3}}\n'
const da_table = '[parts [table[name qty::int]]\n bolt 3\n nut 9\n]\n'
const da_catalog = "[catalog default=en [entry key=hello [msg locale=en 'Hello'] [msg locale=fr 'Bonjour']]]\n"
const da_mime = 'application/x-p6x p6x p6y\n'

struct DaCell {
	name string
	cmd  string // {D} = the data root (a dir or an address prefix), {P} = the program dir
	prog string // a program written per root into {P}/<name>.cx ({D} substituted), or ''
	rc   int    // the exit code the plain path answers (diff: 1 = the documents differ)
}

fn da_cells() []DaCell {
	return [
		DaCell{
			name: 'run --data'
			cmd:  '--data={D}/users.cx {P}/q.cx'
		},
		DaCell{
			name: 'eval --data'
			cmd:  'eval --data={D}/users.cx {P}/q.cx'
		},
		DaCell{
			name: 'convert input'
			cmd:  '--from=json {D}/order.json'
		},
		DaCell{
			name: 'table'
			cmd:  'table info {D}/t.cx'
		},
		DaCell{
			name: 'select'
			cmd:  "select '//user' {D}/users.cx"
		},
		DaCell{
			name: 'canonical'
			cmd:  'canonical {D}/users.cx'
		},
		DaCell{
			name: 'hash'
			cmd:  'hash {D}/users.cx'
		},
		DaCell{
			name: 'eq'
			cmd:  'eq {D}/users.cx {D}/users.cx'
		},
		DaCell{
			name: 'diff'
			cmd:  'diff {D}/users.cx {D}/users2.cx'
			rc:   1
		},
		DaCell{
			name: 'validate'
			cmd:  'validate {D}/users.cx --schema={P}/users.cxs'
		},
		DaCell{
			name: 'schema infer'
			cmd:  'schema infer {D}/users.cx'
		},
		DaCell{
			name: 'test:fixture-load'
			cmd:  '--allow-read --allow-net=127.0.0.1 {P}/fixture.cx'
			prog: '[?lib \'cx-stdlib/test\']\n[\$test:fixture-load "{D}/users.cx"]\n'
		},
		DaCell{
			name: 'i18n:load-catalog'
			cmd:  '--allow-read --allow-net=127.0.0.1 {P}/catalog.cx'
			prog: '[?lib \'cx-stdlib/i18n\']\n[\$i18n:load-catalog "{D}/catalog.cx"]\n'
		},
		DaCell{
			name: 'mime:load-mime-types'
			cmd:  '--allow-read --allow-net=127.0.0.1 {P}/mime.cx'
			prog: '[?lib \'cx-stdlib/mime\']\n[\$mime:load-mime-types "{D}/types.mime"]\n[\$mime:type-for-extension "p6y"]\n'
		},
	]
}

fn da_write_data(dir string) {
	os.mkdir_all(dir) or { panic(err) }
	os.write_file(os.join_path(dir, 'users.cx'), da_users) or { panic(err) }
	os.write_file(os.join_path(dir, 'users2.cx'), da_users2) or { panic(err) }
	os.write_file(os.join_path(dir, 'order.json'), da_json) or { panic(err) }
	os.write_file(os.join_path(dir, 't.cx'), da_table) or { panic(err) }
	os.write_file(os.join_path(dir, 'catalog.cx'), da_catalog) or { panic(err) }
	os.write_file(os.join_path(dir, 'types.mime'), da_mime) or { panic(err) }
}

// da_run runs one cell with data root `root` (programs in `pdir`): exit code, stdout.
fn da_run(c DaCell, root string, pdir string) (int, string) {
	os.mkdir_all(pdir) or { panic(err) }
	os.write_file(os.join_path(pdir, 'q.cx'), '\$doc/user@name\n') or { panic(err) }
	if !os.exists(os.join_path(pdir, 'users.cxs')) {
		os.execute('${testenv.cx_bin()} schema infer --output=${os.join_path(pdir, 'users.cxs')} ${os.join_path(pdir,
			'..', 'local', 'users.cx')}')
	}
	if c.prog != '' {
		f := c.cmd.all_after_last('{P}/')
		os.write_file(os.join_path(pdir, f), c.prog.replace('{D}', root)) or { panic(err) }
	}
	cmd := c.cmd.replace('{D}', root).replace('{P}', pdir)
	r := os.execute('${testenv.cx_bin()} ${cmd} 2>/dev/null')
	return r.exit_code, r.output
}

// ── a plain http/1.1 file server on 127.0.0.1 (GET / HEAD; 404 otherwise) ──

fn da_serve(mut l net.TcpListener, dir string) {
	for {
		mut c := l.accept() or { return }
		spawn da_answer(mut c, dir)
	}
}

fn da_answer(mut c net.TcpConn, dir string) {
	defer {
		c.close() or {}
	}
	c.set_read_timeout(5 * time.second)
	mut buf := []u8{len: 8192}
	mut req := ''
	for !req.contains('\r\n\r\n') {
		n := c.read(mut buf) or { return }
		if n <= 0 {
			return
		}
		req += buf[..n].bytestr()
	}
	line := req.all_before('\r\n')
	parts := line.split(' ')
	if parts.len < 2 {
		return
	}
	method := parts[0]
	name := os.file_name(parts[1].all_before('?'))
	path := os.join_path(dir, name)
	if (method != 'GET' && method != 'HEAD') || name == '' || !os.is_file(path) {
		c.write_string('HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n') or {}
		return
	}
	body := os.read_file(path) or { '' }
	head := 'HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: ${body.len}\r\nETag: "${body.len}"\r\nConnection: close\r\n\r\n'
	if method == 'HEAD' {
		c.write_string(head) or {}
	} else {
		c.write_string(head + body) or {}
	}
}

fn da_grid_line(s string) {
	println(s)
	out := os.getenv('DATA_ADDRESS_GRID_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(s) or {}
		f.close()
	}
}

fn test_data_address_grid() {
	base := os.join_path(os.temp_dir(), 'cx-p6x-${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	local := os.join_path(base, 'local')
	da_write_data(local)
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	laddr := l.addr() or { panic(err) }
	port := laddr.port() or { panic(err) }
	spawn da_serve(mut l, local)
	roots := {
		'file': 'file://${local}'
		'http': 'http://127.0.0.1:${port}'
	}
	cells := da_cells()
	mut met := map[string]int{}
	for c in cells {
		want_rc, want := da_run(c, local, os.join_path(base, 'p-local'))
		assert want_rc == c.rc, '${c.name} on the plain path must answer exit ${c.rc} (rc ${want_rc}): ${want}'
		for form, root in roots {
			rc, got := da_run(c, root, os.join_path(base, 'p-${form}'))
			// an entry that names its input (diff, validate, table info) names
			// the address; compare with the address spelled as the local dir
			ok := rc == c.rc && got.replace(root, local) == want
			if ok {
				met[form]++
			}
			flat := got.trim_space().replace('\n', ' | ')
			verdict := if ok { 'MET' } else { 'rc=${rc} ${flat#[..160]}' }
			da_grid_line('CELL ${form} ${c.name}: ${verdict}')
		}
	}
	for form in ['file', 'http'] {
		n := met[form]
		da_grid_line('GRID D ${form} ${n} of ${cells.len} (bar ${cells.len} of ${cells.len})')
	}
	l.close() or {}
	nfile := met['file']
	nhttp := met['http']
	assert nfile == cells.len, 'GRID D file ${nfile} of ${cells.len}'
	if os.getenv('DATA_ADDRESS_NEED_HTTP') == '1' {
		assert nhttp == cells.len, 'GRID D http ${nhttp} of ${cells.len}'
	}
}
