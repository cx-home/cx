module store

import cx
import strings

// store_xsp_advert.v — the generation-bound, signed profile advert (I5
// stream 4 W5; spec/03-approved/xap/xsp_store_profile.md §7a/§7a.1). Immediately
// after the M4 reply the server pushes ONE text `event` frame on stream 0:
//
//   [store-advert generation=<gen> signer="<daemon-did>" sig-algo=":ed25519"
//    sig="<hex>" [head-set …] [guarantees "<tokens>"]]
//
// The signature covers render_canonical of `[store-advert-canonical
// generation= [head-set …] [guarantees …]]` (the journal snapshot-canonical
// pattern) under the daemon's [identity] key — generation, coordinate, and
// guarantee set are bound together. F3: every APPLIED config-reload
// (generation bump) re-advertises to every established session — the
// listener's own reload verb reports through the same hot-config box the
// other listeners use, and the liveness sweeper's generation watch catches
// cross-listener reloads. A cached advert across reload is a cached lie.

// The consistency-vocabulary token set this surface satisfies as an ORIGIN
// mount (canonical sorted — §7a.1; a replica's set is stream 9's).
const sx_guarantees = ':at-least-once :gapless :linearizable-ref :monotonic-reads :prefix-consistent :read-your-writes'

// sx_head_set_locked renders the mount's HEAD-SET map (§5.1) — the docs
// plane, each named ref, and the aliases plane as ONE stream
// (cx-platform-store#27, STORE27-1: its size does not grow with the aliases a
// store has advanced), bound to the boot token. Caller holds the op lock.
// ALSO the anchor the feed-sub reply carries (one implementation, two
// consumers).
fn sx_head_set_locked(mut guard MemStore) string {
	// one builder: a head set of N named refs costs O(N), never a string
	// copied once per stream (cx-platform-store#55: 20,019 streams joined by
	// `+=` under the store lock took 4.7-7 s at every attach)
	mut sb := strings.new_builder(64)
	sb.write_string('[head-set boot="${guard.feed_boot}"')
	// the streams in key order, as before: aliases, docs, refs/<name>…;
	// each read by key (O(1), or a binary search of the sealed heads), never
	// by a walk of every stream the lineage holds
	ap := store_adv_head(guard, store_alias_plane_key)
	if ap > 0 {
		sb.write_string(' [s plane="aliases" pos=${ap}]')
	}
	dp := store_adv_head(guard, 'docs')
	if dp > 0 {
		sb.write_string(' [s plane="docs" pos=${dp}]')
	}
	mut refs := guard.adv_refs.keys()
	refs.sort()
	for name in refs {
		pos := store_adv_head(guard, 'refs/' + name)
		if pos > 0 {
			sb.write_string(' [s plane="refs" name="${sw_msg_esc(name)}" pos=${pos}]')
		}
	}
	sb.write_u8(`]`)
	return sb.str()
}

// sx_advert_generation reads the daemon's live config generation (0 =
// startup config / no hot-config box in this context).
fn sx_advert_generation(mut srv StoreXspServer) int {
	if srv.ctx.cfgbox == unsafe { nil } {
		return 0
	}
	mut box := srv.ctx.cfgbox
	return box.generation()
}

// sx_advert_canonical builds the SIGNED bytes: the STRICT canonical text of
// the wrapper (cx_text_canonical — the same canonicalization content
// addresses use), so a verifier that rebuilds the wrapper from the advert's
// parts and canonicalizes it ($cx:canonical) reproduces the bytes exactly.
fn sx_advert_canonical(gen int, head_set string, guarantees string) ?string {
	text := '[store-advert-canonical generation=${gen} ${head_set} [guarantees "${guarantees}"]]'
	return cx.cx_text_canonical(text) or { return none }
}

