module store
import code {
	is_err_value,
	mk_err,
	cst_atom
cst_refusal,
}

import cx
import cxstore

// store_porcelain.v — git-style porcelain over the object plumbing have/get/put/refs
// (#129 PR-B item 5, spec §3 / the locked surface design). The transfer verbs
// (clone/push/pull/fetch) are the OBJECT-IDENTITY ops: they move only the objects the
// destination is MISSING and then advance its refs (store-key → doc-root). Because a
// store-key is content-addressed (the SHA-256 of the doc's canonical bytes), a doc ref
// is IMMUTABLE — re-setting it is idempotent and conflict-free, so a doc push never needs
// a non-fast-forward reject (that concern belongs to the mutable alias/branch layer).
//
// All four transfer verbs are ONE engine (pc_transfer) differing only in direction and,
// for clone, an empty-destination precondition:
//   clone $src $dst   — copy src into an empty dst.
//   push  $local $rem — local → remote.
//   pull  $local $rem — remote → local (objects + refs).
//   fetch $local $rem — remote → local (objects + refs).
// An endpoint may be embedded (a local object-graph store) OR a cx-store:// client (the
// daemon is just one endpoint) — the engine treats both uniformly through the object
// seam, so "clone/push/pull works embedded↔embedded AND embedded↔daemon" is literal.

// pc_list_keys returns the store-keys (doc refs) a store endpoint holds. A cx-store://
// client asks the daemon's authoritative catalog (store-list-docs over the wire); a
// local object-graph store enumerates its own ref order.
fn pc_list_keys(handle cx.Node, ms &MemStore) ![]string {
	if store_objwire_client(ms) != none {
		r := store_stdlib_builtin_inner('store-list-docs', [handle]) or {
			return error('list-docs failed')
		}
		if is_err_value(r) {
			return error('list-docs error')
		}
		mut out := []string{}
		if r.is_element() {
			for it in r.element().items {
				k := sw_scalar(it)
				if k != '' {
					out << k
				}
			}
		}
		return out
	}
	return store_root_keys(ms).clone()
}

// pc_resolve maps a store-key → its doc-root object hash for an endpoint (remote over
// the wire, local from the refs map).
fn pc_resolve(ms &MemStore, key string) ?[]u8 {
	if owc := store_objwire_client(ms) {
		return owc.resolve_ref(key)
	}
	return store_root(ms, key)
}

// pc_source_getter resolves objects from the SOURCE endpoint for the reachability walk:
// over the wire for a cx-store client (one objects-get per object), from the live graph
// + durable backend for a local store.
fn pc_source_getter(ms &MemStore) cxstore.Getter {
	if owc := store_objwire_client(ms) {
		return cxstore.getter_of(owc)
	}
	return store_graph_getter(ms)
}

// pc_transfer copies every object reachable from the SOURCE store's doc-refs into the
// DEST store, transferring only the objects the dest is MISSING, then advances the dest's
// refs. Returns (objects_transferred, refs_set). Content-addressed → idempotent: a
// re-run transfers nothing new.
fn pc_transfer(src_handle cx.Node, src &MemStore, mut dst MemStore) !(int, int) {
	keys := pc_list_keys(src_handle, src)!
	src_get := pc_source_getter(src)
	dst_owc := store_objwire_client(dst)
	mut objects := 0
	mut refs := 0
	for key in keys {
		root := pc_resolve(src, key) or { continue }
		live := cxstore.mark_live(src_get, [root]) // hex(hash) → payload, all reachable
		// cx-platform-store#125 AMENDMENT 1: a fetch of the walk that failed
		// leaves a shorter live set, never a copy — the transfer stops before
		// any object or the root ref lands; the caller asks store_miss_err(src).
		if store_miss_pending(src) {
			return error('source fetch failed walking ${key}')
		}
		if mut owc := dst_owc {
			// remote dest: one batched have→put-missing for the whole reachable set.
			sink := cxstore.sink_of_map(live)
			objects += owc.push_sink(sink)!
			owc.set_ref(key, root)!
		} else {
			// local dest: put each missing object into the live sink.
			dst_get := store_graph_getter(dst)
			for _, payload in live {
				h := cxstore.object_name(payload)
				if dst_get.get(h) != none {
					continue
				}
				dst.obj_sink.put(payload)
				objects++
			}
			gen := dst.root_gen
			landed := store_root_put(mut dst, key, root, false, true)
			if dst.root_gen != gen {
				store_tc_replaced(mut dst, key) // the key's columns are the old document's (area A3)
			}
			if landed {
				// Stream 9 (the W4 finding, fixed at W7): a transferred doc is
				// a LIVE insert — it must reach the E3 docs feed exactly like
				// a local put, or a changes-since consumer over a synced store
				// silently misses pulled docs (the M5 replica's live views).
				store_feed_append(mut dst, 'docs', 'insert', '', key, root)
			}
		}
		refs++
	}
	if dst_owc == none {
		// make the transferred objects + refs durable locally
		store_persist(mut dst) or {
			return error('transfer persist failed: ${err.msg()}')
		}
	}
	return objects, refs
}

// pc_heads builds the destination's per-stream HEAD-SET element — the same
// [heads [stream name= pos= hash?=]…] shape status reports (ONE vocabulary;
// stream 9, L176: sync results are head-set-bearing reports, never bare
// counters). Empty (absent) when the destination is not an object-graph
// store (byte-source remotes hold their heads server-side).
fn pc_heads(ms &MemStore) ?cx.Node {
	if !store_objgraph_active(ms) {
		return none
	}
	heads := store_adv_heads(ms)
	mut skeys := heads.keys()
	skeys.sort()
	mut hchildren := []cx.Node{}
	for k in skeys {
		if k == store_alias_plane_key {
			continue // the plane's one stream is the wire head set's (store#27)
		}
		mut hattrs := [
			cx.Attribute{
				name:  'name'
				value: cx.sv_of(k)
			},
			cx.Attribute{
				name:  'pos'
				value: cx.sv_of(heads[k] or { i64(0) })
			},
		]
		if k.starts_with('aliases/') {
			target := store_alias(ms, k.all_after('aliases/')) or { '' }
			if target != '' {
				hattrs << cx.Attribute{
					name:  'hash'
					value: cx.sv_of(target)
				}
			}
		}
		hchildren << cx.mk_element(cx.Element{
			name:  'stream'
			attrs: hattrs
		})
	}
	return cx.mk_element(cx.Element{
		name:  'heads'
		items: hchildren
	})
}

