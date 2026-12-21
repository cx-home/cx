@[has_globals]
module cxnet

import code {
	EvalError,
	MatchEnv,
	ResourceRecord,
	eval_node,
	scalar_to_text,
}
import cx

// IMMUTABLE CONTENT (http.md §14.5, cx-platform-net#22).
//
// A `[?http-service]` serves content-addressed blobs out of a store with one
// clause-child:
//
//   [immutable-content prefix='/media' store=$store]
//
// GET (and HEAD) <prefix>/<64 lowercase hex>.<ext> answers the blob whose key
// is `sha2-256:<hex>`, byte-exact, with Content-Type from the closed extension
// table below, ETag "<hex>" and Cache-Control: public, max-age=31536000,
// immutable; If-None-Match on that ETag is 304 with no body. The bytes are
// rehashed before they are served, so a blob that no longer matches its key is
// 500 and nothing of it leaves the server.
//
// LAYERING. The store is cx-platform-store's, and store pins net, never the
// reverse: net declares the BLOB SOURCE hook (a store element + key -> the
// bytes, or none) and the store registers it at init
// (register_blob_source_hook, the register_limits_journal_hook shape). A binary
// without a blob source refuses the clause by name at declaration.

// ImmutableContentSpec is one `[immutable-content prefix= store=]` clause.
pub struct ImmutableContentSpec {
pub:
	prefix string  // '/media' — starts with '/', no trailing '/'
	store  cx.Node // the store handle, evaluated once at declaration
}

// BlobFetch is a blob source's answer: `found` false when the source holds no
// blob at the key (404); `bytes` the blob's octets when `found` and the read
// asked for the body.
pub struct BlobFetch {
pub:
	found bool
	bytes string
}

// BlobSourceCheckFn validates a clause's store= value at declaration (an error
// refuses the declaration with its message).
pub type BlobSourceCheckFn = fn (source cx.Node) !

// BlobSourceReadFn reads the blob at `key` ('sha2-256:<hex>'). With `body`
// false it answers only whether the source holds it (no read). An error — the
// source's own integrity refusal, a closed store, an unreachable backend — is
// 500 and nothing is served.
pub type BlobSourceReadFn = fn (source cx.Node, key string, body bool) !BlobFetch

__global (
	cx_blob_source_check BlobSourceCheckFn
	cx_blob_source_read  BlobSourceReadFn
	cx_blob_source_wired bool
)

// register_blob_source_hook — installed once by cx-platform-store's registrar
// (store_ring2_register), before any listener exists.
pub fn register_blob_source_hook(check BlobSourceCheckFn, read BlobSourceReadFn) {
	cx_blob_source_check = check
	cx_blob_source_read = read
	cx_blob_source_wired = true
}

// blob_source_unwired — the refusal a binary without a blob source gives the
// clause: it names what is missing instead of serving nothing.
fn blob_source_unwired() string {
	return 'needs a blob source (cx-platform/store) in this binary — it holds the blobs'
}

// immutable_content_cache_control — every answer's Cache-Control: the URL
// names the content, so a cache may keep it for a year without asking.
pub const immutable_content_cache_control = 'public, max-age=31536000, immutable'

// immutable_content_type — the CLOSED extension table (http.md §14.5). An
// extension outside it is 404, never application/octet-stream: the route
// serves what an application put there to be displayed or downloaded, and a
// guessed type is how an upload becomes active content. `svg` is left out on
// purpose — an SVG can carry script, and these are served from the
// application's own origin.
pub fn immutable_content_type(ext string) ?string {
	return match ext {
		'webp' { 'image/webp' }
		'jpg', 'jpeg' { 'image/jpeg' }
		'png' { 'image/png' }
		'gif' { 'image/gif' }
		'avif' { 'image/avif' }
		'pdf' { 'application/pdf' }
		else { none }
	}
}

// immutable_content_name splits `<64 lowercase hex>.<ext>` into the hex and the
// Content-Type, or none when the name is not that shape or the extension is
// not in the table. Uppercase hex is refused: one content, one URL.
pub fn immutable_content_name(name string) ?(string, string) {
	if name.len < 66 || name[64] != `.` {
		return none
	}
	hex := name[..64]
	for c in hex {
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return none
		}
	}
	ctype := immutable_content_type(name[65..]) or { return none }
	return hex, ctype
}

// collect_immutable_content reads the `[immutable-content prefix= store=]`
// children. Each is refused (CXER0001) with an attribute other than the two,
// without store=, with a prefix that is not a literal path of at least one
// segment, with a prefix a second clause already takes, with a [resource]
// whose path lies under it (which would never be reached), on a service with
// no real-socket port, and when the binary has no blob source or the source
// refuses the store= value.
fn collect_immutable_content(d cx.ProgramDirective, resources []ResourceRecord, requested_port i64, mut env MatchEnv) ![]ImmutableContentSpec {
	mut out := []ImmutableContentSpec{}
	for s in d.slots() {
		if s.kind != .positional {
			continue
		}
		if s.value !is cx.ProgramLiteral {
			continue
		}
		lit := s.value as cx.ProgramLiteral
		if lit.kind != .cx_element || lit.name() != 'immutable-content' {
			continue
		}
		if lit.items().len > 0 {
			return immutable_content_refusal('takes prefix= and store= attributes and no children')
		}
		mut prefix := ''
		mut store := ?cx.Node(none)
		for a in lit.attrs() {
			match a.name {
				'prefix' {
					val := eval_node(a.value, mut env)!
					if val.is_scalar_node() {
						x := val.scalar_node().value
						prefix = if x.is_string() { x.string_value() } else { scalar_to_text(x) }
					}
				}
				'store' {
					store = eval_node(a.value, mut env)!
				}
				else {
					return immutable_content_refusal('takes prefix= and store= (got `${a.name}=`)')
				}
			}
		}
		for prefix.len > 1 && prefix.ends_with('/') {
			prefix = prefix[..prefix.len - 1]
		}
		if prefix.len < 2 || !prefix.starts_with('/') || prefix.contains_any('?#:*')
			|| prefix.contains('//') {
			return immutable_content_refusal("prefix= must be a literal path like '/media' (got `${prefix}`)")
		}
		st := store or {
			return immutable_content_refusal('needs store= (the store the blobs are read from)')
		}
		for o in out {
			if o.prefix == prefix {
				return immutable_content_refusal("takes prefix='${prefix}' twice")
			}
		}
		for r in resources {
			if r.path == prefix || r.path.starts_with(prefix + '/') {
				return immutable_content_refusal("prefix='${prefix}' takes the path of [resource [${r.method.to_lower()} '${r.path}']], which would never be reached")
			}
		}
		if requested_port <= 0 {
			return immutable_content_refusal('serves on the real-socket listener — declare port=')
		}
		if !cx_blob_source_wired {
			return immutable_content_refusal(blob_source_unwired())
		}
		cx_blob_source_check(st) or {
			return immutable_content_refusal('store=: ${err.msg()}')
		}
		out << ImmutableContentSpec{
			prefix: prefix
			store:  st
		}
	}
	return out
}

fn immutable_content_refusal(msg string) IError {
	return EvalError{
		code:    'cx-err:CXER0001'
		message: '[?http-service] [immutable-content] ${msg}'
	}
}
