module cxnet

import os
import time
import code {
	HttpReqOpts,
	IoAddr,
	IoBinding,
	IoCond,
	IoEntry,
	http_attr,
	http_body_octets,
	http_do_single,
	http_header_elems,
	http_url_parts,
	io_binding_has,
	io_binding_value,
	io_register_carrier,
}

// io_carrier_s3_notd_wasm32_emcc.v — io's s3:// carrier (DESIGN-2125 §3.1,
// §3.4, piece P4; https://github.com/cx-home/cx-private/issues/2125). The
// file surface of file_surface.md over the S3 REST API, path-style on a
// custom endpoint (MinIO, R2, …) and virtual-host on AWS, every request
// signed with SigV4 (s3_sigv4.v), over core's http client.
//
//   s3://bucket/key — IoAddr.host is the bucket, IoAddr.path the key.
//
// The mapping of §3.4:
//   read      GET object (Range for a part)
//   write     PUT object; must-not-exist = If-None-Match: *, must-exist = HEAD
//             then If-Match, version=v = If-Match: v (the peer enforces it)
//   append    GET + a PUT conditional on the ETag the GET answered
//   stat      HEAD object; a key with members under `key/` is a directory
//   remove    HEAD (absent -> not-found) + DELETE
//   rename    PUT with x-amz-copy-source + DELETE of the source
//   list      ListObjectsV2, delimiter '/', every page
//   mkdir     NOT carried (class 'unsupported', CXER3412): S3 has no directory
// The version token is the object's ETag as the peer answers it.
//
// The binding (§3.3): the access key id is the binding's user (or its
// `access-key` row), the secret is the credential bound under `auth` and read
// here with io_binding_value at the request — the consuming read — and held
// no longer than the signature; region and endpoint are the binding's (or its
// rows). With no credential bound, the AWS_* environment chain the store reads
// answers (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_REGION,
// AWS_S3_ENDPOINT / AWS_ENDPOINT_URL_S3 / AWS_ENDPOINT_URL); with neither, the
// class 'unbound'.
//
// One class per situation (§3.5), the peer's own code riding as cause=:
// 404 -> not-found; 403 AccessDenied -> permission, except on a write whose
// credential can still list the bucket -> read-only (a read-only account);
// 403 InvalidAccessKeyId / SignatureDoesNotMatch, 401 -> auth; 412 -> changed
// (exists for must-not-exist); 409 / 503 -> busy; a transport failure ->
// unreachable (a refusal of the net grant -> permission).

pub struct S3IoCarrier {}


// s3_io_carrier_register — io's `s3://` is carried by this module
// (DESIGN-2125 §3.1), behind the seam as an IoFnCarrier (io_carriers.v);
// called by io_carriers_install.
pub fn s3_io_carrier_register() {
	io_register_carrier('s3', new_s3_io_carrier())
}

// new_s3_io_carrier — the s3 carrier as io's seam takes it (IoFnCarrier,
// io_carriers.v): S3IoCarrier itself does not implement IoCarrier, so V's method
// table for the interface never names it (cx-private#2125 P10X)
pub fn new_s3_io_carrier() &IoFnCarrier {
	return &IoFnCarrier{
		stat_fn:   fn (a IoAddr, b IoBinding) !IoEntry {
			return S3IoCarrier{}.io_stat(a, b)
		}
		read_fn:   fn (a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
			return S3IoCarrier{}.io_read(a, b, offset, limit)
		}
		write_fn:  fn (a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
			return S3IoCarrier{}.io_write(a, b, data, cond)
		}
		append_fn: fn (a IoAddr, b IoBinding, data []u8) !IoEntry {
			return S3IoCarrier{}.io_append(a, b, data)
		}
		remove_fn: fn (a IoAddr, b IoBinding) ! {
			S3IoCarrier{}.io_remove(a, b)!
		}
		rename_fn: fn (from IoAddr, to IoAddr, b IoBinding) ! {
			S3IoCarrier{}.io_rename(from, to, b)!
		}
		list_fn:   fn (a IoAddr, b IoBinding) ![]IoEntry {
			return S3IoCarrier{}.io_list(a, b)
		}
		mkdir_fn:  fn (a IoAddr, b IoBinding) ! {
			S3IoCarrier{}.io_mkdir(a, b)!
		}
	}
}

