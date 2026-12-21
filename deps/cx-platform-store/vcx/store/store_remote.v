@[has_globals]
module store
import code {
	HttpReqOpts,
	http_attr,
	http_body_octets,
	http_do_single,
	http_url_parts,
	mk_err,
}

// Remote byte-source backends for cx-platform/store (GH #91, Phase 0.5).
//
// A content-addressed Store opened against a remote URL scheme treats the
// remote as a key→object store: each doc is ONE object named by its SHA-256
// hash under a base prefix. Ops hit the network lazily per key (never load the
// whole store at open). All operations require the `net` capability (gated at
// open in stdlib_store.v).
//
//   s3://bucket/prefix/   — S3-compatible object store (AWS S3, MinIO, R2, B2,
//                           Wasabi). Full CRUD + list. AWS SigV4 request
//                           signing. Credentials + endpoint from the standard
//                           env chain (AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY
//                           / AWS_REGION / AWS_S3_ENDPOINT|AWS_ENDPOINT_URL).
//   cx-store:// (+xsp, +grpc(s)) — the store service wires.
//
// http(s), ftp(s), sftp, WebDAV, sqlite, postgres and mysql are not store
// locations (cx-platform-store#144): store_locations_144.v refuses them at
// open. A FILE at one of those places is cx-stdlib/io's (cx-private#2125).
//
// Transport is the in-module http client (http_do_single, stdlib_http.v); the
// SigV4 signing is cx-platform-net's (cxnet/s3_sigv4.v; DESIGN-2125 piece P4).

import cx
import cxnet
import os
import sync

// RemoteBackend is the network config pinned to one open remote Store handle.
@[heap]
struct RemoteBackend {
mut:
	scheme   string // 's3' | the service schemes
	// the service wires: host:port the client dials (cx-store://).
	base_url string
	// S3:
	endpoint string // 'scheme://host[:port]' — custom (MinIO/R2/…) or AWS-derived
	region   string
	bucket   string
	prefix   string // key prefix under the bucket; '' or 'p/'
	access   string
	secret   string
	// host_hdr is the exact Host header http_do_single will send for this
	// endpoint (the bare host, no port) — SigV4 must sign that exact value.
	host_hdr string
	// The service wires: the daemon's host + port, and the store-name (dir).
	host string
	port int
	dir  string // store-name path segment
	// TLS peer verification (https://, s3:// over https). Default true (verify
	// against the OS trust store); a store open-opt `tls-verify=false` accepts a
	// self-signed cert (dev / pinned-host testing only).
	tls_verify bool = true
	// cx-store:// store wire (#78): the http(s) base URL (scheme://host:port) the
	// Layer-1 ops POST to, the store-name (dir), and the Bearer token.
	bearer string
	// S3 (G1a): the client's XSP identity for the gRPC edge — did:key + its
	// 32-byte Ed25519 seed (resolved from open-opts xsp-did/xsp-seed-env).
	// Empty seed = anonymous (floor: data ops open, admin denied). Used to
	// sign each gRPC call's CxCall credential (grpc_call_auth_header).
	did  string
	seed []u8
	// #234.2: §5.3 capability discovery, populated by the store HTTP capability discovery at open.
	// wire_version is the server's advertised protocol semver (validated: the major
	// must match the client's supported major, else open fails); caps_encodings is
	// the server's advertised body encodings (drives cxbin-vs-cxd negotiation);
	// caps_discovered records that a live discovery round trip succeeded (so ops can
	// tell "validated compatible server" from "discovery was skipped/unreachable").
	wire_version    string
	caps_encodings  []string
	caps_discovered bool
	// cx-store(+xsp):// — the XSP store-profile client session (I5 stream 4
	// W6): one persistent, tenant-bound attach per open handle, created at
	// parse; identity (open-opts xsp-did/xsp-seed-env) is threaded in by
	// store_open_impl before the first op dials.
	xsp &XspClientSession = unsafe { nil }
}

// store_remote_active reports whether a MemStore is backed by a remote byte
// source (set at open). The op dispatcher routes through the network path then.
fn store_remote_active(ms &MemStore) bool {
	return ms.remote != unsafe { nil }
}