// pc_result builds the [<verb>-result objects=N refs=M [heads …]] report the
// transfer verbs return — head-set-bearing (L176), with the DESTINATION's
// post-transfer heads when it is an object-graph store.
fn pc_result_heads(verb string, objects int, refs int, ms_dst &MemStore) cx.Node {
	mut items := []cx.Node{}
	if h := pc_heads(ms_dst) {
		items << h
	}
	return cx.mk_element(cx.Element{
		name:  '${verb}-result'
		attrs: [
			cx.Attribute{
				name:  'objects'
				value: cx.sv_of(i64(objects))
			},
			cx.Attribute{
				name:  'refs'
				value: cx.sv_of(i64(refs))
			},
		]
		items: items
	})
}

// pc_result builds the [<verb>-result objects=N refs=M] element the transfer verbs return.
fn pc_result(verb string, objects int, refs int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '${verb}-result'
		attrs: [
			cx.Attribute{
				name:  'objects'
				value: cx.sv_of(i64(objects))
			},
			cx.Attribute{
				name:  'refs'
				value: cx.sv_of(i64(refs))
			},
		]
	})
}

// store_clone — `[$store:clone $src $dst]`: copy every reachable object + doc-ref from
// `src` into the EMPTY `dst`. Errors (CXER1113) if `dst` already holds docs — clone is
// "fetch-all into empty"; use pull/fetch to merge into a populated store.
// pc_object_transfer_guard rejects an object-identity porcelain op (clone/push/
// pull/fetch) against an endpoint that has NO Merkle object identity — a columnar
// store (doc-identity only; columnar spec §4: "a capability-gated error directing
// the caller to migrate — never a silent partial") or a remote byte-source
// backend that isn't the object wire (#185: migrate/porcelain over http/etc.
// were client-local phantoms). Returns none when the endpoint supports object
// transfer (object-graph-active, or a cx-store:// object-wire client). Never lets
// the op fall through to a fabricated `objects=0` success.
fn pc_object_transfer_guard(ms &MemStore, verb string, role string) ?cx.Node {
	if ms.backend == 'columnar' {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: ${verb} ${role} `${ms.url}` is a columnar store (doc-identity only, no Merkle object graph) — use `migrate` to copy docs across the model boundary (columnar spec §4)')
	}
	if ms.remote != unsafe { nil } && store_objwire_client(ms) == none {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: ${verb} ${role} `${ms.url}` is a remote byte-source backend with no object wire — use `migrate` (object-identity transfer needs a subtree/object-wire endpoint, store.md §6.3)')
	}
	if !store_objgraph_active(ms) && store_objwire_client(ms) == none {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: ${verb} ${role} `${ms.url}` has no object graph — use `migrate` (store.md §6.3)')
	}
	return none
}

// store_erased_carry copies the source's erasure tombstones to the
// destination — stream 20's carriage (the R3.16 interim guard that refused
// transfer until this landed is REMOVED with it): the attributed `[erased …]`
// records ride whole-store transfer, so lawful-erasure attribution survives
// archival (§7: archived predecessors / archive= stores are inside the shred
// reach) and a later re-put of shredded content at the copy supersedes a
// RECORDED tombstone, never a silent void. The tombstone text stages as an
// ordinary sink object on object-graph destinations (the cxpack E-replay
// resolves it there) and each E record appends for durability — the §7b.1
// funnel's own persistence shape.
fn store_erased_carry(src &MemStore, mut dst MemStore) ! {
	if src.erased.len == 0 {
		return
	}
	if !store_erased_settle(src) {
		return error('erased tombstones of the source could not be read (cx-platform-store#115: read lazily)')
	}
	mut recs := ''
	for h in src.erased_order {
		tomb := src.erased[h] or { continue }
		if h in dst.erased {
			continue
		}
		if store_has_root(dst, h) || h in dst.docs {
			// the destination independently holds LIVE content at this
			// address — an insert supersedes a tombstone (§7b.1); replay
			// order decides, exactly as on the log.
			continue
		}
		store_replay_apply_erased(mut dst, h, tomb)
		if store_objgraph_active(dst) {
			dst.obj_sink.put(tomb.bytes())
		}
		dst.erased_dirty << h
		recs += store_erase_record(h, tomb)
	}
	if recs != '' {
		store_append(mut dst, recs)!
	}
}

// store_subject_docs enumerates the source's subject-keyed whole-doc set
// (doc hash → subject id), read through the doc path — the `subject=` attr
// lives INSIDE the sealed payload. The whole-store transfer verbs use it to
// preserve SEK custody across a copy (stream 20). Fail-closed: a
// subject-keyed doc that cannot be read or attributed is an error, never a
// silent partial.
fn store_subject_docs(src &MemStore) !map[string]string {
	mut out := map[string]string{}
	if !store_objgraph_active(src) {
		return out
	}
	mut m := unsafe { src }
	for hash in store_root_keys(src) {
		root := store_root(src, hash) or { continue }
		if !store_whole_doc_root(hash, root) {
			continue
		}
		mut kid := ''
		if raw := store_raw_envelope(mut m, root) {
			if env := cxstore.parse_envelope(raw) {
				kid = env.key_id
			}
		}
		if kid == '' {
			if ov := store_seal_override_for(mut m, root.hex()) {
				kid = ov
			}
		}
		if !kid.starts_with(cxstore.sek_id_prefix) {
			continue
		}
		text := store_doc_text(src, hash) or {
			return error('subject doc ${hash} unreadable on ${src.url}: ${err.msg()}')
		}
		doc := cx.parse(text) or { return error('subject doc ${hash} undecodable on ${src.url}') }
		if doc.elements.len == 0 {
			return error('subject doc ${hash} empty on ${src.url}')
		}
		subj := store_subject_attr(doc.elements[0]) or {
			return error('subject-keyed doc ${hash} carries no subject= attr on ${src.url}')
		}
		out[hash] = subj
	}
	return out
}