// S3Target — one request's peer: where, as whom, and how
struct S3Target {
	bucket     string
	endpoint   string // scheme://host[:port], no trailing '/'
	path_style bool
	host_hdr   string
	region     string
	access     string
	opts       HttpReqOpts
}

struct S3Resp {
	status  int
	headers map[string]string // lowercase names
	body    []u8
}

fn s3_env(names []string, deflt string) string {
	for n in names {
		v := os.getenv(n)
		if v != '' {
			return v
		}
	}
	return deflt
}

fn s3_row(b IoBinding, field string, key string) string {
	if field != '' {
		return field
	}
	return b.rows[key] or { '' }
}

// s3_target — the peer of an address under its binding
fn s3_target(a IoAddr, b IoBinding) !S3Target {
	if a.host == '' {
		return io_fail('unsupported', 's3', 's3:// names no bucket')
	}
	region := s3_row(b, b.region, 'region').trim_space()
	mut endpoint := s3_row(b, b.endpoint, 'endpoint').trim_space()
	if endpoint == '' {
		endpoint = s3_env(['AWS_S3_ENDPOINT', 'AWS_ENDPOINT_URL_S3', 'AWS_ENDPOINT_URL'], '')
	}
	rg := if region != '' {
		region
	} else {
		s3_env(['AWS_REGION', 'AWS_DEFAULT_REGION'], 'us-east-1')
	}
	mut path_style := true
	if endpoint == '' {
		endpoint = 'https://${a.host}.s3.${rg}.amazonaws.com'
		path_style = false
	}
	endpoint = endpoint.trim_right('/')
	_, ehost, _, _ := http_url_parts(endpoint + '/')
	mut access := s3_row(b, b.user, 'access-key')
	if access == '' && !io_binding_has(b, 'auth') {
		access = os.getenv('AWS_ACCESS_KEY_ID')
	}
	if access == '' {
		return io_fail('unbound', 's3',
			's3://${a.host}: no access key bound (io:bind user, or AWS_ACCESS_KEY_ID)')
	}
	mut opts := HttpReqOpts{
		follow_redirects: false
		tls_verify:       b.tls !in ['no-verify', 'insecure', 'off']
		timeout_ms:       io_binding_timeout_ms(b)
	}
	if ca := b.rows['tls-ca'] {
		opts.tls_ca = ca
	}
	return S3Target{
		bucket:     a.host
		endpoint:   endpoint
		path_style: path_style
		host_hdr:   ehost
		region:     rg
		access:     access
		opts:       opts
	}
}

// s3_secret — the consuming read of the bound secret, else the env chain
fn s3_secret(b IoBinding) !string {
	if io_binding_has(b, 'auth') {
		return io_binding_value(b, 'auth')!
	}
	v := os.getenv('AWS_SECRET_ACCESS_KEY')
	if v == '' {
		return io_fail('unbound', 's3',
			'no s3 secret bound (io:bind auth: [?secret …], or AWS_SECRET_ACCESS_KEY)')
	}
	return v
}

// s3_key — the object key of an address: its path inside the bound root,
// without the leading '/'
fn s3_key(a IoAddr, b IoBinding) !string {
	p := io_carrier_path(a, b)!
	return p.trim_left('/')
}