// ── URL parsing ──────────────────────────────────────────────────────────

// store_url_redact_userinfo masks the userinfo segment of a URL for LOG /
// BANNER output (#644): a `cx-store+http://<token>@host/…` mount printed
// verbatim leaks the bearer token into logs.
// `scheme://anything@rest` → `scheme://***@rest`; URLs without userinfo pass
// through unchanged. Only the authority's userinfo is considered — an `@`
// after the first `/` past the scheme is path data and left alone.
pub fn store_url_redact_userinfo(url string) string {
	scheme_end := url.index('://') or { return url }
	rest := url[scheme_end + 3..]
	authority_end := rest.index('/') or { rest.len }
	authority := rest[..authority_end]
	at := authority.last_index('@') or { return url }
	return url[..scheme_end + 3] + '***' + authority[at..] + rest[authority_end..]
}

// store_remote_parse builds a RemoteBackend from the open URL. S3 credentials
// and the (optional) custom endpoint come from the standard AWS env chain so a
// MinIO/R2/B2 deployment needs no code change. Returns an [err] node on a
// malformed URL or missing S3 credentials.
fn store_remote_parse(url string) (&RemoteBackend, cx.Node, bool) {
	scheme := store_url_scheme(url)
	match scheme {
		's3' {
			// s3://bucket/prefix...  → bucket + key prefix
			rest := url['s3://'.len..]
			mut bucket := rest
			mut prefix := ''
			if sl := rest.index('/') {
				bucket = rest[..sl]
				prefix = rest[sl + 1..]
			}
			if bucket == '' {
				return unsafe { nil }, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: s3 URL missing bucket: ${url}'), false
			}
			if prefix != '' && !prefix.ends_with('/') {
				prefix += '/'
			}
			region := store_env_or('AWS_REGION', store_env_or('AWS_DEFAULT_REGION', 'us-east-1'))
			access := store_env_or('AWS_ACCESS_KEY_ID', '')
			secret := store_env_or('AWS_SECRET_ACCESS_KEY', '')
			if access == '' || secret == '' {
				return unsafe { nil }, mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: s3 backend needs AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY (standard credential chain)'), false
			}
			mut endpoint := store_env_or('AWS_S3_ENDPOINT', store_env_or('AWS_ENDPOINT_URL_S3',
				store_env_or('AWS_ENDPOINT_URL', '')))
			if endpoint == '' {
				// AWS virtual-host-style endpoint.
				endpoint = 'https://${bucket}.s3.${region}.amazonaws.com'
			}
			if endpoint.ends_with('/') {
				endpoint = endpoint[..endpoint.len - 1]
			}
			_, ehost, _, _ := http_url_parts(endpoint + '/')
			rb := &RemoteBackend{
				scheme:   's3'
				endpoint: endpoint
				region:   region
				bucket:   bucket
				prefix:   prefix
				access:   access
				secret:   secret
				host_hdr: ehost
			}
			return rb, store_null(), true
		}
		'cx-store', 'cx-store+xsp' {
			// cx-store://host:port/store-name/ — THE store wire (store.md §2):
			// the XSP store profile over TLS. cx-store+xsp:// is the cleartext
			// sibling (loopback/dev — the +http of the profile era). No URL
			// userinfo: identity rides open-opts (xsp-did + xsp-seed-env, the
			// seed always via env), never a URL credential. The port is
			// REQUIRED — the profile listener has no registered default.
			rest := url[scheme.len + 3..] // strip '<scheme>://'
			mut authority := rest
			mut storename := ''
			if sl := rest.index('/') {
				authority = rest[..sl]
				storename = rest[sl + 1..].trim_right('/')
			}
			if authority.contains('@') {
				return unsafe { nil }, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: ${scheme}:// carries no URL userinfo — client identity rides open-opts (xsp-did + xsp-seed-env): ${store_url_redact_userinfo(url)}'), false
			}
			mut host := authority
			mut port := 0
			if colon := authority.last_index(':') {
				host = authority[..colon]
				port = authority[colon + 1..].int()
			}
			if host == '' || port <= 0 {
				return unsafe { nil }, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: ${scheme} URL needs host:port (the [xsp] listener address): ${url}'), false
			}
			tls := scheme == 'cx-store'
			rb := &RemoteBackend{
				scheme: scheme
				host:   host
				port:   port
				dir:    storename
				xsp:    &XspClientSession{
					mu:       sync.new_mutex()
					tls:      tls
					host:     host
					port:     port
					tenant:   storename
					endpoint: '${if tls { 'tls' } else { 'tcp' }}://${host}:${port}'
				}
			}
			return rb, store_null(), true
		}
		'cx-store+http', 'cx-store+https' {
			// RETIRED (stream-4 S3): the retired store data plane is gone. The store
			// service wire is the XSP store profile — cx-store:// (TLS) /
			// cx-store+xsp:// (cleartext dev) — or the gRPC edge
			// cx-store+grpc(s)://. Cutover-first: no dual-accept window.
			return unsafe { nil }, mk_err('cx-err:CXER1100',
				'E_STORE_UNRESOLVED_BACKEND: the ${scheme} scheme is retired with the retired store data plane — use cx-store:// (XSP store profile) or cx-store+grpc(s):// for ${url}'), false
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			// cx-store+grpc://[token@]host[:port]/store-name/  — the gRPC client
			// transport (the second listener `cx store-serve` exposes when
			// [grpc enabled=true]). Same URL shape + bearer + store-name routing as
			// the store wire; only the framing differs (HTTP/2 + protobuf). cx-store+grpc is
			// h2c cleartext (loopback/dev); cx-store+grpcs is HTTP/2 over TLS. The
			// store ops dispatch to the gRPC client driver (store_grpc_client.v),
			// which reuses the server's H2/HPACK/proto codec from the dialing side —
			// so client and server speak provably the same wire.
			tls := scheme == 'cx-store+grpcs'
			rest := url[scheme.len + 3..] // strip '<scheme>://'
			mut authority := rest
			mut storename := ''
			if sl := rest.index('/') {
				authority = rest[..sl]
				storename = rest[sl + 1..].trim_right('/')
			}
			mut bearer := ''
			mut hostport := authority
			if at := authority.last_index('@') {
				bearer = authority[..at]
				hostport = authority[at + 1..]
			}
			default_port := if tls { 443 } else { 80 }
			mut host := hostport
			mut port := default_port
			if colon := hostport.last_index(':') {
				host = hostport[..colon]
				port = hostport[colon + 1..].int()
				if port == 0 {
					port = default_port
				}
			}
			if host == '' {
				return unsafe { nil }, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: ${scheme} URL missing host: ${url}'), false
			}
			// TLS-on is derived from the scheme (cx-store+grpcs) at dial time, NOT a
			// field — tls_verify keeps its real meaning (peer-cert verification,
			// default true, overridable via open-opts).
			rb := &RemoteBackend{
				scheme:   scheme
				host:     host
				port:     port
				base_url: '${host}:${port}' // host:port for net_dial (no http(s):// prefix)
				dir:      storename
				bearer:   bearer
			}
			return rb, store_null(), true
		}
		else {
			return unsafe { nil }, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: ${url}'), false
		}
	}
}

