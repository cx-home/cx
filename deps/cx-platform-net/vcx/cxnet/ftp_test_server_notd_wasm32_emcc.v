@[has_globals]
module cxnet

import code {
	el_attr_str,
	net_join_host_port,
	mk_err,
}
import cx
import net
import net.mbedtls
import sync
import time

// ftp_test_server_notd_wasm32_emcc.v — the in-process FTPS peer cx-platform/ftp
// is graded against (cx-private #1458; ftp.md §1.3's dependency, delivered).
//
// A loopback-only RFC 959 server over an in-memory tree, speaking what the
// module's client speaks — explicit AUTH TLS or implicit TLS through the SAME
// fork mbedTLS (server role, net.md §3.6), PBSZ/PROT, FEAT, EPSV/PASV and
// EPRT/PORT, REST, MLSD/MLST (RFC 3659) and a Unix LIST, RETR/STOR,
// RNFR/RNTO, DELE/RMD/MKD — booted by vcx/tests/ftp_real_socket_test.v and by
// any CX program through `ftp:test-server` (a file-drop scenario boots it the
// same way). Its identity is the certificate and key the CALLER hands it: no
// private key is committed here, and the test generates its pair at run time.
//
// THE ADVERSARIAL POSTURES are declared on the config, one per attack class
// the corpus grades purely and this server makes live: a 227 naming a third
// host (the bounce), no EPSV, a refused AUTH TLS, a refused PROT P, a refused
// REST, a transfer that stalls without closing, a transfer cut mid-file (once
// — the next RETR completes, which is what a resume needs), a LIST in a shape
// no reader recognizes, a busy path. It counts what a test must assert: the
// connections it saw, the logins, and every PASS that arrived in the clear.

pub struct FtpTestNode {
pub mut:
	kind   string = 'file' // file | dir | link
	data   []u8
	mtime  i64 // unix seconds
	target string
}

@[params]
pub struct FtpTestConfig {
pub mut:
	tls         string = 'explicit' // explicit | implicit
	cert_pem    string
	key_pem     string
	users       map[string]string
	anonymous   bool
	pasv_host   string // the host a 227 names; '' = the listener's own
	epsv        bool = true
	mlsd        bool = true
	list_shape  string = 'unix' // unix | garbage
	auth_tls    bool   = true
	prot_p      bool   = true
	rest        bool   = true
	stall_after i64    = -1
	cut_after   i64    = -1
	busy        []string
	// unreadable: files the account cannot open — RETR answers vsftpd's
	// "550 Failed to open file." while SIZE / MDTM / MLST still answer (they
	// stat, they do not open); read_only_users: accounts under vsftpd's
	// write_enable=NO — every write verb answers "550 Permission denied."
	// (DESIGN-2125 §3.5's no-permission and read-only rows, piece P2)
	unreadable      []string
	read_only_users []string
	// require_reuse: vsftpd's require_ssl_reuse=YES (its default) — the
	// control and data channels' server SSLConns share ONE SSLSessionStore,
	// and a data handshake that did not resume the control channel's session
	// is closed and the transfer command answered
	// "522 SSL connection failed; session reuse required"
	// (https://github.com/cx-home/cx-platform-net/issues/30, DESIGN-30 S2)
	require_reuse bool
	// control_session=false (with require_reuse): the CONTROL channel's
	// handshake issues no session — no cache entry, no ticket — so the
	// client has none to offer and every protected data channel is refused
	// (the session-withheld refusal case)
	control_session bool = true
}

@[heap]
pub struct FtpTestServer {
pub:
	id   int
	port int
pub mut:
	cfg            FtpTestConfig
	nodes          map[string]FtpTestNode
	mu             &sync.Mutex = sync.new_mutex()
	listener       &net.TcpListener = unsafe { nil }
	stopped        bool
	connects       int
	logins         int
	cleartext_pass int
	transfers      int
	reuse_refused  int // data handshakes refused for not resuming (require_reuse)
	store          &mbedtls.SSLSessionStore = unsafe { nil }
}

__global g_ftpt_servers = map[int]&FtpTestServer{}
__global g_ftpt_next = int(1)