// s3_do — one signed exchange. `params` the query pairs, `hdrs` plain headers
// (Range, If-Match, …), `amz` x-amz-* headers to sign.
fn s3_do(t S3Target, b IoBinding, method string, key string, params [][]string, hdrs [][]string, amz [][]string, body []u8) !S3Resp {
	enc := aws_uri_encode(key, false)
	curi := if t.path_style { '/${t.bucket}/${enc}' } else { '/${enc}' }
	query := sigv4_canonical_query(params)
	amzdate, datestamp := amz_timestamps()
	secret := s3_secret(b)!
	signed := sigv4_s3_headers(SigV4Request{
		method:        method
		host:          t.host_hdr
		canonical_uri: curi
		query:         query
		body:          body
		amz_headers:   amz
		access:        t.access
		secret:        secret
		region:        t.region
		amzdate:       amzdate
		datestamp:     datestamp
	})
	mut headers := hdrs.clone()
	headers << signed
	mut url := t.endpoint + curi
	if query != '' {
		url += '?' + query
	}
	node := http_do_single(method, url, headers, body, t.opts)
	if node.is_element() {
		el := node.element()
		if el.name == 'err' {
			ecode := http_attr(el, 'code') or { '' }
			msg := http_attr(el, 'message') or { '' }
			if ecode in ['cx-err:CXER0271', 'cx-err:CXER4504', 'CXER0271', 'CXER4504'] {
				return io_fail('permission', ecode.all_after('cx-err:'),
					's3 ${method} ${t.endpoint}: ${msg}')
			}
			return io_fail('unreachable', ecode.all_after('cx-err:'),
				's3 ${method} ${t.endpoint}: ${msg}')
		}
		if el.name == 'response' {
			st := (http_attr(el, 'status') or { '0' }).int()
			mut hm := map[string]string{}
			for h in http_header_elems(el) {
				n := http_attr(h, 'name') or { continue }
				hm[n.to_lower()] = http_attr(h, 'value') or { '' }
			}
			return S3Resp{
				status:  st
				headers: hm
				body:    http_body_octets(el)
			}
		}
	}
	return io_fail('unreachable', 's3', 's3 ${method} ${t.endpoint}: no answer')
}

fn s3_xml_tag(xml string, tag string) string {
	open := '<${tag}>'
	i := xml.index(open) or { return '' }
	rest := xml[i + open.len..]
	j := rest.index('</${tag}>') or { return '' }
	return s3_xml_unescape(rest[..j])
}

fn s3_xml_blocks(xml string, tag string) []string {
	mut out := []string{}
	open := '<${tag}>'
	close := '</${tag}>'
	mut rest := xml
	for {
		i := rest.index(open) or { break }
		r := rest[i + open.len..]
		j := r.index(close) or { break }
		out << r[..j]
		rest = r[j + close.len..]
	}
	return out
}

fn s3_xml_unescape(s string) string {
	return s.replace_each(['&lt;', '<', '&gt;', '>', '&quot;', '"', '&apos;', "'", '&#34;', '"',
		'&#39;', "'", '&amp;', '&'])
}

// s3_fail — the class of a refusal the peer answered
fn s3_fail(op string, where string, r S3Resp) IError {
	scode := s3_xml_tag(r.body.bytestr(), 'Code')
	cause := if scode != '' { scode } else { 'http-${r.status}' }
	class := match r.status {
		404 {
			'not-found'
		}
		412 {
			'changed'
		}
		401 {
			'auth'
		}
		403 {
			if scode in ['InvalidAccessKeyId', 'SignatureDoesNotMatch', 'ExpiredToken',
				'InvalidToken', 'TokenRefreshRequired'] {
				'auth'
			} else {
				'permission'
			}
		}
		400 {
			if scode in ['AuthorizationHeaderMalformed', 'InvalidAccessKeyId', 'ExpiredToken'] {
				'auth'
			} else {
				'os'
			}
		}
		409, 503 {
			'busy'
		}
		500, 502, 504 {
			'unreachable'
		}
		else {
			'os'
		}
	}

	return io_fail(class, cause, 's3 ${op} ${where}: ${r.status} ${cause}')
}

