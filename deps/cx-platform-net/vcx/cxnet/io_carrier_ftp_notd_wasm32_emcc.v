@[has_globals]
module cxnet

import code { IoAddr, IoBinding, IoCond, IoEntry, IoFail, NetTlsClientOpts, io_register_carrier, net_dial_tcp_candidates, net_ssrf_check_all, net_tls_connect_config }
import net
import net.mbedtls
import sync
import time
import rand

// io_carrier_ftp_notd_wasm32_emcc.v — io's `ftp://` and `ftps://` carrier
// (DESIGN-2125 §3.1 / §3.4, piece P2;
// https://github.com/cx-home/cx-private/issues/2125).
//
// A thin adapter over the wire cx-platform/ftp already speaks: net §4.5's
// guard on the control dial AND on every data dial (a data connection is a
// dial like any other), the data connection always dialed at the CONTROL
// peer's address (a PASV reply naming a third host is never followed — the
// bounce), net.md §3.6's mbedTLS for ftps (AUTH TLS on the control channel,
// then PBSZ 0 / PROT P so every data channel is protected; a refused AUTH TLS
// is never a cleartext session), binary transfers (TYPE I). What it adds is
// io's meaning of each call (§3.4) and io's one class per situation (§3.5):
//
//   read    RETR (REST for an offset)
//   write   STOR a temp sibling, then RNFR/RNTO onto the target (a target
//           the peer will not rename over is removed first: a reader sees
//           the old file, no file or the new one, never half); must-exist /
//           version= are checked just before the rename (the client checks)
//   append  APPE
//   stat    MLST where FEAT offers it; else SIZE + MDTM, and CWD for a
//           directory (vsftpd has no MLST) → version = m<modify>-s<size>
//   list    MLSD where FEAT offers it; else LIST in the unix shape
//   remove  DELE (RMD for a directory); rename RNFR/RNTO; mkdir MKD
//
// CLASSES (§3.5). FTP's reply codes are coarser than the situations, so a
// few are read in context, the way vsftpd (P5's server) answers:
//   550 on RETR           → permission when the file is there (SIZE / MLST
//                           answer: vsftpd stats where it cannot open),
//                           else not-found
//   550 "Permission denied" on a write verb → read-only (vsftpd's
//                           write_enable=NO account; 532 likewise)
//   553 on a write verb   → permission (the directory refuses this account)
//   550 on MKD            → exists when the target is there
//   450 / 451 / 452       → busy;  530 → auth;  421 / 425 / 426 / a dropped
//                           control or data connection → unreachable;
//   500 / 501 / 502 / 504 → unsupported
// The reply itself rides along as the cause (`FTP:550 Failed to open file.`).

const ftp_io_cause_session = 'CXER6800'
const ftp_io_max_octets = i64(4294967296) // file_surface.md's 4 GiB ceiling

@[heap]
struct FtpIoSess {
mut:
	key        string
	host       string
	port       int
	peer       string
	tls_name   string
	tls_ca     string
	prot       bool
	mlst       bool
	epsv       bool
	timeout_ms int
	conn       &net.TcpConn     = unsafe { nil }
	ssl        &mbedtls.SSLConn = unsafe { nil }
	rbuf       []u8
	mu         &sync.Mutex = sync.new_mutex()
	dead       bool
}

// FtpIoCarrier — stateless itself (IoCarrier's methods take the carrier
// immutable); the live control connections are the module's, one per peer
// and binding.
pub struct FtpIoCarrier {}

__global g_ftp_io_sessions = map[string]&FtpIoSess{}
__global g_ftp_io_mu = &sync.Mutex(unsafe { nil })

fn ftp_io_mu() &sync.Mutex {
	if isnil(g_ftp_io_mu) {
		g_ftp_io_mu = sync.new_mutex()
	}
	return g_ftp_io_mu
}


// ftp_io_carrier_register — io's `ftp://` and `ftps://` are carried by this
// module (DESIGN-2125 §3.1), behind the seam as an IoFnCarrier
// (io_carriers.v); called by io_carriers_install.
pub fn ftp_io_carrier_register() {
	c := new_ftp_io_carrier()
	io_register_carrier('ftp', c)
	io_register_carrier('ftps', c)
}

