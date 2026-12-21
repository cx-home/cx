module cxnet

import code { HttpReqOpts, IoAddr, IoBinding, IoCond, IoEntry, NetTlsClientOpts, err_code_of, http_attr, http_body_octets, http_do_single, http_elem, http_header_elems, io_binding_has, io_binding_value, io_register_carrier, is_err_value }
import cx
import rand
import sync
import time

// io_carrier_http_notd_wasm32_emcc.v — io's `http://` and `https://` carrier
// (DESIGN-2125 §3.1 / §3.4 / §3.5, piece P3;
// https://github.com/cx-home/cx-private/issues/2125).
//
// A thin adapter over core's http client (http_do_single: the same §4.5
// resolve-and-pin guard and `net` grant, the same mbedTLS dial, the same
// connection pool). What it adds is io's meaning of each call (§3.4) and io's
// one class per situation (§3.5), with the peer's status riding along as the
// cause (`HTTP:<status>`) or the client's own code (`CXER45xx`).
//
//   read    GET (a `Range: bytes=` request for an offset / limit; a 200 to a
//           ranged request is sliced here)                    → the octets
//   write   PUT of the whole body; cond must-not-exist = `If-None-Match: *`,
//           must-exist = `If-Match: *`, version= `If-Match: <etag>`. Every
//           condition is also checked by the client with a HEAD just before
//           the PUT — always, since a peer may ignore If-Match and
//           If-None-Match (nginx's dav PUT applies neither): 404 under
//           must-exist = not-found, 200 under must-not-exist = exists, another
//           version = changed, and no PUT is sent; a non-ETag version
//           (`lm:<Last-Modified>|<length>`) is checked the same way and sent
//           as `If-Match: *`.
//   update  the dispatcher's write with must-exist / version= (above)
//   append  GET + a conditional PUT of the old octets and the new — a
//           version= write on the GET's version, or must-not-exist for a new
//           file, through the same HEAD check; a changed answer or a 412
//           re-reads and retries, three times, then `changed`. A writer that
//           lands between the HEAD and the PUT on a peer that ignores the
//           header is still overwritten: no client closes that window
//   stat    HEAD → kind file, size = Content-Length, modified =
//           Last-Modified, version = the ETag (else `lm:` as above)
//   remove  DELETE
//   rename, list-dir, make-dir — NOT CARRIED: plain http has no listing, no
//           move and no directories (§3.4) → class 'unsupported' (CXER3412)
//
// CLASSES (§3.5). 404 / 410 → not-found; 401 / 403 → permission; 405 / 501
// to a write method → read-only (the same code a read-only mount answers);
// 412 → changed (exists for must-not-exist; not-found when the file is gone);
// 409 → not-found (a missing parent collection, as WebDAV answers); 429 /
// 503 → busy; a refused, unresolvable, timed-out or reset connection →
// unreachable; the `net` grant refusing the host → permission; a TLS
// handshake that fails → auth (the peer's identity was not verified), as the
// ftps carrier answers it.
//
// THE BINDING (§3.3) is optional: plain http(s) needs none. Rows it reads:
// `ca` (PEM trust for a private CA), `server-name` (SNI / the name the
// certificate must carry), `timeout-ms`; `tls: insecure` turns peer
// verification off for that prefix only. A credential bound under `auth` is
// read at the effect point with code.io_binding_value and sent as the
// `Authorization` header value, never kept.

const http_io_max_octets = i64(67108864) // core's http client reads at most 64 MiB a response

pub struct HttpIoCarrier {
	// proof — what the append proof found per peer, kept by the carrier for
	// the process (nil: no append runs through this value)
	proof &HttpAppendProof = unsafe { nil }
}

// HttpAppendProof — per peer (scheme://host:port), whether it applies
// If-Match to a PUT (https://github.com/cx-home/cx-platform-net/issues/32)
@[heap]
struct HttpAppendProof {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	peers map[string]bool
}

fn (mut m HttpAppendProof) known(peer string) ?bool {
	m.mu.lock()
	defer {
		m.mu.unlock()
	}
	return m.peers[peer] or { return none }
}

fn (mut m HttpAppendProof) remember(peer string, applies bool) {
	m.mu.lock()
	m.peers[peer] = applies
	m.mu.unlock()
}

// http_io_carrier_register — io's `http://` and `https://` are carried by
// this family (DESIGN-2125 §3.1), behind the seam as an IoFnCarrier
// (io_carriers.v); called by io_carriers_install.
pub fn http_io_carrier_register() {
	c := new_http_io_carrier()
	io_register_carrier('http', c)
	io_register_carrier('https', c)
}

