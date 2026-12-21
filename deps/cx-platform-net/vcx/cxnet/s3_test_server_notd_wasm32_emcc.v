@[has_globals]
module cxnet

import net
import sync
import time
import crypto.md5
import encoding.hex

// s3_test_server_notd_wasm32_emcc.v — an in-memory S3 object double on
// 127.0.0.1 (DESIGN-2125 §4 row P4; https://github.com/cx-home/cx-private/issues/2125).
// It speaks the slice of the S3 REST API the s3 carrier and cx-platform/s3
// use, path-style (`/bucket/key`), over plain HTTP/1.1 with keep-alive:
//
//   HEAD / GET object (Range: bytes=a-b), PUT object (If-Match, If-None-Match: *,
//   x-amz-copy-source), DELETE object, GET bucket ?list-type=2 (prefix,
//   delimiter, max-keys, continuation-token).
//
// Every request must carry a SigV4 Authorization the double recomputes from
// what it RECEIVED (method, path, query, the signed headers' values) with
// the secret of the named access key — a client that signs anything else
// than what it sends is answered 403 SignatureDoesNotMatch, as AWS and MinIO
// answer it. Users are read-write or read-only (a read-only user's PUT /
// DELETE is 403 AccessDenied, as a MinIO readonly policy answers); a denied
// key is 403 AccessDenied to every user. It stands in for the MinIO P5 runs.

pub struct S3TestUser {
pub:
	access    string
	secret    string
	read_only bool
}

pub struct S3TestConfig {
pub:
	region   string = 'us-east-1'
	users    []S3TestUser
	buckets  []string
	denied   []string // 'bucket/key' every user is refused (403)
	max_keys int = 1000 // the page size of a listing
}

pub struct S3TestObject {
pub:
	data     []u8
	modified i64 // unix seconds
}

@[heap]
pub struct S3TestServer {
pub:
	id   int
	port int
pub mut:
	cfg      S3TestConfig
	objects  map[string]S3TestObject // 'bucket/key'
	mu       &sync.Mutex      = sync.new_mutex()
	listener &net.TcpListener = unsafe { nil }
	stopped  bool
	requests int
	bad_sigs int
}

__global g_s3t_servers = map[int]&S3TestServer{}
__global g_s3t_next = int(1)
__global g_s3t_mu = &sync.Mutex(unsafe { nil })

fn s3t_mu() &sync.Mutex {
	if isnil(g_s3t_mu) {
		g_s3t_mu = sync.new_mutex()
	}
	return g_s3t_mu
}

// s3_test_server_start boots the double on 127.0.0.1 and a port the kernel
// picks; `objects` keys are 'bucket/key'.
pub fn s3_test_server_start(cfg S3TestConfig, objects map[string]S3TestObject) !&S3TestServer {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	l.set_accept_timeout(200 * time.millisecond)
	port := (l.addr()!).port()!
	mut mu := s3t_mu()
	mu.lock()
	id := g_s3t_next
	g_s3t_next++
	mut s := &S3TestServer{
		id:       id
		port:     int(port)
		cfg:      cfg
		objects:  objects.clone()
		listener: l
	}
	g_s3t_servers[id] = s
	mu.unlock()
	spawn s3t_accept_loop(mut s)
	return s
}

pub fn s3_test_server_stop(id int) {
	mut mu := s3t_mu()
	mu.lock()
	mut s := g_s3t_servers[id] or {
		mu.unlock()
		return
	}
	g_s3t_servers.delete(id)
	mu.unlock()
	s.mu.lock()
	s.stopped = true
	s.mu.unlock()
}