// store_remote_is_grpc reports whether a backend uses the gRPC client transport.
fn store_remote_is_grpc(rb &RemoteBackend) bool {
	return rb.scheme == 'cx-store+grpc' || rb.scheme == 'cx-store+grpcs'
}

fn store_env_or(name string, deflt string) string {
	v := os.getenv(name)
	if v == '' {
		return deflt
	}
	return v
}

// store_remote_uses_path_style — a custom (non-AWS) endpoint uses path-style
// addressing (host/bucket/key); MinIO, R2 and friends require it.
fn store_remote_uses_path_style(rb &RemoteBackend) bool {
	return !rb.endpoint.contains('.amazonaws.com')
}

// store_remote_object_url builds the full object URL for an S3 key under the
// configured prefix; path-style for custom endpoints, virtual-host for AWS.
fn store_remote_object_url(rb &RemoteBackend, key string) string {
	full_key := rb.prefix + key
	if store_remote_uses_path_style(rb) {
		return '${rb.endpoint}/${rb.bucket}/${full_key}'
	}
	return '${rb.endpoint}/${full_key}'
}

// store_remote_canonical_uri is the SigV4 canonical (URI-encoded) path that
// matches the object URL — path-style includes /bucket, virtual-host does not.
fn store_remote_canonical_uri(rb &RemoteBackend, key string) string {
	full_key := rb.prefix + key
	if store_remote_uses_path_style(rb) {
		return '/${rb.bucket}/' + aws_uri_encode(full_key, false)
	}
	return '/' + aws_uri_encode(full_key, false)
}