// store_subject_custody_carry pre-registers destination seal routing for the
// source's subject docs: each subject gets the DESTINATION's own SEK
// (mint-if-absent through its custody sidecar), so the copied whole-doc
// objects seal under a destroyable key THERE — a copy re-sealed under the
// tenant KEK (or landing plaintext) would defeat crypto-shredding exactly
// where §7 demands reach (archive= stores). Refuses CXER1144 when the
// destination cannot honor custody — never a silent plaintext landing.
fn store_subject_custody_carry(src &MemStore, mut dst MemStore, verb string) ?cx.Node {
	subs := store_subject_docs(src) or {
		return store_integrity_err(src, 'E_STORE_INTEGRITY_MISMATCH: ${verb}: ${err.msg()}')
	}
	if subs.len == 0 {
		return none
	}
	if dst.enc_key_id == '' {
		return mk_err('cx-err:CXER1144', 'E_STORE_SUBJECT_UNSUPPORTED: ${verb} destination ${dst.url} is not encrypted at rest — ${subs.len} subject-keyed doc(s) could never be crypto-shredded there (erasure_compliance §2/§7)')
	}
	mut hashes := subs.keys()
	hashes.sort()
	for h in hashes {
		subj := subs[h]
		sek := store_subject_sek(mut dst, subj) or {
			return mk_err('cx-err:CXER1144', 'E_STORE_SUBJECT_UNSUPPORTED: ${verb} destination ${dst.url}: subject-key custody: ${err.msg()}')
		}
		root := store_root(src, h) or { continue }
		store_seal_override(mut dst, root.hex(), sek) or {
			return mk_err('cx-err:CXER1144', 'E_STORE_SUBJECT_UNSUPPORTED: ${verb} destination ${dst.url}: ${err.msg()}')
		}
	}
	return none
}

// store_subject_transfer_guard refuses wire-flavored object transfer of
// subject-keyed docs (push): subject custody does not ride the object wire —
// erasure/custody over the wire is the stream-4/9 joint surface (the ruled
// named landing); clone/migrate carry custody locally.
fn store_subject_transfer_guard(src &MemStore, verb string) ?cx.Node {
	subs := store_subject_docs(src) or {
		return store_integrity_err(src, 'E_STORE_INTEGRITY_MISMATCH: ${verb}: ${err.msg()}')
	}
	if subs.len == 0 {
		return none
	}
	return mk_err('cx-err:CXER1144', 'E_STORE_SUBJECT_UNSUPPORTED: ${verb} source ${src.url} holds ${subs.len} subject-keyed doc(s) — subject custody does not ride ${verb} (erasure over the wire is the stream-4/9 joint surface); use clone or migrate')
}

fn store_clone(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: clone expects ($src $dst)')
	}
	src, serr, sok := store_get_open(args[0])
	if !sok {
		return serr
	}
	mut dst, derr, dok := store_get_open(args[1])
	if !dok {
		return derr
	}
	if dst.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${dst.url}')
	}
	if e := pc_object_transfer_guard(src, 'clone', 'source') {
		return e
	}
	if e := pc_object_transfer_guard(dst, 'clone', 'destination') {
		return e
	}
	existing := pc_list_keys(args[1], dst) or {
		return store_integrity_err(dst, 'E_STORE_INTEGRITY_MISMATCH: ${err.msg()}')
	}
	if existing.len > 0 {
		return mk_err('cx-err:CXER1113', 'E_STORE_NOT_EMPTY: clone target ${dst.url} already holds ${existing.len} doc(s) — use pull/fetch to merge')
	}
	// Stream 20: subject custody + erasure attribution both ride the copy —
	// destination SEK routing registers BEFORE the transfer (the objects seal
	// under destroyable keys as they land), the erased-map carries after it.
	if e := store_subject_custody_carry(src, mut dst, 'clone') {
		return e
	}
	objects, refs := pc_transfer(args[0], src, mut dst) or {
		mut sm := unsafe { src }
		if fe := store_miss_err(mut sm) {
			return fe
		}
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: clone: ${err.msg()}')
	}
	store_erased_carry(src, mut dst) or {
		return store_integrity_err(src, 'E_STORE_INTEGRITY_MISMATCH: clone: erased-map carriage: ${err.msg()}')
	}
	return pc_result_heads('clone', objects, refs, dst)
}

// store_push — `[$store:push $local $remote]`: send `local`'s objects the `remote` is
// missing, then advance the remote's refs. have→put-missing→set-ref; idempotent.
fn store_push(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: push expects ($local $remote)')
	}
	local, lerr, lok := store_get_open(args[0])
	if !lok {
		return lerr
	}
	mut remote, rerr, rok := store_get_open(args[1])
	if !rok {
		return rerr
	}
	if remote.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${remote.url}')
	}
	if e := pc_object_transfer_guard(local, 'push', 'source') {
		return e
	}
	if e := pc_object_transfer_guard(remote, 'push', 'destination') {
		return e
	}
	if e := store_subject_transfer_guard(local, 'push') {
		return e
	}
	objects, refs := pc_transfer(args[0], local, mut remote) or {
		mut sm := unsafe { local }
		if fe := store_miss_err(mut sm) {
			return fe
		}
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: push: ${err.msg()}')
	}
	return pc_result_heads('push', objects, refs, remote)
}

