module store

import code {
	mk_err,
}

import cx
import cxstore
import encoding.hex

// store_s3_lazy_names.v — cx-platform-store#115 S3: the records of an s3
// (or remote subtree) refs log that name an object for its BYTES are read
// when a read asks, not at the open.
//
//   A / X  an ENCRYPTED store's alias records carry the name's hash (the name
//          itself is an AEAD envelope under objects/). The replay keeps the
//          alias by that hash (MemStore.names_lazy, in names_lazy_order). A
//          lookup by name hashes the name — no GET. A set or a removal by
//          name needs no GET either: the caller names the alias, so the
//          pending entry learns its name (names_lazy_known) and keeps its
//          place. A LISTING of names (names, map, prefix, the store verbs
//          that walk them) reads every pending name object once, first.
//   E      an erased tombstone. The replay puts the doc hash in `erased`
//          (every presence answer — get's erased discriminator, a re-put's
//          supersede — reads right) with '' for its text, and the tombstone
//          object in erased_lazy. A read of erased state (get-doc /
//          get-doc-text of that hash) fetches that one tombstone; a walk of
//          erased roots (the object wire's erased guard, the feed seed, a
//          carry) reads them all first.
//
// ONE failure path (revision 1, R5): a lazy fetch that got no answer, was
// denied or throttled reaches the verb through store_s3_fail_err
// (CXER1131 / 1132 / 1101); only an answered miss or a
// hash / AEAD mismatch is corruption (CXER1120). Nothing new is recorded.
//
// The KEK check (S3 item 3): a wrong KEK fails the OPEN of an encrypted
// store without a doc fetch — store_s3_kek_check reads one sealed value
// beside the encryption marker (outside objects/), through the wrapper's own
// seal / open (no new crypto path): a constant sealed under its own
// content hash, as every object is.

const s3_kek_check_key = '.cxstore-encryption-check'
const s3_kek_check_body = 'cxstore kek check v1'

// ── replay hooks ───────────────────────────────────────────────────────────

fn store_lazy_alias_set(mut ms MemStore, hh string, doc string) {
	if hh !in ms.names_lazy {
		ms.names_lazy_order << hh
	}
	ms.names_lazy[hh] = doc
}

fn store_lazy_alias_drop(mut ms MemStore, hh string) {
	if hh !in ms.names_lazy {
		return
	}
	ms.names_lazy.delete(hh)
	ms.names_lazy_known.delete(hh)
	idx := ms.names_lazy_order.index(hh)
	if idx >= 0 {
		ms.names_lazy_order.delete(idx)
	}
}

fn store_lazy_erased_set(mut ms MemStore, hash string, obj_hex string) {
	if hash !in ms.erased {
		ms.erased_order << hash
	}
	ms.erased[hash] = ''
	ms.erased_lazy[hash] = obj_hex
}

// ── lookups (no GET) ───────────────────────────────────────────────────────

fn store_lazy_hash(name string) string {
	return cxstore.object_name(name.bytes()).hex()
}

// store_lazy_alias answers a pending alias by its name's hash.
fn store_lazy_alias(ms &MemStore, name string) ?string {
	if ms.names_lazy.len == 0 {
		return none
	}
	hh := store_lazy_hash(name)
	if hh in ms.names_lazy_known {
		return none // claimed by name: `aliases` answers it, or it was removed
	}
	return ms.names_lazy[hh] or { return none }
}

// store_lazy_alias_claim is a set or removal by name of an alias still
// pending: the caller named it, so no GET. The entry keeps its place in
// names_lazy_order (a listing places it where the replay will), its value
// moves to `aliases`, and its manifested value is what the log holds — the
// delta then writes it as an update (alias_dirty) or a removal. Returns true
// when `name` was pending.
fn store_lazy_alias_claim(mut ms MemStore, name string) bool {
	if ms.names_lazy.len == 0 || name in ms.aliases {
		return false
	}
	hh := store_lazy_hash(name)
	doc := ms.names_lazy[hh] or { return false }
	if hh in ms.names_lazy_known {
		// claimed and removed since the open: it is no longer live, and a
		// set from here is a new alias at the end
		store_lazy_alias_drop(mut ms, hh)
		return false
	}
	ms.names_lazy_known[hh] = name
	ms.aliases[name] = doc
	ms.alias_manifested[name] = doc
	return true
}