// new_ftp_io_carrier — the ftp carrier as io's seam takes it (IoFnCarrier,
// io_carriers.v): FtpIoCarrier itself does not implement IoCarrier, so V's method
// table for the interface never names it (cx-private#2125 P10X)
pub fn new_ftp_io_carrier() &IoFnCarrier {
	return &IoFnCarrier{
		stat_fn:   fn (a IoAddr, b IoBinding) !IoEntry {
			return FtpIoCarrier{}.io_stat(a, b)
		}
		read_fn:   fn (a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
			return FtpIoCarrier{}.io_read(a, b, offset, limit)
		}
		write_fn:  fn (a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
			return FtpIoCarrier{}.io_write(a, b, data, cond)
		}
		append_fn: fn (a IoAddr, b IoBinding, data []u8) !IoEntry {
			return FtpIoCarrier{}.io_append(a, b, data)
		}
		remove_fn: fn (a IoAddr, b IoBinding) ! {
			FtpIoCarrier{}.io_remove(a, b)!
		}
		rename_fn: fn (from IoAddr, to IoAddr, b IoBinding) ! {
			FtpIoCarrier{}.io_rename(from, to, b)!
		}
		list_fn:   fn (a IoAddr, b IoBinding) ![]IoEntry {
			return FtpIoCarrier{}.io_list(a, b)
		}
		mkdir_fn:  fn (a IoAddr, b IoBinding) ! {
			FtpIoCarrier{}.io_mkdir(a, b)!
		}
	}
}

struct FtpIoReply {
	code int
	text string
}

fn (r FtpIoReply) cause() string {
	return 'FTP:${r.text.trim_space()}'
}

fn ftp_io_unreachable(why string) IError {
	return io_fail(io_class_unreachable, ftp_io_cause_session, why)
}

// ── the control connection ───────────────────────────────────────────────

fn (mut s FtpIoSess) close_all() {
	s.dead = true
	if !isnil(s.ssl) {
		s.ssl.shutdown() or {}
		s.ssl = unsafe { nil }
	}
	if !isnil(s.conn) {
		s.conn.close() or {}
		s.conn = unsafe { nil }
	}
}

fn (mut s FtpIoSess) raw_write(b []u8) ! {
	if !isnil(s.ssl) {
		s.ssl.write(b)!
		return
	}
	s.conn.write(b)!
}

fn (mut s FtpIoSess) read_line() !string {
	for {
		i := s.rbuf.index(`\n`)
		if i >= 0 {
			line := s.rbuf[..i + 1].bytestr()
			s.rbuf = s.rbuf[i + 1..].clone()
			return line.trim_right('\r\n')
		}
		if s.rbuf.len > 8192 {
			return error('a reply line over 8192 octets')
		}
		mut buf := []u8{len: 4096}
		n := if !isnil(s.ssl) { s.ssl.read(mut buf)! } else { s.conn.read(mut buf)! }
		if n <= 0 {
			return error('closed')
		}
		s.rbuf << buf[..n]
	}
	return error('unreachable')
}

fn (mut s FtpIoSess) reply() !FtpIoReply {
	first := s.read_line() or {
		s.close_all()
		return ftp_io_unreachable('${s.host}:${s.port}: the control connection ended (${err.msg()})')
	}
	if first.len < 3 || !first[..3].is_int() {
		s.close_all()
		return ftp_io_unreachable('${s.host}:${s.port}: not an FTP reply: ${first}')
	}
	rc := first[..3].int()
	mut text := first
	if first.len >= 4 && first[3] == `-` {
		close := first[..3] + ' '
		for n := 0; n < 1000; n++ {
			l := s.read_line() or {
				s.close_all()
				return ftp_io_unreachable('${s.host}:${s.port}: the control connection ended inside a reply')
			}
			text += '\n' + l
			if l.starts_with(close) {
				break
			}
		}
	}
	return FtpIoReply{rc, text}
}

fn (mut s FtpIoSess) cmd(line string) !FtpIoReply {
	if line.contains_any('\r\n\x00') {
		return io_fail(io_class_unsupported, 'CXER6807',
			'a name carrying CR, LF or NUL is a second command and is refused')
	}
	s.raw_write('${line}\r\n'.bytes()) or {
		s.close_all()
		return ftp_io_unreachable('${s.host}:${s.port}: the control connection failed on write (${err.msg()})')
	}
	return s.reply()
}

