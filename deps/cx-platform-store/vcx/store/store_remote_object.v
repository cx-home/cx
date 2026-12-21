module store
import code {
	mk_err,
	render_canonical,
}

import cx
import cxstore
import encoding.hex

// store_remote_object.v — the CLIENT side of the object-level wire (#129 PR-B / spec
// §3). RemoteObjectBackend is a cxstore.ObjectBackend whose has/get/put go to a store-wire
// daemon's objects-have/get/put verbs, and which resolves/advances refs. So a
// cx-store:// client decomposes a doc LOCALLY, asks the daemon which objects it is
// missing, uploads only those, and sets the ref — the client's object graph and the
// daemon's become ONE space (dedup + structural sharing span the network).
//
// The transport is injected (ObjWireTransport) so the §6 test runs HERMETICALLY by
// routing straight through the store HTTP route (deleted) (no socket); the production transport
// (the store HTTP object-wire transport) sends real store-wire requests over remote_http.

// ObjWireTransport — one object-wire request: (status, response-body-text, ok).
pub interface ObjWireTransport {
	send(op string, query string, body string) (int, string, bool)
}

@[heap]
pub struct RemoteObjectBackend {
mut:
	transport ObjWireTransport
	// #212 Defect A: has_object/get_object can't carry an error through the seam,
	// so a non-2xx (esp. 403) would be indistinguishable from absence and surface
	// upstream as CXER1120 (integrity mismatch) — masking an auth failure as data
	// corruption. Record the last non-2xx status so the doc-level path
	// (store_objwire_err) raises the real code (401/403 → CXER1131, 429 → 1132).
	// #655: fail_detail carries the transport's own error text (a §4.5 net
	// deny, a dial refusal) so the surfaced error NAMES the cause.
	fail_status int
	fail_op     string
	fail_detail string
}

fn (mut b RemoteObjectBackend) ow_note_fail(st int, op string) {
	b.fail_status = st
	b.fail_op = op
}

fn (mut b RemoteObjectBackend) ow_note_fail_d(st int, op string, detail string) {
	b.fail_status = st
	b.fail_op = op
	b.fail_detail = detail
}

// ow_take_fail returns-and-clears the recorded transport failure.
pub fn (mut b RemoteObjectBackend) ow_take_fail() (int, string) {
	st, op := b.fail_status, b.fail_op
	b.fail_status = 0
	b.fail_op = ''
	b.fail_detail = ''
	return st, op
}

// ow_take_fail_d is ow_take_fail plus the transport's own error text (#655).
pub fn (mut b RemoteObjectBackend) ow_take_fail_d() (int, string, string) {
	st, op, d := b.fail_status, b.fail_op, b.fail_detail
	b.fail_status = 0
	b.fail_op = ''
	b.fail_detail = ''
	return st, op, d
}

// ow_reply_names — the top element of each object-wire op's answer: as the
// profile / gRPC daemon writes it, and as the XSP transport rewrites it for
// these readers (store_xsp_client.v: [missing …], [objects …], [refs …]).
fn ow_reply_names(op string) []string {
	return match op {
		'objects-have' { ['have-result', 'missing'] }
		'objects-get' { ['get-result', 'objects'] }
		'refs' { ['refs-result', 'refs'] }
		'aliases' { ['aliases-result'] }
		'log' { ['log-result'] }
		else { []string{} }
	}
}

// ow_answer reads a 200 body as op's answer (cx-platform-store#132): the body
// must parse and its top element must be the op's reply element. Anything
// else — a captive portal's HTML, an empty body, a cx element of no wire op,
// plain text — is recorded as a failure of op (ow_take_fail answers 200 and
// the op; store_objwire_err maps it to CXER1101) and answers none, never a
// good answer: not 'present', not an honest absence, not 'nothing missing'.
fn (b &RemoteObjectBackend) ow_answer(op string, body string) ?&cx.Element {
	mut mb := unsafe { &RemoteObjectBackend(b) }
	doc := cx.parse(body) or {
		mb.ow_note_fail_d(200, op, 'not an object-wire answer: an unparseable body of ${body.len} bytes')
		return none
	}
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		mb.ow_note_fail_d(200, op, 'not an object-wire answer: no element in a body of ${body.len} bytes')
		return none
	}
	top := doc.elements[0].element()
	if top.name !in ow_reply_names(op) {
		mb.ow_note_fail_d(200, op, 'not an object-wire answer: [${top.name} …]')
		return none
	}
	return top
}