// store_lazy_alias_claimed reports whether `name` is a claimed pending alias
// (live in `aliases`, placed by names_lazy_order, not in alias_order).
fn store_lazy_alias_claimed(ms &MemStore, name string) bool {
	if ms.names_lazy_known.len == 0 {
		return false
	}
	return store_lazy_hash(name) in ms.names_lazy_known
}

// store_lazy_alias_count is the number of pending aliases still live.
fn store_lazy_alias_count(ms &MemStore) int {
	mut n := 0
	for hh in ms.names_lazy_order {
		if name := ms.names_lazy_known[hh] {
			if name !in ms.aliases {
				continue
			}
		}
		n++
	}
	return n
}

// ── resolution (the GETs) ──────────────────────────────────────────────────

// store_names_resolve reads every pending alias name (one GET each, through
// the wrapper: AEAD + post-decrypt hash) and installs the aliases ahead of
// those set since the open, in the replay's order.
fn store_names_resolve(mut ms MemStore) ! {
	if ms.names_lazy_order.len == 0 {
		return
	}
	getter := store_graph_getter(ms)
	mut names := []string{cap: ms.names_lazy_order.len}
	for hh in ms.names_lazy_order {
		if name := ms.names_lazy_known[hh] {
			names << name
			continue
		}
		obj := hex.decode(hh) or { return error('bad alias object hash ${hh}') }
		payload := getter.get(obj) or {
			return error('alias name object ${hh} missing or corrupt')
		}
		names << payload.bytestr()
	}
	mut order := []string{cap: names.len + ms.alias_order.len}
	mut placed := 0
	for i, name in names {
		hh := ms.names_lazy_order[i]
		if hh in ms.names_lazy_known {
			if name in ms.aliases {
				order << name // claimed: its current value, its old place
				placed++
			}
			continue // claimed and removed since the open
		}
		if name in ms.aliases {
			continue // set since the open without a claim (not reached): the newer value stands
		}
		doc := ms.names_lazy[hh]
		ms.aliases[name] = doc
		ms.alias_manifested[name] = doc
		order << name
		placed++
	}
	for a in ms.alias_order {
		order << a
	}
	ms.alias_order = order
	ms.alias_scanned += placed
	ms.names_lazy = map[string]string{}
	ms.names_lazy_order = []
	ms.names_lazy_known = map[string]string{}
}

// store_names_settle is the resolution for an accessor that cannot answer
// an error: it reads the names, or leaves them pending (the next verb that
// walks names answers the cause through store_lazy_resolve_err).
fn store_names_settle(ms &MemStore) {
	if ms.names_lazy_order.len == 0 {
		return
	}
	mut m := unsafe { &MemStore(ms) }
	store_names_resolve(mut m) or {}
}

// store_erased_tomb answers an erased doc's tombstone text, fetching its
// one object when the open left it pending.
fn store_erased_tomb(mut ms MemStore, hash string) !string {
	obj_hex := ms.erased_lazy[hash] or { return ms.erased[hash] or { '' } }
	obj := hex.decode(obj_hex) or { return error('bad erased tombstone object hash ${obj_hex}') }
	payload := store_graph_getter(ms).get(obj) or {
		return error('erased tombstone object ${obj_hex} for ${hash} missing or corrupt')
	}
	tomb := payload.bytestr()
	ms.erased_lazy.delete(hash)
	store_replay_apply_erased(mut ms, hash, tomb)
	return tomb
}