fn (s &FtpIoSess) tls_config() mbedtls.SSLConnectConfig {
	o := NetTlsClientOpts{
		ca:          s.tls_ca
		server_name: s.tls_name
	}
	return net_tls_connect_config(o, '')
}

// tls_client — the CONTROL channel's handshake, keeping its session for the
// data channels (ftps_control_tls; https://github.com/cx-home/cx-platform-net/issues/30)
fn (s &FtpIoSess) tls_client(mut tcp net.TcpConn) !&mbedtls.SSLConn {
	mut ssl := ftps_control_tls(s.tls_config(), s.tls_name, mut tcp)!
	ssl.set_read_timeout(s.timeout_ms * time.millisecond)
	return ssl
}

fn (c &FtpIoCarrier) session(a IoAddr, b IoBinding) !&FtpIoSess {
	secure := a.scheme == 'ftps'
	implicit := secure && a.port == 990
	port := if a.port > 0 {
		a.port
	} else if implicit {
		990
	} else {
		21
	}
	key := '${a.scheme}|${a.host}|${port}|${b.user}|${b.auth}|${b.prefix}'
	mut mu := ftp_io_mu()
	mu.lock()
	if s := g_ftp_io_sessions[key] {
		if !s.dead {
			mu.unlock()
			return s
		}
		g_ftp_io_sessions.delete(key)
	}
	mu.unlock()
	// no credential bound = the anonymous login; a bound credential that
	// reads as nothing is refused, never sent as an empty password
	mut credential := ''
	if code.io_binding_has(b, 'auth') {
		credential = code.io_binding_value(b, 'auth') or {
			return io_fail(io_class_unbound, 'CXER6309',
				'${a.scheme}://${a.host}:${port}: the bound credential reads as nothing')
		}
	}
	timeout_ms := io_binding_timeout_ms(b)
	cands, derr := net_ssrf_check_all(a.host, port)
	if _ := derr {
		return io_fail(io_class_permission, 'CXER0271',
			'${a.scheme}://${a.host}:${port}: the net grant refuses this host')
	}
	mut conn, pinned := net_dial_tcp_candidates(cands, port) or {
		return ftp_io_unreachable('${a.scheme}://${a.host}:${port}: ${err.msg()}')
	}
	conn.set_read_timeout(timeout_ms * time.millisecond)
	conn.set_write_timeout(timeout_ms * time.millisecond)
	mut s := &FtpIoSess{
		key:        key
		host:       a.host
		port:       port
		peer:       pinned
		tls_name:   if io_binding_row(b, 'server-name') != '' {
			io_binding_row(b, 'server-name')
		} else {
			a.host
		}
		tls_ca:     io_binding_row(b, 'ca')
		timeout_ms: timeout_ms
		conn:       conn
	}
	if implicit {
		s.ssl = s.tls_client(mut conn) or {
			s.close_all()
			return io_fail(io_class_auth, 'CXER4510',
				'${a.host}:${port}: the TLS handshake failed: ${err.msg()}')
		}
	}
	hello := s.reply()!
	if hello.code != 220 {
		s.close_all()
		return ftp_io_unreachable('${a.host}:${port} greeted with ${hello.text}')
	}
	if secure && !implicit {
		r := s.cmd('AUTH TLS')!
		if r.code != 234 {
			s.close_all()
			return io_fail(io_class_unsupported, r.cause(),
				'${a.host}:${port} refused AUTH TLS — an ftps address is never a cleartext session')
		}
		if s.rbuf.len > 0 {
			s.close_all()
			return io_fail(io_class_auth, 'CXER6801',
				'${a.host}:${port}: octets arrived before the TLS handshake — refused')
		}
		s.ssl = s.tls_client(mut conn) or {
			s.close_all()
			return io_fail(io_class_auth, 'CXER4510',
				'${a.host}:${port}: the TLS handshake failed: ${err.msg()}')
		}
	}
	user := if b.auth == '' { 'anonymous' } else { b.user }
	pass := if b.auth == '' { 'anonymous@' } else { credential }
	mut r := s.cmd('USER ${user}')!
	if r.code == 331 {
		r = s.cmd('PASS ${pass}')!
	}
	if r.code != 230 {
		s.close_all()
		return io_fail(io_class_auth, r.cause(),
			'${a.host}:${port} refused the bound credential for ${user}')
	}
	if secure {
		s.cmd('PBSZ 0')!
		p := s.cmd('PROT P')!
		if p.code != 200 {
			s.close_all()
			return io_fail(io_class_unsupported, p.cause(),
				'${a.host}:${port} refused PROT P — an ftps data channel is protected or it carries nothing')
		}
		s.prot = true
	}
	s.cmd('TYPE I')!
	feat := s.cmd('FEAT')!
	if feat.code == 211 {
		for l in feat.text.split('\n') {
			f := l.trim_space().to_upper()
			if f.starts_with('MLST') {
				s.mlst = true
			}
			if f.starts_with('EPSV') {
				s.epsv = true
			}
		}
	}
	mu.lock()
	g_ftp_io_sessions[key] = s
	mu.unlock()
	return s
}