// store_pull — `[$store:pull $local $remote $opts?]` (stream 9, L176 — the
// pull/fetch split, #719 item 4): **pull = fetch + per-ref reconciliation.**
// The objects + doc-refs move exactly as fetch moves them; then the ALIAS
// plane reconciles from the source (fast-forwards apply; divergence yields
// the Ring-0 [conflict] values; opts.resolutions re-enter as the input
// table — store_reconcile.v). The ENFORCING surface: raises CXER5053
// carrying every [conflict] iff the composed report says ok=false (the
// agreement law); `pull-report` is the never-raising twin. A REMOTE source
// refuses loud (the ref plane needs the peer lineage — the stream-9 wire
// lane; `fetch` is the remote-safe verb meanwhile): pull never silently
// degrades to fetch again.
fn store_pull(args []cx.Node) ?cx.Node {
	report := store_pull_impl(args)?
	if report.is_element() && report.element().name == 'err' {
		return report
	}
	mut ok := true
	mut conflict_children := []cx.Node{}
	mut nconf := '0'
	if report.is_element() {
		ok = report.element().attr('ok') != 'false'
		for it in report.element().items {
			if it.is_element() && it.element().name == 'reconcile-report' {
				nconf = it.element().attr('conflicts')
				for c in it.element().items {
					if c.is_element() && c.element().name == 'conflict' {
						conflict_children << c
					}
				}
			}
		}
	}
	if ok {
		return report
	}
	return cx.mk_element(cx.Element{
		name:  'err'
		attrs: [
			cx.Attribute{
				name:  'code'
				value: cx.sv_of(sync_err_diverged)
			},
			cx.Attribute{
				name:  'message'
				value: cx.sv_of('E_SYNC_DIVERGED: pull reconciliation found ${nconf} diverged ref(s) — objects + fast-forwards landed (partial success reported); each [conflict] child carries base/ours/theirs with patchable diffs; resolve via opts.resolutions or use pull-report to keep conflicts as data (distributed_store §4/§5)')
			},
		]
		items: conflict_children
	})
}

// store_pull_report — the never-raising twin (agreement law: pull raises ⟺
// this report says ok=false).
fn store_pull_report(args []cx.Node) ?cx.Node {
	return store_pull_impl(args)
}

fn store_pull_impl(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: pull expects ($local $remote $opts?)')
	}
	fres := store_pull_fetch(args, 'pull')?
	if fres.is_element() && fres.element().name == 'err' {
		return fres
	}
	rres := store_reconcile_impl(args, false)?
	if rres.is_element() && rres.element().name == 'err' {
		return rres
	}
	mut objects := ''
	mut refs := ''
	mut items := []cx.Node{}
	if fres.is_element() {
		objects = fres.element().attr('objects')
		refs = fres.element().attr('refs')
	}
	mut ok := 'true'
	if rres.is_element() {
		ok = rres.element().attr('ok')
	}
	// the post-reconcile head-set (heads moved again if refs advanced).
	mut local2, _, lok2 := store_get_open(args[0])
	if lok2 {
		if h := pc_heads(local2) {
			items << h
		}
	}
	items << rres
	return cx.mk_element(cx.Element{
		name:  'pull-result'
		attrs: [
			cx.Attribute{
				name:  'objects'
				value: cx.sv_of(objects.i64())
			},
			cx.Attribute{
				name:  'refs'
				value: cx.sv_of(refs.i64())
			},
			cx.Attribute{
				name:  'ok'
				value: cx.sv_of(ok == 'true')
			},
		]
		items: items
	})
}

// store_fetch — `[$store:fetch $local $remote]`: bring the `remote`'s objects + refs into
// `local` (see store_pull on the pull/fetch equivalence here).
fn store_fetch(args []cx.Node) ?cx.Node {
	return store_pull_fetch(args, 'fetch')
}

fn store_pull_fetch(args []cx.Node, verb string) ?cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: ${verb} expects ($local $remote)')
	}
	mut local, lerr, lok := store_get_open(args[0])
	if !lok {
		return lerr
	}
	remote, rerr, rok := store_get_open(args[1])
	if !rok {
		return rerr
	}
	if local.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${local.url}')
	}
	if e := pc_object_transfer_guard(remote, verb, 'source') {
		return e
	}
	if e := pc_object_transfer_guard(local, verb, 'destination') {
		return e
	}
	// direction is remote → local (the source is args[1], the dest args[0]).
	objects, refs := pc_transfer(args[1], remote, mut local) or {
		mut sm := unsafe { remote }
		if fe := store_miss_err(mut sm) {
			return fe
		}
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${verb}: ${err.msg()}')
	}
	if verb == 'pull' {
		// store_pull_impl composes the full pull report; the transfer half
		// returns bare counts for it to lift.
		return pc_result(verb, objects, refs)
	}
	return pc_result_heads(verb, objects, refs, local)
}

// ── introspection + maintenance: status / log / gc / prune ───────────────────────

