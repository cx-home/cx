@[has_globals]
module cxnet

import net
import sync
import time
import crypto.rand
import crypto.ed25519

// sftp_test_server_notd_wasm32_emcc.v — the in-process SSH/SFTP v3 test server
// cx-platform/sftp ships with (cx-private #1457, RULED: 1430-c, SSHL-1).
//
// WHY IT EXISTS. The module's hermetic corpus grades every DECISION with no
// peer (sftp.md §7), and the round trips against a real peer are what that
// corpus cannot reach: the host key read off a live key exchange, the order
// "verify, then authenticate", a listing and a transfer crossing a socket, a
// transfer cut mid-file and resumed. This server is the peer those real-socket
// cases and the file-drop reference scenario boot on loopback, on a port it
// picks, inside the same process — the `[?http-service]` technique the other
// reference scenarios use for http.
//
// WHAT IT IS. A small SSH server written here in V over the fork's own mbedTLS
// primitives — the same crypto stack libssh2 uses on the client side, so the
// build carries one — offering exactly one algorithm per class and nothing
// else: kex `ecdh-sha2-nistp256`, host key `ecdsa-sha2-nistp256` (a key
// GENERATED at every boot and never written anywhere, so no private key is
// ever committed), cipher `aes128-ctr`, MAC `hmac-sha2-256`, no compression.
// Authentication is `password` or `publickey` (an ECDSA P-256 key the server
// generates per user at boot and hands the caller as PEM). The one channel is
// a `session` with the `sftp` subsystem, and the SFTP v3 server behind it
// serves an IN-MEMORY tree the caller seeds — directories, files, links —
// which is what lets a test plant exactly the hostile state it needs (a link
// out of the root, a name carrying a CR, ten thousand and one entries) and
// the two faults a transfer can meet: a peer that stops sending (`stall-at=`)
// and a connection dropped mid-file (`drop-at=`, once).
//
// WHAT IT IS NOT. A server for anything but a test on loopback: it binds
// 127.0.0.1 only, keeps no state beyond its own lifetime, implements no
// rekeying (a test session never reaches the RFC 4253 §9 volume), and
// answers every SFTP operation it does not carry OP_UNSUPPORTED.

// ── mbedTLS: the primitives the transport needs ─────────────────────────

#include <mbedtls/ecp.h>
#include <mbedtls/ecdh.h>
#include <mbedtls/ecdsa.h>
#include <mbedtls/bignum.h>
#include <mbedtls/sha256.h>
#include <mbedtls/md.h>
#include <mbedtls/aes.h>
#include <mbedtls/pk.h>

@[typedef]
struct C.mbedtls_ecp_group {}

@[typedef]
struct C.mbedtls_ecp_point {}

@[typedef]
struct C.mbedtls_mpi {}

@[typedef]
struct C.mbedtls_aes_context {}

@[typedef]
struct C.mbedtls_md_info_t {}

@[typedef]
struct C.mbedtls_ecp_keypair {}

fn C.mbedtls_ecp_group_init(&C.mbedtls_ecp_group)
fn C.mbedtls_ecp_group_free(&C.mbedtls_ecp_group)
fn C.mbedtls_ecp_group_load(&C.mbedtls_ecp_group, int) int
fn C.mbedtls_ecp_point_init(&C.mbedtls_ecp_point)
fn C.mbedtls_ecp_point_free(&C.mbedtls_ecp_point)
fn C.mbedtls_ecp_gen_keypair(&C.mbedtls_ecp_group, &C.mbedtls_mpi, &C.mbedtls_ecp_point, voidptr, voidptr) int
fn C.mbedtls_ecp_point_write_binary(&C.mbedtls_ecp_group, &C.mbedtls_ecp_point, int, &usize, &u8, usize) int
fn C.mbedtls_ecp_point_read_binary(&C.mbedtls_ecp_group, &C.mbedtls_ecp_point, &u8, usize) int
fn C.mbedtls_ecp_check_pubkey(&C.mbedtls_ecp_group, &C.mbedtls_ecp_point) int
fn C.mbedtls_ecdh_compute_shared(&C.mbedtls_ecp_group, &C.mbedtls_mpi, &C.mbedtls_ecp_point, &C.mbedtls_mpi, voidptr, voidptr) int
fn C.mbedtls_ecdsa_sign(&C.mbedtls_ecp_group, &C.mbedtls_mpi, &C.mbedtls_mpi, &C.mbedtls_mpi, &u8, usize, voidptr, voidptr) int
fn C.mbedtls_ecdsa_verify(&C.mbedtls_ecp_group, &u8, usize, &C.mbedtls_ecp_point, &C.mbedtls_mpi, &C.mbedtls_mpi) int
fn C.mbedtls_mpi_init(&C.mbedtls_mpi)
fn C.mbedtls_mpi_free(&C.mbedtls_mpi)
fn C.mbedtls_mpi_write_binary(&C.mbedtls_mpi, &u8, usize) int
fn C.mbedtls_mpi_read_binary(&C.mbedtls_mpi, &u8, usize) int
fn C.mbedtls_sha256(&u8, usize, &u8, int) int
fn C.mbedtls_md_info_from_type(int) &C.mbedtls_md_info_t
fn C.mbedtls_md_hmac(&C.mbedtls_md_info_t, &u8, usize, &u8, usize, &u8) int
fn C.mbedtls_aes_init(&C.mbedtls_aes_context)
fn C.mbedtls_aes_free(&C.mbedtls_aes_context)
fn C.mbedtls_aes_setkey_enc(&C.mbedtls_aes_context, &u8, u32) int
fn C.mbedtls_aes_crypt_ctr(&C.mbedtls_aes_context, usize, &usize, &u8, &u8, &u8, &u8) int

// sftpt_rng — the f_rng every mbedTLS call here takes: the operating
// system's CSPRNG through crypto.rand.
fn sftpt_rng(_ voidptr, buf &u8, n usize) int {
	b := rand.bytes(int(n)) or { return -1 }
	unsafe { vmemcpy(buf, b.data, int(n)) }
	return 0
}

const sftpt_secp256r1 = 3 // MBEDTLS_ECP_DP_SECP256R1

const sftpt_md_sha256 = 9 // MBEDTLS_MD_SHA256

fn sftpt_sha256(data []u8) []u8 {
	mut out := []u8{len: 32}
	C.mbedtls_sha256(data.data, usize(data.len), out.data, 0)
	return out
}

fn sftpt_hmac(key []u8, data []u8) []u8 {
	mut out := []u8{len: 32}
	C.mbedtls_md_hmac(C.mbedtls_md_info_from_type(sftpt_md_sha256), key.data, usize(key.len),
		data.data, usize(data.len), out.data)
	return out
}

// SftptEcKey — a P-256 key pair: the private scalar and the public point in
// its SEC1 uncompressed encoding (65 octets).
struct SftptEcKey {
	d []u8
	q []u8
}

