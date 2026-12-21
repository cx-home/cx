module store

// store_fault_inject_test.v — ROOT AREA A5 (cx-private#2082 AREAS-1 (a)): a
// failed or cut read is never reported as a good answer. ONE fault-injection
// table over the store's remote readers, END TO END: the production transports
// (S3HttpTransport / store_remote_get / store_remote_has / store_remote_list
// -> remote_http -> the http client) against a loopback stub that is an s3
// bucket (path style; PUT / GET / HEAD / DELETE / ListObjectsV2).
//
// Readers and the sites each row drives (the fault hits every request whose
// path names the site's key):
//   a*  s3 subtree store (s3://bucket/sub): open — the refs base, a refs part,
//       the encryption marker; get-doc / get-doc-text / get-alias-doc of a
//       doc's root object; get-doc / store-verify / iter-docs of a non-root
//       object of it
//   b*  s3 document store (model=document, s3://bucket/doc): get-doc /
//       get-doc-text / iter-docs / store-verify of a doc's object
//   x*  the store wire client (cx-store+xsp://, a store-serve-local daemon)
//       through a byte proxy that, while armed, ends every reply that follows
//       a request naming the site: nothing forwarded then FIN / RST, or half
//       the reply's first read forwarded then FIN / RST — get-doc,
//       get-doc-text, store-exists, get-alias, list-docs, iter-docs
//   k*  a kept result (design-core331c's row (k)): an s3 store with
//       col-cache on runs a SQL aggregate while one doc's object fetch fails —
//       the answer must be an error (never fewer rows / a smaller sum), and
//       the SAME handle re-read with the stub healthy must equal the clean
//       answer (no shorter column list kept from the failed visit)
//   e*  the s3 store's bucket lineage at a writable open: the lineage LIST and
//       the lineage full-object GET
//   g*  (cx-platform-store#125) the verbs that read objects, on an s3 store
//       (s3://bucket/g …), one object answered 403 / 500 / no answer / reset:
//       the answer must be CXER1131 for 403, CXER1101 for the others — never
//       CXER1120 / CXER1121, never a good answer, a short list or false. g1
//       query by name index, g2 by range index, g3 by spatial index, g4
//       explain-query, g5 facets (index arm, scan arm), g6 full-text (stored
//       index, per-call build), g7 get-alias-doc of a non-root object, g8
//       graph verbs (no index, triple index), g9 subject (push guard), g10
//       live read, g11 store-verify (code-object arm, table-column arm), g12
//       clone / migrate from the s3 store, g13 erase-subject, g14 get-blob. A
//       family the s3 store cannot drive (its clean call answers an error, or
//       never fetches the armed key) is printed REFUSED and listed, not red
//   a0s a 503 on one HEAD that no verb takes, then store-verify over an object
//       answered 200 with wrong bytes: CXER1120 (judged); a0se the same on an
//       encrypted s3 store (reported)
//   gw  put-doc-text with its object PUT answered 403 / 500 (reported)
//   the source check: the literal 'cx-err:CXER1120' in a mk_err in one
//       function of the non-test vcx/store/*.v (plus the listed no-store
//       sites), and no store_doc_text( / store_doc_node( 'or { continue }'
//
// The faults: no answer (the connection closed with nothing sent), a reset, an
// answered 401 / 403 / 500 / 503, and — on a GET of a key that exists — the
// body cut short: framed (Content-Length) then FIN, chunked with no last
// chunk then FIN, framed then reset, unframed then reset. A cut lands on a
// line boundary when the body has one (a refs file or a list cut there still
// parses — the worst case).
//
// The rule asserted: the answer is an ERROR (a cx-err node) — never a handle
// on a shorter store, a doc, an empty / shorter list, or false. For the
// no-answer / reset / status faults the code is also never CXER1120 (corrupt)
// or CXER1121 (absent): those are the #116 / #114 mislabels. Every row also
// asserts its fault was reached (a row whose fault matched no request is RED,
// not green). Each row prints 'FS ROW <site>/<fault> GREEN|RED …'.
import code { caps_set_all, new_sandbox_env, render_canonical, ring2_registry_seal }
import cx
import cxstore
import net
import os
import sync
import time

const fs_get_faults = ['noanswer', 'reset', '401', '403', '500', '503', 'cut', 'chunkcut',
	'resetmid', 'unframedreset']
const fs_head_faults = ['noanswer', 'reset', '401', '403', '500', '503']
const fs_cut_faults = ['cut', 'chunkcut', 'resetmid', 'unframedreset', 'cutreset']

struct FsRule {
	method   string // '' = any
	contains string // the request path holds this
	fault    string
mut:
	skip int // matching requests served whole before the fault
}

@[heap]
struct FsSrv {
mut:
	listener &net.TcpListener
	port     int
	mu       &sync.Mutex = sync.new_mutex()
	blobs    map[string][]u8
	page     int = 1000
	rule     FsRule
	armed    bool
	hits     int
	puts     []string // keys PUT while armed
	dels     []string // keys DELETEd while armed
	// cx-platform-store#138 (group es): requests this stub OBJECT served, and
	// requests by the LOCAL port of the connection they came in on (the port
	// the client dialled), so a request one stub's loop served on another
	// stub's port shows as both
	reqs     int
	by_local map[int]int
	acc      &FsAcc = unsafe { nil } // its accept loop (cx-platform-store#138 F1)
}

// FsAcc is one stub accept loop that is STOPPED, never just closed under it
// (cx-platform-store#138 F1). A bare listener.close() from another thread
// wakes a loop waiting in accept on Linux (V's close is shutdown + close,
// vlib/net/tcp.c.v:693-696); the woken loop goes on to C.accept on its stored
// fd NUMBER (tcp.c.v:517), and when the next stub has listened at once that
// number is the next stub's listener: the old stub's loop took the new stub's
// connections and served them from the old blob map (read on Linux by D3 and
// L1c; macOS ends the loop instead). stop(): the stopping flag under the lock, one self-connect to wake
// the loop, wait() on the loop's thread, and only then the close (when the
// self-connect cannot be made: the close, then wait()).
@[heap]
struct FsAcc {
mut:
	listener &net.TcpListener
	port     int
	mu       &sync.Mutex = sync.new_mutex()
	stopping bool
	th       thread
}

fn fs_acc_new(l &net.TcpListener, port int) &FsAcc {
	return &FsAcc{
		listener: unsafe { l }
		port:     port
	}
}

// next accepts the next connection; none once the loop is stopping (the
// accepted wake-up connection is closed).
fn (mut a FsAcc) next() ?&net.TcpConn {
	mut c := a.listener.accept() or { return none }
	a.mu.lock()
	st := a.stopping
	a.mu.unlock()
	if st {
		c.close() or {}
		return none
	}
	return c
}

fn (mut a FsAcc) stop() {
	a.mu.lock()
	if a.stopping {
		a.mu.unlock()
		return
	}
	a.stopping = true
	a.mu.unlock()
	if mut w := net.dial_tcp('127.0.0.1:${a.port}') {
		w.close() or {}
		a.th.wait()
		a.listener.close() or {}
		return
	}
	// the wake dial can fail (macOS: EADDRNOTAVAIL, no local port free);
	// then the close is the wake — it ends a loop parked in accept on Linux
	// and macOS (#138 L1a: loop ended 20 of 20) — and stop still returns only
	// after the loop has, so no next listener can take its fd number first
	a.listener.close() or {}
	a.th.wait()
}

// fs_srv_stop stops a stub: its own loop (FsAcc.stop).
fn fs_srv_stop(mut s FsSrv) {
	s.acc.stop()
}

fn fs_reset(handle int) {
	lg := [i32(1), i32(0)]!
	C.setsockopt(i32(handle), i32(C.SOL_SOCKET), i32(C.SO_LINGER), voidptr(&lg[0]), u32(8))
	net.close(handle) or {}
}

fn fs_srv_start() &FsSrv {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	addr := listener.addr() or { panic('addr: ${err.msg()}') }
	mut s := &FsSrv{
		listener: listener
		port:     int(addr.port() or { panic('port') })
	}
	s.acc = fs_acc_new(listener, s.port)
	s.acc.th = spawn fs_srv_loop(mut s)
	return s
}

fn fs_srv_loop(mut s FsSrv) {
	for {
		mut conn := s.acc.next() or { return }
		spawn fs_srv_conn(mut s, mut conn)
	}
}

fn (mut s FsSrv) arm(r FsRule) {
	s.mu.lock()
	s.rule = r
	s.armed = true
	s.hits = 0
	s.puts = []
	s.dels = []
	s.mu.unlock()
}

fn (mut s FsSrv) disarm() (int, []string) {
	s.mu.lock()
	s.armed = false
	h := s.hits
	p := s.puts.clone()
	s.mu.unlock()
	return h, p
}

fn fs_index(buf []u8, pat string) int {
	return buf.bytestr().index(pat) or { -1 }
}

fn fs_srv_conn(mut s FsSrv, mut conn net.TcpConn) {
	lport := int((conn.addr() or { net.Addr{} }).port() or { 0 })
	mut buf := []u8{}
	for {
		mut hend := fs_index(buf, '\r\n\r\n')
		for hend < 0 {
			mut tmp := []u8{len: 65536}
			n := conn.read(mut tmp) or {
				conn.close() or {}
				return
			}
			if n <= 0 {
				conn.close() or {}
				return
			}
			buf << tmp[..n]
			hend = fs_index(buf, '\r\n\r\n')
		}
		head := buf[..hend].bytestr()
		mut rest := buf[hend + 4..].clone()
		lines := head.split('\r\n')
		parts := lines[0].split(' ')
		if parts.len < 2 {
			conn.close() or {}
			return
		}
		mut clen := 0
		for l in lines[1..] {
			if l.to_lower().starts_with('content-length:') {
				clen = l.all_after(':').trim_space().int()
			}
		}
		for rest.len < clen {
			mut tmp := []u8{len: 65536}
			n := conn.read(mut tmp) or {
				conn.close() or {}
				return
			}
			if n <= 0 {
				conn.close() or {}
				return
			}
			rest << tmp[..n]
		}
		body := rest[..clen].clone()
		buf = rest[clen..].clone()
		s.mu.lock()
		s.reqs++
		s.by_local[lport]++
		s.mu.unlock()
		if !fs_answer(mut s, mut conn, parts[0], parts[1], body) {
			return
		}
	}
}

fn fs_pct_decode(v string) string {
	return v.replace('%2F', '/').replace('%2f', '/').replace('%3A', ':').replace('%3a', ':')
}

// fs_list answers a ListObjectsV2 GET: keys under prefix, in order, s.page a
// page; the continuation token is the next start index.
fn fs_list(s &FsSrv, path string) string {
	mut prefix := ''
	mut start := 0
	for kv in path.all_after('?').split('&') {
		k := kv.all_before('=')
		v := fs_pct_decode(kv.all_after('='))
		if k == 'prefix' {
			prefix = v
		}
		if k == 'continuation-token' {
			start = v.int()
		}
	}
	mut keys := s.blobs.keys().filter(it.starts_with(prefix))
	keys.sort()
	end := if start + s.page < keys.len { start + s.page } else { keys.len }
	mut x := '<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>bucket</Name><Prefix>${prefix}</Prefix>'
	x += '<IsTruncated>${end < keys.len}</IsTruncated>'
	for k in keys[start..end] {
		x += '<Contents><Key>${k}</Key><Size>${s.blobs[k].len}</Size></Contents>'
	}
	if end < keys.len {
		x += '<NextContinuationToken>${end}</NextContinuationToken>'
	}
	return x + '</ListBucketResult>'
}

// fs_cut is a proper prefix of b: up to the last newline in its first half
// (a cut on a line boundary still parses), else its first half.
fn fs_cut(b []u8) []u8 {
	half := b.len / 2
	for i := half; i > 0; i-- {
		if b[i - 1] == `\n` {
			return b[..i].clone()
		}
	}
	return b[..if half > 0 { half } else { 1 }].clone()
}

fn fs_write(mut conn net.TcpConn, head string, body []u8) {
	mut out := head.bytes()
	out << body
	conn.write(out) or {}
}

fn fs_answer(mut s FsSrv, mut conn net.TcpConn, method string, path string, body []u8) bool {
	s.mu.lock()
	mut st := 200
	mut rb := []u8{}
	if path.starts_with('/bucket/?') || path.starts_with('/bucket?') {
		rb = fs_list(s, path).bytes()
	} else {
		key := path.all_after('/bucket/')
		match method {
			'PUT' {
				s.blobs[key] = body.clone()
				if s.armed {
					s.puts << key
				}
			}
			'DELETE' {
				s.blobs.delete(key)
				if s.armed {
					s.dels << key
				}
				st = 204
			}
			else {
				if v := s.blobs[key] {
					rb = v.clone()
				} else {
					st = 404
				}
			}
		}
	}
	mut fault := ''
	if s.armed && path.contains(s.rule.contains)
		&& (s.rule.method == '' || s.rule.method == method) {
		if s.rule.skip > 0 {
			s.rule.skip--
		} else if !(s.rule.fault in fs_cut_faults && (st != 200 || rb.len < 2 || method == 'HEAD')) {
			fault = s.rule.fault
			s.hits++
		}
	}
	s.mu.unlock()
	hb := if method == 'HEAD' { []u8{} } else { rb }
	match fault {
		'' {
			fs_write(mut conn, 'HTTP/1.1 ${st} X\r\nContent-Length: ${rb.len}\r\nConnection: keep-alive\r\n\r\n',
				hb)
			return true
		}
		'noanswer' {
			conn.close() or {}
			return false
		}
		'reset' {
			fs_reset(conn.sock.handle)
			return false
		}
		'401', '403', '500', '503' {
			fb := if method == 'HEAD' { []u8{} } else { 'fault'.bytes() }
			fs_write(mut conn, 'HTTP/1.1 ${fault} F\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\n',
				fb)
			return true
		}
		'cut' {
			fs_write(mut conn, 'HTTP/1.1 200 OK\r\nContent-Length: ${rb.len}\r\nConnection: keep-alive\r\n\r\n',
				fs_cut(rb))
			time.sleep(20 * time.millisecond)
			conn.close() or {}
			return false
		}
		'chunkcut' {
			c := fs_cut(rb)
			mut cb := '${c.len.hex()}\r\n'.bytes()
			cb << c
			cb << '\r\n'.bytes()
			fs_write(mut conn, 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n',
				cb)
			time.sleep(20 * time.millisecond)
			conn.close() or {}
			return false
		}
		'resetmid' {
			fs_write(mut conn, 'HTTP/1.1 200 OK\r\nContent-Length: ${rb.len}\r\nConnection: keep-alive\r\n\r\n',
				fs_cut(rb))
			time.sleep(50 * time.millisecond)
			fs_reset(conn.sock.handle)
			return false
		}
		else {
			// unframedreset
			fs_write(mut conn, 'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n', fs_cut(rb))
			time.sleep(50 * time.millisecond)
			fs_reset(conn.sock.handle)
			return false
		}
	}
}

