@[has_globals]
module store

import code { crypto_random_octets, is_err_value, mk_err }
import crypto.sha256
import cx
import encoding.hex
import strings
import time

// store_xsp_journal_append_all.v — `journal-append-all` on the XSP store profile
// (https://github.com/cx-home/cx-platform-store/issues/175, DESIGN-175; RULING DECIDE-1 00:47 ET
// 12-10; xsp_store_profile.md §4.3). `$journal:append-all` on a journal whose store is mounted
// over the wire was refused CXER4610, so a page of N events became N appends — about five
// exchanges and four durable writes on the daemon an event. The page now travels as ONE request
// and the daemon runs the same local append-all on its own mount, under its lock:
//
//   [journal-append-all tenant=<journal tenant> rid=<request id>
//     [events::bytes …] [attribution::bytes …] [opts::bytes …]?]
//
// All or nothing, one commit and one flush at the attribution's durability (expect-pos rides
// the attribution as it does locally). The answer is what the local call answers: the entries
// (`[journal-append-all-result <entries>]` in a binary reply frame) or
// the local refusal, verbatim. The chain is computed by the store that holds the head, so the
// entries are byte-equal to a file:// append-all's by construction.
//
// Resend: the request id is recorded in the page's own commit (jrn_append_all_rid), in a window
// of sxj_rid_window slots a journal tenant; a request seen again answers the entries it
// appended then and appends nothing.
//
// Negotiation: the feature token `store-journal-append` in the signed handshake. A daemon that
// does not confirm it is never sent the verb: the client keeps the CXER4610 refusal there (and
// sync.cx its one-append fallback). Authority: `write`, the capability journal-append needs.

const sxj_append_all_feature = 'store-journal-append'

// the served page's phases, ns summed over calls (the timing row reads them; one clock read a
// phase): the daemon's request decode, its append-all, its answer's encode; the client's
// request build, its exchange, its answer's decode
__global (
	// cx-platform-store#175 lever (P): the served pages sent while an earlier pipelined page's
	// answer was still on the wire (journal.md §3.2 `pipeline: true`)
	g_xcl_aa_pipelined u64
	g_sxj_aa_calls    u64
	g_sxj_aa_dec_ns   u64
	g_sxj_aa_app_ns   u64
	g_sxj_aa_enc_ns   u64
	g_xcl_aa_build_ns u64
	g_xcl_aa_x_ns     u64
	g_xcl_aa_dec_ns   u64
	// the daemon's read of the request envelope (the text parse, or the no-parse reader), ns
	// summed, and how many requests the no-parse reader took (cx-platform-store#175 step 2)
	g_sxj_aa_parse_ns u64
	g_sxj_aa_parses   u64
	g_sxj_aa_reads    u64
	// a test's switch: the no-parse reader off, every request parsed
	g_sxj_aa_read_off bool
	// a test's fault (cx-platform-store#175, JUDGED 02:15 (1)): the read of a recorded page's
	// entries fails
	g_sxj_rid_read_fault bool
)

// the request-id window, a journal tenant: a slot an id hashes to; a later id in the same slot
// ends the earlier one's window (a resend follows its lost answer within seconds)
const sxj_rid_window = u32(131072)

const sxj_rid_alias = 'xsp-journal-append-all-rid/'

const sx_err_request_reused = 'cx-err:CXER5030' // E_XSP_STORE_REQUEST_REUSED (§4.2)

// sxj_req_digest — the page a request carries, bound to its id: the first 16 bytes of SHA-256
// over the events', attribution's and opts' framed bytes, each length-prefixed (an absent opts
// is length 0), as hex. A request id recorded with one digest answers only that page
// (cx-platform-store#175, JUDGED 02:15 (2)).
fn sxj_req_digest(req cx.Element) string {
	return sxj_req_digest_of([sx_bytes_child(req, 'events') or { []u8{} },
		sx_bytes_child(req, 'attribution') or { []u8{} }, sx_bytes_child(req, 'opts') or {
		[]u8{}
	}])
}

