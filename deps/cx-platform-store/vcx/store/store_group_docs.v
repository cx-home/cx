module store

import code { is_err_value, mk_err, render_canonical }
import cx
import os
import time

// store_group_docs.v — a group's documents (cx-platform-store#45;
// distributed_store.md §5.5 "A group's documents"). A put on a placed store
// is an append on the tenant's journal stream `doc:` + the document's content
// address, its event `[doc-put <document>]`; a delete is `[doc-delete]` on
// the same stream; an alias set or removed is `[alias-set target=]` or
// `[alias-delete]` on stream `alias:` + its name. Every voter applies them in
// its group's log order, the same way, to the group's document view: a
// mem:// store per group on that voter holding the group's documents (each
// with the stamp of the put that holds it) and aliases. The view is derived:
// when it is missing it is rebuilt from the replica's journal (every doc:
// stream whose newest entry is a put, in (stamp, address) order, then every
// alias: stream whose newest entry is a set). The journal is the authority.

const grp_doc_prefix = 'doc:'
const grp_alias_prefix = 'alias:'

fn grp_is_doc_stream(stream string) bool {
	return stream.starts_with(grp_doc_prefix) || stream.starts_with(grp_alias_prefix)
}

fn grp_doc_refusal(group string, stream string, msg string) cx.Node {
	return mk_err(sx_err_group, 'group ${group}: stream ${stream}: ${msg}')
}

// the stream's head seq and its newest entry's event (none when empty)
fn grp_stream_newest(h cx.Node, stream string) (int, ?cx.Element) {
	mut j, _, ok := jrn_get_open(h)
	if !ok {
		return 0, none
	}
	jrn_refresh_head(mut j, stream)
	st := jrn_named_get(j, stream) or { return 0, none }
	seq := st.head_seq
	if seq == 0 {
		return 0, none
	}
	e := jrn_read([h, jrn_int(seq), jrn_str(stream)]) or { return seq, none }
	if ev := grp_entry_event(e) {
		return seq, ev
	}
	return seq, none
}

// the [event] an entry carries, as an element
fn grp_entry_event(e cx.Node) ?cx.Element {
	if is_err_value(e) || !e.is_element() {
		return none
	}
	for c in e.element().items {
		if c.is_element() && c.element().name == 'event' {
			for it in c.element().items {
				if it.is_element() {
					return *it.element()
				}
			}
		}
	}
	return none
}

fn grp_is_entry(r cx.Node) bool {
	return !is_err_value(r) && r.is_element() && r.element().name == 'entry'
}

// doc_append applies one entry on a doc: or alias: stream (caller holds
// gj.mu and the store's flush hold): it checks the entry, appends what
// §5.5 says, and applies it to the view.
fn (mut gs GroupServe) doc_append(mut gj GroupJournal, mut ms MemStore, group string, h cx.Node, stream string, event cx.Node, stamp GrpHlc, args []cx.Node) cx.Node {
	if !event.is_element() {
		return grp_doc_refusal(group, stream, 'the entry is not a document put, delete or alias')
	}
	ev := event.element()
	view := gj.view_attach() or { return grp_doc_refusal(group, stream, err.msg()) }
	mut vms, verr, vok := store_get_open(view)
	if !vok {
		return verr
	}
	seq, newest := grp_stream_newest(h, stream)
	holds := if n := newest {
		n.name in ['doc-put', 'alias-set']
	} else {
		false
	}
	if stream.starts_with(grp_doc_prefix) {
		addr := stream[grp_doc_prefix.len..]
		match ev.name {
			'doc-put' {
				if ev.attrs.len != 0 || ev.items.len != 1 || !ev.items[0].is_element() {
					return grp_doc_refusal(group, stream, 'a put holds one document')
				}
				doc := ev.items[0]
				own := cx.cx_text_hash(render_canonical(doc)) or {
					return grp_doc_refusal(group, stream, 'the document has no address: ${err.msg()}')
				}
				if own != addr {
					return grp_doc_refusal(group, stream, 'the document\'s address is ${own}')
				}
				if holds {
					// the stream holds the document: store.md §5's dedup
					return jrn_read([h, jrn_int(seq), jrn_str(stream)]) or {
						grp_doc_refusal(group, stream, 'read failed')
					}
				}
				// the view takes the put first, so a put the store refuses
				// (store.md §5, §6.7) refuses here and appends nothing
				pr := store_stdlib_builtin('store-put-doc', [view, doc]) or {
					return grp_doc_refusal(group, stream, 'the view took no put')
				}
				if is_err_value(pr) {
					return pr
				}
				put := cx.mk_element(cx.Element{
					name:  'doc-put'
					attrs: [cx.Attribute{
						name:  'stamp'
						value: cx.sv_of(stamp.str())
					}]
					items: [doc]
				})
				mut a := args.clone()
				a[1] = put
				r := grp_lag_append(mut ms, group, h, stream, a)
				if grp_is_entry(r) {
					gj.stamps[addr] = stamp
					gj.recent << GrpRecent{addr, stamp}
				} else {
					store_delete_local(mut vms, addr)
				}
				return r
			}
			'doc-delete' {
				if ev.attrs.len != 0 || ev.items.len != 0 {
					return grp_doc_refusal(group, stream, 'a delete holds nothing')
				}
				if !holds {
					return cx.mk_bool(false)
				}
				mut a := args.clone()
				a[1] = cx.mk_element(cx.Element{
					name:  'doc-delete'
					attrs: [cx.Attribute{
						name:  'stamp'
						value: cx.sv_of(stamp.str())
					}]
				})
				r := grp_lag_append(mut ms, group, h, stream, a)
				if grp_is_entry(r) {
					store_delete_local(mut vms, addr)
					gj.stamps.delete(addr)
					gj.recent << GrpRecent{addr, stamp}
				}
				return r
			}
			else {
				return grp_doc_refusal(group, stream, 'the entry is not a document put or delete')
			}
		}
	}
	name := stream[grp_alias_prefix.len..]
	match ev.name {
		'alias-set' {
			target := ev.attr('target')
			if ev.attrs.len != 1 || ev.items.len != 0 || target == '' {
				return grp_doc_refusal(group, stream, 'an alias set names its target')
			}
			if serr := store_addr_shape_err(target) {
				return serr
			}
			r := grp_lag_append(mut ms, group, h, stream, args)
			if grp_is_entry(r) {
				// the target may live in another group: the view holds the
				// name, as the placed store's alias stream does
				store_alias_set_local(mut vms, name, target)
			}
			return r
		}
		'alias-delete' {
			if ev.attrs.len != 0 || ev.items.len != 0 {
				return grp_doc_refusal(group, stream, 'an alias delete holds nothing')
			}
			r := grp_lag_append(mut ms, group, h, stream, args)
			if grp_is_entry(r) {
				store_alias_delete_local(mut vms, name)
			}
			return r
		}
		else {
			return grp_doc_refusal(group, stream, 'the entry is not an alias set or delete')
		}
	}
}

