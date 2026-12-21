module identity
import code {
	arg_string,
	crypto_string_node,
	did_split,
	http_body_text_impl,
	http_request_verb,
	is_err_value,
	json_do_parse,
	mk_attr,
	mk_elem,
	mk_err,
}

import cx

// stdlib_did_web.v — the ONE did verb that dials (RULED: RS-14,
// ledger/rulings_2026_09_22_repo_split_followups.md; spec
// spec/03-approved/platform/did-web.md).
//
// `did:key` and `did:peer` are self-describing and resolve offline, so the
// whole of `cx-stdlib/did` is Ring 1. `did:web` resolves by fetching
// `https://<domain>/…/did.json` over the HTTP client, which is a socket, so
// by the membership test (cx_partition.md §10) it is not Ring 1 and it does
// not get to sit inside a Ring-1 module as a verb that only sometimes
// resolves — the `io:watch` misfiling RS-5 corrected. It is this module:
// `[?lib 'cx-platform/did-web']`, one verb, `resolve`.
//
// `[$did:resolve]` on a `did:web` from Ring 1 refuses with
// CXER-DID-WEB-ELSEWHERE and names this module in its message.

// did_web_url maps a did:web identifier to its did.json URL (§5).
//
// The method percent-encodes a PORT in the domain segment
// (`did:web:127.0.0.1%3A8443` → `https://127.0.0.1:8443/.well-known/did.json`,
// the W3C did:web method specification; did-web-003): the colon that
// separates path segments is the method's own, so the port's colon has to be
// escaped, and it is decoded here, in the authority only (RULED: XCO-4, FIX-1).
fn did_web_url(id string) string {
	segs := id.split(':')
	domain := segs[0].replace('%3A', ':').replace('%3a', ':')
	if segs.len == 1 {
		return 'https://${domain}/.well-known/did.json'
	}
	return 'https://${domain}/' + segs[1..].join('/') + '/did.json'
}

// did_web_strings reads a sequence or array of strings (trust-domains); none
// when any item is not a string.
fn did_web_strings(n cx.Node) ?[]string {
	// a runtime sequence or array is a SequenceNode or a marker element
	// (`__cx_seq__` / `__cx_arr__`), as crypto_node_str_list reads them.
	items := if n.is_sequence_node() {
		n.sequence_node().items
	} else if n.is_array_node() {
		n.array_node().items
	} else if n.is_element() && n.element().name in ['__cx_seq__', '__cx_arr__', ''] {
		n.element().items
	} else {
		[n]
	}
	mut out := []string{}
	for it in items {
		out << arg_string(it) or { return none }
	}
	return out
}

// did_web_resolve performs the real HTTPS GET + parse + id-validation
// (did-web.md §3; did.md §5 is the DID-side statement of the same lanes).
fn did_web_resolve(did string, id string, opts cx.Node) cx.Node {
	url := did_web_url(id)
	// did-web.md §3: `opts` carries `timeout`, `http-client` and
	// `trust-domains`, and no other key (an options map's key set is closed,
	// stdlib README §4.1). The trust-domains allow-list is checked BEFORE any
	// fetch: an untrusted domain is never dialled (cx-platform-identity#2).
	mut http_opts := []cx.MapEntry{}
	if opts.is_map_node() {
		for e in opts.map_entries() {
			k := e.key_str()
			if k !in ['timeout', 'http-client', 'trust-domains'] {
				return mk_err('cx-err:CXER0100', 'did-web/resolve: unknown option `${k}` — opts takes timeout, http-client and trust-domains (did-web.md §3)')
			}
		}
		has_timeout := if _ := opts.map_get('timeout') { true } else { false }
		if hc := opts.map_get('http-client') {
			if !hc.is_map_node() {
				return mk_err('cx-err:CXER0100', 'did-web/resolve: opts.http-client must be a map of http-client request options (did-web.md §3)')
			}
			for e in hc.map_entries() {
				if e.key_str() != 'timeout' || !has_timeout {
					http_opts << e
				}
			}
		}
		if t := opts.map_get('timeout') {
			http_opts << cx.mk_entry('timeout', t)
		}
		if td := opts.map_get('trust-domains') {
			domains := did_web_strings(td) or {
				return mk_err('cx-err:CXER0100', 'did-web/resolve: opts.trust-domains must be a sequence of domain strings (did-web.md §3)')
			}
			domain := id.split(':')[0].replace('%3A', ':').replace('%3a', ':').to_lower()
			if domain !in domains.map(it.to_lower()) {
				return mk_err(code.did_err_resolve_failed, 'did/resolve: ${domain} is not in opts.trust-domains — an untrusted domain is never fetched (did-web.md §3)')
			}
		}
	}
	mut req := [crypto_string_node('get'), crypto_string_node(url)]
	if http_opts.len > 0 {
		req << cx.mk_map(http_opts)
	}
	resp := http_request_verb(req)
	if is_err_value(resp) {
		// #740: the fetch itself failed — a capability denial, a DNS/TLS
		// failure, a refused connection. The underlying err IS the answer and
		// says exactly what to fix ("grant via --allow-net"), so it propagates
		// UNCHANGED. Wrapping it re-labelled a denial as a document-id
		// mismatch and buried the real cause under `message=panic`, which is
		// an internal recovery detail rather than a description of anything.
		return resp
	}
	if resp.is_element() {
		if st := resp.element().attr_val('status') {
			status_code := cx.scalar_value_str_public(st)
			if !status_code.starts_with('2') {
				// #740: a non-2xx means no document was fetched, so nothing
				// can mismatch. There is no inner err here to propagate — the
				// response is a well-formed HTTP failure — so it becomes a
				// RESOLVE-FAILED naming the status and the URL.
				return mk_err(code.did_err_resolve_failed,
					'did/resolve: ${url} answered HTTP ${status_code}')
			}
		}
		body_node := http_body_text_impl([resp])
		body := arg_string(body_node) or { '' }
		if !body.contains(did) {
			return mk_err(code.did_err_doc_mismatch, 'did/resolve: ${url} does not describe ${did}')
		}
		parsed := json_do_parse(body, map[string]cx.Node{})
		// A faithful projection: the validated id plus the parsed source
		// document (callers read verification methods from /source).
		return mk_elem('did-document', [mk_attr('resolved-via', 'web')], [
			mk_elem('id', [], [crypto_string_node(did)]),
			mk_elem('source', [], [parsed]),
		])
	}
	return mk_err(code.did_err_resolve_failed, 'did/resolve: no response from ${url}')
}

// did_web_stdlib_builtin — the `cx-platform/did-web` dispatch family. One
// verb: `[$did-web:resolve DID]`, which accepts ONLY a did:web (a
// self-describing DID resolves offline in Ring 1 and is refused here by
// name, so the two modules never both answer for the same input).
pub fn did_web_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'did-web-resolve' {
			if args.len < 1 {
				return none
			}
			s := arg_string(args[0]) or { return none }
			parts := did_split(s) or {
				return mk_err(code.did_err_malformed, 'did-web/resolve: not a valid DID: ${s}')
			}
			if parts.method != 'web' {
				return mk_err(code.did_err_malformed,
					'did-web/resolve: `${s}` is a did:${parts.method}, which resolves OFFLINE — use [?lib \'cx-stdlib/did\'] and [\$did:resolve] (RULED: RS-14)')
			}
			opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
			return did_web_resolve(s, parts.id, opts)
		}
		else {
			return none
		}
	}
	return none
}