// new_http_io_carrier — the http carrier as io's seam takes it (IoFnCarrier,
// io_carriers.v): HttpIoCarrier itself does not implement IoCarrier, so V's method
// table for the interface never names it (cx-private#2125 P10X)
pub fn new_http_io_carrier() &IoFnCarrier {
	proof := &HttpAppendProof{}
	return &IoFnCarrier{
		stat_fn:   fn (a IoAddr, b IoBinding) !IoEntry {
			return HttpIoCarrier{}.io_stat(a, b)
		}
		read_fn:   fn (a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
			return HttpIoCarrier{}.io_read(a, b, offset, limit)
		}
		write_fn:  fn (a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
			return HttpIoCarrier{}.io_write(a, b, data, cond)
		}
		append_fn: fn [proof] (a IoAddr, b IoBinding, data []u8) !IoEntry {
			return HttpIoCarrier{
				proof: proof
			}.io_append(a, b, data)
		}
		remove_fn: fn (a IoAddr, b IoBinding) ! {
			HttpIoCarrier{}.io_remove(a, b)!
		}
		rename_fn: fn (from IoAddr, to IoAddr, b IoBinding) ! {
			HttpIoCarrier{}.io_rename(from, to, b)!
		}
		list_fn:   fn (a IoAddr, b IoBinding) ![]IoEntry {
			return HttpIoCarrier{}.io_list(a, b)
		}
		mkdir_fn:  fn (a IoAddr, b IoBinding) ! {
			HttpIoCarrier{}.io_mkdir(a, b)!
		}
	}
}