// s3_write_fail — a refused write: a permission refusal of a credential that
// can still read the bucket is a read-only source (§3.5)
fn s3_write_fail(t S3Target, b IoBinding, op string, where string, key string, r S3Resp) IError {
	e := s3_fail(op, where, r)
	if e is code.IoFail && e.class == 'permission' {
		probe := s3_do(t, b, 'GET', '', [['list-type', '2'], ['max-keys', '1'],
			['prefix', key]], [], [], []u8{}) or { return e }
		if probe.status == 200 {
			return io_fail('read-only', e.cause,
				's3 ${op} ${where}: the credential reads this bucket and may not write it (${e.cause})')
		}
	}
	return e
}

fn s3_where(a IoAddr) string {
	return 's3://${a.host}${a.path}'
}

// s3_iso — an HTTP date (RFC 7231 IMF-fixdate) as ISO-8601 UTC
fn s3_iso(http_date string) string {
	f := http_date.fields()
	if f.len < 5 {
		return ''
	}
	months := ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
	m := months.index(f[2]) + 1
	if m < 1 {
		return ''
	}
	return '${f[3]}-${m:02d}-${f[1].int():02d}T${f[4]}Z'
}

fn s3_entry_of(name string, r S3Resp, size_default i64) IoEntry {
	size := if cl := r.headers['content-length'] { cl.i64() } else { size_default }
	return IoEntry{
		name:     name
		kind:     'file'
		size:     size
		modified: s3_iso(r.headers['last-modified'] or { '' })
		version:  r.headers['etag'] or { '' }
	}
}

fn s3_now_iso() string {
	t := time.utc()
	return '${t.year:04d}-${t.month:02d}-${t.day:02d}T${t.hour:02d}:${t.minute:02d}:${t.second:02d}Z'
}

// s3_has_members — whether any key lies under `key/` (a "directory")
fn s3_has_members(t S3Target, b IoBinding, key string) !bool {
	prefix := if key == '' { '' } else { key + '/' }
	r := s3_do(t, b, 'GET', '', [['list-type', '2'], ['max-keys', '1'],
		['prefix', prefix]], [], [], []u8{})!
	if r.status != 200 {
		return s3_fail('list', 's3://${t.bucket}/${prefix}', r)
	}
	x := r.body.bytestr()
	return x.contains('<Contents>') || x.contains('<CommonPrefixes>')
}

fn s3_head(t S3Target, b IoBinding, key string) !S3Resp {
	return s3_do(t, b, 'HEAD', key, [], [], [], []u8{})!
}

fn (c &S3IoCarrier) io_stat(a IoAddr, b IoBinding) !IoEntry {
	t := s3_target(a, b)!
	key := s3_key(a, b)!
	where := s3_where(a)
	if key == '' {
		s3_has_members(t, b, '')!
		return IoEntry{
			name: ''
			kind: 'directory'
		}
	}
	r := s3_head(t, b, key)!
	if r.status == 200 {
		return s3_entry_of(io_base('/' + key), r, 0)
	}
	if r.status == 404 {
		if s3_has_members(t, b, key)! {
			return IoEntry{
				name: io_base('/' + key)
				kind: 'directory'
			}
		}
	}
	return s3_fail('stat', where, r)
}

fn (c &S3IoCarrier) io_read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
	t := s3_target(a, b)!
	key := s3_key(a, b)!
	where := s3_where(a)
	if limit == 0 {
		// nothing to read; the object must still be there
		c.io_stat(a, b)!
		return []u8{}
	}
	mut hdrs := [][]string{}
	if offset > 0 || limit > 0 {
		last := if limit > 0 { (offset + limit - 1).str() } else { '' }
		hdrs << ['Range', 'bytes=${offset}-${last}']
	}
	r := s3_do(t, b, 'GET', key, [], hdrs, [], []u8{})!
	if r.status == 200 || r.status == 206 {
		return r.body
	}
	if r.status == 416 {
		return []u8{}
	}
	if r.status == 404 && key != '' && s3_has_members(t, b, key) or { false } {
		return io_fail('is-directory', 'NoSuchKey', 's3 read ${where}: a key prefix, not an object')
	}
	return s3_fail('read', where, r)
}