// ── the published fixture ────────────────────────────────────────────────

struct FsPub {
mut:
	doc1      string // a multi-object doc (s3://bucket/sub)
	root1     string // its root object's hex
	leaf1     string // the hex of one non-root object of it
	doc_hashes []string // three docs of the document store (s3://bucket/doc)
	doc_roots  []string // their object keys' hex (one object per doc)
}

fn fs_handle_ok(h cx.Node) bool {
	return svc_err_code(h) == '' && h.is_element()
}

fn fs_close(h cx.Node) {
	if fs_handle_ok(h) {
		store_stdlib_builtin_inner('store-close', [h]) or {}
	}
}

fn fs_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: none')
	}
	c := svc_err_code(r)
	assert c == '', 'put failed: ${c}'
	return store_arg_str(r) or { panic('put answered no hash') }
}

fn fs_fixture() (&FsSrv, FsPub) {
	caps_set_all()
	mut s := fs_srv_start()
	os.setenv('AWS_S3_ENDPOINT', 'http://127.0.0.1:${s.port}', true)
	os.setenv('AWS_ACCESS_KEY_ID', 'fault-inject', true)
	os.setenv('AWS_SECRET_ACCESS_KEY', 'fault-inject-secret', true)
	os.setenv('AWS_REGION', 'us-east-1', true)
	mut p := FsPub{}
	// the subtree store: three commits (base, then two refs parts)
	h := store_open_impl('s3://bucket/sub', '', '', false, true, map[string]string{})
	assert fs_handle_ok(h), 'fixture: s3 subtree open failed: ${svc_err_code(h)}'
	mut sb := []string{}
	for i in 0 .. 80 {
		sb << '[item [n ${i}] [v "value-${i}-of-the-fault-inject-document"]]'
	}
	p.doc1 = fs_put(h, '[doc ${sb.join(' ')}]')
	doc2 := fs_put(h, '[small [one]]')
	ar := store_stdlib_builtin_inner('store-set-alias', [h, store_str('a1'), store_str(p.doc1)]) or {
		panic('alias: none')
	}
	assert svc_err_code(ar) == '', 'fixture: alias failed'
	ms, _, ok := store_get_open(h)
	assert ok
	r1 := ms.obj_roots[p.doc1] or { panic('no root for doc1') }
	r2 := ms.obj_roots[doc2] or { panic('no root for doc2') }
	p.root1 = r1.hex()
	fs_close(h)
	s.mu.lock()
	for k in s.blobs.keys() {
		if k.starts_with('sub/objects/') && !k.ends_with(p.root1) && !k.ends_with(r2.hex()) {
			p.leaf1 = k.all_after_last('/')
			break
		}
	}
	has_part := s.blobs.keys().any(it.starts_with('sub/.cxstore-refs/'))
	s.mu.unlock()
	assert p.leaf1 != '', 'fixture: doc1 has no non-root object'
	assert has_part, 'fixture: no refs part was written'
	// the document store: three docs, one key each
	hd := store_open_impl('s3://bucket/doc', '', '', false, true, {
		'model': 'document'
	})
	assert fs_handle_ok(hd), 'fixture: s3 document open failed: ${svc_err_code(hd)}'
	for i in 0 .. 3 {
		p.doc_hashes << fs_put(hd, '[d [n ${i}] [v "document-model-${i}"]]')
	}
	msd, _, okd := store_get_open(hd)
	assert okd
	for dh in p.doc_hashes {
		rt := msd.obj_roots[dh] or { panic('no object for a document-model doc') }
		p.doc_roots << rt.hex()
	}
	fs_close(hd)
	return s, p
}

// ── rows ────────────────────────────────────────────────────────────────

// fs_answer_of names a verb's answer: its error code, 'empty', 'false', or
// 'a good answer'.
fn fs_answer_of(r cx.Node) string {
	c := svc_err_code(r)
	if c != '' {
		return c.all_after('cx-err:')
	}
	if r.is_element() && r.element().name == '__cx_seq__' && r.element().items.len == 0 {
		return 'empty'
	}
	if r.is_scalar_node() && r.scalar_value().is_bool() && !r.scalar_value().bool_value() {
		return 'false'
	}
	return 'a good answer'
}

fn fs_judge(row string, ans string, hits int, fault string, extra string) bool {
	mut ok := hits > 0 && ans.starts_with('CXER')
	if ok && fault !in fs_cut_faults {
		ok = ans != 'CXER1120' && ans != 'CXER1121'
	}
	why := if hits == 0 { ' (the fault reached no request)' } else { '' }
	eprintln('FS ROW ${row}/${fault} ${if ok { 'GREEN' } else { 'RED' }} want an error, got ${ans}${why}${extra}')
	return ok
}

// fs_open_rows: each fault armed while the store opens.
fn fs_open_rows(mut s FsSrv, site string, url string, ro bool, auth map[string]string, method string, contains string, faults []string) []string {
	mut reds := []string{}
	for f in faults {
		s.arm(FsRule{
			method:   method
			contains: contains
			fault:    f
		})
		h := store_open_impl(url, '', '', ro, true, auth)
		hits, puts := s.disarm()
		ans := if fs_handle_ok(h) { 'an open handle' } else { fs_answer_of(h) }
		fs_close(h)
		extra := if puts.len > 0 { ' [the open PUT ${puts.len} keys: ${puts#[..4]}]' } else { '' }
		if !fs_judge(site, ans, hits, f, extra) {
			reds << '${site}/${f}'
		}
	}
	return reds
}

// fs_verb_rows: the store opens clean, then each fault is armed for one verb.
fn fs_verb_rows(mut s FsSrv, site string, url string, auth map[string]string, verb string, extra []cx.Node, method string, contains string, faults []string) []string {
	mut reds := []string{}
	for f in faults {
		h := store_open_impl(url, '', '', true, true, auth)
		if !fs_handle_ok(h) {
			eprintln('FS ROW ${site}/${f} RED the clean open failed: ${fs_answer_of(h)}')
			reds << '${site}/${f}'
			continue
		}
		mut args := [h]
		args << extra
		s.arm(FsRule{
			method:   method
			contains: contains
			fault:    f
		})
		r := store_stdlib_builtin_inner(verb, args) or { cx.mk_string('none') }
		hits, _ := s.disarm()
		fs_close(h)
		if !fs_judge(site, fs_answer_of(r), hits, f, '') {
			reds << '${site}/${f}'
		}
	}
	return reds
}

fn fs_report(name string, reds []string) {
	eprintln('FS ${name}: ${reds.len} red${if reds.len > 0 { ': ' + reds.join(' ') } else { '' }}')
}

const fs_sub = 's3://bucket/sub'
const fs_doc = 's3://bucket/doc'
const fs_none = map[string]string{}

fn test_fs_a_s3_subtree() {
	mut s, p := fs_fixture()
	mut reds := []string{}
	reds << fs_open_rows(mut s, 'a1 s3 open: refs base', fs_sub, true, fs_none, 'GET',
		'.cxstore-manifest', fs_get_faults)
	reds << fs_open_rows(mut s, 'a2 s3 open: refs part', fs_sub, true, fs_none, 'GET',
		'.cxstore-refs/', fs_get_faults)
	reds << fs_open_rows(mut s, 'a3 s3 open: encryption marker', fs_sub, true, fs_none,
		'GET', '.cxstore-encryption', fs_head_faults)
	d := store_str(p.doc1)
	reds << fs_verb_rows(mut s, 'a4 s3 get-doc: root object', fs_sub, fs_none, 'store-get-doc',
		[d], 'GET', p.root1, fs_get_faults)
	reds << fs_verb_rows(mut s, 'a5 s3 get-doc-text: root object', fs_sub, fs_none, 'store-get-doc-text',
		[d], 'GET', p.root1, fs_get_faults)
	reds << fs_verb_rows(mut s, 'a6 s3 get-alias-doc: root object', fs_sub, fs_none, 'store-get-alias-doc',
		[store_str('a1')], 'GET', p.root1, fs_get_faults)
	reds << fs_verb_rows(mut s, 'a7 s3 get-doc: non-root object', fs_sub, fs_none, 'store-get-doc',
		[d], 'GET', p.leaf1, fs_get_faults)
	reds << fs_verb_rows(mut s, 'a8 s3 store-verify: non-root object', fs_sub, fs_none,
		'store-verify', []cx.Node{}, 'GET', p.leaf1, fs_get_faults)
	reds << fs_verb_rows(mut s, 'a9 s3 iter-docs: non-root object', fs_sub, fs_none, 'store-iter-docs',
		[]cx.Node{}, 'GET', p.leaf1, fs_get_faults)
	// a0 controls (cx-platform-store#120, green on main): bytes that really are
	// wrong stay corruption — a non-root object answered 200 with other bytes:
	// store-verify and iter-docs answer CXER1120.
	mut lk := ''
	s.mu.lock()
	for k in s.blobs.keys() {
		if k.starts_with('sub/objects/') && k.ends_with(p.leaf1) {
			lk = k
		}
	}
	good := s.blobs[lk] or { []u8{} }
	s.blobs[lk] = 'not the object these bytes are named for'.bytes()
	s.mu.unlock()
	mut ctl := []string{}
	for verb in ['store-verify', 'store-iter-docs'] {
		// the corruption answers at the first step that reads the object: the
		// open when it reads it, else the verb
		h := store_open_impl(fs_sub, '', '', true, true, fs_none)
		mut got := ''
		mut step := 'the open'
		if fs_handle_ok(h) {
			r := store_stdlib_builtin_inner(verb, [h]) or { cx.mk_string('none') }
			got = fs_answer_of(r)
			step = verb
		} else {
			got = fs_answer_of(h)
		}
		fs_close(h)
		ok := got == 'CXER1120'
		eprintln('FS ROW a0 control ${verb} wrong bytes ${if ok { 'GREEN' } else { 'RED' }} want CXER1120, got ${got} at ${step}')
		if !ok {
			ctl << 'a0 ${verb}'
		}
	}
	s.mu.lock()
	s.blobs[lk] = good
	s.mu.unlock()
	fs_srv_stop(mut s)
	fs_report('a (s3 subtree)', reds)
	fs_report('a0 (controls)', ctl)
	assert reds.len == 0
	assert ctl.len == 0
}

fn test_fs_b_s3_document() {
	// the s3 document model keeps one OBJECT per doc (objects/aa/<hex>) under
	// the refs: get-doc and iter-docs fetch it; store-exists and list-docs
	// read the refs only (no request — not a remote read site)
	mut s, p := fs_fixture()
	auth := {
		'model': 'document'
	}
	mut reds := []string{}
	reds << fs_verb_rows(mut s, 'b1 s3 doc get-doc: its object', fs_doc, auth, 'store-get-doc',
		[store_str(p.doc_hashes[0])], 'GET', p.doc_roots[0], fs_get_faults)
	reds << fs_verb_rows(mut s, 'b2 s3 doc get-doc-text: its object', fs_doc, auth, 'store-get-doc-text',
		[store_str(p.doc_hashes[0])], 'GET', p.doc_roots[0], fs_get_faults)
	reds << fs_verb_rows(mut s, 'b3 s3 doc iter-docs: one object', fs_doc, auth, 'store-iter-docs',
		[]cx.Node{}, 'GET', p.doc_roots[1], fs_get_faults)
	reds << fs_verb_rows(mut s, 'b4 s3 doc store-verify: one object', fs_doc, auth, 'store-verify',
		[]cx.Node{}, 'GET', p.doc_roots[1], fs_get_faults)
	fs_srv_stop(mut s)
	fs_report('b (s3 document)', reds)
	assert reds.len == 0
}

// ── e: the bucket lineage at a writable open (cx-platform-store#119) ────

const fs_lin = 'sub/.cxstore-lineage/'

// fs_lineage_snap: the bucket's lineage keys and their bytes.
fn fs_lineage_snap(mut s FsSrv) map[string]string {
	mut m := map[string]string{}
	s.mu.lock()
	for k, v in s.blobs {
		if k.starts_with(fs_lin) {
			m[k] = v.bytestr()
		}
	}
	s.mu.unlock()
	return m
}

fn fs_snap_same(a map[string]string, b map[string]string) bool {
	if a.len != b.len {
		return false
	}
	for k, v in a {
		if bv := b[k] {
			if bv != v {
				return false
			}
		} else {
			return false
		}
	}
	return true
}

// fs_lineage_writes: the PUTs and DELETEs under the lineage prefix since the
// last arm (read after disarm).
fn fs_lineage_writes(mut s FsSrv) (int, int) {
	s.mu.lock()
	np := s.puts.filter(it.starts_with(fs_lin)).len
	nd := s.dels.filter(it.starts_with(fs_lin)).len
	s.mu.unlock()
	return np, nd
}

// fs_lineage_rows: each fault armed while the store opens WRITABLE. Green =
// the open is an error (never CXER1120 / CXER1121 for a no-answer / reset /
// status fault), the fault was reached, the open PUT and DELETEd nothing
// under the lineage prefix, and the lineage keys and bytes are unchanged.
fn fs_lineage_rows(mut s FsSrv, site string, contains string, faults []string) []string {
	mut reds := []string{}
	for f in faults {
		before := fs_lineage_snap(mut s)
		s.arm(FsRule{
			method:   'GET'
			contains: contains
			fault:    f
		})
		h := store_open_impl(fs_sub, '', '', false, true, fs_none)
		hits, _ := s.disarm()
		np, nd := fs_lineage_writes(mut s)
		ans := if fs_handle_ok(h) { 'an open handle' } else { fs_answer_of(h) }
		fs_close(h)
		same := fs_snap_same(before, fs_lineage_snap(mut s))
		extra := ' [lineage PUT ${np} DELETE ${nd}, keys and bytes ${if same {
			'unchanged'
		} else {
			'CHANGED'
		}}]'
		if !fs_judge(site, ans, hits, f, extra) || np != 0 || nd != 0 || !same {
			if np != 0 || nd != 0 || !same {
				eprintln('FS ROW ${site}/${f} RED the open wrote the lineage${extra}')
			}
			reds << '${site}/${f}'
		}
	}
	return reds
}

// fs_lineage_segs: the lineage segment keys of the bucket, sorted.
fn fs_lineage_segs(mut s FsSrv) []string {
	mut ks := fs_lineage_snap(mut s).keys().filter(it.contains('-S-'))
	ks.sort()
	return ks
}

// fs_lineage_commit gives the bucket's current generation segments: a clean
// writable open, three puts, close.
fn fs_lineage_commit(tag string) {
	h := store_open_impl(fs_sub, '', '', false, true, fs_none)
	assert fs_handle_ok(h), 'control ${tag}: the clean open failed: ${fs_answer_of(h)}'
	for i in 0 .. 3 {
		fs_put(h, '[ctl [t "${tag}"] [n ${i}]]')
	}
	fs_close(h)
}

