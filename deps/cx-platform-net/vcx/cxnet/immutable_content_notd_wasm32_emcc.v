module cxnet

import cx
import crypto.sha256

// immutable_content_notd_wasm32_emcc.v — the serving half of
// `[immutable-content prefix= store=]` (http.md §14.5, cx-platform-net#22). The
// declaration half is immutable_content.v; this file needs WireResp, which only
// the real-socket listener builds.

// immutable_content_answer answers a request whose path lies under one of the
// service's `[immutable-content]` prefixes, or none for every other path (the
// resources answer those). It runs on the dispatch executor after the inbound
// limits, and evaluates nothing.
fn immutable_content_answer(specs []ImmutableContentSpec, method string, path string, wire_hdrs []WireHeader, defaults []cx.Attribute) ?WireResp {
	for spec in specs {
		if path.len <= spec.prefix.len + 1 || !path.starts_with(spec.prefix)
			|| path[spec.prefix.len] != `/` {
			continue
		}
		if method != 'GET' && method != 'HEAD' {
			w := mk_wire(405, defaults, 'method not allowed: ${method} ${path}\n')
			return WireResp{
				...w
				headers: immutable_content_with(w.headers, [
					WireHeader{
			name:  'Allow'
			value: 'GET, HEAD'
		},
				])
			}
		}
		hex, ctype := immutable_content_name(path[spec.prefix.len + 1..]) or {
			return mk_wire(404, defaults, 'not found: ${method} ${path}\n')
		}
		etag := '"${hex}"'
		headers := immutable_content_headers(defaults, ctype, etag)
		key := 'sha2-256:${hex}'
		if inm := immutable_content_if_none_match(wire_hdrs) {
			if immutable_content_etag_matches(inm, etag) {
				// a cache revalidating: the URL names the content, so holding it
				// is all a 304 has to know — no read, no rehash.
				held := cx_blob_source_read(spec.store, key, false) or {
					return immutable_content_failed(defaults, hex, err.msg())
				}
				if !held.found {
					return mk_wire(404, defaults, 'not found: ${method} ${path}\n')
				}
				return WireResp{
					status:    304
					headers:   headers
					no_length: true
				}
			}
		}
		got := cx_blob_source_read(spec.store, key, true) or {
			return immutable_content_failed(defaults, hex, err.msg())
		}
		if !got.found {
			return mk_wire(404, defaults, 'not found: ${method} ${path}\n')
		}
		// store.md §6.1's rehash, at the edge too: whatever the source, the
		// bytes on the wire are the bytes the URL names, or nothing is sent.
		sum := sha256.sum256(unsafe { got.bytes.str.vbytes(got.bytes.len) }).hex()
		if sum != hex {
			return immutable_content_failed(defaults, hex, 'the blob rehashes to ${sum}')
		}
		return WireResp{
			status:  200
			headers: headers
			body:    got.bytes
		}
	}
	return none
}

// immutable_content_failed — a source error or a rehash mismatch: 500, the
// reason on stderr, and none of the blob's bytes.
fn immutable_content_failed(defaults []cx.Attribute, hex string, why string) WireResp {
	eprintln('[immutable-content] sha2-256:${hex}: ${why} — answered 500')
	return mk_wire(500, defaults, 'blob sha2-256:${hex} failed verification\n')
}

// immutable_content_headers — the service's default headers, then the three
// the route owns (a default of the same name is replaced, never doubled) and
// X-Content-Type-Options: nosniff (the type is the table's, not a guess).
fn immutable_content_headers(defaults []cx.Attribute, ctype string, etag string) []WireHeader {
	mut base := []WireHeader{}
	for a in defaults {
		v := match a.value.kind() {
			.string_kind { a.value.string_value() }
			else { '' }
		}
		base << WireHeader{
			name:  a.name
			value: v
		}
	}
	return immutable_content_with(base, [
		WireHeader{
			name:  'Content-Type'
			value: ctype
		},
		WireHeader{
			name:  'ETag'
			value: etag
		},
		WireHeader{
			name:  'Cache-Control'
			value: immutable_content_cache_control
		},
		WireHeader{
			name:  'X-Content-Type-Options'
			value: 'nosniff'
		},
	])
}

// immutable_content_with — `base` without the names `own` sets, then `own`.
fn immutable_content_with(base []WireHeader, own []WireHeader) []WireHeader {
	mut out := []WireHeader{cap: base.len + own.len}
	for h in base {
		lo := h.name.to_lower()
		if own.any(it.name.to_lower() == lo) {
			continue
		}
		out << h
	}
	out << own
	return out
}

// immutable_content_if_none_match — the request's If-None-Match, or none.
fn immutable_content_if_none_match(hdrs []WireHeader) ?string {
	for h in hdrs {
		if h.name.len == 13 && h.name.to_lower() == 'if-none-match' {
			return h.value
		}
	}
	return none
}

// immutable_content_etag_matches — RFC 9110 §13.1.2: If-None-Match is `*` or
// a list of entity tags compared WEAKLY (a W/ prefix does not matter).
pub fn immutable_content_etag_matches(field string, etag string) bool {
	for raw in field.split(',') {
		t := raw.trim_space()
		if t == '*' {
			return true
		}
		tag := if t.starts_with('W/') { t[2..] } else { t }
		if tag == etag {
			return true
		}
	}
	return false
}
