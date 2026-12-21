@[has_globals]
module code

import cx

// io_addr.v — the address seam of cx-stdlib/io (io.md "Addresses";
// https://github.com/cx-home/cx-private/issues/2125, DESIGN-2125 §3.1).
//
// An argument of an io call that starts with one of the closed scheme set
// (io_addr_schemes) is an ADDRESS; anything else is a local path exactly as
// before. The dispatcher parses the address, picks the CARRIER registered for
// its scheme, and maps the carrier's failure CLASS to the one io code of that
// situation (io_class_code), the carrier's own code riding along as cause=.
//
// Core registers the local carrier (plain paths and file://). Every other
// scheme is carried by a module outside core — cx-platform-net registers
// sftp / ftp / ftps / http / https / s3 at start through io_register_carrier —
// and a build without that module answers CXER3412 for the scheme.
//
// This file is profile-invariant: it names no os call, so every profile
// (embed, wasm) compiles the seam and a carrier module can be built against it.

// IoAddr — a parsed address. It never carries a credential: a password in an
// address is refused (CXER6310) and a user name moves to the binding.
pub struct IoAddr {
pub:
	scheme string // one of io_addr_schemes; 'file' for a local path
	host   string // the host (s3: the bucket); '' for a local path
	port   int    // 0 = the scheme's default
	path   string // percent-decoded; '/'-rooted for every remote scheme
}

// IoEntry — one file as a carrier reports it (stat, list, the answer of a write).
pub struct IoEntry {
pub:
	name     string // the last segment of the path
	kind     string // 'file' | 'directory' | 'symlink' | 'other'
	size     i64
	modified string // ISO-8601 UTC, '' when the peer has none
	version  string // opaque token: equal tokens = the same content; '' = none
}

// IoFail — a carrier's failure. `class` is one of io_fail_classes; `cause` is
// the carrier's own code (an errno name, a CXER of the module, an HTTP status)
// and is kept on the io error as cause=. A carrier answers it as its error:
// `return IoFail{class: 'not-found', cause: 'CXER6708', message: '…'}`.
pub struct IoFail {
	Error
pub:
	class   string
	cause   string
	message string
}

pub fn (f IoFail) msg() string {
	return f.message
}

// io_fail_classes — the closed set of failure classes (DESIGN-2125 §3.5).
pub const io_fail_classes = ['not-found', 'permission', 'exists', 'unsupported', 'read-only',
	'unreachable', 'changed', 'unbound', 'auth', 'busy', 'bound', 'escape', 'not-empty',
	'is-directory', 'not-directory', 'encoding', 'os']

// IoCond — the precondition of a write.
//   kind 'any'            create or replace
//   kind 'must-not-exist' create only (exists -> class 'exists')
//   kind 'must-exist'     replace only (absent -> class 'not-found')
//   kind 'version'        replace only if the file's version is still `version`
//                         (absent -> 'not-found', different -> 'changed')
pub struct IoCond {
pub:
	kind    string = 'any'
	version string
}

// IoBinding — how to reach a place, said once for an address prefix
// (io:bind; DESIGN-2125 §3.3). Every value is a marker or a setting, never a
// secret in clear: `auth` is 'bound' when a credential is bound and '' when
// none is, and a carrier reads the value itself — at its effect point and
// nowhere else — with io_binding_value(b, 'auth').
// `rows` keeps every key of the bind call as given, for a carrier's own keys.
pub struct IoBinding {
pub:
	prefix      string // the bound root: an address prefix ('' = no binding)
	user        string // the user name (from the binding, else the address's user@)
	auth        string // a credential handle
	known_hosts string // a host-key rows handle (sftp)
	tls         string // the TLS posture ('' = the default: verify)
	region      string // s3
	endpoint    string // s3: a path-style endpoint; '' = the AWS default
	rows        map[string]string
}

// IoCarrier — one protocol's file surface. Every method answers IoFail as its
// error. `read` with limit < 0 reads to the end.
pub interface IoCarrier {
	stat(a IoAddr, b IoBinding) !IoEntry
	read(a IoAddr, b IoBinding, offset i64, limit i64) ![]u8
	write(a IoAddr, b IoBinding, data []u8, cond IoCond) !IoEntry
	append(a IoAddr, b IoBinding, data []u8) !IoEntry
	remove(a IoAddr, b IoBinding) !
	rename(from IoAddr, to IoAddr, b IoBinding) !
	list(a IoAddr, b IoBinding) ![]IoEntry
	mkdir(a IoAddr, b IoBinding) !
}