// fs_lineage_control: the reseed road that stays (a lineage really absent, a
// torn segment, a position gap): the writable open succeeds, PUTs exactly one
// new full object and no fault is involved.
fn fs_lineage_control(mut s FsSrv, row string, want_put int) bool {
	s.arm(FsRule{
		method:   'NONE'
		contains: '\x00'
		fault:    'noanswer'
	})
	h := store_open_impl(fs_sub, '', '', false, true, fs_none)
	s.disarm()
	np, nd := fs_lineage_writes(mut s)
	ok_open := fs_handle_ok(h)
	ans := if ok_open { 'an open handle' } else { fs_answer_of(h) }
	fs_close(h)
	full := fs_lineage_snap(mut s).keys().filter(it.ends_with('-full')).len
	ok := ok_open && np == want_put && full == 1
	eprintln('FS ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want an open handle + ${want_put} lineage PUT + one full object, got ${ans}, lineage PUT ${np} DELETE ${nd}, full objects ${full}')
	return ok
}

fn test_fs_e_s3_lineage_at_open() {
	mut s, _ := fs_fixture()
	mut reds := []string{}
	// a writable open: a lineage read that failed must fail the open, never
	// reseed (and rewrite) the bucket's lineage as if it were absent
	// cx-platform-store#115 S2: the refs base of an s3 subtree store names its
	// lineage generation and the open PROBES it (GET full, rollups, acts; no
	// LIST). The LIST stays the reader of a base that names none (a store
	// written before S2): e1 reads the fixture rewritten to that layout.
	base_key := 'sub/.cxstore-manifest'
	s.mu.lock()
	nb := (s.blobs[base_key] or { panic('fixture: no refs base') }).bytestr()
	hdr := nb.all_before('\n').split('\t')
	s.blobs[base_key] = ('${hdr[0]}\t${hdr[1]}\n' + nb.all_after_first('\n')).bytes()
	s.mu.unlock()
	assert hdr.len == 3, 'fixture: the refs base names the lineage generation: ${hdr}'
	reds << fs_lineage_rows(mut s, 'e1 s3 writable open: lineage LIST', 'list-type=2',
		fs_get_faults)
	s.mu.lock()
	s.blobs[base_key] = nb.bytes()
	s.mu.unlock()
	reds << fs_lineage_rows(mut s, 'e2 s3 writable open: lineage full object', '-full',
		fs_get_faults)
	// #115 S2: a lineage past 256 acts — a rollup of acts 1..256, then acts
	// past it — and the same rule for the probe's other two reads
	h := store_open_impl(fs_sub, '', '', false, true, fs_none)
	assert fs_handle_ok(h), 'e3 / e4 fixture: the clean open failed: ${fs_answer_of(h)}'
	for i in 0 .. 300 {
		fs_put(h, '[act [n ${i}]]')
	}
	fs_close(h)
	s.mu.lock()
	has_roll := s.blobs.keys().any(it.starts_with(fs_lin) && it.contains('-R-'))
	has_act := s.blobs.keys().any(it.starts_with(fs_lin) && it.ends_with('-S-0000000000000120'))
	snap := s.blobs.clone()
	s.mu.unlock()
	assert has_roll && has_act, 'e3 / e4 fixture: a rollup and act 0x120 past it'
	reds << fs_lineage_rows(mut s, 'e3 s3 writable open: lineage rollup', '-R-', fs_get_faults)
	// a cut row read as present reseeds (the http framing class of e2's cut
	// rows): e4 reads the 300-act bucket again
	s.mu.lock()
	s.blobs = snap.clone()
	s.mu.unlock()
	reds << fs_lineage_rows(mut s, 'e4 s3 writable open: lineage act past the last rollup',
		'-S-0000000000000120', fs_get_faults)
	// controls (green on main): the reseed road for what it was written for
	mut ctl := []string{}
	// e0a: lineage absent -> the open seeds one full object
	s.mu.lock()
	for k in s.blobs.keys() {
		if k.starts_with(fs_lin) {
			s.blobs.delete(k)
		}
	}
	s.mu.unlock()
	if !fs_lineage_control(mut s, 'e0a control: lineage absent -> seed', 1) {
		ctl << 'e0a'
	}
	// e0b: a torn segment -> reseed
	fs_lineage_commit('torn')
	segs := fs_lineage_segs(mut s)
	assert segs.len >= 2, 'control e0b: the commits wrote ${segs.len} lineage segments'
	s.mu.lock()
	tb := s.blobs[segs[segs.len - 1]] or { []u8{} }
	s.blobs[segs[segs.len - 1]] = tb[..tb.len / 2].clone()
	s.mu.unlock()
	if !fs_lineage_control(mut s, 'e0b control: torn segment -> reseed', 1) {
		ctl << 'e0b'
	}
	// e0c: a position gap (a middle segment gone) -> reseed
	fs_lineage_commit('gap')
	segs2 := fs_lineage_segs(mut s)
	assert segs2.len >= 2, 'control e0c: the commits wrote ${segs2.len} lineage segments'
	s.mu.lock()
	s.blobs.delete(segs2[0])
	s.mu.unlock()
	if !fs_lineage_control(mut s, 'e0c control: position gap -> reseed', 1) {
		ctl << 'e0c'
	}
	fs_srv_stop(mut s)
	fs_report('e (s3 lineage)', reds)
	fs_report('e0 (controls)', ctl)
	assert reds.len == 0
	assert ctl.len == 0
}

// ── x: the store wire client through a fault proxy ────────────────────────

@[heap]
struct XpPx {
mut:
	listener &net.TcpListener
	port     int
	acc      &FsAcc = unsafe { nil } // cx-platform-store#138 F1
	target   int
	mu       &sync.Mutex = sync.new_mutex()
	armed    bool
	fault    string
	marker   string // '' = any request
	hits     int
}

@[heap]
struct XpConn {
mut:
	pending bool
	dead    bool
}

fn xp_start(target int) &XpPx {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('px listen: ${err.msg()}') }
	mut px := &XpPx{
		listener: l
		port:     int((l.addr() or { panic('addr') }).port() or { panic('port') })
		target:   target
	}
	px.acc = fs_acc_new(l, px.port)
	px.acc.th = spawn fn [mut px] () {
		for {
			mut c := px.acc.next() or { return }
			mut up := net.dial_tcp('127.0.0.1:${px.target}') or {
				c.close() or {}
				continue
			}
			spawn xp_pair(mut px, mut c, mut up)
		}
	}()
	return px
}

// xp_pair owns both sockets of one relayed connection (cx-platform-store#138
// re-plan 2, the shape tp_pair has had since #122 L1): each direction only
// shuts down, never closes, and the two closes happen here, once each, after
// both directions have ended. A close from one thread under the other's
// blocked read could land on an fd number the process has just handed to
// another socket — the family of #138.
fn xp_pair(mut px XpPx, mut c net.TcpConn, mut up net.TcpConn) {
	mut st := &XpConn{}
	t := spawn xp_up(mut px, mut st, mut c, mut up)
	reset := xp_down(mut px, mut st, mut c, mut up)
	t.wait()
	if reset {
		// the reset fault: SO_LINGER 0, so this one close sends an RST
		lg := [i32(1), i32(0)]!
		C.setsockopt(i32(c.sock.handle), i32(C.SOL_SOCKET), i32(C.SO_LINGER), voidptr(&lg[0]),
			u32(8))
	}
	c.close() or {}
	up.close() or {}
}

// xp_up: client -> server; at the client's end (or a failed write) the
// server's side is half-closed (a FIN towards the server).
fn xp_up(mut px XpPx, mut st XpConn, mut c net.TcpConn, mut up net.TcpConn) {
	for {
		mut b := []u8{len: 65536}
		n := c.read(mut b) or { break }
		if n <= 0 {
			break
		}
		px.mu.lock()
		if px.armed && (px.marker == '' || b[..n].bytestr().contains(px.marker)) {
			st.pending = true
		}
		px.mu.unlock()
		up.write(b[..n]) or { break }
	}
	net.shutdown(up.sock.handle, how: .write)
}

// xp_down: server -> client, with the armed fault; true = a reset (xp_pair
// closes the client's socket with SO_LINGER 0). The faults still cut:
//   noanswer — the client's socket shut both ways: a FIN, no answer
//   cut      — half the answer, then the same FIN
//   reset / cutreset — (half the answer, then) shut for read only, no FIN;
//              the owner's close sends the RST
// In every case the server's socket is shut both ways and the client's for
// read, so xp_up's read returns and xp_pair can close.
fn xp_down(mut px XpPx, mut st XpConn, mut c net.TcpConn, mut up net.TcpConn) bool {
	for {
		mut b := []u8{len: 65536}
		n := up.read(mut b) or { break }
		if n <= 0 {
			break
		}
		px.mu.lock()
		mut fault := ''
		if px.armed && st.pending {
			fault = px.fault
			px.hits++
		}
		px.mu.unlock()
		if fault == '' {
			c.write(b[..n]) or { break }
			continue
		}
		if fault in ['cut', 'cutreset'] {
			c.write(b[..(if n > 1 { n / 2 } else { 1 })]) or {}
			time.sleep(30 * time.millisecond)
		}
		net.shutdown(up.sock.handle, how: .read_and_write)
		if fault in ['reset', 'cutreset'] {
			net.shutdown(c.sock.handle, how: .read)
			return true
		}
		net.shutdown(c.sock.handle, how: .read_and_write)
		return false
	}
	// the server ended: pass the end on, and end xp_up's read
	net.shutdown(c.sock.handle, how: .read_and_write)
	return false
}

const xp_faults = ['noanswer', 'reset', 'cut', 'cutreset']

// xp_attached — cx-platform-store#155: the session is attached (a control
// call, unarmed, answers a good answer) before a fault row arms. The row before
// it tore the connection down, so the row's call would redial first, and the
// dial's handshake (2 reads of xsp_handshake_budget_ms, 5 s, a turn) is not what the
// row reads: a process stopped across it (box-p's runner SIGSTOPs a build lane
// for a timed row) failed the attach before any request left — CXER1101 with
// hits 0. Waits on that event (attached), up to 20 tries; false when it never is.
// A try past the first is printed: it names a control call the box made late.
fn xp_attached(hx cx.Node, site string) bool {
	for i in 0 .. 20 {
		r := store_stdlib_builtin_inner('store-get-alias', [hx, store_str('wa')]) or {
			cx.mk_string('none')
		}
		if fs_answer_of(r) == 'a good answer' {
			if i > 0 {
				eprintln('FS NOTE ${site}: the session attached on control call ${i + 1} (${i} before it did not attach)')
			}
			return true
		}
	}
	return false
}

fn xp_rows(mut px XpPx, hx cx.Node, site string, verb string, extra []cx.Node, marker string) []string {
	mut reds := []string{}
	for f in xp_faults {
		if !xp_attached(hx, '${site}/${f}') {
			eprintln('FS ROW ${site}/${f} RED the session did not attach through the proxy (20 unarmed control calls)')
			reds << '${site}/${f} (no attach)'
			continue
		}
		mut args := [hx]
		args << extra
		px.mu.lock()
		px.armed = true
		px.fault = f
		px.marker = marker
		px.hits = 0
		px.mu.unlock()
		r := store_stdlib_builtin_inner(verb, args) or { cx.mk_string('none') }
		px.mu.lock()
		px.armed = false
		hits := px.hits
		px.mu.unlock()
		// a cut on a binary frame may land as a corrupt frame: only the
		// no-answer / reset faults carry the not-1120 / not-1121 rule
		if !fs_judge(site, fs_answer_of(r), hits, f, '') {
			reds << '${site}/${f}'
		}
	}
	return reds
}

fn test_fs_x_store_wire_client() {
	caps_set_all()
	tmp := os.join_path(os.temp_dir(), 'cx-fsx-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	h := store_stdlib_builtin_inner('store-open', [store_str('file://${tmp}/store')]) or {
		panic('open')
	}
	assert fs_handle_ok(h)
	mut addrs := []string{}
	for i in 0 .. 3 {
		addrs << fs_put(h, '[w [n ${i}] [v "wire-document-${i}-with-some-length"]]')
	}
	store_stdlib_builtin_inner('store-set-alias', [h, store_str('wa'), store_str(addrs[0])]) or {
		panic('alias')
	}
	url := store_stdlib_builtin_inner('store-serve-local', [h, cx.mk_map([
		cx.mk_entry('writer', cx.mk_string('')),
	])]) or { panic('serve-local') }
	assert svc_err_code(url) == '', 'serve-local failed'
	us := store_arg_str(url) or { panic('url') }
	port := us.all_after('127.0.0.1:').all_before('/').int()
	assert port > 0, 'serve-local url ${us}'
	mut px := xp_start(port)
	purl := store_str(us.replace('127.0.0.1:${port}', '127.0.0.1:${px.port}'))
	opts := store_stdlib_builtin_inner('store-principal-opts', [url, store_str('writer')]) or {
		panic('opts')
	}
	hx := store_stdlib_builtin_inner('store-open-opts', [purl, opts]) or { panic('xsp open') }
	assert fs_handle_ok(hx), 'xsp open through the proxy failed: ${fs_answer_of(hx)}'
	ctl := store_stdlib_builtin_inner('store-get-doc', [hx, store_str(addrs[0])]) or {
		cx.mk_string('none')
	}
	assert fs_answer_of(ctl) == 'a good answer', 'control get-doc through the proxy: ${fs_answer_of(ctl)}'
	mut reds := []string{}
	a := store_str(addrs[0])
	reds << xp_rows(mut px, hx, 'x1 wire get-doc', 'store-get-doc', [a], addrs[0])
	reds << xp_rows(mut px, hx, 'x2 wire get-doc-text', 'store-get-doc-text', [a], addrs[0])
	reds << xp_rows(mut px, hx, 'x3 wire store-exists', 'store-exists', [a], addrs[0])
	reds << xp_rows(mut px, hx, 'x4 wire get-alias', 'store-get-alias', [store_str('wa')],
		'')
	reds << xp_rows(mut px, hx, 'x5 wire list-docs', 'store-list-docs', []cx.Node{}, '')
	reds << xp_rows(mut px, hx, 'x6 wire iter-docs', 'store-iter-docs', []cx.Node{}, '')
	fs_close(hx)
	px.acc.stop()
	fs_report('x (store wire client)', reds)
	assert reds.len == 0
}

// ── k: a kept result after a failed visit ────────────────────────────────

const fs_kq = 'SELECT count(*) AS n, sum(total) AS t FROM orders'

fn fs_sql(h cx.Node) string {
	mut env := new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(fs_kq)], mut env) or {
		return 'none'
	}
	c := svc_err_code(r)
	if c != '' {
		return c.all_after('cx-err:')
	}
	return render_canonical(r)
}