// store_status — `[$store:status $store]`: a snapshot of the store's heads + object
// economy. For a local object-graph store it reports docs (heads), distinct objects,
// the logical/distinct dedup ratio, and the unflushed-ref count; for a remote/byte-source
// store it reports the head count from the catalog (object economy lives server-side).
fn store_status(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: status expects ($store $opts?)')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// stream 9 (L177, #719 item 1): opts.peer engages the ahead/behind
	// classification — the dry reconcile examination against a peer handle;
	// per-stream states ride a [peer …] head-set block on the report.
	mut peer_block := ?cx.Node(none)
	if args.len > 1 {
		opts0 := args[1]
		// RULED: RP-3 (#1206) — the opts MAP arm. `{peer: $h}` used to be a
		// `__cx_map__` ELEMENT whose `peer` entry the element walk below
		// found by name; a map value is not an element, so without this arm
		// the peer handle was silently dropped and the report came back with
		// no `[peer …]` block at all.
		if ph := opts0.map_get('peer') {
			mut ms_peer, perr, pok := store_get_open(ph)
			if !pok {
				return perr
			}
			if store_remote_active(ms) {
				return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: status peer comparison runs on a LOCAL store (ask the daemon for its own)')
			}
			view := store_peer_view(ph, mut ms_peer) or {
				return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the status peer must be a local store or a service-tier (cx-store://) remote')
			}
			peer_block = store_status_peer(ms, &view, ms_peer.url)
		}
		if opts0.is_element() {
			for it in opts0.element().items {
				if it.is_element() && it.element().name == 'peer' && it.element().items.len > 0 {
					ph := it.element().items[0]
					mut ms_peer, perr, pok := store_get_open(ph)
					if !pok {
						return perr
					}
					if store_remote_active(ms) {
						return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: status peer comparison runs on a LOCAL store (ask the daemon for its own)')
					}
					view := store_peer_view(ph, mut ms_peer) or {
						return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: the status peer must be a local store or a service-tier (cx-store://) remote')
					}
					peer_block = store_status_peer(ms, &view, ms_peer.url)
				}
			}
		}
	}
	// #248: on a service-tier handle, status is the SERVER's admin-plane op
	// (the retired store protocol page §3.10) — the daemon reports its authoritative object economy
	// (admin RBAC enforced server-side). Byte-source remotes keep the local
	// catalog-derived summary below.
	if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
		return store_remote_admin(ms.remote, 'status')
	}
	mut attrs := [
		cx.Attribute{
			name:  'backend'
			value: cx.sv_of(ms.backend)
		},
	]
	if store_objgraph_active(ms) {
		count := store_root_count(ms)
		st := store_objgraph_stats(mut ms, count)
		mut unflushed := 0
		for h in ms.doc_order { // the hot tier: a cold doc is durable by construction
			if h !in ms.doc_manifested {
				unflushed++
			}
		}
		attrs << cx.Attribute{
			name:  'docs'
			value: cx.sv_of(i64(st.doc_count))
		}
		attrs << cx.Attribute{
			name:  'objects'
			value: cx.sv_of(i64(st.object_count))
		}
		attrs << cx.Attribute{
			name:  'logical'
			value: cx.sv_of(st.logical_objects)
		}
		attrs << cx.Attribute{
			name:  'distinct'
			value: cx.sv_of(i64(st.distinct_objects))
		}
		attrs << cx.Attribute{
			name:  'unflushed'
			value: cx.sv_of(i64(unflushed))
		}
	} else if ms.backend == 'columnar' {
		// #129 D5 §4: a columnar store is doc-identity only — object_count / dedup
		// are object-graph metrics, reported as NOT-APPLICABLE (absent; no fabricated
		// zeros and NOT remote). It reports its OWN observables: row count (docs),
		// encoding, codec, the pushdown flag, and column count (reserved + promoted).
		attrs << cx.Attribute{
			name:  'docs'
			value: cx.sv_of(i64(store_root_count(ms)))
		}
		attrs << cx.Attribute{
			name:  'encoding'
			value: cx.sv_of(ms.encoding)
		}
		attrs << cx.Attribute{
			name:  'codec'
			value: cx.sv_of(ms.compression)
		}
		// cx-platform-store#14/#26: the columns are the union of the parts'
		// promoted columns and those of the records since the last commit.
		mut pushdown := ms.columnar_pushdown
		mut promoted := -1
		$if cxstore_columnar ? {
			promoted = store_columnar_promoted_count(ms)
			pushdown = promoted > 0
		}
		attrs << cx.Attribute{
			name:  'columnar-pushdown'
			value: cx.sv_of(pushdown)
		}
		if promoted >= 0 {
			attrs << cx.Attribute{
				name:  'columns'
				value: cx.sv_of(i64(2 + promoted))
			}
		}
	} else {
		keys := pc_list_keys(args[0], ms) or { []string{} }
		attrs << cx.Attribute{
			name:  'docs'
			value: cx.sv_of(i64(keys.len))
		}
		// RULED: UOM-1 — `remote` states a FACT (ops route over a byte-source
		// transport), never a model. A LOCAL document-model store (the `file`
		// flat index) lands in this arm too and is not remote; reporting
		// remote=true for it was a substrate-consistency defect (the owner's
		// 2026-08-20 "across all substrates the same" ruling).
		if ms.remote != unsafe { nil } {
			attrs << cx.Attribute{
				name:  'remote'
				value: cx.sv_of(true)
			}
		}
	}
	// cx-platform-store#94 (store.md §6.5d, §6.6): a cache that serves reads is an
	// option the store was opened with, and status names what it holds — `doc-cache=N`
	// (the option) `cached=K` (the decoded documents kept) `cached-sources=S` (the
	// planar sources kept). A store opened without it names none.
	if ms.doc_cache != unsafe { nil } {
		dc := unsafe { ms.doc_cache }
		attrs << cx.Attribute{
			name:  'doc-cache'
			value: cx.sv_of(i64(dc.cap))
		}
		attrs << cx.Attribute{
			name:  'cached'
			value: cx.sv_of(i64(dc.nodes.len))
		}
		attrs << cx.Attribute{
			name:  'cached-sources'
			value: cx.sv_of(i64(dc.srcs.len))
		}
	}
	// §6.6a: `col-cache=BYTES` (the option) `col-cached-bytes=B` (the column buffers kept)
	// `col-cached-sources=S` (the paths kept)
	if ms.col_cache != unsafe { nil } {
		cc := unsafe { ms.col_cache }
		attrs << cx.Attribute{
			name:  'col-cache'
			value: cx.sv_of(cc.cap)
		}
		attrs << cx.Attribute{
			name:  'col-cached-bytes'
			value: cx.sv_of(cc.held_bytes())
		}
		attrs << cx.Attribute{
			name:  'col-cached-sources'
			value: cx.sv_of(i64(cc.srcs.len))
		}
	}
	// #719 item 1 (distributed_store L177, local half): the per-stream
	// HEAD-SET — 'docs' plus one 'aliases/<name>' stream per ref, each at
	// its dense E3 position; ref streams carry the current head hash. This
	// is the coordinate the L177 ahead/behind comparison consumes; the
	// comparison itself needs a peer and lands with stream 9 (#681).
	mut items := []cx.Node{}
	if store_objgraph_active(ms) {
		heads := store_adv_heads(ms)
		mut skeys := heads.keys()
		skeys.sort()
		mut hchildren := []cx.Node{}
		for k in skeys {
			if k == store_alias_plane_key {
				continue // the plane's one stream is the wire head set's (store#27)
			}
			mut hattrs := [
				cx.Attribute{
					name:  'name'
					value: cx.sv_of(k)
				},
				cx.Attribute{
					name:  'pos'
					value: cx.sv_of(heads[k] or { i64(0) })
				},
			]
			if k.starts_with('aliases/') {
				target := store_alias(ms, k.all_after('aliases/')) or { '' }
				if target != '' {
					hattrs << cx.Attribute{
						name:  'hash'
						value: cx.sv_of(target)
					}
				}
			}
			hchildren << cx.mk_element(cx.Element{
				name:  'stream'
				attrs: hattrs
			})
		}
		items << cx.mk_element(cx.Element{
			name:  'heads'
			items: hchildren
		})
	}
	if pb := peer_block {
		items << pb
	}
	return cx.mk_element(cx.Element{
		name:  'status'
		attrs: attrs
		items: items
	})
}

// store_log — `[$store:log $store]`: the linear ref-log in PER-REF ADVANCE
// ORDER (#708 fixed at I5 stream-4 W4 — the E3 lineage, one log shared with
// the wire feed; semantic_value_model §4). One row per recorded act, in
// arrival order: epoch = the linear log index, pos = the dense per-stream E3
// position ("v17" = the 17th advance of that ref). Doc inserts/retracts ride
// the `docs` plane; named wire refs and aliases are per-name streams —
// branch-force advances APPEAR, and re-pointing a ref at its current target
// is an advance. History before the current boot is compacted to the seed
// snapshot (retention v1 = process lifetime; the feed's boot token marks the
// boundary). Returns a sequence of
// [ref epoch=N plane="…" kind=insert|retract|erase|advance key="…" pos=N root="…"? target="…"?].
fn store_log(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: log expects ($store)')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if store_remote_active(ms) && ms.remote.scheme in ['cx-store', 'cx-store+xsp'] {
		// the store wire's `log` (#1939): the session's class history
		return xsp_client_log(ms.remote)
	}
	if !store_objgraph_active(ms) {
		return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: log needs a local object-graph store (the ref-log is server-side for a remote mount)')
	}
	mut items := []cx.Node{}
	for i, a in store_adv_all(ms) {
		key := if a.plane == 'docs' { a.hash } else { a.name }
		mut attrs := [
			cx.Attribute{
				name:  'epoch'
				value: cx.sv_of(i64(i))
			},
			cx.Attribute{
				name:  'plane'
				value: cx.sv_of(a.plane)
			},
			cx.Attribute{
				name:  'kind'
				value: cx.sv_of(a.kind)
			},
			cx.Attribute{
				name:  'key'
				value: cx.sv_of(key)
			},
			cx.Attribute{
				name:  'pos'
				value: cx.sv_of(a.pos)
			},
		]
		if a.root.len > 0 {
			attrs << cx.Attribute{
				name:  'root'
				value: cx.sv_of(a.root.hex())
			}
		}
		if a.plane == 'aliases' && a.hash != '' {
			attrs << cx.Attribute{
				name:  'target'
				value: cx.sv_of(a.hash)
			}
		}
		items << cx.mk_element(cx.Element{
			name:  'ref'
			attrs: attrs
		})
	}
	return store_seq(items)
}