// io_carriers_pack — the Ring-2 pack that installs the remote carriers
// (cx-platform-net's io_carriers_install, claimed by the io family): cx build
// links it for a closure naming io, and it is no product — it validates no
// document and reads no codec — so it does not count among the packs that
// link the schema validator and every codec (cx-private#2125 P10X)
pub const io_carriers_pack = 'io-carriers'

// io_addr_schemes — the closed scheme set. Order is the parse order.
pub const io_addr_schemes = ['file', 'http', 'https', 'ftp', 'ftps', 'sftp', 's3']

__global (
	g_io_carriers      map[string]IoCarrier
	g_io_carrier_names []string
	g_io_bindings      []IoBinding
)

// io_register_carrier installs the carrier of `scheme` (one of
// io_addr_schemes). A second registration replaces the first. Called at
// start, before any program runs.
pub fn io_register_carrier(scheme string, c IoCarrier) {
	if scheme !in io_addr_schemes {
		panic('io_register_carrier: ${scheme} is not in the closed scheme set')
	}
	if scheme !in g_io_carrier_names {
		g_io_carrier_names << scheme
	}
	g_io_carriers[scheme] = c
}

// io_carrier_for answers the carrier registered for `scheme`, or none.
pub fn io_carrier_for(scheme string) ?IoCarrier {
	if scheme !in g_io_carrier_names {
		return none
	}
	return g_io_carriers[scheme] or { return none }
}

// io_carried_schemes lists the schemes this build carries.
pub fn io_carried_schemes() []string {
	return g_io_carrier_names.clone()
}

// io_is_address reports whether `s` is spelled as an address: one of the
// closed schemes followed by `://`. Anything else is a local path.
pub fn io_is_address(s string) bool {
	i := s.index('://') or { return false }
	if i < 1 || i > 5 {
		return false
	}
	return s[..i] in io_addr_schemes
}

// io_addr_parse parses an address (io_is_address must hold). It answers an
// IoFail of class 'auth' with cause CXER6310 for a password in the address,
// and of class 'unsupported' for a malformed one. The user name of a
// `user@host` authority is answered second; the binding carries it on.
pub fn io_addr_parse(s string) !(IoAddr, string) {
	i := s.index('://') or { return IoFail{
		class:   'unsupported'
		cause:   'parse'
		message: 'not an address: ${s}'
	} }
	scheme := s[..i]
	if scheme !in io_addr_schemes {
		return IoFail{
			class:   'unsupported'
			cause:   'scheme'
			message: 'no such scheme: ${scheme}'
		}
	}
	rest := s[i + 3..]
	slash := rest.index('/') or { rest.len }
	mut authority := rest[..slash]
	raw_path := if slash < rest.len { rest[slash..] } else { '/' }
	mut user := ''
	if at := authority.last_index('@') {
		userinfo := authority[..at]
		authority = authority[at + 1..]
		if userinfo.contains(':') {
			// the address says where, never with what (DESIGN-2125 §3.2)
			return IoFail{
				class:   'auth'
				cause:   'CXER6310'
				message: 'a password inside an address is refused (${scheme}://…@${authority}); bind a credential handle with io:bind'
			}
		}
		user = io_addr_pct_decode(userinfo)
	}
	mut host := authority
	mut port := 0
	if authority.starts_with('[') {
		// [v6]:port
		close := authority.index(']') or {
			return IoFail{
				class:   'unsupported'
				cause:   'parse'
				message: 'malformed host in ${s}'
			}
		}
		host = authority[1..close]
		tail := authority[close + 1..]
		if tail.starts_with(':') {
			port = io_addr_port(tail[1..]) or {
				return IoFail{
					class:   'unsupported'
					cause:   'parse'
					message: 'malformed port in ${s}'
				}
			}
		}
	} else if c := authority.last_index(':') {
		host = authority[..c]
		port = io_addr_port(authority[c + 1..]) or {
			return IoFail{
				class:   'unsupported'
				cause:   'parse'
				message: 'malformed port in ${s}'
			}
		}
	}
	host = host.to_lower()
	if scheme == 'file' {
		// file:///abs and file://localhost/abs are local; any other host is not
		// a local file (RFC 8089 §2): this build carries no remote file:.
		if host != '' && host != 'localhost' {
			return IoFail{
				class:   'unsupported'
				cause:   'file-host'
				message: 'file:// with a host (${host}) is not a local file'
			}
		}
		host = ''
	} else if host == '' {
		return IoFail{
			class:   'unsupported'
			cause:   'parse'
			message: 'an ${scheme} address needs a host: ${s}'
		}
	}
	// a query or fragment is not part of a file address
	mut p := raw_path
	if q := p.index('?') {
		p = p[..q]
	}
	if h := p.index('#') {
		p = p[..h]
	}
	return IoAddr{
		scheme: scheme
		host:   host
		port:   port
		path:   io_addr_pct_decode(p)
	}, user
}