// ow_result_hashes collects the h="…" attrs of the [o …] children of an answer.
fn ow_result_hashes(top &cx.Element) []string {
	mut out := []string{}
	for it in top.items {
		if it.is_element() && it.element().name == 'o' {
			h := sw_attr(it.element(), 'h')
			if h != '' {
				out << h
			}
		}
	}
	return out
}

pub fn (b &RemoteObjectBackend) has_object(hash []u8) bool {
	hx := hash.hex()
	st, body, ok := b.transport.send('objects-have', '', '[have [o h="${hx}"]]')
	if !ok || st != 200 {
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if ok { st } else { -1 }, 'objects-have', if ok && st >= 200 && st < 300 { '' } else { body })
		return false
	}
	// objects-have replies the MISSING hashes; present iff hx is NOT reported
	// missing — in an answer that IS an objects-have answer (#132)
	top := b.ow_answer('objects-have', body) or { return false }
	return hx !in ow_result_hashes(top)
}

pub fn (b &RemoteObjectBackend) get_object(hash []u8) ?[]u8 {
	hx := hash.hex()
	st, body, ok := b.transport.send('objects-get', '', '[get [o h="${hx}"]]')
	if !ok || st != 200 {
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if ok { st } else { -1 }, 'objects-get', if ok && st >= 200 && st < 300 { '' } else { body })
		return none
	}
	top := b.ow_answer('objects-get', body) or { return none }
	for it in top.items {
		if it.is_element() && it.element().name == 'o' && sw_attr(it.element(), 'h') == hx {
			payload := hex.decode(sw_attr(it.element(), 'bytes')) or { return none }
			if cxstore.object_name(payload) != hash { // self-verify (spec §4)
				return none
			}
			return payload
		}
	}
	return none
}

pub fn (mut b RemoteObjectBackend) put_object(payload []u8) ![]u8 {
	h := cxstore.object_name(payload)
	st, _, ok := b.transport.send('objects-put', '', '[put [o bytes="${payload.hex()}"]]')
	if !ok || st != 200 {
		b.ow_note_fail(if ok { st } else { -1 }, 'objects-put')
		return error('objects-put failed (transport/status ${st}): ${h.hex()}')
	}
	return h
}

// object_count — best-effort 0 (a remote daemon has no cheap object enumeration here).
pub fn (b &RemoteObjectBackend) object_count() int {
	return 0
}

// resolve_ref / set_ref — the ref layer over the wire (store-key → doc-root hash).
pub fn (b &RemoteObjectBackend) resolve_ref(key string) ?[]u8 {
	st, body, ok := b.transport.send('refs', '', '[refs [k key="${key}"]]')
	if !ok || st != 200 {
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if ok { st } else { -1 }, 'refs', if ok && st >= 200 && st < 300 { '' } else { body })
		return none
	}
	top := b.ow_answer('refs', body) or { return none }
	for it in top.items {
		if it.is_element() && it.element().name == 'r' && sw_attr(it.element(), 'key') == key {
			return hex.decode(sw_attr(it.element(), 'root')) or { return none }
		}
	}
	return none
}

// set_ref advances the daemon's store-key → doc-root ref. Non-mut: it sends one
// request and holds no local state (the ref layer is authoritative on the daemon).
// Unconditional (last-writer-wins) — correct for content-addressed doc-key refs,
// which are immutable by construction; mutable-pointer advances use set_ref_cas.
pub fn (b &RemoteObjectBackend) set_ref(key string, root []u8) ! {
	st, _, ok := b.transport.send('refs-set', '', '[refs-set [r key="${key}" root="${root.hex()}"]]')
	if !ok || st != 200 {
		return error('refs-set failed (transport/status ${st}) for ${key}')
	}
}

// set_ref_cas conditionally advances the ref (#218): the daemon applies the
// record only if the ref's current root hex equals `expect` (expect == '' ⇒ the
// ref must not exist yet); a mismatch is a 409 CXER1114 on the wire, surfaced
// here as CXER1114 E_STORE_REF_CONFLICT semantics for the store layer. This is
// the wire primitive the mutable-pointer layer (alias/branch remoting) advances
// through — never last-writer-wins across clients.
pub fn (b &RemoteObjectBackend) set_ref_cas(key string, root []u8, expect string) ! {
	st, body, ok := b.transport.send('refs-set', '', '[refs-set [r key="${key}" root="${root.hex()}" expect="${expect}"]]')
	if ok && st == 409 {
		return error('E_STORE_REF_CONFLICT: ref ${key} moved (expected ${expect}): ${body}')
	}
	if !ok || st != 200 {
		return error('refs-set failed (transport/status ${st}) for ${key}')
	}
}