// view_attach answers the group's document view, rebuilding it from the
// journal when it is missing (caller holds gj.mu)
fn (mut gj GroupJournal) view_attach() !cx.Node {
	if gj.view_open {
		return gj.view
	}
	v := store_open_impl('mem://', '', '', false, true, map[string]string{})
	if is_err_value(v) {
		return error('group ${gj.group}: cannot open the document view: ${render_canonical(v)}')
	}
	gj.view = v
	gj.stamps = map[string]GrpHlc{}
	gj.recent = []GrpRecent{}
	gj.view_rebuild() or {
		store_stdlib_builtin('store-close', [v]) or {}
		gj.stamps = map[string]GrpHlc{}
		return err
	}
	gj.view_open = true
	return v
}

struct GrpRecent {
	addr  string
	stamp GrpHlc
}

struct GrpViewDoc {
	addr  string
	stamp GrpHlc
	doc   cx.Node
}

fn (mut gj GroupJournal) view_rebuild() ! {
	h := gj.attach()!
	j, _, ok := jrn_get_open(h)
	if !ok {
		return error('group ${gj.group}: journal closed')
	}
	names := jrn_stream_names(j)
	// the groups a daemon votes in for one tenant share its mount, so this
	// journal holds the other groups' streams too (cx-platform-store#97): a
	// stream is this group's when the group applied an entry of it — the
	// timestamp index names it (grp_hlc_alias, set by every stamped append
	// and by a move's ingest, never dropped by the window)
	lms := store_lookup(j.store_id) or { return error('group ${gj.group}: store gone') }
	mut docs := []GrpViewDoc{}
	mut aliases := map[string]string{}
	mut recent := []GrpRecent{}
	for s in names {
		if !grp_is_doc_stream(s) {
			continue
		}
		if store_alias(lms, '${grp_hlc_alias}${gj.group}/${grp_stream_key(s).bytes().hex()}') == none {
			continue
		}
		_, newest := grp_stream_newest(h, s)
		n := newest or { continue }
		if s.starts_with(grp_doc_prefix) && n.name in ['doc-put', 'doc-delete'] {
			recent << GrpRecent{s[grp_doc_prefix.len..], grp_hlc_parse(n.attr('stamp')) or {
				GrpHlc{}
			}}
		}
		if s.starts_with(grp_doc_prefix) && n.name == 'doc-put' && n.items.len == 1 {
			docs << GrpViewDoc{
				addr:  s[grp_doc_prefix.len..]
				stamp: grp_hlc_parse(n.attr('stamp')) or { GrpHlc{} }
				doc:   n.items[0]
			}
		} else if s.starts_with(grp_alias_prefix) && n.name == 'alias-set' {
			aliases[s[grp_alias_prefix.len..]] = n.attr('target')
		}
	}
	docs.sort_with_compare(fn (a &GrpViewDoc, b &GrpViewDoc) int {
		if a.stamp.less(b.stamp) {
			return -1
		}
		if b.stamp.less(a.stamp) {
			return 1
		}
		return if a.addr < b.addr {
			-1
		} else if a.addr > b.addr {
			1
		} else {
			0
		}
	})
	mut vms, verr, vok := store_get_open(gj.view)
	if !vok {
		return error('group ${gj.group}: the document view: ${render_canonical(verr)}')
	}
	for d in docs {
		r := store_stdlib_builtin('store-put-doc', [gj.view, d.doc]) or {
			return error('group ${gj.group}: the document view took no put of ${d.addr}')
		}
		if is_err_value(r) {
			return error('group ${gj.group}: the document view refused ${d.addr}: ${render_canonical(r)}')
		}
		gj.stamps[d.addr] = d.stamp
	}
	recent.sort_with_compare(fn (a &GrpRecent, b &GrpRecent) int {
		return if a.stamp.less(b.stamp) {
			-1
		} else if b.stamp.less(a.stamp) {
			1
		} else {
			0
		}
	})
	gj.recent = recent
	mut keys := aliases.keys()
	keys.sort()
	for k in keys {
		store_alias_set_local(mut vms, k, aliases[k])
	}
}

