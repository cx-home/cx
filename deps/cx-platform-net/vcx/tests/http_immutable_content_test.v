// http_immutable_content_test.v — cx-platform-net#22 (http.md §14.5): the
// declared immutable-content route, over a real loopback socket.
//
// A cx program declares `[?http-service … [immutable-content prefix='/media'
// store=$blobs]]` in THIS process, with the blob source hook replaced by an
// in-memory one (the store registers the real one; net cannot import it). The
// V side is the client: raw HTTP/1.1 over TCP, so every byte on the wire is
// what is asserted.
//
// What this proves:
//   1. GET <prefix>/<hex>.<ext> answers the blob byte-exact; the ETag is the
//      hex, and the hex is the SHA-256 of the bytes on the wire; Content-Type
//      is the extension's from the closed table; Cache-Control is public,
//      max-age=31536000, immutable.
//   2. If-None-Match on the ETag (also weak, also in a list, and `*`) is 304
//      with no body and the same ETag / Cache-Control; a different tag is 200.
//   3. HEAD answers the headers and the blob's Content-Length, no body.
//   4. 404: a name that is not 64 lowercase hex + a known extension, a nested
//      path, and a hash the source does not hold (also under If-None-Match).
//   5. 500 and none of the bytes when a blob does not rehash to its key.
//   6. A method other than GET/HEAD is 405 with Allow; the service's own
//      resources still answer beside the route.
//   7. The declaration refuses (CXER0001) a missing store=, a source that
//      refuses the store= value, a non-literal prefix, a [resource] under the
//      prefix, a second clause on the same prefix, an unknown attribute, and a
//      service with no port.
module main

import code
import crypto.sha256
import cx
import cxnet
import net
import os
import time
import xap as _

@[heap]
struct IcBlobs {
mut:
	m map[string]string
}

fn ic_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 28900 + int(salt)
}

// ic_blob — binary octets: a PNG signature, every byte value, invalid UTF-8.
fn ic_blob(n int) string {
	mut b := [u8(0x89), `P`, `N`, `G`, 0x0d, 0x0a, 0x1a, 0x0a]
	for i in 0 .. n {
		b << u8((i * 7 + 3) % 256)
	}
	b << [u8(0xff), 0xfe, 0x00, 0xc3]
	return b.bytestr()
}

fn ic_hex(s string) string {
	return sha256.sum256(s.bytes()).hex()
}

// ic_wire_hooks installs the in-memory blob source: a `[test-blobs]` element
// is a source, anything else is refused at declaration.
fn ic_wire_hooks(blobs &IcBlobs) {
	cxnet.register_blob_source_hook(fn (source cx.Node) ! {
		if !source.is_element() || source.element().name != 'test-blobs' {
			return error('not a [test-blobs] source')
		}
	}, fn [blobs] (source cx.Node, key string, body bool) !cxnet.BlobFetch {
		v := blobs.m[key] or { return cxnet.BlobFetch{} }
		return cxnet.BlobFetch{
			found: true
			bytes: if body { v } else { '' }
		}
	})
}

struct IcResp {
	status int
	head   string            // the raw status line + header block
	hdrs   map[string]string // lower-cased names
	body   string
}

fn ic_req(port int, method string, path string, extra string) IcResp {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	c.set_read_timeout(5 * time.second)
	c.write_string('${method} ${path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n${extra}\r\n') or {
		panic('write: ${err}')
	}
	mut all := []u8{}
	mut buf := []u8{len: 65536}
	for {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		all << buf[..n]
	}
	c.close() or {}
	raw := all.bytestr()
	cut := raw.index('\r\n\r\n') or { panic('no header end in ${raw}') }
	head := raw[..cut]
	lines := head.split('\r\n')
	mut hdrs := map[string]string{}
	for l in lines[1..] {
		i := l.index(':') or { continue }
		hdrs[l[..i].to_lower()] = l[i + 1..].trim_space()
	}
	return IcResp{
		status: lines[0].split(' ')[1].int()
		head:   head
		hdrs:   hdrs
		body:   raw[cut + 4..]
	}
}