// ── AWS SigV4 ──────────────────────────────────────────────────────────────
//
// The signing lives in cx-platform-net (vcx/cxnet/s3_sigv4.v; DESIGN-2125 §3.1,
// piece P4, https://github.com/cx-home/cx-private/issues/2125): io's s3://
// carrier, cx-platform/s3 and this substrate sign with the one implementation.
// The three names below stay this module's public surface (the SigV4 vectors
// of store_sigv4_test.v read them) and answer what cxnet's answer.

pub fn aws_uri_encode(s string, encode_slash bool) string {
	return cxnet.aws_uri_encode(s, encode_slash)
}

pub fn sigv4_signing_key(secret string, datestamp string, region string, service string) []u8 {
	return cxnet.sigv4_signing_key(secret, datestamp, region, service)
}

pub fn sigv4_sign(secret string, datestamp string, region string, service string, string_to_sign string) string {
	return cxnet.sigv4_sign(secret, datestamp, region, service, string_to_sign)
}

// s3_signed_headers builds the SigV4 Authorization + amz headers for one S3
// request and returns them as the extra-headers list for http_do_single. The
// signed header set is host;x-amz-content-sha256;x-amz-date; Host is added by
// http_do_single itself (bare host) and signed identically here.
fn s3_signed_headers(rb &RemoteBackend, method string, canonical_uri string, query string, body []u8, amzdate string, datestamp string) [][]string {
	return cxnet.sigv4_s3_headers(cxnet.SigV4Request{
		method:        method
		host:          rb.host_hdr
		canonical_uri: canonical_uri
		query:         query
		body:          body
		access:        rb.access
		secret:        rb.secret
		region:        rb.region
		amzdate:       amzdate
		datestamp:     datestamp
	})
}

fn amz_timestamps() (string, string) {
	return cxnet.amz_timestamps()
}

// ── transport: one HTTP exchange → (status, body, err?) ─────────────────────

struct RemoteResp {
	status int
	body   []u8
}

// remote_http extracts (status, body) from an http_do_single result, mapping a
// transport-level [err] to CXER1101 E_STORE_BACKEND_UNREACHABLE.
fn remote_http(method string, url string, headers [][]string, body []u8) (RemoteResp, cx.Node, bool) {
	opts := HttpReqOpts{
		follow_redirects: false
		tls_verify:       true
	}
	node := http_do_single(method, url, headers, body, opts)
	if node.is_element() {
		if node.element().name == 'err' {
			return RemoteResp{}, store_remote_unreachable(method, url, node.element()), false
		}
		if node.element().name == 'response' {
			st := http_attr(node.element(), 'status') or { '0' }
			return RemoteResp{
				status: st.int()
				body:   http_body_octets(node.element())
			}, store_null(), true
		}
	}
	return RemoteResp{}, mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${method} ${url}: malformed transport result'), false
}

fn store_remote_unreachable(method string, url string, errn cx.Element) cx.Node {
	mut detail := ''
	if c := http_attr(errn, 'code') {
		detail = c
	}
	// #655: carry the transport error's MESSAGE, not just its code — a §4.5
	// loopback deny (CXER4504) names the fix ("no admitting literal-IP/
	// localhost grant") only in its message, and the bare code cost the
	// reporter the diagnosis.
	if m := http_attr(errn, 'message') {
		if m != '' {
			detail += ': ${m}'
		}
	}
	return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${method} ${store_url_redact_userinfo(url)}: ${detail}')
}

// ── S3 object operations ─────────────────────────────────────────────────────