// http_io_seg_encode — one path segment percent-encoded (RFC 3986 pchar
// minus the sub-delims a server might read specially)
fn http_io_seg_encode(s string) string {
	mut out := []u8{}
	for c in s.bytes() {
		if (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
			|| c in [`-`, `.`, `_`, `~`, `@`, `:`, `!`, `$`, `&`, `'`, `(`, `)`, `*`, `+`, `,`, `;`, `=`] {
			out << c
		} else {
			out << `%`
			out << '0123456789ABCDEF'[c >> 4]
			out << '0123456789ABCDEF'[c & 15]
		}
	}
	return out.bytestr()
}

fn http_io_url(a IoAddr, p string) string {
	dflt := if a.scheme == 'https' { 443 } else { 80 }
	port := if a.port > 0 { a.port } else { dflt }
	host := if a.host.contains(':') { '[${a.host}]' } else { a.host }
	segs := p.split('/').map(http_io_seg_encode(it))
	return '${a.scheme}://${host}:${port}${segs.join('/')}'
}

fn http_io_where(a IoAddr, p string) string {
	port := if a.port > 0 { ':' + a.port.str() } else { '' }
	return a.scheme + '://' + a.host + port + p
}

fn http_io_opts(b IoBinding) HttpReqOpts {
	mut t := NetTlsClientOpts{}
	t.ca = io_binding_row(b, 'ca')
	t.server_name = io_binding_row(b, 'server-name')
	if b.tls == 'insecure' || io_binding_row(b, 'tls') == 'insecure' {
		t.verify = false
	}
	return HttpReqOpts{
		tls:              t
		tls_verify:       t.verify
		tls_ca:           t.ca
		follow_redirects: false
		auto_decompress:  false
		timeout_ms:       io_binding_timeout_ms(b)
	}
}

// HttpIoResp — one exchange's answer, or the client's failure
struct HttpIoResp {
	status  int
	headers map[string]string // lower-cased names, the first of each
	body    []u8
	fail    string // the client's error code ('' = a response arrived)
	message string
}

fn (r HttpIoResp) cause() string {
	return if r.fail != '' { r.fail } else { 'HTTP:${r.status}' }
}

fn (r HttpIoResp) header(name string) string {
	return r.headers[name] or { '' }
}

fn http_io_exchange(method string, a IoAddr, b IoBinding, p string, extra [][]string, body []u8) !HttpIoResp {
	mut hs := extra.clone()
	if io_binding_has(b, 'auth') {
		v := io_binding_value(b, 'auth')!
		hs << ['Authorization', v]
	}
	resp := http_do_single(method, http_io_url(a, p), hs, body, http_io_opts(b))
	if is_err_value(resp) {
		ecode := err_code_of(resp).all_after('cx-err:')
		return HttpIoResp{
			fail:    if ecode == '' { 'CXER4508' } else { ecode }
			message: http_io_err_message(resp)
		}
	}
	e := http_elem(resp) or {
		return HttpIoResp{
			fail:    'CXER4526'
			message: 'the peer answered no response'
		}
	}
	mut headers := map[string]string{}
	for h in http_header_elems(e) {
		n := (http_attr(h, 'name') or { continue }).to_lower()
		if n !in headers {
			headers[n] = http_attr(h, 'value') or { '' }
		}
	}
	return HttpIoResp{
		status:  (http_attr(e, 'status') or { '0' }).int()
		headers: headers
		body:    if method == 'HEAD' { []u8{} } else { http_body_octets(e) }
	}
}

fn http_io_err_message(n cx.Node) string {
	if n.is_element() {
		for c in n.element().items {
			if c.is_element() && c.element_head().name.ends_with('message') {
				items := c.element().items
				if items.len > 0 && items[0].is_scalar_node() {
					v := items[0].scalar_value()
					if v.is_string() {
						return v.string_value()
					}
				}
			}
		}
	}
	return 'the request failed'
}

// http_io_fail — a failed exchange (or a status no call accepts) as §3.5's
// class; `writing` reads 405 / 501 as a read-only source
fn http_io_fail(r HttpIoResp, where string, writing bool) IError {
	if r.fail != '' {
		class := match r.fail {
			'CXER0271', 'CXER4504' { io_class_permission }
			'CXER4512', 'CXER4513', 'CXER4514' { io_class_auth }
			else { io_class_unreachable }
		}

		// the net grant's refusal is a capability code (CXER02xx)
		cl := if r.fail.starts_with('CXER02') { io_class_permission } else { class }
		return io_fail(cl, r.fail, '${where}: ${r.message}')
	}
	st := r.status
	return match true {
		st == 404 || st == 410 {
			io_fail(io_class_not_found, r.cause(), '${where}: no such file')
		}
		st == 401 || st == 403 {
			io_fail(io_class_permission, r.cause(), '${where}: permission denied')
		}
		st == 409 {
			io_fail(io_class_not_found, r.cause(), '${where}: the parent does not exist')
		}
		(st == 405 || st == 501) && writing {
			io_fail(io_class_read_only, r.cause(), '${where}: the peer is a read-only source')
		}
		st == 405 || st == 501 {
			io_fail(io_class_unsupported, r.cause(),
				'${where}: the peer does not carry this method')
		}
		st == 412 {
			io_fail(io_class_changed, r.cause(), '${where}: changed since the version given')
		}
		st == 429 || st == 503 {
			io_fail(io_class_busy, r.cause(), '${where}: the peer is busy')
		}
		st == 502 || st == 504 {
			io_fail(io_class_unreachable, r.cause(),
				'${where}: the gateway could not reach the peer')
		}
		else {
			io_fail('os', r.cause(), '${where}: the peer answered ${st}')
		}
	}
}

// http_io_version — the file's version token: its ETag, else Last-Modified
// with the length (`lm:<date>|<n>`), '' when the peer gives neither
fn http_io_version(r HttpIoResp, size i64) string {
	et := r.header('etag')
	if et != '' {
		return et
	}
	lm := r.header('last-modified')
	return if lm != '' { 'lm:${lm}|${size}' } else { '' }
}

fn http_io_is_etag(v string) bool {
	return v.starts_with('"') || v.starts_with('W/"')
}

// http_io_iso — an HTTP-date (RFC 9110 §5.6.7) as ISO-8601 UTC, '' when
// absent or unreadable
fn http_io_iso(d string) string {
	if d == '' {
		return ''
	}
	t := time.parse_rfc2822(d) or { return '' }
	return t.format_rfc3339().all_before('.') + 'Z'
}

fn http_io_entry(r HttpIoResp, p string) IoEntry {
	size := r.header('content-length').i64()
	return IoEntry{
		name:     io_base(p)
		kind:     'file'
		size:     size
		modified: http_io_iso(r.header('last-modified'))
		version:  http_io_version(r, size)
	}
}

fn http_io_ok(st int) bool {
	return st >= 200 && st < 300
}

fn (c &HttpIoCarrier) head(a IoAddr, b IoBinding, p string) !HttpIoResp {
	r := http_io_exchange('HEAD', a, b, p, [][]string{}, []u8{})!
	if r.fail != '' || !http_io_ok(r.status) {
		return http_io_fail(r, http_io_where(a, p), false)
	}
	return r
}

fn (c &HttpIoCarrier) io_stat(a IoAddr, b IoBinding) !IoEntry {
	p := io_carrier_path(a, b)!
	r := c.head(a, b, p)!
	return http_io_entry(r, p)
}

fn (c &HttpIoCarrier) io_read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
	p := io_carrier_path(a, b)!
	where := http_io_where(a, p)
	if limit == 0 {
		c.head(a, b, p)!
		return []u8{}
	}
	ranged := offset > 0 || limit > 0
	mut hs := [][]string{}
	if ranged {
		last := if limit > 0 { '${offset + limit - 1}' } else { '' }
		hs << ['Range', 'bytes=${offset}-${last}']
	}
	r := http_io_exchange('GET', a, b, p, hs, []u8{})!
	if r.fail != '' {
		return http_io_fail(r, where, false)
	}
	if r.status == 416 {
		// the offset is at or past the end: no octets, as a local read answers
		return []u8{}
	}
	if r.status == 206 {
		return r.body
	}
	if r.status != 200 {
		return http_io_fail(r, where, false)
	}
	if !ranged {
		return r.body
	}
	// a 200 to a ranged request: the peer ignored Range — slice here
	if offset >= r.body.len {
		return []u8{}
	}
	end := if limit > 0 && offset + limit < r.body.len { offset + limit } else { r.body.len }
	return r.body[offset..end].clone()
}