fn test_fs_k_kept_result_after_a_failed_visit() {
	// the planar query's prelude resolves cx-platform/store: the registry
	// store_col_cache_test.v's testsuite_begin builds
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
	mut s, _ := fs_fixture()
	url := 's3://bucket/kq'
	hw := store_open_impl(url, '', '', false, true, fs_none)
	assert fs_handle_ok(hw), 'k fixture open: ${fs_answer_of(hw)}'
	mut hs := []string{}
	for i in 1 .. 21 {
		hs << fs_put(hw, '[orders id=${i} total=${i * 10}]')
	}
	msw, _, okw := store_get_open(hw)
	assert okw
	victim := (msw.obj_roots[hs[7]] or { panic('no object for the victim doc') }).hex()
	fs_close(hw)
	h0 := store_open_impl(url, '', '', true, true, fs_none)
	want := fs_sql(h0)
	fs_close(h0)
	if !want.contains('2100') {
		mut env := new_sandbox_env()
		r := store_planar_query_env('store-sql', [store_open_impl(url, '', '', true, true, fs_none),
			cx.mk_string(fs_kq)], mut env) or { cx.mk_string('none') }
		assert false, 'k: the clean answer ${want} holds no sum 2100: ${render_canonical(r)#[..400]}'
	}
	mut reds := []string{}
	for f in ['noanswer', 'reset', '403', '500', 'cut'] {
		h := store_open_impl(url, '', '', true, true, fs_none)
		if e := store_col_cache_apply(h, '5000000') {
			panic('col-cache: ${render_canonical(e)}')
		}
		s.arm(FsRule{
			method:   'GET'
			contains: victim
			fault:    f
		})
		got := fs_sql(h)
		hits, _ := s.disarm()
		after := fs_sql(h)
		fs_close(h)
		ok1 := fs_judge('k1 s3 col-cache SQL: one doc object fails', got, hits, f, '')
		ok2 := after == want
		eprintln('FS ROW k2 the same handle re-read healthy/${f} ${if ok2 { 'GREEN' } else { 'RED' }} want the clean answer ${want}, got ${after}')
		if !ok1 {
			reds << 'k1/${f}'
		}
		if !ok2 {
			reds << 'k2/${f}'
		}
	}
	fs_srv_stop(mut s)
	fs_report('k (kept result)', reds)
	assert reds.len == 0
}

// ── g: the verbs that read objects, on an s3 store (cx-platform-store#125) ──

const fs_g_faults = ['403', '500', 'noanswer', 'reset']
const fs_g = 's3://bucket/g'
const fs_g_kid = 'fsg'
const fs_g_kek_hex = '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff'
const fs_g_nonce = 'a5125a5125a5125a5125a5125a5125a5'
const fs_g_bbox = '[bbox [min-lat 30.0] [max-lat 39.0] [min-lon -125.0] [max-lon -110.0]]'

// the small documents of s3://bucket/g: line values for the range index and
// facets, a point for the spatial index, triples for the graph verbs
const fs_g_docs = ['[line sku=a price=5 qty=2]', '[line sku=b price=12 qty=1]',
	'[place id=1 [point [lat 35.0] [lon -118.0]]]', '[g id=1 [t s=ann p=knows o=bo] [t s=bo p=likes o=tea]]']

type FsGSetup = fn (h cx.Node)

type FsGCall = fn (h cx.Node) cx.Node

// FsG: the published s3://bucket/g. Every whole-store verb reads the victim
// doc; the rows arm its root object (or one non-root object of it).
struct FsG {
mut:
	victim string // the doc every whole-store verb reads
	vroot  string // its root object's hex
	vleaf  string // the hex of one non-root object of it
	blob   string // a blob's key
	broot  string // the blob's object's hex
}

fn fs_g_none(h cx.Node) {}

fn fs_g_kek() {
	os.setenv('CX_STORE_KEK_${fs_g_kid}', fs_g_kek_hex, true)
}

// fs_g_objs: the bucket's keys under prefix
fn fs_g_objs(mut s FsSrv, prefix string) []string {
	s.mu.lock()
	ks := s.blobs.keys().filter(it.starts_with(prefix))
	s.mu.unlock()
	return ks
}

fn fs_g_root(h cx.Node, key string) string {
	ms, _, ok := store_get_open(h)
	assert ok
	return (ms.obj_roots[key] or { panic('no object for ${key}') }).hex()
}

// fs_g_store publishes s3://bucket/g: the small docs and a blob, then (a
// second commit) the victim — 40 items, so it has non-root objects — and
// the alias ga to it.
fn fs_g_store(mut s FsSrv) FsG {
	mut g := FsG{}
	h := store_open_impl(fs_g, '', '', false, true, fs_none)
	assert fs_handle_ok(h), 'g fixture open: ${fs_answer_of(h)}'
	for t in fs_g_docs {
		fs_put(h, t)
	}
	b := store_stdlib_builtin_inner('store-put-blob', [h, cx.mk_string('the blob of group g, some bytes to it')]) or {
		panic('put-blob: none')
	}
	assert svc_err_code(b) == '', 'g fixture put-blob: ${fs_answer_of(b)}'
	g.blob = store_arg_str(b) or { panic('put-blob answered no key') }
	g.broot = fs_g_root(h, g.blob)
	fs_close(h)
	before := fs_g_objs(mut s, 'g/objects/')
	h2 := store_open_impl(fs_g, '', '', false, true, fs_none)
	assert fs_handle_ok(h2), 'g fixture reopen: ${fs_answer_of(h2)}'
	mut items := []string{}
	for i in 0 .. 40 {
		items << '[item [n ${i}] [v "victim-value-${i}-of-group-g"]]'
	}
	g.victim = fs_put(h2, '[mix [line sku=v price=7 qty=3] [place id=9 [point [lat 34.0] [lon -117.0]]] [t s=ann p=knows o=cy] [note "the victim of group g"] ${items.join(' ')}]')
	ar := store_stdlib_builtin_inner('store-set-alias', [h2, store_str('ga'), store_str(g.victim)]) or {
		panic('alias: none')
	}
	assert svc_err_code(ar) == '', 'g fixture alias: ${fs_answer_of(ar)}'
	g.vroot = fs_g_root(h2, g.victim)
	fs_close(h2)
	for k in fs_g_objs(mut s, 'g/objects/') {
		if k !in before && !k.ends_with(g.vroot) {
			g.vleaf = k.all_after_last('/')
			break
		}
	}
	assert g.vleaf != '', 'g fixture: the victim has no non-root object'
	return g
}

fn fs_g_want(fault string) string {
	return if fault in ['401', '403'] { 'CXER1131' } else { 'CXER1101' }
}

// fs_g_judge: group g's want — exactly CXER1131 for a 403, CXER1101 for the
// others (so never CXER1120 / CXER1121, never a good answer / empty / false),
// and the fault reached a request.
fn fs_g_judge(row string, ans string, hits int, fault string) bool {
	want := fs_g_want(fault)
	ok := hits > 0 && ans == want
	why := if hits == 0 { ' (the fault reached no request)' } else { '' }
	eprintln('FS ROW ${row}/${fault} ${if ok { 'GREEN' } else { 'RED' }} want ${want}, got ${ans}${why}')
	return ok
}

fn fs_g_refuse(site string, msg string, mut refused []string) {
	eprintln('FS ROW ${site} REFUSED ${msg}')
	refused << '${site}: ${msg}'
}

// fs_g_rows: first the clean call on its own handle — it must answer `clean`
// ('' = any answer but an error) and fetch a request naming `contains`
// (counted, not faulted), else the family cannot be driven on this store and
// is listed REFUSED with the answer it gave; then, per fault, the store opens
// clean, `setup` runs, the fault is armed and `call` answers.
fn fs_g_rows(mut s FsSrv, site string, url string, auth map[string]string, ro bool, setup FsGSetup, call FsGCall, clean string, method string, contains string, mut refused []string) []string {
	mut reds := []string{}
	h0 := store_open_impl(url, '', '', ro, true, auth)
	if !fs_handle_ok(h0) {
		fs_g_refuse(site, 'the clean open answered ${fs_answer_of(h0)}', mut refused)
		return reds
	}
	setup(h0)
	s.arm(FsRule{
		method:   method
		contains: contains
		fault:    ''
	})
	r0 := call(h0)
	n0, _ := s.disarm()
	fs_close(h0)
	a0 := fs_answer_of(r0)
	if (clean == '' && a0.starts_with('CXER')) || (clean != '' && a0 != clean) {
		fs_g_refuse(site, 'the clean call answered ${a0}', mut refused)
		return reds
	}
	if n0 == 0 {
		fs_g_refuse(site, 'the clean call (${a0}) fetched no request naming ${contains}', mut
			refused)
		return reds
	}
	for f in fs_g_faults {
		h := store_open_impl(url, '', '', ro, true, auth)
		if !fs_handle_ok(h) {
			eprintln('FS ROW ${site}/${f} RED the clean open failed: ${fs_answer_of(h)}')
			reds << '${site}/${f}'
			continue
		}
		setup(h)
		s.arm(FsRule{
			method:   method
			contains: contains
			fault:    f
		})
		r := call(h)
		hits, _ := s.disarm()
		fs_close(h)
		if !fs_g_judge(site, fs_answer_of(r), hits, f) {
			reds << '${site}/${f}'
		}
	}
	return reds
}

fn fs_g_end(mut s FsSrv, name string, reds []string, refused []string) {
	fs_srv_stop(mut s)
	fs_report(name, reds)
	if refused.len > 0 {
		eprintln('FS ${name} refused (listed, not counted red): ${refused.join(' | ')}')
	}
}

fn fs_g_verb(verb string, extra []cx.Node) FsGCall {
	return fn [verb, extra] (h cx.Node) cx.Node {
		mut args := [h]
		args << extra
		return store_stdlib_builtin_inner(verb, args) or { cx.mk_string('none') }
	}
}

// fs_g_to_local: `verb` (clone / migrate / push) from the handle into a new
// local file store under tmp
fn fs_g_to_local(h cx.Node, tmp string, verb string, auth map[string]string) cx.Node {
	dir := os.join_path(tmp, 'dst-${time.now().unix_nano()}')
	dst := store_open_impl('file://${dir}', '', '', false, true, auth)
	if !fs_handle_ok(dst) {
		return dst
	}
	r := store_stdlib_builtin_inner(verb, [h, dst]) or { cx.mk_string('none') }
	fs_close(dst)
	return r
}

fn fs_g_node(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	return doc.elements[0]
}

fn test_fs_g01_query_by_name_index() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_g_rows(mut s, 'g1 s3 query by name index: the victim root', fs_g, fs_none,
		true, fn (h cx.Node) {
		if e := store_name_index_apply(h, 'true') {
			eprintln('g1 name-index: ${fs_answer_of(e)}')
		}
	}, fs_g_verb('store-query', [store_str('//line')]), '', 'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g1 (query by name index)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g02_query_by_range_index() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_g_rows(mut s, 'g2 s3 query by range index: the victim root', fs_g, fs_none,
		true, fn (h cx.Node) {
		if e := store_range_apply(h, '//line/@price') {
			eprintln('g2 range-index: ${fs_answer_of(e)}')
		}
	}, fs_g_verb('store-query', [store_str('//line[> \$_@price 3]')]), '', 'GET', g.vroot, mut
		refused)
	fs_g_end(mut s, 'g2 (query by range index)', reds, refused)
	assert reds.len == 0
}

fn fs_g_spatial(h cx.Node) {
	if e := store_spatial_apply(h, '//place/point') {
		eprintln('spatial-index: ${fs_answer_of(e)}')
	}
}

fn test_fs_g03_query_by_spatial_index() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	q := '//place/point[\$geo:within-bbox \$_ ${fs_g_bbox}]'
	reds := fs_g_rows(mut s, 'g3 s3 query by spatial index: the victim root', fs_g, fs_none,
		true, fs_g_spatial, fs_g_verb('store-query', [store_str(q)]), '', 'GET', g.vroot, mut
		refused)
	fs_g_end(mut s, 'g3 (query by spatial index)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g04_explain_query() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	q := '//place/point[\$geo:within-bbox \$_ ${fs_g_bbox}]'
	reds := fs_g_rows(mut s, 'g4 s3 explain-query (spatial index): the victim root', fs_g,
		fs_none, true, fs_g_spatial, fs_g_verb('store-explain-query', [store_str(q)]), '',
		'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g4 (explain-query)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g05_facets() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	mut reds := []string{}
	spec := [store_str('//line/@sku')]
	// the index arm: a range index on the faceted path (its refresh reads
	// every doc)
	reds << fs_g_rows(mut s, 'g5 s3 facets, index arm: the victim root', fs_g, fs_none, true,
		fn (h cx.Node) {
		if e := store_range_apply(h, '//line/@sku') {
			eprintln('g5 range-index: ${fs_answer_of(e)}')
		}
	}, fs_g_verb('store-facets', spec), '', 'GET', g.vroot, mut refused)
	// the scan arm: no index — sfc_scan decodes every doc
	reds << fs_g_rows(mut s, 'g5 s3 facets, scan arm: the victim root', fs_g, fs_none, true,
		fs_g_none, fs_g_verb('store-facets', spec), '', 'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g5 (facets)', reds, refused)
	assert reds.len == 0
}

fn fs_g_ft_call(h cx.Node) cx.Node {
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [
			cx.mk_element(cx.Element{
				name:  'term'
				items: [cx.mk_string('victim')]
			}),
		]
	})
	return ft_search_store([h, q]) or { cx.mk_string('none') }
}

fn test_fs_g06_full_text() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	mut reds := []string{}
	// the stored index (store.md §6.9), caught up at the search
	reds << fs_g_rows(mut s, 'g6 s3 full-text, stored index: the victim root', fs_g, fs_none,
		true, fn (h cx.Node) {
		if e := store_ft_index_apply(h, 'true') {
			eprintln('g6 ft-index: ${fs_answer_of(e)}')
		}
	}, fs_g_ft_call, '', 'GET', g.vroot, mut refused)
	// the per-call build over every doc
	reds << fs_g_rows(mut s, 'g6 s3 full-text, per-call build: the victim root', fs_g, fs_none,
		true, fs_g_none, fs_g_ft_call, '', 'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g6 (full-text)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g07_get_alias_doc_non_root() {
	// a6 arms the alias target's ROOT object; this row arms a NON-root one
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_g_rows(mut s, 'g7 s3 get-alias-doc: a non-root object of the target', fs_g,
		fs_none, true, fs_g_none, fs_g_verb('store-get-alias-doc', [store_str('ga')]), '',
		'GET', g.vleaf, mut refused)
	fs_g_end(mut s, 'g7 (get-alias-doc)', reds, refused)
	assert reds.len == 0
}

fn fs_g_match_call(h cx.Node) cx.Node {
	return graph_match_store([h, fs_g_node('[t s=ann]')]) or { cx.mk_string('none') }
}