// sxj_req_digest_of — sxj_req_digest over the events', attribution's and opts' bytes already
// decoded (the daemon decodes each hex run once, cx-platform-store#175 step 2)
fn sxj_req_digest_of(parts [][]u8) string {
	mut total := 0
	for b in parts {
		total += 8 + b.len
	}
	mut buf := []u8{cap: total}
	for b in parts {
		n := u64(b.len)
		for k in 0 .. 8 {
			buf << u8(n >> (8 * k))
		}
		buf << b
	}
	return sha256.sum(buf)[..16].hex()
}

// sxj_value_of — the value a framed ast_bin body holds (sxj_decode_value over bytes already
// decoded)
fn sxj_value_of(b []u8) ?cx.Node {
	doc := cx.bin_to_doc(b) or { return none }
	if doc.elements.len == 0 {
		return none
	}
	return doc.elements[0]
}

// sxj_rid_key — the alias of `rid`'s slot for journal tenant `tenant`
fn sxj_rid_key(tenant string, rid string) string {
	mut h := u32(2166136261)
	for c in rid {
		h = (h ^ u32(c)) * 16777619
	}
	return '${sxj_rid_alias}${tenant.bytes().hex()}/${h % sxj_rid_window}'
}

// sxj_append_all_verb writes the request: the page's events, the attribution and the opts as
// framed ast_bin values (the §4.1 body lane)
pub fn sxj_append_all_verb(tenant string, rid string, events cx.Node, attribution cx.Node, opts ?cx.Node) string {
	return sxj_append_all_verb_lane(tenant, rid, false, events, attribution, opts)
}

// sxj_append_all_verb_lane — with run_lane, ` lane="run"` after rid: the page takes the daemon's
// run lane (a journal opened with lane "run", cx-platform-store#175 JUDGE (ii)); without it the
// documents form
pub fn sxj_append_all_verb_lane(tenant string, rid string, run_lane bool, events cx.Node, attribution cx.Node, opts ?cx.Node) string {
	ev := cx.emit_ast_bin(cx.Document{
		elements: [events]
	})
	at := cx.emit_ast_bin(cx.Document{
		elements: [attribution]
	})
	mut sb := strings.new_builder(96 + tenant.len + rid.len + 2 * (ev.len + at.len))
	sb.write_string('[journal-append-all tenant="')
	sb.write_string(sw_msg_esc(tenant))
	sb.write_string('" rid="')
	sb.write_string(sw_msg_esc(rid))
	if run_lane {
		sb.write_string('" lane="run')
	}
	sb.write_string('" [events::bytes 0x')
	xcl_write_hex(mut sb, ev)
	sb.write_string('] [attribution::bytes 0x')
	xcl_write_hex(mut sb, at)
	sb.write_u8(`]`)
	if o := opts {
		sb.write_string(' [opts::bytes 0x')
		xcl_write_hex(mut sb, cx.emit_ast_bin(cx.Document{
			elements: [o]
		}))
		sb.write_u8(`]`)
	}
	sb.write_u8(`]`)
	return sb.str()
}