// ── the data connection ──────────────────────────────────────────────────

struct FtpIoData {
mut:
	conn &net.TcpConn     = unsafe { nil }
	ssl  &mbedtls.SSLConn = unsafe { nil }
}

fn (mut d FtpIoData) close(notify bool) {
	if !isnil(d.ssl) {
		if notify {
			d.ssl.close_notify()
		}
		d.ssl.shutdown() or {}
	}
	if !isnil(d.conn) {
		d.conn.close() or {}
	}
}

// open_data — EPSV (else PASV), and the dial at the CONTROL peer's address
// on the port the reply names; the guard runs for this dial too.
fn (mut s FtpIoSess) open_data() !FtpIoData {
	mut port := 0
	if s.epsv {
		r := s.cmd('EPSV')!
		if r.code == 229 {
			i := r.text.index('(|||') or { -1 }
			if i >= 0 {
				port = r.text[i + 4..].all_before('|').int()
			}
		}
	}
	if port == 0 {
		r := s.cmd('PASV')!
		if r.code != 227 {
			return io_fail(io_class_unreachable, r.cause(),
				'${s.host}:${s.port} opened no passive data connection')
		}
		nums := r.text.all_after('(').all_before(')').split(',')
		if nums.len != 6 {
			return io_fail(io_class_unreachable, r.cause(),
				'${s.host}:${s.port}: a 227 this client does not read')
		}
		port = nums[4].int() * 256 + nums[5].int()
	}
	cands, derr := net_ssrf_check_all(s.peer, port)
	if _ := derr {
		return io_fail(io_class_permission, 'CXER0271',
			'${s.peer}:${port}: the net grant refuses the data connection')
	}
	mut conn, _ := net_dial_tcp_candidates(cands, port) or {
		return ftp_io_unreachable('${s.peer}:${port}: the data connection cannot be established: ${err.msg()}')
	}
	conn.set_read_timeout(s.timeout_ms * time.millisecond)
	conn.set_write_timeout(s.timeout_ms * time.millisecond)
	return FtpIoData{
		conn: conn
	}
}

fn (mut s FtpIoSess) secure_data(mut d FtpIoData) ! {
	if !s.prot {
		return
	}
	mut tcp := d.conn
	d.ssl = ftps_data_tls(s.ssl, s.tls_config(), s.tls_name, mut tcp) or {
		d.close(false)
		return io_fail(io_class_unreachable, 'CXER6801',
			'the data channel did not complete its TLS handshake: ${err.msg()}')
	}
	d.ssl.set_read_timeout(s.timeout_ms * time.millisecond)
}

// download — `line` (RETR / LIST / MLSD) over a fresh data connection;
// answers the octets, or the refusing reply as an FtpIoReply error value.
fn (mut s FtpIoSess) download(line string) !([]u8, FtpIoReply) {
	mut d := s.open_data()!
	r := s.cmd(line) or {
		d.close(false)
		return err
	}
	if r.code >= 200 {
		d.close(false)
		return []u8{}, r
	}
	s.secure_data(mut d)!
	mut out := []u8{}
	mut buf := []u8{len: 32768}
	for {
		n := if !isnil(d.ssl) { d.ssl.read(mut buf) or { break } } else { d.conn.read(mut buf) or {
				break
			} }
		if n <= 0 {
			break
		}
		out << buf[..n]
		if i64(out.len) > ftp_io_max_octets {
			d.close(false)
			return io_fail(io_class_bound, '', 'over the 4 GiB whole-file bound')
		}
	}
	d.close(false)
	done := s.reply()!
	return out, done
}

