@[has_globals]
module cxnet

import code { IoAddr, IoBinding, IoCond, IoEntry, IoFail, io_register_carrier, net_dial_tcp_candidates, net_ssrf_check_all }
import net
import net.ssh2
import sync
import time
import rand

// io_carrier_sftp_notd_wasm32_emcc.v — io's `sftp://` carrier (DESIGN-2125
// §3.1 / §3.4, piece P2; https://github.com/cx-home/cx-private/issues/2125).
//
// A thin adapter over the transport cx-platform/sftp already runs (the fork's
// `net.ssh2`, libssh2 over mbedTLS): the same dial (net §4.5's guard, the
// candidate the guard admits), the same rule that the host key is verified
// against the binding's known-hosts row BEFORE any credential is sent, and
// never trust-on-first-use (no row → E_IO_UNBOUND, no session). What it adds
// is io's meaning of each call (§3.4) and io's one class per situation
// (§3.5), with the peer's own status riding along as the cause.
//
//   read    OPEN(READ) + READ from offset              → the octets
//   write   OPEN(WRITE|CREAT|EXCL) a temp sibling, WRITE, CLOSE, RENAME onto
//           the target (SFTP v3's RENAME never replaces, so an existing
//           target is removed first: a reader sees the old file, no file, or
//           the new one — never half of one); must-exist / version= are
//           checked against LSTAT just before the rename (§3.4: on sftp the
//           client checks, the peer does not)
//   append  OPEN(WRITE|CREAT), WRITE at offset = size
//   stat    LSTAT → version = m<mtime>-s<size>
//   remove  REMOVE (RMDIR for a directory); rename RENAME (replacing a file
//           target, as rename(2) does locally); list READDIR; mkdir MKDIR
//
// CLASSES (§3.5). NO_SUCH_FILE → not-found; PERMISSION_DENIED → permission;
// FILE_ALREADY_EXISTS → exists; WRITE_PROTECT → read-only; DIR_NOT_EMPTY →
// not-empty; OP_UNSUPPORTED → unsupported; a lost session or a failed dial →
// unreachable. SSH_FX_FAILURE says nothing on its own (OpenSSH answers it for
// EROFS, EEXIST and ENOTEMPTY alike, having no row for them), so the carrier
// reads it in context: a create of a fresh name in an existing directory →
// read-only (the read-only mount); a mkdir whose target exists → exists; an
// RMDIR of a directory with members → not-empty.

const sftp_io_cause_session = 'CXER6700'
const sftp_io_cause_auth = 'CXER6703'
const sftp_io_max_octets = i64(4294967296) // file_surface.md's 4 GiB ceiling

@[heap]
struct SftpIoSess {
mut:
	key  string
	sess &ssh2.Session = unsafe { nil }
	conn &net.TcpConn  = unsafe { nil }
	mu   &sync.Mutex   = sync.new_mutex()
	dead bool
}

// SftpIoCarrier — stateless itself (IoCarrier's methods take the carrier
// immutable); the live sessions are the module's, one per peer and binding.
pub struct SftpIoCarrier {}

__global g_sftp_io_sessions = map[string]&SftpIoSess{}
__global g_sftp_io_mu = &sync.Mutex(unsafe { nil })

fn sftp_io_mu() &sync.Mutex {
	if isnil(g_sftp_io_mu) {
		g_sftp_io_mu = sync.new_mutex()
	}
	return g_sftp_io_mu
}


// sftp_io_carrier_register — io's `sftp://` is carried by this module
// (DESIGN-2125 §3.1), behind the seam as an IoFnCarrier (io_carriers.v);
// called by io_carriers_install.
pub fn sftp_io_carrier_register() {
	io_register_carrier('sftp', new_sftp_io_carrier())
}