// sxj_append_all_request_read reads a journal-append-all request in exactly the shape
// sxj_append_all_verb writes it into the element the text parser makes of it, with no parser
// (cx-platform-store#175 step 2, DECIDED (B) 13:07 ET 12-11; the docs-put reader's precedent,
// sx_docs_put_request_read, cx-platform-store#60). The shape: `[journal-append-all`, then
// ` tenant="V"` and ` rid="V"` in that order (V with no `"`, `\`, `&` or control character, as
// sx_dq_attr takes it), then ` [events::bytes 0xX]`, ` [attribution::bytes 0xX]` and an optional
// ` [opts::bytes 0xX]` (X a non-empty even run of lower-case hex digits), then `]` and nothing
// after it. Any other text answers none and is parsed as before.
fn sxj_append_all_request_read(txt string) ?cx.Element {
	head := '[journal-append-all'
	if g_sxj_aa_read_off || !txt.starts_with(head) || !txt.ends_with(']') {
		return none
	}
	mut attrs := []cx.Attribute{cap: 3}
	mut i := head.len
	for an in ['tenant', 'rid', 'lane'] {
		if v, j := sx_dq_attr(txt, i, an) {
			attrs << cx.Attribute{
				name:  an
				value: cx.sv_string(v)
			}
			i = j
		} else if an == 'lane' {
			break
		} else {
			return none
		}
	}
	mut items := []cx.Node{cap: 3}
	for k, pre in sxj_aa_child_heads {
		if !sx_dq_at(txt, i, pre) {
			if k == 2 {
				break
			}
			return none
		}
		hs := i + pre.len
		mut he := hs
		for he < txt.len && ((txt[he] >= `0` && txt[he] <= `9`) || (txt[he] >= `a` && txt[he] <= `f`)) {
			he++
		}
		if he == hs || (he - hs) % 2 != 0 || he >= txt.len || txt[he] != `]` {
			return none
		}
		items << cx.mk_element(cx.Element{
			name:  sxj_aa_child_names[k]
			items: [cx.mk_scalar(.bytes_type, cx.sv_string(txt[hs - 2..he]))]
			meta:  &cx.ElementMeta{
				data_type: 'bytes'
			}
		})
		i = he + 1
	}
	if i + 1 != txt.len {
		return none
	}
	return cx.Element{
		name:  'journal-append-all'
		attrs: attrs
		items: items
	}
}

const sxj_aa_child_names = ['events', 'attribution', 'opts']
const sxj_aa_child_heads = [' [events::bytes 0x', ' [attribution::bytes 0x', ' [opts::bytes 0x']

// sxj_append_all_locked serves `journal-append-all` (sx_dispatch_locked: the server's lock and
// the mount's op-lock held)
fn sxj_append_all_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	if !c.confirmed_features.split(' ').contains(sxj_append_all_feature) {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_unsupported,
			'E_XSP_STORE_UNSUPPORTED: [journal-append-all] is un-negotiated on this session — the transcript did not confirm ${sxj_append_all_feature} (§4.3)'))
		return
	}
	tenant := sxj_tenant(mut srv, mut c, stream, req) or { return }
	t0 := time.sys_mono_now()
	// each hex run is decoded once: the values and the request digest read the same bytes
	ev_b := sx_bytes_child(req, 'events') or { []u8{} }
	events := sxj_value_of(ev_b) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: journal-append-all needs [events::bytes …]'))
		return
	}
	at_b := sx_bytes_child(req, 'attribution') or { []u8{} }
	attribution := sxj_value_of(at_b) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body,
			'E_XSP_STORE_BODY: journal-append-all needs [attribution::bytes …]'))
		return
	}
	h := jrn_attach([local, store_str(tenant)]) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
			'E_XSP_STORE_INTERNAL: journal attach failed'))
		return
	}
	if is_err_value(h) {
		sx_error_locked(mut srv, c.id, stream, h)
		return
	}
	defer {
		sxj_close(h)
	}
	// the page takes the documents form: the client reads it, and appends after it, over the
	// object wire (entry pointers and the head alias), which the run lane's frames are not
	mut jh, _, jok := jrn_get_open(h)
	if !jok {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
			'E_XSP_STORE_INTERNAL: journal attach failed'))
		return
	}
	// cx-platform-store#175 step 2: a session on store-journal-served reads and appends this
	// journal through the daemon, so its page takes the lane as a file:// page does
	// journal so its page takes the lane as a file:// page does — when the client asked for it
	// (lane="run": a journal opened with lane "run"); any other page keeps the documents form, as
	// on store main 880dfa4f (JUDGE (ii) 18:16 ET 12-11)
	jh.served = !(c.confirmed_features.split(' ').contains(sxj_served_feature)
		&& req.attr('lane') == 'run')
	rid := req.attr('rid')
	if rid.len > 128 || rid.contains(' ') {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_wire,
			'E_XSP_STORE_WIRE: journal-append-all rid= is at most 128 bytes with no space'))
		return
	}
	rkey := if rid == '' { '' } else { sxj_rid_key(tenant, rid) }
	op_b := sx_bytes_child(req, 'opts')
	mut rval := ''
	if rid != '' {
		rval = '${rid} ${sxj_req_digest_of([ev_b, at_b, op_b or { []u8{} }])}'
		if prior := sxj_rid_prior(h, local, rkey, rid, rval) {
			if is_err_value(prior) {
				sx_error_locked(mut srv, c.id, stream, prior)
				return
			}
			sxj_append_all_reply(mut srv, c.id, stream, prior)
			return
		}
	}
	mut args := [h, events, attribution]
	if b := op_b {
		if o := sxj_value_of(b) {
			args << o
		}
	}
	t1 := time.sys_mono_now()
	// cx-platform-store#203: reserved="audit" is a served journal's privileged append (audit:emit's
	// record, journal.md §2.11): the page may write the reserved cx:audit stream. The session's
	// authority is the same one that writes that stream's documents form over the object wire.
	r := jrn_append_all_rid_as(args, rkey, rval, req.attr('reserved') == 'audit') or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_internal,
			'E_XSP_STORE_INTERNAL: append-all failed'))
		return
	}
	if is_err_value(r) {
		sx_error_locked(mut srv, c.id, stream, r)
		return
	}
	t2 := time.sys_mono_now()
	sxj_append_all_reply(mut srv, c.id, stream, r)
	t3 := time.sys_mono_now()
	g_sxj_aa_calls++
	g_sxj_aa_dec_ns += t1 - t0
	g_sxj_aa_app_ns += t2 - t1
	g_sxj_aa_enc_ns += t3 - t2
}