fn s3_put(t S3Target, b IoBinding, a IoAddr, key string, data []u8, hdrs [][]string, op string, absent_is string) !IoEntry {
	where := s3_where(a)
	r := s3_do(t, b, 'PUT', key, [], hdrs, [], data)!
	if r.status == 200 || r.status == 201 || r.status == 204 {
		mut e := s3_entry_of(io_base('/' + key), r, data.len)
		return IoEntry{
			...e
			size:     data.len
			modified: if e.modified != '' { e.modified } else { s3_now_iso() }
		}
	}
	if r.status == 412 && absent_is != '' {
		return io_fail(absent_is, s3_xml_tag(r.body.bytestr(), 'Code'),
			's3 ${op} ${where}: the object exists')
	}
	if r.status == 403 {
		return s3_write_fail(t, b, op, where, key, r)
	}
	return s3_fail(op, where, r)
}

fn (c &S3IoCarrier) io_write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
	t := s3_target(a, b)!
	key := s3_key(a, b)!
	where := s3_where(a)
	if key == '' {
		return io_fail('is-directory', 's3', 's3 write ${where}: the bucket root is not an object')
	}
	match cond.kind {
		'must-not-exist' {
			return s3_put(t, b, a, key, data, [['If-None-Match', '*']], 'write', 'exists')
		}
		'must-exist' {
			h := s3_head(t, b, key)!
			if h.status != 200 {
				return s3_fail('write', where, h)
			}
			return s3_put(t, b, a, key, data, [
				['If-Match', h.headers['etag'] or { '' }],
			], 'write', '')
		}
		'version' {
			return s3_put(t, b, a, key, data, [['If-Match', cond.version]], 'write', '')
		}
		else {
			return s3_put(t, b, a, key, data, [], 'write', '')
		}
	}
}

fn (c &S3IoCarrier) io_append(a IoAddr, b IoBinding, data []u8) !IoEntry {
	t := s3_target(a, b)!
	key := s3_key(a, b)!
	where := s3_where(a)
	// read + a PUT conditional on what was read; a writer in between is
	// answered 412 and the append is tried again on the new object
	for _ in 0 .. 3 {
		g := s3_do(t, b, 'GET', key, [], [], [], []u8{})!
		mut body := []u8{}
		mut hdrs := [][]string{}
		if g.status == 200 {
			body = g.body.clone()
			hdrs << ['If-Match', g.headers['etag'] or { '' }]
		} else if g.status == 404 {
			hdrs << ['If-None-Match', '*']
		} else {
			return s3_fail('append', where, g)
		}
		body << data
		e := s3_put(t, b, a, key, body, hdrs, 'append', 'changed') or {
			if err is code.IoFail && err.class == 'changed' {
				continue
			}
			return err
		}
		return e
	}
	return io_fail('busy', 'PreconditionFailed', 's3 append ${where}: the object kept changing')
}

fn (c &S3IoCarrier) io_remove(a IoAddr, b IoBinding) ! {
	t := s3_target(a, b)!
	key := s3_key(a, b)!
	where := s3_where(a)
	h := s3_head(t, b, key)!
	if h.status != 200 {
		if h.status == 404 && s3_has_members(t, b, key) or { false } {
			return io_fail('is-directory', 's3', 's3 remove ${where}: a key prefix, not an object')
		}
		return s3_fail('remove', where, h)
	}
	r := s3_do(t, b, 'DELETE', key, [], [], [], []u8{})!
	if r.status == 200 || r.status == 204 {
		return
	}
	if r.status == 403 {
		return s3_write_fail(t, b, 'remove', where, key, r)
	}
	return s3_fail('remove', where, r)
}