fn (mut gj GroupJournal) view_close() {
	if gj.view_open {
		store_stdlib_builtin('store-close', [gj.view]) or {}
	}
	gj.view_open = false
	gj.stamps = map[string]GrpHlc{}
	gj.recent = []GrpRecent{}
}

// doc_view answers the group's document view (rebuilt when missing)
fn (mut gs GroupServe) doc_view(group string) !cx.Node {
	mut gj := gs.journals[group] or { return error('no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	return gj.view_attach()
}

// drop_doc_view closes the group's document view; the next use rebuilds it
fn (mut gs GroupServe) drop_doc_view(group string) {
	mut gj := gs.journals[group] or { return }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	gj.view_close()
}

// doc_stamp answers the stamp of the put that holds `addr` in the group's view
fn (mut gs GroupServe) doc_stamp(group string, addr string) ?GrpHlc {
	mut gj := gs.journals[group] or { return none }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	gj.view_attach() or { return none }
	return gj.stamps[addr] or { return none }
}


// the stamp of the put that held stream's document at `t` (none when the
// stream's newest entry stamped at or below t is a delete, or there is none)
fn grp_doc_put_at(h cx.Node, stream string, t GrpHlc) ?GrpHlc {
	seq, _ := grp_stream_newest(h, stream)
	for i := seq; i >= 1; i-- {
		e := jrn_read([h, jrn_int(i), jrn_str(stream)]) or { return none }
		ev := grp_entry_event(e) or { return none }
		st := grp_hlc_parse(ev.attr('stamp')) or { return none }
		if t.less(st) {
			continue
		}
		return if ev.name == 'doc-put' { st } else { none }
	}
	return none
}

// live_at answers the documents the group held at `t`, each with the stamp
// of the put that held it, in (stamp, address) order (§5.5): the view's
// documents, except that every stream changed after t answers its newest
// entry stamped at or below t. The caller holds gj.mu and the view.
fn (mut gj GroupJournal) live_at(h cx.Node, t GrpHlc) []GrpRecent {
	mut live := gj.stamps.clone()
	mut seen := map[string]bool{}
	for i := gj.recent.len - 1; i >= 0; i-- {
		rc := gj.recent[i]
		if !t.less(rc.stamp) {
			break
		}
		if rc.addr in seen {
			continue
		}
		seen[rc.addr] = true
		live.delete(rc.addr)
		if st := grp_doc_put_at(h, grp_doc_prefix + rc.addr, t) {
			live[rc.addr] = st
		}
	}
	mut docs := []GrpRecent{}
	for a, st in live {
		docs << GrpRecent{a, st}
	}
	docs.sort_with_compare(fn (a &GrpRecent, b &GrpRecent) int {
		if a.stamp.less(b.stamp) {
			return -1
		}
		if b.stamp.less(a.stamp) {
			return 1
		}
		return if a.addr < b.addr {
			-1
		} else if a.addr > b.addr {
			1
		} else {
			0
		}
	})
	return docs
}

// doc_live_at answers the addresses of the documents the group held at `t`,
// in (stamp, address) order (§5.5)
fn (mut gs GroupServe) doc_live_at(group string, t GrpHlc) ![]string {
	mut gj := gs.journals[group] or { return error('no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	gj.view_attach()!
	h := gj.attach()!
	return gj.live_at(h, t).map(it.addr)
}

// the document of the put that held stream's document at `t` (none as for
// grp_doc_put_at)
fn grp_doc_held_at(h cx.Node, stream string, t GrpHlc) ?cx.Node {
	seq, _ := grp_stream_newest(h, stream)
	for i := seq; i >= 1; i-- {
		e := jrn_read([h, jrn_int(i), jrn_str(stream)]) or { return none }
		ev := grp_entry_event(e) or { return none }
		st := grp_hlc_parse(ev.attr('stamp')) or { return none }
		if t.less(st) {
			continue
		}
		return if ev.name == 'doc-put' && ev.items.len == 1 { ev.items[0] } else { none }
	}
	return none
}

// GrpRow is one row of a group's answer at T (§5.5 The query): the match as
// the store's query answers it, its document's address and the stamp of the
// put that held that document at T
struct GrpRow {
	addr  string
	stamp GrpHlc
	row   cx.Node
}

// doc_query_at answers the group's rows for `path` at `t` (§5.5 The query):
// the documents held at t, read through the group's document view (its
// §6.5–§6.8 indexes seek as on one node), each row carrying its document's
// stamp, in (stamp, address) order and document order within a document. A
// document held at t that the view no longer holds (deleted after t) is
// read from its journal entry. A path the store refuses answers that
// refusal (ok false), as the store's query does.
fn (mut gs GroupServe) doc_query_at(group string, path string, t GrpHlc) ([]GrpRow, cx.Node, bool) {
	mut gj := gs.journals[group] or {
		return []GrpRow{}, grp_doc_refusal(group, '', 'no group ${group}'), false
	}
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	gj.view_attach() or { return []GrpRow{}, grp_doc_refusal(group, '', err.msg()), false }
	h := gj.attach() or { return []GrpRow{}, grp_doc_refusal(group, '', err.msg()), false }
	live := gj.live_at(h, t)
	mut held := map[string]bool{}
	for d in live {
		held[d.addr] = true
	}
	vms, verr, vok := store_get_open(gj.view)
	if !vok {
		return []GrpRow{}, verr, false
	}
	pairs, qerr, qok := store_query_scan(vms, path)
	if !qok {
		return []GrpRow{}, qerr, false
	}
	mut by := map[string][]cx.Node{}
	for p in pairs {
		if p.hash in held {
			mut l := by[p.hash] or { []cx.Node{} }
			l << p.node
			by[p.hash] = l
		}
	}
	// the documents held at t that the view no longer holds
	mut gone := []cx.Node{}
	for d in live {
		if d.addr !in gj.stamps {
			doc := grp_doc_held_at(h, grp_doc_prefix + d.addr, t) or {
				return []GrpRow{}, grp_doc_refusal(group, grp_doc_prefix + d.addr,
					'the journal holds no put of the document at its stamp'), false
			}
			gone << doc
		}
	}
	if gone.len > 0 {
		s := store_open_impl('mem://', '', '', false, true, map[string]string{})
		defer {
			store_stdlib_builtin('store-close', [s]) or {}
		}
		for doc in gone {
			r := store_stdlib_builtin('store-put-doc', [s, doc]) or { cx.mk_null() }
			if is_err_value(r) {
				return []GrpRow{}, grp_doc_refusal(group, '', 'a document held at the timestamp could not be read'), false
			}
		}
		sms, serr, sok := store_get_open(s)
		if !sok {
			return []GrpRow{}, serr, false
		}
		gpairs, gerr, gok := store_query_scan(sms, path)
		if !gok {
			return []GrpRow{}, gerr, false
		}
		for p in gpairs {
			mut l := by[p.hash] or { []cx.Node{} }
			l << p.node
			by[p.hash] = l
		}
	}
	mut rows := []GrpRow{}
	for d in live {
		for n in by[d.addr] or { []cx.Node{} } {
			rows << GrpRow{d.addr, d.stamp, n}
		}
	}
	return rows, cx.mk_null(), true
}

// doc_query answers the group's rows for `path` at `t` at its leaseholder
// (§5.5 The query): the read-at-T barrier (GroupHost.read_at — the HLC past
// t, every entry of the log applied), then the rows at t. Off the
// leaseholder, or when the barrier cannot complete within `timeout`, it
// refuses naming the group: never a partial answer.
fn (mut gs GroupServe) doc_query(group string, path string, t GrpHlc, timeout time.Duration) ([]GrpRow, cx.Node, bool) {
	mut h := gs.host
	h.read_at(group, t, timeout) or {
		return []GrpRow{}, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: no read at ${t.str()}: ${err.msg()}'), false
	}
	return gs.doc_query_at(group, path, t)
}

// GrpAnswer is one group's answer to a scattered query (§5.5 The query):
// its rows at T, or its refusal
struct GrpAnswer {
	group string
	rows  []GrpRow
	err   cx.Node
	ok    bool
	// the group's explain item ([group name= rows= …]), on an explain
	plan cx.Node
	// its ranked-text items (§5.5 Ranked text: [ft-stats …], [ft-hit …],
	// [ft-rank …]), in the order it sent them
	extra []cx.Node
mut:
	// the request's round trip at the handle (µs): what the group's share
	// cost the query
	us i64
}

struct GrpGathered {
	row GrpRow
	seq int
}

// grp_gather merges the groups' answers at T (§5.5 The query): by (stamp,
// content address), then document order within one document — a document
// lives in one group, whose rows for it arrive in order; `limit` > 0 keeps
// the first rows of the merge. A group that refused fails the whole query
// with its refusal, naming the group: never a partial answer.
fn grp_gather(answers []GrpAnswer, limit int) ([]GrpRow, cx.Node, bool) {
	mut all := []GrpGathered{}
	for a in answers {
		if !a.ok {
			return []GrpRow{}, grp_name_refusal(a.group, a.err), false
		}
		for r in a.rows {
			all << GrpGathered{r, all.len}
		}
	}
	all.sort_with_compare(fn (a &GrpGathered, b &GrpGathered) int {
		if a.row.stamp.less(b.row.stamp) {
			return -1
		}
		if b.row.stamp.less(a.row.stamp) {
			return 1
		}
		if a.row.addr != b.row.addr {
			return if a.row.addr < b.row.addr { -1 } else { 1 }
		}
		return if a.seq < b.seq {
			-1
		} else if a.seq > b.seq {
			1
		} else {
			0
		}
	})
	n := if limit > 0 && limit < all.len { limit } else { all.len }
	return all[..n].map(it.row), cx.mk_null(), true
}

// grp_name_refusal answers a group's refusal with the group named in its
// message, its code unchanged
fn grp_name_refusal(group string, e cx.Node) cx.Node {
	if e.is_element() {
		el := e.element()
		code_ := el.attr('code')
		if code_ != '' {
			return mk_err(code_, 'group ${group}: ${el.attr('message')}')
		}
	}
	return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${group}: ${render_canonical(e)}')
}

// doc_query_items answers a [doc-query group= tenant= at= path= limit=?]
// request (§5.5 The query, on the store wire) from the group's rows at T:
// one [doc-row stamp= [result doc= source= …]] item per row, the result as
// a query's row rides the wire (store_wire_result_text: a scalar or text
// value typed). The caller has passed the read-at-T barrier (the server's
// gate, GroupHost.read_at). At most `limit` rows when limit= is given.
fn (mut gs GroupServe) doc_query_items(req cx.Element) ([]string, cx.Node, bool) {
	group := req.attr('group')
	gj := gs.journals[group] or {
		return []string{}, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no replication group `${group}` on this daemon'), false
	}
	if gj.tenant != req.attr('tenant') {
		return []string{}, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group `${group}` replicates no tenant `${req.attr('tenant')}`'), false
	}
	if !req.has_attr('at') || !req.has_attr('path') {
		return []string{}, mk_err(sx_err_body, 'E_XSP_STORE_BODY: doc-query needs at= and path='), false
	}
	t := grp_hlc_parse(req.attr('at')) or {
		return []string{}, mk_err(sx_err_body, 'E_XSP_STORE_BODY: doc-query at= is a stamp (wall.logical)'), false
	}
	if _ := sx_bytes_child(req, 'ft-query') {
		// §5.5 Ranked text
		return gs.doc_ft_items(group, t, req)
	}
	path := req.attr('path')
	rows, e, ok := gs.doc_query_at(group, path, t)
	if !ok {
		return []string{}, e, false
	}
	limit := if req.has_attr('limit') { req.attr('limit').int() } else { 0 }
	n := if limit > 0 && limit < rows.len { limit } else { rows.len }
	if req.attr('explain') == 'true' {
		// §5.5 explain-query: the group's own plan on its view, and its rows
		plan := gs.doc_plan(group, path)
		if is_err_value(plan) {
			return []string{}, plan, false
		}
		mut parts := []string{}
		for it in plan.element().items {
			parts << render_canonical(it)
		}
		text := '[group name="${group}" rows=${n} ${parts.join(' ')}]'
		g := cx.parse(text) or {
			return []string{}, grp_doc_refusal(group, '', 'the plan does not render'), false
		}
		return [render_canonical(g.elements[0])], cx.mk_null(), true
	}
	src := 'group:${group}#${path}'
	mut out := []string{cap: n}
	for r in rows[..n] {
		out << '[doc-row stamp="${r.stamp.str()}" ${store_wire_result_text(store_query_tuple(r.addr,
			src, r.row))}]'
	}
	return out, cx.mk_null(), true
}