fn s3_object_op(rb &RemoteBackend, method string, key string, query string, body []u8) (RemoteResp, cx.Node, bool) {
	amzdate, datestamp := amz_timestamps()
	canonical_uri := store_remote_canonical_uri(rb, key)
	headers := s3_signed_headers(rb, method, canonical_uri, query, body, amzdate, datestamp)
	mut url := store_remote_object_url(rb, key)
	if query != '' {
		url += '?' + query
	}
	return remote_http(method, url, headers, body)
}

// s3_bucket_list_op signs a ListObjectsV2 request scoped to the key prefix.
fn s3_bucket_list_op(rb &RemoteBackend, continuation string) (RemoteResp, cx.Node, bool) {
	amzdate, datestamp := amz_timestamps()
	// Canonical query: params sorted by key, each URI-encoded (slash encoded).
	// Built directly in lexicographic key order (continuation-token < list-type
	// < prefix) to avoid a sort closure.
	mut params := [][]string{}
	if continuation != '' {
		params << ['continuation-token', continuation]
	}
	params << ['list-type', '2']
	params << ['prefix', rb.prefix]
	mut qs := []string{}
	for p in params {
		qs << '${aws_uri_encode(p[0], true)}=${aws_uri_encode(p[1], true)}'
	}
	query := qs.join('&')
	// Canonical URI for a bucket-scoped request.
	mut canonical_uri := '/'
	if store_remote_uses_path_style(rb) {
		canonical_uri = '/${rb.bucket}/'
	}
	headers := s3_signed_headers(rb, 'GET', canonical_uri, query, []u8{}, amzdate, datestamp)
	mut url := ''
	if store_remote_uses_path_style(rb) {
		url = '${rb.endpoint}/${rb.bucket}/?${query}'
	} else {
		url = '${rb.endpoint}/?${query}'
	}
	return remote_http('GET', url, headers, []u8{})
}

// ── backend-neutral op surface (called from the stdlib_store dispatcher) ─────

// store_remote_get fetches the doc text for `hash`. Returns (text, true) on a
// hit, ('', false, absent-node) for a 404, or an [err] node on transport fault.
fn store_remote_get(rb &RemoteBackend, hash string) (string, cx.Node, bool) {
	match rb.scheme {
		's3' {
			resp, errn, ok := s3_object_op(rb, 'GET', hash, '', []u8{})
			if !ok {
				return '', errn, false
			}
			if resp.status == 404 {
				return '', mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${hash}'), false
			}
			if resp.status != 200 {
				return '', store_remote_status_err('GET', hash, resp.status, resp.body), false
			}
			return resp.body.bytestr(), store_null(), true
		}
		'cx-store', 'cx-store+xsp' {
			return xsp_client_get(rb, hash)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_get(rb, hash)
		}
		else {
			return '', mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND'), false
		}
	}
}

// store_remote_blob_put / store_remote_blob_get — the F1' OPAQUE pair for
// the SERVICE wires (S6). The born-remote object backends (s3)
// never route here: their blob records persist through their own manifest
// sinks (the store_append path the F1' substrate work covered). The gRPC
// edge carries the pair since S6.5 (G13 parity; cxstore-grpc.md §2) —
// PutBlob/GetBlob, raw bytes byte-exact, CXER1121 absence identity.
fn store_remote_blob_put(rb &RemoteBackend, raw string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_put_blob(rb, raw)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_put_blob(rb, raw)
		}
		else {
			return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: blob routing for ${rb.scheme}')
		}
	}
}

fn store_remote_blob_get(rb &RemoteBackend, key string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_get_blob(rb, key)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_get_blob(rb, key)
		}
		else {
			return mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: blob routing for ${rb.scheme}')
		}
	}
}

fn store_remote_put(rb &RemoteBackend, hash string, text string) cx.Node {
	match rb.scheme {
		's3' {
			resp, errn, ok := s3_object_op(rb, 'PUT', hash, '', text.bytes())
			if !ok {
				return errn
			}
			if resp.status != 200 && resp.status != 201 {
				return store_remote_status_err('PUT', hash, resp.status, resp.body)
			}
			return store_null()
		}
		'cx-store', 'cx-store+xsp' {
			return xsp_client_put(rb, hash, text)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_put(rb, hash, text)
		}
		else {
			return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${rb.scheme}:// is a read-only byte source')
		}
	}
}

