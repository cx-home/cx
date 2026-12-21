@[has_globals]
module store

import code { cap_guard, crypto_random_octets, is_err_value, mk_err }
import cx
import sync.stdatomic
import time

// store_xsp_journal_served.v — a journal served over the XSP store profile, read and appended
// through the daemon (https://github.com/cx-home/cx-platform-store/issues/175 STEP 2, RULING
// DECIDE-1 02:01 ET 12-11; xsp_store_profile.md §4.3). Before it, a client composed a served
// journal from the object wire (entry pointers and the head alias), which a stream on the run
// lane does not have: it read such a stream empty and appended a second seq 1
// (https://github.com/cx-home/cx-platform-store/issues/188, whose daemon now refuses those
// aliases with CXER5029). A daemon that confirms the feature token `store-journal-served`
// runs the client's journal surface on its own mount instead:
//
//   journal:read           -> [journal-read tenant= seq= stream=?]
//   journal:slice          -> [journal-slice tenant= from= to= stream=?]   (a stream)
//   journal:since          -> [journal-since tenant= from= stream=?]       (a stream)
//   journal:source         -> [journal-since tenant= from=0 stream=?]      (one stream; `*` keeps the wire)
//   journal:head, head-fresh -> [journal-head tenant= stream=?]
//   journal:verify         -> [journal-verify tenant= from=? to=? stream=?]
//   journal:append         -> one journal-append-all of one event (its request id window)
//
// and its served pages take the run lane, as a file:// page does. A daemon that does not
// confirm the token keeps the object-wire path (and 188's refusal on a laned stream); a
// group journal keeps its own routing. Each verb routes at the arity stdlib/journal.cx calls it
// with (stream "" and opts {} by default); slice's and since's opts (at-seq, valid-at) apply to
// the daemon's entries as jrn_read_opts_project applies them to local ones. A `since` that waits
// (wait-ms) on a journal opened with lane "run" asks the daemon with wait-ms= in asks of 500 ms,
// each held on the daemon until an entry arrives or the ask ends (cx-platform-store#195,
// store_xsp_journal_since_wait.v); on any other journal it keeps the object wire.

const sxj_served_feature = 'store-journal-served'

const sxj_served_names = ['journal-read', 'journal-slice', 'journal-since', 'journal-source',
	'journal-head', 'journal-head-fresh', 'journal-verify', 'journal-append']

__global (
	// client sessions whose daemon confirmed store-journal-served, ever, in this process: none,
	// and no journal builtin pays the route's check
	g_xcl_served_sessions u64
	// journal calls the route sent to a daemon
	g_xcl_served_calls u64
)

// jrn_served_route — the call's answer from the daemon when the journal is served on
// store-journal-served; none: the call runs here as before
fn jrn_served_route(name string, args []cx.Node) ?cx.Node {
	if name == 'journal-since' && args.len == 4 && args[3].is_map_node() {
		if _ := jrn_map_get(args[3], 'wait-ms') {
			return jrn_served_since_wait(args)
		}
	}
	return jrn_served_route_once(name, args)
}

// jrn_served_since_wait — since with wait-ms on a served journal: a journal opened with lane
// "run" asks the daemon until an entry arrives or wait-ms passes (the local since's contract,
// journal.md §3.3); any other journal keeps the object wire (none)
fn jrn_served_since_wait(args []cx.Node) ?cx.Node {
	j, _, ok := jrn_get_open(args[0])
	if !ok || !j.run_lane {
		return none
	}
	wait_ms := jrn_since_wait_ms('journal-since', args) or {
		return mk_err(jrn_err_arg_invalid, err.msg())
	}
	// cx-platform-store#195: the daemon holds each ask (wait-ms=) until an entry or the ask's
	// end, so an idle wait sends one ask per sxj_since_ask_ms; an empty answer well before its
	// ask's end is a daemon that does not hold it — the next ask then waits 2 ms, doubling to 50
	deadline := time.now().add(time.Duration(wait_ms) * time.millisecond)
	mut back := 2
	for {
		left := (deadline - time.now()).milliseconds()
		ask := if left > sxj_since_ask_ms { sxj_since_ask_ms } else if left < 1 { i64(1) } else { left }
		t0 := time.now()
		r := jrn_served_route_wait('journal-since', args, ask)?
		if is_err_value(r) || !sxj_served_empty(r) || time.now() >= deadline {
			return r
		}
		if time.since(t0).milliseconds() < ask / 2 {
			time.sleep(time.Duration(back) * time.millisecond)
			back = if back * 2 > 50 { 50 } else { back * 2 }
		}
	}
	return none
}