// new_sftp_io_carrier — the sftp carrier as io's seam takes it (IoFnCarrier,
// io_carriers.v): SftpIoCarrier itself does not implement IoCarrier, so V's method
// table for the interface never names it (cx-private#2125 P10X)
pub fn new_sftp_io_carrier() &IoFnCarrier {
	return &IoFnCarrier{
		stat_fn:   fn (a IoAddr, b IoBinding) !IoEntry {
			return SftpIoCarrier{}.io_stat(a, b)
		}
		read_fn:   fn (a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
			return SftpIoCarrier{}.io_read(a, b, offset, limit)
		}
		write_fn:  fn (a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
			return SftpIoCarrier{}.io_write(a, b, data, cond)
		}
		append_fn: fn (a IoAddr, b IoBinding, data []u8) !IoEntry {
			return SftpIoCarrier{}.io_append(a, b, data)
		}
		remove_fn: fn (a IoAddr, b IoBinding) ! {
			SftpIoCarrier{}.io_remove(a, b)!
		}
		rename_fn: fn (from IoAddr, to IoAddr, b IoBinding) ! {
			SftpIoCarrier{}.io_rename(from, to, b)!
		}
		list_fn:   fn (a IoAddr, b IoBinding) ![]IoEntry {
			return SftpIoCarrier{}.io_list(a, b)
		}
		mkdir_fn:  fn (a IoAddr, b IoBinding) ! {
			SftpIoCarrier{}.io_mkdir(a, b)!
		}
	}
}

fn sftp_io_port(a IoAddr) int {
	return if a.port > 0 { a.port } else { 22 }
}

fn sftp_io_status(e IError) (u32, bool) {
	if e is ssh2.Ssh2Error {
		if e.code == ssh2.error_sftp_protocol {
			return e.status, true
		}
	}
	return 0, false
}

// sftp_io_class — the peer's answer as §3.5's class (FAILURE is read by the
// caller in context; here it stays `failure`).
fn sftp_io_fail(e IError, path string) IError {
	st, is_status := sftp_io_status(e)
	if !is_status {
		return io_fail(io_class_unreachable, sftp_io_cause_session,
			'the session was lost: ${e.msg()}')
	}
	cause := 'SSH_FX:${st}'
	return match st {
		2 { io_fail(io_class_not_found, cause, '${path}: no such file') }
		3 { io_fail(io_class_permission, cause, '${path}: permission denied') }
		11 { io_fail(io_class_exists, cause, '${path}: already exists') }
		12 { io_fail(io_class_read_only, cause, '${path}: the peer is write-protected') }
		18 { io_fail(io_class_not_empty, cause, '${path}: directory not empty') }
		8 { io_fail(io_class_unsupported, cause, '${path}: the peer does not carry this operation') }
		6, 7 { io_fail(io_class_unreachable, cause, '${path}: the connection was lost') }
		else { io_fail('failure', cause, '${path}: the peer answered failure (${e.msg()})') }
	}
}

fn sftp_io_is_failure(e IError) bool {
	if e is IoFail {
		return e.class == 'failure'
	}
	return false
}

