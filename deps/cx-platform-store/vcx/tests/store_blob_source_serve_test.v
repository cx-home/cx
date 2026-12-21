// store_blob_source_serve_test.v — cx-platform-net#22 (net's http.md §14.5)
// end to end: a cx program puts a blob in a real mem:// store and serves it with
// `[immutable-content prefix='/media' store=$store]`; the store's own blob source
// (store_blob_source.v, registered by store_ring2_register) answers the route.
// The V side is a raw HTTP/1.1 client over loopback.
module main

import code
import crypto.sha256
import cx
import net
import os
import time
import xap as _

struct BsResp {
	status int
	hdrs   map[string]string
	body   string
}

fn bs_req(port int, path string, extra string) BsResp {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	c.set_read_timeout(5 * time.second)
	c.write_string('GET ${path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n${extra}\r\n') or {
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
	lines := raw[..cut].split('\r\n')
	mut hdrs := map[string]string{}
	for l in lines[1..] {
		i := l.index(':') or { continue }
		hdrs[l[..i].to_lower()] = l[i + 1..].trim_space()
	}
	return BsResp{
		status: lines[0].split(' ')[1].int()
		hdrs:   hdrs
		body:   raw[cut + 4..]
	}
}

fn test_a_mem_store_serves_through_immutable_content() {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	port := 29100 + int(salt)
	// octets that are not UTF-8, so get-blob holds them as bytes
	blob := '0x89504e470d0a1a0a00fffe' + '0123456789abcdef'.repeat(64)
	mut env := code.new_env()
	src := "[?lib 'cx-platform/store']
[?let [= \$s [\$store:open 'mem://serve-blob']]
      [= \$k [\$store:put-blob \$s ${blob}::bytes]]
  [?http-service on=http port=${port} name=bs-media
    [bind-host '127.0.0.1']
    [immutable-content prefix='/media' store=\$s]
    [resource [get '/key'] [response status=200 [body \$k]]]]]"
	prog := cx.parse_program(src) or { panic('parse: ${err}') }
	code.eval(prog.body, mut env) or { panic('declare: ${err}') }
	for _ in 0 .. 50 {
		if mut c := net.dial_tcp('127.0.0.1:${port}') {
			c.close() or {}
			break
		}
		time.sleep(50 * time.millisecond)
	}
	key := bs_req(port, '/key', '').body
	assert key.starts_with('sha2-256:'), key
	hex := key.all_after('sha2-256:')
	r := bs_req(port, '/media/${hex}.webp', '')
	assert r.status == 200
	assert r.hdrs['etag'] == '"${hex}"'
	assert r.hdrs['content-type'] == 'image/webp'
	assert r.hdrs['cache-control'] == 'public, max-age=31536000, immutable'
	assert sha256.sum256(r.body.bytes()).hex() == hex, 'the hash is the SHA-256 of the bytes on the wire'
	assert r.body.len == (blob.len - 2) / 2
	nm := bs_req(port, '/media/${hex}.webp', 'If-None-Match: "${hex}"\r\n')
	assert nm.status == 304
	assert nm.body == ''
	assert bs_req(port, '/media/${'0'.repeat(64)}.webp', '').status == 404
	assert bs_req(port, '/media/${'0'.repeat(64)}.webp', 'If-None-Match: "${'0'.repeat(64)}"\r\n').status == 404
}