fn store_erased_resolve(mut ms MemStore) ! {
	if ms.erased_lazy.len == 0 {
		return
	}
	for h in ms.erased_order.clone() {
		if h in ms.erased_lazy {
			store_erased_tomb(mut ms, h)!
		}
	}
}

fn store_erased_settle(ms &MemStore) bool {
	if ms.erased_lazy.len == 0 {
		return true
	}
	mut m := unsafe { &MemStore(ms) }
	store_erased_resolve(mut m) or { return false }
	return true
}

// store_lazy_err maps a failed lazy fetch to its cause: a recorded denied /
// throttled / unanswered fetch (store_integrity_err asks store_miss_err's
// three records — cx-platform-store#125), else corruption.
fn store_lazy_err(mut ms MemStore, msg string) cx.Node {
	return store_integrity_err(ms, 'E_STORE_INTEGRITY_MISMATCH: ${ms.url}: ${msg}')
}

// store_lazy_resolve_err reads everything an open left pending; none when
// nothing was pending or every fetch answered.
fn store_lazy_resolve_err(mut ms MemStore) ?cx.Node {
	if ms.names_lazy_order.len == 0 && ms.erased_lazy.len == 0 {
		return none
	}
	store_names_resolve(mut ms) or { return store_lazy_err(mut ms, err.msg()) }
	store_erased_resolve(mut ms) or { return store_lazy_err(mut ms, err.msg()) }
	return none
}

// the store verbs that read by name or by address and so never walk the
// pending names: every other verb on a store with pending records reads
// them first (store_builtin_run).
const store_lazy_ok_verbs = ['store-get-alias', 'store-get-alias-doc', 'store-get-doc', 'store-get-doc-text',
	'store-get-blob', 'store-set-alias', 'store-delete-alias', 'store-put-doc-text', 'store-put-doc',
	'store-close', 'store-flush']

// store_lazy_verb_gate is the dispatch's one hook: a verb that may walk names
// or erased state reads what the open left pending, and answers the cause
// when a fetch fails.
fn store_lazy_verb_gate(name string, args []cx.Node) ?cx.Node {
	if args.len == 0 || name in store_lazy_ok_verbs || !name.starts_with('store-') {
		return none
	}
	id := store_handle_of(args[0]) or { return none }
	ms := store_lookup(id) or { return none }
	if ms.names_lazy_order.len == 0 && ms.erased_lazy.len == 0 {
		return none
	}
	mut m := unsafe { &MemStore(ms) }
	return store_lazy_resolve_err(mut m)
}

// store_erased_obj_hex names an erased doc's tombstone object for a refs
// snapshot, pending or read.
fn store_erased_obj_hex(ms &MemStore, h string) ?string {
	if o := ms.erased_lazy[h] {
		return o
	}
	tomb := ms.erased[h] or { return none }
	return cxstore.object_name(tomb.bytes()).hex()
}

// ── the KEK check value ────────────────────────────────────────────────────

fn store_enc_wrapper_of(mut ms MemStore) ?&cxstore.EncryptingWrapper {
	mut be := ms.obj_backend or { return none }
	if mut be is cxstore.EncryptingWrapper {
		return be
	}
	return none
}

// store_s3_kek_check_put seals the check value under the store's current
// key and PUTs it beside the marker.
//
// cx-platform-store#123: sealed through the store's one sealed-value seam
// (S3Sealer, the lineage bodies' seam), the key name as associated data.
fn store_s3_kek_check_put(mut ms MemStore, mut be S3ObjectBackend) ! {
	sl := store_s3_sealer(mut ms)
	if !sl.sealed() {
		return error('encrypted s3 store without its wrapper')
	}
	sealed := sl.seal(s3_kek_check_key, s3_kek_check_body.bytes())!
	st, ok := be.transport.store(s3_kek_check_key, sealed)
	if !ok || (st != 200 && st != 201) {
		return error('s3 kek check value put failed: status ${if ok { st } else { -1 }}')
	}
}