fn test_fs_g08_graph_verbs() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	mut reds := []string{}
	// no triple index: graph_store_all reads every doc
	reds << fs_g_rows(mut s, 'g8 s3 graph match-store, no index: the victim root', fs_g,
		fs_none, true, fs_g_none, fs_g_match_call, '', 'GET', g.vroot, mut refused)
	// the triple index: its refresh reads every doc
	reds << fs_g_rows(mut s, 'g8 s3 graph match-store, triple index: the victim root', fs_g,
		fs_none, true, fn (h cx.Node) {
		if e := store_triple_index_apply(h, 'true') {
			eprintln('g8 triple-index: ${fs_answer_of(e)}')
		}
	}, fs_g_match_call, '', 'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g8 (graph verbs)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g09_subject() {
	// store_subject_docs (push's transfer guard, clone's custody carry) reads
	// each subject-keyed doc: an encrypted s3 store with one subject doc. A
	// subject put needs local key custody, which an s3 store may not have —
	// then the family is listed REFUSED with the put's answer.
	mut s, _ := fs_fixture()
	fs_g_kek()
	auth := {
		'encrypt-key-id': fs_g_kid
	}
	url := 's3://bucket/gs'
	mut refused := []string{}
	mut reds := []string{}
	site := 'g9 s3 subject: push transfer guard over a subject doc'
	mut sroot := ''
	hw := store_open_impl(url, '', '', false, true, auth)
	if !fs_handle_ok(hw) {
		fs_g_refuse(site, 'the encrypted s3 open answered ${fs_answer_of(hw)}', mut refused)
	} else {
		r := store_stdlib_builtin_inner('store-put-doc-text', [hw,
			store_str('[order subject="did:ex:gina" nonce="${fs_g_nonce}" [id 1] [customer [name "Gina"]]]')]) or {
			cx.mk_string('none')
		}
		if svc_err_code(r) != '' {
			fs_g_refuse(site, 'the subject put on an encrypted s3 store answered ${fs_answer_of(r)}', mut
				refused)
		} else {
			sroot = fs_g_root(hw, store_arg_str(r) or { '' })
		}
		fs_close(hw)
	}
	if sroot != '' {
		tmp := os.join_path(os.temp_dir(), 'cx-fsg9-${os.getpid()}')
		os.mkdir_all(tmp) or { panic('mkdir') }
		defer {
			os.rmdir_all(tmp) or {}
		}
		// clean, push refuses a subject doc by name (CXER1144): that refusal
		// is the clean answer
		reds << fs_g_rows(mut s, site, url, auth, true, fs_g_none, fn [tmp] (h cx.Node) cx.Node {
			return fs_g_to_local(h, tmp, 'store-push', map[string]string{})
		}, 'CXER1144', '', sroot, mut refused)
	}
	fs_g_end(mut s, 'g9 (subject)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g10_live_read() {
	// the live replay (changes-since / observe / materialize) of a store
	// slice: every doc at the cursor is read (live_store_doc_rows)
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_g_rows(mut s, 'g10 s3 live read (replay at the cursor): the victim root', fs_g,
		fs_none, true, fs_g_none, fn (h cx.Node) cx.Node {
		at := {
			'd': i64(1000000)
		}
		rows, _, rerr, rok := live_store_replay('live-read', h, '//line', 'd', at, at)
		if !rok {
			return rerr
		}
		return cx.mk_element(cx.Element{
			name:  '__cx_seq__'
			items: rows
		})
	}, '', 'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g10 (live read)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g11_store_verify_arms() {
	mut s, _ := fs_fixture()
	mut refused := []string{}
	mut reds := []string{}
	url := 's3://bucket/gv'
	hw := store_open_impl(url, '', '', false, true, fs_none)
	assert fs_handle_ok(hw), 'g11 fixture open: ${fs_answer_of(hw)}'
	fs_put(hw, '[gv [n 1] [v "store-verify arms"]]')
	fs_close(hw)
	// the code-object arm: no verb writes a code: key any more (A3, the
	// retired computation-identity form), so the key is placed in the open
	// handle's root map, over an object the bucket holds
	payload := 'the code object of g11'.bytes()
	croot := cxstore.object_name(payload)
	chex := croot.hex()
	s.mu.lock()
	s.blobs['gv/objects/${chex[..2]}/${chex}'] = payload
	s.mu.unlock()
	reds << fs_g_rows(mut s, 'g11 s3 store-verify, code-object arm', url, fs_none, true, fn [croot] (h cx.Node) {
		mut ms := store_for_guard(h) or { return }
		store_root_put(mut ms, 'code:fs-g11', croot, false, false)
	}, fs_g_verb('store-verify', []cx.Node{}), '', 'GET', chex, mut refused)
	// the table-column arm (store.md §11.1): only a store that keeps table
	// columns walks it (store_tc_keeps)
	hc := store_open_impl(url, '', '', true, true, fs_none)
	tsite := 'g11 s3 store-verify, table-column arm'
	if fs_handle_ok(hc) {
		ms, _, _ := store_get_open(hc)
		if store_tc_keeps(ms) {
			fs_close(hc)
			eprintln('FS ROW ${tsite} RED the s3 store keeps table columns: this row has no table document to arm — write it')
			reds << tsite
		} else {
			r := store_stdlib_builtin_inner('store-verify', [hc]) or { cx.mk_string('none') }
			fs_close(hc)
			fs_g_refuse(tsite, 'the s3 backend keeps no table columns (store_tc_keeps false; store-verify answered ${fs_answer_of(r)})', mut
				refused)
		}
	} else {
		fs_g_refuse(tsite, 'the clean open answered ${fs_answer_of(hc)}', mut refused)
	}
	fs_g_end(mut s, 'g11 (store-verify arms)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g12_clone_migrate_from_s3() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	tmp := os.join_path(os.temp_dir(), 'cx-fsg12-${os.getpid()}')
	os.mkdir_all(tmp) or { panic('mkdir') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	mut refused := []string{}
	mut reds := []string{}
	reds << fs_g_rows(mut s, 'g12 s3 clone to a local store: the victim root', fs_g, fs_none,
		true, fs_g_none, fn [tmp] (h cx.Node) cx.Node {
		return fs_g_to_local(h, tmp, 'store-clone', map[string]string{})
	}, '', 'GET', g.vroot, mut refused)
	reds << fs_g_rows(mut s, 'g12 s3 migrate to a local store: the victim root', fs_g, fs_none,
		true, fs_g_none, fn [tmp] (h cx.Node) cx.Node {
		return fs_g_to_local(h, tmp, 'store-migrate', map[string]string{})
	}, '', 'GET', g.vroot, mut refused)
	fs_g_end(mut s, 'g12 (clone / migrate from s3)', reds, refused)
	assert reds.len == 0
}

fn test_fs_g13_erase() {
	// erase-subject's plan reads each materialization checkpoint alias's doc
	// (store_erase_checkpoint_victims): an encrypted s3 store with a journal
	// and one checkpoint alias; the rows arm the checkpoint doc's root
	mut s, _ := fs_fixture()
	fs_g_kek()
	auth := {
		'encrypt-key-id': fs_g_kid
	}
	url := 's3://bucket/ge'
	site := 'g13 s3 erase-subject: a checkpoint doc root'
	mut refused := []string{}
	mut reds := []string{}
	mut croot := ''
	hw := store_open_impl(url, '', '', false, true, auth)
	if !fs_handle_ok(hw) {
		fs_g_refuse(site, 'the encrypted s3 open answered ${fs_answer_of(hw)}', mut refused)
	} else {
		fs_put(hw, '[order [id 1] [note "erase family"]]')
		ck := fs_put(hw, '[checkpoint [rows [r n=1] [r n=2]]]')
		ar := store_stdlib_builtin_inner('store-set-alias', [hw, store_str('cx-live/materialization/fsg13'),
			store_str(ck)]) or { cx.mk_string('none') }
		if svc_err_code(ar) != '' {
			fs_g_refuse(site, 'the checkpoint alias answered ${fs_answer_of(ar)}', mut refused)
		} else {
			croot = fs_g_root(hw, ck)
		}
		fs_close(hw)
	}
	if croot != '' {
		// the clean call commits the erasure and its walk purges every
		// checkpoint (store_erase.v ckpt_victims), so each faulted row gets
		// a FRESH checkpoint document and a FRESH subject and arms THAT
		// document's root (design-store125a 14:53; the judge and the wants
		// are fs_g_rows's)
		reds << fs_g13_rows(mut s, site, url, auth, croot, mut refused)
	}
	fs_g_end(mut s, 'g13 (erase)', reds, refused)
	assert reds.len == 0
}

// fs_g13_erase answers journal-erase-subject for `subject` on handle h
fn fs_g13_erase(h cx.Node, subject string) cx.Node {
	jh := journal_stdlib_builtin('journal-attach', [h, store_str('fsg')]) or {
		return cx.mk_string('none')
	}
	if svc_err_code(jh) != '' {
		return jh
	}
	mut env := new_sandbox_env()
	return journal_stdlib_builtin_env('journal-erase-subject', [jh, store_str(subject), cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('dpo')),
		cx.mk_entry('authority', cx.mk_string('rtbf-g13')),
	])], mut env) or { cx.mk_string('none') }
}

// fs_g13_rows is fs_g_rows for g13: the clean call on croot, then per fault
// a fresh checkpoint document under the checkpoint alias (put and closed, so
// the row's open reads it from the bucket), a fresh subject, and the fault
// armed on THAT document's root
fn fs_g13_rows(mut s FsSrv, site string, url string, auth map[string]string, croot string, mut refused []string) []string {
	mut reds := []string{}
	h0 := store_open_impl(url, '', '', false, true, auth)
	if !fs_handle_ok(h0) {
		fs_g_refuse(site, 'the clean open answered ${fs_answer_of(h0)}', mut refused)
		return reds
	}
	s.arm(FsRule{
		method:   'GET'
		contains: croot
		fault:    ''
	})
	r0 := fs_g13_erase(h0, 'did:ex:fsg13')
	n0, _ := s.disarm()
	fs_close(h0)
	a0 := fs_answer_of(r0)
	if a0.starts_with('CXER') {
		fs_g_refuse(site, 'the clean call answered ${a0}', mut refused)
		return reds
	}
	if n0 == 0 {
		fs_g_refuse(site, 'the clean call (${a0}) fetched no request naming ${croot}', mut
			refused)
		return reds
	}
	for f in fs_g_faults {
		hp := store_open_impl(url, '', '', false, true, auth)
		if !fs_handle_ok(hp) {
			eprintln('FS ROW ${site}/${f} RED the setup open failed: ${fs_answer_of(hp)}')
			reds << '${site}/${f}'
			continue
		}
		ck := fs_put(hp, '[checkpoint [rows [r n=1] [r n=2]] [row "${f}"]]')
		ar := store_stdlib_builtin_inner('store-set-alias', [hp, store_str('cx-live/materialization/fsg13'),
			store_str(ck)]) or { cx.mk_string('none') }
		root := fs_g_root(hp, ck)
		fs_close(hp)
		if svc_err_code(ar) != '' {
			eprintln('FS ROW ${site}/${f} RED the fresh checkpoint alias answered ${fs_answer_of(ar)}')
			reds << '${site}/${f}'
			continue
		}
		h := store_open_impl(url, '', '', false, true, auth)
		if !fs_handle_ok(h) {
			eprintln('FS ROW ${site}/${f} RED the clean open failed: ${fs_answer_of(h)}')
			reds << '${site}/${f}'
			continue
		}
		s.arm(FsRule{
			method:   'GET'
			contains: root
			fault:    f
		})
		r := fs_g13_erase(h, 'did:ex:fsg13-${f}')
		hits, _ := s.disarm()
		fs_close(h)
		if !fs_g_judge(site, fs_answer_of(r), hits, f) {
			reds << '${site}/${f}'
		}
	}
	return reds
}

fn test_fs_g14_blob_get() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_g_rows(mut s, 'g14 s3 get-blob: the blob object', fs_g, fs_none, true, fs_g_none,
		fs_g_verb('store-get-blob', [store_str(g.blob)]), '', 'GET', g.broot, mut refused)
	fs_g_end(mut s, 'g14 (blob get)', reds, refused)
	assert reds.len == 0
}

// ── a0s / a0se: a failed HEAD nobody took, then bytes that really are wrong ─

// fs_a0s_row: on `url`, in ONE handle: a clean open; a HEAD answered 503
// through the handle's own s3 backend, its answer ignored (no verb takes the
// record); then the object at `key` (a non-root object, read by no open)
// answered 200 with other bytes; then store-verify. The good bytes are put
// back. Returns (got, hits of the HEAD, the step that answered).
fn fs_a0s_row(mut s FsSrv, url string, auth map[string]string, key string) (string, int, string) {
	h := store_open_impl(url, '', '', true, true, auth)
	if !fs_handle_ok(h) {
		return fs_answer_of(h), 0, 'the clean open'
	}
	fake := []u8{len: 32, init: u8(0xa5)}
	s.arm(FsRule{
		method:   'HEAD'
		contains: fake.hex()
		fault:    '503'
	})
	mut ms := store_for_guard(h) or { panic('a0s: no store') }
	mut reached := false
	if mut be := store_s3_concrete(mut ms) {
		_ := be.has_object(fake)
		reached = true
	}
	hits, _ := s.disarm()
	if !reached {
		eprintln('a0s: ${url} has no s3 backend to take the HEAD')
	}
	s.mu.lock()
	good := s.blobs[key] or { []u8{} }
	s.blobs[key] = 'not the object these bytes are named for'.bytes()
	s.mu.unlock()
	r := store_stdlib_builtin_inner('store-verify', [h]) or { cx.mk_string('none') }
	s.mu.lock()
	s.blobs[key] = good
	s.mu.unlock()
	fs_close(h)
	return fs_answer_of(r), hits, 'store-verify'
}

// fs_a0s_leaf: the key of one non-root object under prefix/objects/
fn fs_a0s_leaf(mut s FsSrv, prefix string, root string) string {
	for k in fs_g_objs(mut s, '${prefix}/objects/') {
		if !k.ends_with(root) {
			return k
		}
	}
	assert false, 'a0s: ${prefix} has no non-root object'
	return ''
}