// sxj_append_all_reply answers the entries in a binary (ast_bin) reply frame: the client reads
// the node as it arrives, with no hex text to write, parse and decode again (the text form
// cost the client 22 ms a page of 200 on x86)
fn sxj_append_all_reply(mut srv StoreXspServer, conn_id int, stream i64, entries cx.Node) {
	sx_reply_bin_locked(mut srv, conn_id, stream, cx.mk_element(cx.Element{
		name:  'journal-append-all-result'
		items: [entries]
	}))
}

// sxj_rid_prior — what a page with request id `rid` answers when its slot records it: the
// entries it appended then; a refusal when the record holds another page under that id
// (CXER5030) or when what it appended cannot be read back whole (never a second append:
// JUDGED 02:15 (1)). none only for a request the window does not record. `rval` is this
// request's record head, '<rid> <digest>'; a record is '<rid> <digest> <first seq> <count>
// <stream hex>'.
fn sxj_rid_prior(h cx.Node, local cx.Node, rkey string, rid string, rval string) ?cx.Node {
	ms := store_for_guard(local) or {
		return mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: request ${rid}: the mount\'s request window cannot be read; the page is not appended')
	}
	seen := store_alias(ms, rkey) or { return none }
	f := seen.split(' ')
	if f.len == 0 || f[0] != rid {
		return none
	}
	if f.len < 4 || '${f[0]} ${f[1]}' != rval {
		if f.len >= 4 && f[1].len == 32 {
			return mk_err(sx_err_request_reused, 'E_XSP_STORE_REQUEST_REUSED: request ${rid} was recorded with another page; a request id names one page (§4.3)')
		}
		return mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: request ${rid} is recorded, and its record cannot be read; the page is not appended again')
	}
	first := f[2].int()
	n := f[3].int()
	mut strm := ''
	if f.len > 4 && f[4] != '' {
		sb := hex.decode(f[4]) or {
			return mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: request ${rid} is recorded, and its record cannot be read; the page is not appended again')
		}
		strm = sb.bytestr()
	}
	mut out := []cx.Node{cap: n}
	for seq in first .. first + n {
		mut rargs := [h, jrn_int(seq)]
		if strm != '' {
			rargs << jrn_str(strm)
		}
		e := sxj_rid_read(rargs) or {
			return mk_err(sx_err_internal, 'E_XSP_STORE_INTERNAL: request ${rid} appended seq ${first}..${first +
				n - 1}, and seq ${seq} cannot be read back; the page is not appended again')
		}
		if is_err_value(e) {
			return e
		}
		if !e.is_element() || e.element().name != 'entry' {
			// distributed_store.md §5.2's case: a later entry dropped it — the page did
			// commit; the caller reads the head
			return mk_err(jrn_err_stale_tail, 'E_JOURNAL_STALE_TAIL: request ${rid} appended seq ${first}..${first +
				n - 1}, which is no longer read whole; read the head')
		}
		out << e
	}
	return jrn_seq(out)
}

