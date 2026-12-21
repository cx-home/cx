@[has_globals]
module cxnet

import net
import net.mbedtls
import sync
import time
import hash.fnv1a

// http_test_server_notd_wasm32_emcc.v — the in-process http(s) file peer io's
// `http://` / `https://` carrier is graded against (DESIGN-2125 §3.4 / §4 row
// P3; https://github.com/cx-home/cx-private/issues/2125).
//
// A loopback-only HTTP/1.1 server over an in-memory tree, speaking what a
// file server with writes on speaks (nginx with `dav_methods PUT DELETE`,
// MinIO-style ETags): GET (with a single `Range: bytes=a-b`), HEAD, PUT,
// DELETE; a strong ETag on every file and `Last-Modified`; `If-Match`
// (`*` or a list of tags) and `If-None-Match: *` answered 412 when they do not
// hold. Its postures stand in for the real server P5 runs: a READ-ONLY
// location (every PUT / DELETE under it answers 405, as nginx does for a
// location without dav_methods), a FORBIDDEN path (403 on every method, as a
// file the worker cannot open), and https through the SAME fork mbedTLS in the
// server role with the certificate and key the CALLER hands it (no private
// key is committed here). Keep-alive: a connection serves requests until the
// peer closes it.

pub struct HttpTestNode {
pub mut:
	data  []u8
	mtime i64 // unix seconds
}

@[params]
pub struct HttpTestConfig {
pub mut:
	tls       bool
	cert_pem  string
	key_pem   string
	read_only []string // path prefixes: PUT / DELETE answer 405
	forbidden []string // exact paths: every method answers 403
	etags     bool = true // false: no ETag header (Last-Modified + length only)
	// ignore_if_match: PUT disregards If-Match, as stock nginx's dav module
	// does — the client must check the version itself (DESIGN-2125 F2)
	ignore_if_match bool
	// ignore_if_none_match: PUT disregards If-None-Match too — nginx's dav
	// PUT applies neither (https://github.com/cx-home/cx-platform-net/issues/32)
	ignore_if_none_match bool
	// race_path / race_octets: a STAGED race — right after the server answers
	// the first GET of race_path it appends race_octets to that file (creates
	// it when absent), as a second writer landing between a client's read and
	// its write would (https://github.com/cx-home/cx-platform-net/issues/32)
	race_path   string
	race_octets []u8
}

@[heap]
pub struct HttpTestServer {
pub:
	id   int
	port int
pub mut:
	cfg      HttpTestConfig
	nodes    map[string]HttpTestNode
	mu       &sync.Mutex      = sync.new_mutex()
	listener &net.TcpListener = unsafe { nil }
	stopped  bool
	requests int
	raced    bool // the staged race has fired
}

__global g_httpt_servers = map[int]&HttpTestServer{}
__global g_httpt_next = int(1)