fn (c &S3IoCarrier) io_rename(from IoAddr, to IoAddr, b IoBinding) ! {
	tf := s3_target(from, b)!
	kf := s3_key(from, b)!
	tt := s3_target(to, b)!
	kt := s3_key(to, b)!
	if tf.bucket == tt.bucket && kf == kt {
		c.io_stat(from, b)!
		return
	}
	if kf == '' || kt == '' {
		return io_fail('is-directory', 's3', 's3 rename: the bucket root is not an object')
	}
	src := '/${tf.bucket}/${aws_uri_encode(kf, false)}'
	r := s3_do(tt, b, 'PUT', kt, [], [], [['x-amz-copy-source', src]], []u8{})!
	// a copy can fail after its 200 (the error is in the body)
	if r.status != 200 || r.body.bytestr().contains('<Error>') {
		if r.status == 403 {
			return s3_write_fail(tt, b, 'rename', s3_where(to), kt, r)
		}
		if r.status == 404 {
			return s3_fail('rename', s3_where(from), r)
		}
		return s3_fail('rename', s3_where(to), r)
	}
	d := s3_do(tf, b, 'DELETE', kf, [], [], [], []u8{})!
	if d.status != 200 && d.status != 204 {
		if d.status == 403 {
			return s3_write_fail(tf, b, 'rename', s3_where(from), kf, d)
		}
		return s3_fail('rename', s3_where(from), d)
	}
}

fn (c &S3IoCarrier) io_list(a IoAddr, b IoBinding) ![]IoEntry {
	t := s3_target(a, b)!
	key := s3_key(a, b)!
	where := s3_where(a)
	prefix := if key == '' { '' } else { key + '/' }
	mut out := []IoEntry{}
	mut token := ''
	for {
		mut params := [['list-type', '2'], ['delimiter', '/'],
			['prefix', prefix]]
		if token != '' {
			params << ['continuation-token', token]
		}
		r := s3_do(t, b, 'GET', '', params, [], [], []u8{})!
		if r.status != 200 {
			return s3_fail('list', where, r)
		}
		x := r.body.bytestr()
		for blk in s3_xml_blocks(x, 'Contents') {
			k := s3_xml_tag(blk, 'Key')
			if !k.starts_with(prefix) || k.len == prefix.len {
				continue // the "directory marker" object of the prefix itself
			}
			name := k[prefix.len..]
			lm := s3_xml_tag(blk, 'LastModified')
			out << IoEntry{
				name:     name
				kind:     'file'
				size:     s3_xml_tag(blk, 'Size').i64()
				modified: if lm.len >= 19 { lm[..19] + 'Z' } else { lm }
				version:  s3_xml_tag(blk, 'ETag')
			}
		}
		for blk in s3_xml_blocks(x, 'CommonPrefixes') {
			p := s3_xml_tag(blk, 'Prefix')
			if !p.starts_with(prefix) {
				continue
			}
			out << IoEntry{
				name: p[prefix.len..].trim_right('/')
				kind: 'directory'
			}
		}
		if s3_xml_tag(x, 'IsTruncated') == 'true' {
			token = s3_xml_tag(x, 'NextContinuationToken')
			if token != '' {
				continue
			}
		}
		break
	}
	if out.len == 0 && key != '' {
		h := s3_head(t, b, key)!
		if h.status == 200 {
			return io_fail('not-directory', 's3', 's3 list ${where}: an object, not a key prefix')
		}
		return io_fail('not-found', 'NoSuchKey', 's3 list ${where}: no key under this prefix')
	}
	return out
}

fn (c &S3IoCarrier) io_mkdir(a IoAddr, b IoBinding) ! {
	return io_fail('unsupported', 's3',
		's3 make-dir ${s3_where(a)}: s3 has no directories (DESIGN-2125 §3.4)')
}