// sx_send_advert_locked pushes the signed advert to one established session.
// A mount with no local lineage (remote byte-source) adverts generation +
// guarantees without a head-set (the origin owns the coordinate).
fn sx_send_advert_locked(mut srv StoreXspServer, conn_id int) {
	c := srv.conns[conn_id] or { return }
	if !c.established {
		return
	}
	local := srv.ctx.mounts[c.mount] or { return }
	hs := sx_advert_head_set(local, true) or { return }
	advert := sx_advert_text(hs, sx_advert_generation(mut srv), srv.cfg.identity_seed,
		srv.cfg.identity_did) or { return }
	sx_event_locked(mut srv, conn_id, 0, advert, false)
}

// sx_advert_head_set — the mount's head set ('' for a mount with no local
// lineage), read under the store lock; with `wait` false, none when another
// thread holds that lock
fn sx_advert_head_set(local cx.Node, wait bool) ?string {
	mut guard := store_for_guard(local) or { return '' }
	if guard == unsafe { nil } {
		return ''
	}
	if wait {
		store_lock_enter(mut guard)
	} else if !store_try_enter(mut guard) {
		return none
	}
	hs := sx_head_set_locked(mut guard)
	store_lock_exit(mut guard)
	return hs
}

// sx_advert_text — the signed [store-advert …] at `gen` over head set `hs`
fn sx_advert_text(hs string, gen int, seed []u8, did string) ?string {
	canonical := sx_advert_canonical(gen, hs, sx_guarantees) or { return none }
	sig := jrn_sign(canonical, seed) or { return none }
	// every attribute in the head: grammar [50] places attributes before the
	// body, and a name=value after a child is body TEXT to a reader (ATTRB-1),
	// so a signer written after [guarantees] was no signer at all
	// (cx-platform-store#8).
	mut advert := '[store-advert generation=${gen} signer="${did}" sig-algo=":ed25519" sig="${sig}"'
	if hs != '' {
		advert += ' ${hs}'
	}
	advert += ' [guarantees "${sx_guarantees}"]]'
	return advert
}

// sx_send_advert — the attach's advert (§7a.1), built and signed by the
// session's reader with srv.mu released (cx-private#784 M3: the store lock
// for the head set and the signature, taken under srv.mu, stalled every
// other session on the daemon); sent under the lock, or rebuilt there when a
// reload moved the generation meanwhile, so no session sees an older advert
// after a newer one. The session's reader spawns it (the signature alone took
// ~200 ms on a debug build, and the head set waits on the store lock); with
// `wait` false it hands itself to a thread rather than wait on that lock.
fn sx_send_advert(mut srv StoreXspServer, conn_id int, mount string, wait bool) {
	srv.mu.lock()
	local := srv.ctx.mounts[mount] or {
		srv.mu.unlock()
		return
	}
	seed := srv.cfg.identity_seed
	did := srv.cfg.identity_did
	srv.mu.unlock()
	gen := sx_advert_generation(mut srv)
	// the store lock busy (an apply's flush on a voter catching up held it
	// 200+ ms): the advert is sent from a thread of its own, and the session's
	// reader goes on to its next frame — the advert still follows the M4
	hs := sx_advert_head_set(local, wait) or {
		spawn sx_send_advert(mut srv, conn_id, mount, true)
		return
	}
	advert := sx_advert_text(hs, gen, seed, did) or { '' }
	srv.mu.lock()
	defer {
		srv.mu.unlock()
	}
	c := srv.conns[conn_id] or { return }
	if !c.established {
		return
	}
	if advert == '' || sx_advert_generation(mut srv) != gen {
		sx_send_advert_locked(mut srv, conn_id)
		return
	}
	sx_event_locked(mut srv, conn_id, 0, advert, false)
}

// sx_readvertise_locked — the F3 sweep: when the config generation moved
// (any listener's applied reload), push a fresh advert to EVERY established
// session. Idempotent per generation (last_gen gates).
fn sx_readvertise_locked(mut srv StoreXspServer) {
	gen := sx_advert_generation(mut srv)
	if gen == srv.last_gen || srv.reloading > 0 {
		// a reload verb between its apply and its reply pushes this
		// generation itself, after the reply
		return
	}
	srv.last_gen = gen
	for id, c in srv.conns {
		if c.established {
			sx_send_advert_locked(mut srv, id)
		}
	}
}