// http_test_server_start boots the server on 127.0.0.1 and a port the kernel
// picks.
pub fn http_test_server_start(cfg HttpTestConfig, nodes map[string]HttpTestNode) !&HttpTestServer {
	if cfg.tls && (cfg.cert_pem == '' || cfg.key_pem == '') {
		return error('http test server: an https peer needs the certificate and key the caller hands it')
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := int(l.addr()!.port()!)
	id := g_httpt_next
	g_httpt_next++
	mut s := &HttpTestServer{
		id:       id
		port:     port
		cfg:      cfg
		nodes:    nodes.clone()
		listener: l
	}
	g_httpt_servers[id] = s
	spawn httpt_accept_loop(mut s)
	return s
}

pub fn http_test_server_stop(id int) {
	mut s := g_httpt_servers[id] or { return }
	s.mu.lock()
	s.stopped = true
	s.mu.unlock()
	s.listener.close() or {}
}

// http_test_server_file_of — the octets the server holds at `path`, none when
// it holds no file there.
pub fn http_test_server_file_of(id int, path string) ?[]u8 {
	mut s := g_httpt_servers[id] or { return none }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	n := s.nodes[path] or { return none }
	return n.data.clone()
}

// http_test_server_paths — every path the server holds a file at
pub fn http_test_server_paths(id int) []string {
	mut s := g_httpt_servers[id] or { return []string{} }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.nodes.keys()
}

fn (mut s HttpTestServer) is_stopped() bool {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.stopped
}

fn httpt_accept_loop(mut s HttpTestServer) {
	for !s.is_stopped() {
		mut c := s.listener.accept() or {
			if s.is_stopped() {
				return
			}
			time.sleep(5 * time.millisecond)
			continue
		}
		spawn httpt_serve(mut s, mut c)
	}
}

@[heap]
struct HttptConn {
mut:
	srv  &HttpTestServer
	tcp  &net.TcpConn
	ssl  &mbedtls.SSLConn = unsafe { nil }
	rbuf []u8
}

fn (mut c HttptConn) fill() !int {
	mut buf := []u8{len: 16384}
	n := if !isnil(c.ssl) { c.ssl.read(mut buf)! } else { c.tcp.read(mut buf)! }
	if n <= 0 {
		return error('closed')
	}
	c.rbuf << buf[..n]
	return n
}

fn (mut c HttptConn) write(b []u8) {
	if !isnil(c.ssl) {
		c.ssl.write(b) or {}
		return
	}
	c.tcp.write(b) or {}
}

struct HttptReq {
	method  string
	path    string
	headers map[string]string // lower-cased names
	body    []u8
}

fn (mut c HttptConn) read_request() !HttptReq {
	mut end := -1
	for {
		end = httpt_head_end(c.rbuf)
		if end >= 0 {
			break
		}
		if c.rbuf.len > 65536 {
			return error('head too large')
		}
		c.fill()!
	}
	head := c.rbuf[..end].bytestr()
	c.rbuf = c.rbuf[end + 4..].clone()
	lines := head.split('\r\n')
	rl := lines[0].split(' ')
	if rl.len < 3 {
		return error('bad request line')
	}
	mut hs := map[string]string{}
	for l in lines[1..] {
		i := l.index(':') or { continue }
		hs[l[..i].trim_space().to_lower()] = l[i + 1..].trim_space()
	}
	n := (hs['content-length'] or { '0' }).int()
	for c.rbuf.len < n {
		c.fill()!
	}
	body := c.rbuf[..n].clone()
	c.rbuf = c.rbuf[n..].clone()
	mut target := rl[1]
	if q := target.index('?') {
		target = target[..q]
	}
	return HttptReq{
		method:  rl[0]
		path:    httpt_pct_decode(target)
		headers: hs
		body:    body
	}
}

fn httpt_head_end(b []u8) int {
	if b.len < 4 {
		return -1
	}
	for i in 0 .. b.len - 3 {
		if b[i] == `\r` && b[i + 1] == `\n` && b[i + 2] == `\r` && b[i + 3] == `\n` {
			return i
		}
	}
	return -1
}

fn httpt_pct_decode(s string) string {
	if !s.contains('%') {
		return s
	}
	mut out := []u8{}
	mut i := 0
	for i < s.len {
		if s[i] == `%` && i + 2 < s.len {
			h := '0x' + s[i + 1..i + 3]
			out << u8(h.u8())
			i += 3
			continue
		}
		out << s[i]
		i++
	}
	return out.bytestr()
}

fn httpt_serve(mut s HttpTestServer, mut tcp net.TcpConn) {
	tcp.set_read_timeout(30 * time.second)
	mut c := &HttptConn{
		srv: s
		tcp: tcp
	}
	defer {
		if !isnil(c.ssl) {
			c.ssl.close_notify()
			c.ssl.shutdown() or {}
		}
		tcp.close() or {}
	}
	if s.cfg.tls {
		mut ssl := mbedtls.new_ssl_server_conn(mbedtls.SSLConnectConfig{
			cert:                   s.cfg.cert_pem
			cert_key:               s.cfg.key_pem
			in_memory_verification: true
			read_timeout:           10 * time.second
		}) or { return }
		ssl.accept_conn(mut tcp) or { return }
		c.ssl = ssl
	}
	for !s.is_stopped() {
		req := c.read_request() or { return }
		status, hdrs, body := s.answer(req)
		mut out := 'HTTP/1.1 ${status} ${httpt_reason(status)}\r\n'
		for h in hdrs {
			out += '${h[0]}: ${h[1]}\r\n'
		}
		out += 'Content-Length: ${if req.method == 'HEAD' && status == 200 {
			(hdrs.filter(it[0] == 'X-Length').map(it[1]))[0] or { '0' }
		} else {
			body.len.str()
		}}\r\n'
		out += 'Connection: keep-alive\r\n\r\n'
		mut wire := out.bytes()
		if req.method != 'HEAD' {
			wire << body
		}
		c.write(wire)
	}
}