fn sxj_rid_read(args []cx.Node) ?cx.Node {
	if g_sxj_rid_read_fault {
		return none
	}
	return jrn_read(args)
}

// jrn_rid_record records a served page's request id in the batch's commit (both append-all
// forms); the undo that takes it back
fn jrn_rid_record(mut msh MemStore, rid_key string, rid_val string, first int, n int, stream string) StoreAliasUndo {
	rprev := store_alias(msh, rid_key)
	store_alias_set_local(mut msh, rid_key, '${rid_val} ${first} ${n} ${stream.bytes().hex()}')
	return StoreAliasUndo{
		name: rid_key
		prev: rprev or { '' }
		had:  rprev != none
	}
}

// ── the client ───────────────────────────────────────────────────────────

// xcl_features — the feature tokens the daemon's transcript confirmed on this session
// (attaching first when the session is not up); none when the mount is no XSP session or it
// does not attach
fn xcl_features(rb &RemoteBackend) ?string {
	sref := xcl_session(rb)?
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	// a session with pipelined pages unanswered is connected and attached: reading its features
	// collects nothing (cx-platform-store#175 lever (P))
	if s.pipe.len > 0 && s.connected {
		return s.features
	}
	if _ := xcl_ensure_locked(mut s) {
		return none
	}
	return s.features
}

// jrn_append_all_xsp sends the page as one `journal-append-all` when the journal's store is an
// XSP session whose daemon confirmed store-journal-append: the answer is the local call's (the
// entries, or its refusal verbatim). none: the mount is another wire, or the daemon has no such
// verb — the caller keeps its refusal. A transport fault is tried once more with the same
// request id (the daemon answers a page it committed from its window).
fn jrn_append_all_xsp(j &Journal, msh &MemStore, events cx.Node, attribution cx.Node, opts cx.Node, has_opts bool) ?cx.Node {
	rb := msh.remote
	if rb == unsafe { nil } || rb.xsp == unsafe { nil } {
		return none
	}
	feats := xcl_features(rb) or { return none }
	if !feats.split(' ').contains(sxj_append_all_feature) {
		return none
	}
	// journal.md §3.2: an empty batch commits nothing — never a request; it collects the
	// session's pipelined answers (the `pipeline: true` drain), if any
	if store_seq_items(events).len == 0 {
		return xcl_pipe_drain(rb)
	}
	if jrn_pipe_wanted(opts, has_opts) {
		if r := jrn_append_all_xsp_pipe(j, rb, feats, events, attribution, opts) {
			return r
		}
	}
	rid := (crypto_random_octets(16) or { return none }).hex()
	t0 := time.sys_mono_now()
	verb := sxj_append_all_verb_lane(j.tenant, rid, j.run_lane, events, attribution, jrn_opts_wire(opts,
		has_opts))
	t1 := time.sys_mono_now()
	mut r, mut ok := xcl_exchange(rb, 'journal-append-all', verb)
	t2 := time.sys_mono_now()
	g_xcl_aa_build_ns += t1 - t0
	g_xcl_aa_x_ns += t2 - t1
	if !ok {
		r, ok = xcl_exchange(rb, 'journal-append-all', verb)
		if !ok {
			return r
		}
	}
	if xcl_is_err(r) {
		return r
	}
	if jrn_pipe_wanted(opts, has_opts) {
		xcl_pipe_opened(rb, j, feats)
	}
	if r.is_element() && r.element().name == 'journal-append-all-result' {
		re := r.element()
		if re.items.len == 1 && !(re.items[0].is_element() && re.items[0].element().name == 'body') {
			g_xcl_aa_dec_ns += time.sys_mono_now() - t2
			return re.items[0]
		}
		if v := sxj_decode_value(re, 'body') {
			g_xcl_aa_dec_ns += time.sys_mono_now() - t2
			return v
		}
	}
	return xcl_unreachable('journal-append-all', 'unreadable answer')
}