// grp_doc_rows_of decodes a group's [doc-row …] items back to its rows
fn grp_doc_rows_of(items []string) ![]GrpRow {
	mut out := []GrpRow{cap: items.len}
	for it in items {
		d := cx.parse(it) or { return error('a doc-row that does not parse: ${err.msg()}') }
		if d.elements.len != 1 || !d.elements[0].is_element() {
			return error('a doc-row that is not one element')
		}
		el := d.elements[0].element()
		if el.name != 'doc-row' || el.items.len != 1 || !el.items[0].is_element() {
			return error('not a doc-row: ${it}')
		}
		st := grp_hlc_parse(el.attr('stamp')) or { return error('a doc-row without its stamp') }
		res := store_wire_result_node(*el.items[0].element())
		if !res.is_element() || res.element().items.len != 1 {
			return error('a doc-row without its result')
		}
		out << GrpRow{
			addr:  res.element().attr('doc')
			stamp: st
			row:   res.element().items[0]
		}
	}
	return out
}

// grp_doc_query_gate_locked takes a [doc-query …] (§5.5 The query): it is
// read at the group's leaseholder only, after the read-at-T barrier, and its
// rows are read off the server's lock; true when it has taken the request
// (refused it, or started the wait that serves it), false when its rows are
// ready and its stream starts now.
fn grp_doc_query_gate_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element) bool {
	key := '${c.id}/${stream}'
	if key in srv.grp_gated {
		srv.grp_gated.delete(key)
		return false
	}
	group := req.attr('group')
	mut gs := srv.groups
	g := if gs == unsafe { nil } { XspGroup{} } else { gs.group_cfg(group) or { XspGroup{} } }
	if g.name == '' || g.mount != c.mount || g.tenant != req.attr('tenant') {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_group,
			'E_XSP_STORE_GROUP: no replication group `${group}` of this mount and tenant `${req.attr('tenant')}` on this daemon'))
		return true
	}
	if r := grp_clock_refusal(mut gs, g) {
		sx_error_locked(mut srv, c.id, stream, r)
		return true
	}
	t := grp_hlc_parse(req.attr('at')) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(sx_err_body, 'E_XSP_STORE_BODY: doc-query needs at= (a stamp, wall.logical) and path='))
		return true
	}
	st := gs.host.status(group) or { GroupStatus{} }
	if !st.leaseholder {
		sx_error_locked(mut srv, c.id, stream, grp_not_leaseholder(g, st.leader))
		return true
	}
	conn_id := c.id
	spawn grp_doc_query_wait(mut srv, mut gs, g, t, req, conn_id, stream)
	return true
}