// pc_reclaim drops every in-memory object NOT reachable from the store's live doc-refs and
// returns (reclaimed, kept). Shared by gc + prune: a content-addressed object stays live
// while ANY ref reaches it, so a shared subtree is never collected on another doc's delete.
// cx-platform-store#128: a fetch of the walk that failed (mark_live skips it) leaves a
// shorter live set — pc_reclaim then drops NOTHING and fails; the caller answers
// store_miss_err(ms) (pc_reclaim_err).
fn pc_reclaim(mut ms MemStore) !(int, int) {
	return pc_reclaim_walk(mut ms, false)
}

// pc_reclaim_force is erase's reclaim (cx-platform-store#128 amendment): it drops
// everything its walk did not prove live even when a fetch of the walk failed — an
// erase never keeps the plaintext it just erased staged; store_persist has just run
// there, so every sink object is durable and an over-eager drop loses nothing — and it
// takes the failed-fetch record, so the failure does not colour the next verb.
fn pc_reclaim_force(mut ms MemStore) (int, int) {
	reclaimed, kept := pc_reclaim_walk(mut ms, true) or { return 0, ms.obj_sink.len() }
	return reclaimed, kept
}

fn pc_reclaim_walk(mut ms MemStore, force bool) !(int, int) {
	mut roots := [][]u8{}
	for k in store_root_keys(ms) {
		if r := store_root(ms, k) {
			roots << r
		}
	}
	getter := store_graph_getter(ms)
	live := cxstore.mark_live(getter, roots)
	if store_miss_pending(ms) {
		if !force {
			return error('object fetch failed walking the live set')
		}
		store_miss_err(mut ms) or {} // taken: the erase answers for itself
	}
	reclaimed := ms.obj_sink.retain(live)
	// #299: the sink map was rebuilt, so any sink-tail durability watermark
	// (obj_flushed prefix count) is meaningless now — reset it. The next flush
	// re-puts the kept objects (content-addressed, idempotent) once.
	ms.obj_flushed = 0
	return reclaimed, ms.obj_sink.len()
}

// pc_reclaim_err: gc / prune's answer when pc_reclaim failed — the recorded failed
// fetch (CXER1131 / CXER1101 …), never a good answer over a short live set.
fn pc_reclaim_err(mut ms MemStore, msg string) cx.Node {
	if e := store_miss_err(mut ms) {
		return e
	}
	return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${msg}')
}

// store_prune — `[$store:prune $store]`: reclaim objects no live doc-ref reaches (the
// subset of gc that drops unreachable objects without rewriting durable storage).
fn store_prune(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: prune expects ($store)')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if ms.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
	}
	if !store_objgraph_active(ms) {
		if store_remote_active(ms) {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: prune needs a local object-graph store')
		}
		// #290 flat document model (the legacy file:// index and its kin): every
		// doc IS its own single object AND a root — exactly pc_reclaim's
		// obj_roots semantics — so there is never a sub-doc object to reclaim.
		// §15 lists prune under write (file/local): succeed and report honestly
		// (reclaimed=0, objects=live docs) instead of raising.
		return cx.mk_element(cx.Element{
			name:  'prune-result'
			attrs: [
				cx.Attribute{
					name:  'reclaimed'
					value: cx.sv_of(i64(0))
				},
				cx.Attribute{
					name:  'objects'
					value: cx.sv_of(i64(store_root_count(ms)))
				},
			]
		})
	}
	reclaimed, kept := pc_reclaim(mut ms) or { return pc_reclaim_err(mut ms, err.msg()) }
	return cx.mk_element(cx.Element{
		name:  'prune-result'
		attrs: [
			cx.Attribute{
				name:  'reclaimed'
				value: cx.sv_of(i64(reclaimed))
			},
			cx.Attribute{
				name:  'objects'
				value: cx.sv_of(i64(kept))
			},
		]
	})
}