// precheck — every conditional PUT is checked by the client with one HEAD
// just before it is sent, and its header still goes (an If-Match /
// If-None-Match for a peer that honours it, which also closes the window
// between the HEAD and the PUT): a peer may ignore both (stock nginx's dav
// PUT applies neither), so a header alone would let must-exist create, let
// must-not-exist overwrite and let a stale version= or a raced append
// overwrite (https://github.com/cx-home/cx-platform-net/issues/32). Answers
// the headers the PUT carries.
fn (c &HttpIoCarrier) precheck(a IoAddr, b IoBinding, p string, where string, cond IoCond) ![][]string {
	match cond.kind {
		'must-not-exist' {
			c.head(a, b, p) or {
				if err is code.IoFail && err.class == io_class_not_found {
					return [['If-None-Match', '*']]
				}
				return err
			}
			return io_fail(io_class_exists, '', '${where}: already exists')
		}
		'must-exist' {
			c.head(a, b, p)!
			return [['If-Match', '*']]
		}
		'version' {
			cur := c.head(a, b, p)!
			if http_io_version(cur, cur.header('content-length').i64()) != cond.version {
				return io_fail(io_class_changed, '',
					'${where}: changed since version ${cond.version}')
			}
			return [
				['If-Match', if http_io_is_etag(cond.version) {
					cond.version
				} else {
					'*'
				}],
			]
		}
		else {
			return [][]string{}
		}
	}
}

fn (c &HttpIoCarrier) io_write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
	p := io_carrier_path(a, b)!
	where := http_io_where(a, p)
	if data.len > http_io_max_octets {
		return io_fail(io_class_bound, '',
			'${where}: ${data.len} octets is over the 64 MiB a request carries')
	}
	hs := c.precheck(a, b, p, where, cond)!

	r := http_io_exchange('PUT', a, b, p, hs, data)!
	if r.fail == '' && http_io_ok(r.status) {
		return c.written(a, b, p, r, data.len)
	}
	if r.fail == '' && r.status == 412 {
		match cond.kind {
			'must-not-exist' {
				return io_fail(io_class_exists, r.cause(), '${where}: already exists')
			}
			'must-exist' {
				return io_fail(io_class_not_found, r.cause(), '${where}: no such file')
			}
			else {
				// a version that no longer holds: changed, or gone (not-found)
				c.head(a, b, p) or {
					if err is code.IoFail && err.class == io_class_not_found {
						return io_fail(io_class_not_found, r.cause(), '${where}: no such file')
					}
				}
				return io_fail(io_class_changed, r.cause(),
					'${where}: changed since version ${cond.version}')
			}
		}
	}
	return http_io_fail(r, where, true)
}

// written — the entry a successful PUT answers: the response's own ETag when
// it carries one, else a HEAD of the file
fn (c &HttpIoCarrier) written(a IoAddr, b IoBinding, p string, r HttpIoResp, n int) !IoEntry {
	if r.header('etag') != '' {
		return IoEntry{
			name:     io_base(p)
			kind:     'file'
			size:     n
			modified: http_io_iso(r.header('last-modified'))
			version:  r.header('etag')
		}
	}
	h := c.head(a, b, p) or { return IoEntry{
		name: io_base(p)
		kind: 'file'
		size: n
	} }
	return http_io_entry(h, p)
}