fn (c &SftpIoCarrier) session(a IoAddr, b IoBinding) !&SftpIoSess {
	port := sftp_io_port(a)
	key := '${a.host}|${port}|${b.user}|${b.auth}|${b.known_hosts}|${b.prefix}'
	mut mu := sftp_io_mu()
	mu.lock()
	if s := g_sftp_io_sessions[key] {
		if !s.dead {
			mu.unlock()
			return s
		}
		g_sftp_io_sessions.delete(key)
	}
	mu.unlock()
	// §3.3: no known-hosts row for this host and port, no session — never
	// trust-on-first-use; and no credential bound, no session either
	mut rows := []IoHostKey{}
	for r in io_binding_known_hosts(b) {
		if r.host == a.host && (r.port == 0 || r.port == port) {
			rows << r
		}
	}
	if rows.len == 0 {
		return io_fail(io_class_unbound, 'CXER6309',
			'sftp://${a.host}:${port}: no known-hosts row is bound for this host — the session is refused before a socket is opened')
	}
	credential := code.io_binding_value(b, 'auth') or {
		return io_fail(io_class_unbound, 'CXER6309',
			'sftp://${a.host}:${port}: the binding holds no credential — a session with no credential is refused at open')
	}
	cands, derr := net_ssrf_check_all(a.host, port)
	if _ := derr {
		return io_fail(io_class_permission, 'CXER0271',
			'sftp://${a.host}:${port}: the net grant refuses this host')
	}
	mut conn, _ := net_dial_tcp_candidates(cands, port) or {
		return io_fail(io_class_unreachable, sftp_io_cause_session,
			'sftp://${a.host}:${port}: ${err.msg()}')
	}
	mut sess := ssh2.new_session(io_binding_timeout_ms(b)) or {
		conn.close() or {}
		return io_fail(io_class_unreachable, sftp_io_cause_session, err.msg())
	}
	algs := rows.map(it.algorithm).filter(it != '')
	if algs.len > 0 {
		sess.prefer(ssh2.method_hostkey, algs.join(',')) or {}
	}
	sess.handshake(conn.sock.handle) or {
		sess.close()
		conn.close() or {}
		return io_fail(io_class_unreachable, sftp_io_cause_session,
			'sftp://${a.host}:${port}: the key exchange failed: ${err.msg()}')
	}
	alg, _ := sess.host_key() or {
		sess.close()
		conn.close() or {}
		return io_fail(io_class_unreachable, sftp_io_cause_session, 'no host key was negotiated')
	}
	digest := sess.host_key_sha256() or {
		sess.close()
		conn.close() or {}
		return io_fail(io_class_unreachable, sftp_io_cause_session, 'no host key digest')
	}
	fp := 'sha2-256:' + digest.hex()
	mut bound := false
	for r in rows {
		if io_host_key_fingerprint_matches(r.fingerprint, digest)
			&& (r.algorithm == '' || r.algorithm == alg) {
			bound = true
		}
	}
	if !bound {
		sess.close()
		conn.close() or {}
		return io_fail(io_class_unbound, 'CXER6702',
			'sftp://${a.host}:${port} presented ${alg} ${fp}, not the bound key — no credential was sent')
	}
	// the credential's kind is read from its value: a PEM private key is
	// public-key authentication, anything else a password
	match credential.starts_with('-----BEGIN') {
		true {
			passphrase := code.io_binding_value(b, 'passphrase') or { '' }
			sess.auth_public_key(b.user, credential, passphrase) or {
				sess.close()
				conn.close() or {}
				return io_fail(io_class_auth, sftp_io_cause_auth,
					'sftp://${a.host}:${port} refused the bound key for ${b.user}')
			}
		}
		false {
			sess.auth_password(b.user, credential) or {
				sess.close()
				conn.close() or {}
				return io_fail(io_class_auth, sftp_io_cause_auth,
					'sftp://${a.host}:${port} refused the bound credential for ${b.user}')
			}
		}
	}

	sess.sftp_start() or {
		sess.close()
		conn.close() or {}
		return io_fail(io_class_unreachable, sftp_io_cause_session,
			'the peer did not start the sftp subsystem: ${err.msg()}')
	}
	s := &SftpIoSess{
		key:  key
		sess: sess
		conn: conn
	}
	mu.lock()
	g_sftp_io_sessions[key] = s
	mu.unlock()
	return s
}

// lost — a transport failure ends the session; the next call dials afresh
fn (mut s SftpIoSess) lost(e IError) IError {
	_, is_status := sftp_io_status(e)
	if !is_status {
		s.dead = true
		s.sess.close()
		s.conn.close() or {}
	}
	return e
}

fn sftp_io_kind(at ssh2.Attrs) string {
	if at.is_dir() {
		return 'directory'
	}
	if at.is_link() {
		return 'symlink'
	}
	if at.is_regular() {
		return 'file'
	}
	return 'other'
}

fn sftp_io_entry(name string, at ssh2.Attrs) IoEntry {
	size := if at.has_size && !at.is_dir() { i64(at.size) } else { i64(0) }
	mtime := if at.has_mtime { i64(at.mtime) } else { i64(0) }
	return IoEntry{
		name:     name
		kind:     sftp_io_kind(at)
		size:     size
		modified: if at.has_mtime { time.unix(mtime).as_utc().format_rfc3339() } else { '' }
		version:  'm${mtime}-s${size}'
	}
}