// s3_test_server_object — the octets held under 'bucket/key', none if absent
pub fn s3_test_server_object(id int, bucket_key string) ?[]u8 {
	mut mu := s3t_mu()
	mu.lock()
	mut s := g_s3t_servers[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	o := s.objects[bucket_key] or { return none }
	return o.data.clone()
}

// s3_test_server_counts — (requests served, requests refused for a bad signature)
pub fn s3_test_server_counts(id int) (int, int) {
	mut mu := s3t_mu()
	mu.lock()
	mut s := g_s3t_servers[id] or {
		mu.unlock()
		return 0, 0
	}
	mu.unlock()
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.requests, s.bad_sigs
}

fn (mut s S3TestServer) is_stopped() bool {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.stopped
}

fn s3t_accept_loop(mut s S3TestServer) {
	for !s.is_stopped() {
		mut conn := net_tcp_accept(mut s.listener) or { continue }
		spawn s3t_serve(mut s, mut conn)
	}
	s.listener.close() or {}
}

struct S3tReq {
mut:
	method  string
	path    string            // raw (encoded) path
	query   string            // raw query
	headers map[string]string // lowercase names
	body    []u8
}

struct S3tResp {
mut:
	status  int
	headers [][]string
	body    []u8
	head    bool // HEAD: Content-Length of the object, no body
}

fn s3t_serve(mut s S3TestServer, mut conn net.TcpConn) {
	defer {
		conn.close() or {}
	}
	conn.set_read_timeout(10 * time.second)
	mut buf := []u8{}
	mut chunk := []u8{len: 65536}
	for {
		// one request: the head up to CRLF CRLF, then Content-Length octets
		mut head_end := -1
		for head_end < 0 {
			head_end = s3t_find(buf, '\r\n\r\n'.bytes())
			if head_end >= 0 {
				break
			}
			n := conn.read(mut chunk) or { return }
			if n <= 0 {
				return
			}
			buf << chunk[..n]
		}
		head := buf[..head_end].bytestr()
		mut lines := head.split('\r\n')
		first := lines[0].split(' ')
		if first.len < 2 {
			return
		}
		mut req := S3tReq{
			method: first[0]
		}
		target := first[1]
		if q := target.index('?') {
			req.path = target[..q]
			req.query = target[q + 1..]
		} else {
			req.path = target
		}
		for l in lines[1..] {
			c := l.index(':') or { continue }
			req.headers[l[..c].trim_space().to_lower()] = l[c + 1..].trim_space()
		}
		clen := (req.headers['content-length'] or { '0' }).int()
		mut rest := buf[head_end + 4..].clone()
		for rest.len < clen {
			n := conn.read(mut chunk) or { return }
			if n <= 0 {
				return
			}
			rest << chunk[..n]
		}
		req.body = rest[..clen].clone()
		buf = rest[clen..].clone()
		resp := s.handle(req)
		mut out := 'HTTP/1.1 ${resp.status} ${s3t_reason(resp.status)}\r\n'
		mut have_len := false
		for h in resp.headers {
			out += '${h[0]}: ${h[1]}\r\n'
			if h[0].to_lower() == 'content-length' {
				have_len = true
			}
		}
		if !have_len {
			out += 'Content-Length: ${resp.body.len}\r\n'
		}
		out += 'Connection: keep-alive\r\n\r\n'
		mut wire := out.bytes()
		if !resp.head {
			wire << resp.body
		}
		conn.write(wire) or { return }
	}
}

fn s3t_find(b []u8, pat []u8) int {
	if b.len < pat.len {
		return -1
	}
	for i in 0 .. b.len - pat.len + 1 {
		mut ok := true
		for j in 0 .. pat.len {
			if b[i + j] != pat[j] {
				ok = false
				break
			}
		}
		if ok {
			return i
		}
	}
	return -1
}

fn s3t_reason(st int) string {
	return match st {
		200 { 'OK' }
		204 { 'No Content' }
		206 { 'Partial Content' }
		400 { 'Bad Request' }
		403 { 'Forbidden' }
		404 { 'Not Found' }
		412 { 'Precondition Failed' }
		416 { 'Range Not Satisfiable' }
		else { 'Status' }
	}
}

fn s3t_error(status int, code string, message string) S3tResp {
	return S3tResp{
		status:  status
		headers: [['Content-Type', 'application/xml']]
		body:    '<?xml version="1.0" encoding="UTF-8"?>\n<Error><Code>${code}</Code><Message>${message}</Message></Error>'.bytes()
	}
}

fn s3t_etag(data []u8) string {
	return '"' + hex.encode(md5.sum(data)) + '"'
}

fn s3t_http_date(unix i64) string {
	return time.unix(unix).http_header_string()
}

fn s3t_iso(unix i64) string {
	t := time.unix(unix)
	return '${t.year:04d}-${t.month:02d}-${t.day:02d}T${t.hour:02d}:${t.minute:02d}:${t.second:02d}.000Z'
}

fn s3t_decode(s string) string {
	return s3t_unescape(s, true)
}

// s3t_unescape — percent-decoding; `+` is a space only in a query
fn s3t_unescape(s string, plus bool) string {
	mut out := []u8{}
	mut i := 0
	for i < s.len {
		c := s[i]
		if c == `%` && i + 2 < s.len {
			out << u8(('0x' + s[i + 1..i + 3]).u8())
			i += 3
			continue
		}
		if c == `+` && plus {
			out << ` `
		} else {
			out << c
		}
		i++
	}
	return out.bytestr()
}

fn s3t_query(q string) map[string]string {
	mut m := map[string]string{}
	if q == '' {
		return m
	}
	for kv in q.split('&') {
		if e := kv.index('=') {
			m[s3t_decode(kv[..e])] = s3t_decode(kv[e + 1..])
		} else {
			m[s3t_decode(kv)] = ''
		}
	}
	return m
}

// verify — the SigV4 the double recomputes from what it received; answers
// the user, or the 403 to send
fn (s &S3TestServer) verify(req S3tReq) !S3TestUser {
	auth := req.headers['authorization'] or { return error('MissingSecurityHeader') }
	if !auth.starts_with('AWS4-HMAC-SHA256 ') {
		return error('AccessDenied')
	}
	mut cred := ''
	mut signed := ''
	mut sig := ''
	for part in auth['AWS4-HMAC-SHA256 '.len..].split(',') {
		p := part.trim_space()
		if p.starts_with('Credential=') {
			cred = p['Credential='.len..]
		} else if p.starts_with('SignedHeaders=') {
			signed = p['SignedHeaders='.len..]
		} else if p.starts_with('Signature=') {
			sig = p['Signature='.len..]
		}
	}
	cp := cred.split('/')
	if cp.len != 5 {
		return error('AuthorizationHeaderMalformed')
	}
	mut user := S3TestUser{}
	mut found := false
	for u in s.cfg.users {
		if u.access == cp[0] {
			user = u
			found = true
		}
	}
	if !found {
		return error('InvalidAccessKeyId')
	}
	payload := sigv4_sha256_hex(req.body)
	if (req.headers['x-amz-content-sha256'] or { '' }) != payload {
		return error('XAmzContentSHA256Mismatch')
	}
	mut canon_h := ''
	for name in signed.split(';') {
		v := req.headers[name] or { return error('SignatureDoesNotMatch') }
		canon_h += '${name}:${v.trim_space()}\n'
	}
	// the canonical query: the received pairs, re-encoded and sorted
	qm := s3t_query(req.query)
	mut qp := [][]string{}
	for k, v in qm {
		qp << [k, v]
	}
	canon_uri := aws_uri_encode(s3t_unescape(req.path, false), false)
	cr := '${req.method}\n${canon_uri}\n${sigv4_canonical_query(qp)}\n${canon_h}\n${signed}\n${payload}'
	amzdate := req.headers['x-amz-date'] or { '' }
	scope := cp[1..].join('/')
	sts := 'AWS4-HMAC-SHA256\n${amzdate}\n${scope}\n${sigv4_sha256_hex(cr.bytes())}'
	want := sigv4_sign(user.secret, cp[1], cp[2], 's3', sts)
	if want != sig {
		return error('SignatureDoesNotMatch')
	}
	return user
}

fn (mut s S3TestServer) handle(req S3tReq) S3tResp {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.requests++
	user := s.verify(req) or {
		if err.msg() == 'SignatureDoesNotMatch' {
			s.bad_sigs++
		}
		return s3t_error(403, err.msg(), 'refused by the double')
	}
	p := s3t_unescape(req.path, false).trim_left('/')
	mut bucket := p
	mut key := ''
	if i := p.index('/') {
		bucket = p[..i]
		key = p[i + 1..]
	}
	if bucket !in s.cfg.buckets {
		return s3t_error(404, 'NoSuchBucket', 'The specified bucket does not exist')
	}
	if key == '' {
		if req.method != 'GET' {
			return s3t_error(400, 'NotImplemented', 'bucket op')
		}
		return s.list(bucket, s3t_query(req.query))
	}
	bk := '${bucket}/${key}'
	if bk in s.cfg.denied {
		return s3t_error(403, 'AccessDenied', 'Access Denied')
	}
	writes := req.method in ['PUT', 'DELETE']
	if writes && user.read_only {
		return s3t_error(403, 'AccessDenied', 'Access Denied')
	}
	match req.method {
		'HEAD', 'GET' {
			o := s.objects[bk] or {
				if req.method == 'HEAD' {
					return S3tResp{
						status: 404
						head:   true
					}
				}
				return s3t_error(404, 'NoSuchKey', 'The specified key does not exist.')
			}
			mut hs := [['ETag', s3t_etag(o.data)], ['Last-Modified', s3t_http_date(o.modified)],
				['Content-Type', 'application/octet-stream']]
			if req.method == 'HEAD' {
				hs << ['Content-Length', o.data.len.str()]
				return S3tResp{
					status:  200
					headers: hs
					head:    true
				}
			}
			if r := req.headers['range'] {
				if r.starts_with('bytes=') {
					ab := r['bytes='.len..].split('-')
					a := ab[0].int()
					mut b := if ab.len > 1 && ab[1] != '' { ab[1].int() } else { o.data.len - 1 }
					if b >= o.data.len {
						b = o.data.len - 1
					}
					if a >= o.data.len {
						return s3t_error(416, 'InvalidRange', 'range')
					}
					hs << ['Content-Range', 'bytes ${a}-${b}/${o.data.len}']
					return S3tResp{
						status:  206
						headers: hs
						body:    o.data[a..b + 1].clone()
					}
				}
			}
			return S3tResp{
				status:  200
				headers: hs
				body:    o.data.clone()
			}
		}
		'PUT' {
			cur := s.objects[bk] or { S3TestObject{} }
			exists := bk in s.objects
			if m := req.headers['if-match'] {
				if !exists {
					return s3t_error(404, 'NoSuchKey', 'The specified key does not exist.')
				}
				if m != s3t_etag(cur.data) {
					return s3t_error(412, 'PreconditionFailed',
						'At least one of the pre-conditions you specified did not hold')
				}
			}
			if nm := req.headers['if-none-match'] {
				if nm == '*' && exists {
					return s3t_error(412, 'PreconditionFailed',
						'At least one of the pre-conditions you specified did not hold')
				}
			}
			mut data := req.body.clone()
			if src := req.headers['x-amz-copy-source'] {
				sk := s3t_unescape(src, false).trim_left('/')
				if sk in s.cfg.denied {
					return s3t_error(403, 'AccessDenied', 'Access Denied')
				}
				so := s.objects[sk] or {
					return s3t_error(404, 'NoSuchKey', 'The specified key does not exist.')
				}
				data = so.data.clone()
			}
			now := time.utc().unix()
			s.objects[bk] = S3TestObject{
				data:     data
				modified: now
			}
			if 'x-amz-copy-source' in req.headers {
				return S3tResp{
					status:  200
					headers: [['Content-Type', 'application/xml']]
					body:    '<CopyObjectResult><ETag>${s3t_etag(data)}</ETag><LastModified>${s3t_iso(now)}</LastModified></CopyObjectResult>'.bytes()
				}
			}
			return S3tResp{
				status:  200
				headers: [['ETag', s3t_etag(data)]]
			}
		}
		'DELETE' {
			s.objects.delete(bk)
			return S3tResp{
				status: 204
			}
		}
		else {
			return s3t_error(400, 'NotImplemented', req.method)
		}
	}
}

fn s3t_xml(s string) string {
	return s.replace_each(['&', '&amp;', '<', '&lt;', '>', '&gt;'])
}

fn (s &S3TestServer) list(bucket string, q map[string]string) S3tResp {
	prefix := q['prefix'] or { '' }
	delim := q['delimiter'] or { '' }
	after := q['continuation-token'] or { '' }
	mut maxk := (q['max-keys'] or { '0' }).int()
	if maxk <= 0 || maxk > s.cfg.max_keys {
		maxk = s.cfg.max_keys
	}
	mut keys := []string{}
	lead := bucket + '/'
	for bk, _ in s.objects {
		if bk.starts_with(lead) {
			k := bk[lead.len..]
			if k.starts_with(prefix) {
				keys << k
			}
		}
	}
	keys.sort()
	// one sorted run of entries: a key, or a common prefix
	mut entries := []string{}
	mut is_prefix := map[string]bool{}
	for k in keys {
		if delim != '' {
			r := k[prefix.len..]
			if d := r.index(delim) {
				cp := prefix + r[..d + delim.len]
				if cp !in is_prefix {
					is_prefix[cp] = true
					entries << cp
				}
				continue
			}
		}
		entries << k
	}
	mut body := '<?xml version="1.0" encoding="UTF-8"?>\n<ListBucketResult><Name>${bucket}</Name><Prefix>${s3t_xml(prefix)}</Prefix>'
	mut n := 0
	mut next := ''
	for e in entries {
		if after != '' && e <= after {
			continue
		}
		if n == maxk {
			next = entries[entries.index(e) - 1]
			break
		}
		if is_prefix[e] or { false } {
			body += '<CommonPrefixes><Prefix>${s3t_xml(e)}</Prefix></CommonPrefixes>'
		} else {
			o := s.objects['${bucket}/${e}'] or { S3TestObject{} }
			body += '<Contents><Key>${s3t_xml(e)}</Key><LastModified>${s3t_iso(o.modified)}</LastModified><ETag>${s3t_xml(s3t_etag(o.data))}</ETag><Size>${o.data.len}</Size></Contents>'
		}
		n++
	}
	body += '<KeyCount>${n}</KeyCount><MaxKeys>${maxk}</MaxKeys>'
	if next != '' {
		body += '<IsTruncated>true</IsTruncated><NextContinuationToken>${s3t_xml(next)}</NextContinuationToken>'
	} else {
		body += '<IsTruncated>false</IsTruncated>'
	}
	body += '</ListBucketResult>'
	return S3tResp{
		status:  200
		headers: [['Content-Type', 'application/xml']]
		body:    body.bytes()
	}
}