// ── alias wire (#645 — the mutable-pointer layer over the daemon's alias table) ────
//
// get/list/set-alias on a cx-store:// CLIENT route to the daemon's AUTHORITATIVE
// alias table via `aliases` / `aliases-set` (spec §3.14): one authority, so gc
// pinning, target-presence enforcement, and pack alias records all apply on the
// daemon exactly as for a local set-alias. Reads answer per-name EXPLICIT
// presence (present="true|false") — an absent alias is a server-asserted
// absence, resolving the #264 miss-vs-absence concern that grounded the old
// blanket CXER5012 refusal.

// alias_get resolves one alias. Returns (hash, present, ok); ok=false is a
// transport / auth / server failure (recorded via the ow_take_fail pattern),
// distinct from an honest present=false absence.
pub fn (b &RemoteObjectBackend) alias_get(name string) (string, bool, bool) {
	st, body, ok := b.transport.send('aliases', '', '[aliases [k name="${sw_msg_esc(name)}"]]')
	if !ok || st != 200 {
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if ok { st } else { -1 }, 'aliases', if ok && st >= 200 && st < 300 { '' } else { body })
		return '', false, false
	}
	top := b.ow_answer('aliases', body) or { return '', false, false }
	for it in top.items {
		if it.is_element() && it.element().name == 'a' && sw_attr(it.element(), 'name') == name {
			return sw_attr(it.element(), 'hash'), sw_attr(it.element(), 'present') == 'true', true
		}
	}
	return '', false, true
}

// log_advances fetches the daemon's E3 advance log (stream 9 — the
// peer-lineage read the wire reconcile/classify consumes). Returns the
// [advance …] elements in epoch order; none on transport failure.
pub fn (mut b RemoteObjectBackend) log_advances() ?[]cx.Element {
	st, body, ok := b.transport.send('log', '', '[log]')
	if !ok || st != 200 {
		b.ow_note_fail(st, 'log')
		return none
	}
	root := b.ow_answer('log', body) or { return none }
	mut out := []cx.Element{}
	for it in root.items {
		if it.is_element() && it.element().name == 'advance' {
			out << it.element()
		}
	}
	return out
}

// alias_list returns the daemon's full alias table as (name, hash) pairs in
// server order.
pub fn (b &RemoteObjectBackend) alias_list() ?[][]string {
	return b.alias_list_prefix('')
}

// alias_list_prefix lists the daemon's aliases under `prefix` (all of them
// when it is empty): the daemon narrows the listing (xsp_store_profile.md §3
// `aliases` prefix=, #784), so a remote journal's reopen carries its tenant's
// stream heads, not every alias of the store. A daemon that predates prefix=
// answers every alias; the caller still filters by the prefix.
pub fn (b &RemoteObjectBackend) alias_list_prefix(prefix string) ?[][]string {
	req := if prefix == '' {
		'[aliases all="true"]'
	} else {
		'[aliases all="true" prefix="${sw_msg_esc(prefix)}"]'
	}
	st, body, ok := b.transport.send('aliases', '', req)
	if !ok || st != 200 {
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if ok { st } else { -1 }, 'aliases', if ok && st >= 200 && st < 300 { '' } else { body })
		return none
	}
	mut out := [][]string{}
	top := b.ow_answer('aliases', body) or { return none }
	for it in top.items {
		if it.is_element() && it.element().name == 'a' && sw_attr(it.element(), 'present') == 'true' {
			out << [sw_attr(it.element(), 'name'), sw_attr(it.element(), 'hash')]
		}
	}
	return out
}

// alias_set applies one unconditional alias write on the daemon. Returns the
// wire status + body so the caller maps 404 (target missing → CXER1121) and
// 409 (CAS conflict → CXER1114) onto the std-lib error space.
pub fn (b &RemoteObjectBackend) alias_set(name string, hash string) (int, string, bool) {
	return b.transport.send('aliases-set', '', '[aliases-set [a name="${sw_msg_esc(name)}" hash="${hash}"]]')
}