fn (mut s SftpIoSess) lstat_entry(p string) !IoEntry {
	at := s.sess.lstat(p) or { return sftp_io_fail(s.lost(err), p) }
	return sftp_io_entry(io_base(p), at)
}

fn (c &SftpIoCarrier) io_stat(a IoAddr, b IoBinding) !IoEntry {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.lstat_entry(p)
}

fn (c &SftpIoCarrier) io_read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8 {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	mut f := s.sess.open_file(p, ssh2.fxf_read, 0) or { return sftp_io_fail(s.lost(err), p) }
	if offset > 0 {
		f.seek(u64(offset))
	}
	want := if limit < 0 { sftp_io_max_octets + 1 } else { limit }
	mut data := []u8{}
	mut buf := []u8{len: 32768}
	for i64(data.len) < want {
		n := f.read(mut buf) or {
			f.close() or {}
			return sftp_io_fail(s.lost(err), p)
		}
		if n == 0 {
			break
		}
		take := if i64(data.len) + i64(n) > want { int(want - i64(data.len)) } else { n }
		data << buf[..take]
		if i64(data.len) > sftp_io_max_octets {
			f.close() or {}
			return io_fail(io_class_bound, '', '${p}: over the 4 GiB whole-file bound')
		}
	}
	f.close() or {}
	return data
}

// put_new — create `p` (which must not exist) holding `data`
fn (mut s SftpIoSess) put_new(p string, data []u8) ! {
	mut f := s.sess.open_file(p, ssh2.fxf_write | ssh2.fxf_creat | ssh2.fxf_excl, 0o644) or {
		e := sftp_io_fail(s.lost(err), p)
		if sftp_io_is_failure(e) {
			// a create of a fresh name refused with FAILURE in a directory
			// that is there: the read-only mount (OpenSSH's EROFS)
			if _ := s.sess.lstat(io_parent(p)) {
				return io_fail(io_class_read_only, (e as IoFail).cause,
					'${io_parent(p)} is read-only')
			}
			return io_fail(io_class_not_found, (e as IoFail).cause,
				'${io_parent(p)}: no such directory')
		}
		return e
	}
	mut sent := 0
	for sent < data.len {
		end := if sent + 32768 < data.len { sent + 32768 } else { data.len }
		f.write(data[sent..end]) or {
			f.close() or {}
			return sftp_io_fail(s.lost(err), p)
		}
		sent = end
	}
	f.close() or { return sftp_io_fail(s.lost(err), p) }
}

// replace — move `from` onto `to`, replacing a FILE there (SFTP v3's RENAME
// never replaces): the target is removed, then the rename runs again
fn (mut s SftpIoSess) replace(from string, to string) ! {
	s.sess.rename(from, to) or {
		e := sftp_io_fail(s.lost(err), to)
		if e is IoFail && (e.class == io_class_exists || e.class == 'failure') {
			at := s.sess.lstat(to) or { return sftp_io_failure_read(e, to) }
			if at.is_dir() {
				return io_fail(io_class_exists, e.cause, '${to} is a directory')
			}
			s.sess.remove_file(to) or {
				return sftp_io_failure_read(sftp_io_fail(s.lost(err), to), to)
			}
			s.sess.rename(from, to) or {
				return sftp_io_failure_read(sftp_io_fail(s.lost(err), to), to)
			}
			return
		}
		return sftp_io_failure_read(e, to)
	}
}

// sftp_io_failure_read — a FAILURE left over where the context says nothing
// more: a write-class verb the peer refused without a reason (the read-only
// mount's answer on OpenSSH)
fn sftp_io_failure_read(e IError, p string) IError {
	if e is IoFail && e.class == 'failure' {
		return io_fail(io_class_read_only, e.cause,
			'${p}: the peer refused the change (${e.message})')
	}
	return e
}

fn sftp_io_temp(p string) string {
	return io_parent(p).trim_right('/') + '/.' + io_base(p) + '.cx-tmp-' + rand.hex(12)
}