fn ic_eval(src string, mut env code.MatchEnv) !cx.Node {
	prog := cx.parse_program(src) or { panic('parse: ${err}\n${src}') }
	return code.eval(prog.body, mut env)
}

fn ic_wait(port int) {
	for _ in 0 .. 50 {
		if mut c := net.dial_tcp('127.0.0.1:${port}') {
			c.close() or {}
			return
		}
		time.sleep(50 * time.millisecond)
	}
	panic('listener never bound on ${port}')
}

fn test_immutable_content_round_trip() {
	webp := ic_blob(5000)
	jpg := ic_blob(300)
	hw := ic_hex(webp)
	hj := ic_hex(jpg)
	tampered := ic_blob(64)
	ht := ic_hex(tampered)
	mut blobs := &IcBlobs{}
	blobs.m['sha2-256:${hw}'] = webp
	blobs.m['sha2-256:${hj}'] = jpg
	// a blob that no longer rehashes to its key
	blobs.m['sha2-256:${ht}'] = tampered + 'x'
	mut env := code.new_env()
	ic_wire_hooks(blobs)
	port := ic_port()
	ic_eval("[?let [= \$blobs [test-blobs]]
	  [?http-service on=http port=${port} name=ic-media
	    [bind-host '127.0.0.1']
	    [resource [get '/health'] [response status=200 [body 'ok']]]
	    [resource [get '/plain-304'] [response status=304]]
	    [immutable-content prefix='/media/' store=\$blobs]]]", mut env) or {
		panic('declare: ${err}')
	}
	ic_wait(port)

	// 1. the blob, byte-exact, with the three headers
	for f in [['${hw}.webp', 'image/webp', webp], ['${hj}.jpg', 'image/jpeg', jpg],
		['${hj}.jpeg', 'image/jpeg', jpg], ['${hw}.png', 'image/png', webp],
		['${hw}.avif', 'image/avif', webp], ['${hw}.pdf', 'application/pdf', webp]] {
		r := ic_req(port, 'GET', '/media/${f[0]}', '')
		assert r.status == 200, '${f[0]}: ${r.head}'
		assert r.hdrs['content-type'] == f[1]
		assert r.hdrs['cache-control'] == 'public, max-age=31536000, immutable'
		hash := f[0].all_before('.')
		assert r.hdrs['etag'] == '"${hash}"'
		assert ic_hex(r.body) == hash, 'the hash is the SHA-256 of the bytes on the wire'
		assert r.body == f[2]
		assert r.hdrs['content-length'] == '${f[2].len}'
		assert r.hdrs['x-content-type-options'] == 'nosniff'
	}

	// 2. a cache revalidating
	for inm in ['"${hw}"', 'W/"${hw}"', '"abc", "${hw}"', '*'] {
		r := ic_req(port, 'GET', '/media/${hw}.webp', 'If-None-Match: ${inm}\r\n')
		assert r.status == 304, 'If-None-Match: ${inm}: ${r.head}'
		assert r.body == ''
		assert r.hdrs['etag'] == '"${hw}"'
		assert r.hdrs['cache-control'] == 'public, max-age=31536000, immutable'
		assert 'content-length' !in r.hdrs, 'a 304 carries no Content-Length (RFC 9110 §8.6)'
	}
	other := ic_req(port, 'GET', '/media/${hw}.webp', 'If-None-Match: "${hj}"\r\n')
	assert other.status == 200
	assert other.body == webp

	// 3. HEAD: the headers, the length, no body
	hd := ic_req(port, 'HEAD', '/media/${hj}.jpg', '')
	assert hd.status == 200
	assert hd.body == ''
	assert hd.hdrs['etag'] == '"${hj}"'
	assert hd.hdrs['content-type'] == 'image/jpeg'
	assert hd.hdrs['cache-control'] == 'public, max-age=31536000, immutable'
	assert hd.hdrs['content-length'] == '${jpg.len}'

	// 4. not found
	zero := '0'.repeat(64)
	for p in ['/media/${zero}.webp', '/media/${hw}.exe', '/media/${hw}.svg', '/media/${hw}',
		'/media/${hw}.', '/media/${hw[..63]}.webp', '/media/${hw.to_upper()}.webp',
		'/media/x/${hw}.webp', '/media/${hw}.webp.png', '/media/${hw}.WEBP'] {
		r := ic_req(port, 'GET', p, '')
		assert r.status == 404, '${p}: ${r.head}'
		assert !r.body.contains(webp[..16])
	}
	gone := ic_req(port, 'GET', '/media/${zero}.webp', 'If-None-Match: "${zero}"\r\n')
	assert gone.status == 404, 'a 304 needs the source to hold the hash'

	// 5. a blob that does not rehash to its key: 500, nothing of it served
	bad := ic_req(port, 'GET', '/media/${ht}.png', '')
	assert bad.status == 500, bad.head
	assert !bad.body.contains(tampered[..16])
	assert 'etag' !in bad.hdrs

	// 6. other methods, and the resources beside the route
	post := ic_req(port, 'POST', '/media/${hw}.webp', 'Content-Length: 0\r\n')
	assert post.status == 405
	assert post.hdrs['allow'] == 'GET, HEAD'
	health := ic_req(port, 'GET', '/health', '')
	assert health.status == 200
	assert health.body == 'ok'
	assert ic_req(port, 'GET', '/media', '').status == 404

	// 7. a route's own 304 is unchanged: it keeps the Content-Length: 0 it
	// always carried (only the clause's 304 drops it)
	p304 := ic_req(port, 'GET', '/plain-304', '')
	assert p304.status == 304, p304.head
	assert p304.hdrs['content-length'] == '0', p304.head
}