// one ask of a served since wait: the daemon holds it this long at most. A session runs one
// exchange at a time, so another call on the same session waits behind an ask at most this long;
// an idle 30 s wait sends 60 asks (cx-platform-store#195's bar: 100)
const sxj_since_ask_ms = i64(500)

fn sxj_served_empty(r cx.Node) bool {
	return r.is_element() && r.element().name == code.seq_marker_name && r.element().items.len == 0
}

fn jrn_served_route_once(name string, args []cx.Node) ?cx.Node {
	return jrn_served_route_wait(name, args, 0)
}

// jrn_served_route_wait — jrn_served_route_once; wait_ms > 0 asks the daemon to hold an empty
// journal-since that long (wait-ms=, cx-platform-store#195)
fn jrn_served_route_wait(name string, args []cx.Node, wait_ms i64) ?cx.Node {
	if stdatomic.load_u64(&g_xcl_served_sessions) == 0 || args.len == 0
		|| name !in sxj_served_names {
		return none
	}
	j, _, ok := jrn_get_open(args[0])
	if !ok || j.group != '' || j.placed {
		return none
	}
	msh := store_lookup(j.store_id) or { return none }
	rb := msh.remote
	if rb == unsafe { nil } || rb.xsp == unsafe { nil } {
		return none
	}
	feats := xcl_features(rb) or { return none }
	if !feats.split(' ').contains(sxj_served_feature) {
		return none
	}
	mut attrs := 'tenant="${sw_msg_esc(j.tenant)}"'
	mut sidx := 2
	match name {
		'journal-append' {
			// only a journal opened with lane "run" appends through the daemon; any other keeps
			// main's object-wire append (and #188's refusal on a laned stream)
			if args.len < 3 || !j.run_lane {
				return none
			}
			r := jrn_append_all_xsp(j, msh, jrn_seq([args[1]]), args[2], cx.mk_null(), false)?
			stdatomic.add_u64(&g_xcl_served_calls, 1)
			if is_err_value(r) {
				return r
			}
			if r.is_element() && r.element().items.len == 1 {
				return r.element().items[0]
			}
			return r
		}
		'journal-read' {
			// (journal, seq, stream?)
			if args.len > 3 {
				return none
			}
			seq := jrn_arg_int(if args.len > 1 { args[1] } else { cx.mk_empty_map() }) or {
				return none
			}
			attrs += ' seq=${seq}'
		}
		'journal-since' {
			// (journal, from, stream?, opts?) — stdlib since always passes opts ({} by default);
			// wait-ms is jrn_served_since_wait's, the rest of opts applies to the answer below
			if args.len > 4 || (args.len == 4 && !args[3].is_map_node()) {
				return none
			}
			from := jrn_arg_int(if args.len > 1 { args[1] } else { cx.mk_empty_map() }) or {
				return none
			}
			attrs += ' from=${from}'
			if wait_ms > 0 {
				attrs += ' wait-ms=${wait_ms}'
			}
		}
		'journal-source' {
			// one stream's retained entries = journal-since from 0 on the daemon's handle; the
			// stream set (`*`) keeps the object wire (a laned stream answers #188's refusal)
			if args.len > 2 || jrn_opt_stream(args, 1) == jrn_all_streams {
				return none
			}
			attrs += ' from=0'
			sidx = 1
		}
		'journal-slice' {
			// (journal, from, to, stream?, opts?) — opts apply to the answer below
			if args.len > 5 || (args.len == 5 && !args[4].is_map_node()) {
				return none
			}
			from := jrn_arg_int(if args.len > 1 { args[1] } else { cx.mk_empty_map() }) or {
				return none
			}
			to := jrn_arg_int(if args.len > 2 { args[2] } else { cx.mk_empty_map() }) or {
				return none
			}
			attrs += ' from=${from} to=${to}'
			sidx = 3
		}
		'journal-head', 'journal-head-fresh' {
			// (journal, stream?)
			if args.len > 2 {
				return none
			}
			sidx = 1
		}
		'journal-verify' {
			// (journal, opts?) — opts: from / to / stream
			if args.len > 2 {
				return none
			}
			if args.len > 1 {
				if !args[1].is_map_node() {
					return none
				}
				for k in ['from', 'to'] {
					if v := jrn_map_get(args[1], k) {
						attrs += ' ${k}=${v.i64()}'
					}
				}
				if v := jrn_map_get(args[1], 'stream') {
					if !jrn_is_default(v) {
						attrs += ' stream="${sw_msg_esc(v)}"'
					}
				}
			}
			sidx = -1
		}
		else {
			return none
		}
	}
	if sidx >= 0 {
		stream := jrn_opt_stream(args, sidx)
		if !jrn_is_default(stream) {
			attrs += ' stream="${sw_msg_esc(stream)}"'
		}
	}
	verb := match name {
		'journal-head-fresh' { 'journal-head' }
		'journal-source' { 'journal-since' }
		else { name }
	}
	req := '[${verb} ${attrs}]'
	stdatomic.add_u64(&g_xcl_served_calls, 1)
	if verb in ['journal-slice', 'journal-since'] {
		events, r, okx := xcl_stream(rb, verb, req)
		if !okx || xcl_is_err(r) {
			return r
		}
		mut items := []cx.Node{cap: events.len}
		for ev in events {
			b := sx_bytes_child(ev, 'body') or { continue }
			doc := cx.bin_to_doc(b) or { continue }
			if doc.elements.len > 0 {
				items << doc.elements[0]
			}
		}
		// slice's / since's opts (at-seq refusal, valid-at projection) as the local read applies them
		oidx := match name {
			'journal-slice' { 4 }
			'journal-since' { 3 }
			else { -1 }
		}
		if oidx > 0 && args.len > oidx {
			projected, perr, pok := jrn_read_opts_project(args, oidx, name.all_after('journal-'),
				items)
			if !pok {
				return perr
			}
			items = projected.clone()
		}
		if items.len == 0 {
			return jrn_empty()
		}
		return jrn_seq(items)
	}
	r, okx := xcl_exchange(rb, verb, req)
	if !okx || xcl_is_err(r) {
		return r
	}
	if !r.is_element() {
		return xcl_unreachable(verb, 'unreadable answer')
	}
	e := r.element()
	match verb {
		'journal-read' {
			if e.attr('present') != 'true' {
				return jrn_empty()
			}
			return sxj_served_body(e) or { xcl_unreachable(verb, 'unreadable entry') }
		}
		'journal-head' {
			return sxj_served_body(e) or { xcl_unreachable(verb, 'unreadable head') }
		}
		else {
			// journal-verify: the [verification …] value verbatim
			return r
		}
	}
}