// check_cond — §3.4's write condition against the target as it is now
fn (mut s SftpIoSess) check_cond(p string, cond IoCond) ! {
	if cond.kind == 'any' {
		return
	}
	cur := s.lstat_entry(p) or {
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

fn (c &SftpIoCarrier) io_write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.check_cond(p, cond)!
	tmp := sftp_io_temp(p)
	s.put_new(tmp, data)!
	// §3.4: on sftp the version is checked by the client just before the rename
	s.check_cond(p, cond) or {
		s.sess.remove_file(tmp) or {}
		return err
	}
	if cond.kind == 'must-not-exist' {
		s.sess.rename(tmp, p) or {
			s.sess.remove_file(tmp) or {}
			return sftp_io_failure_read(sftp_io_fail(s.lost(err), p), p)
		}
	} else {
		s.replace(tmp, p) or {
			s.sess.remove_file(tmp) or {}
			return err
		}
	}
	return s.lstat_entry(p)
}

fn (c &SftpIoCarrier) io_append(a IoAddr, b IoBinding, data []u8) !IoEntry {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	mut size := u64(0)
	if at := s.sess.lstat(p) {
		if at.is_dir() {
			return io_fail(io_class_exists, '', '${p} is a directory')
		}
		size = at.size
	}
	mut f := s.sess.open_file(p, ssh2.fxf_write | ssh2.fxf_creat, 0o644) or {
		return sftp_io_failure_read(sftp_io_fail(s.lost(err), p), p)
	}
	f.seek(size)
	mut sent := 0
	for sent < data.len {
		end := if sent + 32768 < data.len { sent + 32768 } else { data.len }
		f.write(data[sent..end]) or {
			f.close() or {}
			return sftp_io_failure_read(sftp_io_fail(s.lost(err), p), p)
		}
		sent = end
	}
	f.close() or { return sftp_io_fail(s.lost(err), p) }
	return s.lstat_entry(p)
}

fn (c &SftpIoCarrier) io_remove(a IoAddr, b IoBinding) ! {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	at := s.sess.lstat(p) or { return sftp_io_fail(s.lost(err), p) }
	if at.is_dir() {
		s.sess.remove_dir(p) or {
			e := sftp_io_fail(s.lost(err), p)
			if sftp_io_is_failure(e) {
				entries, _ := s.sess.read_dir(p, 3) or { []ssh2.Entry{}, false }
				if entries.filter(it.name != '.' && it.name != '..').len > 0 {
					return io_fail(io_class_not_empty, (e as IoFail).cause,
						'${p}: directory not empty')
				}
			}
			return sftp_io_failure_read(e, p)
		}
		return
	}
	s.sess.remove_file(p) or { return sftp_io_failure_read(sftp_io_fail(s.lost(err), p), p) }
}

fn (c &SftpIoCarrier) io_rename(from IoAddr, to IoAddr, b IoBinding) ! {
	pf := io_carrier_path(from, b)!
	pt := io_carrier_path(to, b)!
	if from.host != to.host || sftp_io_port(from) != sftp_io_port(to) {
		return io_fail(io_class_unsupported, '',
			'a rename between two peers is a copy, not a rename')
	}
	mut s := c.session(from, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.sess.lstat(pf) or { return sftp_io_fail(s.lost(err), pf) }
	s.replace(pf, pt)!
}

fn (c &SftpIoCarrier) io_list(a IoAddr, b IoBinding) ![]IoEntry {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	entries, _ := s.sess.read_dir(p, 1000000) or { return sftp_io_fail(s.lost(err), p) }
	mut out := []IoEntry{}
	for e in entries {
		if e.name == '.' || e.name == '..' {
			continue
		}
		out << sftp_io_entry(e.name, e.attrs)
	}
	return out
}

fn (c &SftpIoCarrier) io_mkdir(a IoAddr, b IoBinding) ! {
	p := io_carrier_path(a, b)!
	mut s := c.session(a, b)!
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.sess.make_dir(p, 0o755) or {
		e := sftp_io_fail(s.lost(err), p)
		if sftp_io_is_failure(e) {
			if _ := s.sess.lstat(p) {
				return io_fail(io_class_exists, (e as IoFail).cause, '${p} exists')
			}
		}
		return sftp_io_failure_read(e, p)
	}
}