fn sftpt_ec_generate() !SftptEcKey {
	mut grp := C.mbedtls_ecp_group{}
	mut d := C.mbedtls_mpi{}
	mut q := C.mbedtls_ecp_point{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_mpi_init(&d)
	C.mbedtls_ecp_point_init(&q)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_mpi_free(&d)
		C.mbedtls_ecp_point_free(&q)
	}
	if C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1) != 0 {
		return error('ecp group')
	}
	if C.mbedtls_ecp_gen_keypair(&grp, &d, &q, voidptr(sftpt_rng), unsafe { nil }) != 0 {
		return error('ecp keygen')
	}
	mut db := []u8{len: 32}
	C.mbedtls_mpi_write_binary(&d, db.data, 32)
	mut qb := []u8{len: 65}
	mut olen := usize(0)
	C.mbedtls_ecp_point_write_binary(&grp, &q, 0, &olen, qb.data, 65)
	return SftptEcKey{
		d: db
		q: qb[..int(olen)].clone()
	}
}

// sftpt_ecdh — the shared secret's x coordinate (32 octets), refusing a peer
// point that is not on the curve.
fn sftpt_ecdh(d []u8, peer_q []u8) ![]u8 {
	mut grp := C.mbedtls_ecp_group{}
	mut dm := C.mbedtls_mpi{}
	mut z := C.mbedtls_mpi{}
	mut qp := C.mbedtls_ecp_point{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_mpi_init(&dm)
	C.mbedtls_mpi_init(&z)
	C.mbedtls_ecp_point_init(&qp)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_mpi_free(&dm)
		C.mbedtls_mpi_free(&z)
		C.mbedtls_ecp_point_free(&qp)
	}
	C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1)
	C.mbedtls_mpi_read_binary(&dm, d.data, usize(d.len))
	if C.mbedtls_ecp_point_read_binary(&grp, &qp, peer_q.data, usize(peer_q.len)) != 0 {
		return error('peer point')
	}
	if C.mbedtls_ecp_check_pubkey(&grp, &qp) != 0 {
		return error('peer point not on the curve')
	}
	if C.mbedtls_ecdh_compute_shared(&grp, &z, &qp, &dm, voidptr(sftpt_rng), unsafe { nil }) != 0 {
		return error('ecdh')
	}
	mut out := []u8{len: 32}
	C.mbedtls_mpi_write_binary(&z, out.data, 32)
	return out
}

// sftpt_ecdsa_sign — (r, s) over a 32-octet digest.
fn sftpt_ecdsa_sign(d []u8, digest []u8) !([]u8, []u8) {
	mut grp := C.mbedtls_ecp_group{}
	mut dm := C.mbedtls_mpi{}
	mut r := C.mbedtls_mpi{}
	mut s := C.mbedtls_mpi{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_mpi_init(&dm)
	C.mbedtls_mpi_init(&r)
	C.mbedtls_mpi_init(&s)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_mpi_free(&dm)
		C.mbedtls_mpi_free(&r)
		C.mbedtls_mpi_free(&s)
	}
	C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1)
	C.mbedtls_mpi_read_binary(&dm, d.data, usize(d.len))
	if C.mbedtls_ecdsa_sign(&grp, &r, &s, &dm, digest.data, usize(digest.len), voidptr(sftpt_rng),
		unsafe { nil }) != 0 {
		return error('ecdsa sign')
	}
	mut rb := []u8{len: 32}
	mut sb := []u8{len: 32}
	C.mbedtls_mpi_write_binary(&r, rb.data, 32)
	C.mbedtls_mpi_write_binary(&s, sb.data, 32)
	return rb, sb
}

fn sftpt_ecdsa_verify(q []u8, digest []u8, r []u8, s []u8) bool {
	mut grp := C.mbedtls_ecp_group{}
	mut qp := C.mbedtls_ecp_point{}
	mut rm := C.mbedtls_mpi{}
	mut sm := C.mbedtls_mpi{}
	C.mbedtls_ecp_group_init(&grp)
	C.mbedtls_ecp_point_init(&qp)
	C.mbedtls_mpi_init(&rm)
	C.mbedtls_mpi_init(&sm)
	defer {
		C.mbedtls_ecp_group_free(&grp)
		C.mbedtls_ecp_point_free(&qp)
		C.mbedtls_mpi_free(&rm)
		C.mbedtls_mpi_free(&sm)
	}
	C.mbedtls_ecp_group_load(&grp, sftpt_secp256r1)
	if C.mbedtls_ecp_point_read_binary(&grp, &qp, q.data, usize(q.len)) != 0 {
		return false
	}
	C.mbedtls_mpi_read_binary(&rm, r.data, usize(r.len))
	C.mbedtls_mpi_read_binary(&sm, s.data, usize(s.len))
	return C.mbedtls_ecdsa_verify(&grp, digest.data, usize(digest.len), &qp, &rm, &sm) == 0
}

// sftpt_ec_private_pem — a P-256 private key as the SEC1 PEM text libssh2's
// mbedTLS backend reads from memory (RFC 5915): the private scalar and the
// public point in the one ASN.1 structure, written here rather than through
// mbedtls_pk so the key never exists outside this process's memory.
fn sftpt_ec_private_pem(k SftptEcKey) string {
	// ECPrivateKey ::= SEQUENCE { version 1, privateKey OCTET STRING,
	//   [0] OID prime256v1, [1] BIT STRING publicKey }
	oid := [u8(0x06), 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07]
	mut body := []u8{}
	body << [u8(0x02), 0x01, 0x01]
	body << [u8(0x04), 0x20]
	body << k.d
	body << [u8(0xa0), u8(oid.len)]
	body << oid
	body << [u8(0xa1), u8(k.q.len + 3), 0x03, u8(k.q.len + 1), 0x00]
	body << k.q
	mut der := [u8(0x30), 0x81, u8(body.len)]
	der << body
	b64 := sftpt_base64(der)
	mut out := '-----BEGIN EC PRIVATE KEY-----\n'
	mut i := 0
	for i < b64.len {
		end := if i + 64 < b64.len { i + 64 } else { b64.len }
		out += b64[i..end] + '\n'
		i = end
	}
	out += '-----END EC PRIVATE KEY-----\n'
	return out
}

fn sftpt_base64(data []u8) string {
	table := 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
	mut out := []u8{}
	mut i := 0
	for i + 2 < data.len {
		n := (u32(data[i]) << 16) | (u32(data[i + 1]) << 8) | u32(data[i + 2])
		out << table[(n >> 18) & 63]
		out << table[(n >> 12) & 63]
		out << table[(n >> 6) & 63]
		out << table[n & 63]
		i += 3
	}
	rem := data.len - i
	if rem == 1 {
		n := u32(data[i]) << 16
		out << table[(n >> 18) & 63]
		out << table[(n >> 12) & 63]
		out << `=`
		out << `=`
	} else if rem == 2 {
		n := (u32(data[i]) << 16) | (u32(data[i + 1]) << 8)
		out << table[(n >> 18) & 63]
		out << table[(n >> 12) & 63]
		out << table[(n >> 6) & 63]
		out << `=`
	}
	return out.bytestr()
}

// SftptCtr — AES-128-CTR as RFC 4344 §4 uses it: ONE counter per direction
// that runs across packet boundaries.
@[heap]
struct SftptCtr {
mut:
	aes    C.mbedtls_aes_context
	nonce  []u8
	stream []u8
	off    usize
}

fn sftpt_ctr_new(key []u8, iv []u8) &SftptCtr {
	mut c := &SftptCtr{
		nonce:  iv[..16].clone()
		stream: []u8{len: 16}
	}
	C.mbedtls_aes_init(&c.aes)
	C.mbedtls_aes_setkey_enc(&c.aes, key.data, 128)
	return c
}