fn test_immutable_content_declaration_refusals() {
	mut env := code.new_env()
	ic_wire_hooks(&IcBlobs{})
	port := ic_port() + 100
	cases := [
		["[immutable-content prefix='/media']", 'needs store='],
		["[immutable-content prefix='/media' store=[other]]", 'store=: not a [test-blobs] source'],
		["[immutable-content prefix='/media/:file' store=\$b]", 'prefix= must be a literal path'],
		["[immutable-content prefix='/' store=\$b]", 'prefix= must be a literal path'],
		["[immutable-content prefix='media' store=\$b]", 'prefix= must be a literal path'],
		["[immutable-content prefix='/media' store=\$b ttl=1]", 'takes prefix= and store='],
		["[immutable-content prefix='/media' store=\$b] [immutable-content prefix='/media/' store=\$b]", "takes prefix='/media' twice"],
		["[resource [get '/media/:file'] [response status=200]] [immutable-content prefix='/media' store=\$b]", "prefix='/media' takes the path of [resource [get '/media/:file']]"],
	]
	for c in cases {
		src := "[?let [= \$b [test-blobs]] [?http-service on=http port=${port} name=ic-bad [bind-host '127.0.0.1'] ${c[0]}]]"
		ic_eval(src, mut env) or {
			assert err.msg().contains('[immutable-content] ${c[1]}'), '${c[0]}: ${err.msg()}'
			assert err is code.EvalError && (err as code.EvalError).code == 'cx-err:CXER0001'
			continue
		}
		assert false, '${c[0]} was accepted'
	}
	// no port: the route serves on the real-socket listener only
	ic_eval("[?let [= \$b [test-blobs]] [?http-service on=http name=ic-noport [immutable-content prefix='/media' store=\$b]]]", mut
		env) or {
		assert err.msg().contains('declare port='), err.msg()
		return
	}
	assert false, 'a service with no port was accepted'
}