// store_remote_head_answer reads a HEAD's status three ways
// (cx-platform-store#120, the A5 rule): 200 present, 404 absent, anything
// else is not an answer — 401 / 403 CXER1131, 429 CXER1132, the rest CXER1101.
fn store_remote_head_answer(rb &RemoteBackend, hash string, status int) (bool, cx.Node, bool) {
	if status == 200 {
		return true, store_null(), true
	}
	if status == 404 {
		return false, store_null(), true
	}
	where := store_url_redact_userinfo(rb.base_url)
	if status == 401 || status == 403 {
		return false, mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: ${rb.scheme} source rejected HEAD ${hash} (status ${status}) at ${where}'), false
	}
	if status == 429 {
		return false, mk_err('cx-err:CXER1132', 'E_STORE_RATE_LIMIT: ${rb.scheme} source throttled HEAD ${hash} at ${where}'), false
	}
	return false, mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${rb.scheme} HEAD ${hash} failed (status ${status}) at ${where}'), false
}

fn store_remote_has(rb &RemoteBackend, hash string) (bool, cx.Node, bool) {
	match rb.scheme {
		's3' {
			resp, errn, ok := s3_object_op(rb, 'HEAD', hash, '', []u8{})
			if !ok {
				return false, errn, false
			}
			return store_remote_head_answer(rb, hash, resp.status)
		}
		'cx-store', 'cx-store+xsp' {
			return xsp_client_has(rb, hash)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_has(rb, hash)
		}
		else {
			return false, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND'), false
		}
	}
}

fn store_remote_delete(rb &RemoteBackend, hash string) (bool, cx.Node, bool) {
	match rb.scheme {
		's3' {
			resp, errn, ok := s3_object_op(rb, 'DELETE', hash, '', []u8{})
			if !ok {
				return false, errn, false
			}
			// S3 DELETE is 204 on success and also 204 for a missing key.
			deleted := resp.status == 200 || resp.status == 204
			return deleted, store_null(), true
		}
		'cx-store', 'cx-store+xsp' {
			return xsp_client_delete(rb, hash)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_delete(rb, hash)
		}
		else {
			return false, mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${rb.scheme}:// is a read-only byte source'), false
		}
	}
}

// store_remote_query routes a CXPath query to a remote backend. Only the store HTTP plane
// service tier (cx-store://) supports server-side query pushdown; every other
// remote byte-source backend (s3) has no query surface, so it
// returns CXER5012 E_XSP_STORE_UNSUPPORTED rather than silently scanning an
// empty local doc map (#119 — never a silent empty result).
fn store_remote_query(rb &RemoteBackend, cxpath string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_query(rb, cxpath)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_query(rb, cxpath)
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: query pushdown is not supported by the ${rb.scheme}:// backend')
		}
	}
}

// store_remote_iter routes a full-store iteration to a remote backend. The store wire
// service tier (cx-store://) has a dedicated server-side iter op (one round trip,
// server-authoritative order). Every other remote byte-source backend
// (s3) has no iter surface, so the generic list+get reassembly in
// the store-iter-docs builtin handles those — this dispatcher is consulted only
// for the cx-store scheme; a non-store-wire scheme returns CXER5012 so the caller falls
// back to the generic path rather than receiving a silent empty result.
fn store_remote_iter(rb &RemoteBackend) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_iter(rb)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_iter(rb)
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: server-side iter is not supported by the ${rb.scheme}:// backend')
		}
	}
}

// service_scheme reports whether a remote scheme is the store SERVICE tier
// (the XSP store profile or the gRPC edge) — the tier with server-side ops
// beyond the byte-source surface (iter/modify/query pushdown, the object
// wire, and the #248 admin plane). The transitional store HTTP tokens are
// RETIRED (stream-4 S3).
fn service_scheme(s string) bool {
	return s in ['cx-store', 'cx-store+xsp', 'cx-store+grpc', 'cx-store+grpcs']
}