fn sxj_served_body(e cx.Element) ?cx.Node {
	b := sx_bytes_child(e, 'body')?
	doc := cx.bin_to_doc(b) or { return none }
	if doc.elements.len == 0 {
		return none
	}
	return doc.elements[0]
}


// jrn_served_rb — the store's XSP session when its daemon confirmed store-journal-served; none
// for every other mount. Not gated on g_xcl_served_sessions: an open or attach may be the
// session's first exchange (JUDGE-175 step 2, design-store151x 16:15 ET 12-11).
fn jrn_served_rb(store_id int) ?&RemoteBackend {
	msh := store_lookup(store_id) or { return none }
	rb := msh.remote
	if rb == unsafe { nil } || rb.xsp == unsafe { nil } {
		return none
	}
	feats := xcl_features(rb) or { return none }
	if !feats.split(' ').contains(sxj_served_feature) {
		return none
	}
	return rb
}

// jrn_served_head — the default stream's head of `tenant` through journal-head on a served
// session: (served, seq, hash, fault). served false: the mount is not served, the caller reads
// the head alias as before. A laned stream's head alias is refused on the wire (CXER5029,
// cx-platform-store#188), so open / attach / reload of a served journal read it here: the daemon's
// handle answers the run lane's head as well as the documents form's. seq 0: no head.
fn jrn_served_head(store_id int, tenant string) (bool, int, string, ?cx.Node) {
	rb := jrn_served_rb(store_id) or { return false, 0, '', none }
	r, okx := xcl_exchange(rb, 'journal-head', '[journal-head tenant="${sw_msg_esc(tenant)}"]')
	if !okx || xcl_is_err(r) {
		return true, 0, '', r
	}
	if !r.is_element() {
		return true, 0, '', xcl_unreachable('journal-head', 'unreadable answer')
	}
	b := sx_bytes_child(r.element(), 'body') or {
		return true, 0, '', xcl_unreachable('journal-head', 'unreadable head')
	}
	doc := cx.bin_to_doc(b) or {
		return true, 0, '', xcl_unreachable('journal-head', 'unreadable head')
	}
	stdatomic.add_u64(&g_xcl_served_calls, 1)
	if doc.elements.len == 0 || !doc.elements[0].is_element()
		|| doc.elements[0].element().name != 'entry' {
		return true, 0, '', none
	}
	e := doc.elements[0].element()
	hs := jrn_entry_attr(e, 'seq').int()
	hh := jrn_entry_attr(e, 'hash')
	if hs < 1 || hh == '' {
		return true, 0, '', none
	}
	return true, hs, hh, none
}

