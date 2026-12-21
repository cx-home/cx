@[has_globals]
module cxnet

import code { IoAddr, IoBinding, IoFail }
import encoding.base64

// io_carrier_common.v — what the remote carriers of io's address surface
// share (DESIGN-2125 §3.1 / §3.3 / §3.5, pieces P2..P4;
// https://github.com/cx-home/cx-private/issues/2125). The seam itself — IoAddr,
// IoEntry, IoFail, IoCond, IoBinding, IoCarrier, io_register_carrier — is
// core's (cx-core-code vcx/code/io_addr.v); this file holds the carriers'
// side of it: the class names, the root rule, and the one place a binding's
// HANDLES become values.

// §3.5's classes, one per situation (code.io_fail_classes).
pub const io_class_not_found = 'not-found'
pub const io_class_permission = 'permission'
pub const io_class_exists = 'exists'
pub const io_class_unsupported = 'unsupported'
pub const io_class_read_only = 'read-only'
pub const io_class_unreachable = 'unreachable'
pub const io_class_changed = 'changed'
pub const io_class_unbound = 'unbound'
pub const io_class_auth = 'auth'
pub const io_class_busy = 'busy'
pub const io_class_bound = 'bound'
pub const io_class_escape = 'escape'
pub const io_class_not_empty = 'not-empty'

fn io_fail(class string, cause string, message string) IError {
	return IoFail{
		class:   class
		cause:   cause
		message: message
	}
}

// ── bound values ─────────────────────────────────────────────────────────
//
// A binding keeps no credential in clear (§3.3; connector.md §4.2): io:bind
// keeps each `[?secret]` value in core's registry, keyed by the binding, and
// a carrier reads it with core's consuming read code.io_binding_value — at
// the dial and nowhere else, holding it no longer than the session's open.
// Nothing bound, no session: the dial is refused E_IO_UNBOUND, never opened
// without the credential. known-hosts rows are plain public data, read with
// the same call from the binding's own rows.

// IoHostKey — one known-hosts row
pub struct IoHostKey {
pub:
	host        string
	port        int
	algorithm   string
	fingerprint string // sha2-256:<hex>
}

// io_binding_known_hosts — the binding's known-hosts rows (io:bind's
// `known-hosts:` text): one row a line, `host port algorithm fingerprint` (port 0 or
// `*` = any port of the host); blank lines and `#` lines are skipped.
fn io_binding_known_hosts(b IoBinding) []IoHostKey {
	text := code.io_binding_value(b, 'known-hosts') or { return [] }
	mut out := []IoHostKey{}
	for line in text.split_into_lines() {
		l := line.trim_space()
		if l == '' || l.starts_with('#') {
			continue
		}
		f := l.fields()
		if f.len < 4 {
			continue
		}
		out << IoHostKey{
			host:        f[0].to_lower()
			port:        if f[1] == '*' { 0 } else { f[1].int() }
			algorithm:   f[2]
			fingerprint: f[3]
		}
	}
	return out
}

// io_host_key_fingerprint_matches — whether a known-hosts row's fingerprint
// names this host key's SHA-256 digest, in either spelling: cx's
// `sha2-256:<hex>` or OpenSSH's `SHA256:<base64, unpadded>` (what
// `ssh-keygen -lf` prints; a padded one is read the same).
pub fn io_host_key_fingerprint_matches(want string, digest []u8) bool {
	if want == 'sha2-256:' + digest.hex() {
		return true
	}
	if want.starts_with('SHA256:') {
		return want['SHA256:'.len..].trim_right('=') == base64.encode(digest).trim_right('=')
	}
	return false
}

// io_binding_row — a setting of the bind call (`rows`), '' when absent
fn io_binding_row(b IoBinding, key string) string {
	return b.rows[key] or { '' }
}

fn io_binding_timeout_ms(b IoBinding) int {
	t := io_binding_row(b, 'timeout-ms').int()
	return if t > 0 { t } else { 30000 }
}

// io_carrier_path — the address's path on the peer, normalised; a path that
// climbs out of the binding's root (the prefix's path, '/' for none) is
// E_IO_ESCAPE (file_surface.md §2.1: nothing resolves outside the root).
pub fn io_carrier_path(a IoAddr, b IoBinding) !string {
	mut parts := []string{}
	for seg in a.path.split('/') {
		if seg == '' || seg == '.' {
			continue
		}
		if seg == '..' {
			if parts.len == 0 {
				return io_fail(io_class_escape, '', '${a.path} climbs above the root')
			}
			parts.delete_last()
			continue
		}
		parts << seg
	}
	p := '/' + parts.join('/')
	root := io_binding_root(b)
	if root != '/' && p != root && !p.starts_with(root + '/') {
		return io_fail(io_class_escape, '', '${p} is outside the bound root ${root}')
	}
	return p
}

// io_binding_root — the path part of the binding's prefix
// (`sftp://h/srv/drop/` → `/srv/drop`), '/' when there is none.
pub fn io_binding_root(b IoBinding) string {
	if b.prefix == '' {
		return '/'
	}
	i := b.prefix.index('://') or { return '/' }
	rest := b.prefix[i + 3..]
	j := rest.index('/') or { return '/' }
	r := rest[j..].trim_right('/')
	return if r == '' { '/' } else { r }
}

fn io_parent(p string) string {
	i := p.last_index('/') or { return '/' }
	return if i == 0 { '/' } else { p[..i] }
}

fn io_base(p string) string {
	i := p.last_index('/') or { return p }
	return p[i + 1..]
}