// grp_doc_query_wait passes the read-at-T barrier and reads the rows off
// the server's lock, then starts the stream that carries them, or answers
// why it cannot
fn grp_doc_query_wait(mut srv StoreXspServer, mut gs GroupServe, g XspGroup, t GrpHlc, req cx.Element, conn_id int, stream i64) {
	gs.host.read_at(g.name, t, grp_append_timeout()) or {
		msg := err.msg()
		srv.mu.lock()
		if msg.starts_with('not-leaseholder') {
			sx_error_locked(mut srv, conn_id, stream, grp_not_leaseholder(g, msg.all_after('not-leaseholder ').u32()))
		} else {
			sx_error_locked(mut srv, conn_id, stream, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: group ${g.name}: no read at ${t.str()}: ${msg}'))
		}
		srv.mu.unlock()
		return
	}
	items, e, ok := gs.doc_query_items(req)
	srv.mu.lock()
	defer {
		srv.mu.unlock()
	}
	if !ok {
		sx_error_locked(mut srv, conn_id, stream, e)
		return
	}
	mut c := srv.conns[conn_id] or { return }
	key := '${conn_id}/${stream}'
	srv.grp_doc_items[key] = items
	srv.grp_gated[key] = true
	sx_dispatch_verb_locked(mut srv, mut c, stream, req)
	srv.grp_gated.delete(key)
	srv.grp_doc_items.delete(key)
}

// ── the handle (§5.5): a document store over groups ─────────────────────

// store_placed_attach makes the store just opened on a cx-store+xsp:// URL a
// document store over groups (§5.5 Where a document lives): a placed journal
// handle of the tenant on the same daemon and identity routes its puts and
// finds its groups. none when attached; the refusal otherwise.
fn store_placed_attach(res cx.Node, url string, auth map[string]string) ?cx.Node {
	if !url.starts_with('cx-store+xsp://') {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: {placement: true} places a store over the groups of a cx-store+xsp:// daemon, not `${url}` (distributed_store.md §5.5)')
	}
	tenant := auth['tenant'] or { '' }
	if tenant == '' {
		return mk_err('cx-err:CXER5016', 'E_XSP_STORE_BODY: a placed store names its tenant (tenant:)')
	}
	mut jopts := [cx.mk_entry('placement', cx.mk_string('true'))]
	for k in ['group-voters', 'xsp-did', 'xsp-seed-env'] {
		if v := auth[k] {
			jopts << cx.mk_entry(k, cx.mk_string(v))
		}
	}
	h := jrn_open([store_str(url), store_str(tenant), cx.mk_map(jopts)]) or {
		return mk_err('cx-err:CXER5061', 'E_XSP_STORE_GROUP: no placed journal for tenant ${tenant}')
	}
	if is_err_value(h) {
		return h
	}
	mut ms, errn, ok := store_get_open(res)
	if !ok {
		return errn
	}
	ms.placed = true
	ms.placed_h = h
	return none
}

// store_placed_builtin answers a store verb on a store over groups (§5.5):
// a put is an append on stream doc: + the document's content address, routed
// by the placement; a query scatters to every group's leaseholder at the
// handle's T and gathers. Any other verb is refused, naming the section.
fn store_placed_builtin(mut ms MemStore, name string, args []cx.Node) ?cx.Node {
	match name {
		'store-close' {
			jrn_close([ms.placed_h]) or {}
			ms.placed = false
			return store_stdlib_builtin_inner(name, args)
		}
		'store-put-doc' {
			if args.len < 2 {
				return none
			}
			return store_placed_put(mut ms, args[1])
		}
		'store-query' {
			if args.len < 2 {
				return none
			}
			path := (store_arg_str(args[1]) or { return none }).trim_space()
			rows, e, ok := store_placed_query(mut ms, path, 0)
			if !ok {
				return e
			}
			src := store_source_ref(ms, path)
			return store_seq(rows.map(store_query_tuple(it.addr, src, it.row)))
		}
		'store-source' {
			// §5.5 The query: the same scatter and gather, answering the
			// matched values ([\$store:source]'s form); the library passes
			// its `\$opts={}` default, so only a `{class: c}` option refuses
			if args.len < 2 {
				return none
			}
			if args.len > 2 && vis_opt_class(args[2]) != '' {
				return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: a class-scoped source is not served on a store over groups (distributed_store.md §5.5 serves a CXPath source)')
			}
			path := (store_arg_str(args[1]) or { return none }).trim_space()
			rows, e, ok := store_placed_query(mut ms, path, 0)
			if !ok {
				return e
			}
			return store_seq(rows.map(it.row))
		}
		else {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: `${name}` is not served on a store over groups yet (distributed_store.md §5.5 serves put-doc, query, source, explain-query and ft:search-store)')
		}
	}
}

// the content address store-put-doc answers for `doc` (§5.5: its stream's
// name); a document the store refuses answers that refusal
fn store_placed_addr(doc cx.Node) (string, cx.Node, bool) {
	h := store_open_impl('mem://', '', '', false, true, map[string]string{})
	defer {
		store_stdlib_builtin('store-close', [h]) or {}
	}
	r := store_stdlib_builtin('store-put-doc', [h, doc]) or {
		return '', mk_err('cx-err:CXER5016', 'E_XSP_STORE_BODY: the document has no address'), false
	}
	if is_err_value(r) {
		return '', r, false
	}
	return r.string_value(), cx.mk_null(), true
}

// store_placed_put appends `doc`'s put to its stream, at the group the
// placement routes it to (§5.5 A group's documents); it answers the
// document's address; the put carries the handle's newest stamp (seen=),
// and the handle keeps the put's stamp (its T rises past it)
fn store_placed_put(mut ms MemStore, doc cx.Node) cx.Node {
	addr, aerr, aok := store_placed_addr(doc)
	if !aok {
		return aerr
	}
	ev := cx.mk_element(cx.Element{
		name:  'doc-put'
		items: [doc]
	})
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('store')),
		cx.mk_entry('authority', cx.mk_string('placement')),
		cx.mk_entry('stream', cx.mk_string(grp_doc_prefix + addr))])
	// the put carries the newest stamp the handle has seen (§5.5 Insertion
	// order): the leaseholder stamps it above
	mut pj, _, pjok := jrn_get_open(ms.placed_h)
	if pjok {
		pj.seen = ms.placed_seen
	}
	r := jrn_append([ms.placed_h, ev, attr]) or {
		return mk_err('cx-err:CXER5061', 'E_XSP_STORE_GROUP: the put of ${addr} was not taken')
	}
	if is_err_value(r) {
		return r
	}
	if pev := grp_entry_event(r) {
		if st := grp_hlc_parse(pev.attr('stamp')) {
			if ms.placed_seen.less(st) {
				ms.placed_seen = st
			}
		}
	}
	return store_str(addr)
}