fn httpt_reason(st int) string {
	return match st {
		200 { 'OK' }
		201 { 'Created' }
		204 { 'No Content' }
		206 { 'Partial Content' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		405 { 'Method Not Allowed' }
		412 { 'Precondition Failed' }
		416 { 'Range Not Satisfiable' }
		else { 'Not Implemented' }
	}
}

fn httpt_etag(n HttpTestNode) string {
	return '"${fnv1a.sum64(n.data).hex()}-${n.data.len}"'
}

fn httpt_http_date(t i64) string {
	return time.unix(t).http_header_string()
}

fn (s &HttpTestServer) file_headers(n HttpTestNode) [][]string {
	mut h := [['Last-Modified', httpt_http_date(n.mtime)]]
	if s.cfg.etags {
		h << ['ETag', httpt_etag(n)]
	}
	return h
}

// preconditions — RFC 9110 §13.1.1 / §13.1.2 over the one file (or none)
fn (s &HttpTestServer) preconditions(req HttptReq, cur HttpTestNode, exists bool) bool {
	if im := req.headers['if-match'] {
		if s.cfg.ignore_if_match && req.method == 'PUT' {
			return true
		}
		if !exists {
			return false
		}
		if im.trim_space() != '*' {
			tag := httpt_etag(cur)
			mut hit := false
			for t in im.split(',') {
				if t.trim_space() == tag && s.cfg.etags {
					hit = true
				}
			}
			if !hit {
				return false
			}
		}
	}
	if inm := req.headers['if-none-match'] {
		if s.cfg.ignore_if_none_match && req.method == 'PUT' {
			return true
		}
		if exists {
			if inm.trim_space() == '*' {
				return false
			}
			for t in inm.split(',') {
				if t.trim_space() == httpt_etag(cur) {
					return false
				}
			}
		}
	}
	return true
}

fn (mut s HttpTestServer) answer(req HttptReq) (int, [][]string, []u8) {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.requests++
	p := req.path
	if p in s.cfg.forbidden {
		return 403, [][]string{}, '403 Forbidden\n'.bytes()
	}
	mut ro := false
	for pre in s.cfg.read_only {
		if p == pre || p.starts_with(pre.trim_right('/') + '/') {
			ro = true
		}
	}
	cur := s.nodes[p] or {
		HttpTestNode{
			mtime: -1
		}
	}
	exists := cur.mtime >= 0
	match req.method {
		'GET', 'HEAD' {
			if !exists {
				if req.method == 'GET' {
					s.race(p)
				}
				return 404, [][]string{}, '404 Not Found\n'.bytes()
			}
			if !s.preconditions(req, cur, exists) {
				return 412, [][]string{}, []u8{}
			}
			mut h := s.file_headers(cur)
			h << ['Accept-Ranges', 'bytes']
			if req.method == 'HEAD' {
				h << ['X-Length', cur.data.len.str()]
				return 200, h, []u8{}
			}
			if r := req.headers['range'] {
				if r.starts_with('bytes=') {
					ab := r[6..].split('-')
					a := ab[0].i64()
					mut b := if ab.len > 1 && ab[1] != '' { ab[1].i64() } else { cur.data.len - 1 }
					if b >= cur.data.len {
						b = cur.data.len - 1
					}
					if a >= cur.data.len || a > b {
						return 416, [['Content-Range', 'bytes */${cur.data.len}']], []u8{}
					}
					h << ['Content-Range', 'bytes ${a}-${b}/${cur.data.len}']
					return 206, h, cur.data[a..b + 1].clone()
				}
			}
			body := cur.data.clone()
			s.race(p)
			return 200, h, body
		}
		'PUT' {
			if ro {
				return 405, [['Allow', 'GET, HEAD']], '405 Not Allowed\n'.bytes()
			}
			if !s.preconditions(req, cur, exists) {
				return 412, [][]string{}, []u8{}
			}
			n := HttpTestNode{
				data:  req.body.clone()
				mtime: time.now().unix()
			}
			s.nodes[p] = n
			return if exists { 204 } else { 201 }, s.file_headers(n), []u8{}
		}
		'DELETE' {
			if ro {
				return 405, [['Allow', 'GET, HEAD']], '405 Not Allowed\n'.bytes()
			}
			if !exists {
				return 404, [][]string{}, '404 Not Found\n'.bytes()
			}
			if !s.preconditions(req, cur, exists) {
				return 412, [][]string{}, []u8{}
			}
			s.nodes.delete(p)
			return 204, [][]string{}, []u8{}
		}
		else {
			return 501, [][]string{}, []u8{}
		}
	}
}

// race — the staged second writer: once, right after the first GET of
// cfg.race_path is answered, append cfg.race_octets to that file (the caller
// holds s.mu)
fn (mut s HttpTestServer) race(p string) {
	if s.raced || s.cfg.race_path == '' || p != s.cfg.race_path {
		return
	}
	s.raced = true
	mut n := s.nodes[p] or { HttpTestNode{} }
	n.data << s.cfg.race_octets
	n.mtime = time.now().unix()
	s.nodes[p] = n
}