fn (mut c SftptCtr) crypt(data []u8) []u8 {
	mut out := []u8{len: data.len}
	if data.len == 0 {
		return out
	}
	C.mbedtls_aes_crypt_ctr(&c.aes, usize(data.len), &c.off, c.nonce.data, c.stream.data,
		data.data, out.data)
	return out
}

// ── the SSH wire: RFC 4251 §5 data types ────────────────────────────────

struct SftptW {
mut:
	b []u8
}

fn (mut w SftptW) put_u8(v u8) {
	w.b << v
}

fn (mut w SftptW) put_u32(v u32) {
	w.b << u8(v >> 24)
	w.b << u8(v >> 16)
	w.b << u8(v >> 8)
	w.b << u8(v)
}

fn (mut w SftptW) put_u64(v u64) {
	w.put_u32(u32(v >> 32))
	w.put_u32(u32(v))
}

fn (mut w SftptW) put_bytes(v []u8) {
	w.put_u32(u32(v.len))
	w.b << v
}

fn (mut w SftptW) put_str(v string) {
	w.put_bytes(v.bytes())
}

fn (mut w SftptW) put_boolean(v bool) {
	w.b << if v { u8(1) } else { u8(0) }
}

// mpint — an unsigned big-endian magnitude as RFC 4251's two's-complement
// mpint: leading zero octets dropped, one zero prepended when the high bit
// is set.
fn (mut w SftptW) put_mpint(mag []u8) {
	mut i := 0
	for i < mag.len && mag[i] == 0 {
		i++
	}
	mut v := mag[i..].clone()
	if v.len > 0 && (v[0] & 0x80) != 0 {
		v.prepend(u8(0))
	}
	w.put_bytes(v)
}

struct SftptR {
	b []u8
mut:
	p   int
	bad bool
}

fn (mut r SftptR) get_u8() u8 {
	if r.p + 1 > r.b.len {
		r.bad = true
		return 0
	}
	v := r.b[r.p]
	r.p++
	return v
}

fn (mut r SftptR) get_u32() u32 {
	if r.p + 4 > r.b.len {
		r.bad = true
		return 0
	}
	v := (u32(r.b[r.p]) << 24) | (u32(r.b[r.p + 1]) << 16) | (u32(r.b[r.p + 2]) << 8) | u32(r.b[
		r.p + 3])
	r.p += 4
	return v
}

fn (mut r SftptR) get_u64() u64 {
	hi := r.get_u32()
	lo := r.get_u32()
	return (u64(hi) << 32) | u64(lo)
}

fn (mut r SftptR) get_bytes() []u8 {
	n := int(r.get_u32())
	if r.bad || n < 0 || r.p + n > r.b.len {
		r.bad = true
		return []u8{}
	}
	v := r.b[r.p..r.p + n].clone()
	r.p += n
	return v
}

fn (mut r SftptR) get_str() string {
	return r.get_bytes().bytestr()
}

fn (mut r SftptR) get_boolean() bool {
	return r.get_u8() != 0
}

// ── the in-memory tree ──────────────────────────────────────────────────

enum SftptKind {
	file
	dir
	link
}

struct SftptNode {
mut:
	kind     SftptKind
	data     []u8
	target   string
	mtime    i64
	stall_at i64 = -1 // a READ at or past this offset never answers
	drop_at  i64 = -1 // a READ crossing this offset closes the connection, once
	status   u32 // non-zero: every operation on this path answers it
	// read_only: a directory on a read-only mount — every create, write,
	// remove, rename or mkdir at or under it answers SSH_FX_FAILURE, as
	// OpenSSH's sftp-server answers EROFS (its errno map has no row for it);
	// reads go on (DESIGN-2125 §3.5's read-only source, piece P2)
	read_only bool
}

struct SftptUser {
	name     string
	password string
	key_q    []u8 // the authorized ECDSA P-256 point, empty for password-only
}

@[heap]
pub struct SftpTestServer {
pub mut:
	id          int
	port        int
	fingerprint string // sha2-256:<hex> of the host key blob
	algorithm   string
	stopping    bool
	// close_delay_ms: a connection's serve thread waits this long between
	// its session ending and closing the socket — a test knob that holds
	// open the window in which a second close of the same descriptor
	// number would land on whatever socket reused it (cx-platform-net#15)
	close_delay_ms int
mut:
	listener  &net.TcpListener = unsafe { nil }
	host      SftptEcKey
	host_ed   ed25519.PrivateKey // the ssh-ed25519 host key, when `algorithm` is one
	host_blob []u8
	users     []SftptUser
	fs        map[string]SftptNode
	mu        &sync.Mutex = sync.new_mutex()
	conns     []&net.TcpConn
	sessions  int // connections that completed authentication, for a test to read
	connects  int // connections accepted
	attempts  int // authentication requests that carried a credential (password or a signed key)
}

__global g_sftpt_servers = map[int]&SftpTestServer{}
__global g_sftpt_next_id = int(1)
__global g_sftpt_mu = &sync.Mutex(unsafe { nil })

fn sftpt_registry_mu() &sync.Mutex {
	if isnil(g_sftpt_mu) {
		g_sftpt_mu = sync.new_mutex()
	}
	return g_sftpt_mu
}

fn sftpt_norm(p string) string {
	mut parts := []string{}
	for seg in p.split('/') {
		if seg == '' || seg == '.' {
			continue
		}
		if seg == '..' {
			if parts.len > 0 {
				parts.delete_last()
			}
			continue
		}
		parts << seg
	}
	return '/' + parts.join('/')
}

fn sftpt_parent(p string) string {
	if p == '/' {
		return '/'
	}
	i := p.last_index('/') or { return '/' }
	if i == 0 {
		return '/'
	}
	return p[..i]
}

fn (mut s SftpTestServer) ensure_dirs(p string, mtime i64) {
	mut cur := sftpt_parent(p)
	mut chain := []string{}
	for cur != '/' {
		chain << cur
		cur = sftpt_parent(cur)
	}
	chain << '/'
	for d in chain {
		if d !in s.fs {
			s.fs[d] = SftptNode{
				kind:  .dir
				mtime: mtime
			}
		}
	}
}

// sftp_test_server_start boots a server over `users` and the seeded `nodes`
// (absolute paths). It answers the server, and the per-user generated
// private keys in `keys` (PEM) for every user declared `key`.
pub fn sftp_test_server_start(users_spec []SftpTestUserSpec, nodes map[string]SftpTestNodeSpec) !(&SftpTestServer, map[string]string) {
	return sftp_test_server_start_with(users_spec, nodes, 'ecdsa-sha2-nistp256')
}