fn io_addr_port(s string) ?int {
	if s == '' {
		return 0
	}
	for c in s {
		if c < `0` || c > `9` {
			return none
		}
	}
	n := s.int()
	if n < 1 || n > 65535 {
		return none
	}
	return n
}

fn io_addr_hex(c u8) int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return -1
}

// io_addr_pct_decode decodes %XX; a malformed escape stays as written.
pub fn io_addr_pct_decode(s string) string {
	if !s.contains('%') {
		return s
	}
	mut out := []u8{cap: s.len}
	mut i := 0
	for i < s.len {
		if s[i] == `%` && i + 2 < s.len {
			hi := io_addr_hex(s[i + 1])
			lo := io_addr_hex(s[i + 2])
			if hi >= 0 && lo >= 0 {
				out << u8(hi * 16 + lo)
				i += 3
				continue
			}
		}
		out << s[i]
		i++
	}
	return out.bytestr()
}

// io_addr_string spells an address back (no credential: there is none).
pub fn io_addr_string(a IoAddr) string {
	if a.scheme == 'file' {
		return 'file://${a.path}'
	}
	h := if a.host.contains(':') { '[${a.host}]' } else { a.host }
	pt := if a.port > 0 { ':${a.port}' } else { '' }
	return '${a.scheme}://${h}${pt}${a.path}'
}

// io_bind installs a binding for an address prefix (io:bind). A later bind of
// the same prefix replaces the earlier one.
pub fn io_bind(b IoBinding) {
	for i, x in g_io_bindings {
		if x.prefix == b.prefix {
			g_io_bindings[i] = b
			return
		}
	}
	g_io_bindings << b
}

// io_binding_for answers the binding of the longest bound prefix the address
// spelling `s` starts with; a prefix matches only at a '/' boundary (or
// exactly), so `sftp://h/srv/in` never binds `sftp://h/srv/inbox`.
pub fn io_binding_for(s string) ?IoBinding {
	mut best := -1
	for i, b in g_io_bindings {
		if !s.starts_with(b.prefix) {
			continue
		}
		if s.len != b.prefix.len && !b.prefix.ends_with('/') && s[b.prefix.len] != `/` {
			continue
		}
		if best < 0 || b.prefix.len > g_io_bindings[best].prefix.len {
			best = i
		}
	}
	if best < 0 {
		return none
	}
	return g_io_bindings[best]
}

// io_binding_credential_fields — the binding keys that carry a credential. A
// value under one of them is a `[?secret]` value or it is refused where it
// enters (io:bind; the rule of a password inside an address, CXER6310): the
// address says where and the binding says with what, and neither holds a
// secret in clear.
pub const io_binding_credential_fields = ['auth', 'password', 'passphrase', 'secret']

__global (
	// the bound `[?secret]` values, keyed by io_binding_value_key(prefix, field).
	// They live here and never in IoBinding's string fields, so a binding that
	// is printed, compared or copied carries no credential.
	g_io_binding_secrets map[string]cx.Node
)

fn io_binding_value_key(prefix string, field string) string {
	return '${prefix}\n${field}'
}

// io_bind_secret keeps a `[?secret]` value for one field of a prefix's
// binding (io:bind). The wrapper is kept as given; only io_binding_value
// reads beneath it.
pub fn io_bind_secret(prefix string, field string, v cx.Node) {
	g_io_binding_secrets[io_binding_value_key(prefix, field)] = v
}

// io_bind_forget drops every kept value of a prefix — a re-bind starts clean,
// so a credential of the earlier binding never outlives it.
pub fn io_bind_forget(prefix string) {
	lead := '${prefix}\n'
	mut gone := []string{}
	for k, _ in g_io_binding_secrets {
		if k.starts_with(lead) {
			gone << k
		}
	}
	for k in gone {
		g_io_binding_secrets.delete(k)
	}
}