// the handle's T for a query (§5.5 The query): its clock, raised past every
// stamp it has seen
fn store_placed_t(mut ms MemStore) GrpHlc {
	now := GrpHlc{
		wall: time.now().unix_nano()
	}
	if ms.placed_seen.less(now) {
		return now
	}
	return GrpHlc{
		wall:    ms.placed_seen.wall
		logical: ms.placed_seen.logical + 1
	}
}

// store_placed_scatter sends a doc-query with the handle's T (and `extra`
// attributes) to the leaseholder of every group in the slot map, one request
// each in parallel (§5.5 The query); the groups' answers in group-name order,
// and T
fn store_placed_scatter(mut ms MemStore, path string, extra string) ([]GrpAnswer, GrpHlc, cx.Node, bool) {
	t := store_placed_t(mut ms)
	ms.placed_seen = t
	answers, e, ok := store_placed_scatter_at(mut ms, t, path, extra)
	return answers, t, e, ok
}

// store_placed_scatter_at is the scatter at a given T (the rounds of one
// ranked-text query share theirs)
fn store_placed_scatter_at(mut ms MemStore, t GrpHlc, path string, extra string) ([]GrpAnswer, cx.Node, bool) {
	mut j, jerr, jok := jrn_get_open(ms.placed_h)
	if !jok {
		return []GrpAnswer{}, jerr, false
	}
	jrn_place_load(mut j) or {
		return []GrpAnswer{}, mk_err(sx_err_group, 'E_XSP_STORE_GROUP: the placement could not be read: ${err.msg()}'), false
	}
	mut place := j.place
	_, ranges, names := place.map_of()
	mut groups := []string{}
	for r in ranges {
		if r.group !in groups {
			groups << r.group
		}
	}
	for n in names {
		if n !in groups {
			groups << n
		}
	}
	mut voters := map[string][]string{}
	for g in groups {
		vs := place.group_voters(g)
		voters[g] = if vs.len > 0 { vs } else { j.place_voters.clone() }
	}
	mut ch := chan GrpAnswer{cap: groups.len}
	for g in groups {
		req := '[doc-query group="${g}" tenant="${j.tenant}" at="${t.str()}" path="${sw_msg_esc(path)}"${extra}]'
		spawn fn (mut j Journal, g string, vs []string, req string, ch chan GrpAnswer) {
			sw := time.new_stopwatch()
			mut a := jrn_group_doc_query(mut j, g, vs, req)
			a.us = sw.elapsed().microseconds()
			ch <- a
		}(mut j, g, voters[g] or { []string{} }, req, ch)
	}
	mut answers := []GrpAnswer{}
	for _ in groups {
		answers << <-ch
	}
	answers.sort(a.group < b.group)
	return answers, cx.mk_null(), true
}