// sftp_test_server_start_with is sftp_test_server_start whose ONE host key is
// of `host_alg`: `ecdsa-sha2-nistp256` (the default), or `ssh-ed25519` — a
// server that holds nothing else, the peer cx-private#1746 was refused by
// (an Ed25519 key generated at boot by crypto.ed25519, never written).
pub fn sftp_test_server_start_with(users_spec []SftpTestUserSpec, nodes map[string]SftpTestNodeSpec, host_alg string) !(&SftpTestServer, map[string]string) {
	host := sftpt_ec_generate()!
	mut w := SftptW{}
	no_key := []u8{}
	mut host_ed := ed25519.PrivateKey(no_key)
	if host_alg == 'ssh-ed25519' {
		pubk, privk := ed25519.generate_key()!
		host_ed = privk
		w.put_str('ssh-ed25519')
		w.put_bytes(pubk)
	} else if host_alg == 'ecdsa-sha2-nistp256' {
		w.put_str('ecdsa-sha2-nistp256')
		w.put_str('nistp256')
		w.put_bytes(host.q)
	} else {
		return error('sftp test server: no host key algorithm ${host_alg}')
	}
	mut srv := &SftpTestServer{
		host:      host
		host_ed:   host_ed
		host_blob: w.b
		algorithm: host_alg
	}
	srv.fingerprint = 'sha2-256:' + sftpt_sha256(srv.host_blob).hex()
	mut keys := map[string]string{}
	for u in users_spec {
		mut q := []u8{}
		if u.key {
			k := sftpt_ec_generate()!
			q = k.q.clone()
			keys[u.name] = sftpt_ec_private_pem(k)
		}
		srv.users << SftptUser{
			name:     u.name
			password: u.password
			key_q:    q
		}
	}
	srv.fs['/'] = SftptNode{
		kind: .dir
	}
	mut paths := nodes.keys()
	paths.sort()
	for p in paths {
		spec := nodes[p]
		np := sftpt_norm(p)
		srv.ensure_dirs(np, spec.mtime)
		kind := match spec.kind {
			'dir' { SftptKind.dir }
			'link' { SftptKind.link }
			else { SftptKind.file }
		}

		srv.fs[np] = SftptNode{
			kind:     kind
			data:     spec.data
			target:   spec.target
			mtime:    spec.mtime
			stall_at: spec.stall_at
			drop_at:   spec.drop_at
			status:    spec.status
			read_only: spec.read_only
		}
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := l.addr()!
	srv.port = addr.port()!
	srv.listener = l
	mut mu := sftpt_registry_mu()
	mu.lock()
	srv.id = g_sftpt_next_id
	g_sftpt_next_id++
	g_sftpt_servers[srv.id] = srv
	mu.unlock()
	spawn sftpt_accept_loop(srv)
	return srv, keys
}

pub struct SftpTestUserSpec {
pub:
	name     string
	password string
	key      bool
}

pub struct SftpTestNodeSpec {
pub:
	kind     string // file | dir | link
	data     []u8
	target   string
	mtime    i64
	stall_at i64 = -1
	drop_at  i64 = -1
	status   u32
	// read_only: a directory on a read-only mount (SftptNode.read_only)
	read_only bool
}

pub fn sftp_test_server_lookup(id int) ?&SftpTestServer {
	mut mu := sftpt_registry_mu()
	mu.lock()
	defer {
		mu.unlock()
	}
	return g_sftpt_servers[id] or { return none }
}

// sftp_test_server_stop closes the listener and ends every live connection.
// Idempotent. A connection's socket has ONE closer, its serve thread
// (cx-platform-net#15): the stop only shuts down the sockets still listed,
// which wakes their threads, and each thread closes its own descriptor on the
// way out. The stop used to close them too, so a thread that ran late closed
// a descriptor NUMBER the kernel had already handed to a newer socket — a
// later session was cut mid-transfer. Listing and unlisting happen under the
// server's mutex, so the stop never touches a descriptor its thread closed.
pub fn sftp_test_server_stop(id int) {
	mut mu := sftpt_registry_mu()
	mu.lock()
	mut srv := g_sftpt_servers[id] or {
		mu.unlock()
		return
	}
	g_sftpt_servers.delete(id)
	mu.unlock()
	srv.stopping = true
	srv.mu.lock()
	for c in srv.conns {
		net.shutdown(c.sock.handle)
	}
	srv.conns.clear()
	srv.mu.unlock()
	// the listener's one closer is the accept loop too: a connection of our
	// own wakes its accept, and the loop, seeing `stopping`, closes what it
	// accepted and the listener and returns
	if !isnil(srv.listener) {
		mut wake := net.dial_tcp('127.0.0.1:${srv.port}') or { return }
		wake.close() or {}
	}
}

// sftp_test_server_file answers the octets at `path` in the tree, for a test
// that reads back what a `put` wrote.
pub fn sftp_test_server_file(id int, path string) ?[]u8 {
	mut srv := sftp_test_server_lookup(id)?
	srv.mu.lock()
	defer {
		srv.mu.unlock()
	}
	n := srv.fs[sftpt_norm(path)] or { return none }
	if n.kind != .file {
		return none
	}
	return n.data.clone()
}

pub fn (s &SftpTestServer) session_count() int {
	return s.sessions
}

// connect_count and credential_attempts are what a real-socket test reads to
// prove the ORDER of open (sftp.md S-1): a peer whose key was refused saw a
// connection and never a credential.
pub fn (s &SftpTestServer) connect_count() int {
	return s.connects
}

pub fn (s &SftpTestServer) credential_attempts() int {
	return s.attempts
}

fn sftpt_accept_loop(srv &SftpTestServer) {
	mut s := unsafe { srv }
	for {
		mut c := net_tcp_accept(mut s.listener) or {
			if s.stopping {
				s.listener.close() or {}
				return
			}
			time.sleep(5 * time.millisecond)
			continue
		}
		s.mu.lock()
		if s.stopping {
			s.mu.unlock()
			c.close() or {}
			s.listener.close() or {}
			return
		}
		s.conns << c
		s.connects++
		s.mu.unlock()
		spawn sftpt_serve(s, c)
	}
}

// ── one connection ──────────────────────────────────────────────────────

@[heap]
struct SftptConn {
mut:
	srv         &SftpTestServer = unsafe { nil }
	c           &net.TcpConn    = unsafe { nil }
	seq_in      u32
	seq_out     u32
	enc_in      &SftptCtr = unsafe { nil }
	enc_out     &SftptCtr = unsafe { nil }
	mac_in      []u8
	mac_out     []u8
	session_id  []u8
	v_c         string
	i_c         []u8
	i_s         []u8
	user        string
	authed      bool
	chan_remote u32
	chan_open   bool
	win_remote  u64
	max_remote  u32
	win_local   u64
	sftp_in     []u8
	handles     map[string]SftptHandle
	next_handle int
	pending     [][]u8 // packets read while blocked on the peer's window
	closed      bool
}

struct SftptHandle {
mut:
	path    string
	is_dir  bool
	listed  bool
	writing bool
}

const sftpt_version = 'SSH-2.0-cx_sftp_test'

const sftpt_window = u64(2 * 1024 * 1024)

const sftpt_max_packet = u32(32768)

fn sftpt_serve(srv &SftpTestServer, c &net.TcpConn) {
	mut sc := &SftptConn{
		srv:       unsafe { srv }
		c:         unsafe { c }
		win_local: sftpt_window
	}
	sc.c.set_read_timeout(120 * time.second)
	sc.run() or {}
	sc.closed = true
	if srv.close_delay_ms > 0 {
		time.sleep(srv.close_delay_ms * time.millisecond)
	}
	// unlist, then close: once unlisted the stop cannot reach this
	// descriptor, and until it is closed no newer socket can be given its
	// number (cx-platform-net#15)
	mut s := unsafe { srv }
	s.mu.lock()
	for i, x in s.conns {
		if voidptr(x) == voidptr(c) {
			s.conns.delete(i)
			break
		}
	}
	s.mu.unlock()
	sc.c.close() or {}
}

fn (mut sc SftptConn) read_exact(n int) ![]u8 {
	mut out := []u8{len: n}
	mut got := 0
	for got < n {
		mut chunk := []u8{len: n - got}
		k := sc.c.read(mut chunk)!
		if k <= 0 {
			return error('eof')
		}
		for i in 0 .. k {
			out[got + i] = chunk[i]
		}
		got += k
	}
	return out
}

fn (mut sc SftptConn) write_all(b []u8) ! {
	mut off := 0
	for off < b.len {
		k := sc.c.write(b[off..])!
		if k <= 0 {
			return error('write')
		}
		off += k
	}
}

fn (mut sc SftptConn) read_line() !string {
	mut line := []u8{}
	for line.len < 255 {
		b := sc.read_exact(1)!
		if b[0] == `\n` {
			break
		}
		line << b[0]
	}
	return line.bytestr().trim_right('\r')
}

fn (mut sc SftptConn) send_packet(payload []u8) ! {
	block := if isnil(sc.enc_out) { 8 } else { 16 }
	mut pad := block - ((5 + payload.len) % block)
	if pad < 4 {
		pad += block
	}
	mut pkt := SftptW{}
	pkt.put_u32(u32(1 + payload.len + pad))
	pkt.put_u8(u8(pad))
	pkt.b << payload
	pkt.b << rand.bytes(pad) or { []u8{len: pad} }
	mut wire := []u8{}
	if isnil(sc.enc_out) {
		wire = pkt.b.clone()
	} else {
		mut m := SftptW{}
		m.put_u32(sc.seq_out)
		m.b << pkt.b
		wire = sc.enc_out.crypt(pkt.b)
		wire << sftpt_hmac(sc.mac_out, m.b)
	}
	sc.seq_out++
	sc.write_all(wire)!
}

fn (mut sc SftptConn) recv_packet_raw() ![]u8 {
	block := if isnil(sc.enc_in) { 8 } else { 16 }
	mut first := sc.read_exact(block)!
	if !isnil(sc.enc_in) {
		first = sc.enc_in.crypt(first)
	}
	plen := int((u32(first[0]) << 24) | (u32(first[1]) << 16) | (u32(first[2]) << 8) | u32(first[3]))
	if plen < 5 || plen > 256 * 1024 || (plen + 4) % block != 0 {
		return error('bad packet length')
	}
	mut rest := sc.read_exact(plen + 4 - block)!
	if !isnil(sc.enc_in) {
		rest = sc.enc_in.crypt(rest)
	}
	mut pkt := first.clone()
	pkt << rest
	if !isnil(sc.enc_in) {
		mac := sc.read_exact(32)!
		mut m := SftptW{}
		m.put_u32(sc.seq_in)
		m.b << pkt
		if sftpt_hmac(sc.mac_in, m.b) != mac {
			return error('bad mac')
		}
	}
	sc.seq_in++
	padlen := int(pkt[4])
	if 5 + padlen > pkt.len {
		return error('bad padding')
	}
	return pkt[5..pkt.len - padlen].clone()
}

// recv_packet answers the next packet the protocol above the transport must
// see, answering the transport's own housekeeping messages on the way.
fn (mut sc SftptConn) recv_packet() ![]u8 {
	if sc.pending.len > 0 {
		p := sc.pending[0]
		sc.pending.delete(0)
		return p
	}
	for {
		p := sc.recv_packet_raw()!
		if p.len == 0 {
			continue
		}
		match p[0] {
			1 { return error('disconnect') }
			2, 3, 4 { continue } // IGNORE, UNIMPLEMENTED, DEBUG
			else { return p }
		}
	}
	return error('unreachable')
}

fn sftpt_namelist_has(list string, name string) bool {
	return name in list.split(',')
}

fn (mut sc SftptConn) run() ! {
	sc.write_all('${sftpt_version}\r\n'.bytes())!
	for {
		l := sc.read_line()!
		if l.starts_with('SSH-') {
			sc.v_c = l
			break
		}
	}
	if !sc.v_c.starts_with('SSH-2.0-') {
		return error('version')
	}
	sc.kex()!
	sc.userauth()!
	sc.connection()!
}

fn (mut sc SftptConn) kex() ! {
	mut w := SftptW{}
	w.put_u8(20)
	w.b << rand.bytes(16)!
	w.put_str('ecdh-sha2-nistp256')
	w.put_str(sc.srv.algorithm)
	w.put_str('aes128-ctr')
	w.put_str('aes128-ctr')
	w.put_str('hmac-sha2-256')
	w.put_str('hmac-sha2-256')
	w.put_str('none')
	w.put_str('none')
	w.put_str('')
	w.put_str('')
	w.put_boolean(false)
	w.put_u32(0)
	sc.i_s = w.b.clone()
	sc.send_packet(sc.i_s)!
	ic := sc.recv_packet()!
	if ic[0] != 20 {
		return error('expected KEXINIT')
	}
	sc.i_c = ic
	mut r := SftptR{
		b: ic
		p: 17
	}
	kex_c := r.get_str()
	hk_c := r.get_str()
	enc_cs := r.get_str()
	enc_sc := r.get_str()
	mac_cs := r.get_str()
	mac_sc := r.get_str()
	if !sftpt_namelist_has(kex_c, 'ecdh-sha2-nistp256')
		|| !sftpt_namelist_has(hk_c, sc.srv.algorithm)
		|| !sftpt_namelist_has(enc_cs, 'aes128-ctr') || !sftpt_namelist_has(enc_sc, 'aes128-ctr')
		|| !sftpt_namelist_has(mac_cs, 'hmac-sha2-256')
		|| !sftpt_namelist_has(mac_sc, 'hmac-sha2-256') {
		return error('no common algorithm')
	}
	ecdh_init := sc.recv_packet()!
	if ecdh_init[0] != 30 {
		return error('expected KEX_ECDH_INIT')
	}
	mut ri := SftptR{
		b: ecdh_init
		p: 1
	}
	q_c := ri.get_bytes()
	eph := sftpt_ec_generate()!
	k := sftpt_ecdh(eph.d, q_c)!
	mut hw := SftptW{}
	hw.put_str(sc.v_c)
	hw.put_str(sftpt_version)
	hw.put_bytes(sc.i_c)
	hw.put_bytes(sc.i_s)
	hw.put_bytes(sc.srv.host_blob)
	hw.put_bytes(q_c)
	hw.put_bytes(eph.q)
	hw.put_mpint(k)
	h := sftpt_sha256(hw.b)
	if sc.session_id.len == 0 {
		sc.session_id = h.clone()
	}
	mut sig := SftptW{}
	if sc.srv.algorithm == 'ssh-ed25519' {
		// RFC 8709 §6: the Ed25519 signature is over H itself, unhashed
		sig.put_str('ssh-ed25519')
		sig.put_bytes(ed25519.sign(sc.srv.host_ed, h)!)
	} else {
		rr, ss := sftpt_ecdsa_sign(sc.srv.host.d, sftpt_sha256(h))!
		mut sigin := SftptW{}
		sigin.put_mpint(rr)
		sigin.put_mpint(ss)
		sig.put_str('ecdsa-sha2-nistp256')
		sig.put_bytes(sigin.b)
	}
	mut rep := SftptW{}
	rep.put_u8(31)
	rep.put_bytes(sc.srv.host_blob)
	rep.put_bytes(eph.q)
	rep.put_bytes(sig.b)
	sc.send_packet(rep.b)!
	sc.send_packet([u8(21)])!
	mut kw := SftptW{}
	kw.put_mpint(k)
	iv_cs := sftpt_derive(kw.b, h, `A`, sc.session_id)
	iv_sc := sftpt_derive(kw.b, h, `B`, sc.session_id)
	key_cs := sftpt_derive(kw.b, h, `C`, sc.session_id)
	key_sc := sftpt_derive(kw.b, h, `D`, sc.session_id)
	mac_cs_k := sftpt_derive(kw.b, h, `E`, sc.session_id)
	mac_sc_k := sftpt_derive(kw.b, h, `F`, sc.session_id)
	sc.enc_out = sftpt_ctr_new(key_sc[..16], iv_sc[..16])
	sc.mac_out = mac_sc_k
	nk := sc.recv_packet()!
	if nk[0] != 21 {
		return error('expected NEWKEYS')
	}
	sc.enc_in = sftpt_ctr_new(key_cs[..16], iv_cs[..16])
	sc.mac_in = mac_cs_k
}

// sftpt_derive — RFC 4253 §7.2: HASH(K || H || X || session_id), where K is
// already mpint-encoded; one SHA-256 output covers every key this suite needs.
fn sftpt_derive(k_mpint []u8, h []u8, x u8, sid []u8) []u8 {
	mut d := k_mpint.clone()
	d << h
	d << x
	d << sid
	return sftpt_sha256(d)
}

fn (mut sc SftptConn) userauth() ! {
	req := sc.recv_packet()!
	if req[0] != 5 {
		return error('expected SERVICE_REQUEST')
	}
	mut r := SftptR{
		b: req
		p: 1
	}
	if r.get_str() != 'ssh-userauth' {
		return error('service')
	}
	mut acc := SftptW{}
	acc.put_u8(6)
	acc.put_str('ssh-userauth')
	sc.send_packet(acc.b)!
	for attempt := 0; attempt < 20; attempt++ {
		p := sc.recv_packet()!
		if p[0] != 50 {
			return error('expected USERAUTH_REQUEST')
		}
		mut ar := SftptR{
			b: p
			p: 1
		}
		user := ar.get_str()
		service := ar.get_str()
		method := ar.get_str()
		mut ok := false
		mut pk_ok := []u8{}
		mut pk_alg := ''
		u := sc.find_user(user)
		if method == 'password' {
			sc.srv.mu.lock()
			sc.srv.attempts++
			sc.srv.mu.unlock()
			ar.get_boolean()
			pw := ar.get_str()
			if u.name != '' && u.password != '' && pw == u.password {
				ok = true
			}
		} else if method == 'publickey' {
			has_sig := ar.get_boolean()
			if has_sig {
				sc.srv.mu.lock()
				sc.srv.attempts++
				sc.srv.mu.unlock()
			}
			alg := ar.get_str()
			blob := ar.get_bytes()
			mut br := SftptR{
				b: blob
			}
			balg := br.get_str()
			br.get_str()
			q := br.get_bytes()
			if u.name != '' && u.key_q.len > 0 && alg == 'ecdsa-sha2-nistp256' && balg == alg
				&& q == u.key_q {
				if !has_sig {
					pk_ok = blob.clone()
					pk_alg = alg
				} else {
					sigblob := ar.get_bytes()
					mut sr := SftptR{
						b: sigblob
					}
					sr.get_str()
					inner := sr.get_bytes()
					mut ir := SftptR{
						b: inner
					}
					rb := ir.get_bytes()
					sb := ir.get_bytes()
					mut d := SftptW{}
					d.put_bytes(sc.session_id)
					d.put_u8(50)
					d.put_str(user)
					d.put_str(service)
					d.put_str('publickey')
					d.put_boolean(true)
					d.put_str(alg)
					d.put_bytes(blob)
					if sftpt_ecdsa_verify(q, sftpt_sha256(d.b), rb, sb) {
						ok = true
					}
				}
			}
		}
		if pk_ok.len > 0 {
			mut w := SftptW{}
			w.put_u8(60)
			w.put_str(pk_alg)
			w.put_bytes(pk_ok)
			sc.send_packet(w.b)!
			continue
		}
		if ok {
			sc.user = user
			sc.authed = true
			sc.srv.mu.lock()
			sc.srv.sessions++
			sc.srv.mu.unlock()
			sc.send_packet([u8(52)])!
			return
		}
		mut f := SftptW{}
		f.put_u8(51)
		f.put_str('publickey,password')
		f.put_boolean(false)
		sc.send_packet(f.b)!
	}
	return error('too many attempts')
}

fn (sc &SftptConn) find_user(name string) SftptUser {
	for u in sc.srv.users {
		if u.name == name {
			return u
		}
	}
	return SftptUser{}
}

fn (mut sc SftptConn) connection() ! {
	for {
		p := sc.recv_packet()!
		mut r := SftptR{
			b: p
			p: 1
		}
		match p[0] {
			80 {
				// GLOBAL_REQUEST — a keepalive; refused if it wants a reply
				r.get_str()
				if r.get_boolean() {
					sc.send_packet([u8(82)])!
				}
			}
			90 {
				typ := r.get_str()
				sender := r.get_u32()
				win := r.get_u32()
				maxp := r.get_u32()
				if typ != 'session' || sc.chan_open {
					mut f := SftptW{}
					f.put_u8(92)
					f.put_u32(sender)
					f.put_u32(1)
					f.put_str('only one session channel')
					f.put_str('')
					sc.send_packet(f.b)!
					continue
				}
				sc.chan_open = true
				sc.chan_remote = sender
				sc.win_remote = win
				sc.max_remote = maxp
				mut w := SftptW{}
				w.put_u8(91)
				w.put_u32(sender)
				w.put_u32(0)
				w.put_u32(u32(sftpt_window))
				w.put_u32(sftpt_max_packet)
				sc.send_packet(w.b)!
			}
			98 {
				r.get_u32()
				typ := r.get_str()
				want := r.get_boolean()
				if typ == 'subsystem' && r.get_str() == 'sftp' {
					if want {
						mut w := SftptW{}
						w.put_u8(99)
						w.put_u32(sc.chan_remote)
						sc.send_packet(w.b)!
					}
				} else if want {
					mut w := SftptW{}
					w.put_u8(100)
					w.put_u32(sc.chan_remote)
					sc.send_packet(w.b)!
				}
			}
			93 {
				r.get_u32()
				sc.win_remote += u64(r.get_u32())
			}
			94 {
				r.get_u32()
				data := r.get_bytes()
				sc.sftp_in << data
				sc.win_local -= u64(data.len)
				if sc.win_local < sftpt_window / 2 {
					mut w := SftptW{}
					w.put_u8(93)
					w.put_u32(sc.chan_remote)
					w.put_u32(u32(sftpt_window - sc.win_local))
					sc.send_packet(w.b)!
					sc.win_local = sftpt_window
				}
				sc.sftp_drain()!
			}
			96 {}
			97 {
				mut w := SftptW{}
				w.put_u8(97)
				w.put_u32(sc.chan_remote)
				sc.send_packet(w.b) or {}
				return
			}
			else {}
		}
	}
}

// send_data writes channel data within the peer's window and packet size,
// reading the peer's WINDOW_ADJUST when the window is shut.
fn (mut sc SftptConn) send_data(data []u8) ! {
	mut off := 0
	for off < data.len {
		for sc.win_remote == 0 {
			p := sc.recv_packet_raw()!
			if p.len > 0 && p[0] == 93 {
				mut r := SftptR{
					b: p
					p: 1
				}
				r.get_u32()
				sc.win_remote += u64(r.get_u32())
			} else if p.len > 0 && p[0] !in [u8(2), 3, 4] {
				sc.pending << p
			}
		}
		mut n := data.len - off
		if u64(n) > sc.win_remote {
			n = int(sc.win_remote)
		}
		maxp := if sc.max_remote > 0 && sc.max_remote < sftpt_max_packet {
			int(sc.max_remote)
		} else {
			int(sftpt_max_packet)
		}
		if n > maxp - 64 {
			n = maxp - 64
		}
		mut w := SftptW{}
		w.put_u8(94)
		w.put_u32(sc.chan_remote)
		w.put_bytes(data[off..off + n])
		sc.send_packet(w.b)!
		sc.win_remote -= u64(n)
		off += n
	}
}

// ── SFTP v3 (draft-ietf-secsh-filexfer-02) ──────────────────────────────

fn (mut sc SftptConn) sftp_drain() ! {
	for sc.sftp_in.len >= 4 {
		n := int((u32(sc.sftp_in[0]) << 24) | (u32(sc.sftp_in[1]) << 16) | (u32(sc.sftp_in[2]) << 8) | u32(sc.sftp_in[3]))
		if sc.sftp_in.len < 4 + n {
			return
		}
		req := sc.sftp_in[4..4 + n].clone()
		sc.sftp_in = sc.sftp_in[4 + n..].clone()
		reply := sc.sftp_handle(req)!
		if reply.len > 0 {
			mut w := SftptW{}
			w.put_bytes(reply)
			sc.send_data(w.b)!
		}
	}
}

fn sftpt_status(id u32, code u32, msg string) []u8 {
	mut w := SftptW{}
	w.put_u8(101)
	w.put_u32(id)
	w.put_u32(code)
	w.put_str(msg)
	w.put_str('')
	return w.b
}

fn sftpt_attrs(n SftptNode) []u8 {
	mut w := SftptW{}
	perm := match n.kind {
		.dir { u32(0o040755) }
		.link { u32(0o120777) }
		.file { u32(0o100644) }
	}

	if n.kind == .file {
		w.put_u32(0x1 | 0x4 | 0x8)
		w.put_u64(u64(n.data.len))
	} else {
		w.put_u32(0x4 | 0x8)
	}
	w.put_u32(perm)
	w.put_u32(u32(n.mtime))
	w.put_u32(u32(n.mtime))
	return w.b
}

fn (mut sc SftptConn) node(path string) ?SftptNode {
	sc.srv.mu.lock()
	defer {
		sc.srv.mu.unlock()
	}
	return sc.srv.fs[sftpt_norm(path)] or { return none }
}

// on_read_only — the path is at or under a directory on a read-only mount
fn (mut sc SftptConn) on_read_only(path string) bool {
	mut p := sftpt_norm(path)
	for {
		if n := sc.node(p) {
			if n.read_only {
				return true
			}
		}
		if p == '/' {
			return false
		}
		p = sftpt_parent(p)
	}
	return false
}

fn (mut sc SftptConn) new_handle(h SftptHandle) string {
	sc.next_handle++
	key := 'h${sc.next_handle}'
	sc.handles[key] = h
	return key
}

fn sftpt_handle_reply(id u32, h string) []u8 {
	mut w := SftptW{}
	w.put_u8(102)
	w.put_u32(id)
	w.put_str(h)
	return w.b
}

fn (mut sc SftptConn) sftp_handle(req []u8) ![]u8 {
	mut r := SftptR{
		b: req
		p: 1
	}
	typ := req[0]
	if typ == 1 {
		mut w := SftptW{}
		w.put_u8(2)
		w.put_u32(3)
		return w.b
	}
	id := r.get_u32()
	match typ {
		16 {
			// REALPATH
			p := sftpt_norm(r.get_str())
			mut w := SftptW{}
			w.put_u8(104)
			w.put_u32(id)
			w.put_u32(1)
			w.put_str(p)
			w.put_str(p)
			w.put_u32(0)
			return w.b
		}
		7, 17 {
			// LSTAT, STAT — STAT follows a link once, LSTAT never
			p := sftpt_norm(r.get_str())
			mut n := sc.node(p) or { return sftpt_status(id, 2, 'No such file') }
			if n.status != 0 {
				return sftpt_status(id, n.status, 'refused')
			}
			if typ == 17 && n.kind == .link {
				t := if n.target.starts_with('/') {
					n.target
				} else {
					sftpt_parent(p) + '/' + n.target
				}
				n = sc.node(t) or { return sftpt_status(id, 2, 'No such file') }
			}
			mut w := SftptW{}
			w.put_u8(105)
			w.put_u32(id)
			w.b << sftpt_attrs(n)
			return w.b
		}
		19 {
			// READLINK
			p := sftpt_norm(r.get_str())
			n := sc.node(p) or { return sftpt_status(id, 2, 'No such file') }
			if n.kind != .link {
				return sftpt_status(id, 4, 'not a link')
			}
			mut w := SftptW{}
			w.put_u8(104)
			w.put_u32(id)
			w.put_u32(1)
			w.put_str(n.target)
			w.put_str(n.target)
			w.put_u32(0)
			return w.b
		}
		11 {
			// OPENDIR
			p := sftpt_norm(r.get_str())
			n := sc.node(p) or { return sftpt_status(id, 2, 'No such file') }
			if n.status != 0 {
				return sftpt_status(id, n.status, 'refused')
			}
			if n.kind != .dir {
				return sftpt_status(id, 4, 'not a directory')
			}
			return sftpt_handle_reply(id, sc.new_handle(SftptHandle{
				path:   p
				is_dir: true
			}))
		}
		12 {
			// READDIR — the whole directory in one NAME, then EOF
			hk := r.get_str()
			mut h := sc.handles[hk] or { return sftpt_status(id, 4, 'bad handle') }
			if !h.is_dir {
				return sftpt_status(id, 4, 'bad handle')
			}
			if h.listed {
				return sftpt_status(id, 1, 'End of file')
			}
			h.listed = true
			sc.handles[hk] = h
			prefix := if h.path == '/' { '/' } else { h.path + '/' }
			sc.srv.mu.lock()
			mut names := []string{}
			for k, _ in sc.srv.fs {
				if k != h.path && k.starts_with(prefix) && !k[prefix.len..].contains('/') {
					names << k
				}
			}
			names.sort()
			mut w := SftptW{}
			w.put_u8(104)
			w.put_u32(id)
			w.put_u32(u32(names.len))
			for k in names {
				n := sc.srv.fs[k] or { SftptNode{} }
				base := k[prefix.len..]
				w.put_str(base)
				w.put_str(base)
				w.b << sftpt_attrs(n)
			}
			sc.srv.mu.unlock()
			if names.len == 0 {
				return sftpt_status(id, 1, 'End of file')
			}
			return w.b
		}
		4 {
			hk := r.get_str()
			if hk !in sc.handles {
				return sftpt_status(id, 4, 'bad handle')
			}
			sc.handles.delete(hk)
			return sftpt_status(id, 0, 'OK')
		}
		3 {
			// OPEN
			p := sftpt_norm(r.get_str())
			flags := r.get_u32()
			existing := sc.node(p)
			if n := existing {
				if n.status != 0 {
					return sftpt_status(id, n.status, 'refused')
				}
				if n.kind == .dir {
					return sftpt_status(id, 3, 'Permission denied')
				}
			}
			if flags & 0x2 != 0 && sc.on_read_only(p) {
				return sftpt_status(id, 4, 'Failure')
			}
			if flags & 0x2 != 0 {
				if existing == none {
					if flags & 0x8 == 0 {
						return sftpt_status(id, 2, 'No such file')
					}
					parent := sc.node(sftpt_parent(p)) or {
						return sftpt_status(id, 2, 'No such file')
					}
					if parent.kind != .dir {
						return sftpt_status(id, 2, 'No such file')
					}
					sc.srv.mu.lock()
					sc.srv.fs[p] = SftptNode{
						kind:  .file
						mtime: time.now().unix()
					}
					sc.srv.mu.unlock()
				} else if flags & 0x20 != 0 {
					return sftpt_status(id, 11, 'File already exists')
				}
				if flags & 0x10 != 0 {
					sc.srv.mu.lock()
					mut n := sc.srv.fs[p] or { SftptNode{} }
					n.data = []u8{}
					sc.srv.fs[p] = n
					sc.srv.mu.unlock()
				}
			} else if existing == none {
				return sftpt_status(id, 2, 'No such file')
			}
			return sftpt_handle_reply(id, sc.new_handle(SftptHandle{
				path:    p
				writing: flags & 0x2 != 0
			}))
		}
		5 {
			// READ
			hk := r.get_str()
			off := r.get_u64()
			ln := r.get_u32()
			h := sc.handles[hk] or { return sftpt_status(id, 4, 'bad handle') }
			n := sc.node(h.path) or { return sftpt_status(id, 2, 'No such file') }
			if n.stall_at >= 0 && i64(off) >= n.stall_at {
				// the peer that stops sending: no answer, ever, until the
				// connection or the server goes away
				for !sc.srv.stopping {
					time.sleep(50 * time.millisecond)
				}
				return error('stopped')
			}
			if off >= u64(n.data.len) {
				return sftpt_status(id, 1, 'End of file')
			}
			mut end := off + u64(ln)
			if end > u64(n.data.len) {
				end = u64(n.data.len)
			}
			if n.stall_at >= 0 && end > u64(n.stall_at) {
				end = u64(n.stall_at)
			}
			if n.drop_at >= 0 && end > u64(n.drop_at) {
				// the connection cut mid-file, once: the octets before the
				// cut are delivered and the socket is closed
				sc.srv.mu.lock()
				mut nn := sc.srv.fs[h.path] or { SftptNode{} }
				nn.drop_at = -1
				sc.srv.fs[h.path] = nn
				sc.srv.mu.unlock()
				if u64(n.drop_at) > off {
					mut w := SftptW{}
					w.put_u8(103)
					w.put_u32(id)
					w.put_bytes(n.data[int(off)..int(n.drop_at)])
					mut framed := SftptW{}
					framed.put_bytes(w.b)
					sc.send_data(framed.b)!
				}
				return error('dropped')
			}
			mut w := SftptW{}
			w.put_u8(103)
			w.put_u32(id)
			w.put_bytes(n.data[int(off)..int(end)])
			return w.b
		}
		6 {
			// WRITE
			hk := r.get_str()
			off := r.get_u64()
			data := r.get_bytes()
			h := sc.handles[hk] or { return sftpt_status(id, 4, 'bad handle') }
			if !h.writing {
				return sftpt_status(id, 3, 'Permission denied')
			}
			sc.srv.mu.lock()
			mut n := sc.srv.fs[h.path] or {
				sc.srv.mu.unlock()
				return sftpt_status(id, 2, 'No such file')
			}
			need := int(off) + data.len
			if n.data.len < need {
				n.data << []u8{len: need - n.data.len}
			}
			for i, b in data {
				n.data[int(off) + i] = b
			}
			n.mtime = time.now().unix()
			sc.srv.fs[h.path] = n
			sc.srv.mu.unlock()
			return sftpt_status(id, 0, 'OK')
		}
		8 {
			hk := r.get_str()
			h := sc.handles[hk] or { return sftpt_status(id, 4, 'bad handle') }
			n := sc.node(h.path) or { return sftpt_status(id, 2, 'No such file') }
			mut w := SftptW{}
			w.put_u8(105)
			w.put_u32(id)
			w.b << sftpt_attrs(n)
			return w.b
		}
		9, 10 {
			return sftpt_status(id, 0, 'OK')
		}
		13, 15 {
			// REMOVE, RMDIR
			p := sftpt_norm(r.get_str())
			n := sc.node(p) or { return sftpt_status(id, 2, 'No such file') }
			if n.status != 0 {
				return sftpt_status(id, n.status, 'refused')
			}
			if sc.on_read_only(p) {
				return sftpt_status(id, 4, 'Failure')
			}
			if typ == 13 && n.kind == .dir {
				return sftpt_status(id, 4, 'is a directory')
			}
			if typ == 15 && n.kind != .dir {
				return sftpt_status(id, 4, 'not a directory')
			}
			sc.srv.mu.lock()
			if typ == 15 {
				prefix := p + '/'
				for k, _ in sc.srv.fs {
					if k.starts_with(prefix) {
						sc.srv.mu.unlock()
						return sftpt_status(id, 18, 'Directory not empty')
					}
				}
			}
			sc.srv.fs.delete(p)
			sc.srv.mu.unlock()
			return sftpt_status(id, 0, 'OK')
		}
		14 {
			// MKDIR
			p := sftpt_norm(r.get_str())
			if sc.on_read_only(p) {
				return sftpt_status(id, 4, 'Failure')
			}
			if _ := sc.node(p) {
				return sftpt_status(id, 11, 'File already exists')
			}
			parent := sc.node(sftpt_parent(p)) or { return sftpt_status(id, 2, 'No such file') }
			if parent.kind != .dir {
				return sftpt_status(id, 2, 'No such file')
			}
			sc.srv.mu.lock()
			sc.srv.fs[p] = SftptNode{
				kind:  .dir
				mtime: time.now().unix()
			}
			sc.srv.mu.unlock()
			return sftpt_status(id, 0, 'OK')
		}
		18 {
			// RENAME — never over an existing target
			from := sftpt_norm(r.get_str())
			to := sftpt_norm(r.get_str())
			n := sc.node(from) or { return sftpt_status(id, 2, 'No such file') }
			if n.status != 0 {
				return sftpt_status(id, n.status, 'refused')
			}
			if sc.on_read_only(from) || sc.on_read_only(to) {
				return sftpt_status(id, 4, 'Failure')
			}
			if _ := sc.node(to) {
				return sftpt_status(id, 11, 'File already exists')
			}
			sc.srv.mu.lock()
			sc.srv.fs.delete(from)
			sc.srv.fs[to] = n
			sc.srv.mu.unlock()
			return sftpt_status(id, 0, 'OK')
		}
		else {
			return sftpt_status(id, 8, 'Operation unsupported')
		}
	}
}