fn (mut s FtpIoSess) upload(line string, data []u8) !FtpIoReply {
	mut d := s.open_data()!
	r := s.cmd(line) or {
		d.close(false)
		return err
	}
	if r.code >= 200 {
		d.close(false)
		return r
	}
	s.secure_data(mut d)!
	mut sent := 0
	for sent < data.len {
		end := if sent + 32768 < data.len { sent + 32768 } else { data.len }
		if !isnil(d.ssl) {
			d.ssl.write(data[sent..end]) or {
				d.close(false)
				s.reply() or {}
				return ftp_io_unreachable('the data connection ended mid-transfer: ${err.msg()}')
			}
		} else {
			d.conn.write(data[sent..end]) or {
				d.close(false)
				s.reply() or {}
				return ftp_io_unreachable('the data connection ended mid-transfer: ${err.msg()}')
			}
		}
		sent = end
	}
	d.close(true)
	return s.reply()!
}

// ── reply → class ─────────────────────────────────────────────────────────

fn ftp_io_reply_fail(r FtpIoReply, p string) IError {
	if r.code == 522 {
		// vsftpd's require_ssl_reuse: the data channel did not resume the
		// control channel's TLS session (ftps_data_tls offers it; a peer
		// that gave none, or refused it, lands here)
		return io_fail(io_class_unreachable, 'CXER6801', ftps_reuse_refusal(p, r.text.trim_space()))
	}
	cls := match r.code {
		421, 425, 426 { io_class_unreachable }
		450, 451, 452 { io_class_busy }
		530 { io_class_auth }
		532 { io_class_read_only }
		500, 501, 502, 504 { io_class_unsupported }
		550 { io_class_not_found }
		553 { io_class_permission }
		else { io_class_unsupported }
	}

	return io_fail(cls, r.cause(), '${p}: ${r.text.trim_space()}')
}

// ftp_io_write_refusal — a write verb's refusal (STOR, APPE, DELE, RNFR,
// RNTO, MKD, RMD): "550 Permission denied." is the read-only account
// (vsftpd's write_enable=NO), 553 the directory refusing this account.
fn ftp_io_write_refusal(r FtpIoReply, p string) IError {
	if r.code == 550 && r.text.to_lower().contains('permission denied') {
		return io_fail(io_class_read_only, r.cause(),
			'${p}: the peer is read-only for this account')
	}
	return ftp_io_reply_fail(r, p)
}

// ── stat / list ──────────────────────────────────────────────────────────

fn ftp_io_modify_unix(m string) i64 {
	if m.len < 14 {
		return 0
	}
	t := time.parse_iso8601('${m[0..4]}-${m[4..6]}-${m[6..8]}T${m[8..10]}:${m[10..12]}:${m[12..14]}Z') or {
		return 0
	}
	return t.unix()
}

fn ftp_io_entry(name string, kind string, size i64, modify string) IoEntry {
	mt := ftp_io_modify_unix(modify)
	return IoEntry{
		name:     name
		kind:     kind
		size:     size
		modified: if mt > 0 { time.unix(mt).as_utc().format_rfc3339() } else { '' }
		version:  'm${modify}-s${size}'
	}
}

// ftp_io_facts — one MLST / MLSD line: `type=file;size=12;modify=…; name`
fn ftp_io_facts(line string) ?IoEntry {
	l := line.trim_left(' ')
	sp := l.index(' ') or { return none }
	facts := l[..sp]
	path := l[sp + 1..]
	mut kind := 'other'
	mut size := i64(0)
	mut modify := ''
	for f in facts.split(';') {
		k := f.all_before('=').to_lower()
		v := f.all_after('=')
		match k {
			'type' {
				t := v.to_lower()
				kind = if t == 'file' {
					'file'
				} else if t == 'dir' || t == 'cdir' || t == 'pdir' {
					if t == 'dir' { 'directory' } else { 'skip' }
				} else if t.contains('slink') {
					'symlink'
				} else {
					'other'
				}
			}
			'size' {
				size = v.i64()
			}
			'modify' {
				modify = v.all_before('.')
			}
			else {}
		}
	}
	if kind == 'skip' {
		return none
	}
	if kind != 'file' {
		size = 0
	}
	return ftp_io_entry(io_base(path), kind, size, modify)
}

const ftp_io_months = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov',
	'dec']