fn test_fs_a0s_wrong_bytes_after_an_untaken_failed_head() {
	mut s, p := fs_fixture()
	// a0s (judged): the plain s3 subtree store — S3ObjectBackend.get_object
	// finds the wrong bytes itself; the 503 HEAD before it says nothing
	// about this object, so the answer is corruption. The spoiled object is
	// doc1's non-root leaf1 (as a0's), spoiled after the clean open.
	mut lk := ''
	for k in fs_g_objs(mut s, 'sub/objects/') {
		if k.ends_with(p.leaf1) {
			lk = k
		}
	}
	assert lk != '', 'a0s: no key for leaf1'
	got, hits, step := fs_a0s_row(mut s, fs_sub, fs_none, lk)
	ok := hits > 0 && got == 'CXER1120'
	why := if hits == 0 { ' (the HEAD fault reached no request)' } else { '' }
	eprintln('FS ROW a0s s3 503 HEAD untaken, then wrong bytes ${if ok { 'GREEN' } else { 'RED' }} want CXER1120, got ${got} at ${step}${why}')
	// a0se (judged — https://github.com/cx-home/cx-platform-store/issues/129):
	// an ENCRYPTED s3 store — the wrapper, not the backend, finds the wrong
	// bytes (get_object_raw has no hash); the answer is corruption all the same
	mut eok := false
	fs_g_kek()
	auth := {
		'encrypt-key-id': fs_g_kid
	}
	hw := store_open_impl('s3://bucket/a0se', '', '', false, true, auth)
	if fs_handle_ok(hw) {
		mut sb := []string{}
		for i in 0 .. 40 {
			sb << '[item [n ${i}] [v "encrypted-value-${i}"]]'
		}
		d := fs_put(hw, '[enc ${sb.join(' ')}]')
		eroot := fs_g_root(hw, d)
		fs_close(hw)
		ek := fs_a0s_leaf(mut s, 'a0se', eroot)
		egot, ehits, estep := fs_a0s_row(mut s, 's3://bucket/a0se', auth, ek)
		eok = ehits > 0 && egot == 'CXER1120'
		ewhy := if ehits == 0 { ' (the HEAD fault reached no request)' } else { '' }
		eprintln('FS ROW a0se encrypted s3 503 HEAD untaken, then wrong bytes ${if eok { 'GREEN' } else { 'RED' }} want CXER1120, got ${egot} at ${estep}, HEAD hits ${ehits}${ewhy}')
	} else {
		eprintln('FS ROW a0se RED the encrypted s3 open answered ${fs_answer_of(hw)}')
	}
	fs_srv_stop(mut s)
	fs_report('a0s', if ok { []string{} } else { ['a0s'] })
	fs_report('a0se', if eok { []string{} } else { ['a0se'] })
	assert ok
	assert eok
}

// a0sm (judged — cx-platform-store#129 amendment, design-store125a 15:1x):
// on ONE handle of an encrypted s3 store, one object is read through the
// wrapper with wrong bytes and NOBODY asks (the store's graph getter, as the
// reachability walk of #128 reads); then a verb whose fetch of ANOTHER
// object answers 500 must answer CXER1101 — the wrapper's open_failed is its
// last read only, never a stale flag that turns a real fetch failure into
// corruption (CXER1120).
fn test_fs_a0sm_stale_open_failed_then_a_real_fetch_failure() {
	mut s, _ := fs_fixture()
	fs_g_kek()
	auth := {
		'encrypt-key-id': fs_g_kid
	}
	url := 's3://bucket/a0sm'
	mut ok := false
	hw := store_open_impl(url, '', '', false, true, auth)
	if !fs_handle_ok(hw) {
		eprintln('FS ROW a0sm RED the encrypted s3 open answered ${fs_answer_of(hw)}')
	} else {
		mut sb := []string{}
		for i in 0 .. 40 {
			sb << '[item [n ${i}] [v "a0sm-value-${i}"]]'
		}
		d1 := fs_put(hw, '[enc1 ${sb.join(' ')}]')
		d2 := fs_put(hw, '[enc2 [note "the doc whose root answers 500"]]')
		r1 := fs_g_root(hw, d1)
		r2 := fs_g_root(hw, d2)
		fs_close(hw)
		ek := fs_a0s_leaf(mut s, 'a0sm', r1)
		leaf := ek.all_after_last('/')
		// probe (printed, not judged): on its own handle, does the spoiled
		// read reach the wrapper (open_failed set)?
		hp := store_open_impl(url, '', '', true, true, auth)
		if fs_handle_ok(hp) {
			mut pms := store_for_guard(hp) or { panic('a0sm probe: no store') }
			s.mu.lock()
			pgood := s.blobs[ek] or { []u8{} }
			s.blobs[ek] = 'not the object these bytes are named for'.bytes()
			s.mu.unlock()
			pans := if _ := store_graph_getter(pms).get(hex_to_bytes_a0sm(leaf)) { 'answered' } else { 'none' }
			s.mu.lock()
			s.blobs[ek] = pgood
			s.mu.unlock()
			mut flag := 'no wrapper'
			if mut wb := pms.obj_backend {
				if mut wb is cxstore.EncryptingWrapper {
					flag = '${wb.take_open_failed()}'
				}
			}
			eprintln('FS a0sm probe: leaf ${ek} (d1 root ${r1}, d2 root ${r2}); the spoiled read ${pans}, open_failed ${flag}')
			fs_close(hp)
		}
		h := store_open_impl(url, '', '', true, true, auth)
		assert fs_handle_ok(h), 'a0sm reopen: ${fs_answer_of(h)}'
		mut ms := store_for_guard(h) or { panic('a0sm: no store') }
		// (1) the wrong bytes, read through the wrapper, nobody asking
		s.mu.lock()
		good := s.blobs[ek] or { []u8{} }
		s.blobs[ek] = 'not the object these bytes are named for'.bytes()
		s.mu.unlock()
		lb := hex_to_bytes_a0sm(leaf)
		spoiled := if _ := store_graph_getter(ms).get(lb) { 'answered' } else { 'none' }
		s.mu.lock()
		s.blobs[ek] = good
		s.mu.unlock()
		// (2) a verb whose fetch of another object answers 500
		s.arm(FsRule{
			method:   'GET'
			contains: r2
			fault:    '500'
		})
		r := store_stdlib_builtin_inner('store-get-doc-text', [h, store_str(d2)]) or {
			cx.mk_string('none')
		}
		hits, _ := s.disarm()
		fs_close(h)
		got := fs_answer_of(r)
		ok = hits > 0 && spoiled == 'none' && got == 'CXER1101'
		why := if hits == 0 { ' (the 500 reached no request)' } else if spoiled != 'none' { ' (the spoiled read ${spoiled})' } else { '' }
		eprintln('FS ROW a0sm encrypted s3 wrong bytes read unasked, then a 500 on another object ${if ok { 'GREEN' } else { 'RED' }} want CXER1101, got ${got}${why}')
	}
	fs_srv_stop(mut s)
	fs_report('a0sm', if ok { []string{} } else { ['a0sm'] })
	assert ok
}

fn hex_to_bytes_a0sm(h string) []u8 {
	mut b := []u8{cap: h.len / 2}
	for i := 0; i + 1 < h.len; i += 2 {
		b << u8(h[i..i + 2].parse_uint(16, 8) or { panic('a0sm: not hex: ${h}') })
	}
	return b
}

// ── gw: a refused object PUT (reported, not judged) ──────────────────────

fn test_fs_gw_put_refused_control() {
	mut s, _ := fs_fixture()
	url := 's3://bucket/gw'
	for f in ['403', '500'] {
		h := store_open_impl(url, '', '', false, true, fs_none)
		if !fs_handle_ok(h) {
			eprintln('FS ROW gw control PUT/${f} REFUSED the open answered ${fs_answer_of(h)}')
			continue
		}
		s.arm(FsRule{
			method:   'PUT'
			contains: 'gw/objects/'
			fault:    f
		})
		r := store_stdlib_builtin_inner('store-put-doc-text', [h,
			store_str('[gw [fault "${f}"] [v "a put whose object PUT is refused"]]')]) or {
			cx.mk_string('none')
		}
		c := store_stdlib_builtin_inner('store-close', [h]) or { cx.mk_string('none') }
		hits, _ := s.disarm()
		eprintln('FS ROW gw control put-doc-text PUT/${f} (reported, not judged) put answered ${fs_answer_of(r)}, close answered ${fs_answer_of(c)}, PUT hits ${hits}')
	}
	fs_srv_stop(mut s)
}

// ── the source check (cx-platform-store#125 design points 1, 3, 5) ───────

// the CXER1120 sites with no store in scope: a wire client relaying the far
// side's own answer (file, function, reason)
const fs_src_allowed = [
	['store_grpc_client.v', 'grpc_client_status_err',
		"no store in scope: the gRPC client relays the far side's status"],
	['store_get_alias_doc.v', 'gad_wire_reply',
		"no store in scope: the alias-doc wire reply relays the daemon's own answer"],
	['store_xsp_client.v', 'xsp_client_put',
		"no store in scope: the xsp client relays the far side's answer to a put"],
	['stdlib_store.v', 'store_open_integrity_err',
		"no store in scope: the open's refusal before a store exists (stated model / encoding vs the on-disk marker, an encrypted s3 store's KEK that does not resolve)"],
	['stdlib_store.v', 'store_load_open_err',
		"no store in scope: a load's message map; its fetch failures are the open rows a / b / e"],
	['store_get_alias_doc.v', 'gad_wire_doc',
		'no store in scope: the bytes are in hand (a wire reply that does not parse or rehash)'],
	['store_shred_reach.v', 'grp_shred_reach_start',
		'no store in scope: the placement journal refused, no MemStore'],
]

const fs_src_lit = "mk_err('cx-err:CXER1120'"

fn fs_src_fn_name(line string) string {
	mut r := line.all_after('fn ').trim_space()
	if r.starts_with('(') {
		r = r.all_after(')').trim_space()
	}
	mut end := r.len
	for j, c in r {
		if c == `(` || c == `[` || c == ` ` {
			end = j
			break
		}
	}
	return r[..end]
}

fn fs_src_allowed_reason(file string, fname string) string {
	for a in fs_src_allowed {
		if a[0] == file && a[1] == fname {
			return a[2]
		}
	}
	return ''
}

fn test_fs_source_one_integrity_constructor_and_no_skipped_read() {
	dir := os.dir(@FILE)
	mut files := os.ls(dir) or { panic('ls ${dir}: ${err.msg()}') }
	files.sort()
	mut sites := 0
	mut by_fn := map[string]int{}
	mut skips := []string{}
	for f in files {
		if !f.ends_with('.v') || f.ends_with('_test.v') {
			continue
		}
		text := os.read_file(os.join_path(dir, f)) or { panic('read ${f}: ${err.msg()}') }
		lines := text.split_into_lines()
		mut cur := '(file scope)'
		for i, line in lines {
			if line.starts_with('fn ') || line.starts_with('pub fn ') {
				cur = fs_src_fn_name(line)
			}
			t := line.trim_space()
			if t.starts_with('//') {
				continue
			}
			n := t.count(fs_src_lit)
			if n > 0 {
				sites += n
				by_fn['${f} ${cur}'] = (by_fn['${f} ${cur}'] or { 0 }) + n
			}
			// (ii) a failed doc read skipped with no error: the call and
			// 'or { continue }' in one statement (on its line, or the
			// 'or {' / 'continue' / '}' spelled over the next two)
			if t.contains('store_doc_text(') || t.contains('store_doc_node(') {
				mut stmt := t
				if t.ends_with('or {') && i + 2 < lines.len {
					stmt = '${t} ${lines[i + 1].trim_space()} ${lines[i + 2].trim_space()}'
				}
				if stmt.contains('or { continue }') {
					skips << '${f}:${i + 1} ${t}'
				}
			}
		}
	}
	mut keys := by_fn.keys()
	keys.sort()
	mut fns := 0
	mut allowed := 0
	for k in keys {
		file := k.all_before(' ')
		fname := k.all_after(' ')
		reason := fs_src_allowed_reason(file, fname)
		if reason != '' {
			allowed++
			eprintln('FS SOURCE allowed ${file} ${fname} sites=${by_fn[k]} (${reason})')
		} else {
			fns++
			eprintln('FS SOURCE fn ${file} ${fname} sites=${by_fn[k]}')
		}
	}
	eprintln('FS SOURCE CXER1120 sites=${sites} functions=${fns} (plus ${allowed} listed no-store functions)')
	for sk in skips {
		eprintln('FS SOURCE skip ${sk}')
	}
	eprintln('FS SOURCE skips=${skips.len}')
	fs_report('source (CXER1120 functions beyond one + skipped reads)', if fns == 1
		&& skips.len == 0 { []string{} } else { ['functions=${fns}', 'skips=${skips.len}'] })
	assert fns == 1, 'the literal CXER1120 is written in ${fns} functions (want 1 plus the listed no-store sites)'
	assert skips.len == 0, '${skips.len} doc reads are skipped on failure with no error'
}

// ── h: the reachability walk's callers (cx-platform-store#128) ─────────────
//
// cxstore.mark_live skips an object whose get fails and says nothing; each
// caller in vcx/store on a store that fetches must ask store_miss_pending
// after the walk and answer store_miss_err instead of acting on a short live
// set. h1 store-gc / h2 store-prune on s3://bucket/g with the victim root
// answered 403 / 500 / no answer / reset: the code (fs_g_want), and nothing
// dropped — the bucket's objects (key + bytes) the same after, and every root
// key read on a clean reopen answers as it did before. h3 the replication send
// of a blob root (vis_class_root): no class root answered and nothing put in
// the class sink, the code from store_miss_err. h4 control: the pack rewrite
// (store_cxpack_compact) of a local store reads local packs — every key reads
// after. hs the source check: every mark_live( in the non-test vcx/store/*.v
// is followed in its function by store_miss_pending( or listed with a reason.

// fs_h_objs: the bucket's objects under prefix, key -> bytes
fn fs_h_objs(mut s FsSrv, prefix string) map[string]string {
	mut m := map[string]string{}
	s.mu.lock()
	for k, v in s.blobs {
		if k.starts_with(prefix) {
			m[k] = v.bytestr()
		}
	}
	s.mu.unlock()
	return m
}

// fs_h_reads: on a clean read-only open of url, every root key -> its read's
// answer (the doc text, or the blob's bytes, or the error code)
fn fs_h_reads(url string) map[string]string {
	mut m := map[string]string{}
	h := store_open_impl(url, '', '', true, true, fs_none)
	if !fs_handle_ok(h) {
		m['(open)'] = fs_answer_of(h)
		return m
	}
	ms, _, ok := store_get_open(h)
	assert ok
	for k in store_root_keys(ms) {
		verb := if store_root_is_blob(ms, k) { 'store-get-blob' } else { 'store-get-doc-text' }
		r := store_stdlib_builtin_inner(verb, [h, store_str(k)]) or { cx.mk_string('none') }
		c := fs_answer_of(r)
		m[k] = if c == 'a good answer' { render_canonical(r) } else { c }
	}
	fs_close(h)
	return m
}

// fs_h_same: what changed between two snapshots ('' = none)
fn fs_h_same(what string, a map[string]string, b map[string]string) string {
	mut d := []string{}
	for k, v in a {
		if w := b[k] {
			if w != v {
				d << 'changed ${k}'
			}
		} else {
			d << 'gone ${k}'
		}
	}
	for k, _ in b {
		if k !in a {
			d << 'new ${k}'
		}
	}
	if d.len == 0 {
		return ''
	}
	return '${what}: ${d.len} (${d#[..3].join(', ')})'
}