fn ftpt_parent(p string) string {
	i := p.last_index('/') or { return '' }
	if i == 0 {
		return '/'
	}
	return p[..i]
}

fn ftpt_base(p string) string {
	i := p.last_index('/') or { return p }
	return p[i + 1..]
}

// ftp_test_server_start boots the server on 127.0.0.1 and a port the kernel
// picks, every ancestor of a seeded path a directory.
pub fn ftp_test_server_start(cfg FtpTestConfig, nodes map[string]FtpTestNode) !&FtpTestServer {
	if cfg.cert_pem == '' || cfg.key_pem == '' {
		return error('ftp test server: an FTPS peer needs the certificate and key the caller hands it')
	}
	mut tree := map[string]FtpTestNode{}
	for p, n in nodes {
		tree[p] = n
		mut d := ftpt_parent(p)
		for d != '' {
			if d !in tree {
				tree[d] = FtpTestNode{
					kind:  'dir'
					mtime: n.mtime
				}
			}
			if d == '/' {
				break
			}
			d = ftpt_parent(d)
		}
	}
	store := if cfg.require_reuse {
		mbedtls.new_ssl_session_store()!
	} else {
		&mbedtls.SSLSessionStore(unsafe { nil })
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	l.set_accept_timeout(200 * time.millisecond)
	port := (l.addr()!).port()!
	mut mu := ftp_mu()
	mu.lock()
	id := g_ftpt_next
	g_ftpt_next++
	mut s := &FtpTestServer{
		id:       id
		port:     int(port)
		cfg:      cfg
		nodes:    tree
		listener: l
		store:    store
	}
	g_ftpt_servers[id] = s
	mu.unlock()
	spawn ftpt_accept_loop(mut s)
	return s
}

pub fn ftp_test_server_stop(id int) {
	mut mu := ftp_mu()
	mu.lock()
	mut s := g_ftpt_servers[id] or {
		mu.unlock()
		return
	}
	g_ftpt_servers.delete(id)
	mu.unlock()
	s.mu.lock()
	s.stopped = true
	s.mu.unlock()
}

// reuse_refusals — data handshakes refused for not resuming the session
pub fn (mut s FtpTestServer) reuse_refusals() int {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.reuse_refused
}

pub fn (mut s FtpTestServer) file(path string) ?[]u8 {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	n := s.nodes[path] or { return none }
	if n.kind != 'file' {
		return none
	}
	return n.data.clone()
}

// ftp_test_server_file_of — a seeded or written file's octets, by server id
pub fn ftp_test_server_file_of(id int, path string) ?[]u8 {
	mut mu := ftp_mu()
	mu.lock()
	mut srv := g_ftpt_servers[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return srv.file(path)
}

pub fn (mut s FtpTestServer) has(path string) bool {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return path in s.nodes
}

pub fn (mut s FtpTestServer) counts() (int, int, int) {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.connects, s.logins, s.cleartext_pass
}

fn (mut s FtpTestServer) is_stopped() bool {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.stopped
}

fn ftpt_accept_loop(mut s FtpTestServer) {
	for !s.is_stopped() {
		mut conn := net_tcp_accept(mut s.listener) or { continue }
		s.mu.lock()
		s.connects++
		s.mu.unlock()
		spawn ftpt_serve(mut s, mut conn)
	}
	s.listener.close() or {}
}

// ── one control connection ───────────────────────────────────────────

@[heap]
struct FtptConn {
mut:
	srv       &FtpTestServer
	tcp       &net.TcpConn
	ssl       &mbedtls.SSLConn = unsafe { nil }
	rbuf      []u8
	user      string
	logged_in bool
	prot      bool
	pasv      &net.TcpListener = unsafe { nil }
	active    string
	rest      i64
	rnfr      string
}

// server_ssl — a server-role SSLConn; under require_reuse every channel's
// shares the server's SSLSessionStore (the control channel's only when
// control_session holds).
fn (c &FtptConn) server_ssl(control bool) !&mbedtls.SSLConn {
	store := if control && !c.srv.cfg.control_session {
		&mbedtls.SSLSessionStore(unsafe { nil })
	} else {
		c.srv.store
	}
	return mbedtls.new_ssl_server_conn(mbedtls.SSLConnectConfig{
		cert:                   c.srv.cfg.cert_pem
		cert_key:               c.srv.cfg.key_pem
		in_memory_verification: true
		read_timeout:           10 * time.second
		session_store:          store
	})!
}

const ftpt_reuse_refused = 'session reuse required'

fn (mut c FtptConn) send(line string) {
	b := '${line}\r\n'.bytes()
	if !isnil(c.ssl) {
		c.ssl.write(b) or {}
		return
	}
	c.tcp.write(b) or {}
}

fn (mut c FtptConn) read_line() !string {
	for {
		i := c.rbuf.index(`\n`)
		if i >= 0 {
			line := c.rbuf[..i].bytestr().trim_right('\r')
			c.rbuf = c.rbuf[i + 1..].clone()
			return line
		}
		mut buf := []u8{len: 4096}
		n := if !isnil(c.ssl) { c.ssl.read(mut buf)! } else { c.tcp.read(mut buf)! }
		if n <= 0 {
			return error('closed')
		}
		c.rbuf << buf[..n]
	}
	return error('unreachable')
}

fn ftpt_serve(mut s FtpTestServer, mut tcp net.TcpConn) {
	tcp.set_read_timeout(30 * time.second)
	mut c := &FtptConn{
		srv: s
		tcp: tcp
	}
	defer {
		if !isnil(c.ssl) {
			c.ssl.close_notify()
			c.ssl.shutdown() or {}
		}
		if !isnil(c.pasv) {
			c.pasv.close() or {}
		}
		tcp.close() or {}
	}
	if s.cfg.tls == 'implicit' {
		mut ssl := c.server_ssl(true) or { return }
		ssl.accept_conn(mut tcp) or { return }
		c.ssl = ssl
	}
	c.send('220 cx ftp test server ready')
	for !s.is_stopped() {
		line := c.read_line() or { return }
		sp := line.index(' ') or { line.len }
		verb := line[..sp].to_upper()
		arg := if sp < line.len { line[sp + 1..] } else { '' }
		if !c.command(verb, arg) {
			return
		}
	}
}

fn ftpt_abs(arg string) string {
	if arg.starts_with('/') {
		return arg
	}
	return '/' + arg
}

fn ftpt_modify(t i64) string {
	u := time.unix(t).as_utc()
	return '${u.year:04}${u.month:02}${u.day:02}${u.hour:02}${u.minute:02}${u.second:02}'
}

fn ftpt_facts(n FtpTestNode) string {
	return match n.kind {
		'dir' { 'type=dir;modify=${ftpt_modify(n.mtime)};' }
		'link' { 'type=OS.unix=slink:${n.target};modify=${ftpt_modify(n.mtime)};' }
		else { 'type=file;size=${n.data.len};modify=${ftpt_modify(n.mtime)};' }
	}
}

const ftpt_months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov',
	'Dec']

fn ftpt_list_line(name string, n FtpTestNode, shape string) string {
	if shape == 'garbage' {
		return '?????????? ? ? ? ? ? ${name}'
	}
	u := time.unix(n.mtime).as_utc()
	when := '${ftpt_months[u.month - 1]} ${u.day:02} ${u.hour:02}:${u.minute:02}'
	return match n.kind {
		'dir' { 'drwxr-xr-x    2 ftp      ftp             0 ${when} ${name}' }
		'link' { 'lrwxrwxrwx    1 ftp      ftp             0 ${when} ${name} -> ${n.target}' }
		else { '-rw-r--r--    1 ftp      ftp      ${n.data.len:8} ${when} ${name}' }
	}
}

fn (mut c FtptConn) children(dir string) []string {
	mut out := []string{}
	prefix := if dir == '/' { '/' } else { dir + '/' }
	for p, _ in c.srv.nodes {
		if p != dir && p.starts_with(prefix) && !p[prefix.len..].contains('/') {
			out << p
		}
	}
	out.sort()
	return out
}

// open_data — the data connection, after the 150: accepted on the passive
// listener or dialed at the active address, then protected where PROT P was
// accepted (the server half of the handshake).
fn (mut c FtptConn) open_data() !(&net.TcpConn, &mbedtls.SSLConn) {
	mut conn := &net.TcpConn(unsafe { nil })
	if !isnil(c.pasv) {
		c.pasv.set_accept_timeout(10 * time.second)
		conn = net_tcp_accept(mut c.pasv)!
		c.pasv.close() or {}
		c.pasv = unsafe { nil }
	} else if c.active != '' {
		conn = net.dial_tcp(c.active)!
		c.active = ''
	} else {
		return error('no data connection was prepared')
	}
	conn.set_read_timeout(10 * time.second)
	if c.prot {
		mut ssl := c.server_ssl(false)!
		ssl.accept_conn(mut conn) or {
			conn.close() or {}
			return err
		}
		if c.srv.cfg.require_reuse && !ssl.resumed() {
			// vsftpd's require_ssl_reuse: the data channel must resume the
			// control channel's session, or it is closed unused
			ftpt_close_data(mut conn, mut ssl, false)
			c.srv.mu.lock()
			c.srv.reuse_refused++
			c.srv.mu.unlock()
			return error(ftpt_reuse_refused)
		}
		return conn, ssl
	}
	return conn, unsafe { nil }
}

// ftpt_data_refusal — the reply to a transfer whose data connection failed:
// vsftpd's 522 for a data handshake that did not resume, else 425.
fn ftpt_data_refusal(e IError) string {
	if e.msg() == ftpt_reuse_refused {
		return '522 SSL connection failed; session reuse required'
	}
	return '425 Cannot open data connection'
}

fn ftpt_close_data(mut conn net.TcpConn, mut ssl mbedtls.SSLConn, notify bool) {
	if !isnil(ssl) {
		if notify {
			ssl.close_notify()
		}
		ssl.shutdown() or {}
	}
	conn.close() or {}
}

fn ftpt_write(mut conn net.TcpConn, mut ssl mbedtls.SSLConn, b []u8) ! {
	if b.len == 0 {
		return
	}
	if !isnil(ssl) {
		ssl.write(b)!
		return
	}
	conn.write(b)!
}

// send_data — 150, the data connection, the octets under the declared
// posture, and the completion (226), the abort (426) or nothing at all.
fn (mut c FtptConn) send_data(payload []u8) {
	c.send('150 Opening BINARY mode data connection')
	mut conn, mut ssl := c.open_data() or {
		c.send(ftpt_data_refusal(err))
		return
	}
	c.srv.mu.lock()
	stall := c.srv.cfg.stall_after
	cut := c.srv.cfg.cut_after
	if cut >= 0 {
		c.srv.cfg.cut_after = -1
	}
	c.srv.transfers++
	c.srv.mu.unlock()
	if stall >= 0 {
		n := if stall < payload.len { int(stall) } else { payload.len }
		ftpt_write(mut conn, mut ssl, payload[..n]) or {}
		// a peer that never closes: the file never ends, and nothing says so
		deadline := time.now().add(120 * time.second)
		for !c.srv.is_stopped() && time.now() < deadline {
			time.sleep(100 * time.millisecond)
		}
		ftpt_close_data(mut conn, mut ssl, false)
		return
	}
	if cut >= 0 {
		n := if cut < payload.len { int(cut) } else { payload.len }
		ftpt_write(mut conn, mut ssl, payload[..n]) or {}
		ftpt_close_data(mut conn, mut ssl, false)
		c.send('426 Connection closed; transfer aborted')
		return
	}
	ftpt_write(mut conn, mut ssl, payload) or {
		ftpt_close_data(mut conn, mut ssl, false)
		c.send('426 Connection closed; transfer aborted')
		return
	}
	ftpt_close_data(mut conn, mut ssl, true)
	c.send('226 Transfer complete')
}

fn (mut c FtptConn) recv_data() ?[]u8 {
	c.send('150 Ok to send data')
	mut conn, mut ssl := c.open_data() or {
		c.send(ftpt_data_refusal(err))
		return none
	}
	mut out := []u8{}
	mut buf := []u8{len: 32768}
	for {
		n := if !isnil(ssl) { ssl.read(mut buf) or { break } } else { conn.read(mut buf) or {
				break} }
		if n <= 0 {
			break
		}
		out << buf[..n]
	}
	ftpt_close_data(mut conn, mut ssl, false)
	return out
}

fn (mut c FtptConn) listen_passive() !int {
	if !isnil(c.pasv) {
		c.pasv.close() or {}
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	c.pasv = l
	return int((l.addr()!).port()!)
}

// command answers one command; false ends the session.
fn (mut c FtptConn) command(verb string, arg string) bool {
	mut s := c.srv
	match verb {
		'QUIT' {
			c.send('221 Goodbye')
			return false
		}
		'AUTH' {
			if s.cfg.tls == 'implicit' {
				c.send('503 Already protected')
			} else if !s.cfg.auth_tls || arg.to_upper() != 'TLS' {
				c.send('502 Command not implemented')
			} else {
				c.send('234 Proceed with negotiation')
				mut ssl := c.server_ssl(true) or { return false }
				mut tcp := c.tcp
				ssl.accept_conn(mut tcp) or { return false }
				c.ssl = ssl
			}
			return true
		}
		'USER' {
			c.user = arg
			c.logged_in = false
			c.send('331 Password required')
			return true
		}
		'PASS' {
			s.mu.lock()
			if isnil(c.ssl) {
				s.cleartext_pass++
			}
			ok := (c.user == 'anonymous' && s.cfg.anonymous)
				|| (c.user in s.cfg.users && s.cfg.users[c.user] == arg)
			if ok {
				s.logins++
			}
			s.mu.unlock()
			if ok {
				c.logged_in = true
				c.send('230 User logged in')
			} else {
				c.send('530 Login incorrect')
			}
			return true
		}
		'FEAT' {
			mut lines := ['211-Features:', ' AUTH TLS', ' PBSZ', ' PROT', ' REST STREAM', ' PASV']
			if s.cfg.epsv {
				lines << ' EPSV'
			}
			if s.cfg.mlsd {
				lines << ' MLST type*;size*;modify*;'
			}
			for l in lines {
				c.send(l)
			}
			c.send('211 End')
			return true
		}
		'SYST' {
			c.send('215 UNIX Type: L8')
			return true
		}
		'NOOP' {
			c.send('200 OK')
			return true
		}
		else {}
	}
	if !c.logged_in {
		c.send('530 Please login with USER and PASS')
		return true
	}
	if verb in ['STOR', 'APPE', 'DELE', 'RNFR', 'RNTO', 'MKD', 'RMD']
		&& c.user in s.cfg.read_only_users {
		c.send('550 Permission denied.')
		return true
	}
	match verb {
		'PBSZ' {
			c.send('200 PBSZ=0')
		}
		'PROT' {
			if arg.to_upper() == 'P' && s.cfg.prot_p {
				c.prot = true
				c.send('200 Protection level set to P')
			} else if arg.to_upper() == 'C' {
				c.prot = false
				c.send('200 Protection level set to C')
			} else {
				c.send('536 Requested PROT level not supported')
			}
		}
		'TYPE' {
			c.send('200 Type set')
		}
		'PWD' {
			c.send('257 "/" is the current directory')
		}
		'EPSV' {
			if !s.cfg.epsv {
				c.send('502 Command not implemented')
			} else {
				port := c.listen_passive() or {
					c.send('425 Cannot open passive connection')
					return true
				}
				c.send('229 Entering Extended Passive Mode (|||${port}|)')
			}
		}
		'PASV' {
			port := c.listen_passive() or {
				c.send('425 Cannot open passive connection')
				return true
			}
			host := if s.cfg.pasv_host != '' { s.cfg.pasv_host } else { '127.0.0.1' }
			h := host.replace('.', ',')
			c.send('227 Entering Passive Mode (${h},${port / 256},${port % 256})')
		}
		'EPRT' {
			f := arg.split(arg[..1])
			if f.len < 4 {
				c.send('501 Bad EPRT')
			} else {
				c.active = net_join_host_port(f[2], f[3].int())
				c.send('200 EPRT command successful')
			}
		}
		'PORT' {
			f := arg.split(',')
			if f.len != 6 {
				c.send('501 Bad PORT')
			} else {
				c.active = '${f[0]}.${f[1]}.${f[2]}.${f[3]}:${f[4].int() * 256 + f[5].int()}'
				c.send('200 PORT command successful')
			}
		}
		'REST' {
			if !s.cfg.rest {
				c.send('502 REST not implemented')
			} else {
				c.rest = arg.i64()
				c.send('350 Restarting at ${c.rest}')
			}
		}
		'MLST' {
			p := ftpt_abs(arg)
			s.mu.lock()
			n := s.nodes[p] or {
				s.mu.unlock()
				c.send('550 No such file or directory')
				return true
			}
			s.mu.unlock()
			if !s.cfg.mlsd {
				c.send('500 MLST not understood')
				return true
			}
			c.send('250-Listing ${p}')
			c.send(' ${ftpt_facts(n)} ${p}')
			c.send('250 End')
		}
		'MLSD', 'LIST' {
			if verb == 'MLSD' && !s.cfg.mlsd {
				c.send('500 MLSD not understood')
				return true
			}
			p := ftpt_abs(if arg == '' { '/' } else { arg })
			s.mu.lock()
			d := s.nodes[p] or {
				s.mu.unlock()
				c.send('550 No such directory')
				return true
			}
			if d.kind != 'dir' {
				s.mu.unlock()
				c.send('550 Not a directory')
				return true
			}
			mut out := []string{}
			if verb == 'LIST' && s.cfg.list_shape != 'garbage' {
				out << 'total ${c.children(p).len}'
			}
			for k in c.children(p) {
				n := s.nodes[k] or { continue }
				if verb == 'MLSD' {
					out << '${ftpt_facts(n)} ${ftpt_base(k)}'
				} else {
					out << ftpt_list_line(ftpt_base(k), n, s.cfg.list_shape)
				}
			}
			s.mu.unlock()
			mut text := out.join('\r\n')
			if out.len > 0 {
				text += '\r\n'
			}
			c.send_data(text.bytes())
		}
		'SIZE', 'MDTM' {
			p := ftpt_abs(arg)
			s.mu.lock()
			n := s.nodes[p] or {
				s.mu.unlock()
				c.send(if verb == 'SIZE' { '550 Could not get file size.' } else { '550 Could not get file modification time.' })
				return true
			}
			s.mu.unlock()
			if n.kind != 'file' {
				c.send(if verb == 'SIZE' { '550 Could not get file size.' } else { '550 Could not get file modification time.' })
			} else if verb == 'SIZE' {
				c.send('213 ${n.data.len}')
			} else {
				c.send('213 ${ftpt_modify(n.mtime)}')
			}
		}
		'CWD' {
			p := ftpt_abs(arg)
			s.mu.lock()
			n := s.nodes[p] or { FtpTestNode{
				kind: ''
			} }
			s.mu.unlock()
			if n.kind == 'dir' {
				c.send('250 Directory successfully changed.')
			} else {
				c.send('550 Failed to change directory.')
			}
		}
		'APPE' {
			p := ftpt_abs(arg)
			s.mu.lock()
			parent := s.nodes[ftpt_parent(p)] or { FtpTestNode{} }
			s.mu.unlock()
			if parent.kind != 'dir' {
				c.send('553 Could not create file.')
				return true
			}
			got := c.recv_data() or { return true }
			s.mu.lock()
			mut data := (s.nodes[p] or { FtpTestNode{} }).data.clone()
			data << got
			s.nodes[p] = FtpTestNode{
				kind:  'file'
				data:  data
				mtime: time.now().unix()
			}
			s.mu.unlock()
			c.send('226 Transfer complete')
		}
		'RETR' {
			p := ftpt_abs(arg)
			if p in s.cfg.unreadable {
				c.send('550 Failed to open file.')
				return true
			}
			if p in s.cfg.busy {
				c.send('450 File busy')
				return true
			}
			s.mu.lock()
			n := s.nodes[p] or {
				s.mu.unlock()
				c.send('550 File unavailable')
				return true
			}
			s.mu.unlock()
			if n.kind != 'file' {
				c.send('550 Not a plain file')
				return true
			}
			off := if c.rest > 0 && c.rest <= n.data.len { int(c.rest) } else { 0 }
			c.rest = 0
			c.send_data(n.data[off..])
		}
		'STOR' {
			p := ftpt_abs(arg)
			s.mu.lock()
			parent := s.nodes[ftpt_parent(p)] or { FtpTestNode{} }
			s.mu.unlock()
			if parent.kind != 'dir' {
				c.send('550 No such directory')
				return true
			}
			got := c.recv_data() or { return true }
			s.mu.lock()
			mut old := s.nodes[p] or { FtpTestNode{} }
			off := if c.rest > 0 && c.rest <= old.data.len { int(c.rest) } else { 0 }
			mut data := old.data[..off].clone()
			data << got
			s.nodes[p] = FtpTestNode{
				kind:  'file'
				data:  data
				mtime: time.now().unix()
			}
			s.mu.unlock()
			c.rest = 0
			c.send('226 Transfer complete')
		}
		'RNFR' {
			p := ftpt_abs(arg)
			if c.srv.has(p) {
				c.rnfr = p
				c.send('350 Ready for RNTO')
			} else {
				c.send('550 No such file or directory')
			}
		}
		'RNTO' {
			to := ftpt_abs(arg)
			from := c.rnfr
			c.rnfr = ''
			s.mu.lock()
			if from == '' || from !in s.nodes {
				s.mu.unlock()
				c.send('503 RNFR first')
				return true
			}
			if to in s.nodes || ftpt_parent(to) !in s.nodes {
				s.mu.unlock()
				c.send('550 Rename failed')
				return true
			}
			mut moved := map[string]FtpTestNode{}
			for k, v in s.nodes {
				if k == from || k.starts_with(from + '/') {
					moved[to + k[from.len..]] = v
				}
			}
			for k, _ in s.nodes.clone() {
				if k == from || k.starts_with(from + '/') {
					s.nodes.delete(k)
				}
			}
			for k, v in moved {
				s.nodes[k] = v
			}
			s.mu.unlock()
			c.send('250 Rename successful')
		}
		'DELE' {
			p := ftpt_abs(arg)
			s.mu.lock()
			n := s.nodes[p] or { FtpTestNode{
				kind: ''
			} }
			if n.kind != 'file' && n.kind != 'link' {
				s.mu.unlock()
				c.send('550 Delete operation failed')
				return true
			}
			s.nodes.delete(p)
			s.mu.unlock()
			c.send('250 Delete operation successful')
		}
		'RMD' {
			p := ftpt_abs(arg)
			s.mu.lock()
			n := s.nodes[p] or { FtpTestNode{
				kind: ''
			} }
			if n.kind != 'dir' || c.children(p).len > 0 {
				s.mu.unlock()
				c.send('550 Remove directory operation failed')
				return true
			}
			s.nodes.delete(p)
			s.mu.unlock()
			c.send('250 Remove directory operation successful')
		}
		'MKD' {
			p := ftpt_abs(arg)
			s.mu.lock()
			parent := s.nodes[ftpt_parent(p)] or { FtpTestNode{} }
			if p in s.nodes || parent.kind != 'dir' {
				s.mu.unlock()
				c.send('550 Create directory operation failed')
				return true
			}
			s.nodes[p] = FtpTestNode{
				kind:  'dir'
				mtime: time.now().unix()
			}
			s.mu.unlock()
			c.send('257 "${p}" created')
		}
		else {
			c.send('502 Command not implemented')
		}
	}
	return true
}

// ── the CX face: `ftp:test-server`, `-stop`, `-file` ──────────────────

fn ftpt_bool(n cx.Node, name string, dflt bool) bool {
	v := el_attr_str(*n.element(), name)
	if v == '' {
		return dflt
	}
	return v == 'true'
}

fn ftpt_i64(n cx.Node, name string, dflt i64) i64 {
	v := el_attr_str(*n.element(), name)
	if v == '' {
		return dflt
	}
	return v.i64()
}

// ftp-test-server ([ftp-test-server tls= cert= key= anonymous= pasv-host=
// epsv= mlsd= list-shape= auth-tls= prot-p= rest= stall-after= cut-after=
// require-reuse= control-session=
// [user name= password=]* [file path= data= mtime=]* [dir path=]*
// [link path= target=]* [busy path=]*]) — boot, and answer
// [ftp-test-server id= host='127.0.0.1' port=].
fn ftp_test_server_builtin(args []cx.Node) cx.Node {
	if args.len < 1 || !args[0].is_element() {
		return mk_err(ftp_code_protocol, 'E_FTP_PROTOCOL: test-server expects a [ftp-test-server] spec')
	}
	spec := args[0]
	el := spec.element()
	mut cfg := FtpTestConfig{
		tls:         ftp_sym(spec, 'tls')
		cert_pem:    el_attr_str(*el, 'cert')
		key_pem:     el_attr_str(*el, 'key')
		anonymous:   ftpt_bool(spec, 'anonymous', false)
		pasv_host:   el_attr_str(*el, 'pasv-host')
		epsv:        ftpt_bool(spec, 'epsv', true)
		mlsd:        ftpt_bool(spec, 'mlsd', true)
		list_shape:  if el_attr_str(*el, 'list-shape') == '' { 'unix' } else { ftp_sym(spec, 'list-shape') }
		auth_tls:    ftpt_bool(spec, 'auth-tls', true)
		prot_p:      ftpt_bool(spec, 'prot-p', true)
		rest:        ftpt_bool(spec, 'rest', true)
		stall_after: ftpt_i64(spec, 'stall-after', -1)
		cut_after:   ftpt_i64(spec, 'cut-after', -1)
	}
	cfg.require_reuse = ftpt_bool(spec, 'require-reuse', false)
	cfg.control_session = ftpt_bool(spec, 'control-session', true)
	if cfg.tls == '' {
		cfg.tls = 'explicit'
	}
	mut nodes := map[string]FtpTestNode{}
	for it in el.items {
		if !it.is_element() {
			continue
		}
		c := it.element()
		p := el_attr_str(*c, 'path')
		match c.name {
			'user' {
				cfg.users[el_attr_str(*c, 'name')] = el_attr_str(*c, 'password')
			}
			'file' {
				nodes[p] = FtpTestNode{
					kind:  'file'
					data:  el_attr_str(*c, 'data').bytes()
					mtime: ftpt_i64(it, 'mtime', 1789376400)
				}
			}
			'dir' {
				nodes[p] = FtpTestNode{
					kind:  'dir'
					mtime: ftpt_i64(it, 'mtime', 1788220800)
				}
			}
			'link' {
				nodes[p] = FtpTestNode{
					kind:   'link'
					target: el_attr_str(*c, 'target')
					mtime:  ftpt_i64(it, 'mtime', 1789376400)
				}
			}
			'busy' {
				cfg.busy << p
			}
			else {}
		}
	}
	srv := ftp_test_server_start(cfg, nodes) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the test server did not start: ${err.msg()}')
	}
	return ftp_el('ftp-test-server', [ftp_a_int('id', srv.id), ftp_a('host', '127.0.0.1'),
		ftp_a_int('port', srv.port)], [])
}

fn ftp_test_server_stop_builtin(args []cx.Node) cx.Node {
	if args.len > 0 {
		ftp_test_server_stop(int(ftp_attr_int(args[0], 'id', 0)))
	}
	return cx.mk_null()
}

fn ftp_test_server_file_builtin(args []cx.Node) cx.Node {
	if args.len < 2 {
		return cx.mk_null()
	}
	mut srv := g_ftpt_servers[int(ftp_attr_int(args[0], 'id', 0))] or { return cx.mk_null() }
	b := srv.file(ftp_scalar_str(args[1])) or { return cx.mk_null() }
	return code.bytes_node(b)
}