// prove_append — an append over http(s) is a compare-and-write only on a
// peer that applies If-Match to a PUT; a peer that ignores it (stock nginx's
// dav) would let a writer landing between the carrier's check and its PUT be
// overwritten. Before the first append to a peer (scheme, host, port; kept
// for the process) the carrier PUTs an empty body to a scratch name beside
// the target with `If-Match: "cx-probe"`: no such file exists, so 412 =
// proven; a 2xx = the peer ignores the header — the scratch file is removed
// and the append refused (unsupported, CXER3412); unreachable / permission /
// read-only answers keep their own class; any other answer is not proven
// (https://github.com/cx-home/cx-platform-net/issues/32)
fn (c &HttpIoCarrier) prove_append(a IoAddr, b IoBinding, p string, where string) ! {
	peer := '${a.scheme}://${a.host}:${a.port}'
	refuse := '${where}: append-file is not carried on this peer: it does not apply If-Match to PUT'
	if !isnil(c.proof) {
		mut m := c.proof
		if applies := m.known(peer) {
			if applies {
				return
			}
			return io_fail(io_class_unsupported, '', refuse)
		}
	}
	scratch := io_parent(p).trim_right('/') + '/.cx-probe-' + rand.hex(16)
	r := http_io_exchange('PUT', a, b, scratch, [['If-Match', '"cx-probe"']], []u8{})!
	if r.fail == '' && r.status == 412 {
		if !isnil(c.proof) {
			mut m := c.proof
			m.remember(peer, true)
		}
		return
	}
	if r.fail == '' && http_io_ok(r.status) {
		http_io_exchange('DELETE', a, b, scratch, [][]string{}, []u8{}) or {}
		if !isnil(c.proof) {
			mut m := c.proof
			m.remember(peer, false)
		}
		return io_fail(io_class_unsupported, r.cause(), refuse)
	}
	if r.fail != '' || r.status in [401, 403, 405, 501, 502, 504] {
		return http_io_fail(r, where, true)
	}
	return io_fail(io_class_unsupported, r.cause(), refuse)
}

fn (c &HttpIoCarrier) io_append(a IoAddr, b IoBinding, data []u8) !IoEntry {
	p := io_carrier_path(a, b)!
	where := http_io_where(a, p)
	c.prove_append(a, b, p, where)!
	for _ in 0 .. 3 {
		g := http_io_exchange('GET', a, b, p, [][]string{}, []u8{})!
		mut old := []u8{}
		mut cond := IoCond{}
		if g.fail == '' && g.status == 200 {
			old = g.body.clone()
			cond = IoCond{
				kind:    'version'
				version: http_io_version(g, g.body.len)
			}
		} else if g.fail == '' && (g.status == 404 || g.status == 410) {
			cond = IoCond{
				kind: 'must-not-exist'
			}
		} else {
			return http_io_fail(g, where, false)
		}
		// the PUT is a conditional write on what the GET read: the pre-check
		// runs between the GET and the PUT; another writer in between = read
		// again
		hs := c.precheck(a, b, p, where, cond) or {
			if err is code.IoFail
				&& err.class in [io_class_changed, io_class_exists, io_class_not_found] {
				continue
			}
			return err
		}
		mut body := old.clone()
		body << data
		if body.len > http_io_max_octets {
			return io_fail(io_class_bound, '',
				'${where}: ${body.len} octets is over the 64 MiB a request carries')
		}
		r := http_io_exchange('PUT', a, b, p, hs, body)!
		if r.fail == '' && http_io_ok(r.status) {
			return c.written(a, b, p, r, body.len)
		}
		if r.fail == '' && r.status == 412 {
			continue // another writer moved it: read again
		}
		return http_io_fail(r, where, true)
	}
	return io_fail(io_class_changed, 'HTTP:412', '${where}: changed under three appends in a row')
}

fn (c &HttpIoCarrier) io_remove(a IoAddr, b IoBinding) ! {
	p := io_carrier_path(a, b)!
	r := http_io_exchange('DELETE', a, b, p, [][]string{}, []u8{})!
	if r.fail == '' && http_io_ok(r.status) {
		return
	}
	return http_io_fail(r, http_io_where(a, p), true)
}

fn (c &HttpIoCarrier) io_rename(from IoAddr, to IoAddr, b IoBinding) ! {
	return io_fail(io_class_unsupported, 'http',
		'${from.scheme}: plain http has no move — rename is not carried')
}

fn (c &HttpIoCarrier) io_list(a IoAddr, b IoBinding) ![]IoEntry {
	return io_fail(io_class_unsupported, 'http',
		'${a.scheme}: plain http has no listing — list-dir is not carried')
}

fn (c &HttpIoCarrier) io_mkdir(a IoAddr, b IoBinding) ! {
	return io_fail(io_class_unsupported, 'http',
		'${a.scheme}: plain http has no directories — make-dir is not carried')
}