// fs_h_rows: fs_g_rows for a verb that writes (gc / prune): the clean call
// must answer and fetch the armed key (else REFUSED); then per fault the
// answer is judged AND, with the stub healthy again, the bucket's objects
// and every key's read are what they were before the call
fn fs_h_rows(mut s FsSrv, site string, url string, verb string, contains string, mut refused []string) []string {
	mut reds := []string{}
	h0 := store_open_impl(url, '', '', false, true, fs_none)
	if !fs_handle_ok(h0) {
		fs_g_refuse(site, 'the clean open answered ${fs_answer_of(h0)}', mut refused)
		return reds
	}
	s.arm(FsRule{
		method:   'GET'
		contains: contains
		fault:    ''
	})
	r0 := store_stdlib_builtin_inner(verb, [h0]) or { cx.mk_string('none') }
	n0, _ := s.disarm()
	fs_close(h0)
	a0 := fs_answer_of(r0)
	if a0.starts_with('CXER') || a0 == 'none' {
		fs_g_refuse(site, 'the clean call answered ${a0}', mut refused)
		return reds
	}
	if n0 == 0 {
		fs_g_refuse(site, 'the clean call (${a0}) fetched no request naming ${contains}', mut
			refused)
		return reds
	}
	for f in fs_g_faults {
		objs := fs_h_objs(mut s, 'g/objects/')
		reads := fs_h_reads(url)
		h := store_open_impl(url, '', '', false, true, fs_none)
		if !fs_handle_ok(h) {
			eprintln('FS ROW ${site}/${f} RED the clean open failed: ${fs_answer_of(h)}')
			reds << '${site}/${f}'
			continue
		}
		s.arm(FsRule{
			method:   'GET'
			contains: contains
			fault:    f
		})
		r := store_stdlib_builtin_inner(verb, [h]) or { cx.mk_string('none') }
		hits, _ := s.disarm()
		fs_close(h)
		mut ok := fs_g_judge(site, fs_answer_of(r), hits, f)
		lost := [fs_h_same('bucket objects', objs, fs_h_objs(mut s, 'g/objects/')),
			fs_h_same('reads', reads, fs_h_reads(url))].filter(it != '')
		if lost.len > 0 {
			eprintln('FS ROW ${site}/${f} RED dropped: ${lost.join('; ')}')
			ok = false
		}
		if !ok {
			reds << '${site}/${f}'
		}
	}
	return reds
}

fn test_fs_h1_gc_on_s3() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_h_rows(mut s, 'h1 s3 store-gc: the victim root', fs_g, 'store-gc', g.vroot, mut
		refused)
	fs_g_end(mut s, 'h1 (gc on s3)', reds, refused)
	assert reds.len == 0
}

fn test_fs_h2_prune_on_s3() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	reds := fs_h_rows(mut s, 'h2 s3 store-prune: the victim root', fs_g, 'store-prune',
		g.vroot, mut refused)
	fs_g_end(mut s, 'h2 (prune on s3)', reds, refused)
	assert reds.len == 0
}

// fs_h3_send: the replication send's class root of `key` at class c1 on a
// fresh handle of url — (answer, class objects put). The answer: 'a good
// answer' when a class root came back, else store_miss_err's code, else none.
fn fs_h3_send(url string, key string) (string, int) {
	h := store_open_impl(url, '', '', true, true, fs_none)
	if !fs_handle_ok(h) {
		return 'open ${fs_answer_of(h)}', 0
	}
	mut ms, _, ok := store_get_open(h)
	assert ok
	mut ans := 'none'
	if _ := vis_class_root(mut ms, h, 'c1', key) {
		ans = 'a good answer'
	} else if e := store_miss_err(mut ms) {
		ans = fs_answer_of(e)
	}
	mut put := 0
	if sk := ms.vis_objs['c1'] {
		put = sk.len()
	}
	fs_close(h)
	return ans, put
}

fn test_fs_h3_replication_send_of_a_blob_root() {
	mut s, _ := fs_fixture()
	g := fs_g_store(mut s)
	mut refused := []string{}
	mut reds := []string{}
	site := 'h3 s3 replication send of a blob root: the blob object'
	s.arm(FsRule{
		method:   'GET'
		contains: g.broot
		fault:    ''
	})
	a0, p0 := fs_h3_send(fs_g, g.blob)
	n0, _ := s.disarm()
	if a0 != 'a good answer' || p0 == 0 {
		fs_g_refuse(site, 'the clean call answered ${a0} (${p0} objects)', mut refused)
	} else if n0 == 0 {
		fs_g_refuse(site, 'the clean call fetched no request naming ${g.broot}', mut refused)
	} else {
		for f in fs_g_faults {
			s.arm(FsRule{
				method:   'GET'
				contains: g.broot
				fault:    f
			})
			a, p := fs_h3_send(fs_g, g.blob)
			hits, _ := s.disarm()
			mut ok := fs_g_judge(site, a, hits, f)
			if p != 0 {
				eprintln('FS ROW ${site}/${f} RED ${p} objects put in the class sink (sent short)')
				ok = false
			}
			if !ok {
				reds << '${site}/${f}'
			}
		}
	}
	fs_g_end(mut s, 'h3 (replication send)', reds, refused)
	assert reds.len == 0
}