// store_gc — `[$store:gc $store]`: prune unreachable objects AND make the result durable
// (per-substrate compaction). gc = prune + flush/compact; for an in-memory store the sink
// IS the store, so it equals prune; for the durable backends store_persist rewrites the
// reclaimed graph.
fn store_gc(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: gc expects ($store)')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	// #248: on a service-tier handle, gc triggers the SERVER's compaction (the store wire
	// §3.11, admin RBAC enforced server-side) — the object economy lives there.
	if store_remote_active(ms) && service_scheme(ms.remote.scheme) {
		return store_remote_admin(ms.remote, 'gc')
	}
	if ms.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
	}
	if !store_objgraph_active(ms) {
		if store_remote_active(ms) {
			return mk_err('cx-err:CXER5012', 'E_XSP_STORE_UNSUPPORTED: gc needs a local object-graph store')
		}
		// #290 flat document model: gc = prune + durable compaction. The prune
		// half reclaims nothing (every present doc is a root — see store_prune);
		// the durable half folds the append log (stale D records, #291
		// tombstones) into a snapshot of live state via store_persist. A local
		// columnar table rewrites its live rows into parts, dropping the dead
		// ones (cx-platform-store#26 slice 3, store.md §8).
		if store_columnar_is_local(ms) {
			$if cxstore_columnar ? {
				store_columnar_gc(mut ms) or { return store_persist_err(ms, err.msg()) }
			}
		} else {
			store_persist(mut ms) or { return store_persist_err(ms, err.msg()) }
		}
		ms.log_records = store_root_count(ms) + store_alias_count(ms)
		return cx.mk_element(cx.Element{
			name:  'gc-result'
			attrs: [
				cx.Attribute{
					name:  'reclaimed'
					value: cx.sv_of(i64(0))
				},
				cx.Attribute{
					name:  'objects'
					value: cx.sv_of(i64(store_root_count(ms)))
				},
			]
		})
	}
	reclaimed, kept := pc_reclaim(mut ms) or { return pc_reclaim_err(mut ms, err.msg()) }
	// durable compaction (cxpack reachability-GC, etc.)
	store_persist(mut ms) or { return store_persist_err(ms, err.msg()) }
	return cx.mk_element(cx.Element{
		name:  'gc-result'
		attrs: [
			cx.Attribute{
				name:  'reclaimed'
				value: cx.sv_of(i64(reclaimed))
			},
			cx.Attribute{
				name:  'objects'
				value: cx.sv_of(i64(kept))
			},
		]
	})
}

// ── diff + branch (mutable named refs) ───────────────────────────────────────────