// store_remote_admin routes an admin-plane op (#248 / the retired store protocol page §3.10–3.12: status /
// gc / mounts) to a remote backend. Only the store service tier has an admin
// plane; a byte-source backend (s3) returns CXER5012 honestly.
// The server enforces admin RBAC + tenant — a 401/403 surfaces as CXER1131.
fn store_remote_admin(rb &RemoteBackend, op string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_admin(rb, op)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_admin(rb, op)
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the admin plane (${op}) is not supported by the ${rb.scheme}:// backend')
		}
	}
}

// store_remote_modify routes a structural modify to a remote backend. Only the
// store service tier supports server-side modify pushdown; a plain byte-source
// backend (s3) exposes no modify surface, so it returns CXER5012
// E_XSP_STORE_UNSUPPORTED rather than silently failing.
fn store_remote_modify(rb &RemoteBackend, hash string, action_text string) cx.Node {
	match rb.scheme {
		'cx-store', 'cx-store+xsp' {
			return xsp_client_modify(rb, hash, action_text)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_modify(rb, hash, action_text)
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: modify pushdown is not supported by the ${rb.scheme}:// backend')
		}
	}
}

// store_remote_list enumerates doc hashes (64-hex object names under the
// prefix). Paginates via the ListObjectsV2 continuation token.
fn store_remote_list(rb &RemoteBackend) ([]string, cx.Node, bool) {
	match rb.scheme {
		's3' {
			mut out := []string{}
			mut token := ''
			for {
				resp, errn, ok := s3_bucket_list_op(rb, token)
				if !ok {
					return []string{}, errn, false
				}
				if resp.status != 200 {
					return []string{}, store_remote_status_err('GET', 'list', resp.status, resp.body), false
				}
				xml := resp.body.bytestr()
				for k in s3_extract_keys(xml) {
					mut name := k
					if rb.prefix != '' && name.starts_with(rb.prefix) {
						name = name[rb.prefix.len..]
					}
					if store_is_doc_hash(name) {
						out << name
					}
				}
				token = s3_extract_tag(xml, 'NextContinuationToken')
				if token == '' || !xml.contains('<IsTruncated>true</IsTruncated>') {
					break
				}
			}
			return out, store_null(), true
		}
		'cx-store', 'cx-store+xsp' {
			return xsp_client_list(rb)
		}
		'cx-store+grpc', 'cx-store+grpcs' {
			return grpc_client_list(rb)
		}
		else {
			return []string{}, mk_err('cx-err:CXER1100', 'E_STORE_UNRESOLVED_BACKEND: list-docs is not supported on ${rb.scheme}://'), false
		}
	}
}

fn store_remote_status_err(method string, key string, status int, body []u8) cx.Node {
	if status == 403 || status == 401 {
		return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: ${method} ${key}: HTTP ${status}')
	}
	if status == 429 || status == 503 {
		return mk_err('cx-err:CXER1132', 'E_STORE_RATE_LIMIT: ${method} ${key}: HTTP ${status}')
	}
	return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${method} ${key}: HTTP ${status}: ${body.bytestr()#[..256]}')
}

// store_is_doc_hash — a stored doc object is named by its SELF-DESCRIBING
// tagged address (I1 stream 19: `<algo>:<lowercase-hex>`, registry-
// validated); the list filter excludes any non-doc objects sharing the
// prefix. Bare hex is not an address any more.
fn store_is_doc_hash(s string) bool {
	_, _ := cx.cx_parse_tagged_address(s) or { return false }
	return true
}

// s3_extract_keys pulls every <Key>…</Key> from a ListObjectsV2 XML body.
fn s3_extract_keys(xml string) []string {
	mut out := []string{}
	mut i := 0
	for {
		open := xml.index_after('<Key>', i) or { break }
		start := open + '<Key>'.len
		end := xml.index_after('</Key>', start) or { break }
		out << xml_unescape(xml[start..end])
		i = end + '</Key>'.len
	}
	return out
}

fn s3_extract_tag(xml string, tag string) string {
	open := xml.index('<${tag}>') or { return '' }
	start := open + tag.len + 2
	end := xml.index_after('</${tag}>', start) or { return '' }
	return xml_unescape(xml[start..end])
}

fn xml_unescape(s string) string {
	return s.replace('&amp;', '&').replace('&lt;', '<').replace('&gt;', '>').replace('&quot;', '"').replace('&apos;', "'")
}