// h4 control: a local store's pack rewrite reads local packs; every key
// reads the same after a gc and a forced compaction (green before the fix)
fn test_fs_h4_control_pack_rewrite_local() {
	tmp := os.join_path(os.temp_dir(), 'cx-fsh4-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	url := 'file://${tmp}/st'
	h := store_open_impl(url, '', '', false, true, fs_none)
	assert fs_handle_ok(h), 'h4 open: ${fs_answer_of(h)}'
	for t in fs_g_docs {
		fs_put(h, t)
	}
	k := fs_put(h, '[gone [x 1]]')
	fs_close(h)
	before := fs_h_reads(url)
	h2 := store_open_impl(url, '', '', false, true, fs_none)
	assert fs_handle_ok(h2)
	d := store_stdlib_builtin_inner('store-delete-doc', [h2, store_str(k)]) or {
		cx.mk_string('none')
	}
	g := store_stdlib_builtin_inner('store-gc', [h2]) or { cx.mk_string('none') }
	mut ms, _, ok := store_get_open(h2)
	assert ok
	mut cerr := ''
	if ms.backend == 'cxpack' {
		store_cxpack_compact(mut ms) or { cerr = err.msg() }
	}
	backend := ms.backend
	fs_close(h2)
	mut want := before.clone()
	want.delete(k)
	diff := fs_h_same('reads', want, fs_h_reads(url))
	ok4 := backend == 'cxpack' && fs_answer_of(g) == 'a good answer' && cerr == '' && diff == ''
	eprintln('FS ROW h4 local pack rewrite (control) ${if ok4 { 'GREEN' } else { 'RED' }} backend ${backend}, delete ${fs_answer_of(d)}, gc ${fs_answer_of(g)}, compact ${if cerr == '' { 'ok' } else { cerr }}${if diff == '' { '' } else { ', ' + diff }}')
	fs_report('h4 (control: pack rewrite of a local store)', if ok4 { []string{} } else { ['h4'] })
	assert ok4
}

// h5 (cx-platform-store#128 amendment, design-store125a 15:38): erase by
// subject on an encrypted s3 store with a checkpoint document staged in THIS
// session (its objects in the sink), the fault on a non-root object of an
// UNRELATED document put in an earlier session — only erase's reclaim walk
// reads it. The verb answers as its clean call does, and no object of the
// purged checkpoint is left in the sink (an erase never keeps the plaintext
// it erased staged because its reclaim walk met a failed fetch).
const fs_h5 = 's3://bucket/h5'

// fs_h5_row: one erase on a fresh handle — (answer, hits of the armed
// fault, objects of the staged checkpoint left in the sink)
fn fs_h5_row(mut s FsSrv, auth map[string]string, leaf string, fault string, tag string) (string, int, int) {
	h := store_open_impl(fs_h5, '', '', false, true, auth)
	if !fs_handle_ok(h) {
		return 'open ${fs_answer_of(h)}', 0, 0
	}
	ck := fs_put(h, '[checkpoint [rows [r n=1 t="${tag}"] [r n=2 t="${tag}"]] [row "h5 ${tag}"]]')
	ar := store_stdlib_builtin_inner('store-set-alias', [h, store_str('cx-live/materialization/fsh5'),
		store_str(ck)]) or { cx.mk_string('none') }
	if svc_err_code(ar) != '' {
		fs_close(h)
		return 'alias ${fs_answer_of(ar)}', 0, 0
	}
	mut ms, _, ok := store_get_open(h)
	assert ok
	croot := ms.obj_roots[ck] or { panic('h5: no root for the checkpoint') }
	ckobjs := cxstore.mark_live(store_graph_getter(ms), [croot]).keys()
	s.arm(FsRule{
		method:   'GET'
		contains: leaf
		fault:    fault
	})
	r := fs_g13_erase(h, 'did:ex:fsh5-${tag}')
	hits, _ := s.disarm()
	mut left := 0
	for k in ckobjs {
		if ms.obj_sink.has_hex(k) {
			left++
		}
	}
	fs_close(h)
	return fs_answer_of(r), hits, left
}

fn test_fs_h5_erase_reclaim_with_a_failed_walk() {
	mut s, _ := fs_fixture()
	fs_g_kek()
	auth := {
		'encrypt-key-id': fs_g_kid
	}
	site := 'h5 s3 erase-subject, a checkpoint staged this session: a leaf of an unrelated doc'
	mut refused := []string{}
	mut reds := []string{}
	mut leaf := ''
	before := fs_g_objs(mut s, 'h5/objects/')
	hw := store_open_impl(fs_h5, '', '', false, true, auth)
	if !fs_handle_ok(hw) {
		fs_g_refuse(site, 'the encrypted s3 open answered ${fs_answer_of(hw)}', mut refused)
	} else {
		mut items := []string{}
		for i in 0 .. 40 {
			items << '[item [n ${i}] [v "unrelated-value-${i}-of-row-h5"]]'
		}
		u := fs_put(hw, '[unrelated [note "not the subject, not a checkpoint"] ${items.join(' ')}]')
		uroot := fs_g_root(hw, u)
		fs_close(hw)
		for k in fs_g_objs(mut s, 'h5/objects/') {
			if k !in before && !k.ends_with(uroot) {
				leaf = k.all_after_last('/')
				break
			}
		}
		if leaf == '' {
			fs_g_refuse(site, 'the unrelated doc has no non-root object in the bucket', mut
				refused)
		}
	}
	if leaf != '' {
		a0, n0, l0 := fs_h5_row(mut s, auth, leaf, '', 'clean')
		if a0.starts_with('CXER') || a0.starts_with('open') || a0.starts_with('alias') || a0 == 'none' {
			fs_g_refuse(site, 'the clean call answered ${a0}', mut refused)
		} else if n0 == 0 {
			fs_g_refuse(site, 'the clean call (${a0}) fetched no request naming ${leaf}', mut
				refused)
		} else if l0 != 0 {
			fs_g_refuse(site, 'the clean call (${a0}) left ${l0} checkpoint objects in the sink', mut
				refused)
		} else {
			for f in fs_g_faults {
				a, hits, left := fs_h5_row(mut s, auth, leaf, f, f)
				ok := hits > 0 && a == a0 && left == 0
				why := if hits == 0 { ' (the fault reached no request)' } else { '' }
				eprintln('FS ROW ${site}/${f} ${if ok { 'GREEN' } else { 'RED' }} want ${a0} + 0 checkpoint objects left, got ${a} + ${left} left${why}')
				if !ok {
					reds << '${site}/${f}'
				}
			}
		}
	}
	fs_g_end(mut s, 'h5 (erase reclaim with a failed walk)', reds, refused)
	assert reds.len == 0
}

// the mark_live callers that need not ask (file, function, reason)
const fs_h_src_allowed = [
	['store_cxpack.v', 'store_cxpack_compact',
		'local packs: the getter reads the sink and the local pack substrate, no fetch (h4 control)'],
]

fn test_fs_hs_source_every_mark_live_caller_asks() {
	dir := os.dir(@FILE)
	mut files := os.ls(dir) or { panic('ls ${dir}: ${err.msg()}') }
	files.sort()
	mut bad := []string{}
	mut calls := 0
	for f in files {
		if !f.ends_with('.v') || f.ends_with('_test.v') {
			continue
		}
		text := os.read_file(os.join_path(dir, f)) or { panic('read ${f}: ${err.msg()}') }
		lines := text.split_into_lines()
		mut cur := '(file scope)'
		mut pending := []string{} // mark_live calls of the current function not yet followed by the ask
		for i, line in lines {
			if line.starts_with('fn ') || line.starts_with('pub fn ') {
				bad << pending
				pending = []string{}
				cur = fs_src_fn_name(line)
			}
			t := line.trim_space()
			if t.starts_with('//') {
				continue
			}
			if (t.contains('mark_live(') && !t.contains('fn mark_live('))
				|| (t.contains('mark_live_keys(') && !t.contains('fn mark_live_keys(')) {
				calls++
				reason := fs_src_allowed_reason_h(f, cur)
				if reason != '' {
					eprintln('FS SOURCE mark_live allowed ${f}:${i + 1} ${cur} (${reason})')
				} else {
					pending << '${f}:${i + 1} ${cur}'
				}
			}
			if t.contains('store_miss_pending(') && pending.len > 0 {
				for p in pending {
					eprintln('FS SOURCE mark_live asked ${p}')
				}
				pending = []string{}
			}
		}
		bad << pending
	}
	for b in bad {
		eprintln('FS SOURCE mark_live not asked ${b}')
	}
	eprintln('FS SOURCE mark_live calls=${calls} not-asked=${bad.len}')
	fs_report('hs source (mark_live callers that do not ask)', bad)
	assert bad.len == 0, '${bad.len} mark_live callers act on the walk without asking store_miss_pending'
}

fn fs_src_allowed_reason_h(file string, fname string) string {
	for a in fs_h_src_allowed {
		if a[0] == file && a[1] == fname {
			return a[2]
		}
	}
	return ''
}

// ── w: the object-wire client answered 200 with a body that is not the wire's
// answer (cx-platform-store#132) ─────────────────────────────────────────────
// A stub ObjWireTransport answers every request 200 with one of four bodies (a
// captive portal's HTML, empty, a cx element of no wire op, plain text).
//   (a) the RemoteObjectBackend ops each RECORD a failure (ow_take_fail, the op
//       named) and answer the failure form — never present, never an honest
//       absence: 7 ops x 4 bodies
//   (b) push_doc: a non-wire answer to objects-have is an error and no ref is
//       set after it: 4 bodies
//   (c) the verbs of a store opened on the object wire with the stub answer
//       CXER1101 — never true / false / absent / CXER1120 / CXER1121, never a
//       put reported as done — and the request reached the stub: 4 x 4
//   (d) controls: the same client over a loopback to a real daemon — a real
//       absence is still absent with nothing recorded, a real missing-hash
//       answer still uploads, the pushed doc resolves and reads back

const ow_bodies = ['<html><body>captive portal</body></html>', '', '[unexpected]', 'proxy error']

@[heap]
struct OwBox {
mut:
	ops []string
}

struct OwGarbage {
	body string
	box  &OwBox
}

fn (t &OwGarbage) send(op string, query string, body string) (int, string, bool) {
	mut b := unsafe { t.box }
	b.ops << op
	return 200, t.body, true
}

// OwLoop: every request to the in-process store-wire router of a real daemon.
struct OwLoop {
	local cx.Node
	box   &OwBox
}

fn (t &OwLoop) send(op string, query string, body string) (int, string, bool) {
	mut b := unsafe { t.box }
	b.ops << op
	resp := svc_profile_data_op(grpc_synth_req(op, '', body, map[string]string{}, '', ''),
		t.local, op)
	mut status := 0
	if resp.is_element() {
		status = sw_attr(resp.element(), 'status').int()
	}
	return status, svc_response_body(resp), true
}

fn ow_bname(body string) string {
	return if body == '' { 'empty' } else { '"${body#[..14]}"' }
}

// ow_row: an op's answer must be its failure form AND a failure must be recorded.
fn ow_row(site string, failure_form bool, ans string, st int, op string) bool {
	ok := failure_form && st != 0
	eprintln('FS ROW ${site} ${if ok { 'GREEN' } else { 'RED' }} want the failure form + a recorded failure, got ${ans}, recorded ${st}/${op}')
	return ok
}

fn ow_client_store(tr ObjWireTransport, tag string) cx.Node {
	rb, _, _ := store_remote_parse('cx-store+xsp://loopback:1/${tag}/')
	mut ms := &MemStore{
		url:         'cx-store+xsp://loopback:1/${tag}/'
		backend:     'cx-store'
		encoding:    'cxbin'
		compression: 'none'
		is_open:     true
		op_lock:     sync.new_mutex()
		remote:      rb
		obj_backend: cxstore.ObjectBackend(&RemoteObjectBackend{
			transport: tr
		})
	}
	id := store_register(ms)
	return store_handle_element(id, ms)
}

fn test_fs_w_object_wire_non_wire_200() {
	caps_set_all()
	h := cxstore.object_name('[d]'.bytes())
	doc_text := '[wdoc [n 1] [v "object-wire"]]'
	mut reds := []string{}
	mut ctl := []string{}
	for bi, body in ow_bodies {
		bn := ow_bname(body)
		mut box := &OwBox{}
		mut b := &RemoteObjectBackend{
			transport: ObjWireTransport(&OwGarbage{
				body: body
				box:  box
			})
		}
		// (a) seven ops
		has := b.has_object(h)
		s1, o1 := b.ow_take_fail()
		if !ow_row('w-a has_object ${bn}', !has, 'present=${has}', s1, o1) {
			reds << 'w-a/has/${bi}'
		}
		g := b.get_object(h)
		s2, o2 := b.ow_take_fail()
		if !ow_row('w-a get_object ${bn}', g == none, if g == none { 'none' } else { 'bytes' }, s2, o2) {
			reds << 'w-a/get/${bi}'
		}
		r := b.resolve_ref('k1')
		s3, o3 := b.ow_take_fail()
		if !ow_row('w-a resolve_ref ${bn}', r == none, if r == none { 'none' } else { 'a root' }, s3, o3) {
			reds << 'w-a/ref/${bi}'
		}
		ah, ap, aok := b.alias_get('a1')
		s4, o4 := b.ow_take_fail()
		if !ow_row('w-a alias_get ${bn}', !aok, '(${ah}, present=${ap}, ok=${aok})', s4, o4) {
			reds << 'w-a/alias_get/${bi}'
		}
		al := b.alias_list()
		s5, o5 := b.ow_take_fail()
		if !ow_row('w-a alias_list ${bn}', al == none, if l := al { 'a list of ${l.len}' } else { 'none' }, s5, o5) {
			reds << 'w-a/alias_list/${bi}'
		}
		ap2 := b.alias_list_prefix('a')
		s6, o6 := b.ow_take_fail()
		if !ow_row('w-a alias_list_prefix ${bn}', ap2 == none, if l := ap2 { 'a list of ${l.len}' } else { 'none' }, s6, o6) {
			reds << 'w-a/alias_list_prefix/${bi}'
		}
		lg := b.log_advances()
		s7, o7 := b.ow_take_fail()
		if !ow_row('w-a log_advances ${bn}', lg == none, if l := lg { 'a log of ${l.len}' } else { 'none' }, s7, o7) {
			reds << 'w-a/log/${bi}'
		}
		// (b) push_doc: an error, and no refs-set after it
		box.ops.clear()
		pk := b.push_doc(render_canonical(cx.parse(doc_text) or { panic('p') }.elements[0]), 'subtree') or {
			'an error'
		}
		refsets := box.ops.filter(it == 'refs-set').len
		b.ow_take_fail()
		pok := pk == 'an error' && refsets == 0
		eprintln('FS ROW w-b push_doc ${bn} ${if pok { 'GREEN' } else { 'RED' }} want an error and no refs-set, got ${if pk == 'an error' { pk } else { 'a pushed key' }}, refs-set sent ${refsets}, ops ${box.ops}')
		if !pok {
			reds << 'w-b/${bi}'
		}
		// (c) the verbs on a store opened on the object wire with the stub
		mut vbox := &OwBox{}
		hs := ow_client_store(ObjWireTransport(&OwGarbage{
			body: body
			box:  vbox
		}), 'w${bi}')
		addr := cx.cx_text_hash(render_canonical(cx.parse(doc_text) or { panic('p') }.elements[0])) or {
			panic('hash')
		}
		for verb in ['store-exists', 'store-get-doc', 'store-get-alias', 'store-put-doc-text'] {
			vbox.ops.clear()
			arg := match verb {
				'store-get-alias' { store_str('a1') }
				'store-put-doc-text' { store_str(doc_text) }
				else { store_str(addr) }
			}
			res := store_stdlib_builtin_inner(verb, [hs, arg]) or { cx.mk_string('none') }
			ans := fs_answer_of(res)
			hit := vbox.ops.len
			vok := ans == 'CXER1101' && hit > 0
			if verb == 'store-exists' {
				// #132 amendment 1: on a cx-store client store-exists is store_remote_has over the
				// XSP document path, never the object wire — the stub is not asked; reported, not counted
				eprintln('FS REPORT w-cx store-exists ${bn} (XSP path, not the object wire; not counted): got ${ans}, stub requests ${vbox.ops}')
				continue
			}
			eprintln('FS ROW w-c ${verb} ${bn} ${if vok { 'GREEN' } else { 'RED' }} want CXER1101 from the stub, got ${ans}, stub requests ${vbox.ops}')
			if !vok {
				reds << 'w-c/${verb}/${bi}'
			}
		}
		fs_close(hs)
	}
	// (d) controls over a real daemon
	daemon := store_open_impl('mem://fsw-${os.getpid()}', '', '', false, true, map[string]string{})
	mut dbox := &OwBox{}
	mut cb := &RemoteObjectBackend{
		transport: ObjWireTransport(&OwLoop{
			local: daemon
			box:   dbox
		})
	}
	dh := cb.has_object(h)
	ds, _ := cb.ow_take_fail()
	if dh || ds != 0 {
		eprintln('FS ROW w-d has_object absent (control) RED want false + nothing recorded, got ${dh} / ${ds}')
		ctl << 'w-d/has'
	} else {
		eprintln('FS ROW w-d has_object absent (control) GREEN')
	}
	_, dp, dok := cb.alias_get('no-such-alias')
	das, _ := cb.ow_take_fail()
	if dp || !dok || das != 0 {
		eprintln('FS ROW w-d alias_get absent (control) RED want (present=false, ok=true) + nothing recorded, got ${dp} ${dok} ${das}')
		ctl << 'w-d/alias'
	} else {
		eprintln('FS ROW w-d alias_get absent (control) GREEN')
	}
	canon := render_canonical(cx.parse(doc_text) or { panic('p') }.elements[0])
	dbox.ops.clear()
	key := cb.push_doc(canon, 'subtree') or { 'push failed: ${err.msg()}' }
	puts := dbox.ops.filter(it == 'objects-put').len
	root := cb.resolve_ref(key)
	back := if rt := root { cb.reconstruct(rt, 'subtree') or { '' } } else { '' }
	if puts == 0 || back != canon {
		eprintln('FS ROW w-d push_doc uploads + reads back (control) RED objects-put ${puts}, read back ${back == canon}, key ${key}')
		ctl << 'w-d/push'
	} else {
		eprintln('FS ROW w-d push_doc uploads + reads back (control) GREEN objects-put ${puts}')
	}
	fs_close(daemon)
	fs_report('w (object wire, a non-wire 200)', reds)
	fs_report('w-d (controls)', ctl)
	assert reds.len == 0
	assert ctl.len == 0
}

// ── es: the store follows AWS_S3_ENDPOINT to a second stub (cx-platform-store#138) ──
// Two stubs on two ports, the same URL s3://bucket/sub: open / put / close on
// stub 1, stop stub 1 (es) or leave it listening (es0), point AWS_S3_ENDPOINT at
// stub 2, open / put / close again. Every request of the second open must be
// served by stub 2's object on stub 2's port. x20, a fresh pair each time.
// The group runs LAST in the file: its 80 stub endpoints each leave an idle
// keep-alive conn parked in core's http pool (64 in all, evicted after 60 s
// idle), and a full pool closes every later request's conn instead of parking
// it — on macOS the TIME_WAITs then take the whole ephemeral port range
// within seconds (errno 49 at group g, seen on box-1 12-03).

fn fs_es_reqs(stubs []&FsSrv) []int {
	mut n := []int{}
	for st in stubs {
		mut m := unsafe { st }
		m.mu.lock()
		n << m.reqs
		m.mu.unlock()
	}
	return n
}

// fs_es_iter runs one iteration; it returns a row text and whether it is green.
// stop = stop stub 1 before the second open (the es row); false leaves it
// listening (the es0 control).
fn fs_es_iter(mut all []&FsSrv, k int, stop bool) (string, bool) {
	caps_set_all()
	os.setenv('AWS_ACCESS_KEY_ID', 'fault-inject', true)
	os.setenv('AWS_SECRET_ACCESS_KEY', 'fault-inject-secret', true)
	os.setenv('AWS_REGION', 'us-east-1', true)
	mut s1 := fs_srv_start()
	all << s1
	os.setenv('AWS_S3_ENDPOINT', 'http://127.0.0.1:${s1.port}', true)
	h1 := store_open_impl(fs_sub, '', '', false, true, map[string]string{})
	assert fs_handle_ok(h1), 'es: first open failed: ${svc_err_code(h1)}'
	fs_put(h1, '[es [iter ${k}] [stub one]]')
	fs_close(h1)
	if stop {
		fs_srv_stop(mut s1)
	}
	mut s2 := fs_srv_start()
	all << s2
	os.setenv('AWS_S3_ENDPOINT', 'http://127.0.0.1:${s2.port}', true)
	before := fs_es_reqs(all)
	s2.mu.lock()
	l2before := s2.by_local.clone()
	s2.mu.unlock()
	mut others_l2 := 0 // requests on stub 2's port served by another stub's loop
	mut l2others0 := []int{}
	for st in all[..all.len - 1] {
		mut m := unsafe { st }
		m.mu.lock()
		l2others0 << m.by_local[s2.port]
		m.mu.unlock()
	}
	h2 := store_open_impl(fs_sub, '', '', false, true, map[string]string{})
	ok2 := fs_handle_ok(h2)
	if ok2 {
		store_stdlib_builtin_inner('store-put-doc-text', [h2, store_str('[es [iter ${k}] [stub two]]')]) or {}
	}
	fs_close(h2)
	after := fs_es_reqs(all)
	mut s1d := after[all.len - 2] - before[all.len - 2]
	mut s2d := after[all.len - 1] - before[all.len - 1]
	mut otherd := 0
	for i in 0 .. all.len - 2 {
		otherd += after[i] - before[i]
	}
	for i, st in all[..all.len - 1] {
		mut m := unsafe { st }
		m.mu.lock()
		others_l2 += m.by_local[s2.port] - l2others0[i]
		m.mu.unlock()
	}
	s2.mu.lock()
	s2own := s2.by_local[s2.port] - l2before[s2.port]
	s2.mu.unlock()
	green := ok2 && s1d == 0 && otherd == 0 && others_l2 == 0 && s2d > 0 && s2own == s2d
	txt := 'iter ${k}: stub1 :${s1.port} +${s1d} reqs, stub2 :${s2.port} +${s2d} reqs (+${s2own} on its own port), earlier stubs +${otherd}, on stub2\'s port by another stub\'s loop ${others_l2}, second open ${if ok2 { 'ok' } else { svc_err_code(h2) }}'
	// every stub this iteration started is stopped once its counts are read
	// (es0's stub 1 stayed listening through the second open, as its control
	// needs): no listener or accept loop outlives its iteration (#138 re-plan 2)
	if !stop {
		fs_srv_stop(mut s1)
	}
	fs_srv_stop(mut s2)
	return txt, green
}

fn fs_es_rows(row string, stop bool) int {
	mut all := []&FsSrv{}
	mut reds := 0
	// FS_ES_N: a longer read of the same row (#138 re-plan 2, finding 3: x200
	// on Linux); the file's own count is 20
	n := if os.getenv('FS_ES_N').int() > 0 { os.getenv('FS_ES_N').int() } else { 20 }
	for k in 0 .. n {
		txt, green := fs_es_iter(mut all, k, stop)
		if !green {
			reds++
			eprintln('FS ES ${row} RED ${txt}')
		}
	}
	eprintln('FS ROW ${row} ${if reds == 0 { 'GREEN' } else { 'RED' }} ${n - reds} of ${n} iterations served by stub 2 alone on its own port')
	return reds
}

// es0 (the control) runs first, so no stopped stub of es is alive yet.
fn test_fs_es0_endpoint_switch_stub1_listening() {
	reds := fs_es_rows('es0', false)
	fs_report('es0 (control: stub 1 listening)', if reds > 0 { ['es0'] } else { []string{} })
	assert reds == 0
}

fn test_fs_es_endpoint_switch_stub1_stopped() {
	reds := fs_es_rows('es', true)
	fs_report('es (endpoint switch, stub 1 stopped)', if reds > 0 { ['es'] } else { []string{} })
	assert reds == 0
}