// store_s3_kek_check reads the check value: (true) when it is present and
// authenticates, (false) when the store has none (written before it), an
// error when it does not authenticate (a wrong KEK) or its read failed.
fn store_s3_kek_check(mut ms MemStore, mut be S3ObjectBackend) !bool {
	st, body, ok := be.transport.fetch('GET', s3_kek_check_key)
	if ok && st == 404 {
		return false
	}
	if !ok || st != 200 {
		be.s3_note_fail(if ok { st } else { -1 }, 'get encryption check')
		femsg := store_s3_take_fail_error(mut be, ms.url)
		return error(femsg)
	}
	w := store_enc_wrapper_of(mut ms) or { return error('encrypted s3 store without its wrapper') }
	// through the seam (#123); a check value #115 S3 wrote before it (aad =
	// the body's hash) is read once that way — the next open-for-write of
	// such a store does not rewrite it (it authenticates the same KEK)
	plain := store_s3_sealer(mut ms).open(s3_kek_check_key, body) or {
		w.open_envelope(cxstore.object_name(s3_kek_check_body.bytes()), body) or {
			return error('s3 store at ${ms.url}: the encryption check value does not authenticate under key ${ms.enc_key_id} (wrong KEK) — fail-closed: ${err.msg()}')
		}
	}
	if plain.bytestr() != s3_kek_check_body {
		return error('s3 store at ${ms.url}: the encryption check value does not match (wrong KEK) — fail-closed')
	}
	return true
}

// store_s3_kek_verify_one is the open's KEK check on a store written before
// the check value: ONE doc object — the last live doc's root — read through
// the wrapper. An open-for-write then writes the check value.
fn store_s3_kek_verify_one(mut ms MemStore, mut be S3ObjectBackend) ! {
	keys := store_root_keys(ms)
	mut verified := keys.len == 0 && ms.names_lazy.len == 0 && ms.erased.len == 0
	if keys.len > 0 {
		h := keys[keys.len - 1]
		root := store_root(ms, h) or { return error('s3 store at ${ms.url}: no root for ${h}') }
		store_graph_getter(ms).get(root) or {
			femsg := store_s3_take_fail_error(mut be, ms.url)
			if femsg != '' {
				return error(femsg)
			}
			return error('s3 store at ${ms.url}: doc ${h} does not authenticate under key ${ms.enc_key_id} (wrong KEK or corrupt) — fail-closed')
		}
		verified = true
	}
	if verified && !ms.read_only {
		store_s3_kek_check_put(mut ms, mut be)!
	}
}

// store_lazy_alias_count_outside is the lineage fold check's alias count
// (store_lineage_fold_matches) on a store with pending names: the live
// aliases whose name does not start with skip_prefix, reading no name the
// fold names — a pending alias whose hash is the hash of a fold name counts
// as that name; one the fold does not name is read (a group-local alias, or
// a mismatch). none when such a read fails (the fold is then not trusted).
fn store_lazy_alias_count_outside(ms &MemStore, fold map[string]string, skip_prefix string) ?int {
	mut covered := map[string]string{}
	for name, _ in fold {
		covered[store_lazy_hash(name)] = name
	}
	mut n := 0
	for a in ms.alias_order {
		if !a.starts_with(skip_prefix) {
			n++
		}
	}
	getter := store_graph_getter(ms)
	for hh in ms.names_lazy_order {
		mut name := ''
		if k := ms.names_lazy_known[hh] {
			if k !in ms.aliases {
				continue
			}
			name = k
		} else if c := covered[hh] {
			name = c
		} else {
			obj := hex.decode(hh) or { return none }
			p := getter.get(obj) or {
				mut m := unsafe { &MemStore(ms) }
				store_s3_fail_err(mut m) // consumed here: the open's verdict, not a later verb's
				return none
			}
			name = p.bytestr()
		}
		if !name.starts_with(skip_prefix) {
			n++
		}
	}
	return n
}