// ftp_io_list_line — one LIST line in the unix shape
// (`-rw-r--r-- 1 ftp ftp 12 Sep 14 08:20 name`); the version a LIST carries
// is its own, so a stat of the member (SIZE + MDTM) is the one to compare.
fn ftp_io_list_line(line string) ?IoEntry {
	f := line.fields()
	if f.len < 9 || f[0].len < 10 {
		return none
	}
	kind := match f[0][0] {
		`d` { 'directory' }
		`l` { 'symlink' }
		`-` { 'file' }
		else { 'other' }
	}

	mut name := f[8..].join(' ')
	if kind == 'symlink' {
		name = name.all_before(' -> ')
	}
	if name == '.' || name == '..' {
		return none
	}
	size := if kind == 'file' { f[4].i64() } else { i64(0) }
	mon := ftp_io_months.index(f[5].to_lower()) + 1
	return ftp_io_entry(name, kind, size, if mon > 0 { '${f[5]}-${f[6]}-${f[7]}' } else { '' })
}

fn (mut s FtpIoSess) stat_entry(p string) !IoEntry {
	if s.mlst {
		r := s.cmd('MLST ${p}')!
		if r.code == 250 {
			lines := r.text.split('\n')
			if lines.len >= 2 {
				if e := ftp_io_facts(lines[1]) {
					return IoEntry{
						...e
						name: io_base(p)
					}
				}
			}
			return io_fail(io_class_unsupported, r.cause(),
				'${p}: an MLST answer this client does not read')
		}
		if r.code != 500 && r.code != 502 {
			return ftp_io_reply_fail(r, p)
		}
	}
	sz := s.cmd('SIZE ${p}')!
	if sz.code == 213 {
		md := s.cmd('MDTM ${p}')!
		modify := if md.code == 213 { md.text[4..].trim_space().all_before('.') } else { '' }
		return ftp_io_entry(io_base(p), 'file', sz.text[4..].trim_space().i64(), modify)
	}
	cw := s.cmd('CWD ${p}')!
	if cw.code == 250 {
		s.cmd('CWD /')!
		return ftp_io_entry(io_base(p), 'directory', 0, '')
	}
	return ftp_io_reply_fail(sz, p)
}

// is_there — the probe a coarse 550 is read with
fn (mut s FtpIoSess) is_there(p string) bool {
	s.stat_entry(p) or { return false }
	return true
}

fn (c &FtpIoCarrier) open(a IoAddr, b IoBinding) !(&FtpIoSess, string) {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	return s, p
}

fn (c &FtpIoCarrier) io_stat(a IoAddr, b IoBinding) !IoEntry {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.stat_entry(p)
}

fn (c &FtpIoCarrier) io_read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if offset > 0 {
		r := s.cmd('REST ${offset}')!
		if r.code != 350 {
			return ftp_io_reply_fail(r, p)
		}
	}
	data, r := s.download('RETR ${p}')!
	if r.code != 226 && r.code != 250 {
		if r.code == 550 && s.is_there(p) {
			return io_fail(io_class_permission, r.cause(),
				'${p}: the peer will not open it for this account')
		}
		return ftp_io_reply_fail(r, p)
	}
	if limit >= 0 && i64(data.len) > limit {
		return data[..int(limit)]
	}
	return data
}

fn (mut s FtpIoSess) check_cond(p string, cond IoCond) ! {
	if cond.kind == 'any' {
		return
	}
	cur := s.stat_entry(p) or {
		if err is IoFail && err.class == io_class_not_found && cond.kind == 'must-not-exist' {
			return
		}
		return err
	}
	if cond.kind == 'must-not-exist' {
		return io_fail(io_class_exists, '', '${p} exists')
	}
	if cond.kind == 'version' && cur.version != cond.version {
		return io_fail(io_class_changed, '',
			'${p} changed since version ${cond.version} (now ${cur.version})')
	}
}

fn (mut s FtpIoSess) rnfr_rnto(from string, to string) !FtpIoReply {
	r := s.cmd('RNFR ${from}')!
	if r.code != 350 {
		return r
	}
	return s.cmd('RNTO ${to}')!
}