// store_placed_query: the scatter and the gather (§5.5 The query); a group
// that refuses or does not answer fails the whole query naming it
fn store_placed_query(mut ms MemStore, path string, limit int) ([]GrpRow, cx.Node, bool) {
	sw := time.new_stopwatch()
	answers, _, e, ok := store_placed_scatter(mut ms, path, if limit > 0 { ' limit=${limit}' } else { '' })
	if !ok {
		return []GrpRow{}, e, false
	}
	rows, ge, gok := grp_gather(answers, limit)
	grp_times_log('query', path, sw.elapsed().microseconds(), [answers])
	return rows, ge, gok
}

// grp_times_log appends one line per query on a store over groups to the
// file CX_STORE_GROUP_TIMES names (a measurement's hook, off unless set):
// `op=<op> total_us=<the query at the handle> <group>=<its requests' round
// trips, summed over the rounds> … q=<the path or query>` — the time each
// group's share cost the query beside the query's own (#45's bar: the query
// at most 1.5 times the slowest group's)
fn grp_times_log(op string, q string, total i64, rounds [][]GrpAnswer) {
	f := os.getenv('CX_STORE_GROUP_TIMES')
	if f == '' {
		return
	}
	mut per := map[string]i64{}
	for r in rounds {
		for a in r {
			per[a.group] = (per[a.group] or { 0 }) + a.us
		}
	}
	mut names := per.keys()
	names.sort()
	mut line := 'op=${op} total_us=${total}'
	for n in names {
		line += ' ${n}=${per[n]}'
	}
	line += ' q=${q.replace('\n', ' ')}\n'
	mut fh := os.open_append(f) or { return }
	fh.write_string(line) or {}
	fh.close()
}