// jrn_lane_run_check — lane "run" at open (JUDGE-175 (ii)): a remote mount must be an XSP session
// whose daemon confirmed store-journal-served (an older daemon refuses it); a local store takes
// the run lane by its own rule, so the option asks nothing of it
fn jrn_lane_run_check(store_id int, url string) ?cx.Node {
	msh := store_lookup(store_id) or { return none }
	if msh.remote == unsafe { nil } {
		return none
	}
	if _ := jrn_served_rb(store_id) {
		return none
	}
	return mk_err(jrn_err_arg_invalid, 'E_JOURNAL_ARG_INVALID: lane "run" needs a store daemon that confirms ${sxj_served_feature} (${store_url_redact_userinfo(url)} does not)')
}

// jrn_served_append_privileged — the privileged append (audit:emit's record) on a journal opened
// with lane "run" on a session whose daemon confirmed store-journal-served
// (cx-platform-store#203): one journal-append-all of the one event with reserved="audit", so the
// daemon chains it from the stream's head on its lane. The documents-form append it replaces read
// the head alias `cx-journal/head/<tenant>/s/cx:audit`, which that daemon refuses for a laned
// stream (CXER5029, cx-platform-store#188). none: any other journal, and the cx:erasure stream,
// append here as before.
fn jrn_served_append_privileged(args []cx.Node) ?cx.Node {
	if stdatomic.load_u64(&g_xcl_served_sessions) == 0 || args.len < 3 {
		return none
	}
	if (jrn_map_stream(args[2]) or { '' }) == jrn_erase_stream {
		return none
	}
	j, _, ok := jrn_get_open(args[0])
	if !ok || !j.run_lane || j.group != '' || j.placed || j.read_only {
		return none
	}
	rb := jrn_served_rb(j.store_id) or { return none }
	feats := xcl_features(rb) or { return none }
	if !feats.split(' ').contains(sxj_append_all_feature) {
		return none
	}
	if d := cap_guard('net', 'store xsp journal-append-all') {
		return d
	}
	rid := (crypto_random_octets(16) or { return none }).hex()
	ov := if args.len > 3 { args[3] } else { cx.mk_null() }
	verb := sxj_append_all_verb_lane(j.tenant, rid, true, jrn_seq([args[1]]), args[2], jrn_opts_wire(ov,
		args.len > 3)).replace_once('[journal-append-all ', '[journal-append-all reserved="audit" ')
	mut r, mut okx := xcl_exchange(rb, 'journal-append-all', verb)
	if !okx {
		// the same rid: a page the daemon committed is answered from its window, never twice
		r, okx = xcl_exchange(rb, 'journal-append-all', verb)
		if !okx {
			return r
		}
	}
	stdatomic.add_u64(&g_xcl_served_calls, 1)
	if xcl_is_err(r) {
		return r
	}
	if r.is_element() && r.element().name == 'journal-append-all-result' {
		re := r.element()
		mut v := cx.mk_null()
		if re.items.len == 1 && !(re.items[0].is_element() && re.items[0].element().name == 'body') {
			v = re.items[0]
		} else if dv := sxj_decode_value(re, 'body') {
			v = dv
		} else {
			return xcl_unreachable('journal-append-all', 'unreadable answer')
		}
		if v.is_element() && v.element().items.len == 1 {
			return v.element().items[0]
		}
		return v
	}
	return xcl_unreachable('journal-append-all', 'unreadable answer')
}