// io_binding_has answers whether `field` has a bound value, without reading it.
pub fn io_binding_has(b IoBinding, field string) bool {
	if b.prefix == '' {
		return false
	}
	if io_binding_value_key(b.prefix, field) in g_io_binding_secrets {
		return true
	}
	return field !in io_binding_credential_fields && (b.rows[field] or { '' }) != ''
}

// io_binding_value is the CONSUMING read a carrier makes at its effect point
// (DESIGN-2125 seam ruling 1): the value bound under `field` for this binding
// — a credential from beneath its `[?secret]` wrapper (secret_consume: the
// carrier writes it onto the wire and never hands it back to a program), a
// plain setting (known-hosts rows, a region) from the binding's own rows.
// Absent, it answers IoFail of class 'unbound'. No failure of this function
// carries a bound value in its message.
pub fn io_binding_value(b IoBinding, field string) !string {
	if b.prefix == '' {
		return IoFail{
			class:   'unbound'
			cause:   'binding'
			message: 'no binding: ${field} is not bound'
		}
	}
	if w := g_io_binding_secrets[io_binding_value_key(b.prefix, field)] {
		inner := secret_consume(w) or { w }
		if inner.is_scalar_node() {
			v := inner.scalar_value()
			if v.is_string() {
				return scalar_text(inner, v)
			}
		}
		// a bare word ([?secret pw]) evaluates to a text node, the same
		// octets as the quoted spelling — one credential, either way
		if inner.is_text_node() {
			return inner.text_node().value
		}
		return IoFail{
			class:   'auth'
			cause:   'binding'
			message: '${field} bound for ${b.prefix} is not a string value'
		}
	}
	if field !in io_binding_credential_fields {
		v := b.rows[field] or { '' }
		if v != '' {
			return v
		}
	}
	return IoFail{
		class:   'unbound'
		cause:   'binding'
		message: 'no ${field} bound for ${b.prefix}'
	}
}

// io_class_code maps a failure class to the one io code of its situation
// (io.md §5; DESIGN-2125 §3.5).
pub fn io_class_code(class string) (string, string) {
	return match class {
		'not-found' { 'CXER3401', 'E_IO_NOT_FOUND' }
		'permission' { 'CXER3402', 'E_IO_PERMISSION_DENIED' }
		'exists' { 'CXER3403', 'E_IO_ALREADY_EXISTS' }
		'not-directory' { 'CXER3404', 'E_IO_NOT_A_DIRECTORY' }
		'is-directory' { 'CXER3405', 'E_IO_IS_A_DIRECTORY' }
		'unsupported' { 'CXER3412', 'E_IO_UNSUPPORTED' }
		'encoding' { 'CXER3400', 'E_IO_ENCODING_INVALID' }
		'read-only' { 'CXER3415', 'E_IO_READ_ONLY' }
		'unreachable' { 'CXER3416', 'E_IO_UNREACHABLE' }
		'changed' { 'CXER3417', 'E_IO_CHANGED' }
		'unbound' { 'CXER3418', 'E_IO_UNBOUND' }
		'auth' { 'CXER3419', 'E_IO_AUTH' }
		'busy' { 'CXER3420', 'E_IO_BUSY' }
		'bound' { 'CXER3421', 'E_IO_BOUND' }
		'escape' { 'CXER3422', 'E_IO_ESCAPE' }
		'not-empty' { 'CXER3423', 'E_IO_NOT_EMPTY' }
		else { 'CXER3414', 'E_IO_OS' }
	}
}

// io_fail_err turns a carrier failure into the io error value: the class's
// code, the op and the address in the message, the carrier's code as cause=.
// A failure that is not an IoFail is the 'os' class.
pub fn io_fail_err(op string, where string, e IError) cx.Node {
	if e is IoFail {
		// a password in the address keeps the connector credential code
		if e.class == 'auth' && e.cause == 'CXER6310' {
			return mk_err('cx-err:CXER6310', 'E_CONNECTOR_CREDENTIAL_INLINE: ${op}: ${e.message}')
		}
		ecode, nm := io_class_code(e.class)
		if e.cause == '' {
			return mk_err('cx-err:${ecode}', '${nm}: ${op} ${where}: ${e.message}')
		}
		return mk_err_attrs('cx-err:${ecode}', '${nm}: ${op} ${where}: ${e.message}', [
			cx.Attribute{
				name:  'cause'
				value: cx.sv_of(e.cause)
			},
		])
	}
	return mk_err('cx-err:CXER3414', 'E_IO_OS: ${op} ${where}: ${e.msg()}')
}