// store_placed_explain answers explain-query on a store over groups (§5.5
// explain-query names the groups): [query-plan path= at= [scatter groups=N
// [group name= rows= [seek …]|[scan]]…]] — each group's own plan on its view
// and the rows it answers at T
fn store_placed_explain(mut ms MemStore, path string) cx.Node {
	answers, t, e, ok := store_placed_scatter(mut ms, path, ' explain=true')
	if !ok {
		return e
	}
	mut parts := []string{}
	for a in answers {
		if !a.ok {
			return grp_name_refusal(a.group, a.err)
		}
		parts << render_canonical(a.plan)
	}
	text := '[query-plan path="${sw_msg_esc(path)}" at="${t.str()}" [scatter groups=${answers.len} ${parts.join(' ')}]]'
	d := cx.parse(text) or { return mk_err(sx_err_group, 'E_XSP_STORE_GROUP: the plan does not render') }
	return d.elements[0]
}

// jrn_group_doc_query sends one group's doc-query to its leaseholder: its
// voters in turn, following a not-leaseholder refusal to the leader it names
fn jrn_group_doc_query(mut j Journal, group string, vs []string, req string) GrpAnswer {
	ms := store_lookup(j.store_id) or {
		return GrpAnswer{
			group: group
			err:   mk_err(sx_err_group, 'E_XSP_STORE_GROUP: backing store is gone')
		}
	}
	if ms.remote == unsafe { nil } || vs.len == 0 {
		return GrpAnswer{
			group: group
			err:   mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no voters known')
		}
	}
	deadline := time.now().add(grp_client_deadline)
	mut url := vs[0]
	mut i := 0
	mut last := mk_err(sx_err_group, 'E_XSP_STORE_GROUP: no leaseholder answered')
	for time.now() < deadline {
		j.jmu.@lock()
		rb := jrn_group_session(mut j, ms.remote, url)
		j.jmu.unlock()
		events, e, ok := xcl_stream(rb, 'doc-query', req)
		if ok && !xcl_is_err(e) {
			mut items := []string{cap: events.len}
			mut extra := []cx.Node{}
			for ev in events {
				if ev.name == 'doc-row' {
					items << render_canonical(cx.mk_element(ev))
				} else if ev.name in ['ft-stats', 'ft-hit', 'ft-rank'] {
					extra << cx.mk_element(ev)
				} else if ev.name == 'group' {
					return GrpAnswer{
						group: group
						ok:    true
						plan:  cx.mk_element(ev)
					}
				}
			}
			rows := grp_doc_rows_of(items) or {
				return GrpAnswer{
					group: group
					err:   mk_err(sx_err_group, 'E_XSP_STORE_GROUP: ${err.msg()}')
				}
			}
			return GrpAnswer{
				group: group
				rows:  rows
				ok:    true
				extra: extra
			}
		}
		msg := render_canonical(e)
		last = e
		if ok && msg.contains('CXER5060') {
			lead := msg.all_after('leader=').all_before('"').all_before(' ').all_before("'")
			if lead != '' && lead != 'none' && lead != url {
				url = lead
				continue
			}
			time.sleep(5 * time.millisecond)
		} else if ok {
			// a refusal that is not about the lease: the group's answer
			return GrpAnswer{
				group: group
				err:   e
			}
		}
		i++
		url = vs[i % vs.len]
		if i % vs.len == 0 {
			time.sleep(20 * time.millisecond)
		}
	}
	return GrpAnswer{
		group: group
		err:   last
	}
}

// doc_plan answers the group's plan for `path` on its document view
// (store.md §6.8 explain-query: the seek, or the scan)
fn (mut gs GroupServe) doc_plan(group string, path string) cx.Node {
	mut gj := gs.journals[group] or { return grp_doc_refusal(group, '', 'no group ${group}') }
	gj.mu.@lock()
	defer {
		gj.mu.unlock()
	}
	gj.view_attach() or { return grp_doc_refusal(group, '', err.msg()) }
	vms, verr, vok := store_get_open(gj.view)
	if !vok {
		return verr
	}
	return store_explain_path(vms, path)
}

// grp_doc_plan_of reads a group's explain item back ([group name= rows= …])
fn grp_doc_plan_of(items []string) !cx.Node {
	if items.len != 1 {
		return error('a group plan is one item, not ${items.len}')
	}
	d := cx.parse(items[0]) or { return error('a plan that does not parse: ${err.msg()}') }
	if d.elements.len != 1 || !d.elements[0].is_element() || d.elements[0].element().name != 'group' {
		return error('not a group plan: ${items[0]}')
	}
	return d.elements[0]
}
