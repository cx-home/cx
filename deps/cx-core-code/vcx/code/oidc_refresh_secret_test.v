module code

// oidc_refresh_secret_test.v — https://github.com/cx-home/cx-core-code/issues/374:
// `[$oidc:refresh]` takes its refresh token as a `[?secret]` value — the shape
// the secrets seam (`secrets:with-resolved`) hands an operation — and CONSUMES
// it onto the token request, as every other credential oidc reads is consumed
// where it is used (cxdm.md §12; RULED: SEC-1, Letter 34.3). It read the token
// with crypto_arg_str alone, so a `[?secret]` was refused E_OIDC_ARG_INVALID
// before any request; the only way around was `[?reveal]` (a secret-reveal
// grant the caller should not need to put a token on the wire).
//
// A loopback token endpoint records the request body and answers a token
// response.
//   a — a [?secret]-wrapped refresh token reaches the endpoint
//       (grant_type=refresh_token, the token value as sent) and the answer is
//       [tokens …]
//   b — a plain string token is unchanged (guard)
import net
import sync

struct OrSrv {
mut:
	tl     &net.TcpListener = unsafe { nil }
	port   int
	mu     &sync.Mutex = sync.new_mutex()
	bodies []string
}

fn or_pool_clear() {
	mut to_close := []&HttpPoolConn{}
	g_http_pool_mu.lock()
	for _, list in g_http_pool {
		for c in list {
			to_close << c
		}
	}
	g_http_pool.clear()
	g_http_pool_total = 0
	g_http_pool_mu.unlock()
	for mut c in to_close {
		c.pool_close()
	}
}

fn or_srv_start() &OrSrv {
	or_pool_clear()
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	mut s := &OrSrv{
		tl: l
	}
	s.port = int((l.addr() or { panic('addr: ${err.msg()}') }).port() or { panic('port') })
	spawn or_srv_loop(mut s)
	return s
}

fn (mut s OrSrv) stop() {
	s.tl.close() or {}
}

fn or_srv_loop(mut s OrSrv) {
	for {
		mut c := s.tl.accept() or { return }
		spawn or_srv_conn(mut s, mut c)
	}
}

// or_srv_conn — read the head and its Content-Length body, record the body,
// answer a token response
fn or_srv_conn(mut s OrSrv, mut c net.TcpConn) {
	mut req := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := c.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
		req << tmp[..n]
		t := req.bytestr()
		if t.contains('\r\n\r\n') {
			head := t.all_before('\r\n\r\n').to_lower()
			cl := head.all_after('content-length:').all_before('\r\n').trim_space().int()
			if t.all_after('\r\n\r\n').len >= cl {
				s.mu.lock()
				s.bodies << t.all_after('\r\n\r\n')
				s.mu.unlock()
				break
			}
		}
	}
	body := '{"access_token":"at-2","token_type":"Bearer","expires_in":3600}'
	c.write_string('HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.len}\r\nConnection: close\r\n\r\n${body}') or {}
	c.close() or {}
}

fn (mut s OrSrv) seen() []string {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.bodies.clone()
}

// or_refresh — the program: a provider whose token endpoint is the stub
// (allow-insecure: a loopback http endpoint), then ONE refresh with `token`
fn or_refresh(port int, token string) string {
	caps_set_all()
	prog := "[?lib 'cx-stdlib/oidc']\n[?lib 'cx-stdlib/time']\n[?let [= \$p [oidc-provider issuer='http://127.0.0.1:${port}' authorization-endpoint='http://127.0.0.1:${port}/authorize' token-endpoint='http://127.0.0.1:${port}/token' jwks-uri='http://127.0.0.1:${port}/jwks']] [= \$c [\$oidc:config \$p {client-id: 'my-client', redirect-uri: 'http://127.0.0.1:${port}/cb', allow-insecure: true}]] [= \$now [\$time:datetime 2023 11 14 22 13 20]] [= \$t [\$oidc:refresh \$c ${token} [client-auth method=:none] \$now {}]] [?match \$t [case [err code=\$e message=\$m] [?str '{\$e} {\$m}']] [else \$t]]]"
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn test_a_a_secret_refresh_token_is_consumed_onto_the_request() {
	mut s := or_srv_start()
	defer {
		s.stop()
	}
	out := or_refresh(s.port, "[?secret 'rt-1']")
	seen := s.seen()
	assert out.contains('[tokens') && out.contains('at-2'), 'a: a [?secret] refresh token did not refresh: ${out}'
	assert seen.len == 1 && seen[0].contains('grant_type=refresh_token')
		&& seen[0].contains('refresh_token=rt-1'), 'a: the token request did not carry the refresh token: ${seen}'
}

fn test_b_a_plain_refresh_token_is_unchanged() {
	mut s := or_srv_start()
	defer {
		s.stop()
	}
	out := or_refresh(s.port, "'rt-1'")
	seen := s.seen()
	assert out.contains('[tokens') && seen.len == 1 && seen[0].contains('refresh_token=rt-1'), 'b: a plain refresh token: ${out} ${seen}'
}