// docs_put sends one `docs-put` (cx-platform-store#26 slice 2): the
// documents as framed ast_bin, each with its alias or none, and the batch's
// durability / errs. The daemon runs put-docs on the mount, all or nothing;
// the caller reads the addresses, or the err the daemon answered, verbatim,
// as the reply node. On the XSP wire the request is written once from the
// documents and the reply read as it arrived (cx-platform-store#59/#60); another
// transport takes the request text (docs_put_text) and its text reply is parsed here,
// once. ok=false is a transport fault.
pub fn (b &RemoteObjectBackend) docs_put(docs []cx.Node, names []string, durability string, errs string) (int, cx.Node, bool) {
	t := b.transport
	if t is XspObjWireTransport {
		return t.docs_put_node(docs, names, durability, errs)
	}
	st, body, ok := b.transport.send('docs-put', '', docs_put_text(docs, names, durability, errs))
	if ok {
		if parsed := cx.parse(body) {
			if parsed.elements.len > 0 {
				return st, parsed.elements[0], true
			}
		}
	}
	return st, cx.mk_null(), ok
}

// docs_put_text is the docs-put request as object-wire text: each document's ast_bin hex
// as a body= attr
fn docs_put_text(docs []cx.Node, names []string, durability string, errs string) string {
	mut sb := '[docs-put'
	if durability != '' {
		sb += ' durability="${sw_msg_esc(durability)}"'
	}
	if errs != '' {
		sb += ' errs="${sw_msg_esc(errs)}"'
	}
	for i, d in docs {
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		sb += if names[i] != '' {
			' [d alias="${sw_msg_esc(names[i])}" body="${bin.hex()}"]'
		} else {
			' [d body="${bin.hex()}"]'
		}
	}
	return sb + ']'
}

// ── doc-level wire (the live [$store] cx-store:// put-doc / get-doc path, §3) ──────
//
// push_doc / reconstruct are the verbs a cx-store:// CLIENT runs: a doc is decomposed
// into the subtree object graph LOCALLY, only the objects the daemon is MISSING travel,
// and the ref is advanced — then a reader resolves the ref over the wire and rebuilds
// the doc from the daemon's objects. The client's object graph and the daemon's are ONE
// space (dedup + structural sharing span the network), so this is "change the URL, same
// model": the same doc yields the same store-key and the same object hashes whether it
// is stored embedded or pushed to a daemon.

// push_doc decomposes a canonical doc, transfers ONLY the objects the daemon is missing
// (one objects-have probe + one objects-put of the missing set — the wire-economy
// primitive, spec §6.5), then advances the store-key → doc-root ref. Returns the
// store-key (= the doc's content hash, substrate-invariant).
pub fn (b &RemoteObjectBackend) push_doc(canonical string, model string) !string {
	store_key := cx.cx_text_hash(canonical)!
	mut sink := cxstore.ObjectSink{}
	root := if model == 'document' {
		// Degenerate model (spec §2/§4.6): the doc IS one raw object, no decompose.
		sink.put(canonical.bytes())
	} else {
		doc := cx.parse(canonical)!
		if doc.elements.len == 0 {
			return error('empty canonical doc')
		}
		cxstore.store_document(mut sink, doc, cxstore.default_fanout)
	}
	_ := b.push_sink(sink)!
	b.set_ref(store_key, root)!
	return store_key
}

// push_sink uploads a built graph's objects to the daemon, transferring only those it is
// MISSING (objects-have → objects-put of the missing set). Idempotent (content-address
// dedup), so re-pushing a doc that shares subtrees with one already on the daemon
// uploads only the new objects. Returns the number of objects actually transferred.
fn (b &RemoteObjectBackend) push_sink(sink cxstore.ObjectSink) !int {
	if sink.len() == 0 {
		return 0
	}
	mut have_body := '[have'
	for i in 0 .. sink.len() {
		have_body += ' [o h="${sink.hex_at(i)}"]'
	}
	have_body += ']'
	hst, hbody, hok := b.transport.send('objects-have', '', have_body)
	if !hok || hst != 200 {
		// #655: record + NAME the failure — on !ok the body slot carries the
		// transport's own error (a §4.5 net deny, a dial refusal), and
		// dropping it left an anonymous "transport/status 0" misclassified
		// as integrity corruption at the doc layer.
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if hok { hst } else { -1 }, 'objects-have', if hok && hst >= 200 && hst < 300 { '' } else { hbody })
		return error('objects-have failed (transport/status ${hst})${if hok { '' } else { ' — ' + hbody }}')
	}
	// the hashes the daemon reports it lacks — from an answer that IS an
	// objects-have answer: a non-wire 200 is an error, never 'nothing missing'
	// (#132: no upload, then the ref set over objects the daemon lacks)
	htop := b.ow_answer('objects-have', hbody) or {
		return error('objects-have: not an object-wire answer')
	}
	missing := ow_result_hashes(htop)
	if missing.len == 0 {
		return 0
	}
	mut put_body := '[put'
	for hk in missing {
		payload := sink.get_hex(hk) or { continue }
		put_body += ' [o bytes="${payload.hex()}"]'
	}
	put_body += ']'
	pst, pbody, pok := b.transport.send('objects-put', '', put_body)
	if !pok || pst != 200 {
		mut mb := unsafe { &RemoteObjectBackend(b) }
		mb.ow_note_fail_d(if pok { pst } else { -1 }, 'objects-put', if pok && pst >= 200 && pst < 300 { '' } else { pbody })
		return error('objects-put failed (transport/status ${pst})${if pok { '' } else { ' — ' + pbody }}')
	}
	return missing.len
}