// store_diff — `[$store:diff $store $a $b]`: the structural diff of two stored docs BY
// HASH. Resolves both store-keys to doc-roots and walks the object graphs in tandem,
// skipping identical subtrees in O(1) (content-addressed) — so the cost is O(changed),
// not O(document size). Returns [diff [change path="…" kind="modified|added|removed"] …]
// (an empty [diff] means the two docs are identical). Read-only.
fn store_diff(args []cx.Node) ?cx.Node {
	if args.len < 3 {
		return mk_err('cx-err:CXER0108', 'E_ARG: diff expects ($store $a $b)')
	}
	ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	ka := store_arg_str(args[1]) or { return none }
	kb := store_arg_str(args[2]) or { return none }
	if serr := store_addr_shape_err(ka) {
		return serr
	}
	if serr := store_addr_shape_err(kb) {
		return serr
	}
	if store_root_is_blob(ms, ka) || store_root_is_blob(ms, kb) {
		// F1': opaque documents carry no structure to diff — one typed refusal.
		return mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: diff applies to structured documents only (an operand is an opaque document; compare blob keys with $eq)')
	}
	root_a := pc_resolve(ms, ka) or {
		return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${ka}')
	}
	root_b := pc_resolve(ms, kb) or {
		return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${kb}')
	}
	getter := pc_source_getter(ms)
	entries := cxstore.diff_docs(getter, root_a, root_b)
	mut items := []cx.Node{}
	for e in entries {
		items << cx.mk_element(cx.Element{
			name:  'change'
			attrs: [
				cx.Attribute{
					name:  'path'
					value: cx.sv_of(e.path)
				},
				cx.Attribute{
					name:  'kind'
					value: cx.sv_of(e.kind)
				},
			]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'diff'
		items: items
	})
}

// store_branch / store_branch_force — `[$store:branch $store $name $target]` points a
// mutable named ref at a doc (branches/tags ARE git refs over the alias layer). The
// default refuses to MOVE an existing branch that points elsewhere (CXER1114 — the
// CAS-style safe default, "non-fast-forward reject"); `branch-force` moves it
// unconditionally (the `--force` that skips the check). Creating a new branch, or
// re-pointing one at its current target, always succeeds.
fn store_branch(args []cx.Node) ?cx.Node {
	return store_branch_impl(args, false)
}

fn store_branch_force(args []cx.Node) ?cx.Node {
	return store_branch_impl(args, true)
}

fn store_branch_impl(args []cx.Node, force bool) ?cx.Node {
	if args.len < 3 {
		return mk_err('cx-err:CXER0108', 'E_ARG: branch expects ($store $name $target)')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if ms.read_only {
		return mk_err('cx-err:CXER1110', 'E_STORE_READ_ONLY: ${ms.url}')
	}
	// Stream 7 F5 (L122 :linearizable-ref): branch-force advances a ref
	// UNCONDITIONALLY — on a declaring handle that is exactly the blind
	// overwrite the token forbids. Plain branch stays available (its
	// fast-forward guard IS the CAS discipline).
	if force && store_floor_declared(ms, 'linearizable-ref') {
		return cst_refusal('write', cst_atom('linearizable-ref'), ':linearizable-ref',
			'store:branch-force', store_guarantee_advert(ms), 'branch-force advances unconditionally — this handle declared CAS-only ref advancement; use branch (fast-forward guarded)',
			'')
	}
	name := store_arg_str(args[1]) or { return none }
	target := store_arg_str(args[2]) or { return none }
	if !store_doc_present(ms, target) && !store_doc_present(ms, 'code:${target}') {
		return mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: branch target ${target}')
	}
	if !force {
		if cur := store_alias(ms, name) {
			if cur != target {
				return mk_err('cx-err:CXER1114', 'E_STORE_REF_CONFLICT: branch ${name} points at ${cur}, not ${target} — use branch-force to move it')
			}
		}
	}
	store_alias_set_local(mut ms, name, target)
	store_append(mut ms, store_alias_record(name, target)) or {
		return store_persist_err(ms, err.msg())
	}
	return cx.mk_element(cx.Element{
		name:  'branch'
		attrs: [
			cx.Attribute{
				name:  'name'
				value: cx.sv_of(name)
			},
			cx.Attribute{
				name:  'target'
				value: cx.sv_of(target)
			},
		]
	})
}

// ── verify (#637): the whole-graph integrity pass, on demand ──────────────
//
// Every live doc reconstructs from the object graph, or the op fails loud.
// This is the check that used to run inline on EVERY open of an object-graph
// store — O(live set) work that made boot scale with lifetime volume. With
// demand paging (#637) it moves here: a corrupt object still refuses loudly
// at first touch (the composite getter self-verifies each read), and the
// exhaustive sweep is available on demand or from a background task instead
// of being paid on every boot.
//
//   [$store:verify $s]  ⇒ [verification valid=true docs=N objects=M]
//                       ⇒ [err code=cx-err:CXER1120 …] on corruption
//
// The pass reports the FIRST failure with the offending store-hash, exactly
// as the load-time check did — same code, same message shape (#129-C).
fn store_verify(args []cx.Node) ?cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: verify expects ($store)')
	}
	mut ms, errn, ok := store_get_open(args[0])
	if !ok {
		return errn
	}
	if !store_objgraph_active(ms) {
		// the flat document model keeps its docs whole; there is no object
		// graph to walk, so verification is the doc-hash check `get-doc`
		// already performs per read. Refuse honestly rather than answering a
		// hollow valid=true.
		return mk_err('cx-err:CXER5012',
			'E_XSP_STORE_UNSUPPORTED: verify walks an object graph — this store is the flat document model (its per-read hash check IS its verification)')
	}
	// store.md §6.7 (#801): `{class: c}` adds the class-c pass — every doc's
	// projection is checked closed (no element the class cannot see survives
	// outside a bare marker) and the concealed elements are counted visibly.
	vcls := if args.len > 1 { vis_opt_class(args[1]) } else { '' }
	mut vclass := VisClass{}
	if vcls != '' {
		vclass = vis_class_arg(ms, vcls) or { return mk_err(vis_err_class, err.msg()) }
	}
	mut concealed := 0
	getter := store_graph_getter(ms)
	mut docs := 0
	mut redacted := 0
	for h in store_root_keys(ms) {
		root := store_root(ms, h) or { continue }
		if h.starts_with('code:') {
			getter.get(root) or {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${ms.root}: code object missing for ${h}')
			}
			docs++
			continue
		}
		if store_whole_doc_root(h, root) {
			// Stream 20: whole-doc object (subject-bearing) — self-verifying
			// via the getter; presence is the check. A FAILED open reconciles
			// from evidence exactly like a read (M29/W5): covered by a
			// journaled erase record → a lawfully-shredded doc is a FINDING
			// counted visibly (redacted=), never a fault; uncovered → the
			// typed unavailable/integrity error, fail-closed.
			getter.get(root) or {
				// cx-platform-store#116 / #120: a failed fetch (s3 or remote
				// subtree) is not a fault of the set.
				if fe := store_miss_err(mut ms) {
					return fe
				}
				msg := store_shredded_read_err(mut ms, h, root)
				if msg.contains('E_STORE_SHREDDED') {
					redacted++
					continue
				}
				return store_read_err_node(mut ms, msg)
			}
			docs++
			continue
		}
		doc := cxstore.load_document_from(getter, root) or {
			return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${ms.root}: doc ${h} failed to reconstruct from the object graph (corrupt or missing object): ${err.msg()}')
		}
		if doc.elements.len == 0 {
			return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${ms.root}: doc ${h} reconstructed to an empty document (corruption)')
		}
		docs++
		if vcls != '' {
			p, hidden, _ := vis_project_store(ms, &vclass, doc.elements[0])
			if leak := vis_leak(&vclass, p, ms.vis.base) {
				return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${ms.root}: doc ${h}: the class `${vcls}` view still carries label `${leak}` (projection not closed)')
			}
			concealed += hidden
		}
	}
	// store.md §11.1: a table document is checked twice — its text against its key, and its
	// columns against their recorded digest, the value they answer hashing to the key
	if store_tc_keeps(ms) {
		if m := store_tc_verify(mut ms) {
			return store_integrity_err(ms, m)
		}
	}
	mut vattrs := [
		cx.Attribute{
			name:  'valid'
			value: cx.sv_of(true)
		},
		cx.Attribute{
			name:  'docs'
			value: cx.sv_of(i64(docs))
		},
		cx.Attribute{
			name:  'objects'
			value: cx.sv_of(i64(ms.obj_sink.len() + ms.obj_cache.len))
		},
	]
	if vcls != '' {
		vattrs << cx.Attribute{
			name:  'class'
			value: cx.sv_of(vcls)
		}
		vattrs << cx.Attribute{
			name:  'concealed'
			value: cx.sv_of(i64(concealed))
		}
	}
	if redacted > 0 {
		// The §6 generalized visible-count rule: a surface that omits data
		// for erasure reasons reports the omission count at the point of
		// omission (present when non-zero — the L119 posture).
		vattrs << cx.Attribute{
			name:  'redacted'
			value: cx.sv_of(i64(redacted))
		}
	}
	return cx.mk_element(cx.Element{
		name:  'verification'
		attrs: vattrs
	})
}