// replace — RNFR/RNTO; a FILE target the peer will not rename over is
// removed, then the rename runs again (rename(2)'s meaning on a local path)
fn (mut s FtpIoSess) replace(from string, to string) ! {
	r := s.rnfr_rnto(from, to)!
	if r.code == 250 {
		return
	}
	if r.code == 550 || r.code == 553 {
		if cur := s.stat_entry(to) {
			if cur.kind == 'directory' {
				return io_fail(io_class_exists, r.cause(), '${to} is a directory')
			}
			d := s.cmd('DELE ${to}')!
			if d.code != 250 {
				return ftp_io_write_refusal(d, to)
			}
			r2 := s.rnfr_rnto(from, to)!
			if r2.code == 250 {
				return
			}
			return ftp_io_write_refusal(r2, to)
		}
	}
	return ftp_io_write_refusal(r, to)
}

fn (c &FtpIoCarrier) io_write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.check_cond(p, cond)!
	tmp := io_parent(p).trim_right('/') + '/.' + io_base(p) + '.cx-tmp-' + rand.hex(12)
	r := s.upload('STOR ${tmp}', data)!
	if r.code != 226 && r.code != 250 {
		return ftp_io_write_refusal(r, p)
	}
	s.check_cond(p, cond) or {
		s.cmd('DELE ${tmp}') or {}
		return err
	}
	if cond.kind == 'must-not-exist' {
		rr := s.rnfr_rnto(tmp, p)!
		if rr.code != 250 {
			s.cmd('DELE ${tmp}') or {}
			if s.is_there(p) {
				return io_fail(io_class_exists, rr.cause(), '${p} exists')
			}
			return ftp_io_write_refusal(rr, p)
		}
	} else {
		s.replace(tmp, p) or {
			s.cmd('DELE ${tmp}') or {}
			return err
		}
	}
	return s.stat_entry(p)
}

fn (c &FtpIoCarrier) io_append(a IoAddr, b IoBinding, data []u8) !IoEntry {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	r := s.upload('APPE ${p}', data)!
	if r.code != 226 && r.code != 250 {
		return ftp_io_write_refusal(r, p)
	}
	return s.stat_entry(p)
}

fn (c &FtpIoCarrier) io_remove(a IoAddr, b IoBinding) ! {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	cur := s.stat_entry(p)!
	if cur.kind == 'directory' {
		r := s.cmd('RMD ${p}')!
		if r.code != 250 {
			if r.code == 550 && s.has_members(p) {
				return io_fail(io_class_not_empty, r.cause(), '${p}: directory not empty')
			}
			return ftp_io_write_refusal(r, p)
		}
		return
	}
	r := s.cmd('DELE ${p}')!
	if r.code != 250 {
		return ftp_io_write_refusal(r, p)
	}
}

fn (mut s FtpIoSess) has_members(p string) bool {
	es := s.list_entries(p) or { return false }
	return es.len > 0
}

fn (mut s FtpIoSess) list_entries(p string) ![]IoEntry {
	data, r := s.download(if s.mlst { 'MLSD ${p}' } else { 'LIST ${p}' })!
	if r.code != 226 && r.code != 250 {
		return ftp_io_reply_fail(r, p)
	}
	mut out := []IoEntry{}
	for line in data.bytestr().split_into_lines() {
		if line.trim_space() == '' || line.starts_with('total ') {
			continue
		}
		e := if s.mlst { ftp_io_facts(line) } else { ftp_io_list_line(line) }
		if v := e {
			out << v
		}
	}
	return out
}

fn (c &FtpIoCarrier) io_rename(from IoAddr, to IoAddr, b IoBinding) ! {
	if from.host != to.host || from.port != to.port || from.scheme != to.scheme {
		return io_fail(io_class_unsupported, '',
			'a rename between two peers is a copy, not a rename')
	}
	mut s, pf := c.open(from, b)!
	pt := io_carrier_path(to, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.stat_entry(pf)!
	s.replace(pf, pt)!
}

fn (c &FtpIoCarrier) io_list(a IoAddr, b IoBinding) ![]IoEntry {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.list_entries(p)
}

fn (c &FtpIoCarrier) io_mkdir(a IoAddr, b IoBinding) ! {
	mut s, p := c.open(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	r := s.cmd('MKD ${p}')!
	if r.code != 257 {
		if r.code == 550 && s.is_there(p) {
			return io_fail(io_class_exists, r.cause(), '${p} exists')
		}
		return ftp_io_write_refusal(r, p)
	}
}