// reconstruct rebuilds a doc's canonical text from the daemon's objects, resolving each
// over the wire (objects-get, self-verifying). A reachable-but-broken graph is a HARD
// error (spec §4 integrity), never a silent miss — the caller has already confirmed the
// ref resolves (resolve_ref) so absence vs corruption stay distinct.
pub fn (b &RemoteObjectBackend) reconstruct(root []u8, model string) !string {
	getter := cxstore.getter_of(b)
	if model == 'document' {
		payload := getter.get(root) or { return error('document object missing/corrupt') }
		return payload.bytestr()
	}
	doc := cxstore.load_document_from(getter, root) or {
		return error('doc failed to reconstruct from the object graph: ${err.msg()}')
	}
	if doc.elements.len == 0 {
		return error('doc reconstructed to an empty document')
	}
	return render_canonical(doc.elements[0])
}

// store_objwire_client returns the cx-store:// CLIENT object-wire backend if this store
// has one (a RemoteObjectBackend over the store wire). The doc verbs use it to put/get over the
// object wire (decompose + transfer-only-missing + ref) instead of the whole-doc
// document path, so an embedded client and a daemon share ONE object space.
fn store_objwire_client(ms &MemStore) ?&RemoteObjectBackend {
	if be := ms.obj_backend {
		if be is RemoteObjectBackend {
			return be
		}
	}
	return none
}

// store_objwire_err maps a recorded object-wire transport failure to the store
// error space (#212 Defect A): a 401/403 is an auth failure (CXER1131), a 429 is
// a backend rate limit (CXER1132), any other non-2xx is a transport error
// (CXER1101) — NOT CXER1120, which is reserved for a genuine hash-verification
// failure. Returns none when nothing was recorded (a genuine miss / real
// integrity problem), so the caller falls back to its default code.
fn store_objwire_err(mut ms MemStore) ?cx.Node {
	if mut be := ms.obj_backend {
		if mut be is RemoteObjectBackend {
			st, op, detail := be.ow_take_fail_d()
			ms.obj_backend = be
			// #655: the transport's own error text (recorded at the failure
			// site) NAMES the cause — a §4.5 loopback deny under a bare
			// --allow-net read as an anonymous "transport" fault without it.
			// error transparency (§4.1): a refusal the server answered as a
			// value ([err code=…] — e.g. CXER1149 below a class binding,
			// #1939) is that value, never a transport fault
			if st != 0 && st != -1 && detail.starts_with('[err') {
				if d := cx.parse(detail) {
					if d.elements.len > 0 && d.elements[0].is_element()
						&& d.elements[0].element().attr('code') != '' {
						return d.elements[0]
					}
				}
			}
			tail := if detail != '' { ' — ${detail}' } else { '' }
			if st == 401 || st == 403 {
				return mk_err('cx-err:CXER1131', 'E_STORE_AUTH_FAILED: object-wire ${op} rejected (status ${st}) for ${store_url_redact_userinfo(ms.url)}${tail}')
			}
			if st == 429 {
				return mk_err('cx-err:CXER1132', 'E_STORE_RATE_LIMIT: object-wire ${op} throttled for ${store_url_redact_userinfo(ms.url)}${tail}')
			}
			if st != 0 {
				return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: object-wire ${op} failed (status ${st}) for ${store_url_redact_userinfo(ms.url)}${tail}')
			}
		} else {
			ms.obj_backend = be
		}
	}
	return none
}

// (The store HTTP obj-wire transport is RETIRED with the retired store data plane —
// stream-4 S3. The profile sibling lives in store_xsp_client.v; the gRPC
// sibling in store_grpc_client.v.)
