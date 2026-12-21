module store

import code { mk_err }
import cx

// store_served_lane_188.v — a daemon never answers a journal stream it holds on the run lane as
// the documents form says it is (https://github.com/cx-home/cx-platform-store/issues/188,
// SOUNDNESS).
//
// A journal written on a file:// store takes the run lane (journal_run.v): its entries are
// frames in run records with a run head in the store's run directory, and a laned commit moves
// no head alias and writes no entry alias. A client on a store wire (the XSP store profile —
// cx-store:// over TLS, cx-store+xsp:// — and the profile op path the cx-store+grpc(s):// adapter
// routes through, svc_profile_data_op) composes its journal from the daemon's aliases and documents — `cx-journal/head/…` and
// `cx-journal/entry/…` (stdlib_journal.v). For a laned stream those say nothing of the lane: the
// client read the journal empty, and its append wrote a second seq 1 with prev-hash genesis.
//
// So the daemon refuses, with CXER5029 E_XSP_STORE_JOURNAL_LANE (xsp_store_profile.md §4.2; one
// code on every wire — DESIGN-188), every wire read or write of a
// journal alias of a stream its run directory holds: the client's head / read / since / slice /
// verify answer that err (a refused alias read is answered, never read as an empty stream:
// journal_refused_read_test.v) and its append writes nothing. The journal's own process — the
// daemon's host, a file:// open — reads and appends on the lane as before. The XSP wire gets the
// lane's true reads with https://github.com/cx-home/cx-platform-store/issues/175 step 2 (the
// daemon's pushdown verbs); until then it refuses too. An s3:// store has no daemon and never
// holds laned entries: jrn_run_lane_takes keeps every remote mount off the lane, and the lane
// writes only to mem:// and pack (file://) backends.

// the refusal's code: the store profile's own (xsp_store_profile.md §4.2), on every wire
const sx_err_journal_lane = 'cx-err:CXER5029' // E_XSP_STORE_JOURNAL_LANE

// the profile op path's status for it: 409, the request conflicts with the store's state
const svc_lane_status = 409

const svc_lane_head_pfx = 'cx-journal/head/'
const svc_lane_entry_pfx = 'cx-journal/entry/'

// svc_lane_alias_stream — the (tenant, stream) of a journal head or entry alias
// (jrn_head_alias_s / jrn_entry_alias_s); ok false for any other name
fn svc_lane_alias_stream(name string) (string, string, bool) {
	mut rest := ''
	if name.starts_with(svc_lane_head_pfx) {
		rest = name[svc_lane_head_pfx.len..]
	} else if name.starts_with(svc_lane_entry_pfx) {
		// the entry alias ends in its seq: `<tenant>/<seq>`, `<tenant>/s/<stream>/<seq>`
		slash := name.last_index('/') or { return '', '', false }
		if slash < svc_lane_entry_pfx.len {
			return '', '', false
		}
		rest = name[svc_lane_entry_pfx.len..slash]
	} else {
		return '', '', false
	}
	if rest == '' {
		return '', '', false
	}
	if i := rest.index('/s/') {
		return rest[..i], rest[i + 3..], true
	}
	return rest, jrn_default_stream, true
}

// svc_lane_refusal — the err a wire op on alias `name` of mount `local` answers when the alias
// is a journal head or entry alias of a stream the mount's run directory holds entries of; none
// otherwise (every other alias, a stream in the documents form, a mount with no run lane)
fn svc_lane_refusal(local cx.Node, name string) ?cx.Node {
	if !name.starts_with('cx-journal/') {
		return none
	}
	tenant, stream, ok := svc_lane_alias_stream(name)
	if !ok {
		return none
	}
	ms := store_for_guard(local) or { return none }
	id := store_handle_of(local) or { return none }
	if !svc_lane_holds(ms, id, tenant, stream) {
		return none
	}
	return mk_err(sx_err_journal_lane,
		'E_XSP_STORE_JOURNAL_LANE: journal stream ${stream} of tenant ${tenant} holds run-lane entries this wire cannot carry — its aliases do not name them; read and append it on the daemon\'s host (cx-platform-store#188), or from a client that opens it with lane "run" over a daemon that confirms store-journal-served (cx-platform-store#175)')
}

// svc_lane_refusal_any — svc_lane_refusal of the first of `names` refused
fn svc_lane_refusal_any(local cx.Node, names []string) ?cx.Node {
	for n in names {
		if e := svc_lane_refusal(local, n) {
			return e
		}
	}
	return none
}

// svc_lane_holds — the mount's run directory holds entries of (tenant, stream): loaded at the
// first touch (jrn_run_dir with make: a served mount no append of this process touched has no
// directory yet), read only where runs can be (jrn_run_dir_head's rule). The default stream is
// keyed under either spelling.
fn svc_lane_holds(ms &MemStore, store_id int, tenant string, stream string) bool {
	if ms.backend == 'mem' {
		if !g_jrn_run_lane {
			return false
		}
	} else if ms.obj_pack == unsafe { nil } {
		return false
	} else if !g_jrn_run_lane && !ms.obj_pack.runs_ok() {
		return false
	}
	mut dir := jrn_run_dir(store_id, true)
	if dir == unsafe { nil } {
		return false
	}
	keys := if jrn_is_default(stream) {
		[jrn_run_key(tenant, jrn_default_stream), jrn_run_key(tenant, '')]
	} else {
		[jrn_run_key(tenant, stream)]
	}
	dir.mu.rlock()
	defer {
		dir.mu.runlock()
	}
	for k in keys {
		if st := dir.streams[k] {
			if st.runs.len > 0 {
				return true
			}
		}
	}
	return false
}

// svc_lane_refusal_of — a wire answer's body that is this refusal ([err code=CXER5029 …]), as
// the err node; none for any other body (the client's alias write maps its other statuses)
fn svc_lane_refusal_of(body string) ?cx.Node {
	if !body.contains('CXER5029') {
		return none
	}
	d := cx.parse(body) or { return none }
	if d.elements.len > 0 && d.elements[0].is_element()
		&& d.elements[0].element().attr('code') == sx_err_journal_lane {
		return d.elements[0]
	}
	return none
}
